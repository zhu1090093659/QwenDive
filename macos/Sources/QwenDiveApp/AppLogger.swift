import Foundation

/// Thread-safe file + memory logger with credential redaction and a 2 MB size cap.
final class AppLogger {
    private let lock = NSLock()
    private let logURL: URL
    private var fileHandle: FileHandle?
    private var tokenRegex: NSRegularExpression?
    private var sensitiveTokens: [String] = []
    private var memoryEntries: [LogEntry] = []
    private let fullDateFormatter: DateFormatter
    private let shortDateFormatter: DateFormatter
    private weak var appState: AppState?

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        logURL = home.appendingPathComponent(".qwendive/logs/macos_app.log")
        fullDateFormatter = DateFormatter()
        fullDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        fullDateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        shortDateFormatter = DateFormatter()
        shortDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        shortDateFormatter.dateFormat = "HH:mm:ss"
        tokenRegex = try? NSRegularExpression(pattern: "(?i)token=[^&\\s]+", options: [])

        lock.lock()
        defer { lock.unlock() }
        openLogFileLocked()
        trimIfNeededLocked()
    }

    func attach(appState: AppState, extraSensitiveTokens: [String]) {
        lock.lock()
        self.appState = appState
        self.sensitiveTokens = extraSensitiveTokens.filter { $0.count >= 4 }
        lock.unlock()
    }

    var logFilePath: String { logURL.path }

    func log(_ message: String) {
        let now = Date()
        lock.lock()
        let clean = redactLocked(message)
        let fullLine = fullDateFormatter.string(from: now) + " " + clean + "\n"
        let shortEntry = LogEntry(timeText: shortDateFormatter.string(from: now), message: clean)
        memoryEntries.append(shortEntry)
        if memoryEntries.count > 300 {
            memoryEntries.removeFirst(memoryEntries.count - 300)
        }
        writeLineLocked(fullLine)
        let state = appState
        lock.unlock()

        NSLog("[QwenDive] %@", clean)
        state?.appendLog(shortEntry)
    }

    func flush() {
        lock.lock()
        fileHandle?.synchronizeFile()
        lock.unlock()
    }

    private func redactLocked(_ raw: String) -> String {
        var s = raw
        if let regex = tokenRegex {
            let range = NSRange(s.startIndex..., in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: "token=<redacted>")
        }
        for token in sensitiveTokens where !token.isEmpty {
            if s.contains(token) {
                s = s.replacingOccurrences(of: token, with: "<redacted>")
            }
        }
        return s
    }

    private func openLogFileLocked() {
        let dir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        fileHandle = try? FileHandle(forWritingTo: logURL)
        _ = fileHandle?.seekToEndOfFile()
    }

    private func writeLineLocked(_ line: String) {
        guard let handle = fileHandle else {
            openLogFileLocked()
            fileHandle?.seekToEndOfFile()
            fileHandle?.write(Data(line.utf8))
            return
        }
        trimIfNeededLocked()
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        if line.contains("[SMOKE]") || line.contains("App 正在退出") {
            handle.synchronizeFile()
        }
    }

    private func trimIfNeededLocked() {
        guard let handle = fileHandle else { return }
        let size = handle.seekToEndOfFile()
        guard size > 2 * 1024 * 1024 else { return }
        guard let data = try? Data(contentsOf: logURL), data.count > 16 else { return }
        var tail = data.suffix(data.count / 2)
        if let nl = tail.firstIndex(of: UInt8(ascii: "\n")) {
            tail = tail.suffix(from: tail.index(after: nl))
        }
        handle.closeFile()
        FileManager.default.createFile(atPath: logURL.path, contents: Data(tail), attributes: [.posixPermissions: 0o600])
        fileHandle = try? FileHandle(forWritingTo: logURL)
        _ = fileHandle?.seekToEndOfFile()
    }
}
