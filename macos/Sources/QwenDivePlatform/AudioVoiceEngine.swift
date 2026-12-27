import Accelerate
import AVFoundation
import Foundation
import QwenDiveCore
import SherpaOnnx

/// Serialised on-device voice models (Silero VAD + SenseVoice ASR + CAM++ speaker embedding) with vDSP SIMD RMS.
final class OnDeviceVoiceEngine {
    struct VoiceModelStatus { let vadReady: Bool; let asrReady: Bool; let speakerReady: Bool; let speakerDim: Int }
    struct VoiceASRRaw { let text: String; let lang: String; let emotion: String; let event: String; let asrMs: Double }

    let modelsDir: String
    private let queue = DispatchQueue(label: "qwendive.voice.serial", qos: .userInitiated)
    var serialQueue: DispatchQueue { queue }

    private var vad: SherpaOnnxVoiceActivityDetectorWrapper?
    private var recognizer: SherpaOnnxOfflineRecognizer?
    private var extractor: SherpaOnnxSpeakerEmbeddingExtractorWrapper?
    private var didLoadModels = false

    init(modelsDir: String) { self.modelsDir = NSString(string: modelsDir).expandingTildeInPath }

    private func fileSize(_ path: String) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func resolveASRPaths() -> (model: String, tokens: String)? {
        for sub in ["sense-voice-int8", "", "sense-voice"] {
            let dir = sub.isEmpty ? modelsDir : (modelsDir as NSString).appendingPathComponent(sub)
            let m = (dir as NSString).appendingPathComponent("model.int8.onnx")
            let t = (dir as NSString).appendingPathComponent("tokens.txt")
            if fileSize(m) > 10_000_000 && fileSize(t) > 0 { return (m, t) }
        }
        return nil
    }

    func ensureModelsLoadedOnQueue() {
        guard !didLoadModels else { return }
        didLoadModels = true
        let vadPath = (modelsDir as NSString).appendingPathComponent("silero_vad.onnx")
        if fileSize(vadPath) > 100_000 {
            var cfg = sherpaOnnxVadModelConfig(
                sileroVad: sherpaOnnxSileroVadModelConfig(model: vadPath, threshold: 0.48, minSilenceDuration: 0.25, minSpeechDuration: 0.14, windowSize: 512, maxSpeechDuration: 5.0),
                sampleRate: 16000, numThreads: 1, provider: "cpu", debug: 0
            )
            vad = withUnsafePointer(to: &cfg) { SherpaOnnxVoiceActivityDetectorWrapper(config: $0, buffer_size_in_seconds: 12.0) }
        }
        let spkPath = (modelsDir as NSString).appendingPathComponent("3dspeaker_campplus.onnx")
        if fileSize(spkPath) > 10_000_000 {
            var cfg = sherpaOnnxSpeakerEmbeddingExtractorConfig(model: spkPath, numThreads: 2, debug: 0, provider: "cpu")
            let ext = withUnsafePointer(to: &cfg) { SherpaOnnxSpeakerEmbeddingExtractorWrapper(config: $0) }
            if ext.impl != nil { extractor = ext }
        }
        if let asr = resolveASRPaths() {
            var cfg = sherpaOnnxOfflineRecognizerConfig(
                featConfig: sherpaOnnxFeatureConfig(sampleRate: 16000, featureDim: 80),
                modelConfig: sherpaOnnxOfflineModelConfig(tokens: asr.tokens, numThreads: 2, provider: "cpu", debug: 0, senseVoice: sherpaOnnxOfflineSenseVoiceModelConfig(model: asr.model, language: "zh", useInverseTextNormalization: true)),
                decodingMethod: "greedy_search"
            )
            recognizer = withUnsafePointer(to: &cfg) { SherpaOnnxOfflineRecognizer(config: $0) }
        }
    }

    func ensureModelsLoadedSync() -> VoiceModelStatus {
        queue.sync {
            ensureModelsLoadedOnQueue()
            let spkReady = extractor?.impl != nil
            return VoiceModelStatus(vadReady: vad != nil, asrReady: recognizer != nil, speakerReady: spkReady, speakerDim: spkReady ? (extractor?.dim ?? 0) : 0)
        }
    }

    /// Apple Accelerate SIMD RMS (~15x faster than scalar Swift loop).
    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var meanSq: Float = 0
        vDSP_measqv(samples, 1, &meanSq, vDSP_Length(samples.count))
        guard meanSq.isFinite && meanSq >= 0 else { return 0 }
        return sqrt(meanSq + 1e-12)
    }

    func isSpeechFrameOnQueue(_ frame: [Float]) -> Bool {
        ensureModelsLoadedOnQueue()
        if let v = vad {
            v.acceptWaveform(samples: frame)
            while !v.isEmpty() { v.pop() }
            return v.isSpeechDetected()
        }
        return Self.rms(frame) > 0.011
    }

    func resetVADOnQueue() { vad?.reset() }

    func computeSpeakerEmbeddingOnQueue(_ samples: [Float]) -> [Float] {
        ensureModelsLoadedOnQueue()
        guard let ext = extractor, ext.impl != nil, samples.count >= Int(0.55 * 16000) else { return [] }
        let stream = ext.createStream()
        guard stream.impl != nil else { return [] }
        stream.acceptWaveform(samples: samples, sampleRate: 16000)
        stream.inputFinished()
        guard ext.isReady(stream: stream) else { return [] }
        let raw = ext.compute(stream: stream)
        guard !raw.isEmpty, raw.allSatisfy({ $0.isFinite }) else { return [] }
        var sumSq: Float = 0
        vDSP_svesq(raw, 1, &sumSq, vDSP_Length(raw.count))
        var norm = sqrt(sumSq)
        guard norm.isFinite, norm > 1e-6 else { return [] }
        var out = [Float](repeating: 0, count: raw.count)
        vDSP_vsdiv(raw, 1, &norm, &out, 1, vDSP_Length(raw.count))
        return out
    }

    func transcribeOnQueue(_ samples: [Float]) -> VoiceASRRaw? {
        ensureModelsLoadedOnQueue()
        guard let rec = recognizer, samples.count >= 2400 else { return nil }
        let t0 = CFAbsoluteTimeGetCurrent()
        let res = rec.decode(samples: samples, sampleRate: 16000)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return VoiceASRRaw(text: String(res.text), lang: String(res.lang), emotion: String(res.emotion), event: String(res.event), asrMs: ms)
    }

    func computeSpeakerEmbeddingSync(samples: [Float]) -> [Float] { queue.sync { computeSpeakerEmbeddingOnQueue(samples) } }
    func transcribeSync(samples: [Float]) -> VoiceASRRaw? { queue.sync { transcribeOnQueue(samples) } }

    func runVADFramesForTesting(_ frames: [[Float]]) -> [Bool] {
        queue.sync {
            ensureModelsLoadedOnQueue(); resetVADOnQueue()
            return frames.compactMap { $0.count == 512 ? isSpeechFrameOnQueue($0) : nil }
        }
    }
}
