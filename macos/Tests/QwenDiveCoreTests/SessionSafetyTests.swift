import XCTest
import Foundation
@testable import QwenDiveCore

// MARK: - Safety test doubles (private to this file; fully offline)

private final class SafetyMockTransport: TransportBridge {
    private let lock = NSLock()
    private var _onEvent: ((ServerEvent) -> Void)?
    private var _onConnectionState: ((Bool, String) -> Void)?
    private var _messages: [OutgoingMessage] = []

    var onEvent: ((ServerEvent) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onEvent }
        set { lock.lock(); _onEvent = newValue; lock.unlock() }
    }
    var onConnectionState: ((Bool, String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onConnectionState }
        set { lock.lock(); _onConnectionState = newValue; lock.unlock() }
    }

    var onMessageSent: ((OutgoingMessage) -> Void)?

    func connect() {}
    func disconnect() {}
    func send(_ message: OutgoingMessage) {
        lock.lock(); _messages.append(message); lock.unlock()
        onMessageSent?(message)
    }
    func sendBinaryKeyframe(_ data: Data) {}

    var messages: [OutgoingMessage] { lock.lock(); defer { lock.unlock() }; return _messages }
    var localTranscriptTexts: [String] {
        messages.compactMap { if case let .localTranscript(_, t, _, _, _, _, _, _, _, _, _) = $0 { return t }; return nil }
    }
    var manualBargeInCount: Int {
        messages.filter { if case .manualBargeIn = $0 { return true }; return false }.count
    }
    func execResult(for reqId: String) -> ExecBatchResult? {
        for m in messages.reversed() {
            if case let .execResult(rid, r) = m, rid == reqId { return r }
        }
        return nil
    }
}

private final class SafetyMockPlatform: PlatformServices {
    private let lock = NSLock()
    private var _foregroundTitle = ""
    private var _coordWarning: String? = nil
    private var _executedActs: [String] = []
    private var _performedShortcuts: [LocalShortcutAction] = []
    private var _spokenTexts: [String] = []

    var transcriptHandler: ((EdgeTranscriptInfo) -> Void)?
    var partialHandler: ((String) -> Void)?
    var onExecute: ((ExecAction, () -> Bool) throws -> String)?

    var foregroundTitle: String {
        get { lock.lock(); defer { lock.unlock() }; return _foregroundTitle }
        set { lock.lock(); _foregroundTitle = newValue; lock.unlock() }
    }
    var coordWarning: String? {
        get { lock.lock(); defer { lock.unlock() }; return _coordWarning }
        set { lock.lock(); _coordWarning = newValue; lock.unlock() }
    }
    var executedActs: [String] { lock.lock(); defer { lock.unlock() }; return _executedActs }
    var performedShortcuts: [LocalShortcutAction] { lock.lock(); defer { lock.unlock() }; return _performedShortcuts }
    var spokenTexts: [String] { lock.lock(); defer { lock.unlock() }; return _spokenTexts }

    func captureWindowContext(includeUIA: Bool) -> WinContext {
        WinContext(
            foregroundTitle: foregroundTitle,
            platform: "macos",
            coordWarning: coordWarning
        )
    }

    func executeAction(_ action: ExecAction, abortFlag: () -> Bool) throws -> String {
        lock.lock()
        _executedActs.append(action.act)
        let hook = onExecute
        lock.unlock()
        if let hook { return try hook(action, abortFlag) }
        return "\(action.act):ok"
    }

    func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void) {
        transcriptHandler = onTranscript
        partialHandler = onPartial
    }
    func stopListening() {
        transcriptHandler = nil
        partialHandler = nil
    }
    func speak(_ text: String) { lock.lock(); _spokenTexts.append(text); lock.unlock() }
    func performShortcut(_ action: LocalShortcutAction) {
        lock.lock(); _performedShortcuts.append(action); lock.unlock()
    }
}

private final class SafetyMockVoiceprint: VoiceprintManaging {
    var enabled: Bool = false
    var statusLabel: String = "mock"
    var evaluateResult: (pass: Bool, zone: String, score: Double?) = (true, "owner", 0.95)
    func evaluate(embedding: [Float]) -> (pass: Bool, zone: String, score: Double?) { evaluateResult }
}

private final class SafetyMockMemory: MemoryStoring {
    func recentSummary(limit: Int) -> [String] { [] }
    func search(query: String, minutesAgo: Double?, limit: Int) -> [MemoryHit] { [] }
}

private final class SafetyMockSubtasks: SubtaskRunning {}

