import CoreGraphics
import Foundation

// ============================================================================
// FROZEN CROSS-MODULE CONTRACTS (Lead-owned). Subagents must NOT edit this file
// or Models.swift / TextProcessing.swift; implement against these types.
// ============================================================================

public struct ExecBatchResult {
    public var ok: Bool
    public var detail: String
    public var memoryNotes: String
    public var winContext: WinContext?
    public var error: String?
    public init(ok: Bool, detail: String = "", memoryNotes: String = "", winContext: WinContext? = nil, error: String? = nil) {
        self.ok = ok; self.detail = detail; self.memoryNotes = memoryNotes; self.winContext = winContext; self.error = error
    }
}

// Points are in main-screen Quartz point coordinates (top-left origin, matching CGEvent).
public struct InkStroke {
    public var points: [CGPoint]
    public init(points: [CGPoint]) { self.points = points }
}

public struct ScreenshotResult {
    public var jpegData: Data
    public var base64: String
    public var width: Int
    public var height: Int
    public init(jpegData: Data, base64: String, width: Int, height: Int) {
        self.jpegData = jpegData; self.base64 = base64; self.width = width; self.height = height
    }
}

public enum PermissionKind: String, CaseIterable {
    case accessibility
    case screenRecording
    case microphone
    case inputMonitoring

    public var displayName: String {
        switch self {
        case .accessibility: return "辅助功能 (键鼠控制与控件读取)"
        case .screenRecording: return "屏幕录制 (截屏画面)"
        case .microphone: return "麦克风 (本地语音识别)"
        case .inputMonitoring: return "输入监控 (全局快捷键)"
        }
    }
}

public struct UserSettings: Equatable {
    public var safetyMode: String
    public var listenMode: String
    public var annotateOnly: Bool
    public var voiceprintEnabled: Bool
    public var voiceReplyEnabled: Bool
    public init(safetyMode: String = "smart", listenMode: String = "smart", annotateOnly: Bool = false, voiceprintEnabled: Bool = true, voiceReplyEnabled: Bool = false) {
        self.safetyMode = safetyMode; self.listenMode = listenMode; self.annotateOnly = annotateOnly
        self.voiceprintEnabled = voiceprintEnabled; self.voiceReplyEnabled = voiceReplyEnabled
    }
}

public struct MemoryHit {
    public var id: Int
    public var ts: Double
    public var timeStr: String
    public var fgWindow: String
    public var userText: String
    public var aiReply: String
    public var actionsSummary: String
    public init(id: Int, ts: Double, timeStr: String, fgWindow: String, userText: String, aiReply: String = "", actionsSummary: String = "") {
        self.id = id; self.ts = ts; self.timeStr = timeStr; self.fgWindow = fgWindow
        self.userText = userText; self.aiReply = aiReply; self.actionsSummary = actionsSummary
    }
}

// MARK: - Network transport (implemented by QwenDiveNet)
public protocol TransportBridge: AnyObject {
    var onEvent: ((ServerEvent) -> Void)? { get set }
    var onConnectionState: ((Bool, String) -> Void)? { get set }
    func connect()
    func disconnect()
    func send(_ message: OutgoingMessage)
    func sendBinaryKeyframe(_ data: Data)
}

public extension TransportBridge {
    var onEvent: ((ServerEvent) -> Void)? { get { nil } set {} }
    var onConnectionState: ((Bool, String) -> Void)? { get { nil } set {} }
    func connect() {}
    func disconnect() {}
    func send(_ message: OutgoingMessage) {}
    func sendBinaryKeyframe(_ data: Data) {}
}

// MARK: - OS and voice services (implemented by QwenDivePlatform)
// Must be safe to call from background queues; UI callbacks must be dispatched to main by callers.
public protocol PlatformServices: AnyObject {
    func permissionStatuses() -> [PermissionKind: Bool]
    func requestPermission(_ kind: PermissionKind, completion: @escaping (Bool) -> Void)
    func openPermissionSettings(_ kind: PermissionKind)

    // Capture context. foreground_title must be "AppName | WindowTitle" (no .exe).
    // screenW/screenH/cursorXY/uia coords use main-screen Quartz point space; uia x,y normalised 0..1000, max 28.
    func captureWindowContext(includeUIA: Bool) -> WinContext
    // JPEG max ~1920x1080 q82, compositing optional red ink strokes. Returns nil on failure.
    func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult?
    func isCursorInFailsafeCorner() -> Bool

