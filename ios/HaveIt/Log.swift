import Foundation
#if canImport(Darwin)
import Darwin
#endif

// Crash + breadcrumb logging (v0.2, after the beta-6 unzip crash Lazura
// couldn't find logs for). Everything lands in Documents/HaveIt-log.txt,
// visible in Files -> HaveIt, and in Settings -> Crash Logs in-app.
// Uncaught exceptions and fatal signals append a crash block + drop a
// marker file so the next launch can surface it.

enum HaveLog {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }
    static var logURL: URL { documents.appendingPathComponent("HaveIt-log.txt") }
    static var crashMarkerURL: URL {
        documents.appendingPathComponent("HaveIt-crash-marker.txt")
    }
    static var crashPending: Bool {
        FileManager.default.fileExists(atPath: crashMarkerURL.path)
    }

    private static let queue = DispatchQueue(label: "haveit.log")
    private static var lastBreadcrumb = ""
    private static var installed = false

    static func install() {
        queue.sync {
            guard !installed else { return }
            installed = true
            prepareSignalPaths()
            NSSetUncaughtExceptionHandler { exception in
                HaveLog.writeCrashBlock(
                    title: "UNCAUGHT EXCEPTION \(exception.name.rawValue)",
                    detail: "\(exception.reason ?? "no reason")\n"
                        + exception.callStackSymbols.joined(separator: "\n"))
            }
            for sig in [SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
                signal(sig, haveItSignalHandler)
            }
        }
        log("HaveIt v0.2 launched")
        if crashPending {
            log("Previous session crashed — marker present (see crash block above)")
        }
    }

    static func log(_ message: String) {
        queue.async { append(message) }
    }

    /// Breadcrumb = log line + remembered as "last operation" for crashes.
    static func breadcrumb(_ message: String) {
        queue.async {
            lastBreadcrumb = message
            append(message)
        }
    }

    static func readLog() -> String {
        queue.sync {
            (try? String(contentsOf: logURL, encoding: .utf8))
                ?? "No log yet. Operations and crashes will appear here."
        }
    }

    static func clear() {
        queue.sync {
            try? FileManager.default.removeItem(at: logURL)
            try? FileManager.default.removeItem(at: crashMarkerURL)
            append("Log cleared")
        }
    }

    static func clearCrashMarker() {
        queue.sync { try? FileManager.default.removeItem(at: crashMarkerURL) }
    }

    // MARK: Internals (call on queue, except crash paths)

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: Date())
    }

    private static func append(_ message: String) {
        let line = "[\(timestamp())] \(message)\n"
        rotateIfNeeded()
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.synchronize()
        } else {
            try? Data(line.utf8).write(to: logURL)
        }
    }

    private static func rotateIfNeeded() {
        let size = (try? logURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 512 * 1024,
              let data = try? Data(contentsOf: logURL) else { return }
        // Keep the newest half.
        let tail = data.suffix(256 * 1024)
        try? Data(tail).write(to: logURL)
    }

    fileprivate static func writeCrashBlock(title: String, detail: String) {
        let block = "\n===== CRASH [\(timestamp())] \(title) =====\n"
            + "Last operation: \(lastBreadcrumb)\n\(detail)\n"
            + "===== END CRASH =====\n"
        if let handle = try? FileHandle(forWritingTo: logURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(block.utf8))
            try? handle.synchronize()
            try? handle.close()
        } else {
            try? Data(block.utf8).write(to: logURL)
        }
        try? Data(block.utf8).write(to: crashMarkerURL)
    }
}

// MARK: Fatal-signal capture (async-signal-safe-ish: precomputed C paths,
// open/write/close only, then re-raise with the default handler).

private var crashLogPathBuffer: UnsafeMutablePointer<CChar>?
private var crashMarkerPathBuffer: UnsafeMutablePointer<CChar>?

private func prepareSignalPaths() {
    func buffer(for url: URL) -> UnsafeMutablePointer<CChar> {
        let bytes = Array(url.path.utf8CString)
        let pointer = UnsafeMutablePointer<CChar>.allocate(capacity: bytes.count)
        pointer.initialize(from: bytes, count: bytes.count)
        return pointer
    }
    crashLogPathBuffer = buffer(for: HaveLog.logURL)
    crashMarkerPathBuffer = buffer(for: HaveLog.crashMarkerURL)
}

private func haveItSignalHandler(_ sig: Int32) {
    // Static message; patch in the signal number digits.
    var message: [UInt8] = Array(
        "\n===== CRASH (fatal signal 00) — see last breadcrumb above =====\n".utf8)
    let digitIndex = message.count - 40 // position of the two zeros
    if digitIndex >= 0, digitIndex + 1 < message.count {
        message[digitIndex] = UInt8(ascii: "0") + UInt8(max(0, min(9, sig / 10)))
        message[digitIndex + 1] = UInt8(ascii: "0") + UInt8(max(0, min(9, sig % 10)))
    }
    for path in [crashLogPathBuffer, crashMarkerPathBuffer] {
        guard let path else { continue }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            message.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    _ = write(fd, base, buffer.count)
                }
            }
            close(fd)
        }
    }
    signal(sig, SIG_DFL)
    raise(sig)
}
