import CoreGraphics
import Foundation
import QwenDiveCore
import XCTest
@testable import QwenDivePlatform

private struct PlatRNG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func int(in range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % (UInt64(range.upperBound - range.lowerBound) + 1)) }
    mutating func bool() -> Bool { (next() & 1) == 1 }
    mutating func float(in range: ClosedRange<Float>) -> Float { range.lowerBound + (Float(next() >> 40) / Float(1 << 24)) * (range.upperBound - range.lowerBound) }
    mutating func pick<T>(_ items: [T]) -> T { items[Int(next() % UInt64(items.count))] }
}

final class PlatformPropertyTests: XCTestCase {

    // Bug 13d29fb + INV-M1: MacCoords safeClickPoint ALWAYS strictly inside [0, w-1] x [0, h-1]; scroll sign preserved
    func testPropMacCoordsSafeBoundsAndScrollSign() {
        var rng = PlatRNG(state: 2026301)
        for _ in 0..<800 {
            let sw = rng.int(in: 1...5120), sh = rng.int(in: 1...2880)
            let x = rng.int(in: -2000...3000), y = rng.int(in: -2000...3000)
            let (px, py) = MacCoords.safeClickPoint(x: x, y: y, screenW: sw, screenH: sh)
            XCTAssertTrue(px >= 0 && px <= sw - 1, "px=\(px) out of [0,\(sw - 1)]")
            XCTAssertTrue(py >= 0 && py <= sh - 1, "py=\(py) out of [0,\(sh - 1)]")

            let dy = rng.int(in: -2000...2000)
            let w1 = MacCoords.scrollWheel1(forDY: dy)
            if dy == 0 { XCTAssertEqual(w1, 0) }
            else if dy > 0 { XCTAssertGreaterThan(w1, 0) }
            else { XCTAssertLessThan(w1, 0) }
        }
    }

    // Bug 13d29fb + INV-M2: MacTextBatcher lossless round-trip & chunk bounds on mixed ASCII/CJK/Emoji
    func testPropTextBatcherLosslessAndBounded() {
        var rng = PlatRNG(state: 2026302)
        let pieces = ["a", "Z", " ", "中", "文", "测", "🚀", "👨‍👩‍👧‍👦", "e\u{0301}", "\n", "1", "🔥"]
        for _ in 0..<400 {
            let s = (0..<rng.int(in: 0...80)).map { _ in rng.pick(pieces) }.joined()
            let batches = MacTextBatcher.batches(for: s, maxCharacters: 16, maxUTF16Units: 20)
            XCTAssertEqual(batches.joined(), s)
            for b in batches {
                XCTAssertFalse(b.isEmpty)
                XCTAssertLessThanOrEqual(b.count, 16)
                if b.count > 1 { XCTAssertLessThanOrEqual(b.utf16.count, 20) }
            }
        }
    }

    // Bug 13d29fb + INV-M9: URL percent-encoding validity (bare % escaped) & idempotence
    func testPropURLPercentEncodingValidAndIdempotent() {
        var rng = PlatRNG(state: 2026303)
        let tokens = ["hello", "world", "中文", "100%", "C++", "%E4%BD%A0", "%ZZ", "%2", "a b", "foo/bar", "x=1&y=2"]
        for _ in 0..<400 {
            let raw = "https://www.baidu.com/s?wd=" + (0..<rng.int(in: 1...4)).map { _ in rng.pick(tokens) }.joined(separator: " ")
            let enc1 = AppMapping.percentEncodedURLString(from: raw)
            XCTAssertNotNil(URL(string: enc1), "Encoded URL invalid: \(enc1) from \(raw)")
            let enc2 = AppMapping.percentEncodedURLString(from: enc1)
            XCTAssertEqual(enc2, enc1, "Not idempotent: \(enc1) -> \(enc2)")
        }
    }

    // Bug 96963bf + INV-M4: TypeInputPlanner focus guard precedes every destructive step; non-input ALWAYS rejected
    func testPropTypeInputPlannerFocusGuard() {
        var rng = PlatRNG(state: 2026304)
        let inputRoles = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
        let nonInputRoles: [String?] = ["AXGroup", "AXButton", "AXWindow", "AXWebArea", nil]
        for _ in 0..<400 {
            let x: Int? = rng.bool() ? rng.pick([0, 500, 1000, rng.int(in: -50...1200)]) : nil
            let y: Int? = x != nil ? rng.pick([0, 500, 1000, rng.int(in: -50...1200)]) : nil
            let clickFirst = rng.bool(), clear = rng.bool(), enter = rng.bool()

            // Non-input & non-editable MUST fail without emitting destructive steps
            let badRole = rng.pick(nonInputRoles)
            let failRes = TypeInputPlanner.makePlan(text: "abc", x: x, y: y, clickFirst: clickFirst, clear: clear, pressEnter: enter, screenW: 1440, screenH: 900, checkFocus: { (badRole, false) })
            guard case .failure = failRes else { XCTFail("Non-input focus must fail"); return }

            // Input focus MUST guard every destructive step with .verifyFocus
            let okRole: String? = rng.bool() ? rng.pick(inputRoles) : "AXGroup"
            let okEdit = (okRole == "AXGroup")
            let okRes = TypeInputPlanner.makePlan(text: "abc", x: x, y: y, clickFirst: clickFirst, clear: clear, pressEnter: enter, screenW: 1440, screenH: 900, checkFocus: { (okRole, okEdit) })
            guard case .success(let steps) = okRes else { XCTFail("Input focus must succeed"); return }
            if clickFirst, x != nil, y != nil {
                guard case .click(let cx, let cy) = steps.first else { XCTFail("Missing leading click"); return }
                XCTAssertTrue(cx >= 0 && cx < 1440 && cy >= 0 && cy < 900)
            }
            for (i, st) in steps.enumerated() {
                switch st {
                case .cmdA, .backspace, .unicode, .enter:
                    XCTAssertTrue(i > 0 && steps[i - 1] == .verifyFocus, "Destructive step \(st) at \(i) not immediately preceded by .verifyFocus in \(steps)")
                default: break
                }
            }
        }
    }

