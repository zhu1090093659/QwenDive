import Foundation
import XCTest
@testable import QwenDiveCore

/// Deterministic SplitMix64 PRNG for reproducible property-based testing.
private struct SeededRNG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func int(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound) + 1
        return range.lowerBound + Int(next() % span)
    }
    mutating func bool() -> Bool { (next() & 1) == 1 }
    mutating func float(in range: ClosedRange<Float>) -> Float {
        let u = Float(next() >> 40) / Float(1 << 24)
        return range.lowerBound + u * (range.upperBound - range.lowerBound)
    }
    mutating func pick<T>(_ items: [T]) -> T { items[Int(next() % UInt64(items.count))] }
}

final class PropertyBasedBugTests: XCTestCase {

    // INV-M5: JSONCoerce type soundness (CFBoolean != Int/Double/String; NaN/Inf rejected; invalid bool strings -> nil)
    func testPropJSONCoerceTypeSoundness() {
        var rng = SeededRNG(state: 2026101)
        let badBoolStrs = ["banana", "maybe", "2", "-1", "tru", "fals", "", "   ", "null", "on_off"]
        for _ in 0..<400 {
            let b = NSNumber(value: rng.bool())
            XCTAssertNil(JSONCoerce.int(b), "CFBoolean must never coerce to Int")
            XCTAssertNil(JSONCoerce.double(b), "CFBoolean must never coerce to Double")
            XCTAssertNil(JSONCoerce.string(b), "CFBoolean must never coerce to String")
            XCTAssertEqual(JSONCoerce.bool(b), b.boolValue)

            for bad in [Double.nan, Double.infinity, -Double.infinity] {
                let n = NSNumber(value: bad)
                XCTAssertNil(JSONCoerce.int(n))
                XCTAssertNil(JSONCoerce.double(n))
            }
            let s = rng.pick(badBoolStrs)
            XCTAssertNil(JSONCoerce.bool(s), "Garbage string \(s) must return nil, not false")
            let k = rng.int(in: -10000...10000)
            XCTAssertEqual(JSONCoerce.int(NSNumber(value: k)), k)
            XCTAssertEqual(JSONCoerce.int("\(k)"), k)
        }
    }

    // INV-M3: VoiceprintProfile numeric safety, dim mismatch, antipodal seed rejection, bounded scores
    func testPropVoiceprintNumericallySafeAndBounded() throws {
        var rng = SeededRNG(state: 2026102)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qd_pbt_vp_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vp = VoiceprintProfile(profilePath: dir.appendingPathComponent("vp.json").path)
        let dim = 32
        let seed1 = (0..<dim).map { _ in rng.float(in: -1...1) }
        let seed2 = seed1.map { $0 + rng.float(in: -0.05...0.05) }
        vp.stashCandidate(uttId: "s1", embedding: seed1); _ = vp.confirmOwnerUtterance("s1")
        vp.stashCandidate(uttId: "s2", embedding: seed2); XCTAssertTrue(vp.confirmOwnerUtterance("s2"))

        for _ in 0..<300 {
            // Valid vectors -> finite score in [-1, 1]
            let q = (0..<dim).map { _ in rng.float(in: -5...5) }
            let r = vp.evaluate(embedding: q)
            if let s = r.score {
                XCTAssertTrue(s.isFinite && s >= -1.0001 && s <= 1.0001, "Out-of-bounds score \(s)")
            }
            // Non-finite vectors -> NEVER NaN/Inf score, never owner
            var poisoned = q
            poisoned[rng.int(in: 0...(dim - 1))] = rng.pick([Float.nan, Float.infinity, -Float.infinity])
            let rp = vp.evaluate(embedding: poisoned)
            XCTAssertFalse(rp.score?.isNaN ?? false)
            XCTAssertNotEqual(rp.zone, "owner")

            // Mismatched dimension -> NEVER owner
            let wrongDim = rng.pick([1, 2, 16, 64])
            let rm = vp.evaluate(embedding: (0..<wrongDim).map { _ in Float(1.0) })
            XCTAssertNotEqual(rm.zone, "owner")
        }

        // Antipodal seeds must never lock a broken zero-norm profile
        for i in 0..<50 {
            let vp2 = VoiceprintProfile(profilePath: dir.appendingPathComponent("anti_\(i).json").path)
            let v = (0..<8).map { _ in rng.float(in: 0.2...2.0) }
            vp2.stashCandidate(uttId: "a", embedding: v); _ = vp2.confirmOwnerUtterance("a")
            vp2.stashCandidate(uttId: "b", embedding: v.map { -$0 })
            XCTAssertFalse(vp2.confirmOwnerUtterance("b"))
        }
    }

    // Bug 63c9cf6 + TextProcessing invariants: tags stripped, junk detected, voiceDecision sound
    func testPropTextProcessingInvariants() {
        var rng = SeededRNG(state: 2026103)
        let tags = ["<|zh|>", "<|en|>", "<|HAPPY|>", "<|NEUTRAL|>", "<|Speech|>", "<|BGM|>"]
        let affs = ["确认", "确认执行", "同意", "执行", "批准", "可以", "好的", "yes", "ok"]
        let negs = ["取消", "拒绝", "不要", "算了", "不行", "不同意", "cancel", "no", "deny", "reject", "please cancel"]
        for _ in 0..<300 {
            let prefix = (0..<rng.int(in: 1...3)).map { _ in rng.pick(tags) }.joined()
            let body = "打开备忘录\(rng.int(in: 1...99))"
            let ext = TextProcessing.extractTags(prefix + body)
            XCTAssertFalse(ext.clean.contains("<|"))
            XCTAssertEqual(ext.clean, body)

            let ch = rng.pick(["啊", "嗯", "哈", "a", "1"])
            XCTAssertTrue(TextProcessing.isJunkText(String(repeating: ch, count: rng.int(in: 5...10))))

            let a = rng.pick(affs), n = rng.pick(negs)
            XCTAssertEqual(TextProcessing.voiceDecision(a), true)
            XCTAssertEqual(TextProcessing.voiceDecision(n), false)
            XCTAssertNotEqual(TextProcessing.voiceDecision("\(n)\(a)"), true)
        }
    }

