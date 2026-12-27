import XCTest
@testable import QwenDiveCore

final class VoiceprintAndShortcutTests: XCTestCase {
    private func tempProfilePath() -> String {
        let dir = NSTemporaryDirectory() + "/qd_vp_test_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/owner.json"
    }

    func testVoiceprintThresholdsStashConfirmAndEMA() {
        let path = tempProfilePath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }

        let vp = VoiceprintProfile(profilePath: path)
        XCTAssertEqual(vp.statusLabel, "自动学习中(0/2)")
        let learning = vp.evaluate(embedding: [1, 0])
        XCTAssertTrue(learning.pass)
        XCTAssertEqual(learning.zone, "learning")
        XCTAssertNil(learning.score)

        // Two verified utterances calibrate the owner profile.
        vp.stashCandidate(uttId: "u1", embedding: [2, 0]) // non-unit input should be normalised
        XCTAssertFalse(vp.confirmOwnerUtterance("u1"))
        XCTAssertEqual(vp.statusLabel, "自动学习中(1/2)")
        vp.stashCandidate(uttId: "u2", embedding: [1, 0])
        XCTAssertTrue(vp.confirmOwnerUtterance("u2"))
        XCTAssertEqual(vp.statusLabel, "自适应已锁定(2样本)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))

        // >0.48 owner, [0.30, 0.48) uncertain (still passes), <0.30 stranger (rejected).
        let owner = vp.evaluate(embedding: [1, 0])
        XCTAssertTrue(owner.pass)
        XCTAssertEqual(owner.zone, "owner")
        XCTAssertEqual(owner.score ?? 0, 1.0, accuracy: 0.002)

        let unc = vp.evaluate(embedding: [0.4, 0.916515138991168])
        XCTAssertTrue(unc.pass)
        XCTAssertEqual(unc.zone, "uncertain")
        XCTAssertEqual(unc.score ?? 0, 0.4, accuracy: 0.002)

        let stranger = vp.evaluate(embedding: [0, 1])
        XCTAssertFalse(stranger.pass)
        XCTAssertEqual(stranger.zone, "stranger")
        XCTAssertEqual(stranger.score ?? 1, 0.0, accuracy: 0.002)

        // Confirm again for EMA update (>= 0.45 similarity).
        vp.stashCandidate(uttId: "u3", embedding: [1, 0.05])
        XCTAssertTrue(vp.confirmOwnerUtterance("u3"))
        XCTAssertEqual(vp.statusLabel, "自适应已锁定(3样本)")

        // Low-similarity utterance must never drift the owner vector.
        vp.stashCandidate(uttId: "bad", embedding: [0, 1])
        XCTAssertFalse(vp.confirmOwnerUtterance("bad"))
        XCTAssertEqual(vp.statusLabel, "自适应已锁定(3样本)")

        // Persistence across instances.
        let reloaded = VoiceprintProfile(profilePath: path)
        XCTAssertTrue(reloaded.statusLabel.hasPrefix("自适应已锁定"))
        XCTAssertEqual(reloaded.evaluate(embedding: [1, 0]).zone, "owner")

        // Enabled toggle and status label.
        reloaded.enabled = false
        XCTAssertEqual(reloaded.statusLabel, "已暂停")
        let disabled = reloaded.evaluate(embedding: [0, 1])
        XCTAssertTrue(disabled.pass)
        XCTAssertEqual(disabled.zone, "disabled")
        reloaded.enabled = true

        // Clear profile removes state and file.
        vp.clearProfile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(vp.statusLabel, "自动学习中(0/2)")
        XCTAssertEqual(vp.evaluate(embedding: [1, 0]).zone, "learning")
    }

    func testShortcutMatchingAndAnnotateOnly() {
        let sc = ShortcutEngine()

        XCTAssertNil(sc.match("打开计算器", annotateOnly: true))
        XCTAssertNil(sc.match("静音", annotateOnly: true))

        XCTAssertEqual(sc.match("打开记事本", annotateOnly: false), .openApp(name: "TextEdit"))
        XCTAssertEqual(sc.match("QwenDive 帮我打开计算器", annotateOnly: false), .openApp(name: "Calculator"))
        XCTAssertEqual(sc.match("千跃，打开计算器吧", annotateOnly: false), .openApp(name: "Calculator"))
        XCTAssertEqual(sc.match("帮我打开备忘录。", annotateOnly: false), .openApp(name: "Notes"))
        XCTAssertEqual(sc.match("打开浏览器", annotateOnly: false), .openApp(name: "Safari"))
        XCTAssertEqual(sc.match("打开 Safari", annotateOnly: false), .openApp(name: "Safari"))
        XCTAssertEqual(sc.match("打开访达", annotateOnly: false), .openApp(name: "Finder"))
        XCTAssertEqual(sc.match("打开终端", annotateOnly: false), .openApp(name: "Terminal"))
        XCTAssertEqual(sc.match("打开系统设置", annotateOnly: false), .openApp(name: "System Settings"))

        XCTAssertEqual(
            sc.match("打开百度搜 QwenDive", annotateOnly: false),
            .webSearch(engine: "baidu", query: "qwendive")
        )
        XCTAssertEqual(
            sc.match("B站搜千跃", annotateOnly: false),
            .webSearch(engine: "bilibili", query: "千跃")
        )

        XCTAssertEqual(sc.match("静音", annotateOnly: false), .muteToggle)
        XCTAssertEqual(sc.match("音量加", annotateOnly: false), .volume(delta: 10))
        XCTAssertEqual(sc.match("音量调小", annotateOnly: false), .volume(delta: -10))
        XCTAssertEqual(sc.match("暂停播放", annotateOnly: false), .mediaKey(key: "play_pause"))

        XCTAssertEqual(sc.match("往下滑", annotateOnly: false), .scroll(dy: -540))
        XCTAssertEqual(sc.match("往上滑", annotateOnly: false), .scroll(dy: 540))
        XCTAssertEqual(sc.match("滚到底部", annotateOnly: false), .hotkey(keys: ["end"]))
        XCTAssertEqual(sc.match("复制", annotateOnly: false), .hotkey(keys: ["cmd", "c"]))
        XCTAssertEqual(sc.match("截图", annotateOnly: false), .screenshot)

        // Compound / non-shortcut requests must return nil.
        XCTAssertNil(sc.match("打开记事本并写上你好", annotateOnly: false))
        XCTAssertNil(sc.match("帮我总结一下这个页面的内容", annotateOnly: false))
        XCTAssertNil(sc.match("", annotateOnly: false))

        XCTAssertEqual(sc.spokenReply(for: .openApp(name: "Calculator")), "已打开计算器。")
        XCTAssertEqual(sc.spokenReply(for: .muteToggle), "已切换静音。")
    }
}
