import Foundation
import XCTest
import QwenDiveCore
@testable import QwenDivePlatform

final class UIPriorityTests: XCTestCase {
    private let allowedTypes: Set<String> = [
        "Btn", "Chk", "Combo", "Input", "Link", "Item", "Menu", "Radio", "Tab", "UI",
    ]

    private func assertWellFormed(_ elements: [UIAElement], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(elements.count, 32, "must keep at most 32 elements", file: file, line: line)
        for (idx, el) in elements.enumerated() {
            XCTAssertEqual(el.id, idx + 1, "ids must be 1..count continuous", file: file, line: line)
            XCTAssertTrue(allowedTypes.contains(el.t), "illegal type code \(el.t)", file: file, line: line)
            XCTAssertTrue((0...1000).contains(el.x), "x out of range: \(el.x)", file: file, line: line)
            XCTAssertTrue((0...1000).contains(el.y), "y out of range: \(el.y)", file: file, line: line)
            XCTAssertLessThanOrEqual(el.n.count, 24, "name exceeds 24 chars: \(el.n)", file: file, line: line)
        }
    }

    func testChromeShellCandidatesDoNotCrowdOutWebSearchInput() {
        var candidates: [UIACandidate] = []

        // 1 browser address bar Input (original DFS first collectable Input, cyNorm ~ 59).
        candidates.append(UIACandidate(
            t: "Input", n: "地址和搜索栏", cxNorm: 480, cyNorm: 59,
            isInWebArea: false, isBrowserAddressBar: true, isBookmarkBar: false
        ))

        // 15 toolbar buttons occupying the rest of the first 16 shell slots.
        for i in 0..<15 {
            candidates.append(UIACandidate(
                t: "Btn", n: "工具栏按钮\(i + 1)", cxNorm: 20 + i * 22, cyNorm: 59,
                isInWebArea: false, isBrowserAddressBar: false, isBookmarkBar: false
            ))
        }

        // 13 bookmark bar folders mapped to Combo around y_norm = 98.
        for i in 0..<13 {
            candidates.append(UIACandidate(
                t: "Combo", n: "书签文件夹\(i + 1)", cxNorm: 40 + i * 65, cyNorm: 98,
                isInWebArea: false, isBrowserAddressBar: false, isBookmarkBar: true
            ))
        }

        // Several in-page Link / Btn items.
        for i in 0..<8 {
            candidates.append(UIACandidate(
                t: "Link", n: "页内链接\(i + 1)", cxNorm: 120 + i * 40, cyNorm: 240 + i * 15, isInWebArea: true
            ))
        }
        for i in 0..<4 {
            candidates.append(UIACandidate(
                t: "Btn", n: "页内按钮\(i + 1)", cxNorm: 180 + i * 50, cyNorm: 420, isInWebArea: true
            ))
        }

        // Real Bilibili search input appears late in DFS (originally depth=17, collectable #44).
        let searchName = "笔吧评测室·14小时前更新"
        candidates.append(UIACandidate(
            t: "Input", n: searchName, cxNorm: 535, cyNorm: 185,
            isInWebArea: true, isBrowserAddressBar: false, isBookmarkBar: false
        ))

        let result = WindowContextCollector.prioritizeUIA(candidates)

        // 1) Web search Input survives, lands in top 3 and before browser address bar.
        guard let searchIndex = result.firstIndex(where: { $0.t == "Input" && $0.n == searchName }) else {
            return XCTFail("web search input missing from prioritized UIA: \(result.map { $0.n })")
        }
        guard let addressIndex = result.firstIndex(where: { $0.t == "Input" && $0.n == "浏览器地址栏" }) else {
            return XCTFail("browser address bar not labeled as 浏览器地址栏: \(result.map { $0.n })")
        }
        XCTAssertLessThan(searchIndex, 3)
        XCTAssertLessThan(searchIndex, addressIndex)
        XCTAssertEqual(result.first?.n, searchName)

        // 2) Browser address bar is explicitly renamed so the model never mistakes it for site search.
        XCTAssertFalse(result.contains(where: { $0.n == "地址和搜索栏" }))

        // 3) Bookmark bar Combos capped at 3 (and placed at the end).
        let bookmarkItems = result.filter { $0.t == "Combo" && $0.n.hasPrefix("书签文件夹") }
        XCTAssertLessThanOrEqual(bookmarkItems.count, 3)
        XCTAssertEqual(result.filter { $0.t == "Combo" }.count, bookmarkItems.count)
        if let firstBookmarkIdx = result.firstIndex(where: { $0.n.hasPrefix("书签文件夹") }) {
            for item in result[firstBookmarkIdx...] {
                XCTAssertTrue(item.n.hasPrefix("书签文件夹"))
            }
        }

        // 4) Contract invariants.
        assertWellFormed(result)
        XCTAssertEqual(result[searchIndex].x, 535)
        XCTAssertEqual(result[searchIndex].y, 185)

        // Top-level pure entry point matches collector static method.
        XCTAssertEqual(prioritizeUIA(candidates), result)
    }

