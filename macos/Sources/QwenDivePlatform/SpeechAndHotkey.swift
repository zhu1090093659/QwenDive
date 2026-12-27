import AppKit
import AVFoundation
import CoreGraphics
import Foundation

final class SpeechSpeaker: NSObject, AVSpeechSynthesizerDelegate {
    private let lock = NSLock()
    private var synth: AVSpeechSynthesizer?
    private var onStart: (() -> Void)?
    private var onFinish: (() -> Void)?

    func setCallbacks(onStart: @escaping () -> Void, onFinish: @escaping () -> Void) {
        lock.lock(); self.onStart = onStart; self.onFinish = onFinish; lock.unlock()
    }

    private func preferredVoice(for language: String) -> AVSpeechSynthesisVoice? {
        let target = language.isEmpty ? "zh-CN" : language
        if target.hasPrefix("zh") {
            for id in ["com.apple.eloquence.zh-CN.Flo", "com.apple.eloquence.zh-CN.Shelley"] {
                if let v = AVSpeechSynthesisVoice(identifier: id) { return v }
            }
        }
        if let v = AVSpeechSynthesisVoice.speechVoices().first(where: { $0.language == target && $0.quality.rawValue >= 2 }) { return v }
        return AVSpeechSynthesisVoice(language: target) ?? AVSpeechSynthesisVoice(language: "zh-CN")
    }

    func speak(_ text: String, voiceLanguage: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let s = self.synth ?? { let x = AVSpeechSynthesizer(); x.delegate = self; self.synth = x; return x }()
            let u = AVSpeechUtterance(string: trimmed)
            u.voice = self.preferredVoice(for: voiceLanguage)
            u.rate = 0.54; u.pitchMultiplier = 1.02; u.preUtteranceDelay = 0.02; u.postUtteranceDelay = 0.05; u.volume = 0.95
            s.speak(u)
        }
    }

    func stop() {
        let work = { [weak self] in
            if let s = self?.synth, s.isSpeaking || s.isPaused { _ = s.stopSpeaking(at: .immediate) }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        lock.lock(); let cb = onStart; lock.unlock(); cb?()
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        lock.lock(); let cb = onFinish; lock.unlock(); cb?()
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        lock.lock(); let cb = onFinish; lock.unlock(); cb?()
    }
}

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
        self.onRedPen = onRedPen; self.onEscape = onEscape
        redPenFlags = NSEvent.ModifierFlags(rawValue: UInt(parsed.flags.rawValue))
        if let kc = parsed.keyCode { redPenKeyCode = kc }
        wantsMonitoring = true
        lock.unlock()

        let install = { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let need = self.wantsMonitoring && self.globalMonitor == nil && self.localMonitor == nil
            self.lock.unlock()
            guard need else { return }
            let g = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] in self?.handle($0) }
            let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in self?.handle(ev); return ev }
            self.lock.lock()
            if self.wantsMonitoring { self.globalMonitor = g; self.localMonitor = l }
            else { if let g = g { NSEvent.removeMonitor(g) }; if let l = l { NSEvent.removeMonitor(l) } }
            self.lock.unlock()
        }
        if Thread.isMainThread { install() } else { DispatchQueue.main.async(execute: install) }
    }

    func stop() {
        lock.lock()
        wantsMonitoring = false
        let (g, l) = (globalMonitor, localMonitor)
        globalMonitor = nil; localMonitor = nil
        lock.unlock()
        let rm = { if let g = g { NSEvent.removeMonitor(g) }; if let l = l { NSEvent.removeMonitor(l) } }
        if Thread.isMainThread { rm() } else { DispatchQueue.main.async(execute: rm) }
    }

    private func handle(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        lock.lock()
        let (escCode, rpCode, rpFlags, escCb, rpCb) = (escapeKeyCode, redPenKeyCode, redPenFlags, onEscape, onRedPen)
        lock.unlock()
        if event.keyCode == escCode { escCb?(); return }
        if event.keyCode == rpCode {
            let mods = event.modifierFlags.subtracting([.capsLock, .function, .numericPad, .help]).intersection(.deviceIndependentFlagsMask)
            if mods == rpFlags { rpCb?() }
        }
    }
}
