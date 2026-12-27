import XCTest
import Foundation
@testable import QwenDiveCore

// MARK: - Duplex test doubles (isolated from SessionEngineTests private mocks)

private final class DuplexMockTransport: TransportBridge {
    private let lock = NSLock()
    var onEvent: ((ServerEvent) -> Void)?
    var onConnectionState: ((Bool, String) -> Void)?
    private var _messages: [OutgoingMessage] = []
    private var _connectCalls = 0
    var onMessageSent: ((OutgoingMessage) -> Void)?

    var connectCalls: Int { lock.lock(); defer { lock.unlock() }; return _connectCalls }
    var messages: [OutgoingMessage] { lock.lock(); defer { lock.unlock() }; return _messages }

    func connect() { lock.lock(); _connectCalls += 1; lock.unlock() }
    func disconnect() {}
    func send(_ message: OutgoingMessage) {
        lock.lock(); _messages.append(message); lock.unlock()
        onMessageSent?(message)
    }
    func sendBinaryKeyframe(_ data: Data) {}

    var localPartials: [String] {
        messages.compactMap { if case let .localPartial(t) = $0 { return t }; return nil }
    }
    var localTranscripts: [String] {
        messages.compactMap { if case let .localTranscript(_, t, _, _, _, _, _, _, _, _, _) = $0 { return t }; return nil }
    }
    var manualBargeInCount: Int {
        messages.filter { if case .manualBargeIn = $0 { return true }; return false }.count
    }
    var ttsStates: [Bool] {
        messages.compactMap { if case let .ttsState(p) = $0 { return p }; return nil }
    }
}

private final class DuplexMockPlatform: PlatformServices {
    private let lock = NSLock()
    private var _startListeningCount = 0
    private var _stopSpeakingCount = 0
    private var _micMutedHistory: [Bool] = []
    private var _voiceProcessingHistory: [Bool] = []
    private var _realtimeHooksSetCount = 0
    private var _spokenTexts: [String] = []
    private var _performedShortcuts: [LocalShortcutAction] = []
    private var _executedActs: [String] = []

    var transcriptHandler: ((EdgeTranscriptInfo) -> Void)?
    var partialHandler: ((String) -> Void)?
    var speakerOnStart: (() -> Void)?
    var speakerOnFinish: (() -> Void)?
    var partialTextHook: ((String) -> Void)?
    var voiceLevelHook: ((Float) -> Void)?
    var onExecute: ((ExecAction, () -> Bool) -> String)?

    var startListeningCount: Int { lock.lock(); defer { lock.unlock() }; return _startListeningCount }
    var stopSpeakingCount: Int { lock.lock(); defer { lock.unlock() }; return _stopSpeakingCount }
    var micMutedHistory: [Bool] { lock.lock(); defer { lock.unlock() }; return _micMutedHistory }
    var voiceProcessingHistory: [Bool] { lock.lock(); defer { lock.unlock() }; return _voiceProcessingHistory }
    var realtimeHooksSetCount: Int { lock.lock(); defer { lock.unlock() }; return _realtimeHooksSetCount }
    var spokenTexts: [String] { lock.lock(); defer { lock.unlock() }; return _spokenTexts }
    var performedShortcuts: [LocalShortcutAction] { lock.lock(); defer { lock.unlock() }; return _performedShortcuts }
    var executedActs: [String] { lock.lock(); defer { lock.unlock() }; return _executedActs }

    func captureWindowContext(includeUIA: Bool) -> WinContext {
        WinContext(foregroundTitle: "TestApp | Mock", platform: "macos")
    }
    func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult? { nil }

    func executeAction(_ action: ExecAction, abortFlag: () -> Bool) throws -> String {
        lock.lock(); _executedActs.append(action.act); lock.unlock()
        if let onExecute { return onExecute(action, abortFlag) }
        return action.act
    }

