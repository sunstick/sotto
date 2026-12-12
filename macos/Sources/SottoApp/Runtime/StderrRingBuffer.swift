import Foundation

/// Bounded thread-safe ring buffer for capturing trailing stderr diagnostics from supervised binaries.
final class StderrRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let maxBytes: Int

    init(maxBytes: Int = 4096) {
        self.maxBytes = maxBytes
    }

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        if data.count > maxBytes {
            data = data.suffix(maxBytes)
        }
        lock.unlock()
    }

    func tail() -> String {
        lock.lock()
        let copy = data
        lock.unlock()
        return (String(data: copy, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
