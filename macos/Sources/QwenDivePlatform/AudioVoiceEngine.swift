import AVFoundation
import Foundation
import QwenDiveCore
import SherpaOnnx

// MARK: - Serialised on-device voice models (Silero VAD + SenseVoice ASR + CAM++ speaker embedding)

final class OnDeviceVoiceEngine {
    struct VoiceModelStatus {
        let vadReady: Bool
        let asrReady: Bool
        let speakerReady: Bool
        let speakerDim: Int
    }

    struct VoiceASRRaw {
        let text: String
        let lang: String
        let emotion: String
        let event: String
        let asrMs: Double
    }

    let modelsDir: String
    // Single serial queue for EVERY sherpa object (VAD, ASR, speaker extractor). Never share across queues.
    private let queue = DispatchQueue(label: "qwendive.voice.serial", qos: .userInitiated)

    var serialQueue: DispatchQueue { queue }

    private var vad: SherpaOnnxVoiceActivityDetectorWrapper?
    private var recognizer: SherpaOnnxOfflineRecognizer?
    private var extractor: SherpaOnnxSpeakerEmbeddingExtractorWrapper?
    private var didLoadModels = false

    init(modelsDir: String) {
        let expanded = NSString(string: modelsDir).expandingTildeInPath
        self.modelsDir = expanded
    }

    private func fileSize(_ path: String) -> Int64 {
        guard FileManager.default.fileExists(atPath: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else { return 0 }
        return size
    }

    private func resolveASRPaths() -> (model: String, tokens: String)? {
        let candidates = [
            (modelsDir as NSString).appendingPathComponent("sense-voice-int8"),
            modelsDir,
            (modelsDir as NSString).appendingPathComponent("sense-voice"),
        ]
        for dir in candidates {
            let m = (dir as NSString).appendingPathComponent("model.int8.onnx")
            let t = (dir as NSString).appendingPathComponent("tokens.txt")
            if fileSize(m) > 10_000_000 && fileSize(t) > 0 {
                return (m, t)
            }
        }
        return nil
    }

    private func modelPathsForStatus() -> (vad: String, speaker: String) {
        return ((modelsDir as NSString).appendingPathComponent("silero_vad.onnx"),
                (modelsDir as NSString).appendingPathComponent("3dspeaker_campplus.onnx"))
    }

    // Must only be called on `queue`.
    func ensureModelsLoadedOnQueue() {
        guard !didLoadModels else { return }
        didLoadModels = true

        let paths = modelPathsForStatus()
        if fileSize(paths.vad) > 100_000 {
            let silero = sherpaOnnxSileroVadModelConfig(
                model: paths.vad,
                threshold: 0.48,
                minSilenceDuration: 0.25,
                minSpeechDuration: 0.14,
                windowSize: 512,
                maxSpeechDuration: 5.0
            )
            var vadCfg = sherpaOnnxVadModelConfig(
                sileroVad: silero,
                sampleRate: 16000,
                numThreads: 1,
                provider: "cpu",
                debug: 0
            )
            vad = withUnsafePointer(to: &vadCfg) { ptr in
                SherpaOnnxVoiceActivityDetectorWrapper(config: ptr, buffer_size_in_seconds: 12.0)
            }
            print("[QwenDivePlatform] Silero VAD loaded: \(vad != nil)")
        } else {
            print("[QwenDivePlatform] Silero VAD model missing: \(paths.vad)")
        }

        if fileSize(paths.speaker) > 10_000_000 {
            var spkCfg = sherpaOnnxSpeakerEmbeddingExtractorConfig(
                model: paths.speaker,
                numThreads: 2,
                debug: 0,
                provider: "cpu"
            )
            let ext = withUnsafePointer(to: &spkCfg) { ptr in
                SherpaOnnxSpeakerEmbeddingExtractorWrapper(config: ptr)
            }
            if ext.impl != nil {
                extractor = ext
                print("[QwenDivePlatform] CAM++ speaker extractor loaded, dim=\(ext.dim)")
            } else {
                print("[QwenDivePlatform] CAM++ speaker extractor init returned nil impl")
            }
        } else {
            print("[QwenDivePlatform] CAM++ model missing: \(paths.speaker)")
        }

        if let asrPaths = resolveASRPaths() {
            let sv = sherpaOnnxOfflineSenseVoiceModelConfig(
                model: asrPaths.model,
                language: "zh",
                useInverseTextNormalization: true
            )
            let mCfg = sherpaOnnxOfflineModelConfig(
                tokens: asrPaths.tokens,
                numThreads: 2,
                provider: "cpu",
                debug: 0,
                senseVoice: sv
            )
            var rCfg = sherpaOnnxOfflineRecognizerConfig(
                featConfig: sherpaOnnxFeatureConfig(sampleRate: 16000, featureDim: 80),
                modelConfig: mCfg,
                decodingMethod: "greedy_search"
            )
            recognizer = withUnsafePointer(to: &rCfg) { ptr in
                SherpaOnnxOfflineRecognizer(config: ptr)
            }
            print("[QwenDivePlatform] SenseVoice recognizer loaded: \(recognizer != nil)")
        } else {
            print("[QwenDivePlatform] SenseVoice model/tokens missing under: \(modelsDir)")
        }
    }

    func ensureModelsLoadedSync() -> VoiceModelStatus {
        return queue.sync {
            ensureModelsLoadedOnQueue()
            var spkReady = false
            var spkDim = 0
            if let ext = extractor, ext.impl != nil {
                spkReady = true
                spkDim = ext.dim
            }
            return VoiceModelStatus(
                vadReady: vad != nil,
                asrReady: recognizer != nil,
                speakerReady: spkReady,
                speakerDim: spkDim
            )
        }
    }

    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return sqrt(sum / Float(samples.count) + 1e-12)
    }