    func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void) {
        lock.lock(); _startListeningCount += 1; lock.unlock()
        transcriptHandler = onTranscript
        partialHandler = onPartial
    }

    func stopListening() {
        transcriptHandler = nil
        partialHandler = nil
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

    func performShortcut(_ action: LocalShortcutAction) {
        lock.lock(); _performedShortcuts.append(action); lock.unlock()
    }

    func setRealtimeHooks(onPartialText: @escaping (String) -> Void, onVoiceLevel: @escaping (Float) -> Void) {
        lock.lock(); _realtimeHooksSetCount += 1; lock.unlock()
        partialTextHook = onPartialText
        voiceLevelHook = onVoiceLevel
    }

    func setVoiceProcessingEnabled(_ enabled: Bool) {
        lock.lock(); _voiceProcessingHistory.append(enabled); lock.unlock()
    }
}

private final class DuplexMockVoiceprint: VoiceprintManaging {
    var enabled = false
    var statusLabel = "mock"
    var evaluateResult: (pass: Bool, zone: String, score: Double?) = (true, "owner", 0.95)
    func evaluate(embedding: [Float]) -> (pass: Bool, zone: String, score: Double?) { evaluateResult }
    func stashCandidate(uttId: String, embedding: [Float]) {}
    func confirmOwnerUtterance(_ uttId: String) -> Bool { false }
    func clearProfile() {}
}

private final class DuplexMockShortcuts: ShortcutMatching {
    var matchResult: LocalShortcutAction? = nil
    func match(_ text: String, annotateOnly: Bool) -> LocalShortcutAction? { matchResult }
    func spokenReply(for action: LocalShortcutAction) -> String { "好的" }
}

private final class DuplexMockMemory: MemoryStoring {
    func record(fgWindow: String, userText: String, aiReply: String, actionsSummary: String, mode: String, thumbnailJPEG: Data?) {}
    func recentSummary(limit: Int) -> [String] { [] }
    func search(query: String, minutesAgo: Double?, limit: Int) -> [MemoryHit] { [] }
}

private final class DuplexMockSubtasks: SubtaskRunning {
    func submit(title: String, command: String, onFinish: @escaping (String, String) -> Void) -> String { "mock-sub" }
    func cancelAll() {}
}

// MARK: - Tests

final class SessionDuplexTests: XCTestCase {
    private final class Env {
        let engine: SessionEngine
        let transport: DuplexMockTransport
        let platform: DuplexMockPlatform
        let shortcuts: DuplexMockShortcuts
        var states: [(String, String)] = []
        var ignored: [(String, String)] = []
        var liveTranscripts: [String] = []
        var voiceLevels: [Float] = []

        init(engine: SessionEngine, transport: DuplexMockTransport, platform: DuplexMockPlatform, shortcuts: DuplexMockShortcuts) {
            self.engine = engine
            self.transport = transport
            self.platform = platform
            self.shortcuts = shortcuts
        }
    }

    private func makeEnv(config: AppConfig = AppConfig(voiceprintEnabled: false)) -> Env {
        let transport = DuplexMockTransport()
        let platform = DuplexMockPlatform()
        let vp = DuplexMockVoiceprint()
        let shortcuts = DuplexMockShortcuts()
        let engine = SessionEngine(
            config: config,
            transport: transport,
            platform: platform,
            voiceprint: vp,
            shortcuts: shortcuts,
            memory: DuplexMockMemory(),
            subtasks: DuplexMockSubtasks()
        )
        let env = Env(engine: engine, transport: transport, platform: platform, shortcuts: shortcuts)
        let cb = engine.callbacks
        cb.onState = { [weak env] s, c in env?.states.append((s, c)) }
        cb.onIgnored = { [weak env] t, r in env?.ignored.append((t, r)) }
        cb.onLiveTranscript = { [weak env] t in env?.liveTranscripts.append(t) }
        cb.onVoiceLevel = { [weak env] l in env?.voiceLevels.append(l) }
        return env
    }

    // Synchronous hop onto serial sessionQueue: FIFO barrier for sessionQueue.async realtime hooks.
    private func drainSessionQueue(_ engine: SessionEngine) {
        engine.setAnnotateOnly(engine.settings.annotateOnly)
    }

