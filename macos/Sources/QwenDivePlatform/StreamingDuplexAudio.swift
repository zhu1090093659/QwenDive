import AVFoundation
import Foundation
import QwenDiveCore
import SherpaOnnx

// MARK: - Streaming online ASR (sherpa-onnx streaming zipformer bilingual zh-en, int8)

/// Wraps `SherpaOnnxRecognizer` for streaming partial transcription.
/// Threading contract: all methods must be called on ONE serial queue (in production `voiceEngine.serialQueue`),
/// never concurrently with other recognizer calls, so sherpa models never run in parallel on CPU.
final class StreamingOnlineASR {
    static let defaultModelFolder = "sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20"
    static let encoderFile = "encoder-epoch-99-avg-1.int8.onnx"
    static let decoderFile = "decoder-epoch-99-avg-1.int8.onnx"
    static let joinerFile = "joiner-epoch-99-avg-1.int8.onnx"
    static let tokensFile = "tokens.txt"

    private let modelsDir: String
    private let numThreads: Int
    private var recognizer: SherpaOnnxRecognizer?
    private var didAttemptLoad = false
    // After `reset()`, sherpa's transducer `Reset` keeps `context_size` trailing tokens in the result,
    // so `getResult().text` is non-empty until a fresh decode runs. Suppress text until new decode.
    private var hasFreshResult = false

    init(modelsDir: String, numThreads: Int = 2) {
        self.modelsDir = NSString(string: modelsDir).expandingTildeInPath
        self.numThreads = max(1, numThreads)
    }

    static func modelDirectory(modelsDir: String) -> String {
        let expanded = NSString(string: modelsDir).expandingTildeInPath
        return (expanded as NSString).appendingPathComponent(defaultModelFolder)
    }

    private func resolveModelPaths() -> (encoder: String, decoder: String, joiner: String, tokens: String)? {
        let fm = FileManager.default
        let candidates = [
            StreamingOnlineASR.modelDirectory(modelsDir: modelsDir),
            modelsDir,
        ]
        for dir in candidates {
            let enc = (dir as NSString).appendingPathComponent(StreamingOnlineASR.encoderFile)
            let dec = (dir as NSString).appendingPathComponent(StreamingOnlineASR.decoderFile)
            let joi = (dir as NSString).appendingPathComponent(StreamingOnlineASR.joinerFile)
            let tok = (dir as NSString).appendingPathComponent(StreamingOnlineASR.tokensFile)
            let paths = [enc, dec, joi, tok]
            let allExist = paths.allSatisfy { p -> Bool in
                guard fm.fileExists(atPath: p),
                      let attrs = try? fm.attributesOfItem(atPath: p),
                      let size = (attrs[.size] as? NSNumber)?.int64Value else { return false }
                return size > 0
            }
            if allExist {
                return (enc, dec, joi, tok)
            }
        }
        return nil
    }

    func modelsPresent() -> Bool {
        return resolveModelPaths() != nil
    }

    @discardableResult
    func ensureLoadedOnQueue() -> Bool {
        if recognizer != nil { return true }
        if didAttemptLoad { return false }
        didAttemptLoad = true
        guard let paths = resolveModelPaths() else {
            print("[QwenDivePlatform] Streaming zipformer model missing under: \(modelsDir)")
            return false
        }
        let transducer = sherpaOnnxOnlineTransducerModelConfig(
            encoder: paths.encoder,
            decoder: paths.decoder,
            joiner: paths.joiner
        )
        let modelConfig = sherpaOnnxOnlineModelConfig(
            tokens: paths.tokens,
            transducer: transducer,
            numThreads: numThreads,
            provider: "cpu",
            debug: 0
        )
        var config = sherpaOnnxOnlineRecognizerConfig(
            featConfig: sherpaOnnxFeatureConfig(sampleRate: 16000, featureDim: 80),
            modelConfig: modelConfig,
            enableEndpoint: true,
            rule1MinTrailingSilence: 2.4,
            rule2MinTrailingSilence: 1.2,
            rule3MinUtteranceLength: 30,
            decodingMethod: "greedy_search",
            maxActivePaths: 4
        )
        let rec = withUnsafePointer(to: &config) { ptr in
            SherpaOnnxRecognizer(config: ptr)
        }
        recognizer = rec
        hasFreshResult = false
        print("[QwenDivePlatform] Streaming zipformer recognizer loaded from \(paths.encoder)")
        return true
    }

