import XCTest
import Foundation
@testable import QwenDiveCore

// MARK: - Test doubles

private final class MockTransport: TransportBridge {
    private let lock = NSLock()
    private var _onEvent: ((ServerEvent) -> Void)?
    private var _onConnectionState: ((Bool, String) -> Void)?

    var onEvent: ((ServerEvent) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onEvent }
        set { lock.lock(); _onEvent = newValue; lock.unlock() }
    }
    var onConnectionState: ((Bool, String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onConnectionState }
        set { lock.lock(); _onConnectionState = newValue; lock.unlock() }
    }

    enum WireEntry {
        case message(OutgoingMessage)
        case binary(Data)
    }

    private var _wire: [WireEntry] = []
    private var _connectCalls = 0
    private var _disconnectCalls = 0

    var wire: [WireEntry] { lock.lock(); defer { lock.unlock() }; return _wire }
    var connectCalls: Int { lock.lock(); defer { lock.unlock() }; return _connectCalls }
    var disconnectCalls: Int { lock.lock(); defer { lock.unlock() }; return _disconnectCalls }

    var onMessageSent: ((OutgoingMessage) -> Void)?
    var onBinarySent: ((Data) -> Void)?

    func connect() { lock.lock(); _connectCalls += 1; lock.unlock() }
    func disconnect() { lock.lock(); _disconnectCalls += 1; lock.unlock() }

    func send(_ message: OutgoingMessage) {
        lock.lock(); _wire.append(.message(message)); lock.unlock()
        onMessageSent?(message)
    }

    func sendBinaryKeyframe(_ data: Data) {
        lock.lock(); _wire.append(.binary(data)); lock.unlock()
        onBinarySent?(data)
    }

    func messages() -> [OutgoingMessage] {
        wire.compactMap { if case .message(let m) = $0 { return m } else { return nil } }
    }

    func binaries() -> [Data] {
        wire.compactMap { if case .binary(let d) = $0 { return d } else { return nil } }
    }
}

private final class MockPlatform: PlatformServices {
    private let lock = NSLock()

    private var _startListeningCount = 0
    private var _stopListeningCount = 0
    private var _hotkeyStartCount = 0
    private var _hotkeyStopCount = 0
    private var _stopSpeakingCount = 0
    private var _performedShortcuts: [LocalShortcutAction] = []
    private var _executedActs: [String] = []
    private var _spokenTexts: [String] = []
    private var _micMutedHistory: [Bool] = []

    var transcriptHandler: ((EdgeTranscriptInfo) -> Void)?
    var partialHandler: ((String) -> Void)?
    var speakerOnStart: (() -> Void)?
    var speakerOnFinish: (() -> Void)?
    var hotkeyRedPen: (() -> Void)?
    var hotkeyEscape: (() -> Void)?

    var failsafe = false
    var onExecute: ((ExecAction, () -> Bool) throws -> String)?

    var startListeningCount: Int { lock.lock(); defer { lock.unlock() }; return _startListeningCount }
    var stopListeningCount: Int { lock.lock(); defer { lock.unlock() }; return _stopListeningCount }
    var hotkeyStartCount: Int { lock.lock(); defer { lock.unlock() }; return _hotkeyStartCount }
    var hotkeyStopCount: Int { lock.lock(); defer { lock.unlock() }; return _hotkeyStopCount }
    var stopSpeakingCount: Int { lock.lock(); defer { lock.unlock() }; return _stopSpeakingCount }
    var performedShortcuts: [LocalShortcutAction] { lock.lock(); defer { lock.unlock() }; return _performedShortcuts }
    var executedActs: [String] { lock.lock(); defer { lock.unlock() }; return _executedActs }
    var spokenTexts: [String] { lock.lock(); defer { lock.unlock() }; return _spokenTexts }
    var micMutedHistory: [Bool] { lock.lock(); defer { lock.unlock() }; return _micMutedHistory }

    func resetExecutedActs() {
        lock.lock(); _executedActs.removeAll(); lock.unlock()
    }

    func captureWindowContext(includeUIA: Bool) -> WinContext {
        WinContext(
            screenW: 1440, screenH: 900, foregroundTitle: "Safari | Test",
            openWindows: ["Safari | Test"], cursorXY: [10, 20],
            uia: includeUIA ? [UIAElement(id: 1, t: "Btn", n: "OK", x: 500, y: 500)] : nil,
            platform: "macos"
        )
    }