    func testPrioritizeUIDedupCapAndGroupOrdering() {
        let candidates: [UIACandidate] = [
            UIACandidate(t: "Combo", n: "书签A", cxNorm: 60, cyNorm: 98, isBookmarkBar: true),
            UIACandidate(t: "Combo", n: "书签B", cxNorm: 120, cyNorm: 98, isBookmarkBar: true),
            UIACandidate(t: "Combo", n: "书签C", cxNorm: 180, cyNorm: 98, isBookmarkBar: true),
            UIACandidate(t: "Combo", n: "书签D", cxNorm: 240, cyNorm: 98, isBookmarkBar: true),
            UIACandidate(t: "Input", n: "浏览器地址栏", cxNorm: 400, cyNorm: 59, isBrowserAddressBar: true),
            UIACandidate(t: "Link", n: "页内链接", cxNorm: 300, cyNorm: 300, isInWebArea: true),
            UIACandidate(t: "Btn", n: "页内按钮", cxNorm: 200, cyNorm: 200, isInWebArea: true),
            UIACandidate(t: "Input", n: "搜索框", cxNorm: 535, cyNorm: 185, isInWebArea: true),
            UIACandidate(t: "Input", n: "搜索框", cxNorm: 535, cyNorm: 185, isInWebArea: true), // exact duplicate
            UIACandidate(t: "Input", n: "窗口外输入", cxNorm: 700, cyNorm: 60, isInWebArea: false),
        ]

        let result = prioritizeUIA(candidates)
        assertWellFormed(result)

        // Exact duplicate removed once.
        XCTAssertEqual(result.filter { $0.n == "搜索框" }.count, 1)
        // Bookmark bar Combos capped at 3 even though 4 distinct ones were provided.
        XCTAssertEqual(result.filter { $0.t == "Combo" }.count, 3)

        let names = result.map { $0.n }
        // Group order: web inputs -> non-address non-web inputs -> web interactive -> address bar -> bookmark bar.
        guard let webInputIdx = names.firstIndex(of: "搜索框"),
              let otherInputIdx = names.firstIndex(of: "窗口外输入"),
              let webBtnIdx = names.firstIndex(of: "页内按钮"),
              let webLinkIdx = names.firstIndex(of: "页内链接"),
              let addrIdx = names.firstIndex(of: "浏览器地址栏"),
              let bmIdx = names.firstIndex(of: "书签A") else {
            return XCTFail("expected representative items missing in \(names)")
        }
        XCTAssertLessThan(webInputIdx, otherInputIdx)
        XCTAssertLessThan(otherInputIdx, webBtnIdx)
        XCTAssertLessThan(webBtnIdx, webLinkIdx, "cyNorm 200 sorts before cyNorm 300 within web interactive group")
        XCTAssertLessThan(webLinkIdx, addrIdx)
        XCTAssertLessThan(addrIdx, bmIdx)
    }

