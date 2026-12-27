import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import QwenDiveCore

public final class MacPlatformServices: PlatformServices {
    public var hotkeyRedPen: String = "option+d"

    private let ttsVoice: String
    private let voiceEngine: OnDeviceVoiceEngine
    private let micListener: StreamingDuplexListener
    private let speaker = SpeechSpeaker()
    private let hotkeyMonitor = HotkeyMonitor()
    private let performer = PhysicalActionPerformer()
    private let shortcutQueue = DispatchQueue(label: "qwendive.platform.shortcut", qos: .userInitiated)

    public init(modelsDir: String? = nil, ttsVoice: String = "zh-CN") {
        let raw = (modelsDir?.isEmpty == false) ? modelsDir! : AppConfig.defaultModelsDir()
        let expanded = NSString(string: raw).expandingTildeInPath
        self.ttsVoice = ttsVoice
        self.voiceEngine = OnDeviceVoiceEngine(modelsDir: expanded)
        self.micListener = StreamingDuplexListener(voiceEngine: voiceEngine, modelsDir: expanded)
    }

    public func permissionStatuses() -> [PermissionKind: Bool] {
        [
            .accessibility: AXIsProcessTrusted(),
            .screenRecording: CGPreflightScreenCaptureAccess(),
            .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            .inputMonitoring: CGPreflightListenEventAccess(),
        ]
    }

    public func requestPermission(_ kind: PermissionKind, completion: @escaping (Bool) -> Void) {
        switch kind {
        case .accessibility:
            let opts: CFDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            let ok = AXIsProcessTrustedWithOptions(opts)
            DispatchQueue.main.async { completion(ok) }
        case .screenRecording:
            let ok = CGRequestScreenCaptureAccess()
            DispatchQueue.main.async { completion(ok) }
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                DispatchQueue.main.async { completion(true) }
            } else {
                AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { completion(ok) } }
            }
        case .inputMonitoring:
            let ok = CGRequestListenEventAccess()
            DispatchQueue.main.async { completion(ok) }
        }
    }

    public func openPermissionSettings(_ kind: PermissionKind) {
        let anchor: String
        switch kind {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .microphone: anchor = "Privacy_Microphone"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        if Thread.isMainThread { _ = NSWorkspace.shared.open(url) } else { DispatchQueue.main.async { _ = NSWorkspace.shared.open(url) } }
    }

    public func captureWindowContext(includeUIA: Bool) -> WinContext { WindowContextCollector.captureWindowContext(includeUIA: includeUIA) }
    public func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult? {
        ScreenCaptureHelper.captureScreenJPEG(maxWidth: maxWidth, maxHeight: maxHeight, strokes: strokes)
    }
    public func isCursorInFailsafeCorner() -> Bool { performer.isCursorInFailsafeCorner() }
    public func executeAction(_ action: ExecAction, abortFlag: () -> Bool) throws -> String { try performer.execute(action, abortFlag: abortFlag) }

    public func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void) {
        micListener.startListening(onTranscript: onTranscript, onPartial: onPartial)
    }
    public func stopListening() { micListener.stopListening() }
    public func setMicrophoneGateMuted(_ muted: Bool) { micListener.setMicrophoneGateMuted(muted) }
    public func setRealtimeHooks(onPartialText: @escaping (String) -> Void, onVoiceLevel: @escaping (Float) -> Void) {
        micListener.setRealtimeHooks(onPartialText: onPartialText, onVoiceLevel: onVoiceLevel)
    }
    // Non-AEC hard mic gate protects TTS because AVSpeechSynthesizer runs outside VP downlink.
    public var voiceProcessingAECSupported: Bool { false }
    public func setVoiceProcessingEnabled(_ enabled: Bool) { micListener.setVoiceProcessingEnabled(enabled) }
    internal var isVoiceProcessingEnabledForTesting: Bool { micListener.isVoiceProcessingEnabledForTesting() }

    public func speak(_ text: String) { speaker.speak(text, voiceLanguage: ttsVoice) }
    public func stopSpeaking() { speaker.stop() }
    public func setSpeakerCallbacks(onStart: @escaping () -> Void, onFinish: @escaping () -> Void) {
        speaker.setCallbacks(onStart: onStart, onFinish: onFinish)
    }

    public func startHotkeyMonitoring(onRedPen: @escaping () -> Void, onEscape: @escaping () -> Void) {
        hotkeyMonitor.start(redPenSpec: hotkeyRedPen, onRedPen: onRedPen, onEscape: onEscape)
    }
    public func stopHotkeyMonitoring() { hotkeyMonitor.stop() }

    public func performShortcut(_ action: LocalShortcutAction) {
        shortcutQueue.async { [weak self] in
            guard let self = self else { return }
            switch action {
            case .openApp(let name): _ = self.performer.openOrFocusApp(name)
            case .openURL(let s): if let u = URL(string: s) { DispatchQueue.main.async { NSWorkspace.shared.open(u) } }
            case .webSearch(let e, let q):
                if let u = AppMapping.webSearchURL(engine: e, query: q) { DispatchQueue.main.async { NSWorkspace.shared.open(u) } }
            case .volume(let d):
                let s = "set cur to output volume of (get volume settings)\nset nv to cur + (\(d))\nif nv > 100 then set nv to 100\nif nv < 0 then set nv to 0\nset volume output volume nv"
                _ = self.performer.runProcess(path: "/usr/bin/osascript", arguments: ["-e", s])
            case .muteToggle:
                _ = self.performer.runProcess(path: "/usr/bin/osascript", arguments: ["-e", "set volume output muted not (output muted of (get volume settings))"])
            case .mediaKey(let k): self.performer.postMediaKey(k)
            case .hotkey(let ks): self.performer.postHotkey(keys: ks)
            case .scroll(let dy): self.performer.postScroll(dy: dy)
            case .screenshot:
                if let shot = self.captureScreenJPEG(maxWidth: 1920, maxHeight: 1080, strokes: []) {
                    let url = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent("Downloads")
                        .appendingPathComponent("QwenDive_Shot_\(Int(Date().timeIntervalSince1970 * 1000)).jpg")
                    try? shot.jpegData.write(to: url, options: .atomic)
                }
            }
        }
    }
}
