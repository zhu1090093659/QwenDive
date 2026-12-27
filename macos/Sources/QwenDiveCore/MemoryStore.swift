import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// SQLite-backed episodic memory mirroring client/memory_store.py.
public final class MemoryStore: MemoryStoring {
    private let lock = NSLock()
    private var db: OpaquePointer?
    private let dbURL: URL
    private let thumbDirURL: URL
    private let maxThumbs: Int = 220
    private var lastThumbMs: Int64 = 0

    public init(dbPath: String? = nil, thumbDir: String? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let rawDB = dbPath ?? home.appendingPathComponent(".qwendive/memory_mac.db").path
        let rawThumb = thumbDir ?? home.appendingPathComponent(".qwendive/thumbs_mac").path
        let expandedDB = NSString(string: rawDB).expandingTildeInPath
        let expandedThumb = NSString(string: rawThumb).expandingTildeInPath
        self.dbURL = URL(fileURLWithPath: expandedDB)
        self.thumbDirURL = URL(fileURLWithPath: expandedThumb)

        try? FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? FileManager.default.createDirectory(at: thumbDirURL, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        if sqlite3_open(expandedDB, &handle) == SQLITE_OK, let h = handle {
            self.db = h
            sqlite3_busy_timeout(h, 5000)
            initSchemaLocked()
        } else {
            if let h = handle { sqlite3_close(h) }
            self.db = nil
        }
    }

    deinit {
        lock.lock()
        if let h = db { sqlite3_close(h); db = nil }
        lock.unlock()
    }

    private func initSchemaLocked() {
        execSQLLocked("""
        CREATE TABLE IF NOT EXISTS episodes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts REAL NOT NULL,
            time_str TEXT NOT NULL,
            fg_window TEXT DEFAULT '',
            user_text TEXT DEFAULT '',
            ai_reply TEXT DEFAULT '',
            actions_summary TEXT DEFAULT '',
            mode TEXT DEFAULT 'fast',
            thumb_path TEXT DEFAULT ''
        )
        """)
        execSQLLocked("CREATE INDEX IF NOT EXISTS idx_episodes_ts ON episodes(ts DESC)")
    }

    @discardableResult
    private func execSQLLocked(_ sql: String) -> Bool {
        guard let db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    public func record(
        fgWindow: String,
        userText: String,
        aiReply: String,
        actionsSummary: String,
        mode: String,
        thumbnailJPEG: Data?
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let now = Date().timeIntervalSince1970
        let tstr = Self.formatTime(now)
        var thumbPath = ""
        if let jpeg = thumbnailJPEG, !jpeg.isEmpty {
            var ms = Int64(now * 1000.0)
            if ms <= lastThumbMs { ms = lastThumbMs + 1 }
            lastThumbMs = ms
            let fileURL = thumbDirURL.appendingPathComponent("ep_\(ms).jpg")
            do {
                try jpeg.write(to: fileURL, options: .atomic)
                let modDate = Date(timeIntervalSince1970: Double(ms) / 1000.0)
                try? FileManager.default.setAttributes([.modificationDate: modDate], ofItemAtPath: fileURL.path)
                thumbPath = fileURL.path
            } catch {
                thumbPath = ""
            }
        }

        let sql = """
        INSERT INTO episodes (ts, time_str, fg_window, user_text, ai_reply, actions_summary, mode, thumb_path)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            sqlite3_bind_double(s, 1, now)
            bindText(s, 2, tstr)
            bindText(s, 3, String(fgWindow.prefix(120)))
            bindText(s, 4, String(userText.prefix(500)))
            bindText(s, 5, String(aiReply.prefix(500)))
            bindText(s, 6, String(actionsSummary.prefix(500)))
            bindText(s, 7, mode)
            bindText(s, 8, thumbPath)
            sqlite3_step(s)
            sqlite3_finalize(s)
        }

        if !thumbPath.isEmpty {
            pruneThumbsLocked(keep: maxThumbs)
        }
    }

    public func recentSummary(limit: Int) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let db, limit > 0 else { return [] }
        let sql = "SELECT time_str, fg_window, user_text, ai_reply, actions_summary FROM episodes ORDER BY ts DESC, id DESC LIMIT ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return [] }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_int64(s, 1, sqlite3_int64(limit))

        var rows: [String] = []
        while sqlite3_step(s) == SQLITE_ROW {
            let timeStr = colText(s, 0)
            let fg = colText(s, 1)
            let user = colText(s, 2)
            let reply = colText(s, 3)
            let acts = colText(s, 4)
            let hhmm = Self.shortHHMM(timeStr)
            var bits = ["[\(hhmm) \(fg.prefix(18))] U:\(user.prefix(40))"]
            if !acts.isEmpty { bits.append("Act:\(acts.prefix(45))") }
            if !reply.isEmpty { bits.append("AI:\(reply.prefix(36))") }
            rows.append(bits.joined(separator: " | "))
        }
        return Array(rows.reversed())
    }

    public func search(query: String, minutesAgo: Double?, limit: Int) -> [MemoryHit] {
        lock.lock()
        defer { lock.unlock() }
        guard let db, limit > 0 else { return [] }

        var clauses: [String] = []
        var cutoff: Double? = nil
        if let mins = minutesAgo, mins > 0 {
            clauses.append("ts >= ?")
            cutoff = Date().timeIntervalSince1970 - mins * 60.0
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let like = "%\(q)%"
        if !q.isEmpty {
            clauses.append("(user_text LIKE ? OR ai_reply LIKE ? OR fg_window LIKE ? OR actions_summary LIKE ?)")
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = "SELECT id, ts, time_str, fg_window, user_text, ai_reply, actions_summary FROM episodes \(whereSQL) ORDER BY ts DESC, id DESC LIMIT ?"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return [] }
        defer { sqlite3_finalize(s) }

        var idx: Int32 = 1
        if let cutoff {
            sqlite3_bind_double(s, idx, cutoff)
            idx += 1
        }
        if !q.isEmpty {
            for _ in 0..<4 {
                sqlite3_bind_text(s, idx, (like as NSString).utf8String, -1, sqliteTransient)
                idx += 1
            }
        }
        sqlite3_bind_int64(s, idx, sqlite3_int64(limit))

        var hits: [MemoryHit] = []
        while sqlite3_step(s) == SQLITE_ROW {
            hits.append(MemoryHit(
                id: Int(sqlite3_column_int64(s, 0)),
                ts: sqlite3_column_double(s, 1),
                timeStr: colText(s, 2),
                fgWindow: colText(s, 3),
                userText: colText(s, 4),
                aiReply: colText(s, 5),
                actionsSummary: colText(s, 6)
            ))
        }
        return hits
    }

    // MARK: - Helpers

    private func pruneThumbsLocked(keep: Int) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: thumbDirURL.path) else { return }
        let jpgNames = names.filter { $0.hasPrefix("ep_") && $0.hasSuffix(".jpg") }
        let dated: [(String, Date)] = jpgNames.map { name in
            let attrs = try? fm.attributesOfItem(atPath: thumbDirURL.appendingPathComponent(name).path)
            let date = (attrs?[.modificationDate] as? Date) ?? Date.distantPast
            return (name, date)
        }.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            return a.0 > b.0
        }
        for (name, _) in dated.dropFirst(keep) {
            try? fm.removeItem(at: thumbDirURL.appendingPathComponent(name))
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, (value as NSString).utf8String, -1, sqliteTransient)
    }

    private func colText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: c)
    }

    private static func formatTime(_ ts: Double) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone.current
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt.string(from: Date(timeIntervalSince1970: ts))
    }

    private static func shortHHMM(_ timeStr: String) -> String {
        guard timeStr.count >= 16 else { return timeStr }
        return String(timeStr.dropFirst(11).prefix(5))
    }
}
