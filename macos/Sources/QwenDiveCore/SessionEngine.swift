import Foundation

/// Mac session controller: edge ASR gating, local shortcuts, WS event dispatch and action batches.
public final class SessionEngine: SessionControlling {
    private let lock = NSLock()
    private let sessionQueue = DispatchQueue(label: "qwendive.session")
    private let sessionQueueKey = DispatchSpecificKey<UInt8>()
    private let execQueue = DispatchQueue(label: "qwendive.exec")
    private let captureQueue = DispatchQueue(label: "qwendive.capture", qos: .userInitiated)
    private let uplinkQueue = DispatchQueue(label: "qwendive.uplink", qos: .userInitiated)
    private let timerQueue = DispatchQueue(label: "qwendive.winctx.timer", qos: .utility)

    private let config: AppConfig
    private let transport: any TransportBridge
    private let platform: any PlatformServices
    private let vp: any VoiceprintManaging
    private let shortcuts: any ShortcutMatching
    private let memory: any MemoryStoring
    private let subtasks: any SubtaskRunning

    private var _settings: UserSettings
    private var _callbacks: SessionUICallbacks
    private var _sessionActive = false
    private var _redPenMode = false
    private var _started = false
    private var _listening = false
    private var _isConnected = false
    private var _isSpeaking = false
    private var _pendingBatches = 0
    private var _abortFlag = false
    private var _abortGeneration = 0
    private var _pendingApproval = false
    private var _lastEscapeUptime: TimeInterval = -1000
    private var _lastFollowupUptime: TimeInterval = -1000
    private var _lastUserText = ""
    private var _lastUttId = ""
    private var _currentSpeakingText = ""
    private var winCtxTimer: DispatchSourceTimer?
    // Queue-confined to sessionQueue.
    private var duplexGatekeeper = DuplexGatekeeper()
    private var _realtimeHooksInstalled = false
    // Protected by lock: true only when mic capture runs with system voice processing active.
    private var voiceProcessingAECEnabled = false
    private var _lastPartialInterruptText = ""
    private var _lastPartialInterruptUptime: TimeInterval = -1000

    private static let wakeWords: [String] = [
        "hey qwendive", "hey skydive", "qwen dive", "sky dive",
        "qwendive", "skydive", "千跃", "问跃", "天问", "小云", "小助手",
        "电脑助手", "助手", "人工智能", "ai助手",
    ]
    private static let followupWindow: TimeInterval = 15.0

    // Partial intent that most recently triggered (or was absorbed by cooldown of) local early-stop.
    var lastPartialInterruptIntent: String { withLock { _lastPartialInterruptText } }

    public init(
        config: AppConfig,
        transport: any TransportBridge,
        platform: any PlatformServices,
        voiceprint: (any VoiceprintManaging)? = nil,
        shortcuts: (any ShortcutMatching)? = nil,
        memory: (any MemoryStoring)? = nil,
        subtasks: (any SubtaskRunning)? = nil
    ) {
        self.config = config
        self.transport = transport
        self.platform = platform
        self._settings = UserSettings(
            safetyMode: config.safetyMode,
            listenMode: config.listenMode,
            annotateOnly: config.annotateOnly,
            voiceprintEnabled: config.voiceprintEnabled,
            voiceReplyEnabled: config.voiceReplyEnabled
        )
        self._callbacks = SessionUICallbacks()
        let vpInstance = voiceprint ?? VoiceprintProfile()
        vpInstance.enabled = config.voiceprintEnabled
        self.vp = vpInstance
        self.shortcuts = shortcuts ?? ShortcutEngine()
        self.memory = memory ?? MemoryStore()
        self.subtasks = subtasks ?? SubtaskRunner()
        sessionQueue.setSpecific(key: sessionQueueKey, value: 1)
        installSpeakerCallbacks()
    }

    deinit {
        winCtxTimer?.setEventHandler {}
        winCtxTimer?.cancel()
    }

    // MARK: - SessionControlling properties

    public var settings: UserSettings {
        get { withLock { _settings } }
        set {
            withLock {
                _settings = newValue
                vp.enabled = newValue.voiceprintEnabled
            }
        }
    }

    public var callbacks: SessionUICallbacks {
        get { withLock { _callbacks } }
        set { withLock { _callbacks = newValue } }
    }