    // Bug 96963bf + INV-M6: prioritizeUIA structural bounds & isGeometryMismatched soundness
    func testPropPrioritizeUIAAndGeometrySoundness() {
        var rng = PlatRNG(state: 2026305)
        let types = ["Input", "Btn", "Link", "Combo", "Tab", "WeirdType"]
        for _ in 0..<200 {
            let n = rng.int(in: 0...100)
            let cands = (0..<n).map { i -> UIACandidate in
                let t = rng.pick(types)
                return UIACandidate(
                    t: t,
                    n: "  \t项\(rng.int(in: 0...15))   名字\n\(i)   ",
                    cxNorm: rng.int(in: -200...1200), cyNorm: rng.int(in: -200...1200),
                    isInWebArea: rng.bool(), isBrowserAddressBar: i == 0 && rng.bool(), isBookmarkBar: t == "Combo" && rng.bool()
                )
            }
            let out = WindowContextCollector.prioritizeUIA(cands)
            XCTAssertLessThanOrEqual(out.count, 32)
            var keys = Set<String>()
            for (idx, e) in out.enumerated() {
                XCTAssertEqual(e.id, idx + 1)
                XCTAssertTrue((0...1000).contains(e.x) && (0...1000).contains(e.y))
                XCTAssertLessThanOrEqual(e.n.count, 24)
                XCTAssertFalse(e.n.contains("  "))
                XCTAssertTrue(keys.insert("\(e.t)|\(e.n)|\(e.x)|\(e.y)").inserted)
            }
        }
        // Geometry mismatch on NaN/Inf/<=0
        for bad in [Double.nan, Double.infinity, -Double.infinity, 0.0, -50.0] {
            XCTAssertTrue(WindowContextCollector.isGeometryMismatched(axW: 1000, axH: 800, cgW: bad, cgH: 800))
            XCTAssertTrue(WindowContextCollector.isGeometryMismatched(axW: 1000, axH: 800, cgW: 1000, cgH: bad))
        }
    }

    // Differential oracle PBT for O(1) FloatRingBuffer vs reference Array + VoiceLevelSmoother/PartialThrottle/AEC
    func testPropFloatRingBufferEquivalenceAndAudioBounds() {
        var rng = PlatRNG(state: 2026306)
        for _ in 0..<150 {
            let cap = rng.int(in: 1...64)
            var ring = FloatRingBuffer(capacity: cap)
            var ref: [Float] = []
            for _ in 0..<60 {
                switch rng.int(in: 0...4) {
                case 0: // append
                    let chunk = (0..<rng.int(in: 0...(cap + 12))).map { _ in rng.float(in: -1...1) }
                    ring.append(contentsOf: chunk)
                    ref.append(contentsOf: chunk)
                    if ref.count > cap { ref.removeFirst(ref.count - cap) }
                case 1: // popFrame
                    let k = rng.int(in: 0...(cap + 4))
                    let got = ring.popFrame(k)
                    let take = min(k, ref.count)
                    let exp = Array(ref.prefix(take))
                    ref.removeFirst(take)
                    XCTAssertEqual(got, exp)
                case 2: // dropFirst
                    let k = rng.int(in: 0...(cap + 4))
                    ring.dropFirst(k)
                    ref.removeFirst(min(k, ref.count))
                case 3: // trimToLast
                    let m = rng.int(in: 0...cap)
                    ring.trimToLast(m)
                    if ref.count > m { ref.removeFirst(ref.count - m) }
                default: // removeAll
                    ring.removeAll(); ref.removeAll()
                }
                XCTAssertEqual(ring.count, ref.count)
                XCTAssertEqual(ring.first, ref.first)
                XCTAssertEqual(ring.toArray(), ref)
            }
        }

        // VoiceLevelSmoother bounds + non-finite safety
        var smoother = VoiceLevelSmoother()
        for _ in 0..<200 {
            let rms = rng.pick([Float.nan, Float.infinity, -Float.infinity, -1.0, 0.0, rng.float(in: 0...10)])
            let lv = smoother.processRms(rms)
            XCTAssertTrue(lv.isFinite && lv >= 0 && lv <= 1)
        }
        // Bug c9ca118: Mac voiceProcessingAECSupported must stay false
        XCTAssertFalse(MacPlatformServices(modelsDir: nil).voiceProcessingAECSupported)
    }
}