    // Must only be called on `queue`. Mirrors client/edge_audio.py LocalSileroVAD.is_speech_frame.
    func isSpeechFrameOnQueue(_ frame: [Float]) -> Bool {
        ensureModelsLoadedOnQueue()
        if let v = vad {
            v.acceptWaveform(samples: frame)
            while !v.isEmpty() {
                v.pop()
            }
            return v.isSpeechDetected()
        }
        return Self.rms(frame) > 0.011
    }

    func resetVADOnQueue() {
        vad?.reset()
    }

    // Must only be called on `queue`. Returns L2-normalised CAM++ embedding (empty on failure).
    func computeSpeakerEmbeddingOnQueue(_ samples: [Float]) -> [Float] {
        ensureModelsLoadedOnQueue()
        guard let ext = extractor, ext.impl != nil, samples.count >= Int(0.55 * 16000) else {
            return []
        }
        let stream = ext.createStream()
        guard stream.impl != nil else { return [] }
        stream.acceptWaveform(samples: samples, sampleRate: 16000)
        stream.inputFinished()
        guard ext.isReady(stream: stream) else { return [] }
        let raw = ext.compute(stream: stream)
        guard !raw.isEmpty, raw.allSatisfy({ $0.isFinite }) else { return [] }
        var sumSq: Float = 0
        for x in raw { sumSq += x * x }
        let norm = sqrt(sumSq)
        guard norm > 1e-6 else { return [] }
        return raw.map { $0 / norm }
    }

    // Must only be called on `queue`. Runs SenseVoice offline decode and measures pure decode ms.
    func transcribeOnQueue(_ samples: [Float]) -> VoiceASRRaw? {
        ensureModelsLoadedOnQueue()
        guard let rec = recognizer, samples.count >= 2400 else { return nil }
        let t0 = CFAbsoluteTimeGetCurrent()
        let res = rec.decode(samples: samples, sampleRate: 16000)
        let asrMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        // Copy strings before `res` deinitializes and frees the C result struct.
        let text = String(res.text)
        let lang = String(res.lang)
        let emotion = String(res.emotion)
        let event = String(res.event)
        return VoiceASRRaw(text: text, lang: lang, emotion: emotion, event: event, asrMs: asrMs)
    }

