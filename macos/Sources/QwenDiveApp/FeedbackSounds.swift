import AppKit
import Foundation

// Short, soft synthesized feedback cues (0.07-0.13s, strictly below VAD 0.14s min-speech duration).
// Independent NSSound playback: never triggers AVSpeech delegate callbacks or changes session state.
final class FeedbackSoundPlayer {
    enum Cue: String {
        case wake
        case error
        case stop
    }

    static let shared = FeedbackSoundPlayer()
    private static let defaultsKey = "qwendive.feedbackSoundsEnabled"
    private let lock = NSLock()
    private var cache: [Cue: NSSound] = [:]
    private var lastPlayDate: [Cue: Date] = [:]
    private var enabledStorage: Bool

    var isEnabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return enabledStorage }
        set {
            lock.lock()
            enabledStorage = newValue
            lock.unlock()
            UserDefaults.standard.set(newValue, forKey: Self.defaultsKey)
        }
    }

    private init() {
        self.enabledStorage = UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? false
    }

    func play(_ cue: Cue, force: Bool = false) {
        let work = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if !force && !self.enabledStorage {
                self.lock.unlock()
                return
            }
            let now = Date()
            if !force, let last = self.lastPlayDate[cue], now.timeIntervalSince(last) < 0.35 {
                self.lock.unlock()
                return
            }
            self.lastPlayDate[cue] = now
            let sound: NSSound?
            if let cached = self.cache[cue] {
                sound = cached
            } else {
                let built = self.buildSound(for: cue)
                if let built { self.cache[cue] = built }
                sound = built
            }
            self.lock.unlock()
            guard let s = sound else { return }
            if s.isPlaying { s.stop() }
            s.play()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private func buildSound(for cue: Cue) -> NSSound? {
        // (freqHz, startSec, durSec, ampWeight)
        let notes: [(Double, Double, Double, Double)]
        let totalSec: Double
        switch cue {
        case .wake:
            notes = [(587.33, 0.0, 0.085, 1.0), (880.0, 0.042, 0.083, 0.85)]
            totalSec = 0.125
        case .error:
            notes = [(329.63, 0.0, 0.080, 1.0), (261.63, 0.045, 0.085, 0.9)]
            totalSec = 0.130
        case .stop:
            notes = [(440.0, 0.0, 0.062, 1.0), (329.63, 0.0, 0.050, 0.55)]
            totalSec = 0.070
        }
        let sampleRate = 44100
        let frameCount = Int(totalSec * Double(sampleRate))
        var samples = [Float](repeating: 0, count: frameCount)
        let twoPi = 2.0 * Double.pi
        for (freq, start, dur, weight) in notes {
            let s0 = Int(start * Double(sampleRate))
            let s1 = min(frameCount, Int((start + dur) * Double(sampleRate)))
            guard s1 > s0 else { continue }
            for i in s0..<s1 {
                let u = Double(i - s0) / Double(sampleRate)
                let localT = Double(i - s0) / Double(s1 - s0)
                // 6ms smooth attack + exponential decay + cosine fade to exact zero at note tail (click-free).
                let attack = min(1.0, u / 0.006)
                let tailFade = min(1.0, (1.0 - localT) / 0.22)
                let env = attack * tailFade * exp(-u * 24.0)
                let wave = (sin(twoPi * freq * u) + 0.20 * sin(twoPi * freq * 2.0 * u)) / 1.2
                samples[i] += Float(wave * env * weight)
            }
        }
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        Self.appendUInt32(&data, UInt32(36 + frameCount * 2))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        Self.appendUInt32(&data, 16)
        Self.appendUInt16(&data, 1)
        Self.appendUInt16(&data, 1)
        Self.appendUInt32(&data, UInt32(sampleRate))
        Self.appendUInt32(&data, UInt32(sampleRate * 2))
        Self.appendUInt16(&data, 2)
        Self.appendUInt16(&data, 16)
        data.append(contentsOf: Array("data".utf8))
        Self.appendUInt32(&data, UInt32(frameCount * 2))
        for s in samples {
            let clamped = max(-0.95, min(0.95, Double(s)))
            let v = Int16(clamped * Double(Int16.max) * 0.9)
            Self.appendInt16(&data, v)
        }
        guard let sound = NSSound(data: data) else { return nil }
        sound.volume = 0.28
        return sound
    }

    private static func appendUInt32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        d.append(Data(bytes: &le, count: 4))
    }
    private static func appendUInt16(_ d: inout Data, _ v: UInt16) {
        var le = v.littleEndian
        d.append(Data(bytes: &le, count: 2))
    }
    private static func appendInt16(_ d: inout Data, _ v: Int16) {
        var le = v.littleEndian
        d.append(Data(bytes: &le, count: 2))
    }
}