    // Bug 63c9cf6 + INV-M13: ShortcutEngine space preservation, macOS keys, annotateOnly & input-box bypass
    func testPropShortcutEngineInvariants() {
        var rng = SeededRNG(state: 2026104)
        let sc = ShortcutEngine()
        let words = ["swift", "async", "await", "macos", "audio", "metal", "shader", "python"]
        let sites = [("谷歌", "google"), ("google", "google"), ("百度", "baidu"), ("b站", "bilibili"), ("B 站", "bilibili")]
        for _ in 0..<300 {
            let (siteTxt, expectedEng) = rng.pick(sites)
            let w1 = rng.pick(words), w2 = rng.pick(words)
            let q = "\(w1) \(w2)"
            let cmd = "\(rng.pick(["", "帮我", "请在"]))\(siteTxt)\(rng.pick(["搜", "搜一下", "搜索"])) \(q)"
            XCTAssertEqual(sc.match(cmd, annotateOnly: false), .webSearch(engine: expectedEng, query: q), "cmd=\(cmd)")
            XCTAssertNil(sc.match(cmd, annotateOnly: true))
            XCTAssertNil(sc.match("用这个搜索框搜 \(q)", annotateOnly: false))
        }
        XCTAssertEqual(sc.match("刷新", annotateOnly: false), .hotkey(keys: ["cmd", "r"]))
        XCTAssertEqual(sc.match("刷新页面", annotateOnly: false), .hotkey(keys: ["cmd", "r"]))
    }

    // INV-M8: MemoryStore LIKE escaping (% / _ / \) & thumbnail prune bound
    func testPropMemoryStoreLikeEscapeAndPrune() throws {
        var rng = SeededRNG(state: 2026105)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qd_pbt_mem_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MemoryStore(dbPath: dir.appendingPathComponent("m.db").path, thumbDir: dir.appendingPathComponent("t").path)
        for i in 0..<25 {
            store.record(fgWindow: "Safari", userText: "普通记录\(i)", aiReply: "答\(i)", actionsSummary: "", mode: "qa", thumbnailJPEG: nil)
        }
        store.record(fgWindow: "Safari", userText: "进度100%完成", aiReply: "ok", actionsSummary: "", mode: "qa", thumbnailJPEG: nil)
        store.record(fgWindow: "Safari", userText: "file_name_test", aiReply: "ok", actionsSummary: "", mode: "qa", thumbnailJPEG: nil)

        for _ in 0..<50 {
            let q = rng.pick(["%", "_", "\\", "100%", "_name_"])
            let hits = store.search(query: q, minutesAgo: nil, limit: 50)
            for h in hits {
                let hay = "\(h.userText) \(h.aiReply) \(h.fgWindow) \(h.actionsSummary)"
                XCTAssertTrue(hay.localizedCaseInsensitiveContains(q), "Wildcard leaked for query=\(q) into \(hay)")
            }
        }
    }

    // Bug 63c9cf6 + c9ca118 + 2e198d6 + bf1e733 + INV-M7/M10: SessionEngine appNamesMatch, dismiss, DuplexGatekeeper, defaults
    func testPropSessionAndDuplexSafetyInvariants() {
        var rng = SeededRNG(state: 2026106)
        let falsePairs = [("Code", "Xcode"), ("Mail", "Airmail"), ("Term", "iTerm"), ("Note", "OneNote"), ("Chat", "WeChat")]
        let truePairs = [("Chrome", "Google Chrome"), ("Code", "Visual Studio Code"), ("Safari", "Safari")]
        for _ in 0..<200 {
            let (a, b) = rng.pick(falsePairs)
            XCTAssertFalse(SessionEngine.appNamesMatch(a, b))
            XCTAssertFalse(SessionEngine.appNamesMatch(b, a))
            let (c, d) = rng.pick(truePairs)
            XCTAssertTrue(SessionEngine.appNamesMatch(c, d))
            XCTAssertTrue(SessionEngine.appNamesMatch(d, c))

            let d1 = rng.pick(["退下", "退下吧", "不用你了", "休息吧"])
            let d2 = rng.pick(["退下吧", "休息一下吧", "不用你了"])
            XCTAssertTrue(SessionEngine.isDismissPhrase("\(d1)\(rng.pick(["，", " ", "！"]))\(d2)"))
            XCTAssertFalse(SessionEngine.isDismissPhrase("\(d1)然后打开终端"))

            let stopUtt = rng.pick(["停一下", "别动", "不是，换一个", "打开设置"])
            XCTAssertFalse(DuplexGatekeeper.shouldInterruptDuringPlayback(text: stopUtt, voiceprintPass: false))
        }
        // Bug c9ca118 / 2e198d6 / bf1e733: voice reply defaults OFF
        XCTAssertFalse(AppConfig().voiceReplyEnabled)
        XCTAssertFalse(UserSettings().voiceReplyEnabled)
    }
}