    static func cleanText(_ raw: String) -> String {
        return raw
            .replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Feed 16 kHz mono Float32 samples and decode ready chunks. Resets stream on endpoint.
    /// Returns the latest trimmed partial text (empty right after reset until a fresh decode).
    func acceptAndDecodeOnQueue(_ samples: [Float]) -> (text: String, isEndpoint: Bool) {
        guard !samples.isEmpty, ensureLoadedOnQueue(), let rec = recognizer else {
            return ("", false)
        }
        rec.acceptWaveform(samples: samples, sampleRate: 16000)
        var decoded = false
        while rec.isReady() {
            rec.decode()
            decoded = true
        }
        if decoded { hasFreshResult = true }
        var text = ""
        if hasFreshResult {
            let result = rec.getResult()
            text = StreamingOnlineASR.cleanText(result.text)
        }
        let endpoint = rec.isEndpoint()
        if endpoint {
            rec.reset()
            hasFreshResult = false
        }
        return (text, endpoint)
    }

    /// Reset decoder state for the next phrase without blocking new `acceptWaveform` calls.
    func resetStreamOnQueue() {
        recognizer?.reset()
        hasFreshResult = false
    }

    /// Terminal tail flush for file-based / test decoding (calls `inputFinished()`).
    /// Do NOT feed more audio to this instance afterwards; `inputFinished` latches the feature extractor.
    func flushFinalOnQueue() -> String {
        guard ensureLoadedOnQueue(), let rec = recognizer else { return "" }
        let tailPadding = [Float](repeating: 0, count: 4800) // 0.3s right-context padding
        rec.acceptWaveform(samples: tailPadding, sampleRate: 16000)
        rec.inputFinished()
        while rec.isReady() {
            rec.decode()
            hasFreshResult = true
        }
        let result = rec.getResult()
        let text = StreamingOnlineASR.cleanText(result.text)
        hasFreshResult = false
        return text
    }
}

// MARK: - Partial throttle and streaming partial session controller

/// Throttles live partial callbacks (~120 ms interval, non-empty and changed text only).
struct PartialThrottle {
    var interval: CFAbsoluteTime = 0.12
    private var lastText: String = ""
    private var lastEmitTime: CFAbsoluteTime = 0

    mutating func shouldEmit(text: String, now: CFAbsoluteTime, force: Bool = false) -> Bool {
        guard !text.isEmpty else { return false }
        if !force {
            guard text != lastText else { return false }
            if lastEmitTime > 0, now - lastEmitTime < interval - 0.001 {
                return false
            }
        } else if text == lastText {
            return false
        }
        lastText = text
        lastEmitTime = now
        return true
    }

    mutating func reset() {
        lastText = ""
        lastEmitTime = 0
    }
}

/// Shared streaming partial pipeline used by microphone listening and data-only tests.
/// Caller serializes all calls on one serial queue/thread.
final class StreamingPartialController {
    let asr: StreamingOnlineASR
    private var throttle = PartialThrottle(interval: 0.12)

    init(modelsDir: String) {
        self.asr = StreamingOnlineASR(modelsDir: modelsDir)
    }

    @discardableResult
    func ensureLoadedOnQueue() -> Bool {
        return asr.ensureLoadedOnQueue()
    }