private final class SafetyStateRecorder {
    private let lock = NSLock()
    private var _states: [(String, String)] = []
    private var _logs: [String] = []
    private var _ignored: [(String, String)] = []

    var states: [(String, String)] { lock.lock(); defer { lock.unlock() }; return _states }
    var logs: [String] { lock.lock(); defer { lock.unlock() }; return _logs }
    var ignored: [(String, String)] { lock.lock(); defer { lock.unlock() }; return _ignored }

    func addState(_ s: String, _ c: String) { lock.lock(); _states.append((s, c)); lock.unlock() }
    func addLog(_ l: String) { lock.lock(); _logs.append(l); lock.unlock() }
    func addIgnored(_ t: String, _ r: String) { lock.lock(); _ignored.append((t, r)); lock.unlock() }
}

// MARK: - Tests

final class SessionSafetyTests: XCTestCase {
    private struct Env {
        let engine: SessionEngine
        let transport: SafetyMockTransport
        let platform: SafetyMockPlatform
        let vp: SafetyMockVoiceprint
        let recorder: SafetyStateRecorder
    }

    private func makeEnv(config: AppConfig = AppConfig(voiceprintEnabled: false)) -> Env {
        let transport = SafetyMockTransport()
        let platform = SafetyMockPlatform()
        let vp = SafetyMockVoiceprint()
        vp.enabled = config.voiceprintEnabled
        let recorder = SafetyStateRecorder()
        let engine = SessionEngine(
            config: config,
            transport: transport,
            platform: platform,
            voiceprint: vp,
            shortcuts: ShortcutEngine(),
            memory: SafetyMockMemory(),
            subtasks: SafetyMockSubtasks()
        )
        let cb = engine.callbacks
        cb.onState = { s, c in recorder.addState(s, c) }
        cb.onLog = { l in recorder.addLog(l) }
        cb.onIgnored = { t, r in recorder.addIgnored(t, r) }
        return Env(engine: engine, transport: transport, platform: platform, vp: vp, recorder: recorder)
    }

    private func expectExecResult(_ transport: SafetyMockTransport, reqId: String, description: String) -> XCTestExpectation {
        let exp = expectation(description: description)
        let lock = NSLock()
        var fulfilled = false
        let prev = transport.onMessageSent
        transport.onMessageSent = { m in
            prev?(m)
            if case let .execResult(rid, _) = m, rid == reqId {
                lock.lock()
                if !fulfilled {
                    fulfilled = true
                    lock.unlock()
                    exp.fulfill()
                } else {
                    lock.unlock()
                }
            }
        }
        return exp
    }

    func testStaticAppNameAndDismissPhraseHelpers() {
        XCTAssertEqual(SessionEngine.appNamePart(of: "Google Chrome | B站首页"), "Google Chrome")
        XCTAssertEqual(SessionEngine.appNamePart(of: "  DeepSeek Harness  |  对话 "), "DeepSeek Harness")
        XCTAssertEqual(SessionEngine.appNamePart(of: "Safari"), "Safari")
        XCTAssertEqual(SessionEngine.appNamePart(of: ""), "")

        let positives = [
            "退下", "退一下", "退下吧", "退一下吧", "不用你了", "你不用了",
            "休息吧", "休息一下吧", "没事了退下", "退下吧。", "退下呢", "不用你了吧",
            "退一下吧，不用你了。", " 退一下！",
        ]
        for p in positives {
            XCTAssertTrue(SessionEngine.isDismissPhrase(p), "Should dismiss: \(p)")
        }
        let negatives = ["", "帮我退一下货", "打开记事本", "休息一下再看", "搜索怎么退一下款"]
        for n in negatives {
            XCTAssertFalse(SessionEngine.isDismissPhrase(n), "Should not dismiss: \(n)")
        }
    }

    func testForegroundMismatchWithoutFocusBlocksWholeBatch() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.platform.foregroundTitle = "Google Chrome | B站"
        env.engine.submitText("帮我在B站搜一下小姐姐跳舞")

        env.platform.foregroundTitle = "DeepSeek Harness | QwenDive"
        let exp = expectExecResult(env.transport, reqId: "b-mismatch", description: "mismatch execResult")
        env.transport.onEvent?(.execBatch(
            reqId: "b-mismatch", mode: "fast",
            actions: [ExecAction(act: "click", x: 500, y: 500), ExecAction(act: "type", text: "抱怨文字")]
        ))
        wait(for: [exp], timeout: 3.0)

