import Foundation

/// Runtime configuration stored in `~/.sotto/config.json`, compatible with existing Python configs.
struct SottoConfig: Sendable {
    var asrModelRepo: String = "mlx-community/Qwen3-ASR-1.7B-4bit"
    var asrCacheLimitMB: Int = 256
    var asrDecodeIntervalMS: Int = 250
    var asrFirstDecodeMS: Int = 300
    var asrMaxSegmentSeconds: Double = 25.0
    var asrShortUtteranceFullDecodeS: Double = 5.0

    // Stage-2 LLM: local llama-server (GGUF) or optional remote OpenAI-compatible API
    var llmGGUFRepo: String = "unsloth/Qwen3-4B-Instruct-2507-GGUF"
    var llmGGUFFile: String = "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
    var llmAPIBaseURL: String = ""
    var llmAPIKey: String = ""
    var llmAPIModel: String = ""
    var llmMaxTokens: Int = 384
    var llmCacheRAMMB: Int = 512

    // Idle auto-unload policy (seconds; 0 disables)
    var llmIdleUnloadS: Double = 600
    var asrIdleUnloadS: Double = 1200

    var defaultMode: String = "clean"
    var sampleRate: Int = 16_000
    var channels: Int = 1

    // Optional explicit binary overrides from config.json
    var configuredASRBinary: String?
    var configuredLlamaBinary: String?

    var usesRemoteLLMAPI: Bool {
        !llmAPIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var effectiveLLMDisplayModel: String {
        if usesRemoteLLMAPI {
            let m = llmAPIModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return m.isEmpty ? llmAPIBaseURL : m
        }
        return llmGGUFFile
            .replacingOccurrences(of: ".gguf", with: "", options: .caseInsensitive)
    }

    // MARK: - Paths

    static var sottoHome: URL {
        if let env = ProcessInfo.processInfo.environment["SOTTO_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".sotto", isDirectory: true)
    }

    static var dbURL: URL { sottoHome.appendingPathComponent("sotto.db") }
    static var configURL: URL { sottoHome.appendingPathComponent("config.json") }
    static var modelsDir: URL { sottoHome.appendingPathComponent("models", isDirectory: true) }

    // MARK: - Load / Save (preserving unknown keys for compatibility)

    static func load() -> SottoConfig {
        let fm = FileManager.default
        try? fm.createDirectory(at: sottoHome, withIntermediateDirectories: true)

        var cfg = SottoConfig()
        guard let data = try? Data(contentsOf: configURL),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            cfg.save()
            return cfg
        }

        if let v = dict["asr_model_repo"] as? String, !v.isEmpty { cfg.asrModelRepo = v }
        if let v = dict["asr_cache_limit_mb"] as? Int { cfg.asrCacheLimitMB = v }
        if let v = dict["asr_decode_interval_ms"] as? Int { cfg.asrDecodeIntervalMS = v }
        if let v = dict["asr_first_decode_ms"] as? Int { cfg.asrFirstDecodeMS = v }
        if let v = dict["asr_max_segment_seconds"] as? Double { cfg.asrMaxSegmentSeconds = v }
        else if let v = dict["asr_max_segment_seconds"] as? Int { cfg.asrMaxSegmentSeconds = Double(v) }
        if let v = dict["asr_short_utterance_full_decode_s"] as? Double { cfg.asrShortUtteranceFullDecodeS = v }
        else if let v = dict["asr_short_utterance_full_decode_s"] as? Int { cfg.asrShortUtteranceFullDecodeS = Double(v) }

        if let v = dict["llm_gguf_repo"] as? String, !v.isEmpty { cfg.llmGGUFRepo = v }
        if let v = dict["llm_gguf_file"] as? String, !v.isEmpty { cfg.llmGGUFFile = v }
        if let v = dict["llm_api_base_url"] as? String { cfg.llmAPIBaseURL = v }
        if let v = dict["llm_api_key"] as? String { cfg.llmAPIKey = v }
        if let v = dict["llm_api_model"] as? String { cfg.llmAPIModel = v }
        if let v = dict["llm_max_tokens"] as? Int { cfg.llmMaxTokens = v }
        if let v = dict["llm_cache_ram_mb"] as? Int { cfg.llmCacheRAMMB = v }
        else if let v = dict["llm_cache_limit_mb"] as? Int { cfg.llmCacheRAMMB = v }

        if let v = dict["llm_idle_unload_s"] as? Double { cfg.llmIdleUnloadS = v }
        else if let v = dict["llm_idle_unload_s"] as? Int { cfg.llmIdleUnloadS = Double(v) }
        if let v = dict["asr_idle_unload_s"] as? Double { cfg.asrIdleUnloadS = v }
        else if let v = dict["asr_idle_unload_s"] as? Int { cfg.asrIdleUnloadS = Double(v) }

        if let v = dict["default_mode"] as? String, !v.isEmpty { cfg.defaultMode = v }
        if let v = dict["sample_rate"] as? Int { cfg.sampleRate = v }
        if let v = dict["channels"] as? Int { cfg.channels = v }
        if let v = dict["asr_binary"] as? String, !v.isEmpty { cfg.configuredASRBinary = v }
        if let v = dict["llama_binary"] as? String, !v.isEmpty { cfg.configuredLlamaBinary = v }

        return cfg
    }

    func save() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.sottoHome, withIntermediateDirectories: true)