    public var sessionActive: Bool { withLock { _sessionActive } }
    public var redPenMode: Bool { withLock { _redPenMode } }

    // MARK: - Lifecycle

    public func start() {
        onSessionQueue {
            guard !self._started else { return }
            self._started = true
            self.installSpeakerCallbacks()
            self.installRealtimeHooks()
            let voiceReplyOn = self.withLock { self._settings.voiceReplyEnabled }
            self.platform.setVoiceProcessingEnabled(voiceReplyOn)

            self.transport.onEvent = { [weak self] event in
                guard let self else { return }
                self.onSessionQueue { self.handleServerEvent(event) }
            }
            self.transport.onConnectionState = { [weak self] connected, detail in
                guard let self else { return }
                self.onSessionQueue { self.handleConnectionState(connected, detail) }
            }
            self.platform.startHotkeyMonitoring(
                onRedPen: { [weak self] in
                    guard let self else { return }
                    self.onSessionQueue { self.toggleRedPenOnQueue() }
                },
                onEscape: { [weak self] in
                    guard let self else { return }
                    self.onSessionQueue { self.handleEscapeOnQueue() }
                }
            )
            self.transport.connect()
            let vpEnabled = self.withLock { self._settings.voiceprintEnabled }
            self.callbacks.onVoiceprintStatus(vpEnabled, self.vp.statusLabel)
            if !self.withLock({ self._sessionActive }) {
                self.callbacks.onState("sleeping", "待唤醒 · 点击唤醒开始语音")
            }
        }
    }

    public func stop() {
        onSessionQueue {
            self._started = false
            self.stopWinCtxTimer()
            self.withLock {
                if self._listening {
                    self._listening = false
                }
                self._sessionActive = false
                self._abortFlag = true
                self._abortGeneration += 1
                self._isSpeaking = false
                self._pendingApproval = false
            }
            self.platform.stopListening()
            self.platform.stopSpeaking()
            self.platform.setMicrophoneGateMuted(false)
            self.withLock { self.voiceProcessingAECEnabled = false }
            self.duplexGatekeeper.reset()
            self.callbacks.onVoiceLevel(0)
            self.callbacks.onLiveTranscript("")
            self.subtasks.cancelAll()
            self.callbacks.onApprovalClosed()
            self.platform.stopHotkeyMonitoring()
            self.transport.onEvent = nil
            self.transport.onConnectionState = nil
            self.transport.disconnect()
            self.callbacks.onState("sleeping", "休眠中")
        }
    }

    public func setSessionActive(_ active: Bool) {
        onSessionQueue {
            self.withLock { self._sessionActive = active }
            if active {
                self.withLock { self._abortFlag = false }
                let needStartMic = self.withLock { !self._listening }
                if needStartMic {
                    let voiceReplyOn = self.withLock { self._settings.voiceReplyEnabled }
                    self.platform.setVoiceProcessingEnabled(voiceReplyOn)
                    self.platform.startListening(
                        onTranscript: { [weak self] info in
                            guard let self else { return }
                            self.onSessionQueue { self.handleTranscript(info) }
                        },
                        onPartial: { [weak self] text in
                            guard let self else { return }
                            self.onSessionQueueAsync { self.handlePartial(text) }
                        }
                    )
                    self.withLock {
                        self._listening = true
                        self.voiceProcessingAECEnabled = voiceReplyOn
                    }
                }
                self.sendConfigAll()
                self.callbacks.onState("listening", "聆听中")
                self.startWinCtxTimer()
            } else {
                let wasListening = self.withLock {
                    let prev = self._listening
                    self._listening = false
                    self._abortFlag = true
                    self._abortGeneration += 1
                    self._isSpeaking = false
                    self._pendingApproval = false
                    return prev
                }
                if wasListening { self.platform.stopListening() }
                self.stopWinCtxTimer()
                self.platform.stopSpeaking()
                self.platform.setMicrophoneGateMuted(false)
                self.withLock { self.voiceProcessingAECEnabled = false }
                self.duplexGatekeeper.reset()
                self.callbacks.onVoiceLevel(0)
                self.callbacks.onLiveTranscript("")
                self.callbacks.onApprovalClosed()
                self.callbacks.onState("sleeping", "休眠中")
            }
        }
    }

    // MARK: - Settings

