import Foundation

/// Mac session controller: edge ASR gating, local shortcuts, WS event dispatch and safe action batches.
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
    private var _callbacks = SessionUICallbacks()
    private var _sessionActive = false, _redPenMode = false, _started = false, _listening = false
    private var _isConnected = false, _isSpeaking = false, _abortFlag = false, _pendingApproval = false
    private var _pendingBatches = 0, _abortGeneration = 0
    private var _lastEscapeUptime: TimeInterval = -1000, _lastFollowupUptime: TimeInterval = -1000
    private var _lastUserText = "", _lastUttId = "", _lastGoalAppName = "", _currentSpeakingText = ""
    private var _pendingTextDuringBatch: String?
    private var winCtxTimer: DispatchSourceTimer?
    private var duplexGatekeeper = DuplexGatekeeper()
    private var _realtimeHooksInstalled = false, voiceProcessingAECEnabled = false
    private var _lastPartialInterruptText = "", _lastPartialInterruptUptime: TimeInterval = -1000

    private static let wakeWords = ["hey qwendive", "hey skydive", "qwen dive", "sky dive", "qwendive", "skydive", "千跃", "问跃", "天问", "小云", "小助手", "电脑助手", "助手", "人工智能", "ai助手"]
    private static let followupWindow: TimeInterval = 15.0
    private static let physicalActs: Set<String> = ["click", "double_click", "right_click", "type", "hotkey", "scroll"]
    private static let dismissExact: Set<String> = ["退下", "退一下", "退下吧", "退一下吧", "不用你了", "你不用了", "休息吧", "休息一下吧", "没事了退下"]
    private static let dismissStems: Set<String> = ["退下", "退一下", "不用你", "你不用", "休息", "休息一下", "没事了退下"]

    var lastPartialInterruptIntent: String { withLock { _lastPartialInterruptText } }
    var lastGoalAppName: String { withLock { _lastGoalAppName } }

    public init(
        config: AppConfig, transport: any TransportBridge, platform: any PlatformServices,
        voiceprint: (any VoiceprintManaging)? = nil, shortcuts: (any ShortcutMatching)? = nil,
        memory: (any MemoryStoring)? = nil, subtasks: (any SubtaskRunning)? = nil
    ) {
        self.config = config; self.transport = transport; self.platform = platform
        self._settings = UserSettings(safetyMode: config.safetyMode, listenMode: config.listenMode, annotateOnly: config.annotateOnly, voiceprintEnabled: config.voiceprintEnabled, voiceReplyEnabled: config.voiceReplyEnabled)
        let vpInstance = voiceprint ?? VoiceprintProfile()
        vpInstance.enabled = config.voiceprintEnabled
        self.vp = vpInstance; self.shortcuts = shortcuts ?? ShortcutEngine(); self.memory = memory ?? MemoryStore(); self.subtasks = subtasks ?? SubtaskRunner()
        sessionQueue.setSpecific(key: sessionQueueKey, value: 1)
        installSpeakerCallbacks()
    }

    deinit { winCtxTimer?.setEventHandler {}; winCtxTimer?.cancel() }

    public var settings: UserSettings { get { withLock { _settings } } set { withLock { _settings = newValue; vp.enabled = newValue.voiceprintEnabled } } }
    public var callbacks: SessionUICallbacks { get { withLock { _callbacks } } set { withLock { _callbacks = newValue } } }
    public var sessionActive: Bool { withLock { _sessionActive } }
    public var redPenMode: Bool { withLock { _redPenMode } }

    private func onSessionQueue<T>(_ body: () -> T) -> T { DispatchQueue.getSpecific(key: sessionQueueKey) != nil ? body() : sessionQueue.sync(execute: body) }
    private func onSessionQueueAsync(_ body: @escaping () -> Void) { if DispatchQueue.getSpecific(key: sessionQueueKey) != nil { body() } else { sessionQueue.async(execute: body) } }
    private func withLock<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    public func start() {
        onSessionQueue {
            guard !self._started else { return }
            self._started = true
            self.installSpeakerCallbacks(); self.installRealtimeHooks()
            let (voiceOn, vpOn, active) = self.withLock { (self._settings.voiceReplyEnabled, self._settings.voiceprintEnabled, self._sessionActive) }
            self.platform.setVoiceProcessingEnabled(voiceOn)
            self.transport.onEvent = { [weak self] ev in self?.onSessionQueue { self?.handleServerEvent(ev) } }
            self.transport.onConnectionState = { [weak self] ok, d in self?.onSessionQueue { self?.handleConnectionState(ok, d) } }
            self.platform.startHotkeyMonitoring(
                onRedPen: { [weak self] in self?.onSessionQueue { self?.toggleRedPenOnQueue() } },
                onEscape: { [weak self] in self?.onSessionQueue { self?.handleEscapeOnQueue() } }
            )
            self.transport.connect()
            self.callbacks.onVoiceprintStatus(vpOn, self.vp.statusLabel)
            if !active { self.callbacks.onState("sleeping", "待唤醒 · 点击唤醒开始语音") }
        }
    }

    public func stop() {
        onSessionQueue {
            self._started = false
            self.resetActiveResourcesOnQueue(stopMicAlways: true, clearPendingText: false)
            self.subtasks.cancelAll(); self.platform.stopHotkeyMonitoring()
            self.transport.onEvent = nil; self.transport.onConnectionState = nil; self.transport.disconnect()
            self.callbacks.onState("sleeping", "休眠中")
        }
    }

    public func setSessionActive(_ active: Bool) {
        onSessionQueue {
            self.withLock { self._sessionActive = active }
            guard active else {
                self.resetActiveResourcesOnQueue(stopMicAlways: false, clearPendingText: true)
                self.callbacks.onState("sleeping", "休眠中"); return
            }
            self.withLock { self._abortFlag = false }
            let (needMic, voiceOn) = self.withLock { (!self._listening, self._settings.voiceReplyEnabled) }
            if needMic {
                self.platform.setVoiceProcessingEnabled(voiceOn)
                self.platform.startListening(
                    onTranscript: { [weak self] info in self?.onSessionQueue { self?.handleTranscript(info) } },
                    onPartial: { [weak self] text in self?.onSessionQueueAsync { self?.handleRealtimePartialOnQueue(text) } }
                )
                self.withLock { self._listening = true; self.voiceProcessingAECEnabled = voiceOn && self.platform.voiceProcessingAECSupported }
            }
            self.sendConfigAll(); self.callbacks.onState("listening", "聆听中"); self.startWinCtxTimer()
        }
    }

    private func resetActiveResourcesOnQueue(stopMicAlways: Bool, clearPendingText: Bool) {
        stopWinCtxTimer()
        let wasListening = withLock { () -> Bool in
            let prev = _listening
            _listening = false; _sessionActive = false; _abortFlag = true; _abortGeneration += 1
            _isSpeaking = false; _pendingApproval = false; voiceProcessingAECEnabled = false
            if clearPendingText { _pendingTextDuringBatch = nil }
            return prev
        }
        if stopMicAlways || wasListening { platform.stopListening() }
        platform.stopSpeaking(); platform.setMicrophoneGateMuted(false); duplexGatekeeper.reset()
        callbacks.onVoiceLevel(0); callbacks.onLiveTranscript(""); callbacks.onApprovalClosed()
    }

    public func setSafetyMode(_ mode: String) {
        onSessionQueue { self.withLock { self._settings.safetyMode = mode }; self.transport.send(.config(safetyMode: mode, listenMode: nil, annotateOnly: nil, ttsEngine: nil, voiceKey: nil, platform: "macos")) }
    }
    public func setListenMode(_ mode: String) {
        onSessionQueue {
            self.withLock { self._settings.listenMode = mode }
            self.transport.send(.config(safetyMode: nil, listenMode: mode, annotateOnly: nil, ttsEngine: nil, voiceKey: nil, platform: "macos"))
            self.callbacks.onCaption(["smart": "智能辨别模式", "wake": "唤醒词模式", "always": "自由全听模式"][mode] ?? mode)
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
            self.withLock { self._settings.voiceprintEnabled = enabled }; self.vp.enabled = enabled
            self.callbacks.onVoiceprintStatus(enabled, self.vp.statusLabel); self.callbacks.onLog("自适应声纹锁：" + self.vp.statusLabel)
        }
    }
    public func setVoiceReplyEnabled(_ enabled: Bool) {
        onSessionQueue {
            self.withLock { self._settings.voiceReplyEnabled = enabled }; self.platform.setVoiceProcessingEnabled(enabled)
            if !enabled {
                if self.withLock({ self.voiceProcessingAECEnabled = false; return self._isSpeaking }) { self.platform.setMicrophoneGateMuted(true) }
            } else if !self.withLock({ self._listening }) {
                self.withLock { self.voiceProcessingAECEnabled = self.platform.voiceProcessingAECSupported }
            }
        }
    }
    func setVoiceProcessingAECEnabled(_ enabled: Bool) {
        onSessionQueue {
            let speaking = self.withLock { self.voiceProcessingAECEnabled = enabled; return self._isSpeaking }
            if enabled { self.platform.setVoiceProcessingEnabled(true) } else if speaking { self.platform.setMicrophoneGateMuted(true) }
        }
    }
    public func resetVoiceprint() {
        vp.clearProfile(); callbacks.onVoiceprintStatus(withLock { _settings.voiceprintEnabled }, vp.statusLabel)
        callbacks.onLog("已重置自适应声纹，将从接下来的 2 条指令自动学习")
    }
    public func triggerStop() { onSessionQueue { self.triggerStopOnQueue() } }
    public func submitText(_ text: String) { onSessionQueue { self.submitTextOnQueue(text) } }
    public func handleEscape() { onSessionQueue { self.handleEscapeOnQueue() } }
    public func toggleRedPen() { onSessionQueue { self.toggleRedPenOnQueue() } }
    public func decideApproval(_ approved: Bool) {
        onSessionQueue { self.withLock { self._pendingApproval = false }; self.transport.send(.approvalDecision(approved: approved)); self.callbacks.onApprovalClosed() }
    }

    private func triggerStopOnQueue() {
        let gen = withLock { _abortFlag = true; _abortGeneration += 1; _isSpeaking = false; _pendingApproval = false; return _abortGeneration }
        platform.stopSpeaking(); platform.setMicrophoneGateMuted(false); callbacks.onApprovalClosed()
        transport.send(.manualBargeIn); callbacks.onState("listening", "聆听中")
        sessionQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.withLock { if self?._abortGeneration == gen { self?._abortFlag = false } } }
    }

    private func toggleRedPenOnQueue() {
        let en = withLock { _redPenMode.toggle(); return _redPenMode }
        callbacks.onRedPenModeChanged(en); callbacks.onCaption(en ? "拖动鼠标红笔圈选 (松开即完成)" : "聆听中")
    }

    private func handleEscapeOnQueue() {
        let now = ProcessInfo.processInfo.systemUptime
        let (rp, sp, last) = withLock { () -> (Bool, Bool, TimeInterval) in defer { _lastEscapeUptime = now }; return (_redPenMode, _isSpeaking, _lastEscapeUptime) }
        if rp { withLock { _redPenMode = false }; callbacks.onRedPenModeChanged(false); return }
        if sp || (now - last) < 0.45 { triggerStopOnQueue() }
    }

    private func submitTextOnQueue(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let fg = platform.captureWindowContext(includeUIA: false).foregroundTitle
        withLock { _lastUserText = text; _lastUttId = ""; _abortFlag = false; _lastFollowupUptime = ProcessInfo.processInfo.systemUptime; _lastGoalAppName = Self.appNamePart(of: fg) }
        callbacks.onState("acting", "正在处理：" + text)
        uplinkQueue.async { [weak self] in guard let self else { return }; self.pushKeyframeSync(); self.transport.send(.textInput(text: text)) }
    }

    private func sendUtterance(text: String, info: EdgeTranscriptInfo, uttId: String, vpScore: Double?, vpZone: String) {
        let fg = platform.captureWindowContext(includeUIA: false).foregroundTitle
        withLock { _lastUserText = text; _lastUttId = uttId; _lastFollowupUptime = ProcessInfo.processInfo.systemUptime; _lastGoalAppName = Self.appNamePart(of: fg) }
        uplinkQueue.async { [weak self] in
            guard let self else { return }
            self.pushKeyframeSync()
            let drawB64 = self.withLock { self._callbacks.buildAnnotatedFrameBase64 }?()
            var ctx = self.platform.captureWindowContext(includeUIA: true); ctx.platform = "macos"
            self.transport.send(.localTranscript(uttId: uttId, text: text, asrMs: info.asrMs, aedTags: info.aedTags, emotion: info.emotion, voiceprintScore: vpScore, voiceprintZone: vpZone, rmsPeak: info.rmsPeak, winCtx: ctx, memoryRecent: self.memory.recentSummary(limit: 5), drawOverlayBase64: drawB64))
        }
    }

    private func pushKeyframeSync(reusing shot: ScreenshotResult? = nil) {
        guard let s = shot ?? platform.captureScreenJPEG(maxWidth: 1920, maxHeight: 1080, strokes: []) else { return }
        transport.sendBinaryKeyframe(BinaryFrameCodec.keyframe(jpegData: s.jpegData, width: s.width, height: s.height))
    }

    private func handleConnectionState(_ connected: Bool, _ detail: String) {
        _ = detail; withLock { _isConnected = connected }
        if connected { sendConfigAll() } else if withLock({ _sessionActive }) { callbacks.onState("idle", "重连中...") }
    }

    private func sendConfigAll() {
        let s = withLock { _settings }
        transport.send(.config(safetyMode: s.safetyMode, listenMode: s.listenMode, annotateOnly: s.annotateOnly, ttsEngine: "client_sapi", voiceKey: nil, platform: "macos"))
    }

    private func startWinCtxTimer() {
        stopWinCtxTimer()
        let t = DispatchSource.makeTimerSource(queue: timerQueue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0)
        t.setEventHandler { [weak self] in
            guard let self, self.withLock({ self._sessionActive }) else { return }
            var ctx = self.platform.captureWindowContext(includeUIA: false); ctx.platform = "macos"
            self.transport.send(.winCtx(ctx))
        }
        t.resume(); winCtxTimer = t
    }
    private func stopWinCtxTimer() { winCtxTimer?.setEventHandler {}; winCtxTimer?.cancel(); winCtxTimer = nil }

    private func installSpeakerCallbacks() {
        platform.setSpeakerCallbacks(onStart: { [weak self] in
            self?.onSessionQueue {
                guard let self else { return }
                let (mute, txt) = self.withLock { self._isSpeaking = true; return (!self.voiceProcessingAECEnabled, self._currentSpeakingText) }
                self.platform.setMicrophoneGateMuted(mute); self.transport.send(.ttsState(playing: true)); self.callbacks.onState("speaking", txt)
            }
        }, onFinish: { [weak self] in
            self?.onSessionQueue {
                guard let self else { return }
                self.withLock { self._isSpeaking = false }; self.platform.setMicrophoneGateMuted(false)
                self.transport.send(.ttsState(playing: false)); self.callbacks.onState("listening", "聆听中")
            }
        })
    }

    private func installRealtimeHooks() {
        guard !withLock({ defer { _realtimeHooksInstalled = true }; return _realtimeHooksInstalled }) else { return }
        platform.setRealtimeHooks(
            onPartialText: { [weak self] t in self?.onSessionQueueAsync { self?.handleRealtimePartialOnQueue(t) } },
            onVoiceLevel: { [weak self] lv in self?.onSessionQueueAsync { self?.handleVoiceLevelOnQueue(lv) } }
        )
    }

    private func handleRealtimePartialOnQueue(_ rawText: String) {
        let text = DuplexGatekeeper.normalized(rawText)
        guard withLock({ _sessionActive }), !text.isEmpty else { if text.isEmpty { callbacks.onLiveTranscript("") }; return }
        callbacks.onLiveTranscript(text)
        let now = ProcessInfo.processInfo.systemUptime
        let s = withLock { (_isSpeaking, _pendingBatches > 0, voiceProcessingAECEnabled, _lastPartialInterruptText, _lastPartialInterruptUptime) }
        let inGrace = !s.3.isEmpty && (now - s.4 <= DuplexGatekeeper.interruptDedupWindow)
        if s.0 || s.1 || inGrace {
            if DuplexGatekeeper.isInterruptIntent(text) {
                withLock { _lastPartialInterruptText = text; _lastPartialInterruptUptime = now }
                if duplexGatekeeper.shouldTriggerEarlyStop(now: now) { performLocalInterruptOnQueue() }
            } else if s.0 && s.2 && !inGrace { return }
        }
        if duplexGatekeeper.shouldSendLocalPartial(text: text, now: now) { transport.send(.localPartial(text: text)) }
    }

    private func handleVoiceLevelOnQueue(_ level: Float) {
        guard withLock({ _sessionActive && _started }), duplexGatekeeper.shouldForwardVoiceLevel(now: ProcessInfo.processInfo.systemUptime) else { return }
        callbacks.onVoiceLevel(max(0, min(1, level)))
    }

    private func performLocalInterruptOnQueue() {
        withLock { _abortFlag = true; _abortGeneration += 1; _isSpeaking = false; _pendingApproval = false }
        platform.stopSpeaking(); platform.setMicrophoneGateMuted(false); callbacks.onApprovalClosed()
        transport.send(.manualBargeIn); callbacks.onState("interrupted", "已打断")
    }

    private func handleTranscript(_ info: EdgeTranscriptInfo) {
        defer { callbacks.onLiveTranscript("") }
        let (curSettings, active) = withLock { (_settings, _sessionActive) }
        guard active else { return }
        if info.isNonSpeechEvent { callbacks.onIgnored(info.text, "声学事件"); return }

        var vpScore: Double? = nil, vpZone = curSettings.voiceprintEnabled ? "uncalibrated" : "disabled"
        if curSettings.voiceprintEnabled && !info.embedding.isEmpty {
            let res = vp.evaluate(embedding: info.embedding); vpZone = res.zone; vpScore = res.score
            if !res.pass { callbacks.onIgnored(info.text, "声纹过滤"); return }
        }
        if vpZone == "uncertain", let score = vpScore, score < 0.45, !withLock({ _lastFollowupUptime > 0 && (ProcessInfo.processInfo.systemUptime - _lastFollowupUptime) <= Self.followupWindow }) {
            callbacks.onIgnored(info.text, "声纹置信度不足")
            callbacks.onLog("[声纹拦截] uncertain 分数 \(String(format: "%.3f", score)) 低于 0.45 且不在追问窗口：\(info.text)"); return
        }

        let text = info.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if Self.isDismissPhrase(text) {
            callbacks.onLog("[本地休眠] 命中退下指令：\(text)"); triggerStopOnQueue(); setSessionActive(false)
            callbacks.onState("sleeping", "好的，已退下休眠"); return
        }

        let uttId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        if !info.embedding.isEmpty && info.rmsPeak >= 0.022 { vp.stashCandidate(uttId: uttId, embedding: info.embedding) }
        let recentInt = withLock { (_lastPartialInterruptText, _lastPartialInterruptUptime) }
        if !recentInt.0.isEmpty, ProcessInfo.processInfo.systemUptime - recentInt.1 <= DuplexGatekeeper.interruptDedupWindow {
            if text == recentInt.0 || recentInt.0.hasPrefix(text) { return }
            withLock { _abortFlag = false }
        }

        let (speaking, execBusy, aecOn) = withLock { (_isSpeaking, _pendingBatches > 0, voiceProcessingAECEnabled) }
        if speaking && aecOn {
            if DuplexGatekeeper.shouldInterruptDuringPlayback(text: text, voiceprintPass: true) { performLocalInterruptOnQueue() }
            else { callbacks.onIgnored(text, "播报回声忽略") }
            return
        }
        if TextProcessing.isAbortPhrase(text) {
            if speaking || execBusy { triggerStopOnQueue(); return }
            let wc = text.unicodeScalars.reduce(0) { $0 + (TextProcessing.isWordScalar($1) ? 1 : 0) }
            if wc > 0 && wc <= 6 { callbacks.onLog("[本地停止] 空闲停止指令本地处理不上传：\(text)"); triggerStopOnQueue(); return }
        }

        let hasWake = Self.wakeWords.contains { text.lowercased().contains($0) }
        if curSettings.listenMode != "wake" || hasWake, let action = shortcuts.match(text, annotateOnly: curSettings.annotateOnly) {
            platform.performShortcut(action)
            if vp.confirmOwnerUtterance(uttId) { callbacks.onVoiceprintStatus(true, vp.statusLabel) }
            callbacks.onState("acting", action.summary)
            let reply = shortcuts.spokenReply(for: action)
            memory.record(fgWindow: platform.captureWindowContext(includeUIA: false).foregroundTitle, userText: text, aiReply: reply, actionsSummary: action.summary, mode: "shortcut", thumbnailJPEG: nil)
            withLock { _lastUserText = text; _lastUttId = uttId; _lastFollowupUptime = ProcessInfo.processInfo.systemUptime }
            if curSettings.voiceReplyEnabled && !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                withLock { _currentSpeakingText = reply }; platform.speak(reply)
            }
            if !withLock({ _isSpeaking }) { callbacks.onState("listening", reply.isEmpty ? action.summary : reply) }
            return
        }
        if curSettings.listenMode == "wake" && !hasWake && !withLock({ (_lastFollowupUptime > 0 && (ProcessInfo.processInfo.systemUptime - _lastFollowupUptime) <= Self.followupWindow) || _redPenMode || _pendingApproval }) {
            callbacks.onIgnored(text, "未含唤醒词"); return
        }
        sendUtterance(text: text, info: info, uttId: uttId, vpScore: vpScore, vpZone: vpZone)
    }

    func handleServerEvent(_ event: ServerEvent) {
        switch event {
        case .ready:
            withLock { _isConnected = true }; sendConfigAll(); callbacks.onLog("已连接到 QwenDive 网关")
            if withLock({ _sessionActive }) { callbacks.onState("listening", "聆听中") }
        case .state(let st, let cap): callbacks.onState(st, cap.isEmpty ? "聆听中" : cap)
        case .transcriptFinal(let text, _):
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty { callbacks.onCaption(t) }
        case .transcriptPartial, .ttsAudio: break
        case .speakText(_, let text):
            let txt = text.trimmingCharacters(in: .whitespacesAndNewlines); guard !txt.isEmpty else { return }
            if withLock({ _pendingBatches > 0 }) {
                withLock { _pendingTextDuringBatch = txt }; callbacks.onState("acting", "正在执行操作"); callbacks.onLog("[批次执行中] 暂存回复待结果确认：" + txt)
            } else { handleSpeakTextOnQueue(txt) }
        case .annotate(let x, let y, let l, let k, let d): callbacks.onAnnotate(x, y, l, k, d)
        case .callout(let x, let y, let t, let txt, let c, let d):
            callbacks.onCallout(x, y, t, txt, c, d); if !txt.isEmpty { callbacks.onLog("[\(t)] \(txt)") }
        case .execBatch(let reqId, let mode, let actions):
            let userText = withLock { _abortFlag = false; _pendingBatches += 1; _lastFollowupUptime = ProcessInfo.processInfo.systemUptime; return _lastUserText }
            callbacks.onLog("[收到动作批次 \(reqId)] 共 \(actions.count) 步：\(actions.prefix(8).map(\.act).joined(separator: ", "))")
            callbacks.onState("acting", "正在执行操作")
            execQueue.async { [weak self] in
                guard let self else { return }
                let res = self.executeBatchActions(actions)
                let shot = self.platform.captureScreenJPEG(maxWidth: 1920, maxHeight: 1080, strokes: [])
                self.memory.record(fgWindow: res.winContext?.foregroundTitle ?? "", userText: userText, aiReply: "", actionsSummary: res.detail, mode: mode, thumbnailJPEG: shot?.jpegData)
                if !res.ok { self.callbacks.onLog("[动作批次失败] \(reqId) 已中止：\(res.error ?? "未知错误")") }
                self.onSessionQueue { self.completeBatchOnQueue(result: res) }
                self.transport.send(.execResult(reqId: reqId, result: res))
                self.pushKeyframeSync(reusing: shot)
                self.captureQueue.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.pushKeyframeSync() }
            }
        case .approvalRequest(let s, let sens): withLock { _pendingApproval = true }; callbacks.onApprovalRequest(s, sens)
        case .approvalClosed: withLock { _pendingApproval = false }; callbacks.onApprovalClosed()
        case .bargeIn(let tid, let r):
            withLock { _abortFlag = true; _abortGeneration += 1; _isSpeaking = false; _pendingTextDuringBatch = nil }
            callbacks.onLog("[收到打断 barge_in] turn=\(tid) reason=\(r)")
            platform.stopSpeaking(); platform.setMicrophoneGateMuted(false); callbacks.onLiveTranscript(""); callbacks.onApprovalClosed(); callbacks.onState("interrupted", "已中断")
        case .captureNow: captureQueue.async { [weak self] in self?.pushKeyframeSync() }
        case .steeringAck(let t):
            let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { callbacks.onCaption("已接收纠偏: " + String(s.prefix(14))); callbacks.onLog("[实时纠偏注入下一步] " + s) }
        case .queued(let t, let n):
            let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
            callbacks.onCaption("已记录(+\(n)): " + String(s.prefix(12))); callbacks.onLog("[全双工排队 #\(n)] 执行中已记录下一句：\(s)")
        case .ignored(let t, let r, _): callbacks.onIgnored(t, r)
        case .commandConfirmed(let id): if !id.isEmpty && vp.confirmOwnerUtterance(id) { callbacks.onVoiceprintStatus(true, vp.statusLabel) }
        case .unknown(let t): if !t.isEmpty { callbacks.onLog("忽略未知服务端消息: " + t) }
        }
    }

    static func appNamePart(of foregroundTitle: String) -> String {
        let t = foregroundTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return "" }
        return t.firstIndex(of: "|").map { String(t[..<$0]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? t
    }

    /// Word-boundary-aware app name matcher: matches "Chrome" <-> "Google Chrome", never confuses "Code" with "Xcode".
    static func appNamesMatch(_ a: String, _ b: String) -> Bool {
        let la = a.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), lb = b.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !la.isEmpty, !lb.isEmpty else { return true }
        if la == lb { return true }
        let ta = la.split { !$0.isLetter && !$0.isNumber }.map(String.init), tb = lb.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return (ta.count == 1 && tb.count > 1 && tb.contains(ta[0])) || (tb.count == 1 && ta.count > 1 && ta.contains(tb[0]))
    }

    private static func focusTarget(of action: ExecAction) -> String { appNamePart(of: action.app ?? action.title ?? action.label ?? "") }

    private func executeBatchActions(_ actions: [ExecAction]) -> ExecBatchResult {
        var details: [String] = [], extraNotes: [String] = [], pending = actions, executedFocus = false, goalApp = withLock { _lastGoalAppName }
        let isAborted: () -> Bool = { [weak self] in self?.withLock { self?._abortFlag ?? true } ?? true }
        let shouldHalt: () -> Bool = { isAborted() || self.platform.isCursorInFailsafeCorner() }
        let fail: (String) -> ExecBatchResult = { ExecBatchResult(ok: false, detail: details.joined(separator: ", "), memoryNotes: extraNotes.joined(separator: " | "), winContext: nil, error: $0) }
        let isSwitch: (String) -> Bool = { $0 == "focus_window" || $0 == "open_app" }
        let targetsGoal: (ExecAction) -> Bool = { a in
            guard isSwitch(a.act.lowercased()) else { return false }
            if goalApp.isEmpty { return true }
            let t = Self.focusTarget(of: a); return !t.isEmpty && Self.appNamesMatch(t, goalApp)
        }

        func runOne(_ action: ExecAction) -> String? {
            let act = action.act.lowercased()
            if act == "bg_subtask" {
                let cmd = (action.cmd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let title = String((action.title ?? action.label ?? (cmd.isEmpty ? "后台子任务" : cmd)).prefix(36))
                if !cmd.isEmpty { details.append("bg_subtask:\(title)(\(subtasks.submit(title: title, command: cmd) { [weak self] t, s in self?.handleSubtaskDone(title: t, summary: s) }))") }
                return nil
            }
            if act == "recall_memory" {
                let hits = memory.search(query: action.query ?? "", minutesAgo: (action.minutes ?? 0) > 0 ? action.minutes : nil, limit: 5)
                let s = hits.map { "[\($0.timeStr.count >= 16 ? String($0.timeStr.dropFirst(11).prefix(5)) : $0.timeStr) \($0.fgWindow.prefix(14))] \($0.userText.prefix(28))" }.joined(separator: "; ")
                extraNotes.append(s.isEmpty ? "无匹配记录" : s); details.append("recall:\(hits.count)"); return nil
            }
            do {
                let d = try platform.executeAction(action, abortFlag: isAborted)
                if !d.isEmpty { details.append(d) }
                if isSwitch(act) {
                    executedFocus = true
                    let t = Self.focusTarget(of: action)
                    if !t.isEmpty && !t.lowercased().hasPrefix("http://") && !t.lowercased().hasPrefix("https://") { goalApp = t; withLock { _lastGoalAppName = t } }
                }
                return nil
            } catch { return String(describing: error) }
        }

        func checkSafety() -> String? {
            while true {
                if shouldHalt() { return "已急停" }
                var ctx = platform.captureWindowContext(includeUIA: false)
                if let w = ctx.coordWarning?.trimmingCharacters(in: .whitespacesAndNewlines), !w.isEmpty {
                    if executedFocus {
                        ctx = platform.captureWindowContext(includeUIA: false)
                        let w2 = (ctx.coordWarning ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !w2.isEmpty { return "坐标环境不可靠（\(w2)），已安全中止" }
                    } else if let idx = pending.firstIndex(where: targetsGoal) ?? pending.firstIndex(where: { isSwitch($0.act.lowercased()) }) {
                        if let e = runOne(pending.remove(at: idx)) { return e }; continue
                    } else { return "坐标环境不可靠（\(w)），已安全中止" }
                }
                let curApp = Self.appNamePart(of: ctx.foregroundTitle)
                if !goalApp.isEmpty && !curApp.isEmpty && !Self.appNamesMatch(curApp, goalApp) {
                    if let idx = pending.firstIndex(where: targetsGoal) { if let e = runOne(pending.remove(at: idx)) { return e }; continue }
                    return "前台窗口已切换到 \(curApp)，非原目标 \(goalApp)，已中止防止误操作"
                }
                return nil
            }
        }

        if shouldHalt() { return fail("已急停") }
        let startsWithSwitch = pending.first.map { isSwitch($0.act.lowercased()) } ?? false
        if !startsWithSwitch && pending.contains(where: { Self.physicalActs.contains($0.act.lowercased()) }), let err = checkSafety() { return fail(err) }
        while !pending.isEmpty {
            if shouldHalt() { return fail("已急停") }
            let action = pending.removeFirst(), act = action.act.lowercased()
            if Self.physicalActs.contains(act) {
                if let err = checkSafety() { return fail(err) }
                if shouldHalt() { return fail("已急停") }
            }
            if let err = runOne(action) { callbacks.onLog("[动作执行异常] \(act) 失败，停止剩余动作：\(err)"); return fail(err) }
        }
        let end = ProcessInfo.processInfo.systemUptime + 0.22
        while ProcessInfo.processInfo.systemUptime < end { if shouldHalt() { return fail("已急停") }; Thread.sleep(forTimeInterval: 0.02) }
        if shouldHalt() { return fail("已急停") }
        var wc = platform.captureWindowContext(includeUIA: true); wc.platform = "macos"
        return ExecBatchResult(ok: true, detail: details.joined(separator: ", "), memoryNotes: extraNotes.joined(separator: " | "), winContext: wc, error: nil)
    }

    private func completeBatchOnQueue(result: ExecBatchResult) {
        let pendingReply = withLock { () -> String? in _pendingBatches = max(0, _pendingBatches - 1); defer { _pendingTextDuringBatch = nil }; return _pendingTextDuringBatch }
        if result.ok { if let r = pendingReply, !r.isEmpty { handleSpeakTextOnQueue(r) }; return }
        if result.error != "已急停" {
            callbacks.onState("listening", "这步没做成，已安全停下")
            if withLock({ _settings.voiceReplyEnabled }) {
                let h = Self.failureSpokenHint(for: result.error ?? ""); withLock { _currentSpeakingText = h }; platform.speak(h)
            }
        }
        if let r = pendingReply, !r.isEmpty { callbacks.onLog("[动作未完成] 已丢弃批次期间的回复「\(r)」：\(result.error ?? "未知错误")") }
    }

    static func failureSpokenHint(for errorText: String) -> String {
        if errorText.contains("focus_not_input") { return "没找到输入框，已停下" }
        if errorText.contains("focus_not_found") { return "没找到目标窗口，已停下" }
        if errorText.contains("open_app_failed") || errorText.contains("open_url_failed") { return "打开没成功，已停下" }
        if errorText.contains("坐标环境") { return "窗口位置不可靠，已停下" }
        if errorText.contains("前台") || errorText.contains("切换") { return "窗口切换了，已安全停下" }
        return "这步没做成，已停下"
    }

    private func handleSpeakTextOnQueue(_ txt: String) {
        let text = txt.trimmingCharacters(in: .whitespacesAndNewlines); guard !text.isEmpty else { return }
        let (userText, voiceOn) = withLock { _lastFollowupUptime = ProcessInfo.processInfo.systemUptime; return (_lastUserText, _settings.voiceReplyEnabled) }
        memory.record(fgWindow: platform.captureWindowContext(includeUIA: false).foregroundTitle, userText: userText, aiReply: text, actionsSummary: "", mode: "qa", thumbnailJPEG: nil)
        if voiceOn { withLock { _currentSpeakingText = text }; callbacks.onState("speaking", text); platform.speak(text) }
        else { callbacks.onState("listening", text); callbacks.onLog("[QwenDive 回复 · 静音] " + text) }
    }

    /// Zero-regex single-pass scalar scanner for dismiss phrases.
    static func isDismissPhrase(_ text: String) -> Bool {
        var whole = String.UnicodeScalarView(), cur = String.UnicodeScalarView(), clauses: [String] = []
        whole.reserveCapacity(text.unicodeScalars.count)
        for u in text.unicodeScalars {
            if TextProcessing.isWordScalar(u) {
                let lo = (u.value >= 65 && u.value <= 90) ? Unicode.Scalar(u.value + 32)! : u
                whole.append(lo); cur.append(lo)
            } else if !cur.isEmpty { clauses.append(String(cur)); cur.removeAll(keepingCapacity: true) }
        }
        if !cur.isEmpty { clauses.append(String(cur)) }
        guard !whole.isEmpty else { return false }
        let matchOne: (String) -> Bool = { s in
            if dismissExact.contains(s) { return true }
            var st = s; while let l = st.last, l == "了" || l == "吧" || l == "呢" { st.removeLast() }
            return !st.isEmpty && dismissStems.contains(st)
        }
        return matchOne(String(whole)) || (!clauses.isEmpty && clauses.allSatisfy(matchOne))
    }

    private func handleSubtaskDone(title: String, summary: String) {
        onSessionQueue {
            let ok = summary.contains("rc=0") && !summary.contains("异常") && !summary.contains("超时")
            self.callbacks.onLog("[后台任务\(ok ? "完成" : "异常") · \(title)] \(summary)")
            self.memory.record(fgWindow: "BackgroundSubtask", userText: title, aiReply: String(summary.prefix(200)), actionsSummary: "subtask", mode: "plan", thumbnailJPEG: nil)
            let lines = summary.components(separatedBy: .newlines).filter { !$0.isEmpty }
            if self.withLock({ self._sessionActive }) {
                self.callbacks.onCaption("\(title): \(String((lines.count > 1 ? lines[1] : (lines.first ?? "")).prefix(16)))")
                if self.withLock({ self._settings.voiceReplyEnabled }) {
                    let s = "后台任务\(title)\(ok ? "已完成" : "出现异常")。"; self.withLock { self._currentSpeakingText = s }; self.platform.speak(s)
                }
            }
        }
    }
}
