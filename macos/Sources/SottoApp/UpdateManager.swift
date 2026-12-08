import AppKit
import CryptoKit
import Foundation

struct AppReleaseInfo: Equatable {
    let tagName: String
    let version: String
    let title: String
    let releaseNotes: String
    let htmlURL: URL
    let dmgURL: URL?
    let dmgName: String?
    let dmgSize: Int64?
    let sha256URL: URL?
}

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate(checkedAt: Date)
    case available(AppReleaseInfo)
    case downloading(release: AppReleaseInfo, progress: Double, receivedMB: Double, totalMB: Double)
    case installing(release: AppReleaseInfo, stage: String)
    case failed(message: String, release: AppReleaseInfo?)
}

/// Checks GitHub Releases for newer versions of Sotto and performs verified 1-click DMG upgrades.
@MainActor
final class UpdateManager: ObservableObject {
    @Published var state: UpdateState = .idle
    @Published var bannerDismissedVersion: String?

    let repoOwner: String
    let repoName: String
    let currentVersion: String

    private var periodicTimer: Timer?
    private var initialCheckTask: Task<Void, Never>?
    private var activeDownload: DMGDownloader?

    init(
        repoOwner: String = "sunstick",
        repoName: String = "sotto",
        currentVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    ) {
        self.repoOwner = repoOwner
        self.repoName = repoName
        self.currentVersion = currentVersion
    }

    var shouldShowBanner: Bool {
        switch state {
        case .available(let info):
            return bannerDismissedVersion != info.version
        case .downloading, .installing, .failed:
            return true
        case .idle, .checking, .upToDate:
            return false
        }
    }

