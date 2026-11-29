import Foundation

/// Native URLSession HTTP + WebSocket client for local `sottod` loopback server.
final class SottoClient {
    let baseURL: URL
    let wsBaseURL: URL
    private let session: URLSession

    init(host: String = "127.0.0.1", port: Int = 18765) {
        self.baseURL = URL(string: "http://\(host):\(port)")!
        self.wsBaseURL = URL(string: "ws://\(host):\(port)")!
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 180
        cfg.timeoutIntervalForResource = 300
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - HTTP Control Endpoints

    func isHealthy() async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/health"))
        req.timeoutInterval = 1.5
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    func fetchStatus() async throws -> DaemonStatusResponse {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/status"))
        req.timeoutInterval = 5.0
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(DaemonStatusResponse.self, from: data)
    }

    func fetchHistory(limit: Int = 10) async throws -> [HistoryItem] {
        var comps = URLComponents(url: baseURL.appendingPathComponent("v1/history"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "limit", value: String(limit))]
        let (data, resp) = try await session.data(from: comps.url!)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(HistoryResponse.self, from: data).items
    }

    func warmup(asr: Bool = true, llm: Bool = true) async throws {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/warmup"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["asr": asr, "llm": llm])
        let (_, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
    }

    func unload(target: String = "llm") async throws {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/unload"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["target": target])
        let (_, _) = try await session.data(for: req)
    }

    func shutdown() async throws {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/shutdown"))
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        let (_, _) = try await session.data(for: req)
    }

    // MARK: - Streaming Session

    func openDictationStream(mode: String, style: String, pipeline: Bool) -> URLSessionWebSocketTask {
        var comps = URLComponents(url: wsBaseURL.appendingPathComponent("v1/dictate/stream"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "mode", value: mode),
            URLQueryItem(name: "style", value: style),
            URLQueryItem(name: "pipeline", value: pipeline ? "1" : "0"),
        ]
        let task = session.webSocketTask(with: comps.url!)
        task.maximumMessageSize = 16 * 1024 * 1024
        task.resume()
        return task
    }

    // MARK: - Daemon Launcher

    /// Locates the Sotto virtualenv Python and spawns `sotto.daemon` in the background.
    static func launchDaemonProcess() throws {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let sottoHome = home.appendingPathComponent(".sotto")
        try fm.createDirectory(at: sottoHome, withIntermediateDirectories: true)

        var candidates: [String] = []
        if let envPy = ProcessInfo.processInfo.environment["SOTTO_PYTHON"] {
            candidates.append(envPy)
        }
        // Derive repo root when running from `<repo>/macos/dist/Sotto.app`
        let bundleURL = Bundle.main.bundleURL
        let repoFromDist = bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repoFromDist.appendingPathComponent(".venv/bin/python").path)
        // Standard workspace locations
        candidates.append(home.appendingPathComponent("workspace/sotto/.venv/bin/python").path)
        candidates.append(home.appendingPathComponent("projects/sotto/.venv/bin/python").path)
        // Derive from `~/.sotto/config.json` asr_binary (`<repo>/.runtime/bin/qwen3_asr_server`)
        let cfgURL = sottoHome.appendingPathComponent("config.json")
        if let data = try? Data(contentsOf: cfgURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let asrBin = obj["asr_binary"] as? String
        {
            let repo = URL(fileURLWithPath: asrBin).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            candidates.append(repo.appendingPathComponent(".venv/bin/python").path)
        }

        guard let pythonPath = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            throw NSError(
                domain: "SottoDaemon",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not locate Sotto .venv/bin/python. Start sottod via `sotto up` or set SOTTO_PYTHON."]
            )
        }

        let logPath = sottoHome.appendingPathComponent("sottod.log").path
        if !fm.fileExists(atPath: logPath) {
            fm.createFile(atPath: logPath, contents: nil)
        }
        let logHandle = FileHandle(forWritingAtPath: logPath)
        logHandle?.seekToEndOfFile()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = ["-m", "sotto.daemon", "--log-file", logPath]
        proc.standardOutput = logHandle
        proc.standardError = logHandle
        proc.standardInput = FileHandle.nullDevice
        try proc.run()
    }
}