    func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult? {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        return ScreenshotResult(jpegData: jpeg, base64: jpeg.base64EncodedString(), width: 1920, height: 1080)
    }

    func isCursorInFailsafeCorner() -> Bool { failsafe }

    func executeAction(_ action: ExecAction, abortFlag: () -> Bool) throws -> String {
        lock.lock(); _executedActs.append(action.act); lock.unlock()
        if let onExecute { return try onExecute(action, abortFlag) }
        return "\(action.act):ok"
    }

    func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void) {
        lock.lock(); _startListeningCount += 1; lock.unlock()
        transcriptHandler = onTranscript
        partialHandler = onPartial
    }

    func stopListening() {
        lock.lock(); _stopListeningCount += 1; lock.unlock()
        transcriptHandler = nil
        partialHandler = nil
    }

    func emitTranscript(_ info: EdgeTranscriptInfo) {
        transcriptHandler?(info)
    }

    func setMicrophoneGateMuted(_ muted: Bool) {
        lock.lock(); _micMutedHistory.append(muted); lock.unlock()
    }

    func speak(_ text: String) {
        lock.lock(); _spokenTexts.append(text); lock.unlock()
    }

    func stopSpeaking() {
        lock.lock(); _stopSpeakingCount += 1; lock.unlock()
    }

    func setSpeakerCallbacks(onStart: @escaping () -> Void, onFinish: @escaping () -> Void) {
        speakerOnStart = onStart
        speakerOnFinish = onFinish
    }

    func startHotkeyMonitoring(onRedPen: @escaping () -> Void, onEscape: @escaping () -> Void) {
        lock.lock(); _hotkeyStartCount += 1; lock.unlock()
        hotkeyRedPen = onRedPen
        hotkeyEscape = onEscape
    }

    func stopHotkeyMonitoring() {
        lock.lock(); _hotkeyStopCount += 1; lock.unlock()
    }

    func performShortcut(_ action: LocalShortcutAction) {
        lock.lock(); _performedShortcuts.append(action); lock.unlock()
    }
}

private final class MockVoiceprint: VoiceprintManaging {
    var enabled: Bool = true
    var statusLabel: String = "自动学习中(0/2)"
    var evaluateResult: (pass: Bool, zone: String, score: Double?) = (true, "learning", nil)
    var confirmResult = false
    var confirmCalls: [String] = []
    var stashedIds: [String] = []
    var clearCalls = 0

    func evaluate(embedding: [Float]) -> (pass: Bool, zone: String, score: Double?) { evaluateResult }
    func stashCandidate(uttId: String, embedding: [Float]) { stashedIds.append(uttId) }
    func confirmOwnerUtterance(_ uttId: String) -> Bool {
        confirmCalls.append(uttId)
        return confirmResult
    }
    func clearProfile() { clearCalls += 1 }
}

private final class MockMemory: MemoryStoring {
    struct Recorded {
        let fg: String
        let user: String
        let reply: String
        let actions: String
        let mode: String
        let hasThumb: Bool
    }
    private let lock = NSLock()
    private var _recorded: [Recorded] = []
    var recentReturn: [String] = ["[10:00 Safari] U:hi"]
    var searchReturn: [MemoryHit] = []
    var searchCalls: [(String, Double?, Int)] = []

    var recorded: [Recorded] { lock.lock(); defer { lock.unlock() }; return _recorded }

    func record(fgWindow: String, userText: String, aiReply: String, actionsSummary: String, mode: String, thumbnailJPEG: Data?) {
        lock.lock()
        _recorded.append(Recorded(fg: fgWindow, user: userText, reply: aiReply, actions: actionsSummary, mode: mode, hasThumb: thumbnailJPEG != nil))
        lock.unlock()
    }
    func recentSummary(limit: Int) -> [String] { recentReturn }
    func search(query: String, minutesAgo: Double?, limit: Int) -> [MemoryHit] {
        searchCalls.append((query, minutesAgo, limit))
        return searchReturn
    }
}

private final class MockSubtasks: SubtaskRunning {
    var submitted: [(String, String)] = []
    var cancelAllCalls = 0
    var submitReturn = "abcd1234"
    var onFinishSaved: ((String, String) -> Void)?

