import AppKit
import AVFoundation
import CoreGraphics
import Foundation

// MARK: - AVSpeechSynthesizer wrapper

final class SpeechSpeaker: NSObject, AVSpeechSynthesizerDelegate {
    private let lock = NSLock()
    private var synth: AVSpeechSynthesizer?
    private var onStart: (() -> Void)?
    private var onFinish: (() -> Void)?

    // Must be called on main thread.
    private func synthOnMain() -> AVSpeechSynthesizer {
        if let s = synth { return s }
        let s = AVSpeechSynthesizer()
        s.delegate = self
        synth = s
        return s
    }

    func setCallbacks(onStart: @escaping () -> Void, onFinish: @escaping () -> Void) {
        lock.lock()
        self.onStart = onStart
        self.onFinish = onFinish
        lock.unlock()
    }

    // Prefer Eloquence neural-prosody voices (Flo / Shelley) directly available to third-party apps:
    // verified on-device to render/play cleanly with natural pacing, unlike legacy compact Tingting.
    // (Siri voices are hidden/blocked by macOS entitlement checks for 3rd-party binaries.)
    private func preferredVoice(for language: String) -> AVSpeechSynthesisVoice? {
        let target = language.isEmpty ? "zh-CN" : language
        if target.hasPrefix("zh") {
            for id in ["com.apple.eloquence.zh-CN.Flo", "com.apple.eloquence.zh-CN.Shelley"] {
                if let v = AVSpeechSynthesisVoice(identifier: id) { return v }
            }
        }
        let installed = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == target }
        if let natural = installed.filter({ $0.quality.rawValue >= 2 }).first { return natural }
        return AVSpeechSynthesisVoice(language: target) ?? AVSpeechSynthesisVoice(language: "zh-CN")
    }

    func speak(_ text: String, voiceLanguage: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let s = self.synthOnMain()
            let utterance = AVSpeechUtterance(string: trimmed)
            utterance.voice = self.preferredVoice(for: voiceLanguage)
            // Slightly brisker and cleaner than default 0.5; avoids dragging robotic pacing.
            utterance.rate = 0.54
            utterance.pitchMultiplier = 1.02
            utterance.preUtteranceDelay = 0.02
            utterance.postUtteranceDelay = 0.05
            utterance.volume = 0.95
            s.speak(utterance)
        }
    }

    func stop() {
        let work = { [weak self] in
            guard let self = self, let s = self.synth else { return }
            if s.isSpeaking || s.isPaused {
                _ = s.stopSpeaking(at: .immediate)
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        lock.lock()
        let cb = onStart
        lock.unlock()
        cb?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        lock.lock()
        let cb = onFinish
        lock.unlock()
        cb?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        lock.lock()
        let cb = onFinish
        lock.unlock()
        cb?()
    }
}

// MARK: - Global and local key monitors for red-pen hotkey and Escape

final class HotkeyMonitor {
    private let lock = NSLock()
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var wantsMonitoring = false
    private var redPenFlags: NSEvent.ModifierFlags = []
    private var redPenKeyCode: CGKeyCode = MacKeyMap.keyCode(for: "d") ?? 2
    private var escapeKeyCode: CGKeyCode = MacKeyMap.keyCode(for: "esc") ?? 53
    private var onRedPen: (() -> Void)?
    private var onEscape: (() -> Void)?

    func start(redPenSpec: String, onRedPen: @escaping () -> Void, onEscape: @escaping () -> Void) {
        let parsed = MacKeyMap.parseHotkeySpec(redPenSpec)
        lock.lock()
        self.onRedPen = onRedPen
        self.onEscape = onEscape
        redPenFlags = NSEvent.ModifierFlags(rawValue: UInt(parsed.flags.rawValue))
        if let kc = parsed.keyCode { redPenKeyCode = kc }
        wantsMonitoring = true
        lock.unlock()

        let install = { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let shouldInstall = self.wantsMonitoring && self.globalMonitor == nil && self.localMonitor == nil
            self.lock.unlock()
            guard shouldInstall else { return }

            let g = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handle(event)
            }
            let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handle(event)
                return event
            }
            self.lock.lock()
            if self.wantsMonitoring {
                self.globalMonitor = g
                self.localMonitor = l
            } else {
                if let g = g { NSEvent.removeMonitor(g) }
                if let l = l { NSEvent.removeMonitor(l) }
            }
            self.lock.unlock()
        }

        if Thread.isMainThread { install() } else { DispatchQueue.main.async(execute: install) }
    }

    func stop() {
        lock.lock()
        wantsMonitoring = false
        let g = globalMonitor
        let l = localMonitor
        globalMonitor = nil
        localMonitor = nil
        lock.unlock()

        let remove = {
            if let g = g { NSEvent.removeMonitor(g) }
            if let l = l { NSEvent.removeMonitor(l) }
        }
        if Thread.isMainThread { remove() } else { DispatchQueue.main.async(execute: remove) }
    }

    private func handle(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        lock.lock()
        let escCode = escapeKeyCode
        let rpCode = redPenKeyCode
        let rpFlags = redPenFlags
        let escCb = onEscape
        let rpCb = onRedPen
        lock.unlock()

        let keyCode = event.keyCode
        if keyCode == escCode {
            escCb?()
            return
        }
        if keyCode == rpCode {
            // Ignore CapsLock / Fn / numeric pad flags, and require exact modifier match to avoid stealing combos.
            let mods = event.modifierFlags
                .subtracting([.capsLock, .function, .numericPad, .help])
                .intersection(.deviceIndependentFlagsMask)
            if mods == rpFlags {
                rpCb?()
            }
        }
    }
}