    // MARK: Synchronous helpers for tests / non-streaming callers (never call on main thread with large models unless test)

    func computeSpeakerEmbeddingSync(samples: [Float]) -> [Float] {
        queue.sync { computeSpeakerEmbeddingOnQueue(samples) }
    }

    func transcribeSync(samples: [Float]) -> VoiceASRRaw? {
        queue.sync { transcribeOnQueue(samples) }
    }

    func runVADFramesForTesting(_ frames: [[Float]]) -> [Bool] {
        queue.sync {
            ensureModelsLoadedOnQueue()
            resetVADOnQueue()
            var out: [Bool] = []
            out.reserveCapacity(frames.count)
            for f in frames where f.count == 512 {
                out.append(isSpeechFrameOnQueue(f))
            }
            return out
        }
    }
}

// MARK: - Microphone capture, 16 kHz resampling and VAD utterance segmentation

final class MicrophoneListener {
    private let voiceEngine: OnDeviceVoiceEngine
    private let stateLock = NSLock()
    private let drainQueue = DispatchQueue(label: "qwendive.audio.drain", qos: .userInitiated)

    private var audioEngine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var pendingSamples: [Float] = []
    private var drainScheduled = false
    private var isListening = false
    private var gateMuted = false
    private var generation: UInt64 = 0
    private var onTranscript: ((EdgeTranscriptInfo) -> Void)?
    private var onPartial: ((String) -> Void)?

    // Frame-level segmentation state, touched ONLY on voiceEngine.serialQueue.
    private var preRoll: [Float] = []
    private var uttSamples: [Float] = []
    private var inUtt = false
    private var speechFrames = 0
    private var silenceSamples = 0
    private var uttRmsPeak: Float = 0
    private var samplesSincePartial = 0
    private var lastPartialEndTime: CFAbsoluteTime = 0

    private final class TapInputBox {
        var supplied = false
    }

    init(voiceEngine: OnDeviceVoiceEngine) {
        self.voiceEngine = voiceEngine
    }

