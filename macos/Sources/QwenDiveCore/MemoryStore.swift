import Darwin
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// High-throughput SQLite WAL episodic memory with all statements pre-prepared, POSIX I/O thumbnails,
/// O(1) FIFO pruning, and escaped literal LIKE search.
public final class MemoryStore: MemoryStoring {
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var insertStmt: OpaquePointer?, recentStmt: OpaquePointer?
    private var searchAllStmt: OpaquePointer?, searchTimeStmt: OpaquePointer?, searchQueryStmt: OpaquePointer?, searchTimeQueryStmt: OpaquePointer?
    private let thumbDirPath: String
    private let maxThumbs = 220
    private var lastThumbMs: Int64 = 0, thumbQueue: [String] = [], thumbHead = 0

    public init(dbPath: String? = nil, thumbDir: String? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let expDB = NSString(string: dbPath ?? home.appendingPathComponent(".qwendive/memory_mac.db").path).expandingTildeInPath
        let expThumb = NSString(string: thumbDir ?? home.appendingPathComponent(".qwendive/thumbs_mac").path).expandingTildeInPath
        self.thumbDirPath = expThumb
        try? FileManager.default.createDirectory(at: URL(fileURLWithPath: expDB).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: expThumb, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        if sqlite3_open(expDB, &handle) == SQLITE_OK, let h = handle {
            self.db = h
            sqlite3_busy_timeout(h, 5000)
            sqlite3_exec(h, "PRAGMA journal_mode=WAL; PRAGMA synchronous=OFF; PRAGMA temp_store=MEMORY;", nil, nil, nil)
            sqlite3_exec(h, "CREATE TABLE IF NOT EXISTS episodes (id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, time_str TEXT NOT NULL, fg_window TEXT DEFAULT '', user_text TEXT DEFAULT '', ai_reply TEXT DEFAULT '', actions_summary TEXT DEFAULT '', mode TEXT DEFAULT 'fast', thumb_path TEXT DEFAULT ''); CREATE INDEX IF NOT EXISTS idx_episodes_ts ON episodes(ts DESC);", nil, nil, nil)
            let cols = "SELECT id,ts,time_str,fg_window,user_text,ai_reply,actions_summary FROM episodes"
            let likeCond = "(user_text LIKE ? ESCAPE '\\' OR ai_reply LIKE ? ESCAPE '\\' OR fg_window LIKE ? ESCAPE '\\' OR actions_summary LIKE ? ESCAPE '\\')"
            sqlite3_prepare_v2(h, "INSERT INTO episodes (ts,time_str,fg_window,user_text,ai_reply,actions_summary,mode,thumb_path) VALUES (?,?,?,?,?,?,?,?)", -1, &insertStmt, nil)
            sqlite3_prepare_v2(h, "SELECT time_str,fg_window,user_text,ai_reply,actions_summary FROM episodes ORDER BY ts DESC,id DESC LIMIT ?", -1, &recentStmt, nil)
            sqlite3_prepare_v2(h, "\(cols) ORDER BY ts DESC,id DESC LIMIT ?", -1, &searchAllStmt, nil)
            sqlite3_prepare_v2(h, "\(cols) WHERE ts >= ? ORDER BY ts DESC,id DESC LIMIT ?", -1, &searchTimeStmt, nil)
            sqlite3_prepare_v2(h, "\(cols) WHERE \(likeCond) ORDER BY ts DESC,id DESC LIMIT ?", -1, &searchQueryStmt, nil)
            sqlite3_prepare_v2(h, "\(cols) WHERE ts >= ? AND \(likeCond) ORDER BY ts DESC,id DESC LIMIT ?", -1, &searchTimeQueryStmt, nil)
        } else if let h = handle { sqlite3_close(h) }
        seedThumbQueueLocked()
    }

    deinit {
        lock.lock()
        for s in [insertStmt, recentStmt, searchAllStmt, searchTimeStmt, searchQueryStmt, searchTimeQueryStmt] { if let s { sqlite3_finalize(s) } }
        if let h = db { sqlite3_close(h); db = nil }
        lock.unlock()
    }

    public func record(fgWindow: String, userText: String, aiReply: String, actionsSummary: String, mode: String, thumbnailJPEG: Data?) {
        lock.lock(); defer { lock.unlock() }
        guard let s = insertStmt else { return }
        let now = Date().timeIntervalSince1970
        var thumbPath = ""
        if let jpeg = thumbnailJPEG, !jpeg.isEmpty {
            let ms = max(Int64(now * 1000.0), lastThumbMs + 1); lastThumbMs = ms
            let name = "ep_\(ms).jpg", fullPath = "\(thumbDirPath)/\(name)"
            if Self.writeFilePOSIX(path: fullPath, data: jpeg) {
                thumbPath = fullPath; thumbQueue.append(name); pruneThumbsO1Locked()
            }
        }
        sqlite3_reset(s)
        sqlite3_bind_double(s, 1, now)
        bindText(s, 2, Self.formatTimeFast(now))
        bindText(s, 3, fgWindow.count > 120 ? String(fgWindow.prefix(120)) : fgWindow)
        bindText(s, 4, userText.count > 500 ? String(userText.prefix(500)) : userText)
        bindText(s, 5, aiReply.count > 500 ? String(aiReply.prefix(500)) : aiReply)
        bindText(s, 6, actionsSummary.count > 500 ? String(actionsSummary.prefix(500)) : actionsSummary)
        bindText(s, 7, mode); bindText(s, 8, thumbPath)
        sqlite3_step(s)
    }

    public func recentSummary(limit: Int) -> [String] {
        lock.lock(); defer { lock.unlock() }
        guard let s = recentStmt, limit > 0 else { return [] }
        sqlite3_reset(s); sqlite3_bind_int64(s, 1, sqlite3_int64(limit))
        var rows: [String] = []
        while sqlite3_step(s) == SQLITE_ROW {
            let t = colText(s, 0), hhmm = t.count >= 16 ? String(t.dropFirst(11).prefix(5)) : t
            var bits = ["[\(hhmm) \(colText(s, 1).prefix(18))] U:\(colText(s, 2).prefix(40))"]
            let reply = colText(s, 3), acts = colText(s, 4)
            if !acts.isEmpty { bits.append("Act:\(acts.prefix(45))") }
            if !reply.isEmpty { bits.append("AI:\(reply.prefix(36))") }
            rows.append(bits.joined(separator: " | "))
        }
        return rows.reversed()
    }

    public func search(query: String, minutesAgo: Double?, limit: Int) -> [MemoryHit] {
        lock.lock(); defer { lock.unlock() }
        guard limit > 0 else { return [] }
        let cutoff: Double? = (minutesAgo ?? 0) > 0 ? Date().timeIntervalSince1970 - (minutesAgo! * 60.0) : nil
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let stmt: OpaquePointer? = cutoff != nil ? (q.isEmpty ? searchTimeStmt : searchTimeQueryStmt) : (q.isEmpty ? searchAllStmt : searchQueryStmt)
        guard let s = stmt else { return [] }
        sqlite3_reset(s)
        var idx: Int32 = 1
        if let cutoff { sqlite3_bind_double(s, idx, cutoff); idx += 1 }
        if !q.isEmpty {
            let like = "%\(Self.escapeLike(q))%"
            for _ in 0..<4 { bindText(s, idx, like); idx += 1 }
        }
        sqlite3_bind_int64(s, idx, sqlite3_int64(limit))
        var hits: [MemoryHit] = []
        while sqlite3_step(s) == SQLITE_ROW {
            hits.append(MemoryHit(id: Int(sqlite3_column_int64(s, 0)), ts: sqlite3_column_double(s, 1), timeStr: colText(s, 2), fgWindow: colText(s, 3), userText: colText(s, 4), aiReply: colText(s, 5), actionsSummary: colText(s, 6)))
        }
        return hits
    }

    private func seedThumbQueueLocked() {
        thumbQueue = ((try? FileManager.default.contentsOfDirectory(atPath: thumbDirPath)) ?? []).filter { $0.hasPrefix("ep_") && $0.hasSuffix(".jpg") }.sorted()
        thumbHead = 0; pruneThumbsO1Locked()
    }

    private func pruneThumbsO1Locked() {
        while thumbQueue.count - thumbHead > maxThumbs {
            unlink("\(thumbDirPath)/\(thumbQueue[thumbHead])"); thumbHead += 1
        }
        if thumbHead > 256 { thumbQueue.removeFirst(thumbHead); thumbHead = 0 }
    }

    private static func writeFilePOSIX(path: String, data: Data) -> Bool {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return write(fd, base, raw.count) == raw.count
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) { _ = value.withCString { sqlite3_bind_text(stmt, idx, $0, -1, sqliteTransient) } }
    private func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String { sqlite3_column_text(stmt, idx).map { String(cString: $0) } ?? "" }

    private static func escapeLike(_ q: String) -> String {
        guard q.contains(where: { $0 == "\\" || $0 == "%" || $0 == "_" }) else { return q }
        var out = ""; out.reserveCapacity(q.count + 4)
        for ch in q { if ch == "\\" || ch == "%" || ch == "_" { out.append("\\") }; out.append(ch) }
        return out
    }

    private static func formatTimeFast(_ ts: Double) -> String {
        var t = time_t(ts), tmVal = tm(); localtime_r(&t, &tmVal)
        var buf = [CChar](repeating: 0, count: 24); strftime(&buf, buf.count, "%Y-%m-%d %H:%M:%S", &tmVal)
        return String(cString: buf)
    }
}