    func testPrioritizeUIClampsCoordinatesTruncatesNamesAndSanitizesTypes() {
        let longName = String(repeating: "超", count: 40)
        let special: [UIACandidate] = [
            UIACandidate(t: "Input", n: "", cxNorm: -30, cyNorm: 1500, isInWebArea: true),
            UIACandidate(t: "Link", n: longName, cxNorm: 1200, cyNorm: -5, isInWebArea: true),
            UIACandidate(t: "UnknownKind", n: "未知类型", cxNorm: 50, cyNorm: 50),
        ]
        let specialResult = prioritizeUIA(special)
        assertWellFormed(specialResult)
        XCTAssertEqual(specialResult.count, 3)

        guard let emptyInput = specialResult.first(where: { $0.t == "Input" && $0.n == "Input" }) else {
            return XCTFail("empty Input should fall back to Input label")
        }
        XCTAssertEqual(emptyInput.x, 0)
        XCTAssertEqual(emptyInput.y, 1000)

        guard let clampedLink = specialResult.first(where: { $0.n.count == 24 }) else {
            return XCTFail("long name should be truncated to 24 chars")
        }
        XCTAssertEqual(clampedLink.x, 1000)
        XCTAssertEqual(clampedLink.y, 0)

        XCTAssertTrue(specialResult.contains(where: { $0.t == "UI" && $0.n == "未知类型" }))

        // Overflow cap: > 32 candidates produce exactly 32 with continuous ids 1..32.
        var many: [UIACandidate] = []
        for i in 0..<60 {
            many.append(UIACandidate(t: "Link", n: "链接\(i)", cxNorm: 100 + i * 10, cyNorm: 500, isInWebArea: true))
        }
        let manyResult = prioritizeUIA(many)
        assertWellFormed(manyResult)
        XCTAssertEqual(manyResult.count, 32)
    }

    func testIsGeometryMismatchedThresholds() {
        // Real Stage Manager thumbnail geometry: AX (1470x859) vs CGWindow (156x176).
        XCTAssertTrue(WindowContextCollector.isGeometryMismatched(axW: 1470, axH: 859, cgW: 156, cgH: 176))
        XCTAssertTrue(isGeometryMismatched(axW: 1470, axH: 859, cgW: 156, cgH: 176))

        // Healthy full-size foreground window.
        XCTAssertFalse(WindowContextCollector.isGeometryMismatched(axW: 1470, axH: 859, cgW: 1470, cgH: 859))
        XCTAssertFalse(isGeometryMismatched(axW: 1470, axH: 859, cgW: 1470, cgH: 859))

        // Threshold boundary: ratio < 0.5 triggers on either axis; ratio == 0.5 does not.
        XCTAssertFalse(WindowContextCollector.isGeometryMismatched(axW: 1000, axH: 800, cgW: 500, cgH: 400))
        XCTAssertTrue(WindowContextCollector.isGeometryMismatched(axW: 1000, axH: 800, cgW: 499, cgH: 800))
        XCTAssertTrue(WindowContextCollector.isGeometryMismatched(axW: 1000, axH: 800, cgW: 1000, cgH: 399))

        // Non-active Space (no on-screen layer-0 CGWindow) yields cgW/cgH == 0.
        XCTAssertTrue(WindowContextCollector.isGeometryMismatched(axW: 1470, axH: 859, cgW: 0, cgH: 0))

        // Invalid AX sizes never divide by zero or crash.
        XCTAssertFalse(WindowContextCollector.isGeometryMismatched(axW: 0, axH: 859, cgW: 156, cgH: 176))
        XCTAssertFalse(WindowContextCollector.isGeometryMismatched(axW: 1470, axH: 0, cgW: 156, cgH: 176))
    }
}
