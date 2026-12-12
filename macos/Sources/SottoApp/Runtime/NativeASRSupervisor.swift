import Darwin
import Foundation
import os

/// Supervises the native C++ `qwen3_asr_server --supervised` process directly from Swift
/// and speaks its `/v1/realtime` WebSocket and `/v1/audio/transcriptions` HTTP protocols.
actor NativeASRSupervisor {
    struct Endpoint: Sendable {
        let host: String
        let port: Int
        let pid: Int32
        let modelName: String
        let startupS: Double

        var baseURL: URL { URL(string: "http://\(host):\(port)")! }
        var wsRealtimeURL: URL { URL(string: "ws://\(host):\(port)/v1/realtime")! }
    }

    private let config: SottoConfig
    private let modelStore: HFModelStore
    private let session: URLSession

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var endpoint: Endpoint?
    private var lastUsedAt: Date = .distantPast
    private var activeSessions: Int = 0
    private var startTask: Task<Endpoint, Error>?

    // Updated synchronously right after `proc.run()` so `applicationWillTerminate` never misses a PID.
    private let livePID = OSAllocatedUnfairLock(initialState: Int32(0))

    init(config: SottoConfig, modelStore: HFModelStore) {
        self.config = config
        self.modelStore = modelStore
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 180
        cfg.connectionProxyDictionary = [:] // Never route loopback 127.0.0.1 through system proxy
        self.session = URLSession(configuration: cfg)
    }

    var isRunning: Bool {
        guard let proc = process, proc.isRunning, endpoint != nil else { return false }
        return true
    }

    func beginSession() {
        activeSessions += 1
        lastUsedAt = Date()
    }

    func endSession() {
        activeSessions = max(0, activeSessions - 1)
        lastUsedAt = Date()
    }

    func touchActivity() {
        lastUsedAt = Date()
    }

    func idleSeconds(now: Date = Date()) -> Double {
        guard lastUsedAt != .distantPast else { return 0 }
        return max(0, now.timeIntervalSince(lastUsedAt))
    }

    /// Atomically stops ASR only if truly idle and no dictation session is active (prevents TOCTOU race).
    func stopIfIdle(olderThan seconds: Double) async {
        guard seconds > 0, isRunning, activeSessions == 0, startTask == nil else { return }
        if idleSeconds() > seconds {
            await stop()
        }
    }

    func status() -> WorkerStatus {
        guard isRunning, let ep = endpoint else {
            return WorkerStatus(
                state: "cold",
                model: config.asrModelRepo,
                pid: nil,
                port: nil,
                idle_s: nil,
                memory: ProcessMem(rss_mb: nil, footprint_mb: nil)
            )
        }
        return WorkerStatus(
            state: "warm",
            model: config.asrModelRepo,
            pid: Int(ep.pid),
            port: ep.port,
            idle_s: (idleSeconds() * 10).rounded() / 10,
            memory: ProcessMemory.measure(pid: ep.pid)
        )
    }

    /// Synchronous SIGTERM for `applicationWillTerminate` so no orphan ASR process ever survives exit.
    nonisolated func terminateSync() {
        let pid = livePID.withLock { $0 }
        if pid > 0 {
            kill(pid, SIGTERM)
        }
    }

    func ensureStarted(onStatus: (@Sendable (String) -> Void)? = nil) async throws -> Endpoint {
        if isRunning, let ep = endpoint {
            lastUsedAt = Date()
            return ep
        }
        if let existing = startTask {
            return try await existing.value
        }

        let task = Task<Endpoint, Error> {
            try await self.launchProcess(onStatus: onStatus)
        }
        self.startTask = task
        do {
            let ep = try await task.value
            self.startTask = nil
            return ep
        } catch {
            self.startTask = nil
            throw error
        }
    }

    private func launchProcess(onStatus: (@Sendable (String) -> Void)?) async throws -> Endpoint {
        cleanupExitedProcess()
        try Task.checkCancellation()

        guard let binaryURL = config.resolveASRBinary() else {
            throw NSError(
                domain: "SottoASR",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "qwen3_asr_server binary not found inside Sotto.app or .runtime/bin."]
            )
        }

        let modelDir = try await modelStore.resolveModelDirectory(
            repo: config.asrModelRepo,
            onStatus: onStatus
        )
        try Task.checkCancellation()

        onStatus?("Loading \(shortName(config.asrModelRepo))…")

        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = [
            "--supervised",
            "--model-kind", "qwen3_asr",
            "--model-path", modelDir.path,
            "--host", "127.0.0.1",
            "--port", "0",
            "--cache-limit-mb", String(config.asrCacheLimitMB),
            "--decode-interval-ms", String(config.asrDecodeIntervalMS),
            "--first-decode-ms", String(config.asrFirstDecodeMS),
            "--max-segment-seconds", String(config.asrMaxSegmentSeconds),
        ]

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let stderrBuffer = StderrRingBuffer()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                stderrBuffer.append(chunk)
            }
        }

        try Task.checkCancellation()
        try proc.run()
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        livePID.withLock { $0 = proc.processIdentifier }

        let readyLine: String
        do {
            readyLine = try await readFirstLine(from: outPipe.fileHandleForReading, timeoutSeconds: 60)
            try Task.checkCancellation()
        } catch {
            await forceKill()
            onStatus?("")
            if error is CancellationError { throw error }
            let errTail = stderrBuffer.tail()
            throw NSError(
                domain: "SottoASR",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "qwen3_asr_server failed to start: \(error.localizedDescription)\(errTail.isEmpty ? "" : " (\(errTail))")"]
            )
        }

        // Drain any subsequent stdout so child process never blocks on write
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            }
        }

        guard let data = readyLine.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (event["event"] as? String) == "ready",
              let host = event["host"] as? String,
              let port = event["port"] as? Int
        else {
            await forceKill()
            onStatus?("")
            let errTail = stderrBuffer.tail()
            throw NSError(
                domain: "SottoASR",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected qwen3_asr_server ready payload: \(readyLine) \(errTail)"]
            )
        }

        let serverPID = (event["server_pid"] as? Int).map(Int32.init) ?? proc.processIdentifier
        let modelName = (event["model_name"] as? String) ?? config.asrModelRepo
        let startupS = (event["startup_s"] as? Double) ?? 0.0

        let ep = Endpoint(
            host: host,
            port: port,
            pid: serverPID,
            modelName: modelName,
            startupS: startupS
        )
        self.endpoint = ep
        self.lastUsedAt = Date()
        onStatus?("")
        return ep
    }

    func stop() async {
        if let pending = startTask {
            pending.cancel()
            _ = try? await pending.value
            startTask = nil
        }
        guard let proc = process else {
            cleanupExitedProcess()
            return
        }
        if proc.isRunning, let inPipe = stdinPipe {
            if let cmd = "{\"command\":\"shutdown\"}\n".data(using: .utf8) {
                try? inPipe.fileHandleForWriting.write(contentsOf: cmd)
            }
            let deadline = Date().addingTimeInterval(2.5)
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        if proc.isRunning {
            await forceKill()
        } else {
            cleanupExitedProcess()
        }
    }

    private func forceKill() async {
        if let proc = process, proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(1.5)
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        cleanupExitedProcess()
    }

    private func cleanupExitedProcess() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe?.fileHandleForWriting.close()
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        endpoint = nil
        livePID.withLock { $0 = 0 }
    }

    // MARK: - Realtime WebSocket API

    func openRealtime(
        finalPrompt: String = "",
        language: String? = nil,
        handshakeTimeoutSeconds: Double = 15.0,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> (URLSessionWebSocketTask, String) {
        let ep = try await ensureStarted(onStatus: onStatus)
        try Task.checkCancellation()

        let ws = session.webSocketTask(with: ep.wsRealtimeURL)
        ws.maximumMessageSize = 16 * 1024 * 1024
        ws.resume()

        var sessCfg: [String: Any] = ["turn_detection": NSNull()]
        if !finalPrompt.isEmpty {
            sessCfg["final_prompt"] = finalPrompt
        }
        if let language, !language.isEmpty {
            sessCfg["language"] = language
        }
        let updatePayload: [String: Any] = [
            "type": "session.update",
            "session": sessCfg,
        ]

        do {
            let payloadData = try JSONSerialization.data(withJSONObject: updatePayload)
            guard let payloadStr = String(data: payloadData, encoding: .utf8) else {
                throw URLError(.cannotDecodeContentData)
            }
            try await ws.send(.string(payloadStr))

            let sessionID = try await receiveSessionUpdated(
                ws: ws,
                timeoutSeconds: handshakeTimeoutSeconds
            )
            lastUsedAt = Date()
            return (ws, sessionID)
        } catch {
            ws.cancel(with: .goingAway, reason: nil)
            throw error
        }
    }

    private func receiveSessionUpdated(
        ws: URLSessionWebSocketTask,
        timeoutSeconds: Double
    ) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                while true {
                    try Task.checkCancellation()
                    let msg = try await ws.receive()
                    guard case .string(let txt) = msg,
                          let data = txt.data(using: .utf8),
                          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let mtype = obj["type"] as? String
                    else { continue }

                    if mtype == "transcription_session.updated" {
                        return (obj["session_id"] as? String) ?? ""
                    }
                    if mtype == "error" {
                        throw NSError(
                            domain: "SottoASR",
                            code: 4,
                            userInfo: [NSLocalizedDescriptionKey: "Realtime session.update error: \(txt)"]
                        )
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                ws.cancel(with: .goingAway, reason: nil)
                throw NSError(
                    domain: "SottoASR",
                    code: -12,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for ASR realtime handshake."]
                )
            }
            let sessionID = try await group.next()!
            group.cancelAll()
            return sessionID
        }
    }

    static func sendPCM16Chunk(ws: URLSessionWebSocketTask, pcmBytes: Data) async throws {
        guard !pcmBytes.isEmpty else { return }
        let payload: [String: String] = [
            "type": "input_audio_buffer.append",
            "audio": pcmBytes.base64EncodedString(),
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        if let str = String(data: data, encoding: .utf8) {
            try await ws.send(.string(str))
        }
    }

    // MARK: - HTTP Transcription API (Final Reuse & Short Full-Decode)

    func transcribeWAV(
        wavBytes: Data,
        prompt: String = "",
        language: String? = nil,
        realtimeSession: String? = nil,
        guessAutoLanguage: Bool = false
    ) async throws -> (text: String, ms: Double) {
        let ep = try await ensureStarted()
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()

        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }

        if !prompt.isEmpty { appendField("prompt", prompt) }
        if let language, !language.isEmpty { appendField("language", language) }
        if let realtimeSession, !realtimeSession.isEmpty { appendField("realtime_session", realtimeSession) }
        if guessAutoLanguage { appendField("guess_auto_language", "true") }

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wavBytes)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: ep.baseURL.appendingPathComponent("v1/audio/transcriptions"))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 120

        let t0 = CFAbsoluteTimeGetCurrent()
        let (data, resp) = try await session.data(for: req)
        let ms = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0 * 10).rounded() / 10
        lastUsedAt = Date()

        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let errBody = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "SottoASR",
                code: status,
                userInfo: [NSLocalizedDescriptionKey: "ASR HTTP \(status): \(errBody)"]
            )
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ("", ms)
        }
        let text = ((obj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (text, ms)
    }

    // MARK: - Helpers

    static func pcm16ToWAV(_ pcm: Data, sampleRate: Int = 16_000, channels: Int = 1) -> Data {
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate * channels * Int(bitsPerSample / 8))
        let blockAlign = UInt16(channels * Int(bitsPerSample / 8))
        let dataSize = UInt32(pcm.count)
        let riffSize = UInt32(36) + dataSize

        var wav = Data(capacity: 44 + pcm.count)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }

        wav.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16)) // PCM chunk size
        appendLE(UInt16(1))  // AudioFormat = PCM
        appendLE(UInt16(channels))
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        wav.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        wav.append(pcm)
        return wav
    }

    private func shortName(_ repo: String) -> String {
        repo.split(separator: "/").last.map(String.init) ?? repo
    }

    private func readFirstLine(from handle: FileHandle, timeoutSeconds: Double) async throws -> String {
        let state = FirstLineReaderState(handle: handle)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.start(timeoutSeconds: timeoutSeconds, continuation: continuation)
            }
        } onCancel: {
            state.cancel()
        }
    }
}

