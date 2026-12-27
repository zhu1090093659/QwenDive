import CoreGraphics
import Foundation

public struct ExecBatchResult {
    public var ok: Bool; public var detail: String; public var memoryNotes: String; public var winContext: WinContext?; public var error: String?
    public init(ok: Bool, detail: String = "", memoryNotes: String = "", winContext: WinContext? = nil, error: String? = nil) {
        self.ok = ok; self.detail = detail; self.memoryNotes = memoryNotes; self.winContext = winContext; self.error = error
    }
}

public struct InkStroke { public var points: [CGPoint]; public init(points: [CGPoint]) { self.points = points } }

public struct ScreenshotResult {
    public var jpegData: Data; public var base64: String; public var width: Int; public var height: Int
    public init(jpegData: Data, base64: String, width: Int, height: Int) { self.jpegData = jpegData; self.base64 = base64; self.width = width; self.height = height }
}

public enum PermissionKind: String, CaseIterable {
    case accessibility, screenRecording, microphone, inputMonitoring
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
    public var safetyMode: String; public var listenMode: String; public var annotateOnly: Bool; public var voiceprintEnabled: Bool; public var voiceReplyEnabled: Bool
    public init(safetyMode: String = "smart", listenMode: String = "smart", annotateOnly: Bool = false, voiceprintEnabled: Bool = true, voiceReplyEnabled: Bool = false) {
        self.safetyMode = safetyMode; self.listenMode = listenMode; self.annotateOnly = annotateOnly; self.voiceprintEnabled = voiceprintEnabled; self.voiceReplyEnabled = voiceReplyEnabled
    }
}

public struct MemoryHit {
    public var id: Int; public var ts: Double; public var timeStr: String; public var fgWindow: String; public var userText: String; public var aiReply: String; public var actionsSummary: String
    public init(id: Int, ts: Double, timeStr: String, fgWindow: String, userText: String, aiReply: String = "", actionsSummary: String = "") {
        self.id = id; self.ts = ts; self.timeStr = timeStr; self.fgWindow = fgWindow; self.userText = userText; self.aiReply = aiReply; self.actionsSummary = actionsSummary
    }
}

public protocol TransportBridge: AnyObject {
    var onEvent: ((ServerEvent) -> Void)? { get set }
    var onConnectionState: ((Bool, String) -> Void)? { get set }
    func connect(); func disconnect(); func send(_ message: OutgoingMessage); func sendBinaryKeyframe(_ data: Data)
}
public extension TransportBridge {
    var onEvent: ((ServerEvent) -> Void)? { get { nil } set {} }
    var onConnectionState: ((Bool, String) -> Void)? { get { nil } set {} }
    func connect() {}; func disconnect() {}; func send(_ message: OutgoingMessage) {}; func sendBinaryKeyframe(_ data: Data) {}
}

public protocol PlatformServices: AnyObject {
    func permissionStatuses() -> [PermissionKind: Bool]
    func requestPermission(_ kind: PermissionKind, completion: @escaping (Bool) -> Void)
    func openPermissionSettings(_ kind: PermissionKind)
    func captureWindowContext(includeUIA: Bool) -> WinContext
    func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult?
    func isCursorInFailsafeCorner() -> Bool
    func executeAction(_ action: ExecAction, abortFlag: () -> Bool) throws -> String
    func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void)
    func stopListening(); func setMicrophoneGateMuted(_ muted: Bool)
    func speak(_ text: String); func stopSpeaking()
    func setSpeakerCallbacks(onStart: @escaping () -> Void, onFinish: @escaping () -> Void)
    func startHotkeyMonitoring(onRedPen: @escaping () -> Void, onEscape: @escaping () -> Void)
    func stopHotkeyMonitoring(); func performShortcut(_ action: LocalShortcutAction)
    func setRealtimeHooks(onPartialText: @escaping (String) -> Void, onVoiceLevel: @escaping (Float) -> Void)
    func setVoiceProcessingEnabled(_ enabled: Bool)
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
    func stopListening() {}; func setMicrophoneGateMuted(_ muted: Bool) {}; func speak(_ text: String) {}; func stopSpeaking() {}
    func setSpeakerCallbacks(onStart: @escaping () -> Void, onFinish: @escaping () -> Void) {}
    func startHotkeyMonitoring(onRedPen: @escaping () -> Void, onEscape: @escaping () -> Void) {}; func stopHotkeyMonitoring() {}
    func performShortcut(_ action: LocalShortcutAction) {}
    func setRealtimeHooks(onPartialText: @escaping (String) -> Void, onVoiceLevel: @escaping (Float) -> Void) {}
    func setVoiceProcessingEnabled(_ enabled: Bool) {}; var voiceProcessingAECSupported: Bool { true }
}

public protocol VoiceprintManaging: AnyObject {
    var enabled: Bool { get set }; var statusLabel: String { get }
    func evaluate(embedding: [Float]) -> (pass: Bool, zone: String, score: Double?)
    func stashCandidate(uttId: String, embedding: [Float]); func confirmOwnerUtterance(_ uttId: String) -> Bool; func clearProfile()
}
public extension VoiceprintManaging {
    var enabled: Bool { get { true } set {} }; var statusLabel: String { "未启用" }
    func evaluate(embedding: [Float]) -> (pass: Bool, zone: String, score: Double?) { (true, "uncalibrated", nil) }
    func stashCandidate(uttId: String, embedding: [Float]) {}; func confirmOwnerUtterance(_ uttId: String) -> Bool { false }; func clearProfile() {}
}

public protocol ShortcutMatching: AnyObject {
    func match(_ text: String, annotateOnly: Bool) -> LocalShortcutAction?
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
    func submit(title: String, command: String, onFinish: @escaping (_ title: String, _ summary: String) -> Void) -> String
    func cancelAll()
}
public extension SubtaskRunning {
    func submit(title: String, command: String, onFinish: @escaping (_ title: String, _ summary: String) -> Void) -> String { "" }
    func cancelAll() {}
}

public final class SessionUICallbacks {
    public var onState: (String, String) -> Void = { _, _ in }; public var onLog: (String) -> Void = { _ in }
    public var onCaption: (String) -> Void = { _ in }; public var onAnnotate: (Int, Int, String, String, Int) -> Void = { _, _, _, _, _ in }
    public var onCallout: (Int, Int, String, String, Bool, Int) -> Void = { _, _, _, _, _, _ in }
    public var onApprovalRequest: (String, Bool) -> Void = { _, _ in }; public var onApprovalClosed: () -> Void = {}
    public var onVoiceprintStatus: (Bool, String) -> Void = { _, _ in }; public var onIgnored: (String, String) -> Void = { _, _ in }
    public var onRedPenModeChanged: (Bool) -> Void = { _ in }; public var onVoiceLevel: (Float) -> Void = { _ in }
    public var onLiveTranscript: (String) -> Void = { _ in }; public var buildAnnotatedFrameBase64: (() -> String?)?
    public init() {}
}

public protocol SessionControlling: AnyObject {
    var settings: UserSettings { get set }; var callbacks: SessionUICallbacks { get set }
    var sessionActive: Bool { get }; var redPenMode: Bool { get }
    func start(); func stop(); func setSessionActive(_ active: Bool)
    func setSafetyMode(_ mode: String); func setListenMode(_ mode: String)
    func setAnnotateOnly(_ enabled: Bool); func setVoiceprintEnabled(_ enabled: Bool)
    func setVoiceReplyEnabled(_ enabled: Bool); func resetVoiceprint()
    func triggerStop(); func submitText(_ text: String); func decideApproval(_ approved: Bool)
    func handleEscape(); func toggleRedPen()
}