    // Physical actions: focus_window, open_app, click, double_click, right_click, type, hotkey, scroll, wait.
    // Returns human-readable detail (e.g. "click(120,240)"). Throws on failure.
    // dy convention: negative dy scrolls DOWN, positive dy scrolls UP (matches Windows WHEEL data=dy).
    // keys convention: "cmd"/"win"/"super" -> Command, "option"/"alt" -> Option, "ctrl" -> Control, "shift" -> Shift.
    // type.clear uses cmd+a then backspace on macOS.
    func executeAction(_ action: ExecAction, abortFlag: () -> Bool) throws -> String

    // Local microphone -> Silero VAD cut -> SenseVoice ASR (cleaned via TextProcessing) + CAM++ embedding.
    // onTranscript fires on a background queue per completed utterance; onPartial for live previews.
    func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void)
    func stopListening()
    func setMicrophoneGateMuted(_ muted: Bool)

    func speak(_ text: String)
    func stopSpeaking()
    func setSpeakerCallbacks(onStart: @escaping () -> Void, onFinish: @escaping () -> Void)

    // Raw global key events; business decisions live in SessionEngine.
    func startHotkeyMonitoring(onRedPen: @escaping () -> Void, onEscape: @escaping () -> Void)
    func stopHotkeyMonitoring()

    func performShortcut(_ action: LocalShortcutAction)

    // Full-duplex realtime hooks (default no-op for non-streaming implementations).
    // onPartialText emits live streaming ASR partial text while user speaks (throttled by producer).
    // onVoiceLevel emits smoothed microphone input level 0..1 for waveform animation (~20 Hz max).
    func setRealtimeHooks(onPartialText: @escaping (String) -> Void, onVoiceLevel: @escaping (Float) -> Void)
    // Toggle macOS VoiceProcessingIO (system AEC) for speaker-duplex mode; applies on next startListening.
    func setVoiceProcessingEnabled(_ enabled: Bool)
    // True when VoiceProcessingIO AEC is compatible with this platform's TTS output path. Defaults true for tests/mocks.
    var voiceProcessingAECSupported: Bool { get }
}

public extension PlatformServices {
    func permissionStatuses() -> [PermissionKind: Bool] { [:] }
    func requestPermission(_ kind: PermissionKind, completion: @escaping (Bool) -> Void) { completion(false) }
    func openPermissionSettings(_ kind: PermissionKind) {}
    func captureWindowContext(includeUIA: Bool) -> WinContext { WinContext() }
    func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult? { nil }
    func isCursorInFailsafeCorner() -> Bool { false }
    func executeAction(_ action: ExecAction, abortFlag: () -> Bool) throws -> String { "" }
    func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void) {}
    func stopListening() {}
    func setMicrophoneGateMuted(_ muted: Bool) {}
    func speak(_ text: String) {}
    func stopSpeaking() {}
    func setSpeakerCallbacks(onStart: @escaping () -> Void, onFinish: @escaping () -> Void) {}
    func startHotkeyMonitoring(onRedPen: @escaping () -> Void, onEscape: @escaping () -> Void) {}
    func stopHotkeyMonitoring() {}
    func performShortcut(_ action: LocalShortcutAction) {}
    func setRealtimeHooks(onPartialText: @escaping (String) -> Void, onVoiceLevel: @escaping (Float) -> Void) {}
    func setVoiceProcessingEnabled(_ enabled: Bool) {}
    var voiceProcessingAECSupported: Bool { true }
}

// MARK: - Core sub-services (implemented by QwenDiveCore agent)
public protocol VoiceprintManaging: AnyObject {
    var enabled: Bool { get set }
    var statusLabel: String { get }
    // Given an utterance embedding, returns (pass, zone, score). Zones: uncalibrated|owner|uncertain|stranger.
    func evaluate(embedding: [Float]) -> (pass: Bool, zone: String, score: Double?)
    func stashCandidate(uttId: String, embedding: [Float])
    func confirmOwnerUtterance(_ uttId: String) -> Bool
    func clearProfile()
}

public extension VoiceprintManaging {
    var enabled: Bool { get { true } set {} }
    var statusLabel: String { "未启用" }
    func evaluate(embedding: [Float]) -> (pass: Bool, zone: String, score: Double?) { (true, "uncalibrated", nil) }
    func stashCandidate(uttId: String, embedding: [Float]) {}
    func confirmOwnerUtterance(_ uttId: String) -> Bool { false }
    func clearProfile() {}
}