    /// Feeds a 16 kHz chunk, emits throttled live partial text (and optional early-abort callback).
    /// Returns true when online endpoint fired (online stream state was already reset).
    @discardableResult
    func processChunkOnQueue(
        _ samples: [Float],
        now: CFAbsoluteTime,
        onPartialText: (String) -> Void,
        onEarlyAbortText: ((String) -> Void)? = nil
    ) -> Bool {
        let result = asr.acceptAndDecodeOnQueue(samples)
        if !result.text.isEmpty {
            if throttle.shouldEmit(text: result.text, now: now, force: result.isEndpoint) {
                onPartialText(result.text)
                onEarlyAbortText?(result.text)
            }
        }
        if result.isEndpoint {
            throttle.reset()
        }
        return result.isEndpoint
    }

    /// Core contract: after a final utterance's `onTranscript` fires, reset online state and
    /// emit exactly one `onPartialText("")` so the UI clears temporary subtitle text before
    /// Core renders the final caption.
    func completeUtteranceAfterFinalOnQueue(onPartialText: (String) -> Void) {
        asr.resetStreamOnQueue()
        throttle.reset()
        onPartialText("")
    }

    /// Resets stream/throttle without emitting callbacks (mute / stop engine cleanup).
    func resetSilentOnQueue() {
        asr.resetStreamOnQueue()
        throttle.reset()
    }

    /// Terminal tail flush for offline/test chunk playback; returns final streaming text.
    func flushFinalOnQueue() -> String {
        throttle.reset()
        return asr.flushFinalOnQueue()
    }
}

// MARK: - Microphone voice level smoothing (0..1)

/// Maps 32 ms frame RMS to a smoothed 0...1 level: sqrt gain for visibility, fast attack and slow release.
struct VoiceLevelSmoother {
    private(set) var level: Float = 0

    static func targetLevel(forRms rms: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 0 }
        return min(1.0, sqrt(min(1.0, rms * 8.0)))
    }

    mutating func processRms(_ rms: Float) -> Float {
        let target = Self.targetLevel(forRms: rms)
        if target > level {
            level = 0.6 * target + 0.4 * level // fast attack
        } else {
            level = 0.28 * target + 0.72 * level // slow release
        }
        if level < 0.0005 { level = 0 }
        return min(1.0, max(0.0, level))
    }

    mutating func processFrame(_ samples: [Float]) -> Float {
        return processRms(OnDeviceVoiceEngine.rms(samples))
    }

    mutating func reset() {
        level = 0
    }
}

// MARK: - Dynamic-format 16 kHz mono Float32 resampling (works with VoiceProcessingIO formats)

/// Resamples any PCM input buffer format (44.1k / 48k, mono or stereo, Float32 or Int16, interleaved or not)
/// to 16 kHz mono Float32. Recreates `AVAudioConverter` if the delivered buffer format changes.
final class StreamingPCM16kResampler {
    static let targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    private var converter: AVAudioConverter?
    private var converterFormatSignature: String = ""
    private var currentInput: AVAudioPCMBuffer?
    private var currentOffset: AVAudioFrameCount = 0

    private static func signature(of format: AVAudioFormat) -> String {
        return "\(format.commonFormat.rawValue)-\(format.sampleRate)-\(format.channelCount)-\(format.isInterleaved)"
    }