    func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void) {
        stateLock.lock()
        self.onTranscript = onTranscript
        self.onPartial = onPartial
        if isListening {
            stateLock.unlock()
            return
        }
        isListening = true
        generation &+= 1
        let gen = generation
        pendingSamples.removeAll()
        stateLock.unlock()

        // Preload models in background on the serial voice queue; never block caller or main thread.
        voiceEngine.serialQueue.async { [weak self] in
            self?.voiceEngine.ensureModelsLoadedOnQueue()
        }

        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.startAudioEngine(gen: gen)
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self = self else { return }
                if granted {
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.startAudioEngine(gen: gen)
                    }
                } else {
                    self.markNotListeningIfCurrent(gen)
                    print("[QwenDivePlatform] Microphone access denied by user")
                }
            }
        default:
            markNotListeningIfCurrent(gen)
            print("[QwenDivePlatform] Microphone permission unavailable (status=\(status.rawValue))")
        }
    }

    private func markNotListeningIfCurrent(_ gen: UInt64) {
        stateLock.lock()
        if generation == gen {
            isListening = false
            pendingSamples.removeAll()
        }
        stateLock.unlock()
    }

    private func startAudioEngine(gen: UInt64) {
        stateLock.lock()
        guard isListening, generation == gen, audioEngine == nil else {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        var hwFormat = inputNode.inputFormat(forBus: 0)
        if hwFormat.sampleRate <= 0 || hwFormat.channelCount == 0 {
            hwFormat = inputNode.outputFormat(forBus: 0)
        }
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            print("[QwenDivePlatform] Unable to configure audio input format")
            markNotListeningIfCurrent(gen)
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer, converter: conv, targetFormat: targetFormat, hwSampleRate: hwFormat.sampleRate, gen: gen)
        }

        stateLock.lock()
        guard isListening, generation == gen else {
            stateLock.unlock()
            inputNode.removeTap(onBus: 0)
            return
        }
        audioEngine = engine
        converter = conv
        stateLock.unlock()

        engine.prepare()
        do {
            try engine.start()
            print("[QwenDivePlatform] Microphone capture started (hw=\(hwFormat.sampleRate)Hz -> 16kHz)")
        } catch {
            print("[QwenDivePlatform] Audio engine start failed: \(error.localizedDescription)")
            inputNode.removeTap(onBus: 0)
            engine.stop()
            stateLock.lock()
            if self.audioEngine === engine {
                self.audioEngine = nil
                self.converter = nil
            }
            stateLock.unlock()
            markNotListeningIfCurrent(gen)
        }
    }

    // Audio render callback: ONLY resample and append samples (no neural network calls here).
    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, targetFormat: AVAudioFormat, hwSampleRate: Double, gen: UInt64) {
        guard buffer.frameLength > 0 else { return }
        stateLock.lock()
        let active = isListening && !gateMuted && generation == gen
        stateLock.unlock()
        guard active else { return }

        let estFrames = Int(ceil(Double(buffer.frameLength) * 16000.0 / hwSampleRate)) + 256
        let capacity = AVAudioFrameCount(max(64, estFrames))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        let box = TapInputBox()
        var convErr: NSError?
        _ = converter.convert(to: outBuf, error: &convErr) { (_: AVAudioPacketCount, outStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? in
            if box.supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.supplied = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard outBuf.frameLength > 0, let channelData = outBuf.floatChannelData else { return }
        let count = Int(outBuf.frameLength)
        let samples = Array(UnsafeBufferPointer(start: channelData[0], count: count))

        stateLock.lock()
        guard isListening && !gateMuted && generation == gen else {
            stateLock.unlock()
            return
        }
        pendingSamples.append(contentsOf: samples)
        // Bound backlog to 5 seconds to protect memory in pathological stalls.
        if pendingSamples.count > 16000 * 5 {
            pendingSamples.removeFirst(pendingSamples.count - 16000 * 5)
        }
        if !drainScheduled {
            drainScheduled = true
            drainQueue.async { [weak self] in self?.drainPendingSamples() }
        }
        stateLock.unlock()
    }

    private func drainPendingSamples() {
        while true {
            stateLock.lock()
            guard isListening, !gateMuted else {
                pendingSamples.removeAll()
                drainScheduled = false
                stateLock.unlock()
                return
            }
            let wholeFrames = (pendingSamples.count / 512) * 512
            if wholeFrames == 0 {
                drainScheduled = false
                stateLock.unlock()
                return
            }
            let batch = Array(pendingSamples.prefix(wholeFrames))
            pendingSamples.removeFirst(wholeFrames)
            let gen = generation
            stateLock.unlock()

            var index = 0
            while index + 512 <= batch.count {
                let frame = Array(batch[index..<(index + 512)])
                index += 512
                voiceEngine.serialQueue.async { [weak self] in
                    self?.processFrameOnQueue(frame, gen: gen)
                }
            }
        }
    }

    // Runs on voiceEngine.serialQueue so VAD, partial ASR, final ASR and CAM++ never overlap.
    private func processFrameOnQueue(_ frame: [Float], gen: UInt64) {
        stateLock.lock()
        guard isListening, generation == gen else {
            stateLock.unlock()
            return
        }
        if gateMuted {
            stateLock.unlock()
            resetSegmentationStateOnQueue()
            return
        }
        let transcriptCb = onTranscript
        let partialCb = onPartial
        stateLock.unlock()

        let rms = OnDeviceVoiceEngine.rms(frame)
        // Feed every 512-sample frame to Silero so its RNN state never starves.
        let vadSpeech = voiceEngine.isSpeechFrameOnQueue(frame)
        let isSp = (vadSpeech && rms > 0.007) || (rms > 0.022)

        if isSp || (inUtt && rms > 0.012) {
            if !inUtt {
                inUtt = true
                speechFrames = 0
                uttRmsPeak = rms
                uttSamples = preRoll
                preRoll.removeAll(keepingCapacity: true)
                silenceSamples = 0
                samplesSincePartial = 0
            }
            if rms > uttRmsPeak { uttRmsPeak = rms }
            speechFrames += 1
            silenceSamples = 0
            uttSamples.append(contentsOf: frame)
            samplesSincePartial += frame.count

            // Partial preview: >= 12 speech frames and >= 0.35s since last partial window.
            let now = CFAbsoluteTimeGetCurrent()
            if speechFrames >= 12, samplesSincePartial >= Int(0.35 * 16000), (now - lastPartialEndTime) >= 0.6 {
                samplesSincePartial = 0
                let start = max(0, uttSamples.count - 16000 * 4)
                let clip = Array(uttSamples[start...])
                if clip.count >= 2400, let raw = voiceEngine.transcribeOnQueue(clip) {
                    let info = TextProcessing.processSenseVoice(
                        rawText: raw.text,
                        langField: raw.lang,
                        emotionField: raw.emotion,
                        eventField: raw.event,
                        asrMs: raw.asrMs,
                        rmsPeak: Double(uttRmsPeak),
                        embedding: []
                    )
                    if !info.text.isEmpty, !info.isNonSpeechEvent {
                        partialCb?(info.text)
                    }
                }
                lastPartialEndTime = CFAbsoluteTimeGetCurrent()
            }
        } else if inUtt {
            silenceSamples += frame.count
            uttSamples.append(contentsOf: frame)
            // 0.28s silence cut (~9 frames of 512 samples at 16 kHz).
            if silenceSamples >= Int(0.28 * 16000) {
                let done = uttSamples
                let peak = uttRmsPeak
                let sf = speechFrames
                inUtt = false
                uttSamples = []
                speechFrames = 0
                silenceSamples = 0
                uttRmsPeak = 0
                samplesSincePartial = 0
                preRoll = frame

                if sf >= 4 && done.count >= 2400 {
                    // Extract CAM++ first then SenseVoice, all serialised on this queue.
                    let emb = voiceEngine.computeSpeakerEmbeddingOnQueue(done)
                    if let raw = voiceEngine.transcribeOnQueue(done) {
                        let info = TextProcessing.processSenseVoice(
                            rawText: raw.text,
                            langField: raw.lang,
                            emotionField: raw.emotion,
                            eventField: raw.event,
                            asrMs: raw.asrMs,
                            rmsPeak: Double(peak),
                            embedding: emb
                        )
                        transcriptCb?(info)
                    }
                }
            }
        } else {
            // Pre-roll ring buffer of 8 * 512 samples (0.256 s), matching Python deque(maxlen=8).
            preRoll.append(contentsOf: frame)
            if preRoll.count > 8 * 512 {
                preRoll.removeFirst(preRoll.count - 8 * 512)
            }
        }
    }

    private func resetSegmentationStateOnQueue() {
        voiceEngine.resetVADOnQueue()
        preRoll.removeAll()
        uttSamples.removeAll()
        inUtt = false
        speechFrames = 0
        silenceSamples = 0
        uttRmsPeak = 0
        samplesSincePartial = 0
        lastPartialEndTime = 0
    }

    func stopListening() {
        stateLock.lock()
        isListening = false
        generation &+= 1
        pendingSamples.removeAll()
        onTranscript = nil
        onPartial = nil
        let engine = audioEngine
        audioEngine = nil
        converter = nil
        stateLock.unlock()

        if let e = engine {
            e.inputNode.removeTap(onBus: 0)
            e.stop()
        }
        voiceEngine.serialQueue.async { [weak self] in
            self?.resetSegmentationStateOnQueue()
        }
    }

    func setMicrophoneGateMuted(_ muted: Bool) {
        stateLock.lock()
        let changed = gateMuted != muted
        gateMuted = muted
        pendingSamples.removeAll()
        stateLock.unlock()
        if changed {
            // Clear VAD and buffered speech on both mute and unmute so TTS audio never leaks into next utterance.
            voiceEngine.serialQueue.async { [weak self] in
                self?.resetSegmentationStateOnQueue()
            }
        }
    }
}