public protocol ShortcutMatching: AnyObject {
    // Returns nil when not a local shortcut (mirrors try_execute_local_shortcut matching semantics).
    func match(_ text: String, annotateOnly: Bool) -> LocalShortcutAction?
    // Short spoken confirmation when shortcut succeeds, e.g. "好的".
    func spokenReply(for action: LocalShortcutAction) -> String
}

public extension ShortcutMatching {
    func match(_ text: String, annotateOnly: Bool) -> LocalShortcutAction? { nil }
    func spokenReply(for action: LocalShortcutAction) -> String { "好的" }
}

public protocol MemoryStoring: AnyObject {
    func record(fgWindow: String, userText: String, aiReply: String, actionsSummary: String, mode: String, thumbnailJPEG: Data?)
    func recentSummary(limit: Int) -> [String]
    func search(query: String, minutesAgo: Double?, limit: Int) -> [MemoryHit]
}

public extension MemoryStoring {
    func record(fgWindow: String, userText: String, aiReply: String, actionsSummary: String, mode: String, thumbnailJPEG: Data?) {}
    func recentSummary(limit: Int) -> [String] { [] }
    func search(query: String, minutesAgo: Double?, limit: Int) -> [MemoryHit] { [] }
}

public protocol SubtaskRunning: AnyObject {
    // Runs a local /bin/zsh -c background task; onFinish called with summary (first ~10 lines / 600 chars).
    func submit(title: String, command: String, onFinish: @escaping (_ title: String, _ summary: String) -> Void) -> String
    func cancelAll()
}

public extension SubtaskRunning {
    func submit(title: String, command: String, onFinish: @escaping (_ title: String, _ summary: String) -> Void) -> String { "" }
    func cancelAll() {}
}

// MARK: - Session UI callbacks (implemented by QwenDiveApp, invoked on background queue; App hops to main)
public final class SessionUICallbacks {
    public var onState: (String, String) -> Void
    public var onLog: (String) -> Void
    public var onCaption: (String) -> Void
    public var onAnnotate: (Int, Int, String, String, Int) -> Void
    public var onCallout: (Int, Int, String, String, Bool, Int) -> Void
    public var onApprovalRequest: (String, Bool) -> Void
    public var onApprovalClosed: () -> Void
    public var onVoiceprintStatus: (Bool, String) -> Void
    public var onIgnored: (String, String) -> Void
    public var onRedPenModeChanged: (Bool) -> Void
    public var onVoiceLevel: (Float) -> Void
    public var onLiveTranscript: (String) -> Void
    // App-owned hook: if user drew red ink, composite it onto a fresh screenshot, clear canvas, return base64; else nil.
    public var buildAnnotatedFrameBase64: (() -> String?)?
    public init() {
        self.onState = { _, _ in }
        self.onLog = { _ in }
        self.onCaption = { _ in }
        self.onAnnotate = { _, _, _, _, _ in }
        self.onCallout = { _, _, _, _, _, _ in }
        self.onApprovalRequest = { _, _ in }
        self.onApprovalClosed = {}
        self.onVoiceprintStatus = { _, _ in }
        self.onIgnored = { _, _ in }
        self.onRedPenModeChanged = { _ in }
        self.onVoiceLevel = { _ in }
        self.onLiveTranscript = { _ in }
        self.buildAnnotatedFrameBase64 = nil
    }
}

// MARK: - Session controller contract (SessionEngine implemented in QwenDiveCore by S2)
public protocol SessionControlling: AnyObject {
    var settings: UserSettings { get set }
    var callbacks: SessionUICallbacks { get set }
    var sessionActive: Bool { get }
    var redPenMode: Bool { get }

    func start()
    func stop()
    func setSessionActive(_ active: Bool)
    func setSafetyMode(_ mode: String)
    func setListenMode(_ mode: String)
    func setAnnotateOnly(_ enabled: Bool)
    func setVoiceprintEnabled(_ enabled: Bool)
    func setVoiceReplyEnabled(_ enabled: Bool)
    func resetVoiceprint()
    func triggerStop()
    func submitText(_ text: String)
    func decideApproval(_ approved: Bool)
    func handleEscape()
    func toggleRedPen()
}
