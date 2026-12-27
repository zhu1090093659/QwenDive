import XCTest
@testable import QwenDiveCore

final class CoreFoundationTests: XCTestCase {
    func testKeyframeBytesAreBigEndianAfterTag() {
        let payload = Data([0xFF, 0xD8, 0xFF])
        let frame = BinaryFrameCodec.keyframe(jpegData: payload, width: 1920, height: 1080)
        XCTAssertEqual(Array(frame.prefix(5)), [0x01, 0x07, 0x80, 0x04, 0x38])
        XCTAssertEqual(frame.count, 8)
    }
    func testTextProcessingSenseVoiceAndFilters() {
        let r = TextProcessing.processSenseVoice(rawText: "<|zh|><|HAPPY|><|Speech|>帮我打开克罗姆")
        XCTAssertEqual(r.text, "帮我打开Chrome")
        XCTAssertEqual(r.emotion, "HAPPY")
        XCTAssertEqual(TextProcessing.voiceDecision("确认执行。"), true)
        XCTAssertEqual(TextProcessing.voiceDecision("取消执行"), false)
        XCTAssertNil(TextProcessing.voiceDecision("今天天气不错"))
        XCTAssertTrue(TextProcessing.isJunkText("谢谢观看"))
        XCTAssertTrue(TextProcessing.isJunkText("aaaaa"))
    }
    func testServerEventParseExecBatchAndTranscript() throws {
        let raw = #"{"type":"exec_batch","req_id":"abc","mode":"fast","actions":[{"act":"click","x":123,"y":456}]}"#
        let ev = try ServerEvent.parse(jsonData: Data(raw.utf8))
        guard case let .execBatch(reqId, mode, actions) = ev else { return XCTFail("wrong case") }
        XCTAssertEqual(reqId, "abc")
        XCTAssertEqual(mode, "fast")
        XCTAssertEqual(actions.first?.x, 123)
        let lt = OutgoingMessage.localTranscript(uttId: "u1", text: "hi", asrMs: 42.12, aedTags: ["Speech"], emotion: "NEUTRAL", voiceprintScore: nil, voiceprintZone: "owner", rmsPeak: 0.05, winCtx: WinContext(screenW: 1440, screenH: 900, foregroundTitle: "Safari | Apple", openWindows: ["Safari | Apple"], cursorXY: [1, 2], uia: nil), memoryRecent: ["m"], drawOverlayBase64: nil).jsonObject()
        XCTAssertEqual(lt["type"] as? String, "local_transcript")
        let wc = lt["win_ctx"] as? [String: Any]
        XCTAssertEqual(wc?["foreground_title"] as? String, "Safari | Apple")
        XCTAssertNil(wc?["uia"])
    }
}