    func submit(title: String, command: String, onFinish: @escaping (String, String) -> Void) -> String {
        submitted.append((title, command))
        onFinishSaved = onFinish
        return submitReturn
    }
    func cancelAll() { cancelAllCalls += 1 }
}

// MARK: - Tests

final class SessionEngineTests: XCTestCase {
    private final class Env {
        let engine: SessionEngine
        let transport: MockTransport
        let platform: MockPlatform
        let vp: MockVoiceprint
        let memory: MockMemory
        let subtasks: MockSubtasks
        var states: [(String, String)] = []
        var logs: [String] = []
        var captions: [String] = []
        var ignored: [(String, String)] = []
        var annotates: [(Int, Int, String, String, Int)] = []
        var callouts: [(Int, Int, String, String, Bool, Int)] = []
        var approvals: [(String, Bool)] = []
        var approvalClosed = 0
        var vpStatus: [(Bool, String)] = []
        var redPenChanges: [Bool] = []

        init(engine: SessionEngine, transport: MockTransport, platform: MockPlatform, vp: MockVoiceprint, memory: MockMemory, subtasks: MockSubtasks) {
            self.engine = engine
            self.transport = transport
            self.platform = platform
            self.vp = vp
            self.memory = memory
            self.subtasks = subtasks
        }
    }

    private func makeEnv(config: AppConfig = AppConfig(annotateOnly: false)) -> Env {
        let transport = MockTransport()
        let platform = MockPlatform()
        let vp = MockVoiceprint()
        let memory = MockMemory()
        let subtasks = MockSubtasks()
        let engine = SessionEngine(
            config: config,
            transport: transport,
            platform: platform,
            voiceprint: vp,
            shortcuts: ShortcutEngine(),
            memory: memory,
            subtasks: subtasks
        )
        let env = Env(
            engine: engine, transport: transport, platform: platform,
            vp: vp, memory: memory, subtasks: subtasks
        )
        let cb = engine.callbacks
        cb.onState = { s, c in env.states.append((s, c)) }
        cb.onLog = { l in env.logs.append(l) }
        cb.onCaption = { c in env.captions.append(c) }
        cb.onIgnored = { t, r in env.ignored.append((t, r)) }
        cb.onAnnotate = { x, y, l, k, d in env.annotates.append((x, y, l, k, d)) }
        cb.onCallout = { x, y, t, txt, c, d in env.callouts.append((x, y, t, txt, c, d)) }
        cb.onApprovalRequest = { s, sens in env.approvals.append((s, sens)) }
        cb.onApprovalClosed = { env.approvalClosed += 1 }
        cb.onVoiceprintStatus = { ok, label in env.vpStatus.append((ok, label)) }
        cb.onRedPenModeChanged = { m in env.redPenChanges.append(m) }
        return env
    }

    private func lastState(_ states: [(String, String)]) -> (String, String)? { states.last }

    func testThreeArgInitAndLifecycle() {
        // 3-parameter init signature must compile and wire defaults.
        let defaultEngine = SessionEngine(
            config: AppConfig(annotateOnly: true),
            transport: MockTransport(),
            platform: MockPlatform()
        )
        XCTAssertFalse(defaultEngine.sessionActive)
        XCTAssertTrue(defaultEngine.settings.annotateOnly)

        var cfg = AppConfig(annotateOnly: true)
        cfg.safetyMode = "strict"
        cfg.listenMode = "smart"
        let env = makeEnv(config: cfg)
        env.engine.start()
        XCTAssertEqual(env.transport.connectCalls, 1)
        XCTAssertEqual(env.platform.hotkeyStartCount, 1)
        XCTAssertEqual(env.platform.startListeningCount, 0, "Microphone must stay closed while sleeping")
        XCTAssertEqual(lastState(env.states)?.0, "sleeping")
        XCTAssertEqual(lastState(env.states)?.1, "待唤醒 · 点击唤醒开始语音")

        env.engine.setSessionActive(true)
        XCTAssertTrue(env.engine.sessionActive)
        XCTAssertEqual(env.platform.startListeningCount, 1)
        XCTAssertNotNil(env.platform.transcriptHandler)
        let cfgSent = env.transport.messages().compactMap { m -> [String: Any]? in
            if case .config = m { return m.jsonObject() }
            return nil
        }.last
        XCTAssertEqual(cfgSent?["platform"] as? String, "macos")
        XCTAssertEqual(cfgSent?["tts_engine"] as? String, "client_sapi")
        XCTAssertEqual(cfgSent?["safety_mode"] as? String, "strict")
        XCTAssertEqual(cfgSent?["annotate_only"] as? Bool, true)
        XCTAssertEqual(lastState(env.states)?.0, "listening")
        XCTAssertEqual(lastState(env.states)?.1, "聆听中")

        env.engine.setSessionActive(false)
        XCTAssertFalse(env.engine.sessionActive)
        XCTAssertEqual(env.platform.stopListeningCount, 1)
        XCTAssertEqual(lastState(env.states)?.0, "sleeping")
        XCTAssertEqual(lastState(env.states)?.1, "休眠中")

        env.engine.stop()
        XCTAssertEqual(env.transport.disconnectCalls, 1)
        XCTAssertGreaterThanOrEqual(env.platform.hotkeyStopCount, 1)
    }