        let result = env.transport.execResult(for: "b-mismatch")
        XCTAssertEqual(result?.ok, false)
        XCTAssertTrue(result?.error?.contains("DeepSeek Harness") ?? false, "error=\(String(describing: result?.error))")
        XCTAssertTrue(result?.error?.contains("Google Chrome") ?? false)
        XCTAssertTrue(env.platform.executedActs.isEmpty, "No click/type must run when switched to another app")
        env.engine.stop()
    }

    func testForegroundMismatchWithMatchingFocusWindowRecovers() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.platform.foregroundTitle = "Google Chrome | B站"
        env.engine.submitText("帮我在B站搜一下小姐姐跳舞")

        env.platform.foregroundTitle = "DeepSeek Harness | QwenDive"
        env.platform.onExecute = { [weak platform = env.platform] action, _ in
            if action.act == "focus_window" {
                platform?.foregroundTitle = "Google Chrome | B站"
            }
            return "\(action.act):ok"
        }
        let exp = expectExecResult(env.transport, reqId: "b-recover", description: "recover execResult")
        env.transport.onEvent?(.execBatch(
            reqId: "b-recover", mode: "fast",
            actions: [
                ExecAction(act: "focus_window", app: "Google Chrome"),
                ExecAction(act: "click", x: 500, y: 500),
                ExecAction(act: "type", text: "小姐姐跳舞"),
            ]
        ))
        wait(for: [exp], timeout: 3.0)

        let result = env.transport.execResult(for: "b-recover")
        XCTAssertEqual(result?.ok, true, "error=\(String(describing: result?.error))")
        XCTAssertEqual(env.platform.executedActs, ["focus_window", "click", "type"])
        env.engine.stop()
    }

    func testForegroundMismatchWhenFocusDoesNotRestoreStillBlocksPhysical() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.platform.foregroundTitle = "Google Chrome | B站"
        env.engine.submitText("打开网页")
        env.platform.foregroundTitle = "DeepSeek Harness | QwenDive"

        let exp = expectExecResult(env.transport, reqId: "b-focus-fail", description: "focus fail execResult")
        env.transport.onEvent?(.execBatch(
            reqId: "b-focus-fail", mode: "fast",
            actions: [ExecAction(act: "focus_window", app: "Google Chrome"), ExecAction(act: "click", x: 10, y: 10)]
        ))
        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(env.transport.execResult(for: "b-focus-fail")?.ok, false)
        XCTAssertEqual(env.platform.executedActs, ["focus_window"], "click must not run after failed refocus")
        env.engine.stop()
    }

    func testCoordWarningBlocksTypeAction() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.platform.foregroundTitle = "Google Chrome | B站"
        env.engine.submitText("输入文字")
        env.platform.coordWarning = "window_on_secondary_display"

        let exp = expectExecResult(env.transport, reqId: "b-coord", description: "coord warning execResult")
        env.transport.onEvent?(.execBatch(
            reqId: "b-coord", mode: "fast",
            actions: [ExecAction(act: "type", text: "hello")]
        ))
        wait(for: [exp], timeout: 3.0)

        let result = env.transport.execResult(for: "b-coord")
        XCTAssertEqual(result?.ok, false)
        XCTAssertTrue(result?.error?.contains("坐标环境不可靠") ?? false)
        XCTAssertTrue(result?.error?.contains("window_on_secondary_display") ?? false)
        XCTAssertTrue(env.platform.executedActs.isEmpty)
        env.engine.stop()
    }

    func testSpeakTextDuringFailedBatchIsHeldThenDiscardedAndThrowStopsRest() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.platform.foregroundTitle = "Google Chrome | B站"
        env.engine.submitText("往输入框打字")

        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        env.platform.onExecute = { action, _ in
            if action.act == "type" {
                started.signal()
                _ = release.wait(timeout: .now() + 2.0)
                throw NSError(domain: "SafetyTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "focus_not_input"])
            }
            return "\(action.act):ok"
        }

        let execExp = expectExecResult(env.transport, reqId: "b-fail-speak", description: "failed batch execResult")
        env.transport.onEvent?(.execBatch(
            reqId: "b-fail-speak", mode: "fast",
            actions: [ExecAction(act: "type", text: "abc"), ExecAction(act: "click", x: 10, y: 10)]
        ))
        XCTAssertEqual(started.wait(timeout: .now() + 2.0), .success, "Batch should be executing type")

        let beforeCount = env.recorder.states.count
        env.transport.onEvent?(.speakText(turnId: 1, text: "好的"))
        let duringNewStates = Array(env.recorder.states.dropFirst(beforeCount))
        XCTAssertFalse(duringNewStates.contains { $0.0 == "listening" }, "speak_text during batch must not flip state to listening")
        XCTAssertFalse(duringNewStates.contains { $0.1 == "好的" })

        release.signal()
        wait(for: [execExp], timeout: 3.0)

        let result = env.transport.execResult(for: "b-fail-speak")
        XCTAssertEqual(result?.ok, false)
        XCTAssertNotNil(result?.error)
        XCTAssertEqual(env.platform.executedActs, ["type"], "click after throwing type must not execute")
        XCTAssertTrue(env.recorder.states.contains { $0.0 == "listening" && $0.1 == "这步没做成，已安全停下" })
        XCTAssertFalse(env.recorder.states.contains { $0.1 == "好的" }, "Premature fake reply must be discarded")
        XCTAssertFalse(env.platform.spokenTexts.contains("好的"))
        XCTAssertTrue(env.recorder.logs.contains { $0.contains("好的") })
        env.engine.stop()
    }

    func testSpeakTextDuringSuccessfulBatchDeliveredAfterCompletion() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.platform.foregroundTitle = "Google Chrome | B站"
        env.engine.submitText("点一下")

        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        env.platform.onExecute = { action, _ in
            if action.act == "click" {
                started.signal()
                _ = release.wait(timeout: .now() + 2.0)
            }
            return "\(action.act):ok"
        }
        let execExp = expectExecResult(env.transport, reqId: "b-ok-speak", description: "ok batch execResult")
        env.transport.onEvent?(.execBatch(
            reqId: "b-ok-speak", mode: "fast",
            actions: [ExecAction(act: "click", x: 10, y: 10)]
        ))
        XCTAssertEqual(started.wait(timeout: .now() + 2.0), .success)

        env.transport.onEvent?(.speakText(turnId: 2, text: "已经点好了"))
        XCTAssertFalse(env.recorder.states.contains { $0.1 == "已经点好了" }, "Reply must wait for batch completion")

        release.signal()
        wait(for: [execExp], timeout: 3.0)
        XCTAssertEqual(env.transport.execResult(for: "b-ok-speak")?.ok, true)
        XCTAssertEqual(env.recorder.states.last?.0, "listening")
        XCTAssertEqual(env.recorder.states.last?.1, "已经点好了")
        env.engine.stop()
    }

    func testSearchShortcutsMatchCleanKeywordsAndSkipInputBoxes() {
        let sc = ShortcutEngine()
        XCTAssertEqual(
            sc.match("帮我在哔哩哔哩搜一下有没有小姐姐跳舞的视频", annotateOnly: false),
            .webSearch(engine: "bilibili", query: "小姐姐跳舞的视频")
        )
        XCTAssertEqual(
            sc.match("在哔哩哔哩给我搜几个小姐姐跳舞的视频", annotateOnly: false),
            .webSearch(engine: "bilibili", query: "小姐姐跳舞的视频")
        )
        XCTAssertEqual(
            sc.match("在哔哩哔哩里搜舞蹈教学", annotateOnly: false),
            .webSearch(engine: "bilibili", query: "舞蹈教学")
        )
        XCTAssertEqual(
            sc.match("帮我在 B 站搜一下 小姐姐", annotateOnly: false),
            .webSearch(engine: "bilibili", query: "小姐姐")
        )
        XCTAssertEqual(
            sc.match("B站搜千跃", annotateOnly: false),
            .webSearch(engine: "bilibili", query: "千跃")
        )
        XCTAssertEqual(
            sc.match("哔哩哔哩搜索 手工", annotateOnly: false),
            .webSearch(engine: "bilibili", query: "手工")
        )
        XCTAssertEqual(
            sc.match("百度搜一下 家常菜吧", annotateOnly: false),
            .webSearch(engine: "baidu", query: "家常菜")
        )
        XCTAssertEqual(
            sc.match("去百度搜 天气", annotateOnly: false),
            .webSearch(engine: "baidu", query: "天气")
        )
        XCTAssertEqual(
            sc.match("谷歌搜索 大模型", annotateOnly: false),
            .webSearch(engine: "google", query: "大模型")
        )

        XCTAssertNil(sc.match("用哔哩哔哩这个搜索框搜小姐姐", annotateOnly: false))
        XCTAssertNil(sc.match("在哔哩哔哩搜索框里搜小姐姐", annotateOnly: false))
        XCTAssertNil(sc.match("帮我在哔哩哔哩搜一下小姐姐", annotateOnly: true))

        // Mock shortcut path: SessionEngine uploads nothing for local search shortcut.
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "在哔哩哔哩给我搜几个小姐姐跳舞的视频", rmsPeak: 0.05))
        XCTAssertEqual(env.platform.performedShortcuts, [.webSearch(engine: "bilibili", query: "小姐姐跳舞的视频")])
        XCTAssertTrue(env.transport.localTranscriptTexts.isEmpty)
        env.engine.stop()
    }

    func testDismissPhraseSleepsLocallyWithoutUpload() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        XCTAssertTrue(env.engine.sessionActive)

        let noLocalTranscript = expectation(description: "no localTranscript for dismiss")
        noLocalTranscript.isInverted = true
        env.transport.onMessageSent = { m in
            if case .localTranscript = m { noLocalTranscript.fulfill() }
        }

        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "退一下吧，不用你了。", rmsPeak: 0.05))
        XCTAssertFalse(env.engine.sessionActive)
        XCTAssertEqual(env.recorder.states.last?.0, "sleeping")
        XCTAssertEqual(env.recorder.states.last?.1, "好的，已退下休眠")
        XCTAssertTrue(env.transport.localTranscriptTexts.isEmpty)
        XCTAssertGreaterThanOrEqual(env.transport.manualBargeInCount, 1, "triggerStop notifies gateway via manual_barge_in")
        wait(for: [noLocalTranscript], timeout: 0.3)
        env.engine.stop()
    }

    func testIdleAbortPhraseStopsLocallyWithoutPlannerUpload() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        let beforeBarge = env.transport.manualBargeInCount

        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "停一下。", rmsPeak: 0.05))
        XCTAssertGreaterThan(env.transport.manualBargeInCount, beforeBarge)
        XCTAssertTrue(env.transport.localTranscriptTexts.isEmpty)
        env.engine.stop()
    }

    func testLowScoreUncertainVoiceprintIgnoredOutsideFollowupWindow() {
        var cfg = AppConfig(voiceprintEnabled: true)
        cfg.listenMode = "smart"
        let env = makeEnv(config: cfg)
        env.vp.enabled = true
        env.vp.evaluateResult = (true, "uncertain", 0.3)
        env.engine.start()
        env.engine.setSessionActive(true)

        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "到了呀", rmsPeak: 0.05, embedding: [1, 0]))
        XCTAssertEqual(env.recorder.ignored.last?.0, "到了呀")
        XCTAssertTrue(env.transport.localTranscriptTexts.isEmpty, "uncertain(0.3) outside followup must not upload")

        // Inside 15s follow-up window after a prior command, follow-up speech is allowed.
        env.engine.submitText("先别动")
        let exp = expectation(description: "followup uncertain transcript uploaded")
        env.transport.onMessageSent = { m in
            if case let .localTranscript(_, t, _, _, _, _, _, _, _, _, _) = m, t == "到了呀，继续" {
                exp.fulfill()
            }
        }
        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "到了呀，继续", rmsPeak: 0.05, embedding: [1, 0]))
        wait(for: [exp], timeout: 3.0)
        env.engine.stop()
    }

    func testFailureSpeaksConciseReasonWhenVoiceReplyEnabledAndDiscardsFakeReply() {
        let env = makeEnv()
        env.engine.setVoiceReplyEnabled(true)
        env.engine.start()
        env.engine.setSessionActive(true)
        env.platform.foregroundTitle = "Google Chrome | B站"
        env.engine.submitText("往输入框打字")
        env.platform.onExecute = { action, _ in
            if action.act == "type" {
                throw NSError(domain: "SafetyTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "focus_not_input: 测试焦点非输入框"])
            }
            return "\(action.act):ok"
        }

        let execExp = expectExecResult(env.transport, reqId: "b-fail-voice", description: "failed batch voice hint")
        env.transport.onEvent?(.execBatch(reqId: "b-fail-voice", mode: "fast", actions: [ExecAction(act: "type", text: "abc")]))
        env.transport.onEvent?(.speakText(turnId: 1, text: "好的"))
        wait(for: [execExp], timeout: 3.0)

        XCTAssertFalse(env.platform.spokenTexts.contains("好的"), "fake success reply must never be spoken")
        XCTAssertTrue(env.platform.spokenTexts.contains("没找到输入框，已停下"), "spoken failure reason missing: \(env.platform.spokenTexts)")
        XCTAssertTrue(env.recorder.states.contains { $0.0 == "listening" && $0.1 == "这步没做成，已安全停下" })
        env.engine.stop()
    }
}
