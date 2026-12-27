import AppKit
import Foundation

// Short synthesized feedback cues (0.07-0.13s, strictly below VAD min-speech duration; defaults OFF).
final class FeedbackSoundPlayer {
    enum Cue: String { case wake, error, stop }

    static let shared = FeedbackSoundPlayer()
    private static let defaultsKey = "qwendive.feedbackSoundsEnabled"
    private let lock = NSLock()
    private var cache: [Cue: NSSound] = [:]
    private var lastPlayDate: [Cue: Date] = [:]
    private var enabledStorage: Bool

    var isEnabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return enabledStorage }
        set {
            lock.lock(); enabledStorage = newValue; lock.unlock()
            UserDefaults.standard.set(newValue, forKey: Self.defaultsKey)
        }
    }

    private init() { enabledStorage = UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? false }

    func play(_ cue: Cue, force: Bool = false) {
        let work = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let now = Date()
            if (!force && !self.enabledStorage) || (!force && (self.lastPlayDate[cue].map { now.timeIntervalSince($0) < 0.35 } ?? false)) {
                self.lock.unlock(); return
            }
            self.lastPlayDate[cue] = now
            let sound = self.cache[cue] ?? { let s = self.buildSound(for: cue); if let s { self.cache[cue] = s }; return s }()
            self.lock.unlock()
            guard let s = sound else { return }
            if s.isPlaying { s.stop() }
            s.play()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private func buildSound(for cue: Cue) -> NSSound? {
        let (notes, totalSec): ([(Double, Double, Double, Double)], Double) = {
            switch cue {
            case .wake: return ([(587.33, 0, 0.085, 1.0), (880.0, 0.042, 0.083, 0.85)], 0.125)
            case .error: return ([(329.63, 0, 0.080, 1.0), (261.63, 0.045, 0.085, 0.9)], 0.130)
            case .stop: return ([(440.0, 0, 0.062, 1.0), (329.63, 0, 0.050, 0.55)], 0.070)
            }
        }()
        let sr = 44100, frames = Int(totalSec * Double(sr))
        var samples = [Float](repeating: 0, count: frames)
        for (freq, start, dur, weight) in notes {
            let s0 = Int(start * Double(sr)), s1 = min(frames, Int((start + dur) * Double(sr)))
            guard s1 > s0 else { continue }
            for i in s0..<s1 {
                let u = Double(i - s0) / Double(sr), t = Double(i - s0) / Double(s1 - s0)
                let env = min(1.0, u / 0.006) * min(1.0, (1.0 - t) / 0.22) * exp(-u * 24.0)
                let wave = (sin(2 * .pi * freq * u) + 0.20 * sin(4 * .pi * freq * u)) / 1.2
                samples[i] += Float(wave * env * weight)
            }
        }
        var data = Data(); data.reserveCapacity(44 + frames * 2)
        func put<T: FixedWidthInteger>(_ v: T) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8); put(UInt32(36 + frames * 2))
        data.append(contentsOf: "WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(sr)); put(UInt32(sr * 2)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: "data".utf8); put(UInt32(frames * 2))
        for s in samples { put(Int16(max(-0.95, min(0.95, Double(s))) * Double(Int16.max) * 0.9)) }
        guard let sound = NSSound(data: data) else { return nil }
        sound.volume = 0.28
        return sound
    }
}
