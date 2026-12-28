import Foundation

/// Timestamped logging to stderr. `info` always prints; `debug` only with AIRTAP_DEBUG set or `isDebugEnabled`.
public enum Log {
    public nonisolated(unsafe) static var isDebugEnabled = ProcessInfo.processInfo.environment["AIRTAP_DEBUG"] != nil
    public nonisolated(unsafe) static var sink: ((String) -> Void)?
    private static let queue = DispatchQueue(label: "airtap.log")
    private static let epoch = ProcessInfo.processInfo.systemUptime

    public static func info(_ category: String, _ message: @autoclosure () -> String) {
        emit(category, message())
    }

    public static func debug(_ category: String, _ message: () -> String) {
        guard isDebugEnabled else { return }
        emit(category, message())
    }

    /// A sink that appends to `url` and moves a log over `maxBytes` aside to `<url>.1`, so the previous one stays readable.
    /// Lines must be handed over one at a time, as `Log` does.
    public static func fileSink(url: URL, maxBytes: Int) -> (String) -> Void {
        let manager = FileManager.default
        var size = (try? manager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        var handle: FileHandle?
        return { line in
            if size > maxBytes {
                try? handle?.close()
                handle = nil
                let rotated = url.appendingPathExtension("1")
                try? manager.removeItem(at: rotated)
                try? manager.moveItem(at: url, to: rotated)
                size = 0
            }
            if handle == nil {
                if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
                handle = try? FileHandle(forWritingTo: url)
                _ = try? handle?.seekToEnd()
            }
            let data = Data((line + "\n").utf8)
            // The throwing call: the older `write(_:)` raises an exception Swift cannot catch when the disk is full.
            try? handle?.write(contentsOf: data)
            size += data.count
        }
    }

    /// For a log that outlives the run, where seconds since the start do not say when something happened.
    public static func dated(_ line: String, at date: Date = Date(), in timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return "\(formatter.string(from: date)) \(line)"
    }

    public static func writeToStandardError(_ line: String) {
        try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
    }

    /// Blocks until queued lines are written; used before exiting and in tests.
    public static func flush() { queue.sync {} }

    private static func emit(_ category: String, _ message: String) {
        let elapsed = ProcessInfo.processInfo.systemUptime - epoch
        let line = String(format: "%9.3f [%@] %@", elapsed, category, message)
        queue.async {
            if let sink { sink(line) } else { writeToStandardError(line) }
        }
    }
}