    func testConnectionStateAndReadySendConfig() {
        let env = makeEnv()
        env.engine.start()
        env.transport.onConnectionState?(true, "open")
        let countAfterConn = env.transport.messages().filter { if case .config = $0 { return true }; return false }.count
        XCTAssertGreaterThanOrEqual(countAfterConn, 1)

        env.engine.setSessionActive(true)
        env.transport.onEvent?(.ready(session: "s1"))
        XCTAssertTrue(env.logs.contains("已连接到 QwenDive 网关"))
        XCTAssertEqual(lastState(env.states)?.0, "listening")
    }

    func testTranscriptFilteringShortcutsAndUploadOrder() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.engine.setAnnotateOnly(false)

        // Non-speech AED rejection.
        env.platform.emitTranscript(EdgeTranscriptInfo(text: "哈哈", isNonSpeechEvent: true))
        XCTAssertEqual(env.ignored.last?.0, "哈哈")
        XCTAssertEqual(env.ignored.last?.1, "声学事件")

        // Stranger voiceprint rejection.
        env.vp.evaluateResult = (false, "stranger", 0.12)
        env.platform.emitTranscript(EdgeTranscriptInfo(text: "打开计算器", rmsPeak: 0.05, embedding: [1, 0]))
        XCTAssertEqual(env.ignored.last?.0, "打开计算器")
        XCTAssertEqual(env.ignored.last?.1, "声纹过滤")
        XCTAssertTrue(env.platform.performedShortcuts.isEmpty)

        // Local shortcut hit.
        env.vp.evaluateResult = (true, "owner", 0.92)
        env.vp.confirmResult = true
        env.engine.setVoiceReplyEnabled(true)
        env.platform.emitTranscript(EdgeTranscriptInfo(text: "打开计算器", rmsPeak: 0.05, embedding: [1, 0]))
        XCTAssertEqual(env.platform.performedShortcuts, [.openApp(name: "Calculator")])
        XCTAssertEqual(env.vp.confirmCalls.count, 1)
        XCTAssertEqual(env.vp.stashedIds.count, 1, "Candidate stashed because rms >= 0.022")
        XCTAssertEqual(env.memory.recorded.last?.mode, "shortcut")
        XCTAssertEqual(env.platform.spokenTexts.last, "已打开计算器。")
        XCTAssertEqual(lastState(env.states)?.0, "listening")
        XCTAssertFalse(env.transport.messages().contains(where: { if case .localTranscript = $0 { return true }; return false }))

        // Voice reply disabled by default for regular replies; re-check mute path later.
        env.engine.setVoiceReplyEnabled(false)

        // Regular utterance -> 0x01 binary keyframe BEFORE local_transcript + draw overlay + memory.
        env.engine.callbacks.buildAnnotatedFrameBase64 = { "REDACTED_B64" }
        env.memory.recentReturn = ["m1", "m2"]
        let ltExp = expectation(description: "localTranscript sent")
        ltExp.assertForOverFulfill = false
        env.transport.onMessageSent = { m in
            if case .localTranscript = m { ltExp.fulfill() }
        }
        env.platform.emitTranscript(EdgeTranscriptInfo(
            text: "帮我总结一下这个窗口", lang: "zh", emotion: "NEUTRAL",
            aedTags: ["Speech"], asrMs: 42.4, rmsPeak: 0.06, embedding: [1, 0]
        ))
        wait(for: [ltExp], timeout: 3.0)

