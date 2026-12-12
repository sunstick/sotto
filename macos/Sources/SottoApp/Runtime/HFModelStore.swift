import Foundation

/// Resolves locally cached HuggingFace models (reusing `~/.cache/huggingface/hub/` if present)
/// or downloads missing model files directly over HTTPS without Python or `huggingface_hub`.
///
/// Guarantees:
/// - In-flight download deduplication per repo / GGUF key (no concurrent races across actor awaits)
/// - Completion sentinel (`.sotto_complete`) so partial multi-file downloads are never mistaken as complete
/// - Proper `withTaskCancellationHandler` propagation to `URLSessionDownloadTask`
actor HFModelStore {
    private let session: URLSession
    private var inFlightDirs: [String: Task<URL, Error>] = [:]
    private var inFlightGGUFs: [String: Task<URL, Error>] = [:]

    private static let completeMarkerFile = ".sotto_complete"

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 3600
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - MLX Directory Repo (e.g. `mlx-community/Qwen3-ASR-1.7B-4bit`)

    func resolveModelDirectory(
        repo: String,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> URL {
        if let existing = inFlightDirs[repo] {
            return try await existing.value
        }

        let task = Task<URL, Error> {
            try await self.performResolveModelDirectory(repo: repo, onStatus: onStatus)
        }
        inFlightDirs[repo] = task
        do {
            let url = try await task.value
            inFlightDirs.removeValue(forKey: repo)
            return url
        } catch {
            inFlightDirs.removeValue(forKey: repo)
            throw error
        }
    }

    private func performResolveModelDirectory(
        repo: String,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> URL {
        let fm = FileManager.default
        let expanded = (repo as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }

        // 1. Reuse existing Python huggingface_hub cache if verified complete (0 bytes redownload)
        if let existing = findExistingHFCacheSnapshot(repo: repo) {
            return existing
        }

        // 2. Check Sotto's native model directory (`~/.sotto/models/<org>--<name>/`)
        let localDir = nativeRepoDir(for: repo)
        if isCompleteNativeModelDir(localDir) {
            return localDir
        }

        // 3. Download all missing repo files from HuggingFace Hub API
        try Task.checkCancellation()
        try fm.createDirectory(at: localDir, withIntermediateDirectories: true)
        onStatus?("Fetching file list for \(shortRepoName(repo))…")

        let files = try await listRepoFiles(repo: repo)
        let needed = files.filter { shouldDownloadRepoFile($0) }
        guard !needed.isEmpty else {
            throw NSError(
                domain: "SottoModelStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No model files found in HuggingFace repo \(repo)."]
            )
        }

        for (idx, filename) in needed.enumerated() {
            try Task.checkCancellation()
            let dest = localDir.appendingPathComponent(filename)
            if fm.fileExists(atPath: dest.path) {
                continue
            }
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let label = "Downloading \(shortRepoName(repo)) (\(idx + 1)/\(needed.count)): \(filename)"
            onStatus?(label)
            try await downloadHFFile(repo: repo, filename: filename, to: dest) { statusText in
                onStatus?(statusText)
            }
        }

        // Atomically record completion marker only after every required file succeeded
        let markerURL = localDir.appendingPathComponent(Self.completeMarkerFile)
        try Data("ok\n".utf8).write(to: markerURL, options: .atomic)
        return localDir
    }

    // MARK: - Single GGUF File

    func resolveGGUFFile(
        repo: String,
        filename: String,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> URL {
        let key = "\(repo)::\(filename)"
        if let existing = inFlightGGUFs[key] {
            return try await existing.value
        }

        let task = Task<URL, Error> {
            try await self.performResolveGGUFFile(repo: repo, filename: filename, onStatus: onStatus)
        }
        inFlightGGUFs[key] = task
        do {
            let url = try await task.value
            inFlightGGUFs.removeValue(forKey: key)
            return url
        } catch {
            inFlightGGUFs.removeValue(forKey: key)
            throw error
        }
    }

    private func performResolveGGUFFile(
        repo: String,
        filename: String,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> URL {
        let fm = FileManager.default
        let expanded = (filename as NSString).expandingTildeInPath
        if fm.fileExists(atPath: expanded) {
            return URL(fileURLWithPath: expanded)
        }

        // 1. Check existing HF cache snapshot for the specific GGUF file
        if let snap = findExistingHFCacheSnapshot(repo: repo, requiredFile: filename) {
            let candidate = snap.appendingPathComponent(filename)
            if isNonTrivialFile(candidate) {
                return candidate
            }
        }

        // 2. Check Sotto native GGUF directory (`~/.sotto/models/gguf/<filename>`)
        let ggufDir = SottoConfig.modelsDir.appendingPathComponent("gguf", isDirectory: true)
        let dest = ggufDir.appendingPathComponent(filename)
        if isNonTrivialFile(dest) {
            return dest
        }

        try Task.checkCancellation()
        try fm.createDirectory(at: ggufDir, withIntermediateDirectories: true)
        onStatus?("Downloading \(filename)…")
        try await downloadHFFile(repo: repo, filename: filename, to: dest) { statusText in
            onStatus?(statusText)
        }
        return dest
    }

    // MARK: - Cache Inspection Helpers

    private func hfHubRoot() -> URL {
        if let env = ProcessInfo.processInfo.environment["HF_HUB_CACHE"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let env = ProcessInfo.processInfo.environment["HF_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("hub", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    private func findExistingHFCacheSnapshot(repo: String, requiredFile: String? = nil) -> URL? {
        let fm = FileManager.default
        let safeFolder = "models--" + repo.replacingOccurrences(of: "/", with: "--")
        let repoRoot = hfHubRoot().appendingPathComponent(safeFolder, isDirectory: true)
        let snapshotsDir = repoRoot.appendingPathComponent("snapshots", isDirectory: true)

        func matches(_ dir: URL) -> Bool {
            if let requiredFile {
                return isNonTrivialFile(dir.appendingPathComponent(requiredFile))
            }
            return isCompleteHFSnapshotDir(dir)
        }

        // Prefer refs/main commit hash if present AND verified complete
        let refMain = repoRoot.appendingPathComponent("refs/main")
        if let hash = try? String(contentsOf: refMain, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !hash.isEmpty
        {
            let snap = snapshotsDir.appendingPathComponent(hash, isDirectory: true)
            if matches(snap) {
                return snap
            }
        }

        // Otherwise pick the first complete snapshot directory
        guard let entries = try? fm.contentsOfDirectory(
            at: snapshotsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return entries.first(where: matches)
    }

    private func nativeRepoDir(for repo: String) -> URL {
        let safe = repo.replacingOccurrences(of: "/", with: "--")
        return SottoConfig.modelsDir.appendingPathComponent(safe, isDirectory: true)
    }

    private func isCompleteNativeModelDir(_ dir: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent(Self.completeMarkerFile).path) else {
            return false
        }
        return isCompleteHFSnapshotDir(dir)
    }

    private func isCompleteHFSnapshotDir(_ dir: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            return false
        }
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
        let hasWeights = items.contains(where: { $0.hasSuffix(".safetensors") })
        let hasTokenizer = items.contains(where: {
            $0 == "tokenizer.json" || $0 == "tokenizer_config.json" || $0 == "vocab.json"
        })
        guard hasWeights && hasTokenizer else { return false }

        // If sharded index exists, ensure all referenced shards exist
        let indexURL = dir.appendingPathComponent("model.safetensors.index.json")
        if let indexData = try? Data(contentsOf: indexURL),
           let obj = (try? JSONSerialization.jsonObject(with: indexData)) as? [String: Any],
           let weightMap = obj["weight_map"] as? [String: String]
        {
            let requiredShards = Set(weightMap.values)
            for shard in requiredShards {
                if !fm.fileExists(atPath: dir.appendingPathComponent(shard).path) {
                    return false
                }
            }
        }
        return true
    }

    private func isNonTrivialFile(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path),
              let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber
        else {
            return false
        }
        return size.int64Value > 1_000_000
    }

    private func shouldDownloadRepoFile(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.hasPrefix(".") || lower == "readme.md" || lower == "license" || lower == "license.txt" {
            return false
        }
        if lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".gif") {
            return false
        }
        return true
    }

    private func listRepoFiles(repo: String) async throws -> [String] {
        let endpoint = hfEndpoint()
        guard let url = URL(string: "\(endpoint)/api/models/\(repo)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        addHFAuthHeader(to: &req)
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw NSError(
                domain: "SottoModelStore",
                code: status,
                userInfo: [NSLocalizedDescriptionKey: "Failed to query HuggingFace repo \(repo) (HTTP \(status))."]
            )
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let siblings = obj["siblings"] as? [[String: Any]]
        else {
            return []
        }
        return siblings.compactMap { $0["rfilename"] as? String }
    }

    private func downloadHFFile(
        repo: String,
        filename: String,
        to dest: URL,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws {
        let endpoint = hfEndpoint()
        let encodedPath = filename
            .split(separator: "/")
            .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        guard let url = URL(string: "\(endpoint)/\(repo)/resolve/main/\(encodedPath)") else {
            throw URLError(.badURL)
        }

        var req = URLRequest(url: url)
        addHFAuthHeader(to: &req)

        let displayName = filename.split(separator: "/").last.map(String.init) ?? filename
        let downloader = FastFileDownloader(displayName: displayName, destURL: dest, onProgress: onProgress)
        try await downloader.download(request: req)
    }

    private func hfEndpoint() -> String {
        if let env = ProcessInfo.processInfo.environment["HF_ENDPOINT"], !env.isEmpty {
            return env.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return "https://huggingface.co"
    }

    private func addHFAuthHeader(to req: inout URLRequest) {
        if let token = ProcessInfo.processInfo.environment["HF_TOKEN"] ?? ProcessInfo.processInfo.environment["HUGGING_FACE_HUB_TOKEN"],
           !token.isEmpty
        {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    private nonisolated func shortRepoName(_ repo: String) -> String {
        repo.split(separator: "/").last.map(String.init) ?? repo
    }
}

/// High-throughput zero-copy disk downloader backed by `URLSessionDownloadTask`
/// with full Swift structured-concurrency cancellation support.
private final class FastFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let displayName: String
    private let destURL: URL
    private let onProgress: @Sendable (String) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var activeTask: URLSessionDownloadTask?
    private var activeSession: URLSession?
    private var lastReportedPct = -1
    private var completed = false
    private let lock = NSLock()

    init(displayName: String, destURL: URL, onProgress: @escaping @Sendable (String) -> Void) {
        self.displayName = displayName
        self.destURL = destURL
        self.onProgress = onProgress
    }

    func download(request: URLRequest) async throws {
        try Task.checkCancellation()

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 3600
        let dlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        defer { dlSession.finishTasksAndInvalidate() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                if completed {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.continuation = cont
                self.activeSession = dlSession
                let task = dlSession.downloadTask(with: request)
                self.activeTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancelActiveDownload()
        }
    }

    private func cancelActiveDownload() {
        lock.lock()
        let task = activeTask
        let sess = activeSession
        activeTask = nil
        activeSession = nil
        let cont = completed ? nil : continuation
        completed = true
        continuation = nil
        lock.unlock()

        task?.cancel()
        sess?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<Void, Error>) {
        lock.lock()
        guard !completed, let cont = continuation else {
            lock.unlock()
            return
        }
        completed = true
        continuation = nil
        activeTask = nil
        activeSession = nil
        lock.unlock()
        cont.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let writtenMB = Double(totalBytesWritten) / (1024 * 1024)
        if totalBytesExpectedToWrite > 0 {
            let totalMB = Double(totalBytesExpectedToWrite) / (1024 * 1024)
            let pct = Int(min(100, (Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) * 100))
            if pct != lastReportedPct {
                lastReportedPct = pct
                onProgress(String(format: "Downloading %@ (%d%% · %.0f/%.0f MB)", displayName, pct, writtenMB, totalMB))
            }
        } else {
            onProgress(String(format: "Downloading %@ (%.0f MB)", displayName, writtenMB))
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            finish(with: .failure(NSError(
                domain: "SottoModelStore",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Failed to download \(displayName) (HTTP \(http.statusCode))."]
            )))
            return
        }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.moveItem(at: location, to: destURL)
            finish(with: .success(()))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(with: .failure(error))
        }
    }
}