private final class FirstLineReaderState: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.sunstick.sotto.asr.handshake")
    private let handle: FileHandle
    private var buffer = Data()
    private var finished = false
    private var continuation: CheckedContinuation<String, Error>?
    private var timeoutTask: Task<Void, Never>?

    init(handle: FileHandle) {
        self.handle = handle
    }

    func start(timeoutSeconds: Double, continuation: CheckedContinuation<String, Error>) {
        queue.async { [self] in
            guard !finished else {
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation

            self.timeoutTask = Task.detached(priority: .userInitiated) { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.finish(with: .failure(NSError(
                    domain: "SottoASR",
                    code: -10,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for qwen3_asr_server ready event."]
                )))
            }

            handle.readabilityHandler = { [weak self] fh in
                let chunk = fh.availableData
                self?.handleChunk(chunk)
            }
        }
    }

    func cancel() {
        finish(with: .failure(CancellationError()))
    }

    private func handleChunk(_ chunk: Data) {
        queue.async { [self] in
            guard !finished else { return }
            if chunk.isEmpty {
                let partial = String(data: buffer, encoding: .utf8) ?? ""
                finishLocked(with: .failure(NSError(
                    domain: "SottoASR",
                    code: -11,
                    userInfo: [NSLocalizedDescriptionKey: "qwen3_asr_server exited before ready (\(partial))"]
                )))
                return
            }
            buffer.append(chunk)
            if let nlIdx = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<nlIdx]
                let line = (String(data: lineData, encoding: .utf8) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                finishLocked(with: .success(line))
            }
        }
    }

    private func finish(with result: Result<String, Error>) {
        queue.async { [self] in
            finishLocked(with: result)
        }
    }

    private func finishLocked(with result: Result<String, Error>) {
        guard !finished else { return }
        finished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        handle.readabilityHandler = nil
        let cont = continuation
        continuation = nil
        cont?.resume(with: result)
    }
}