        let wire = env.transport.wire
        var binaryIdx: Int = -1
        var ltIdx: Int = -1
        for (i, entry) in wire.enumerated() {
            switch entry {
            case .binary(let d):
                if d.first == 0x01 && binaryIdx == -1 { binaryIdx = i }
            case .message(let m):
                if case let .localTranscript(uttId, text, _, aed, emotion, score, zone, _, ctx, mem, draw) = m {
                    ltIdx = i
                    XCTAssertEqual(uttId.count, 8)
                    XCTAssertEqual(text, "帮我总结一下这个窗口")
                    XCTAssertEqual(aed, ["Speech"])
                    XCTAssertEqual(emotion, "NEUTRAL")
                    XCTAssertEqual(score ?? 0, 0.92, accuracy: 0.001)
                    XCTAssertEqual(zone, "owner")
                    XCTAssertEqual(ctx.platform, "macos")
                    XCTAssertEqual(mem, ["m1", "m2"])
                    XCTAssertEqual(draw, "REDACTED_B64")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(binaryIdx, 0, "A 0x01 keyframe must be pushed")
        XCTAssertGreaterThan(binaryIdx, -1)
        XCTAssertTrue(binaryIdx < ltIdx, "Keyframe must precede local_transcript on the wire")
    }

    func testWakeModeFollowupAndRedPenBypass() {
        let env = makeEnv(config: AppConfig(listenMode: "wake", annotateOnly: false))
        env.engine.start()
        env.engine.setSessionActive(true)

        // Non-wake without follow-up or red pen is not sent.
        env.platform.emitTranscript(EdgeTranscriptInfo(text: "今天天气真不错", rmsPeak: 0.05))
        XCTAssertEqual(env.ignored.last?.1, "未含唤醒词")
        XCTAssertTrue(env.transport.messages().isEmpty || !env.transport.messages().contains(where: {
            if case .localTranscript = $0 { return true }; return false
        }))

        // Wake word triggers send and opens the 15s follow-up window.
        let exp1 = expectation(description: "wake utterance sent")
        exp1.assertForOverFulfill = false
        env.transport.onMessageSent = { m in if case .localTranscript = m { exp1.fulfill() } }
        env.platform.emitTranscript(EdgeTranscriptInfo(text: "千跃，帮我看看屏幕", rmsPeak: 0.05))
        wait(for: [exp1], timeout: 3.0)

        // Immediate follow-up without wake word is allowed inside 15s.
        let exp2 = expectation(description: "follow-up sent")
        exp2.assertForOverFulfill = false
        env.transport.onMessageSent = { m in
            if case let .localTranscript(_, t, _, _, _, _, _, _, _, _, _) = m, t == "继续分析" { exp2.fulfill() }
        }
        env.platform.emitTranscript(EdgeTranscriptInfo(text: "继续分析", rmsPeak: 0.05))
        wait(for: [exp2], timeout: 3.0)

        // Fresh engine in wake mode: red pen bypasses wake requirement.
        let env2 = makeEnv(config: AppConfig(listenMode: "wake", annotateOnly: false))
        env2.engine.setSessionActive(true)
        env2.engine.toggleRedPen()
        XCTAssertTrue(env2.engine.redPenMode)
        XCTAssertEqual(env2.redPenChanges.last, true)
        let exp3 = expectation(description: "red pen utterance sent")
        exp3.assertForOverFulfill = false
        env2.transport.onMessageSent = { m in if case .localTranscript = m { exp3.fulfill() } }
        env2.platform.emitTranscript(EdgeTranscriptInfo(text: "圈出来的是什么意思", rmsPeak: 0.05))
        wait(for: [exp3], timeout: 3.0)
    }

    func testSubmitTextSendsKeyframeThenTextInputWithoutMic() {
        let env = makeEnv()
        // Do NOT activate session (user has no mic permission / sleeping).
        let exp = expectation(description: "textInput sent")
        exp.assertForOverFulfill = false
        env.transport.onMessageSent = { m in if case .textInput = m { exp.fulfill() } }
        env.engine.submitText("打开 Safari 搜索资料")
        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(lastState(env.states)?.0, "acting")
        XCTAssertEqual(lastState(env.states)?.1, "正在处理：打开 Safari 搜索资料")

        var kfIdx = -1
        var tiIdx = -1
        for (i, entry) in env.transport.wire.enumerated() {
            switch entry {
            case .binary(let d): if d.first == 0x01 { kfIdx = i }
            case .message(let m):
                if case let .textInput(text) = m {
                    tiIdx = i
                    XCTAssertEqual(text, "打开 Safari 搜索资料")
                }
            }
        }
        XCTAssertGreaterThan(kfIdx, -1)
        XCTAssertTrue(kfIdx < tiIdx)

        // Whitespace-only input ignored.
        let before = env.transport.wire.count
        env.engine.submitText("   ")
        XCTAssertEqual(env.transport.wire.count, before)
    }

    func testAllServerEventDispatches() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)

        env.transport.onEvent?(.state(state: "thinking", caption: "思考中"))
        XCTAssertEqual(lastState(env.states)?.0, "thinking")

        env.transport.onEvent?(.transcriptFinal(text: " 你好世界 ", turnId: 1))
        XCTAssertEqual(env.captions.last, "你好世界")

        env.transport.onEvent?(.transcriptPartial(text: "你"))
        env.transport.onEvent?(.ttsAudio(mime: "audio/mpeg", audioBase64: "", text: "", turnId: 1))
        env.transport.onEvent?(.unknown(type: "mystery"))

        env.transport.onEvent?(.annotate(x: 100, y: 200, label: "点这里", kind: "circle", durationMs: 2800))
        XCTAssertEqual(env.annotates.last?.0, 100)
        XCTAssertEqual(env.annotates.last?.3, "circle")

        env.transport.onEvent?(.callout(x: 300, y: 400, title: "提示", text: "正文说明", circle: true, durationMs: 14000))
        XCTAssertEqual(env.callouts.last?.2, "提示")
        XCTAssertTrue(env.logs.contains(where: { $0.contains("正文说明") }))

        env.transport.onEvent?(.steeringAck(text: "往左一点"))
        XCTAssertTrue(env.captions.last?.contains("往左一点") ?? false)
        XCTAssertTrue(env.logs.contains(where: { $0.contains("往左一点") }))

        env.transport.onEvent?(.queued(text: "再打开浏览器", queueLen: 2))
        XCTAssertTrue(env.captions.last?.contains("2") ?? false)
        XCTAssertTrue(env.logs.contains(where: { $0.contains("再打开浏览器") }))

        env.transport.onEvent?(.ignored(text: "闲聊", reason: "非对QwenDive说话", llmMs: 4))
        XCTAssertEqual(env.ignored.last?.0, "闲聊")
        XCTAssertEqual(env.ignored.last?.1, "非对QwenDive说话")

        env.transport.onEvent?(.approvalRequest(summary: "删除文件", sensitive: true))
        XCTAssertEqual(env.approvals.last?.0, "删除文件")
        XCTAssertEqual(env.approvals.last?.1, true)
        env.transport.onEvent?(.approvalClosed)
        XCTAssertGreaterThanOrEqual(env.approvalClosed, 1)

        env.engine.decideApproval(true)
        let hasApproval = env.transport.messages().contains { m in
            if case let .approvalDecision(approved) = m { return approved }
            return false
        }
        XCTAssertTrue(hasApproval)

        env.vp.confirmResult = true
        env.transport.onEvent?(.commandConfirmed(uttId: "utt9"))
        XCTAssertTrue(env.vp.confirmCalls.contains("utt9"))
        XCTAssertFalse(env.vpStatus.isEmpty)

        // Default silent reply -> memory qa + log, no speaker.
        env.engine.submitText("总结这里")
        env.transport.onEvent?(.speakText(turnId: 3, text: "这是回复"))
        XCTAssertTrue(env.platform.spokenTexts.isEmpty)
        XCTAssertEqual(lastState(env.states)?.0, "listening")
        XCTAssertEqual(lastState(env.states)?.1, "这是回复")
        XCTAssertTrue(env.logs.contains(where: { $0.contains("静音") && $0.contains("这是回复") }))
        let qaRec = env.memory.recorded.last
        XCTAssertEqual(qaRec?.mode, "qa")
        XCTAssertEqual(qaRec?.reply, "这是回复")
        XCTAssertEqual(qaRec?.user, "总结这里")

        // Voice reply enabled -> speaker + mic gate + tts_state.
        env.engine.setVoiceReplyEnabled(true)
        env.transport.onEvent?(.speakText(turnId: 4, text: "语音播报测试"))
        XCTAssertEqual(env.platform.spokenTexts.last, "语音播报测试")
        env.platform.speakerOnStart?()
        XCTAssertEqual(env.platform.micMutedHistory.last, true)
        XCTAssertEqual(lastState(env.states)?.0, "speaking")
        env.platform.speakerOnFinish?()
        XCTAssertEqual(env.platform.micMutedHistory.last, false)
        XCTAssertEqual(lastState(env.states)?.0, "listening")
        XCTAssertEqual(lastState(env.states)?.1, "聆听中")
        let ttsStates = env.transport.messages().compactMap { m -> Bool? in
            if case let .ttsState(playing) = m { return playing }
            return nil
        }
        XCTAssertEqual(ttsStates.last, false)
        XCTAssertTrue(ttsStates.contains(true))

        // captureNow -> binary keyframe.
        let capExp = expectation(description: "captureNow keyframe")
        capExp.assertForOverFulfill = false
        env.transport.onBinarySent = { d in if d.first == 0x01 { capExp.fulfill() } }
        env.transport.onEvent?(.captureNow)
        wait(for: [capExp], timeout: 3.0)

        // barge_in -> interrupted state + stopSpeaking + clear approval.
        let spBefore = env.platform.stopSpeakingCount
        let clBefore = env.approvalClosed
        env.transport.onEvent?(.bargeIn(turnId: 8, reason: "user_esc"))
        XCTAssertEqual(env.platform.stopSpeakingCount, spBefore + 1)
        XCTAssertEqual(env.approvalClosed, clBefore + 1)
        XCTAssertEqual(lastState(env.states)?.0, "interrupted")
        XCTAssertEqual(lastState(env.states)?.1, "已中断")
    }

