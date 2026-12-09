import Foundation

/// Tiny append-only log at ~/Library/Logs/AjazzBatteryMonitor.log for diagnosing
/// device behaviour. Trimmed to the last ~200 KB on launch.
enum Log {
    private static let url: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("AjazzBatteryMonitor.log")
    }()
    private static let queue = DispatchQueue(label: "ajazz-battery-monitor.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func trim() {
        queue.async {
            guard let data = try? Data(contentsOf: url), data.count > 200_000 else { return }
            try? data.suffix(100_000).write(to: url, options: .atomic)
        }
    }

    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        queue.async {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