    // Serves exact frame slices [currentOffset..<currentOffset+n] from `currentInput`.
    private func supplySlice(requestedPackets: AVAudioPacketCount, status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let cur = currentInput, currentOffset < cur.frameLength else {
            status.pointee = .noDataNow
            return nil
        }
        let rem = cur.frameLength - currentOffset
        let n = min(rem, max(1, requestedPackets))
        guard let slice = AVAudioPCMBuffer(pcmFormat: cur.format, frameCapacity: n) else {
            status.pointee = .noDataNow
            return nil
        }
        let srcABL = UnsafeMutableAudioBufferListPointer(cur.mutableAudioBufferList)
        let dstABL = UnsafeMutableAudioBufferListPointer(slice.mutableAudioBufferList)
        let totalFrames = Int(cur.frameLength)
        for ch in 0..<min(srcABL.count, dstABL.count) {
            guard let srcData = srcABL[ch].mData, let dstData = dstABL[ch].mData, totalFrames > 0 else { continue }
            let bytesPerFrame = Int(srcABL[ch].mDataByteSize) / totalFrames
            memcpy(dstData, srcData.advanced(by: Int(currentOffset) * bytesPerFrame), Int(n) * bytesPerFrame)
        }
        slice.frameLength = n
        currentOffset += n
        status.pointee = .haveData
        return slice
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        let inFormat = buffer.format
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else { return [] }
        let sig = StreamingPCM16kResampler.signature(of: inFormat)
        if converter == nil || converterFormatSignature != sig {
            converter = AVAudioConverter(from: inFormat, to: StreamingPCM16kResampler.targetFormat)
            converterFormatSignature = sig
        }
        guard let conv = converter else { return [] }

        currentInput = buffer
        currentOffset = 0
        var collected: [Float] = []
        defer { currentInput = nil; currentOffset = 0 }

        var iterations = 0
        while iterations < 64 {
            iterations += 1
            let cap: AVAudioFrameCount = 4096
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: StreamingPCM16kResampler.targetFormat, frameCapacity: cap) else { break }
            var convErr: NSError?
            let status = conv.convert(to: outBuf, error: &convErr) { (requested: AVAudioPacketCount, statusPtr: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? in
                return self.supplySlice(requestedPackets: requested, status: statusPtr)
            }
            if outBuf.frameLength > 0, let ch = outBuf.floatChannelData {
                collected.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(outBuf.frameLength)))
            }
            // .inputRanDry means converter consumed available input and emitted what it could.
            if status != .haveData { break }
            if currentOffset >= (currentInput?.frameLength ?? 0) { break }
        }
        return collected
    }
}

// MARK: - Duplex microphone listener (VoiceProcessingIO AEC + streaming partial + Silero/SenseVoice/CAM++ final)

final class StreamingDuplexListener {
    private let voiceEngine: OnDeviceVoiceEngine
    private let modelsDir: String
    private let streamingController: StreamingPartialController
    private let stateLock = NSLock()
    private let drainQueue = DispatchQueue(label: "qwendive.audio.duplex.drain", qos: .userInitiated)

    private var audioEngine: AVAudioEngine?
    private var isListening = false
    private var gateMuted = false
    private var voiceProcessingEnabled = false
    // Tracks effective VP/AEC state (soft gate applies only when VP is actually active).
    private var voiceProcessingActive = false
    private var generation: UInt64 = 0
    private var onTranscript: ((EdgeTranscriptInfo) -> Void)?
    private var onPartial: ((String) -> Void)?
    private var onPartialTextHook: ((String) -> Void)?
    private var onVoiceLevelHook: ((Float) -> Void)?

    // Drain-thread-only state (touched exclusively on `drainQueue`).
    private var drainBuffer: [Float] = []
    private var levelSmoother = VoiceLevelSmoother()
    private var lastLevelEmitTime: CFAbsoluteTime = 0

    // Frame segmentation state, touched ONLY on voiceEngine.serialQueue (mirrors MicrophoneListener).
    private var preRoll: [Float] = []
    private var uttSamples: [Float] = []
    private var inUtt = false
    private var speechFrames = 0
    private var silenceSamples = 0
    private var uttRmsPeak: Float = 0

    init(voiceEngine: OnDeviceVoiceEngine, modelsDir: String) {
        self.voiceEngine = voiceEngine
        self.modelsDir = NSString(string: modelsDir).expandingTildeInPath
        self.streamingController = StreamingPartialController(modelsDir: self.modelsDir)
    }

    // MARK: Hooks and AEC configuration

    func setRealtimeHooks(onPartialText: @escaping (String) -> Void, onVoiceLevel: @escaping (Float) -> Void) {
        stateLock.lock()
        self.onPartialTextHook = onPartialText
        self.onVoiceLevelHook = onVoiceLevel
        stateLock.unlock()
    }

