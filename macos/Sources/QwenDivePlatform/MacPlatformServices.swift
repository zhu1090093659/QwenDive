import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import QwenDiveCore

public final class MacPlatformServices: PlatformServices {
    public var hotkeyRedPen: String = "option+d"

    private let modelsDir: String
    private let ttsVoice: String
    private let voiceEngine: OnDeviceVoiceEngine
    private let micListener: StreamingDuplexListener
    private let speaker = SpeechSpeaker()
    private let hotkeyMonitor = HotkeyMonitor()
    private let performer = PhysicalActionPerformer()
    private let shortcutQueue = DispatchQueue(label: "qwendive.platform.shortcut", qos: .userInitiated)

    public init(modelsDir: String? = nil, ttsVoice: String = "zh-CN") {
        let rawDir: String
        if let m = modelsDir, !m.isEmpty {
            rawDir = m
        } else {
            rawDir = AppConfig.defaultModelsDir()
        }
        let expanded = NSString(string: rawDir).expandingTildeInPath
        self.modelsDir = expanded
        self.ttsVoice = ttsVoice
        self.voiceEngine = OnDeviceVoiceEngine(modelsDir: expanded)
        self.micListener = StreamingDuplexListener(voiceEngine: voiceEngine, modelsDir: expanded)
        // Models load lazily on voiceEngine.serialQueue at first startListening or voiceprint request.
    }

    // MARK: Permissions

    public func permissionStatuses() -> [PermissionKind: Bool] {
        return [
            .accessibility: AXIsProcessTrusted(),
            .screenRecording: CGPreflightScreenCaptureAccess(),
            .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            .inputMonitoring: CGPreflightListenEventAccess(),
        ]
    }

    public func requestPermission(_ kind: PermissionKind, completion: @escaping (Bool) -> Void) {
        switch kind {
        case .accessibility:
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue()
            let opts: CFDictionary = [promptKey: true] as CFDictionary
            let trusted = AXIsProcessTrustedWithOptions(opts)
            DispatchQueue.main.async { completion(trusted) }
        case .screenRecording:
            let granted = CGRequestScreenCaptureAccess()
            DispatchQueue.main.async { completion(granted) }
        case .microphone:
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            if status == .authorized {
                DispatchQueue.main.async { completion(true) }
            } else {
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    DispatchQueue.main.async { completion(granted) }
                }
            }
        case .inputMonitoring:
            let granted = CGRequestListenEventAccess()
            DispatchQueue.main.async { completion(granted) }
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
        let openWork = { () -> Void in _ = NSWorkspace.shared.open(url) }
        if Thread.isMainThread { openWork() } else { DispatchQueue.main.async(execute: openWork) }
    }

    // MARK: Screen and window context

    public func captureWindowContext(includeUIA: Bool) -> WinContext {
        WindowContextCollector.captureWindowContext(includeUIA: includeUIA)
    }

    public func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult? {
        ScreenCaptureHelper.captureScreenJPEG(maxWidth: maxWidth, maxHeight: maxHeight, strokes: strokes)
    }

    public func isCursorInFailsafeCorner() -> Bool {
        performer.isCursorInFailsafeCorner()
    }

    // MARK: Physical actions

    public func executeAction(_ action: ExecAction, abortFlag: () -> Bool) throws -> String {
        return try performer.execute(action, abortFlag: abortFlag)
    }

    // MARK: Microphone, VAD, ASR and voiceprint

    public func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void) {
        micListener.startListening(onTranscript: onTranscript, onPartial: onPartial)
    }

    public func stopListening() {
        micListener.stopListening()
    }

    public func setMicrophoneGateMuted(_ muted: Bool) {
        micListener.setMicrophoneGateMuted(muted)
    }

    public func setRealtimeHooks(onPartialText: @escaping (String) -> Void, onVoiceLevel: @escaping (Float) -> Void) {
        micListener.setRealtimeHooks(onPartialText: onPartialText, onVoiceLevel: onVoiceLevel)
    }

    // VoiceProcessingIO requires the speaker playback to run through the same voice-processing unit's
    // downlink reference. Our TTS plays via standalone AVSpeechSynthesizer (outside VP downlink), which
    // causes Apple's VoiceProcessor to fault every 10ms (downlink DSP I/O fault 560541551, invalid sample
    // time) and starve the microphone uplink completely. Disable VP on Mac and use the non-AEC hard mic gate.
    public var voiceProcessingAECSupported: Bool { false }

    public func setVoiceProcessingEnabled(_ enabled: Bool) {
        micListener.setVoiceProcessingEnabled(enabled)
    }

    internal var isVoiceProcessingEnabledForTesting: Bool {
        return micListener.isVoiceProcessingEnabledForTesting()
    }

    // MARK: TTS

    public func speak(_ text: String) {
        speaker.speak(text, voiceLanguage: ttsVoice)
    }

    public func stopSpeaking() {
        speaker.stop()
    }

    public func setSpeakerCallbacks(onStart: @escaping () -> Void, onFinish: @escaping () -> Void) {
        speaker.setCallbacks(onStart: onStart, onFinish: onFinish)
    }

    // MARK: Hotkey monitoring

    public func startHotkeyMonitoring(onRedPen: @escaping () -> Void, onEscape: @escaping () -> Void) {
        hotkeyMonitor.start(redPenSpec: hotkeyRedPen, onRedPen: onRedPen, onEscape: onEscape)
    }

    public func stopHotkeyMonitoring() {
        hotkeyMonitor.stop()
    }

    // MARK: Local shortcuts (all executed off main thread on shortcutQueue)

    public func performShortcut(_ action: LocalShortcutAction) {
        shortcutQueue.async { [weak self] in
            guard let self = self else { return }
            switch action {
            case .openApp(let name):
                _ = self.performer.openOrFocusApp(name)

            case .openURL(let urlString):
                if let url = URL(string: urlString) {
                    self.openURLInDefaultBrowser(url)
                }

            case .webSearch(let engine, let query):
                if let url = AppMapping.webSearchURL(engine: engine, query: query) {
                    self.openURLInDefaultBrowser(url)
                }

            case .volume(let delta):
                // Clamp output volume to 0...100 atomically inside AppleScript.
                let script = "set cur to output volume of (get volume settings)"
                    + "\nset nv to cur + (\(delta))"
                    + "\nif nv > 100 then set nv to 100"
                    + "\nif nv < 0 then set nv to 0"
                    + "\nset volume output volume nv"
                _ = self.performer.runProcess(path: "/usr/bin/osascript", arguments: ["-e", script])

            case .muteToggle:
                let script = "set volume output muted not (output muted of (get volume settings))"
                _ = self.performer.runProcess(path: "/usr/bin/osascript", arguments: ["-e", script])

            case .mediaKey(let key):
                self.performer.postMediaKey(key)

            case .hotkey(let keys):
                self.performer.postHotkey(keys: keys)

            case .scroll(let dy):
                self.performer.postScroll(dy: dy)

            case .screenshot:
                // Store screenshots in ~/Downloads per workspace policy (never on Desktop).
                if let shot = self.captureScreenJPEG(maxWidth: 1920, maxHeight: 1080, strokes: []) {
                    let downloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
                    let name = "QwenDive_Shot_\(Int(Date().timeIntervalSince1970 * 1000)).jpg"
                    let url = downloads.appendingPathComponent(name)
                    do {
                        try shot.jpegData.write(to: url, options: .atomic)
                    } catch {
                        print("[QwenDivePlatform] Shortcut screenshot save failed: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func openURLInDefaultBrowser(_ url: URL) {
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }
    }
}