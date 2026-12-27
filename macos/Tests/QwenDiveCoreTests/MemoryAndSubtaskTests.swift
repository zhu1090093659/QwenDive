import XCTest
import Foundation
@testable import QwenDiveCore

final class MemoryAndSubtaskTests: XCTestCase {
    private func makeTempDir() -> String {
        let dir = NSTemporaryDirectory() + "/qd_mem_test_" + UUID().uuidString
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    func testMemoryRecordSummarySearchAndTruncation() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = MemoryStore(dbPath: dir + "/memory.db", thumbDir: dir + "/thumbs")

        store.record(fgWindow: "Safari", userText: "第一条", aiReply: "好的", actionsSummary: "", mode: "fast", thumbnailJPEG: nil)
        store.record(fgWindow: "TextEdit", userText: "第二条关键词苹果", aiReply: "", actionsSummary: "type:苹果", mode: "fast", thumbnailJPEG: nil)
        store.record(fgWindow: "Terminal", userText: "第三条", aiReply: "回复三", actionsSummary: "", mode: "plan", thumbnailJPEG: nil)

        let recent2 = store.recentSummary(limit: 2)
        XCTAssertEqual(recent2.count, 2)
        XCTAssertTrue(recent2[0].hasSuffix("TextEdit] U:第二条关键词苹果 | Act:type:苹果"))
        XCTAssertTrue(recent2[1].hasSuffix("Terminal] U:第三条 | AI:回复三"))

        let recentAll = store.recentSummary(limit: 10)
        XCTAssertEqual(recentAll.count, 3)
        XCTAssertTrue(recentAll[0].contains("Safari] U:第一条 | AI:好的"))
        XCTAssertTrue(recentAll[2].contains("U:第三条"))

        // Search across all 4 text columns.
        XCTAssertEqual(store.search(query: "苹果", minutesAgo: nil, limit: 10).count, 1)
        XCTAssertEqual(store.search(query: "好的", minutesAgo: nil, limit: 10).first?.userText, "第一条")
        XCTAssertEqual(store.search(query: "TextEdit", minutesAgo: nil, limit: 10).count, 1)
        XCTAssertEqual(store.search(query: "type:苹果", minutesAgo: nil, limit: 10).count, 1)
        XCTAssertEqual(store.search(query: "完全不存在的词xyz", minutesAgo: nil, limit: 10).count, 0)

        // Injection attempt is bound as data, never executed.
        let evil = "'); DROP TABLE episodes; --"
        store.record(fgWindow: "Term", userText: evil, aiReply: "", actionsSummary: "", mode: "fast", thumbnailJPEG: nil)
        XCTAssertEqual(store.recentSummary(limit: 20).count, 4)
        XCTAssertEqual(store.search(query: "DROP TABLE", minutesAgo: nil, limit: 10).count, 1)

        // Truncation: fg_window 120 chars, user_text 500 chars.
        let fgLong = String(repeating: "甲", count: 150) + "尾部标记甲乙丙"
        let userLong = String(repeating: "乙", count: 480) + "用户尾标记" + String(repeating: "丙", count: 120)
        store.record(fgWindow: fgLong, userText: userLong, aiReply: String(repeating: "A", count: 520), actionsSummary: "", mode: "fast", thumbnailJPEG: nil)
        XCTAssertEqual(store.search(query: "尾部标记甲乙丙", minutesAgo: nil, limit: 10).count, 0, "fg_window must truncate at 120 chars")
        XCTAssertEqual(store.search(query: "用户尾标记", minutesAgo: nil, limit: 10).count, 1, "marker before 500 chars survives")
        let latestSummary = store.recentSummary(limit: 1).first ?? ""
        XCTAssertTrue(latestSummary.contains(String(repeating: "甲", count: 18)))
        XCTAssertFalse(latestSummary.contains(String(repeating: "甲", count: 19)))
    }

    func testMemoryMinutesAgoAndThumbnailPrune() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = MemoryStore(dbPath: dir + "/memory.db", thumbDir: dir + "/thumbs")

        store.record(fgWindow: "Old", userText: "旧记录", aiReply: "", actionsSummary: "", mode: "fast", thumbnailJPEG: nil)
        Thread.sleep(forTimeInterval: 0.45)
        store.record(fgWindow: "New", userText: "新记录", aiReply: "", actionsSummary: "", mode: "fast", thumbnailJPEG: nil)

        let recentOnly = store.search(query: "", minutesAgo: 0.005, limit: 10) // 0.3s window
        XCTAssertEqual(recentOnly.map(\.userText), ["新记录"])
        XCTAssertEqual(store.search(query: "", minutesAgo: 60, limit: 10).count, 2)
        XCTAssertEqual(store.search(query: "", minutesAgo: 0, limit: 10).count, 2)

        let tinyJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        for i in 0..<225 {
            store.record(fgWindow: "App", userText: "item\(i)", aiReply: "", actionsSummary: "", mode: "fast", thumbnailJPEG: tinyJPEG)
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir + "/thumbs")) ?? []
        let thumbs = files.filter { $0.hasPrefix("ep_") && $0.hasSuffix(".jpg") }
        XCTAssertEqual(thumbs.count, 220, "Thumbnail directory must prune to 220 files")
        XCTAssertEqual(store.recentSummary(limit: 300).count, 227, "DB rows remain intact after pruning")
    }

    func testSubtaskRunnerEchoTimeoutMergeAndCancel() {
        let runner = SubtaskRunner()
        let exp = expectation(description: "echo finishes")
        var summaryOut = ""
        let tid = runner.submit(title: "echo", command: "echo hello") { _, summary in
            summaryOut = summary
            exp.fulfill()
        }
        XCTAssertEqual(tid.count, 8)
        wait(for: [exp], timeout: 5.0)
        XCTAssertTrue(summaryOut.contains("hello"))
        XCTAssertTrue(summaryOut.contains("rc=0"))

        let mergeExp = expectation(description: "stderr merged")
        var merged = ""
        _ = runner.submit(title: "merge", command: "echo out1 && echo err1 >&2") { _, summary in
            merged = summary
            mergeExp.fulfill()
        }
        wait(for: [mergeExp], timeout: 5.0)
        XCTAssertTrue(merged.contains("out1") && merged.contains("err1"))

        // Output preview capped at 10 non-empty lines.
        let capExp = expectation(description: "line cap")
        var capped = ""
        _ = runner.submit(title: "lines", command: "for i in {1..20}; do echo line$i; done") { _, summary in
            capped = summary
            capExp.fulfill()
        }
        wait(for: [capExp], timeout: 5.0)
        XCTAssertEqual(capped.components(separatedBy: "\n").count, 11)

        // cancelAll terminates a long sleep well before 35s timeout.
        let cancelExp = expectation(description: "cancelAll stops sleep")
        var cancelSummary = ""
        _ = runner.submit(title: "sleep", command: "sleep 30") { _, summary in
            cancelSummary = summary
            cancelExp.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.25)
        runner.cancelAll()
        wait(for: [cancelExp], timeout: 5.0)
        XCTAssertFalse(cancelSummary.contains("rc=0"))
    }
}