    public func setSafetyMode(_ mode: String) {
        onSessionQueue {
            self.withLock { self._settings.safetyMode = mode }
            self.transport.send(.config(safetyMode: mode, listenMode: nil, annotateOnly: nil, ttsEngine: nil, voiceKey: nil, platform: "macos"))
        }
    }

    public func setListenMode(_ mode: String) {
        onSessionQueue {
            self.withLock { self._settings.listenMode = mode }
            self.transport.send(.config(safetyMode: nil, listenMode: mode, annotateOnly: nil, ttsEngine: nil, voiceKey: nil, platform: "macos"))
            let label: String
            switch mode {
            case "smart": label = "智能辨别模式"
            case "wake": label = "唤醒词模式"
            case "always": label = "自由全听模式"
            default: label = mode
            }
            self.callbacks.onCaption(label)
        }
    }

    public func setAnnotateOnly(_ enabled: Bool) {
        onSessionQueue {
            self.withLock { self._settings.annotateOnly = enabled }
            self.transport.send(.config(safetyMode: nil, listenMode: nil, annotateOnly: enabled, ttsEngine: nil, voiceKey: nil, platform: "macos"))
            self.callbacks.onCaption(enabled ? "仅画圈指路" : "聆听中")
        }
    }

    public func setVoiceprintEnabled(_ enabled: Bool) {
        onSessionQueue {
            self.withLock { self._settings.voiceprintEnabled = enabled }
            self.vp.enabled = enabled
            self.callbacks.onVoiceprintStatus(enabled, self.vp.statusLabel)
            self.callbacks.onLog("自适应声纹锁：" + self.vp.statusLabel)
        }
    }

    public func setVoiceReplyEnabled(_ enabled: Bool) {
        onSessionQueue {
            self.withLock { self._settings.voiceReplyEnabled = enabled }
            self.platform.setVoiceProcessingEnabled(enabled)
            if !enabled {
                self.withLock { self.voiceProcessingAECEnabled = false }
                if self.withLock({ self._isSpeaking }) {
                    self.platform.setMicrophoneGateMuted(true)
                }
            } else if !self.withLock({ self._listening }) {
                // Mic is not capturing yet; next startListening runs with voice processing enabled.
                self.withLock { self.voiceProcessingAECEnabled = true }
            }
            // If already listening without AEC, Platform applies AEC on next startListening; keep the
            // conservative mic gate until AEC is actually active on the capture stream.
        }
    }

    // Internal override for host/tests to force duplex gate policy once AEC is live on capture.
    func setVoiceProcessingAECEnabled(_ enabled: Bool) {
        onSessionQueue {
            self.withLock { self.voiceProcessingAECEnabled = enabled }
            if enabled {
                self.platform.setVoiceProcessingEnabled(true)
            } else if self.withLock({ self._isSpeaking }) {
                self.platform.setMicrophoneGateMuted(true)
            }
        }
    }

    public func resetVoiceprint() {
        vp.clearProfile()
        let enabled = withLock { _settings.voiceprintEnabled }
        callbacks.onVoiceprintStatus(enabled, vp.statusLabel)
        callbacks.onLog("已重置自适应声纹，将从接下来的 2 条指令自动学习")
    }

    // MARK: - User actions

    public func triggerStop() {
        onSessionQueue { self.triggerStopOnQueue() }
    }

    public func submitText(_ text: String) {
        onSessionQueue { self.submitTextOnQueue(text) }
    }

    public func decideApproval(_ approved: Bool) {
        onSessionQueue {
            self.withLock { self._pendingApproval = false }
            self.transport.send(.approvalDecision(approved: approved))
            self.callbacks.onApprovalClosed()
        }
    }

    public func handleEscape() {
        onSessionQueue { self.handleEscapeOnQueue() }
    }

    public func toggleRedPen() {
        onSessionQueue { self.toggleRedPenOnQueue() }
    }

    // MARK: - Queue-confined implementations (sessionQueue)