    func testEscapeDoubleClickRedPenAndVoiceAbort() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)

        // Idle single Esc does nothing; double Esc within 0.45s triggers stop.
        env.engine.handleEscape()
        XCTAssertFalse(env.transport.messages().contains { if case .manualBargeIn = $0 { return true }; return false })
        env.engine.handleEscape()
        let biCount = env.transport.messages().filter { if case .manualBargeIn = $0 { return true }; return false }.count
        XCTAssertEqual(biCount, 1)

        // Red pen Esc exits red pen without manual_barge_in.
        env.engine.toggleRedPen()
        XCTAssertTrue(env.engine.redPenMode)
        env.engine.handleEscape()
        XCTAssertFalse(env.engine.redPenMode)
        XCTAssertEqual(env.redPenChanges.last, false)
        let biAfterRed = env.transport.messages().filter { if case .manualBargeIn = $0 { return true }; return false }.count
        XCTAssertEqual(biAfterRed, 1)

        // Single Esc while TTS speaking triggers stop.
        env.engine.setVoiceReplyEnabled(true)
        env.transport.onEvent?(.speakText(turnId: 2, text: "播报中"))
        env.platform.speakerOnStart?()
        env.engine.handleEscape()
        let biDuringSpeech = env.transport.messages().filter { if case .manualBargeIn = $0 { return true }; return false }.count
        XCTAssertEqual(biDuringSpeech, 2)
        env.platform.speakerOnFinish?()

        // Voice abort phrase while TTS playing triggers stop without sending local_transcript.
        env.platform.speakerOnStart?()
        env.platform.emitTranscript(EdgeTranscriptInfo(text: "停一下", rmsPeak: 0.05, embedding: [1, 0]))
        let biVoiceAbort = env.transport.messages().filter { if case .manualBargeIn = $0 { return true }; return false }.count
        XCTAssertEqual(biVoiceAbort, 3)
        env.platform.speakerOnFinish?()
        XCTAssertFalse(env.transport.messages().contains { if case .localTranscript = $0 { return true }; return false })
    }

    func testExecBatchResultKeyframesMemoryAndAbort() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.memory.searchReturn = [
            MemoryHit(id: 1, ts: 1, timeStr: "2026-12-26 10:20:30", fgWindow: "Safari | Apple", userText: "之前搜过浏览器", aiReply: "", actionsSummary: "")
        ]

        let execExp = expectation(description: "execResult 1")
        execExp.assertForOverFulfill = false
        let framesExp = expectation(description: "2 post-exec keyframes")
        framesExp.assertForOverFulfill = false
        let lock = NSLock()
        var afterResult = false
        var postCount = 0
        env.transport.onMessageSent = { m in
            lock.lock()
            if case .execResult = m { afterResult = true }
            lock.unlock()
            if case .execResult = m { execExp.fulfill() }
        }
        env.transport.onBinarySent = { d in
            lock.lock()
            if afterResult && d.first == 0x01 {
                postCount += 1
                if postCount == 2 { framesExp.fulfill() }
            }
            lock.unlock()
        }

        env.engine.submitText("执行一批操作")
        env.transport.onEvent?(.execBatch(
            reqId: "req1", mode: "fast",
            actions: [
                ExecAction(act: "click", x: 500, y: 500),
                ExecAction(act: "bg_subtask", title: "测试子任务", cmd: "echo hi"),
                ExecAction(act: "recall_memory", query: "之前", minutes: 30),
            ]
        ))
        wait(for: [execExp, framesExp], timeout: 4.0)

        XCTAssertTrue(env.platform.executedActs.contains("click"))
        XCTAssertFalse(env.platform.executedActs.contains("bg_subtask"))
        XCTAssertFalse(env.platform.executedActs.contains("recall_memory"))
        XCTAssertEqual(env.subtasks.submitted.first?.0, "测试子任务")
        XCTAssertEqual(env.subtasks.submitted.first?.1, "echo hi")
        XCTAssertEqual(env.memory.searchCalls.first?.0, "之前")

        var result: ExecBatchResult?
        for m in env.transport.messages() {
            if case let .execResult(reqId, r) = m, reqId == "req1" { result = r }
        }
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.ok, true)
        XCTAssertTrue(result?.detail.contains("bg_subtask:测试子任务(abcd1234)") ?? false)
        XCTAssertTrue(result?.detail.contains("recall:1") ?? false)
        XCTAssertEqual(result?.memoryNotes, "[10:20 Safari | Apple] 之前搜过浏览器")
        XCTAssertEqual(result?.winContext?.platform, "macos")
        XCTAssertEqual(env.memory.recorded.last?.mode, "fast")
        XCTAssertEqual(env.memory.recorded.last?.user, "执行一批操作")
        XCTAssertEqual(env.memory.recorded.last?.hasThumb, true)

        // Mid-batch barge-in aborts remaining actions with error "已急停".
        env.platform.resetExecutedActs()
        let abortExp = expectation(description: "aborted execResult")
        abortExp.assertForOverFulfill = false
        env.transport.onMessageSent = { m in
            if case let .execResult(reqId, r) = m, reqId == "abort1" {
                XCTAssertFalse(r.ok)
                XCTAssertEqual(r.error, "已急停")
                abortExp.fulfill()
            }
        }
        env.platform.onExecute = { [weak transport = env.transport] action, _ in
            if action.act == "click" {
                transport?.onEvent?(.bargeIn(turnId: 9, reason: "test_abort"))
            }
            return action.act
        }
        env.transport.onEvent?(.execBatch(
            reqId: "abort1", mode: "fast",
            actions: [ExecAction(act: "click"), ExecAction(act: "type", text: "不应执行")]
        ))
        wait(for: [abortExp], timeout: 4.0)
        XCTAssertEqual(env.platform.executedActs, ["click"], "Second action must not run after barge-in")
        XCTAssertFalse(env.platform.executedActs.contains("type"))

        // Settings and reset voiceprint.
        env.engine.setSafetyMode("auto")
        XCTAssertEqual(env.engine.settings.safetyMode, "auto")
        env.engine.setVoiceprintEnabled(false)
        XCTAssertFalse(env.vp.enabled)
        env.engine.resetVoiceprint()
        XCTAssertEqual(env.vp.clearCalls, 1)
    }
}