        var dict: [String: Any] = [:]
        if let existing = try? Data(contentsOf: Self.configURL),
           let parsed = (try? JSONSerialization.jsonObject(with: existing)) as? [String: Any]
        {
            dict = parsed
        }
        dict["asr_model_repo"] = asrModelRepo
        dict["asr_cache_limit_mb"] = asrCacheLimitMB
        dict["asr_decode_interval_ms"] = asrDecodeIntervalMS
        dict["asr_first_decode_ms"] = asrFirstDecodeMS
        dict["asr_max_segment_seconds"] = asrMaxSegmentSeconds
        dict["asr_short_utterance_full_decode_s"] = asrShortUtteranceFullDecodeS
        dict["llm_gguf_repo"] = llmGGUFRepo
        dict["llm_gguf_file"] = llmGGUFFile
        if !llmAPIBaseURL.isEmpty { dict["llm_api_base_url"] = llmAPIBaseURL }
        if !llmAPIKey.isEmpty { dict["llm_api_key"] = llmAPIKey }
        if !llmAPIModel.isEmpty { dict["llm_api_model"] = llmAPIModel }
        dict["llm_max_tokens"] = llmMaxTokens
        dict["llm_cache_ram_mb"] = llmCacheRAMMB
        dict["llm_idle_unload_s"] = Int(llmIdleUnloadS)
        dict["asr_idle_unload_s"] = Int(asrIdleUnloadS)
        dict["default_mode"] = defaultMode
        dict["sample_rate"] = sampleRate
        dict["channels"] = channels

        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
            var out = data
            out.append(0x0A)
            try? out.write(to: Self.configURL, options: .atomic)
        }
    }

    // MARK: - Bundled Native Runtime Binary Resolution

    func resolveASRBinary() -> URL? {
        resolveRuntimeBinary(
            name: "qwen3_asr_server",
            envVar: "SOTTO_ASR_BINARY",
            configuredPath: configuredASRBinary
        )
    }

    func resolveLlamaBinary() -> URL? {
        resolveRuntimeBinary(
            name: "llama-server",
            envVar: "SOTTO_LLAMA_BINARY",
            configuredPath: configuredLlamaBinary
        )
    }

    private func resolveRuntimeBinary(name: String, envVar: String, configuredPath: String?) -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []

        // Priority order:
        // 1. Explicit env var override (`SOTTO_ASR_BINARY` / `SOTTO_LLAMA_BINARY`)
        // 2. Bundled binary inside `Sotto.app/Contents/Resources/runtime/bin/`
        //    (intentionally preferred over legacy `config.json` paths pointing at old dev checkouts)
        // 3. `config.json` path override (fallback for unbundled dev builds)
        // 4. Local workspace / Homebrew fallbacks
        if let env = ProcessInfo.processInfo.environment[envVar], !env.isEmpty {
            candidates.append(env)
        }
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("runtime/bin/\(name)").path)
        }
        if let configuredPath, !configuredPath.isEmpty {
            candidates.append(configuredPath)
        }
        // 3. Development workspace fallbacks
        let home = fm.homeDirectoryForCurrentUser.path
        candidates.append("\(home)/workspace/sotto/.runtime/bin/\(name)")
        candidates.append("\(home)/projects/sotto/.runtime/bin/\(name)")
        candidates.append("/opt/homebrew/bin/\(name)")
        candidates.append("/usr/local/bin/\(name)")

        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }
}