    func startPeriodicChecks() {
        initialCheckTask?.cancel()
        initialCheckTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000) // 5s after launch
            guard !Task.isCancelled else { return }
            await self?.checkForUpdates(userInitiated: false)
        }

        periodicTimer?.invalidate()
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.checkForUpdates(userInitiated: false)
            }
        }
    }

    func dismissBanner(for version: String) {
        bannerDismissedVersion = version
    }

    func cancelDownload() {
        if case .downloading(let release, _, _, _) = state {
            activeDownload?.cancel()
            activeDownload = nil
            state = .available(release)
        }
    }

    // MARK: - Release Check

    func checkForUpdates(userInitiated: Bool) async {
        switch state {
        case .checking, .downloading, .installing:
            return
        default:
            break
        }

        if userInitiated {
            bannerDismissedVersion = nil
            state = .checking
        }

        do {
            let latest = try await fetchLatestRelease()
            if Self.isNewerVersion(latest.version, than: currentVersion) {
                if userInitiated {
                    bannerDismissedVersion = nil
                }
                state = .available(latest)
            } else if userInitiated {
                state = .upToDate(checkedAt: Date())
            } else {
                if case .available = state {
                    state = .idle
                }
            }
        } catch {
            if userInitiated {
                state = .failed(message: "Update check failed: \(error.localizedDescription)", release: nil)
            }
        }
    }

    private func fetchLatestRelease() async throws -> AppReleaseInfo {
        let url = URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Sotto/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard http.statusCode == 200 else {
            throw NSError(
                domain: "SottoUpdater",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "GitHub API returned HTTP \(http.statusCode)."]
            )
        }

        let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        guard let htmlURL = URL(string: dto.html_url) else {
            throw URLError(.badURL)
        }

        let dmgAsset = dto.assets.first(where: {
            $0.name.lowercased().hasSuffix(".dmg") && $0.name.lowercased().contains("arm64")
        }) ?? dto.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") })

        let shaAsset = dto.assets.first(where: {
            $0.name.lowercased().contains("sha256")
        })

        let cleanVersion = Self.normalizeVersion(dto.tag_name)
        return AppReleaseInfo(
            tagName: dto.tag_name,
            version: cleanVersion,
            title: dto.name?.isEmpty == false ? dto.name! : dto.tag_name,
            releaseNotes: dto.body ?? "",
            htmlURL: htmlURL,
            dmgURL: dmgAsset.flatMap { URL(string: $0.browser_download_url) },
            dmgName: dmgAsset?.name,
            dmgSize: dmgAsset?.size,
            sha256URL: shaAsset.flatMap { URL(string: $0.browser_download_url) }
        )
    }

    // MARK: - 1-Click Upgrade

    func upgrade(to release: AppReleaseInfo, beforeRestart: () async -> Void) async {
        guard let dmgURL = release.dmgURL, let dmgName = release.dmgName else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }

        let fm = FileManager.default
        let cacheRoot = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.sunstick.sotto/updates", isDirectory: true)
        let dmgPath = cacheRoot.appendingPathComponent(dmgName)
        let stageDir = cacheRoot.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)

        do {
            try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
            try? fm.removeItem(at: dmgPath)

            // 1. Download DMG with progress
            let expectedMB = Double(release.dmgSize ?? 0) / (1024 * 1024)
            state = .downloading(release: release, progress: 0, receivedMB: 0, totalMB: expectedMB)

            let downloader = DMGDownloader()
            self.activeDownload = downloader
            defer { self.activeDownload = nil }

            let downloadedFile = try await downloader.download(from: dmgURL, to: dmgPath) { [weak self] received, total in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let effTotal = total > 0 ? total : (release.dmgSize ?? 0)
                    let pct = effTotal > 0 ? min(1.0, max(0.0, Double(received) / Double(effTotal))) : 0.0
                    self.state = .downloading(
                        release: release,
                        progress: pct,
                        receivedMB: Double(received) / (1024 * 1024),
                        totalMB: Double(effTotal) / (1024 * 1024)
                    )
                }
            }

            // 2. Verify SHA-256 if SHA256SUMS.txt is published
            if let shaURL = release.sha256URL {
                state = .installing(release: release, stage: "Verifying checksum…")
                try await verifySHA256(fileURL: downloadedFile, dmgName: dmgName, shaURL: shaURL)
            }

            // 3. Mount DMG and stage Sotto.app
            state = .installing(release: release, stage: "Mounting disk image…")
            let stagedApp = try await Task.detached(priority: .userInitiated) {
                try Self.extractAppFromDMG(dmgURL: downloadedFile, stageDir: stageDir)
            }.value

            // Preserve local "Sotto Dev" signing when upgrading a dev-signed install with an ad-hoc release
            let currentAppURL = Self.targetAppBundleURL()
            if Self.hasSigningAuthority("Sotto Dev", at: currentAppURL),
               Self.isAdHocSigned(at: stagedApp)
            {
                state = .installing(release: release, stage: "Preserving local signing…")
                Self.resignWithLocalDevIdentity(appURL: stagedApp)
            }

            // 4. Gracefully shut down sottod so the new version starts its updated runtime
            state = .installing(release: release, stage: "Restarting Sotto…")
            await beforeRestart()

            // 5. Atomically swap target .app and relaunch
            try Self.launchSwapAndRelaunch(
                stagedAppURL: stagedApp,
                targetAppURL: currentAppURL,
                cleanupDir: cacheRoot
            )

            NSApplication.shared.terminate(nil)
        } catch is CancellationError {
            state = .available(release)
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            state = .available(release)
        } catch {
            try? fm.removeItem(at: stageDir)
            state = .failed(message: error.localizedDescription, release: release)
        }
    }

    // MARK: - Verification & Staging Helpers

    private func verifySHA256(fileURL: URL, dmgName: String, shaURL: URL) async throws {
        var req = URLRequest(url: shaURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("Sotto/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8)
        else {
            throw NSError(
                domain: "SottoUpdater",
                code: -10,
                userInfo: [NSLocalizedDescriptionKey: "Failed to fetch SHA256SUMS.txt for verification."]
            )
        }

        guard let expectedHash = Self.parseExpectedSHA256(from: text, fileName: dmgName) else {
            throw NSError(
                domain: "SottoUpdater",
                code: -11,
                userInfo: [NSLocalizedDescriptionKey: "Could not find \(dmgName) entry in SHA256SUMS.txt."]
            )
        }

        let actualHash = try await Task.detached(priority: .userInitiated) {
            try Self.sha256Hex(of: fileURL)
        }.value

        guard actualHash.lowercased() == expectedHash.lowercased() else {
            throw NSError(
                domain: "SottoUpdater",
                code: -12,
                userInfo: [NSLocalizedDescriptionKey: "Downloaded DMG failed SHA-256 checksum verification."]
            )
        }
    }

    nonisolated static func parseExpectedSHA256(from sumsText: String, fileName: String) -> String? {
        let lines = sumsText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        for line in lines {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { continue }
            let hash = String(parts[0])
            let name = String(parts.last!).trimmingCharacters(in: CharacterSet(charactersIn: "*"))
            if hash.count == 64, name == fileName || name.hasSuffix("/\(fileName)") {
                return hash
            }
        }
        // Fallback if SHA256SUMS.txt contains a single hash entry
        if lines.count == 1, let first = lines.first?.split(whereSeparator: \.isWhitespace).first, first.count == 64 {
            return String(first)
        }
        return nil
    }

    nonisolated private static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            guard !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func extractAppFromDMG(dmgURL: URL, stageDir: URL) throws -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: stageDir)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)

        let attachOut = try runProcess(
            "/usr/bin/hdiutil",
            arguments: ["attach", dmgURL.path, "-nobrowse", "-readonly", "-noverify", "-plist"]
        )
        guard let plist = try PropertyListSerialization.propertyList(from: attachOut, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first
        else {
            throw NSError(
                domain: "SottoUpdater",
                code: -20,
                userInfo: [NSLocalizedDescriptionKey: "Failed to mount update disk image."]
            )
        }

        defer {
            _ = try? runProcess("/usr/bin/hdiutil", arguments: ["detach", mountPoint, "-quiet"])
        }

        let mountURL = URL(fileURLWithPath: mountPoint, isDirectory: true)
        let contents = try fm.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: nil)
        guard let sourceApp = contents.first(where: { $0.lastPathComponent == "Sotto.app" })
            ?? contents.first(where: { $0.pathExtension == "app" })
        else {
            throw NSError(
                domain: "SottoUpdater",
                code: -21,
                userInfo: [NSLocalizedDescriptionKey: "No Sotto.app bundle found inside the downloaded DMG."]
            )
        }

        // Sanity-check bundle identifier before staging
        let infoPlistURL = sourceApp.appendingPathComponent("Contents/Info.plist")
        if let infoData = try? Data(contentsOf: infoPlistURL),
           let info = try? PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
           let bundleID = info["CFBundleIdentifier"] as? String,
           bundleID != "com.sunstick.sotto"
        {
            throw NSError(
                domain: "SottoUpdater",
                code: -22,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected bundle identifier (\(bundleID)) in update image."]
            )
        }

        let stagedApp = stageDir.appendingPathComponent("Sotto.app", isDirectory: true)
        // Use ditto to preserve symlinks, permissions, and bundled Python framework layout
        _ = try runProcess("/usr/bin/ditto", arguments: [sourceApp.path, stagedApp.path])
        // Clear quarantine flag so macOS doesn't block relaunch
        _ = try? runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", stagedApp.path])

        return stagedApp
    }

    nonisolated private static func targetAppBundleURL() -> URL {
        let current = Bundle.main.bundleURL
        if current.pathExtension == "app" {
            return current
        }
        return URL(fileURLWithPath: "/Applications/Sotto.app", isDirectory: true)
    }

    nonisolated private static func hasSigningAuthority(_ authority: String, at appURL: URL) -> Bool {
        guard let output = try? runProcessCombiningStderr("/usr/bin/codesign", arguments: ["-dvv", appURL.path]),
              let text = String(data: output, encoding: .utf8)
        else { return false }
        return text.contains("Authority=\(authority)")
    }

    nonisolated private static func isAdHocSigned(at appURL: URL) -> Bool {
        guard let output = try? runProcessCombiningStderr("/usr/bin/codesign", arguments: ["-dvv", appURL.path]),
              let text = String(data: output, encoding: .utf8)
        else { return false }
        return text.contains("Signature=adhoc")
    }

    nonisolated private static func resignWithLocalDevIdentity(appURL: URL) {
        let entitlements = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>com.apple.security.device.audio-input</key>
            <true/>
        </dict>
        </plist>
        """
        let tmpEnt = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sotto-ent-\(ProcessInfo.processInfo.processIdentifier).plist")
        try? entitlements.write(to: tmpEnt, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmpEnt) }

        _ = try? runProcess(
            "/usr/bin/codesign",
            arguments: ["--force", "--options", "runtime", "--entitlements", tmpEnt.path, "--sign", "Sotto Dev", appURL.path]
        )
    }

    nonisolated private static func launchSwapAndRelaunch(
        stagedAppURL: URL,
        targetAppURL: URL,
        cleanupDir: URL
    ) throws {
        let fm = FileManager.default
        let parentDir = targetAppURL.deletingLastPathComponent()
        let oldPID = ProcessInfo.processInfo.processIdentifier

        if fm.isWritableFile(atPath: parentDir.path) {
            let scriptURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("sotto-swap-\(oldPID).sh")

            let script = """
            #!/bin/sh
            OLD_PID=\(oldPID)
            STAGED=\(shellQuote(stagedAppURL.path))
            TARGET=\(shellQuote(targetAppURL.path))
            BACKUP="${TARGET}.backup"
            CLEANUP=\(shellQuote(cleanupDir.path))

            # Wait up to 15s for the current Sotto process to exit cleanly
            i=0
            while kill -0 "$OLD_PID" 2>/dev/null && [ "$i" -lt 75 ]; do
              sleep 0.2
              i=$((i + 1))
            done

            rm -rf "$BACKUP"
            if [ -e "$TARGET" ]; then
              mv "$TARGET" "$BACKUP" || exit 1
            fi

            if mv "$STAGED" "$TARGET"; then
              rm -rf "$BACKUP"
              rm -rf "$CLEANUP"
            else
              [ -e "$BACKUP" ] && mv "$BACKUP" "$TARGET"
              exit 1
            fi

            /usr/bin/open "$TARGET"
            rm -f "$0"
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = [scriptURL.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.standardInput = FileHandle.nullDevice
            try proc.run()
        } else {
            // Target directory (e.g. restricted /Applications) needs admin authorization
            let cmd = """
            rm -rf \(shellQuote(targetAppURL.path + ".backup")) && \
            ( [ ! -e \(shellQuote(targetAppURL.path)) ] || mv \(shellQuote(targetAppURL.path)) \(shellQuote(targetAppURL.path + ".backup")) ) && \
            mv \(shellQuote(stagedAppURL.path)) \(shellQuote(targetAppURL.path)) && \
            rm -rf \(shellQuote(targetAppURL.path + ".backup"))
            """
            let escaped = cmd
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            _ = try runProcess(
                "/usr/bin/osascript",
                arguments: ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
            )
            try? fm.removeItem(at: cleanupDir)
            let relaunch = Process()
            relaunch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            relaunch.arguments = ["-n", targetAppURL.path]
            try relaunch.run()
        }
    }

    nonisolated private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated private static func runProcess(_ launchPath: String, arguments: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(
                domain: "SottoUpdater",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: (msg?.isEmpty == false ? msg! : "\(launchPath) failed (exit \(proc.terminationStatus))")]
            )
        }
        return outData
    }

    nonisolated private static func runProcessCombiningStderr(_ launchPath: String, arguments: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return data
    }

    // MARK: - Semver Comparison

    nonisolated static func normalizeVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    nonisolated static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        let cand = splitVersion(normalizeVersion(candidate))
        let curr = splitVersion(normalizeVersion(current))
        let count = max(cand.numbers.count, curr.numbers.count)
        for i in 0..<count {
            let a = i < cand.numbers.count ? cand.numbers[i] : 0
            let b = i < curr.numbers.count ? curr.numbers[i] : 0
            if a != b {
                return a > b
            }
        }
        // Equal numeric core: stable release > prerelease
        if cand.prerelease == nil, curr.prerelease != nil {
            return true
        }
        return false
    }

    nonisolated private static func splitVersion(_ version: String) -> (numbers: [Int], prerelease: String?) {
        let noBuild = version.split(separator: "+", maxSplits: 1).first.map(String.init) ?? version
        let parts = noBuild.split(separator: "-", maxSplits: 1)
        let core = String(parts[0])
        let pre = parts.count > 1 ? String(parts[1]) : nil
        let nums = core.split(separator: ".").map { Int($0) ?? 0 }
        return (nums, pre)
    }
}

