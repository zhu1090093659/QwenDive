import Foundation

/// Thread-safe file + memory logger with credential redaction and a 2 MB size cap.
final class AppLogger {
    private let lock = NSLock()
    private let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".qwendive/logs/macos_app.log")
    private var fileHandle: FileHandle?
    private let tokenRegex = try? NSRegularExpression(pattern: "(?i)token=[^&\\s]+")
    private var sensitiveTokens: [String] = []
    private var memoryEntries: [LogEntry] = []
    private let fullDF: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f }()
    private let shortDF: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm:ss"; return f }()
    private weak var appState: AppState?

    init() {
        lock.lock(); defer { lock.unlock() }
        openLocked(); trimIfNeededLocked()
    }

    var logFilePath: String { logURL.path }

    func attach(appState: AppState, extraSensitiveTokens: [String]) {
        lock.lock()
        self.appState = appState
        self.sensitiveTokens = extraSensitiveTokens.filter { $0.count >= 4 }
        lock.unlock()
    }

    func log(_ message: String) {
        let now = Date()
        lock.lock()
        let clean = redactLocked(message)
        let line = "\(fullDF.string(from: now)) \(clean)\n"
        let entry = LogEntry(timeText: shortDF.string(from: now), message: clean)
        memoryEntries.append(entry)
        if memoryEntries.count > 300 { memoryEntries.removeFirst(memoryEntries.count - 300) }
        if fileHandle == nil { openLocked() }
        trimIfNeededLocked()
        fileHandle?.seekToEndOfFile()
        fileHandle?.write(Data(line.utf8))
        if line.contains("[SMOKE]") || line.contains("App 正在退出") { fileHandle?.synchronizeFile() }
        let state = appState
        lock.unlock()
        NSLog("[QwenDive] %@", clean)
        state?.appendLog(entry)
    }

    func flush() { lock.lock(); fileHandle?.synchronizeFile(); lock.unlock() }

    private func redactLocked(_ raw: String) -> String {
        var s = raw
        if let re = tokenRegex {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "token=<redacted>")
        }
        for t in sensitiveTokens where !t.isEmpty && s.contains(t) {
            s = s.replacingOccurrences(of: t, with: "<redacted>")
        }
        return s
    }

    private func openLocked() {
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        fileHandle = try? FileHandle(forWritingTo: logURL)
        _ = fileHandle?.seekToEndOfFile()
    }

    private func trimIfNeededLocked() {
        guard let h = fileHandle, h.seekToEndOfFile() > 2 * 1024 * 1024,
              let data = try? Data(contentsOf: logURL), data.count > 16 else { return }
        var tail = data.suffix(data.count / 2)
        if let nl = tail.firstIndex(of: UInt8(ascii: "\n")) { tail = tail.suffix(from: tail.index(after: nl)) }
        h.closeFile()
        FileManager.default.createFile(atPath: logURL.path, contents: Data(tail), attributes: [.posixPermissions: 0o600])
        fileHandle = try? FileHandle(forWritingTo: logURL)
        _ = fileHandle?.seekToEndOfFile()
    }
}