    func testStartInstallsRealtimeHooksOnceAndActivatesSession() {
        let env = makeEnv()
        env.engine.start()
        XCTAssertEqual(env.platform.realtimeHooksSetCount, 1)
        XCTAssertNotNil(env.platform.partialTextHook)
        XCTAssertNotNil(env.platform.voiceLevelHook)
        XCTAssertEqual(env.platform.startListeningCount, 0)

        env.engine.setSessionActive(true)
        XCTAssertTrue(env.engine.sessionActive)
        XCTAssertEqual(env.platform.startListeningCount, 1)

        env.engine.start()
        env.engine.setSessionActive(true)
        XCTAssertEqual(env.platform.realtimeHooksSetCount, 1)
        XCTAssertEqual(env.platform.startListeningCount, 1)
        env.engine.stop()
    }

    func testPartialLiveTranscriptAndThrottledLocalPartialUplink() throws {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)

        env.platform.partialTextHook?("帮我搜一下")
        drainSessionQueue(env.engine)

        XCTAssertEqual(env.liveTranscripts.last, "帮我搜一下")
        XCTAssertEqual(env.transport.localPartials, ["帮我搜一下"])
        let partialMsg = try XCTUnwrap(env.transport.messages.first { if case .localPartial = $0 { return true }; return false })
        let obj = partialMsg.jsonObject()
        XCTAssertEqual(obj["type"] as? String, "local_partial")
        XCTAssertEqual(obj["text"] as? String, "帮我搜一下")
        let wireData = try partialMsg.jsonData()
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: wireData) as? [String: Any])
        XCTAssertEqual(parsed["type"] as? String, "local_partial")
        XCTAssertEqual(parsed["text"] as? String, "帮我搜一下")

        // Identical text dedup + min length / punctuation filtering.
        env.platform.partialTextHook?("帮我搜一下")
        env.platform.partialTextHook?("你")
        env.platform.partialTextHook?("...")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.transport.localPartials, ["帮我搜一下"])
        XCTAssertTrue(env.liveTranscripts.contains("你"))
        // "..." still updates live preview text, only uplink filters it.
        XCTAssertEqual(env.liveTranscripts.last, "...")

        // Empty partial clears temporary caption; legacy startListening onPartial also routes cleanly.
        env.platform.partialHandler?("旧通道部分文本")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.liveTranscripts.last, "旧通道部分文本")
        env.platform.partialTextHook?("  ")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.liveTranscripts.last, "")
        env.engine.stop()
    }

    func testGatekeeperPureThrottleAndInterruptRules() {
        var gate = DuplexGatekeeper()
        XCTAssertTrue(gate.shouldSendLocalPartial(text: "帮我搜", now: 100.0))
        XCTAssertFalse(gate.shouldSendLocalPartial(text: "帮我搜一下", now: 100.10))
        XCTAssertTrue(gate.shouldSendLocalPartial(text: "帮我搜一下", now: 100.18))
        XCTAssertFalse(gate.shouldSendLocalPartial(text: "帮我搜一下", now: 100.50), "Same text as last sent skipped")
        XCTAssertFalse(gate.shouldSendLocalPartial(text: "啊", now: 100.60), "Single char skipped")
        XCTAssertFalse(gate.shouldSendLocalPartial(text: "。。。", now: 100.60), "Punctuation only skipped")
        XCTAssertFalse(gate.shouldSendLocalPartial(text: "帮我搜一下新的", now: 100.35))
        XCTAssertTrue(gate.shouldSendLocalPartial(text: "帮我搜一下新的", now: 100.361))

        XCTAssertTrue(gate.shouldForwardVoiceLevel(now: 200.0))
        XCTAssertFalse(gate.shouldForwardVoiceLevel(now: 200.05))
        XCTAssertTrue(gate.shouldForwardVoiceLevel(now: 200.065))

        XCTAssertTrue(gate.shouldTriggerEarlyStop(now: 300.0))
        XCTAssertFalse(gate.shouldTriggerEarlyStop(now: 300.5))
        XCTAssertTrue(gate.shouldTriggerEarlyStop(now: 301.0))

        // Playback interruption classification.
        XCTAssertFalse(DuplexGatekeeper.shouldInterruptDuringPlayback(text: "你好你好", voiceprintPass: true))
        XCTAssertFalse(DuplexGatekeeper.shouldInterruptDuringPlayback(text: "今天天气", voiceprintPass: true))
        XCTAssertTrue(DuplexGatekeeper.shouldInterruptDuringPlayback(text: "停一下", voiceprintPass: true))
        XCTAssertTrue(DuplexGatekeeper.shouldInterruptDuringPlayback(text: "不是，换一个", voiceprintPass: true))
        XCTAssertTrue(DuplexGatekeeper.shouldInterruptDuringPlayback(text: "别说了", voiceprintPass: true))
        XCTAssertFalse(DuplexGatekeeper.shouldInterruptDuringPlayback(text: "停一下", voiceprintPass: false), "Stranger voiceprint never interrupts")
        XCTAssertFalse(DuplexGatekeeper.shouldInterruptDuringPlayback(text: "不是，换一个", voiceprintPass: false))
        XCTAssertFalse(DuplexGatekeeper.isInterruptIntent("你看这样对不对"))
        gate.reset()
        XCTAssertTrue(gate.shouldForwardVoiceLevel(now: 201.0))
    }

    func testPlaybackPartialIgnoresChatterAndEarlyStopsOnStopWord() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        env.platform.speakerOnStart?()
        XCTAssertTrue(env.platform.micMutedHistory.last == true, "Non-AEC playback mutes mic gate conservatively")

        let stopBefore = env.platform.stopSpeakingCount
        env.platform.partialTextHook?("今天天气")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.platform.stopSpeakingCount, stopBefore, "Non-stop partial must not stop playback")
        XCTAssertEqual(env.transport.manualBargeInCount, 0)
        XCTAssertEqual(env.liveTranscripts.last, "今天天气")

        env.platform.partialTextHook?("停一下")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.platform.stopSpeakingCount, stopBefore + 1, "Stop word stops speaker immediately")
        XCTAssertEqual(env.transport.manualBargeInCount, 1)
        XCTAssertEqual(env.platform.micMutedHistory.last, false)
        XCTAssertEqual(env.states.last?.0, "interrupted")
        XCTAssertEqual(env.states.last?.1, "已打断")
        XCTAssertEqual(env.engine.lastPartialInterruptIntent, "停一下")

        // 1s cooldown: follow-up partials do not spam manual_barge_in, but intent stash updates.
        env.platform.partialTextHook?("停一下别说了")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.transport.manualBargeInCount, 1)
        XCTAssertEqual(env.platform.stopSpeakingCount, stopBefore + 1)
        XCTAssertEqual(env.engine.lastPartialInterruptIntent, "停一下别说了")

        // Bare tail final after local early-stop is deduplicated (not re-uploaded as a fresh query).
        env.platform.partialTextHook?("停一下")
        drainSessionQueue(env.engine)
        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "停一下", rmsPeak: 0.05))
        drainSessionQueue(env.engine)
        XCTAssertTrue(env.transport.localTranscripts.isEmpty)
        XCTAssertEqual(env.liveTranscripts.last, "")
        env.engine.stop()
    }

    func testExecutingBatchAbortsLocallyOnPartialStop() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)

        let abortExp = expectation(description: "aborted execResult")
        env.transport.onMessageSent = { m in
            if case let .execResult(reqId, r) = m, reqId == "duplex-abort" {
                XCTAssertFalse(r.ok)
                XCTAssertEqual(r.error, "已急停")
                abortExp.fulfill()
            }
        }
        env.platform.onExecute = { [weak platform = env.platform] action, abortFlag in
            if action.act == "click" {
                platform?.partialTextHook?("别动")
                let deadline = Date().addingTimeInterval(1.0)
                while Date() < deadline && !abortFlag() {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
            return action.act
        }

        env.transport.onEvent?(.execBatch(
            reqId: "duplex-abort", mode: "fast",
            actions: [ExecAction(act: "click"), ExecAction(act: "type", text: "不应执行")]
        ))
        wait(for: [abortExp], timeout: 3.0)
        XCTAssertEqual(env.platform.executedActs, ["click"], "Second action must not run after local partial abort")
        XCTAssertGreaterThanOrEqual(env.transport.manualBargeInCount, 1)
        XCTAssertTrue(env.states.contains { $0.0 == "interrupted" && $0.1 == "已打断" })
        env.engine.stop()
    }

    func testAECVoiceProcessingAndPlaybackGatePolicy() {
        let env = makeEnv()
        env.engine.start()

        // Enable voice reply before mic starts: AEC requested + active on next startListening.
        env.engine.setVoiceReplyEnabled(true)
        XCTAssertTrue(env.engine.settings.voiceReplyEnabled)
        XCTAssertEqual(env.platform.voiceProcessingHistory.last, true)

        env.engine.setSessionActive(true)
        XCTAssertEqual(env.platform.startListeningCount, 1)
        XCTAssertEqual(env.platform.voiceProcessingHistory.last, true)

        env.transport.onEvent?(.speakText(turnId: 7, text: "正在播报回复"))
        XCTAssertEqual(env.platform.spokenTexts.last, "正在播报回复")
        env.platform.speakerOnStart?()
        XCTAssertEqual(env.platform.micMutedHistory.last, false, "AEC playback must not lock microphone")
        XCTAssertEqual(env.transport.ttsStates.last, true)
        XCTAssertEqual(env.states.last?.0, "speaking")

        // Non-interrupt partial and final during AEC playback are echo-filtered (no self-talk).
        let stopBefore = env.platform.stopSpeakingCount
        env.platform.partialTextHook?("你好你好")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.platform.stopSpeakingCount, stopBefore)
        XCTAssertFalse(env.transport.localPartials.contains("你好你好"), "AEC playback non-interrupt partial not uplinked")

        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "你好你好", rmsPeak: 0.05))
        XCTAssertFalse(env.transport.localTranscripts.contains("你好你好"))
        XCTAssertEqual(env.ignored.last?.0, "你好你好")
        XCTAssertEqual(env.ignored.last?.1, "播报回声忽略")
        XCTAssertEqual(env.liveTranscripts.last, "")
        XCTAssertEqual(env.platform.stopSpeakingCount, stopBefore)

        // Correction interrupt during AEC playback stops speaking immediately.
        env.platform.partialTextHook?("不是，换一个")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.platform.stopSpeakingCount, stopBefore + 1)
        XCTAssertEqual(env.platform.micMutedHistory.last, false)
        XCTAssertGreaterThanOrEqual(env.transport.manualBargeInCount, 1)

        env.platform.speakerOnFinish?()
        XCTAssertEqual(env.transport.ttsStates.last, false)

        // Turning voice reply off restores setVoiceProcessingEnabled(false) and conservative gate.
        env.engine.setVoiceReplyEnabled(false)
        XCTAssertFalse(env.engine.settings.voiceReplyEnabled)
        XCTAssertEqual(env.platform.voiceProcessingHistory.last, false)
        env.platform.speakerOnStart?()
        XCTAssertEqual(env.platform.micMutedHistory.last, true, "Non-AEC playback restores mic gate")
        env.platform.speakerOnFinish?()
        env.engine.stop()
    }

    func testVoiceReplyToggledMidCaptureKeepsGateUntilAECActiveOrForced() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)
        // Mic already capturing without AEC: command is sent to Platform, but gate stays conservative
        // until AEC applies on next startListening (or internal override is called).
        env.engine.setVoiceReplyEnabled(true)
        XCTAssertEqual(env.platform.voiceProcessingHistory.last, true)
        env.platform.speakerOnStart?()
        XCTAssertEqual(env.platform.micMutedHistory.last, true)

        env.engine.setVoiceProcessingAECEnabled(true)
        env.platform.speakerOnFinish?()
        env.platform.speakerOnStart?()
        XCTAssertEqual(env.platform.micMutedHistory.last, false)

        env.engine.setVoiceProcessingAECEnabled(false)
        XCTAssertEqual(env.platform.micMutedHistory.last, true)
        env.platform.speakerOnFinish?()
        env.engine.stop()
    }

    func testVoiceLevelForwardingThrottlingAndReset() {
        let env = makeEnv()
        env.engine.start()
        // Not active yet -> levels ignored.
        env.platform.voiceLevelHook?(0.9)
        drainSessionQueue(env.engine)
        XCTAssertTrue(env.voiceLevels.isEmpty)

        env.engine.setSessionActive(true)
        env.platform.voiceLevelHook?(0.6)
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.voiceLevels, [0.6])

        // Burst within 65ms is throttled.
        env.platform.voiceLevelHook?(0.8)
        env.platform.voiceLevelHook?(0.85)
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.voiceLevels, [0.6])

        // Deactivation resets level to 0 and clears live transcript.
        env.platform.partialTextHook?("残留字幕")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.liveTranscripts.last, "残留字幕")
        env.engine.setSessionActive(false)
        XCTAssertEqual(env.voiceLevels.last, 0)
        XCTAssertEqual(env.liveTranscripts.last, "")

        // Reactivation allows new levels (throttle timestamps reset).
        env.engine.setSessionActive(true)
        env.platform.voiceLevelHook?(0.5)
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.voiceLevels.last, 0.5)

        // stop() resets level and ignores late callbacks.
        env.engine.stop()
        XCTAssertEqual(env.voiceLevels.last, 0)
        XCTAssertEqual(env.liveTranscripts.last, "")
        env.platform.voiceLevelHook?(0.99)
        env.platform.partialTextHook?("停止后的字幕")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.voiceLevels.last, 0)
        XCTAssertFalse(env.liveTranscripts.contains("停止后的字幕"))
    }

    func testFinalTranscriptAndBargeInClearLiveTranscript() {
        let env = makeEnv()
        env.engine.start()
        env.engine.setSessionActive(true)

        // 1. Normal utterance sent via local_transcript.
        let ltExp = expectation(description: "localTranscript sent")
        ltExp.assertForOverFulfill = false
        env.transport.onMessageSent = { m in if case .localTranscript = m { ltExp.fulfill() } }
        env.platform.partialTextHook?("帮我总结一下")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.liveTranscripts.last, "帮我总结一下")
        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "帮我总结一下当前页面", rmsPeak: 0.05))
        XCTAssertEqual(env.liveTranscripts.last, "")
        wait(for: [ltExp], timeout: 3.0)
        XCTAssertTrue(env.transport.localTranscripts.contains("帮我总结一下当前页面"))

        // 2. Filtered non-speech final.
        env.platform.partialTextHook?("哈哈")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.liveTranscripts.last, "哈哈")
        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "哈哈", isNonSpeechEvent: true))
        XCTAssertEqual(env.ignored.last?.1, "声学事件")
        XCTAssertEqual(env.liveTranscripts.last, "")

        // 3. Shortcut final.
        env.shortcuts.matchResult = .openApp(name: "Calculator")
        env.platform.partialTextHook?("打开计算器")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.liveTranscripts.last, "打开计算器")
        env.platform.transcriptHandler?(EdgeTranscriptInfo(text: "打开计算器", rmsPeak: 0.05))
        XCTAssertEqual(env.platform.performedShortcuts, [.openApp(name: "Calculator")])
        XCTAssertEqual(env.liveTranscripts.last, "")
        env.shortcuts.matchResult = nil

        // 4. Gateway barge_in (partial_stop / preempt_partial) stops locally and clears partial caption.
        env.platform.partialTextHook?("帮我搜")
        drainSessionQueue(env.engine)
        XCTAssertEqual(env.liveTranscripts.last, "帮我搜")
        let stopBefore = env.platform.stopSpeakingCount
        env.transport.onEvent?(.bargeIn(turnId: 11, reason: "partial_stop"))
        XCTAssertEqual(env.platform.stopSpeakingCount, stopBefore + 1)
        XCTAssertEqual(env.platform.micMutedHistory.last, false)
        XCTAssertEqual(env.liveTranscripts.last, "")
        XCTAssertEqual(env.states.last?.0, "interrupted")

        env.transport.onEvent?(.bargeIn(turnId: 12, reason: "preempt_partial"))
        XCTAssertEqual(env.platform.stopSpeakingCount, stopBefore + 2)
        env.engine.stop()
    }
}