    private func onSessionQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: sessionQueueKey) != nil { return body() }
        return sessionQueue.sync(execute: body)
    }

    private func onSessionQueueAsync(_ body: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: sessionQueueKey) != nil {
            body()
        } else {
            sessionQueue.async(execute: body)
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func triggerStopOnQueue() {
        let gen: Int = withLock {
            _abortFlag = true
            _abortGeneration += 1
            _isSpeaking = false
            _pendingApproval = false
            return _abortGeneration
        }
        platform.stopSpeaking()
        platform.setMicrophoneGateMuted(false)
        callbacks.onApprovalClosed()
        transport.send(.manualBargeIn)
        callbacks.onState("listening", "聆听中")
        sessionQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.withLock {
                if self._abortGeneration == gen { self._abortFlag = false }
            }
        }
    }

    private func toggleRedPenOnQueue() {
        let enabled = withLock {
            _redPenMode.toggle()
            return _redPenMode
        }
        callbacks.onRedPenModeChanged(enabled)
        callbacks.onCaption(enabled ? "拖动鼠标红笔圈选 (松开即完成)" : "聆听中")
    }

    private func handleEscapeOnQueue() {
        let now = ProcessInfo.processInfo.systemUptime
        let snap: (redPen: Bool, speaking: Bool, lastEsc: TimeInterval) = withLock {
            let prev = (_redPenMode, _isSpeaking, _lastEscapeUptime)
            _lastEscapeUptime = now
            return (prev.0, prev.1, prev.2)
        }
        if snap.redPen {
            withLock { _redPenMode = false }
            callbacks.onRedPenModeChanged(false)
            return
        }
        if snap.speaking || (now - snap.lastEsc) < 0.45 {
            triggerStopOnQueue()
        }
    }

    private func submitTextOnQueue(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        withLock {
            _lastUserText = text
            _lastUttId = ""
            _lastFollowupUptime = ProcessInfo.processInfo.systemUptime
            _abortFlag = false
        }
        callbacks.onState("acting", "正在处理：" + text)
        uplinkQueue.async { [weak self] in
            guard let self else { return }
            self.pushKeyframeSync()
            self.transport.send(.textInput(text: text))
        }
    }

    private func sendUtterance(
        text: String,
        info: EdgeTranscriptInfo,
        uttId: String,
        vpScore: Double?,
        vpZone: String
    ) {
        withLock {
            _lastUserText = text
            _lastUttId = uttId
            _lastFollowupUptime = ProcessInfo.processInfo.systemUptime
        }
        let asrMs = info.asrMs
        let aedTags = info.aedTags
        let emotion = info.emotion
        let rms = info.rmsPeak
        uplinkQueue.async { [weak self] in
            guard let self else { return }
            // Push a fresh 0x01 keyframe BEFORE local_transcript so canvas_im is fresh.
            self.pushKeyframeSync()
            let drawB64: String? = {
                let hook = self.withLock { self._callbacks.buildAnnotatedFrameBase64 }
                return hook?()
            }()
            var ctx = self.platform.captureWindowContext(includeUIA: true)
            ctx.platform = "macos"
            let memRecent = self.memory.recentSummary(limit: 5)
            self.transport.send(.localTranscript(
                uttId: uttId,
                text: text,
                asrMs: asrMs,
                aedTags: aedTags,
                emotion: emotion,
                voiceprintScore: vpScore,
                voiceprintZone: vpZone,
                rmsPeak: rms,
                winCtx: ctx,
                memoryRecent: memRecent,
                drawOverlayBase64: drawB64
            ))
        }
    }

    private func pushKeyframeSync() {
        guard let shot = platform.captureScreenJPEG(maxWidth: 1920, maxHeight: 1080, strokes: []) else { return }
        let frame = BinaryFrameCodec.keyframe(jpegData: shot.jpegData, width: shot.width, height: shot.height)
        transport.sendBinaryKeyframe(frame)
    }

    private func handleConnectionState(_ connected: Bool, _ detail: String) {
        _ = detail
        withLock { _isConnected = connected }
        if connected {
            sendConfigAll()
        } else if withLock({ _sessionActive }) {
            callbacks.onState("idle", "重连中...")
        }
    }

    private func sendConfigAll() {
        let s = withLock { _settings }
        transport.send(.config(
            safetyMode: s.safetyMode,
            listenMode: s.listenMode,
            annotateOnly: s.annotateOnly,
            ttsEngine: "client_sapi",
            voiceKey: nil,
            platform: "macos"
        ))
    }

    private func startWinCtxTimer() {
        stopWinCtxTimer()
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let active = self.withLock { self._sessionActive }
            guard active else { return }
            var ctx = self.platform.captureWindowContext(includeUIA: false)
            ctx.platform = "macos"
            self.transport.send(.winCtx(ctx))
        }
        timer.resume()
        winCtxTimer = timer
    }

    private func stopWinCtxTimer() {
        if let t = winCtxTimer {
            t.setEventHandler {}
            t.cancel()
            winCtxTimer = nil
        }
    }

    private func installSpeakerCallbacks() {
        platform.setSpeakerCallbacks(onStart: { [weak self] in
            guard let self else { return }
            self.onSessionQueue {
                self.withLock { self._isSpeaking = true }
                let gateMuted = self.withLock { !self.voiceProcessingAECEnabled }
                self.platform.setMicrophoneGateMuted(gateMuted)
                self.transport.send(.ttsState(playing: true))
                let txt = self.withLock { self._currentSpeakingText }
                self.callbacks.onState("speaking", txt)
            }
        }, onFinish: { [weak self] in
            guard let self else { return }
            self.onSessionQueue {
                self.withLock { self._isSpeaking = false }
                self.platform.setMicrophoneGateMuted(false)
                self.transport.send(.ttsState(playing: false))
                self.callbacks.onState("listening", "聆听中")
            }
        })
    }

    // MARK: - Local ASR handling (sessionQueue)

    private func handlePartial(_ text: String) {
        handleRealtimePartialOnQueue(text)
    }

    private func installRealtimeHooks() {
        if withLock({ _realtimeHooksInstalled }) { return }
        withLock { _realtimeHooksInstalled = true }
        platform.setRealtimeHooks(
            onPartialText: { [weak self] text in
                guard let self else { return }
                self.onSessionQueueAsync { self.handleRealtimePartialOnQueue(text) }
            },
            onVoiceLevel: { [weak self] level in
                guard let self else { return }
                self.onSessionQueueAsync { self.handleVoiceLevelOnQueue(level) }
            }
        )
    }

    private func handleRealtimePartialOnQueue(_ rawText: String) {
        let text = DuplexGatekeeper.normalized(rawText)
        guard withLock({ _sessionActive }) else {
            if text.isEmpty { callbacks.onLiveTranscript("") }
            return
        }
        guard !text.isEmpty else {
            callbacks.onLiveTranscript("")
            return
        }

        callbacks.onLiveTranscript(text)

        let nowUp = ProcessInfo.processInfo.systemUptime
        let snap = withLock { (_isSpeaking, _pendingBatches > 0, voiceProcessingAECEnabled, _lastPartialInterruptText, _lastPartialInterruptUptime) }
        let isSpeaking = snap.0
        let isExecuting = snap.1
        let aecPlayback = isSpeaking && snap.2
        // After local early-stop, speaking/exec flags are already cleared; keep tracking follow-up
        // partials of the same utterance so the full stop intent is stashed and cooldown is respected.
        let inEarlyStopGrace = !snap.3.isEmpty && (nowUp - snap.4 <= DuplexGatekeeper.interruptDedupWindow)

        if isSpeaking || isExecuting || inEarlyStopGrace {
            if DuplexGatekeeper.isInterruptIntent(text) {
                triggerPartialEarlyStopOnQueue(text)
            } else if aecPlayback && !inEarlyStopGrace {
                // Under AEC playback, non-interrupt partials are residual echo: do not uplink to gateway.
                return
            }
        }

        if duplexGatekeeper.shouldSendLocalPartial(text: text, now: nowUp) {
            transport.send(.localPartial(text: text))
        }
    }

    private func handleVoiceLevelOnQueue(_ level: Float) {
        guard withLock({ _sessionActive && _started }) else { return }
        guard duplexGatekeeper.shouldForwardVoiceLevel(now: ProcessInfo.processInfo.systemUptime) else { return }
        callbacks.onVoiceLevel(max(0, min(1, level)))
    }

    private func triggerPartialEarlyStopOnQueue(_ text: String) {
        let now = ProcessInfo.processInfo.systemUptime
        withLock {
            _lastPartialInterruptText = text
            _lastPartialInterruptUptime = now
        }
        guard duplexGatekeeper.shouldTriggerEarlyStop(now: now) else { return }
        performLocalInterruptOnQueue()
    }

    private func performLocalInterruptOnQueue() {
        withLock {
            _abortFlag = true
            _abortGeneration += 1
            _isSpeaking = false
            _pendingApproval = false
        }
        platform.stopSpeaking()
        platform.setMicrophoneGateMuted(false)
        callbacks.onApprovalClosed()
        transport.send(.manualBargeIn)
        callbacks.onState("interrupted", "已打断")
    }

    private func handleTranscript(_ info: EdgeTranscriptInfo) {
        defer { callbacks.onLiveTranscript("") }
        let snap = withLock { (_settings, _sessionActive) }
        guard snap.1 else { return }
        let currentSettings = snap.0

        if info.isNonSpeechEvent {
            callbacks.onIgnored(info.text, "声学事件")
            return
        }

        var vpScore: Double? = nil
        var vpZone = currentSettings.voiceprintEnabled ? "uncalibrated" : "disabled"
        if currentSettings.voiceprintEnabled && !info.embedding.isEmpty {
            let res = vp.evaluate(embedding: info.embedding)
            vpZone = res.zone
            vpScore = res.score
            if !res.pass {
                callbacks.onIgnored(info.text, "声纹过滤")
                return
            }
        }

        let text = info.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let uttId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        if !info.embedding.isEmpty && info.rmsPeak >= 0.022 {
            vp.stashCandidate(uttId: uttId, embedding: info.embedding)
        }

        // Final tail of an utterance that already triggered local partial early-stop.
        let recentInterrupt: (String, TimeInterval) = withLock { (_lastPartialInterruptText, _lastPartialInterruptUptime) }
        if !recentInterrupt.0.isEmpty, ProcessInfo.processInfo.systemUptime - recentInterrupt.1 <= DuplexGatekeeper.interruptDedupWindow {
            if text == recentInterrupt.0 || recentInterrupt.0.hasPrefix(text) {
                return
            }
            // Final carries extra instruction beyond the partial stop intent: allow new work.
            withLock { _abortFlag = false }
        }

        let speechExecSnap = withLock { (_isSpeaking, _pendingBatches > 0, voiceProcessingAECEnabled) }
        if speechExecSnap.0 && speechExecSnap.2 {
            // AEC playback with open mic: only explicit interrupt intent stops playback; rest is echo.
            if DuplexGatekeeper.shouldInterruptDuringPlayback(text: text, voiceprintPass: true) {
                performLocalInterruptOnQueue()
            } else {
                callbacks.onIgnored(text, "播报回声忽略")
            }
            return
        }

        let busySpeakingOrExec = speechExecSnap.0 || speechExecSnap.1
        if busySpeakingOrExec && TextProcessing.isAbortPhrase(text) {
            triggerStopOnQueue()
            return
        }

        let low = text.lowercased()
        let hasWake = Self.wakeWords.contains { low.contains($0) }

        // Local zero-LLM shortcut (matches Python condition: listen_mode != "wake" or has_wake).
        if currentSettings.listenMode != "wake" || hasWake {
            if let action = shortcuts.match(text, annotateOnly: currentSettings.annotateOnly) {
                platform.performShortcut(action)
                if vp.confirmOwnerUtterance(uttId) {
                    callbacks.onVoiceprintStatus(true, vp.statusLabel)
                }
                callbacks.onState("acting", action.summary)
                let reply = shortcuts.spokenReply(for: action)
                let fg = platform.captureWindowContext(includeUIA: false).foregroundTitle
                memory.record(
                    fgWindow: fg, userText: text, aiReply: reply,
                    actionsSummary: action.summary, mode: "shortcut", thumbnailJPEG: nil
                )
                withLock {
                    _lastUserText = text
                    _lastUttId = uttId
                    _lastFollowupUptime = ProcessInfo.processInfo.systemUptime
                }
                if currentSettings.voiceReplyEnabled && !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    withLock { _currentSpeakingText = reply }
                    platform.speak(reply)
                }
                if !withLock({ _isSpeaking }) {
                    callbacks.onState("listening", "聆听中")
                }
                return
            }
        }

        // Wake mode gate: non-wake utterances pass only during 15s follow-up, red-pen or pending approval.
        if currentSettings.listenMode == "wake" && !hasWake {
            let allowContext = withLock {
                let inFollowup = _lastFollowupUptime > 0
                    && (ProcessInfo.processInfo.systemUptime - _lastFollowupUptime) <= Self.followupWindow
                return inFollowup || _redPenMode || _pendingApproval
            }
            if !allowContext {
                callbacks.onIgnored(text, "未含唤醒词")
                return
            }
        }

        sendUtterance(text: text, info: info, uttId: uttId, vpScore: vpScore, vpZone: vpZone)
    }

    // MARK: - Server events (sessionQueue)

    func handleServerEvent(_ event: ServerEvent) {
        switch event {
        case .ready:
            withLock { _isConnected = true }
            sendConfigAll()
            callbacks.onLog("已连接到 QwenDive 网关")
            if withLock({ _sessionActive }) {
                callbacks.onState("listening", "聆听中")
            }

        case .state(let state, let caption):
            callbacks.onState(state, caption.isEmpty ? "聆听中" : caption)

        case .transcriptFinal(let text, _):
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { callbacks.onCaption(t) }

        case .transcriptPartial:
            break

        case .speakText(_, let text):
            let txt = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !txt.isEmpty else { return }
            withLock { _lastFollowupUptime = ProcessInfo.processInfo.systemUptime }
            let userText = withLock { _lastUserText }
            let fg = platform.captureWindowContext(includeUIA: false).foregroundTitle
            memory.record(fgWindow: fg, userText: userText, aiReply: txt, actionsSummary: "", mode: "qa", thumbnailJPEG: nil)
            if withLock({ _settings.voiceReplyEnabled }) {
                withLock { _currentSpeakingText = txt }
                callbacks.onState("speaking", txt)
                platform.speak(txt)
            } else {
                callbacks.onState("listening", txt)
                callbacks.onLog("[QwenDive 回复 · 静音] " + txt)
            }

        case .ttsAudio:
            break

        case .annotate(let x, let y, let label, let kind, let durationMs):
            callbacks.onAnnotate(x, y, label, kind, durationMs)

        case .callout(let x, let y, let title, let text, let circle, let durationMs):
            callbacks.onCallout(x, y, title, text, circle, durationMs)
            if !text.isEmpty { callbacks.onLog("[\(title)] \(text)") }

        case .execBatch(let reqId, let mode, let actions):
            let userText: String = withLock {
                _abortFlag = false
                _pendingBatches += 1
                _lastFollowupUptime = ProcessInfo.processInfo.systemUptime
                return _lastUserText
            }
            execQueue.async { [weak self] in
                guard let self else { return }
                let result = self.executeBatchActions(actions)
                let fg = result.winContext?.foregroundTitle ?? ""
                let shot = self.platform.captureScreenJPEG(maxWidth: 1920, maxHeight: 1080, strokes: [])
                self.memory.record(
                    fgWindow: fg, userText: userText, aiReply: "",
                    actionsSummary: result.detail, mode: mode, thumbnailJPEG: shot?.jpegData
                )
                self.transport.send(.execResult(reqId: reqId, result: result))
                self.pushKeyframeSync()
                self.captureQueue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    self?.pushKeyframeSync()
                }
                self.onSessionQueue {
                    self.withLock { self._pendingBatches = max(0, self._pendingBatches - 1) }
                }
            }

        case .approvalRequest(let summary, let sensitive):
            withLock { _pendingApproval = true }
            callbacks.onApprovalRequest(summary, sensitive)

        case .approvalClosed:
            withLock { _pendingApproval = false }
            callbacks.onApprovalClosed()

        case .bargeIn:
            withLock {
                _abortFlag = true
                _abortGeneration += 1
                _isSpeaking = false
            }
            platform.stopSpeaking()
            platform.setMicrophoneGateMuted(false)
            callbacks.onLiveTranscript("")
            callbacks.onApprovalClosed()
            callbacks.onState("interrupted", "已中断")

        case .captureNow:
            captureQueue.async { [weak self] in
                self?.pushKeyframeSync()
            }

        case .steeringAck(let text):
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty {
                callbacks.onCaption("已接收纠偏: " + String(t.prefix(14)))
                callbacks.onLog("[实时纠偏注入下一步] " + t)
            }

        case .queued(let text, let queueLen):
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            callbacks.onCaption("已记录(+\(queueLen)): " + String(t.prefix(12)))
            callbacks.onLog("[全双工排队 #\(queueLen)] 执行中已记录下一句：\(t)")

        case .ignored(let text, let reason, _):
            callbacks.onIgnored(text, reason)

        case .commandConfirmed(let uttId):
            if !uttId.isEmpty && vp.confirmOwnerUtterance(uttId) {
                callbacks.onVoiceprintStatus(true, vp.statusLabel)
            }

        case .unknown(let type):
            if !type.isEmpty { callbacks.onLog("忽略未知服务端消息: " + type) }
        }
    }

    // MARK: - Batch execution (execQueue)

    private func executeBatchActions(_ actions: [ExecAction]) -> ExecBatchResult {
        var details: [String] = []
        var extraNotes: [String] = []
        let isAborted: () -> Bool = { [weak self] in
            guard let self else { return true }
            return self.withLock { self._abortFlag }
        }
        let shouldHalt: () -> Bool = {
            isAborted() || self.platform.isCursorInFailsafeCorner()
        }
        let makeFailure: () -> ExecBatchResult = {
            ExecBatchResult(
                ok: false,
                detail: details.joined(separator: ", "),
                memoryNotes: extraNotes.joined(separator: " | "),
                winContext: nil,
                error: "已急停"
            )
        }

        if shouldHalt() { return makeFailure() }

        for action in actions {
            if shouldHalt() { return makeFailure() }
            let act = action.act.lowercased()
            if act == "bg_subtask" {
                let cmd = (action.cmd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let rawTitle = action.title ?? action.label ?? (cmd.isEmpty ? "后台子任务" : cmd)
                let title = String(rawTitle.prefix(36))
                if !cmd.isEmpty {
                    let tid = subtasks.submit(title: title, command: cmd) { [weak self] t, summary in
                        self?.handleSubtaskDone(title: t, summary: summary)
                    }
                    details.append("bg_subtask:\(title)(\(tid))")
                }
            } else if act == "recall_memory" {
                let q = action.query ?? ""
                let mins: Double? = (action.minutes ?? 0) > 0 ? action.minutes : nil
                let hits = memory.search(query: q, minutesAgo: mins, limit: 5)
                let summary = hits.map { h -> String in
                    let hhmm = h.timeStr.count >= 16 ? String(h.timeStr.dropFirst(11).prefix(5)) : h.timeStr
                    return "[\(hhmm) \(h.fgWindow.prefix(14))] \(h.userText.prefix(28))"
                }.joined(separator: "; ")
                extraNotes.append(summary.isEmpty ? "无匹配记录" : summary)
                details.append("recall:\(hits.count)")
            } else {
                do {
                    let detail = try platform.executeAction(action, abortFlag: isAborted)
                    if !detail.isEmpty { details.append(detail) }
                } catch {
                    return ExecBatchResult(
                        ok: false,
                        detail: details.joined(separator: ", "),
                        memoryNotes: extraNotes.joined(separator: " | "),
                        winContext: nil,
                        error: String(describing: error)
                    )
                }
            }
        }

        // Settle 0.22s after batch before capturing final win_ctx (interruptible).
        let settleEnd = ProcessInfo.processInfo.systemUptime + 0.22
        while ProcessInfo.processInfo.systemUptime < settleEnd {
            if shouldHalt() { return makeFailure() }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if shouldHalt() { return makeFailure() }

        var wc = platform.captureWindowContext(includeUIA: true)
        wc.platform = "macos"
        return ExecBatchResult(
            ok: true,
            detail: details.joined(separator: ", "),
            memoryNotes: extraNotes.joined(separator: " | "),
            winContext: wc,
            error: nil
        )
    }

    private func handleSubtaskDone(title: String, summary: String) {
        onSessionQueue {
            let isOK = summary.contains("rc=0") && !summary.contains("异常") && !summary.contains("超时")
            self.callbacks.onLog("[后台任务\(isOK ? "完成" : "异常") · \(title)] \(summary)")
            self.memory.record(
                fgWindow: "BackgroundSubtask", userText: title,
                aiReply: String(summary.prefix(200)), actionsSummary: "subtask",
                mode: "plan", thumbnailJPEG: nil
            )
            let lines = summary.components(separatedBy: .newlines).filter { !$0.isEmpty }
            let firstLine = lines.count > 1 ? lines[1] : (lines.first ?? "")
            if self.withLock({ self._sessionActive }) {
                self.callbacks.onCaption("\(title): \(String(firstLine.prefix(16)))")
                if self.withLock({ self._settings.voiceReplyEnabled }) {
                    let spoken = "后台任务\(title)\(isOK ? "已完成" : "出现异常")。"
                    self.withLock { self._currentSpeakingText = spoken }
                    self.platform.speak(spoken)
                }
            }
        }
    }
}