// MARK: - GitHub API DTOs

private struct GitHubReleaseDTO: Decodable {
    let tag_name: String
    let name: String?
    let body: String?
    let html_url: String
    let assets: [GitHubAssetDTO]
}

private struct GitHubAssetDTO: Decodable {
    let name: String
    let size: Int64
    let browser_download_url: String
}

// MARK: - Streaming DMG Downloader

private final class DMGDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var destinationURL: URL?
    private var onProgress: ((Int64, Int64) -> Void)?
    private var continuation: CheckedContinuation<URL, Error>?
    private let lock = NSLock()

    func download(
        from url: URL,
        to destination: URL,
        onProgress: @escaping (Int64, Int64) -> Void
    ) async throws -> URL {
        self.destinationURL = destination
        self.onProgress = onProgress

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        self.session = session

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                self.continuation = cont
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                req.setValue("SottoUpdater", forHTTPHeaderField: "User-Agent")
                let task = session.downloadTask(with: req)
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        lock.lock()
        let t = task
        lock.unlock()
        t?.cancel()
    }

    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let sess = session
        session = nil
        task = nil
        lock.unlock()

        sess?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let dest = destinationURL else {
            finish(with: .failure(URLError(.cannotCreateFile)))
            return
        }
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(with: .failure(NSError(
                domain: "SottoUpdater",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Download failed with HTTP \(http.statusCode)."]
            )))
            return
        }
        do {
            let fm = FileManager.default
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: location, to: dest)
            finish(with: .success(dest))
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
