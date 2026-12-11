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
        cfg.timeoutIntervalForRequest = 1200
        cfg.timeoutIntervalForResource = 1200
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
        req.timeoutInterval = 1200 // First run downloads ~3 GB of local 4-bit models
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["asr": asr, "llm": llm])
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errMsg = obj["error"] as? String, !errMsg.isEmpty
            {
                throw NSError(
                    domain: "SottoDaemon",
                    code: status,
                    userInfo: [NSLocalizedDescriptionKey: errMsg]
                )
            }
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

    // MARK: - Dictionary & Snippets

    func fetchDictionary() async throws -> [DictionaryEntry] {
        let (data, resp) = try await session.data(from: baseURL.appendingPathComponent("v1/dictionary"))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(DictionaryResponse.self, from: data).terms
    }

    func addDictionaryTerms(_ terms: [String], note: String = "") async throws -> [DictionaryEntry] {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/dictionary"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["terms": terms, "note": note])
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(DictionaryResponse.self, from: data).terms
    }

    func removeDictionaryTerm(_ term: String) async throws -> [DictionaryEntry] {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/dictionary"))
        req.httpMethod = "DELETE"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["term": term])
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(DictionaryResponse.self, from: data).terms
    }

    func fetchSnippets() async throws -> [SnippetEntry] {
        let (data, resp) = try await session.data(from: baseURL.appendingPathComponent("v1/snippets"))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(SnippetsResponse.self, from: data).snippets
    }

    func addSnippet(trigger: String, expansion: String) async throws -> [SnippetEntry] {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/snippets"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["trigger": trigger, "expansion": expansion])
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(SnippetsResponse.self, from: data).snippets
    }

    func removeSnippet(trigger: String) async throws -> [SnippetEntry] {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/snippets"))
        req.httpMethod = "DELETE"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["trigger": trigger])
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(SnippetsResponse.self, from: data).snippets
    }

    // MARK: - Streaming Session

    func openDictationStream(
        mode: String,
        style: String,
        pipeline: Bool,
        context: String = ""
    ) -> URLSessionWebSocketTask {
        var comps = URLComponents(url: wsBaseURL.appendingPathComponent("v1/dictate/stream"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "mode", value: mode),
            URLQueryItem(name: "style", value: style),
            URLQueryItem(name: "pipeline", value: pipeline ? "1" : "0"),
        ]
        if !context.isEmpty {
            items.append(URLQueryItem(name: "context", value: context))
        }
        comps.queryItems = items
        let task = session.webSocketTask(with: comps.url!)
        task.maximumMessageSize = 16 * 1024 * 1024
        task.resume()
        return task
    }

    // MARK: - Daemon Launcher

    /// Locates the bundled standalone Python inside Sotto.app (first priority) or falls back
    /// to a local development `.venv/bin/python`, then spawns `sotto.daemon` in the background.
    static func launchDaemonProcess() throws {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let sottoHome = home.appendingPathComponent(".sotto")
        try fm.createDirectory(at: sottoHome, withIntermediateDirectories: true)

        var pythonPath: String?
        var env = ProcessInfo.processInfo.environment

        // 1. Standalone self-contained bundle inside `Sotto.app/Contents/Resources/`
        if let resURL = Bundle.main.resourceURL {
            let bundledPyRoot = resURL.appendingPathComponent("python")
            let bundledPy = bundledPyRoot.appendingPathComponent("bin/python3").path
            let bundledASR = resURL.appendingPathComponent("runtime/bin/qwen3_asr_server").path
            if fm.isExecutableFile(atPath: bundledPy) {
                pythonPath = bundledPy
                env["PYTHONHOME"] = bundledPyRoot.path
                env["PYTHONDONTWRITEBYTECODE"] = "1"
                env.removeValue(forKey: "PYTHONPATH")
                env.removeValue(forKey: "VIRTUAL_ENV")
                if fm.isExecutableFile(atPath: bundledASR) {
                    env["SOTTO_ASR_BINARY"] = bundledASR
                }
            }
        }

        // 2. Fallback: developer / source checkout virtualenvs
        if pythonPath == nil {
            var candidates: [String] = []
            if let envPy = env["SOTTO_PYTHON"] {
                candidates.append(envPy)
            }
            let bundleURL = Bundle.main.bundleURL
            let repoFromDist = bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            candidates.append(repoFromDist.appendingPathComponent(".venv/bin/python").path)
            candidates.append(home.appendingPathComponent("workspace/sotto/.venv/bin/python").path)
            candidates.append(home.appendingPathComponent("projects/sotto/.venv/bin/python").path)
            let cfgURL = sottoHome.appendingPathComponent("config.json")
            if let data = try? Data(contentsOf: cfgURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let asrBin = obj["asr_binary"] as? String
            {
                let repo = URL(fileURLWithPath: asrBin).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                candidates.append(repo.appendingPathComponent(".venv/bin/python").path)
            }
            pythonPath = candidates.first(where: { fm.isExecutableFile(atPath: $0) })
        }

        guard let resolvedPython = pythonPath else {
            throw NSError(
                domain: "SottoDaemon",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not locate Sotto Python runtime. Reinstall Sotto.app or run `sotto up`."]
            )
        }

        let logPath = sottoHome.appendingPathComponent("sottod.log").path
        if !fm.fileExists(atPath: logPath) {
            fm.createFile(atPath: logPath, contents: nil)
        }
        let logHandle = FileHandle(forWritingAtPath: logPath)
        logHandle?.seekToEndOfFile()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: resolvedPython)
        proc.arguments = ["-m", "sotto.daemon", "--log-file", logPath]
        proc.environment = env
        proc.standardOutput = logHandle
        proc.standardError = logHandle
        proc.standardInput = FileHandle.nullDevice
        try proc.run()
    }
}