    func setVoiceProcessingEnabled(_ enabled: Bool) {
        stateLock.lock()
        let changed = (voiceProcessingEnabled != enabled)
        voiceProcessingEnabled = enabled
        if !isListening {
            voiceProcessingActive = enabled
        }
        let shouldRestart = isListening && changed
        let tCb = onTranscript
        let pCb = onPartial
        stateLock.unlock()

        // Apply VoiceProcessingIO on next engine creation; if currently listening with a changed value,
        // safely stop the engine and restart capture with the new configuration.
        if shouldRestart, let t = tCb, let p = pCb {
            stopCapture(clearCallbacks: false, emitUiReset: false)
            startListening(onTranscript: t, onPartial: p)
        }
    }

    func isVoiceProcessingEnabledForTesting() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return voiceProcessingEnabled
    }

    func isHardGateMutedForTesting() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return gateMuted && !voiceProcessingActive
    }

    // MARK: Microphone gate

    func setMicrophoneGateMuted(_ muted: Bool) {
        stateLock.lock()
        let wasHard = gateMuted && !voiceProcessingActive
        gateMuted = muted
        // Soft gate when AEC/VoiceProcessing is active: keep all frames flowing so system AEC removes
        // speaker echo while user voice passes through; barge-in is decided upstream by voiceprint/keywords.
        // Hard gate when AEC is off: drop mic frames during TTS to prevent speaker echo self-triggering.
        let nowHard = gateMuted && !voiceProcessingActive
        let partialCb = onPartialTextHook
        stateLock.unlock()

        // Soft-gate transitions never drop frames or reset VAD/streaming state.
        guard wasHard != nowHard else { return }

        drainQueue.async { [weak self] in
            self?.drainBuffer.removeAll()
        }
        if nowHard {
            partialCb?("")
        }
        // Hard-gate state changed (mute on or mute off): clear buffered VAD/ASR context both ways.
        voiceEngine.serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.resetSegmentationOnQueue()
            self.streamingController.resetSilentOnQueue()
        }
    }

    // MARK: Start / stop

    func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void) {
        stateLock.lock()
        self.onTranscript = onTranscript
        self.onPartial = onPartial
        if isListening {
            stateLock.unlock()
            return
        }
        isListening = true
        voiceProcessingActive = voiceProcessingEnabled
        generation &+= 1
        let gen = generation
        let wantVP = voiceProcessingEnabled
        stateLock.unlock()

        // Load all sherpa models (VAD, SenseVoice, CAM++, streaming zipformer) on the ONE serial voice queue.
        voiceEngine.serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.voiceEngine.ensureModelsLoadedOnQueue()
            self.streamingController.ensureLoadedOnQueue()
            self.resetSegmentationOnQueue()
        }

        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.startAudioEngine(gen: gen, wantVoiceProcessing: wantVP)
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self = self else { return }
                if granted {
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.startAudioEngine(gen: gen, wantVoiceProcessing: wantVP)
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
        }
        stateLock.unlock()
    }

    private func startAudioEngine(gen: UInt64, wantVoiceProcessing: Bool) {
        stateLock.lock()
        guard isListening, generation == gen, audioEngine == nil else {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        // Never enable VoiceProcessingIO on real capture: TTS plays via standalone AVSpeechSynthesizer
        // outside this unit's downlink, causing Apple VoiceProcessor downlink sample-time I/O faults
        // (error 560541551) that starve the microphone uplink. Non-AEC hard mic gate handles echo instead.
        let allowSystemVoiceProcessingIO = false
        if wantVoiceProcessing && allowSystemVoiceProcessingIO {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
                print("[QwenDivePlatform] VoiceProcessingIO enabled (isVoiceProcessingEnabled=\(inputNode.isVoiceProcessingEnabled))")
            } catch {
                // Never crash on VoiceProcessingIO failure: fall back to normal input (hard gate still protects TTS).
                print("[QwenDivePlatform] VoiceProcessingIO enable failed, fallback to normal mic: \(error.localizedDescription)")
            }
        }
        let vpActive = inputNode.isVoiceProcessingEnabled

        var tapFormat = inputNode.outputFormat(forBus: 0)
        if tapFormat.sampleRate <= 0 || tapFormat.channelCount == 0 {
            tapFormat = inputNode.inputFormat(forBus: 0)
        }
        guard tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else {
            print("[QwenDivePlatform] Unable to configure audio input format")
            markNotListeningIfCurrent(gen)
            return
        }

        let resampler = StreamingPCM16kResampler()
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer, resampler: resampler, gen: gen)
        }

        stateLock.lock()
        guard isListening, generation == gen else {
            stateLock.unlock()
            inputNode.removeTap(onBus: 0)
            return
        }
        audioEngine = engine
        voiceProcessingActive = vpActive
        stateLock.unlock()

        engine.prepare()
        do {
            try engine.start()
            print("[QwenDivePlatform] Duplex microphone capture started (vp=\(vpActive), tap=\(tapFormat.sampleRate)Hz/\(tapFormat.channelCount)ch -> 16kHz mono)")
        } catch {
            print("[QwenDivePlatform] Audio engine start failed: \(error.localizedDescription)")
            inputNode.removeTap(onBus: 0)
            engine.stop()
            if inputNode.isVoiceProcessingEnabled {
                try? inputNode.setVoiceProcessingEnabled(false)
            }
            stateLock.lock()
            if self.audioEngine === engine {
                self.audioEngine = nil
            }
            stateLock.unlock()
            markNotListeningIfCurrent(gen)
        }
    }

    // Real-time audio render callback: only resample and hand off to `drainQueue`.
    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer, resampler: StreamingPCM16kResampler, gen: UInt64) {
        guard buffer.frameLength > 0 else { return }
        stateLock.lock()
        let active = isListening && generation == gen
        let hardMuted = gateMuted && !voiceProcessingActive
        stateLock.unlock()
        guard active else { return }

        let samples = resampler.convert(buffer)
        drainQueue.async { [weak self] in
            self?.consumeSamplesOnDrainQueue(samples, hardMuted: hardMuted, gen: gen)
        }
    }

    // Runs exclusively on `drainQueue`: exact 512-sample (32 ms) framing + smooth voice level emission.
    private func consumeSamplesOnDrainQueue(_ samples: [Float], hardMuted: Bool, gen: UInt64) {
        stateLock.lock()
        let active = isListening && generation == gen
        let levelCb = onVoiceLevelHook
        stateLock.unlock()
        guard active else { return }

        if hardMuted {
            // Decay waveform level smoothly to zero while hard-muted.
            let silentFrame = [Float](repeating: 0, count: 512)
            let level = levelSmoother.processFrame(silentFrame)
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastLevelEmitTime >= 0.055 {
                lastLevelEmitTime = now
                levelCb?(level)
            }
            return
        }

        drainBuffer.append(contentsOf: samples)
        if drainBuffer.count > 16000 * 2 {
            drainBuffer.removeFirst(drainBuffer.count - 16000)
        }
        while drainBuffer.count >= 512 {
            let frame = Array(drainBuffer.prefix(512))
            drainBuffer.removeFirst(512)
            let level = levelSmoother.processFrame(frame)
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastLevelEmitTime >= 0.055 {
                lastLevelEmitTime = now
                levelCb?(level)
            }
            voiceEngine.serialQueue.async { [weak self] in
                self?.processFrameOnQueue(frame, gen: gen)
            }
        }
    }

    // Runs on voiceEngine.serialQueue so streaming ASR, VAD, SenseVoice and CAM++ never overlap.
    private func processFrameOnQueue(_ frame: [Float], gen: UInt64) {
        stateLock.lock()
        guard isListening, generation == gen else {
            stateLock.unlock()
            return
        }
        if gateMuted && !voiceProcessingActive {
            stateLock.unlock()
            return
        }
        let transcriptCb = onTranscript
        let partialCb = onPartial
        let partialTextHook = onPartialTextHook
        stateLock.unlock()

        let now = CFAbsoluteTimeGetCurrent()
        // Path A: streaming online ASR partial (real-time subtitle and early-abort signal).
        streamingController.processChunkOnQueue(
            frame,
            now: now,
            onPartialText: { [weak self] text in
                guard let self = self, self.isStillListening(gen) else { return }
                partialTextHook?(text)
            },
            onEarlyAbortText: { [weak self] text in
                guard let self = self, self.isStillListening(gen) else { return }
                partialCb?(text)
            }
        )

        // Path B: original Silero VAD segmentation + SenseVoice final + CAM++ voiceprint.
        let rms = OnDeviceVoiceEngine.rms(frame)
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
            }
            if rms > uttRmsPeak { uttRmsPeak = rms }
            speechFrames += 1
            silenceSamples = 0
            uttSamples.append(contentsOf: frame)
        } else if inUtt {
            silenceSamples += frame.count
            uttSamples.append(contentsOf: frame)
            // 0.28s silence cut (~9 frames of 512 samples at 16 kHz), unchanged from MicrophoneListener.
            if silenceSamples >= Int(0.28 * 16000) {
                let done = uttSamples
                let peak = uttRmsPeak
                let sf = speechFrames
                inUtt = false
                uttSamples = []
                speechFrames = 0
                silenceSamples = 0
                uttRmsPeak = 0
                preRoll = frame

                if sf >= 4 && done.count >= 2400 {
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
                        // Final transcript goes to Core first...
                        transcriptCb?(info)
                    }
                }
                // ...then reset streaming online state and emit exactly one `onPartialText("")`
                // so Core can clear temporary subtitle text and show the final caption.
                streamingController.completeUtteranceAfterFinalOnQueue { [weak self] text in
                    guard let self = self, self.isStillListening(gen) else { return }
                    partialTextHook?(text)
                }
            }
        } else {
            // Pre-roll ring buffer of 8 * 512 samples (0.256 s).
            preRoll.append(contentsOf: frame)
            if preRoll.count > 8 * 512 {
                preRoll.removeFirst(preRoll.count - 8 * 512)
            }
        }
    }

    private func isStillListening(_ gen: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isListening && generation == gen
    }

    private func resetSegmentationOnQueue() {
        voiceEngine.resetVADOnQueue()
        preRoll.removeAll()
        uttSamples.removeAll()
        inUtt = false
        speechFrames = 0
        silenceSamples = 0
        uttRmsPeak = 0
    }

    private func stopCapture(clearCallbacks: Bool, emitUiReset: Bool) {
        stateLock.lock()
        isListening = false
        generation &+= 1
        if clearCallbacks {
            onTranscript = nil
            onPartial = nil
        }
        let engine = audioEngine
        audioEngine = nil
        let partialTextHook = onPartialTextHook
        let voiceLevelHook = onVoiceLevelHook
        stateLock.unlock()

        if let e = engine {
            e.stop()
            e.inputNode.removeTap(onBus: 0)
            if e.inputNode.isVoiceProcessingEnabled {
                try? e.inputNode.setVoiceProcessingEnabled(false)
            }
        }
        drainQueue.async { [weak self] in
            guard let self = self else { return }
            self.drainBuffer.removeAll()
            self.levelSmoother.reset()
            self.lastLevelEmitTime = 0
        }
        voiceEngine.serialQueue.async { [weak self] in
            guard let self = self else { return }
            self.resetSegmentationOnQueue()
            self.streamingController.resetSilentOnQueue()
        }
        if emitUiReset {
            partialTextHook?("")
            voiceLevelHook?(0)
        }
    }

    func stopListening() {
        stopCapture(clearCallbacks: true, emitUiReset: true)
    }
}
