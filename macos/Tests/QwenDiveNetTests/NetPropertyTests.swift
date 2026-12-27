import Foundation
import XCTest
@testable import QwenDiveNet

private struct NetRNG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func int(in range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % (UInt64(range.upperBound - range.lowerBound) + 1)) }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func pick<T>(_ items: [T]) -> T { items[Int(next() % UInt64(items.count))] }
}

final class NetPropertyTests: XCTestCase {
    // Bug 252bd39 + INV-M12: Malformed fingerprint ALWAYS fails closed; valid formatted fingerprint matches; backoff/jitter bounded
    func testPropFingerprintFailClosedAndBackoffBounds() {
        var rng = NetRNG(state: 2026201)
        let sepChars = [":", "-", " ", "\t", "\n"]
        for _ in 0..<300 {
            let der = Data((0..<rng.int(in: 16...96)).map { _ in UInt8(rng.next() & 0xFF) })
            let sha = URLSessionTransport.sha256Hex(of: der)

            // Non-empty separator-only fingerprint MUST fail closed (never treated as empty/disabled)
            let malformed = (0..<rng.int(in: 1...8)).map { _ in rng.pick(sepChars) }.joined()
            if !malformed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let tBad = URLSessionTransport(serverURL: "wss://127.0.0.1:8151", token: "t", certFingerprintSHA256: malformed)
                XCTAssertFalse(tBad.matchesConfiguredFingerprint(certificateDER: der), "Malformed fingerprint '\(malformed)' bypassed pinning")
            }

            // Formatted valid SHA-256 with random uppercase + colons/hyphens MUST match
            var formatted = ""
            for (idx, ch) in sha.enumerated() {
                if idx > 0 && idx % 2 == 0 { formatted += rng.pick(["", ":", "-"]) }
                formatted += rng.next() & 1 == 0 ? String(ch).uppercased() : String(ch)
            }
            let tGood = URLSessionTransport(serverURL: "wss://127.0.0.1:8151", token: "t", certFingerprintSHA256: formatted)
            XCTAssertTrue(tGood.matchesConfiguredFingerprint(certificateDER: der))

            // Wrong DER MUST fail when pinned
            var other = der; other[0] ^= 0xFF
            XCTAssertFalse(tGood.matchesConfiguredFingerprint(certificateDER: other))

            // Backoff & jitter bounds
            let att = rng.int(in: -50...500)
            let b = URLSessionTransport.reconnectBackoff(attempt: att)
            XCTAssertGreaterThanOrEqual(b, 1.0)
            XCTAssertLessThanOrEqual(b, 15.0)
            let j = URLSessionTransport.jitteredDelay(base: b, randomUnit: rng.unit() * 2.0 - 0.5)
            XCTAssertGreaterThanOrEqual(j, b * 0.8 - 1e-9)
            XCTAssertLessThanOrEqual(j, b * 1.2 + 1e-9)
        }
    }
}
