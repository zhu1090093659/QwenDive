import AVFoundation
import Foundation
import QwenDiveCore
import SherpaOnnx

/// O(1) circular float ring buffer replacing O(N) Array.removeFirst in audio drain & pre-roll.
struct FloatRingBuffer {
    private var storage: [Float]
    private var head = 0
    private(set) var count = 0
    let capacity: Int

    init(capacity: Int) { self.capacity = max(1, capacity); self.storage = [Float](repeating: 0, count: self.capacity) }
    var first: Float? { count > 0 ? storage[head] : nil }
    mutating func removeAll() { head = 0; count = 0 }

    mutating func append(contentsOf samples: [Float]) {
        guard !samples.isEmpty else { return }
        if samples.count >= capacity {
            let start = samples.count - capacity
            storage.withUnsafeMutableBufferPointer { dst in samples.withUnsafeBufferPointer { src in dst.baseAddress!.update(from: src.baseAddress!.advanced(by: start), count: capacity) } }
            head = 0; count = capacity; return
        }
        let overflow = count + samples.count - capacity
        if overflow > 0 { head = (head + overflow) % capacity; count -= overflow }
        let tail = (head + count) % capacity, firstPart = min(samples.count, capacity - tail), secondPart = samples.count - firstPart
        storage.withUnsafeMutableBufferPointer { dst in
            samples.withUnsafeBufferPointer { src in
                dst.baseAddress!.advanced(by: tail).update(from: src.baseAddress!, count: firstPart)
                if secondPart > 0 { dst.baseAddress!.update(from: src.baseAddress!.advanced(by: firstPart), count: secondPart) }
            }
        }
        count += samples.count
    }

    mutating func dropFirst(_ n: Int) { let k = min(max(0, n), count); head = (head + k) % capacity; count -= k }
    mutating func trimToLast(_ maxCount: Int) { if count > maxCount { dropFirst(count - maxCount) } }

    private func copyOut(_ k: Int) -> [Float] {
        guard k > 0 else { return [] }
        let p1 = min(k, capacity - head), p2 = k - p1
        return [Float](unsafeUninitializedCapacity: k) { dst, initCount in
            storage.withUnsafeBufferPointer { src in
                dst.baseAddress!.initialize(from: src.baseAddress!.advanced(by: head), count: p1)
                if p2 > 0 { dst.baseAddress!.advanced(by: p1).initialize(from: src.baseAddress!, count: p2) }
            }
            initCount = k
        }
    }

    mutating func popFrame(_ n: Int) -> [Float] {
        let k = min(max(0, n), count); let out = copyOut(k); dropFirst(k); return out
    }
    func toArray() -> [Float] { copyOut(count) }
}

final class StreamingOnlineASR {
    static let defaultModelFolder = "sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20"
    static let encoderFile = "encoder-epoch-99-avg-1.int8.onnx"
    static let decoderFile = "decoder-epoch-99-avg-1.int8.onnx"
    static let joinerFile = "joiner-epoch-99-avg-1.int8.onnx"
    static let tokensFile = "tokens.txt"

    private let modelsDir: String, numThreads: Int
    private var recognizer: SherpaOnnxRecognizer?, didAttemptLoad = false, hasFreshResult = false

    init(modelsDir: String, numThreads: Int = 2) { self.modelsDir = NSString(string: modelsDir).expandingTildeInPath; self.numThreads = max(1, numThreads) }
    static func modelDirectory(modelsDir: String) -> String { (NSString(string: modelsDir).expandingTildeInPath as NSString).appendingPathComponent(defaultModelFolder) }
    static func cleanText(_ raw: String) -> String { raw.replacingOccurrences(of: "\u{2581}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }

    private func resolveModelPaths() -> (encoder: String, decoder: String, joiner: String, tokens: String)? {
        let fm = FileManager.default
        for dir in [Self.modelDirectory(modelsDir: modelsDir), modelsDir] {
            let p = [Self.encoderFile, Self.decoderFile, Self.joinerFile, Self.tokensFile].map { (dir as NSString).appendingPathComponent($0) }
            if p.allSatisfy({ fm.fileExists(atPath: $0) && (((try? fm.attributesOfItem(atPath: $0))?[.size] as? NSNumber)?.int64Value ?? 0) > 0 }) { return (p[0], p[1], p[2], p[3]) }
        }
        return nil
    }

    func modelsPresent() -> Bool { resolveModelPaths() != nil }

    @discardableResult func ensureLoadedOnQueue() -> Bool {
        if recognizer != nil { return true }
        if didAttemptLoad { return false }
        didAttemptLoad = true
        guard let p = resolveModelPaths() else { return false }
        var cfg = sherpaOnnxOnlineRecognizerConfig(
            featConfig: sherpaOnnxFeatureConfig(sampleRate: 16000, featureDim: 80),
            modelConfig: sherpaOnnxOnlineModelConfig(tokens: p.tokens, transducer: sherpaOnnxOnlineTransducerModelConfig(encoder: p.encoder, decoder: p.decoder, joiner: p.joiner), numThreads: numThreads, provider: "cpu", debug: 0),
            enableEndpoint: true, rule1MinTrailingSilence: 2.4, rule2MinTrailingSilence: 1.2, rule3MinUtteranceLength: 30, decodingMethod: "greedy_search", maxActivePaths: 4
        )
        recognizer = withUnsafePointer(to: &cfg) { SherpaOnnxRecognizer(config: $0) }; hasFreshResult = false
        return true
    }

    func acceptAndDecodeOnQueue(_ samples: [Float]) -> (text: String, isEndpoint: Bool) {
        guard !samples.isEmpty, ensureLoadedOnQueue(), let rec = recognizer else { return ("", false) }
        rec.acceptWaveform(samples: samples, sampleRate: 16000)
        var decoded = false; while rec.isReady() { rec.decode(); decoded = true }
        if decoded { hasFreshResult = true }
        let text = hasFreshResult ? Self.cleanText(rec.getResult().text) : ""
        let ep = rec.isEndpoint(); if ep { rec.reset(); hasFreshResult = false }
        return (text, ep)
    }

    func resetStreamOnQueue() { recognizer?.reset(); hasFreshResult = false }

    func flushFinalOnQueue() -> String {
        guard ensureLoadedOnQueue(), let rec = recognizer else { return "" }
        rec.acceptWaveform(samples: [Float](repeating: 0, count: 4800), sampleRate: 16000); rec.inputFinished()
        while rec.isReady() { rec.decode(); hasFreshResult = true }
        hasFreshResult = false
        return Self.cleanText(rec.getResult().text)
    }
}

struct PartialThrottle {
    var interval: CFAbsoluteTime = 0.12
    private var lastText = "", lastEmitTime: CFAbsoluteTime = 0
    mutating func shouldEmit(text: String, now: CFAbsoluteTime, force: Bool = false) -> Bool {
        guard !text.isEmpty, text != lastText else { return false }
        if !force, lastEmitTime > 0, now - lastEmitTime < interval - 0.001 { return false }
        lastText = text; lastEmitTime = now; return true
    }
    mutating func reset() { lastText = ""; lastEmitTime = 0 }
}

final class StreamingPartialController {
    let asr: StreamingOnlineASR
    private var throttle = PartialThrottle(interval: 0.12)
    init(modelsDir: String) { self.asr = StreamingOnlineASR(modelsDir: modelsDir) }
    @discardableResult func ensureLoadedOnQueue() -> Bool { asr.ensureLoadedOnQueue() }

    @discardableResult func processChunkOnQueue(_ samples: [Float], now: CFAbsoluteTime, onPartialText: (String) -> Void, onEarlyAbortText: ((String) -> Void)? = nil) -> Bool {
        let res = asr.acceptAndDecodeOnQueue(samples)
        if !res.text.isEmpty && throttle.shouldEmit(text: res.text, now: now, force: res.isEndpoint) { onPartialText(res.text); onEarlyAbortText?(res.text) }
        if res.isEndpoint { throttle.reset() }
        return res.isEndpoint
    }
    func completeUtteranceAfterFinalOnQueue(onPartialText: (String) -> Void) { asr.resetStreamOnQueue(); throttle.reset(); onPartialText("") }
    func resetSilentOnQueue() { asr.resetStreamOnQueue(); throttle.reset() }
    func flushFinalOnQueue() -> String { throttle.reset(); return asr.flushFinalOnQueue() }
}

struct VoiceLevelSmoother {
    private(set) var level: Float = 0
    static func targetLevel(forRms rms: Float) -> Float { (rms.isFinite && rms > 0) ? min(1.0, sqrt(min(1.0, rms * 8.0))) : 0 }
    mutating func processRms(_ rms: Float) -> Float {
        let t = Self.targetLevel(forRms: rms)
        level = t > level ? (0.6 * t + 0.4 * level) : (0.28 * t + 0.72 * level)
        if level < 0.0005 { level = 0 }
        return min(1.0, max(0.0, level))
    }
    mutating func processFrame(_ samples: [Float]) -> Float { processRms(OnDeviceVoiceEngine.rms(samples)) }
    mutating func reset() { level = 0 }
}

final class StreamingPCM16kResampler {
    static let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?, formatSig = "", sliceScratch: AVAudioPCMBuffer?, currentInput: AVAudioPCMBuffer?, currentOffset: AVAudioFrameCount = 0
    private let outScratch = AVAudioPCMBuffer(pcmFormat: StreamingPCM16kResampler.targetFormat, frameCapacity: 4096)

    private func supplySlice(requested: AVAudioPacketCount, status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let cur = currentInput, currentOffset < cur.frameLength else { status.pointee = .noDataNow; return nil }
        let n = min(cur.frameLength - currentOffset, max(1, requested))
        if sliceScratch == nil || sliceScratch!.format != cur.format || sliceScratch!.frameCapacity < n {
            sliceScratch = AVAudioPCMBuffer(pcmFormat: cur.format, frameCapacity: max(n, 2048))
        }
        guard let slice = sliceScratch else { status.pointee = .noDataNow; return nil }
        let srcABL = UnsafeMutableAudioBufferListPointer(cur.mutableAudioBufferList), dstABL = UnsafeMutableAudioBufferListPointer(slice.mutableAudioBufferList), total = Int(cur.frameLength)
        for ch in 0..<min(srcABL.count, dstABL.count) where total > 0 {
            if let s = srcABL[ch].mData, let d = dstABL[ch].mData {
                let bpf = Int(srcABL[ch].mDataByteSize) / total
                memcpy(d, s.advanced(by: Int(currentOffset) * bpf), Int(n) * bpf)
            }
        }
        slice.frameLength = n; currentOffset += n; status.pointee = .haveData; return slice
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0, buffer.format.channelCount > 0 else { return [] }
        let sig = "\(buffer.format.commonFormat.rawValue)-\(buffer.format.sampleRate)-\(buffer.format.channelCount)-\(buffer.format.isInterleaved)"
        if converter == nil || formatSig != sig { converter = AVAudioConverter(from: buffer.format, to: Self.targetFormat); formatSig = sig; sliceScratch = nil }
        guard let conv = converter, let outBuf = outScratch else { return [] }
        currentInput = buffer; currentOffset = 0; defer { currentInput = nil; currentOffset = 0 }
        var out: [Float] = []; out.reserveCapacity(Int(Double(buffer.frameLength) * 16000.0 / buffer.format.sampleRate) + 64)
        for _ in 0..<64 {
            outBuf.frameLength = outBuf.frameCapacity
            var err: NSError?
            let st = conv.convert(to: outBuf, error: &err) { self.supplySlice(requested: $0, status: $1) }
            if outBuf.frameLength > 0, let ch = outBuf.floatChannelData { out.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(outBuf.frameLength))) }
            if st != .haveData || currentOffset >= buffer.frameLength { break }
        }
        return out
    }
}

final class StreamingDuplexListener {
    private let voiceEngine: OnDeviceVoiceEngine, streamingController: StreamingPartialController
    private let stateLock = NSLock(), drainQueue = DispatchQueue(label: "qwendive.audio.duplex.drain", qos: .userInitiated)
    private var audioEngine: AVAudioEngine?, isListening = false, gateMuted = false, voiceProcessingEnabled = false, voiceProcessingActive = false, generation: UInt64 = 0
    private var onTranscript: ((EdgeTranscriptInfo) -> Void)?, onPartial: ((String) -> Void)?, onPartialTextHook: ((String) -> Void)?, onVoiceLevelHook: ((Float) -> Void)?
    private var drainBuffer = FloatRingBuffer(capacity: 32768), levelSmoother = VoiceLevelSmoother(), lastLevelEmitTime: CFAbsoluteTime = 0
    private var preRoll = FloatRingBuffer(capacity: 8 * 512), uttSamples: [Float] = [], inUtt = false, speechFrames = 0, silenceSamples = 0, uttRmsPeak: Float = 0

    init(voiceEngine: OnDeviceVoiceEngine, modelsDir: String) {
        self.voiceEngine = voiceEngine
        self.streamingController = StreamingPartialController(modelsDir: NSString(string: modelsDir).expandingTildeInPath)
    }
    private func withLock<T>(_ body: () -> T) -> T { stateLock.lock(); defer { stateLock.unlock() }; return body() }
    func setRealtimeHooks(onPartialText: @escaping (String) -> Void, onVoiceLevel: @escaping (Float) -> Void) { withLock { onPartialTextHook = onPartialText; onVoiceLevelHook = onVoiceLevel } }
    func isVoiceProcessingEnabledForTesting() -> Bool { withLock { voiceProcessingEnabled } }
    func isHardGateMutedForTesting() -> Bool { withLock { gateMuted && !voiceProcessingActive } }

    func setVoiceProcessingEnabled(_ enabled: Bool) {
        let restart = withLock { () -> ((EdgeTranscriptInfo) -> Void, (String) -> Void)? in
            let changed = voiceProcessingEnabled != enabled; voiceProcessingEnabled = enabled
            if !isListening { voiceProcessingActive = enabled }
            guard isListening, changed, let t = onTranscript, let p = onPartial else { return nil }
            return (t, p)
        }
        if let (t, p) = restart { stopCapture(clearCallbacks: false, emitUiReset: false); startListening(onTranscript: t, onPartial: p) }
    }

    func setMicrophoneGateMuted(_ muted: Bool) {
        let (changed, nowHard, partialCb) = withLock { () -> (Bool, Bool, ((String) -> Void)?) in
            let w = gateMuted && !voiceProcessingActive; gateMuted = muted; let n = gateMuted && !voiceProcessingActive
            return (w != n, n, onPartialTextHook)
        }
        guard changed else { return }
        drainQueue.async { [weak self] in self?.drainBuffer.removeAll() }
        if nowHard { partialCb?("") }
        voiceEngine.serialQueue.async { [weak self] in self?.resetSegmentationOnQueue(); self?.streamingController.resetSilentOnQueue() }
    }

    func startListening(onTranscript: @escaping (EdgeTranscriptInfo) -> Void, onPartial: @escaping (String) -> Void) {
        guard let gen = withLock({ () -> UInt64? in
            self.onTranscript = onTranscript; self.onPartial = onPartial
            if isListening { return nil }
            isListening = true; voiceProcessingActive = voiceProcessingEnabled; generation &+= 1; return generation
        }) else { return }
        voiceEngine.serialQueue.async { [weak self] in self?.voiceEngine.ensureModelsLoadedOnQueue(); self?.streamingController.ensureLoadedOnQueue(); self?.resetSegmentationOnQueue() }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.startAudioEngine(gen: gen) }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                if ok { DispatchQueue.global(qos: .userInitiated).async { self?.startAudioEngine(gen: gen) } } else { self?.withLock { if self?.generation == gen { self?.isListening = false } } }
            }
        default: withLock { if generation == gen { isListening = false } }
        }
    }

    private func startAudioEngine(gen: UInt64) {
        guard withLock({ isListening && generation == gen && audioEngine == nil }) else { return }
        let engine = AVAudioEngine(), input = engine.inputNode, vpActive = input.isVoiceProcessingEnabled
        var fmt = input.outputFormat(forBus: 0)
        if fmt.sampleRate <= 0 || fmt.channelCount == 0 { fmt = input.inputFormat(forBus: 0) }
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { withLock { if generation == gen { isListening = false } }; return }
        let resampler = StreamingPCM16kResampler()
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            guard let self, buf.frameLength > 0 else { return }
            let (ok, hm) = self.withLock { (self.isListening && self.generation == gen, self.gateMuted && !self.voiceProcessingActive) }
            guard ok else { return }
            let samples = resampler.convert(buf)
            self.drainQueue.async { [weak self] in self?.consumeSamplesOnDrainQueue(samples, hardMuted: hm, gen: gen) }
        }
        guard withLock({ guard isListening && generation == gen else { return false }; audioEngine = engine; voiceProcessingActive = vpActive; return true }) else {
            input.removeTap(onBus: 0); return
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0); engine.stop()
            withLock { if audioEngine === engine { audioEngine = nil }; if generation == gen { isListening = false } }
        }
    }

    private func consumeSamplesOnDrainQueue(_ samples: [Float], hardMuted: Bool, gen: UInt64) {
        let (ok, levelCb) = withLock { (isListening && generation == gen, onVoiceLevelHook) }
        guard ok else { return }
        if hardMuted {
            let lv = levelSmoother.processRms(0), now = CFAbsoluteTimeGetCurrent()
            if now - lastLevelEmitTime >= 0.055 { lastLevelEmitTime = now; levelCb?(lv) }
            return
        }
        drainBuffer.append(contentsOf: samples)
        if drainBuffer.count > 32000 { drainBuffer.trimToLast(16000) }
        while drainBuffer.count >= 512 {
            let frame = drainBuffer.popFrame(512), lv = levelSmoother.processFrame(frame), now = CFAbsoluteTimeGetCurrent()
            if now - lastLevelEmitTime >= 0.055 { lastLevelEmitTime = now; levelCb?(lv) }
            voiceEngine.serialQueue.async { [weak self] in self?.processFrameOnQueue(frame, gen: gen) }
        }
    }

    private func processFrameOnQueue(_ frame: [Float], gen: UInt64) {
        guard let (tCb, pCb, pHook) = withLock({ () -> (((EdgeTranscriptInfo) -> Void)?, ((String) -> Void)?, ((String) -> Void)?)? in
            guard isListening && generation == gen && !(gateMuted && !voiceProcessingActive) else { return nil }
            return (onTranscript, onPartial, onPartialTextHook)
        }) else { return }
        streamingController.processChunkOnQueue(frame, now: CFAbsoluteTimeGetCurrent(),
            onPartialText: { [weak self] t in if self?.withLock({ self?.isListening == true && self?.generation == gen }) == true { pHook?(t) } },
            onEarlyAbortText: { [weak self] t in if self?.withLock({ self?.isListening == true && self?.generation == gen }) == true { pCb?(t) } })
        let rms = OnDeviceVoiceEngine.rms(frame)
        if (voiceEngine.isSpeechFrameOnQueue(frame) && rms > 0.007) || rms > 0.022 || (inUtt && rms > 0.012) {
            if !inUtt { inUtt = true; speechFrames = 0; uttRmsPeak = rms; silenceSamples = 0; uttSamples = preRoll.toArray(); preRoll.removeAll() }
            uttRmsPeak = max(uttRmsPeak, rms); speechFrames += 1; silenceSamples = 0; uttSamples.append(contentsOf: frame)
        } else if inUtt {
            silenceSamples += frame.count; uttSamples.append(contentsOf: frame)
            if silenceSamples >= 4480 {
                let (done, peak, sf) = (uttSamples, uttRmsPeak, speechFrames)
                inUtt = false; uttSamples = []; speechFrames = 0; silenceSamples = 0; uttRmsPeak = 0
                preRoll.removeAll(); preRoll.append(contentsOf: frame)
                if sf >= 4 && done.count >= 2400 {
                    let emb = voiceEngine.computeSpeakerEmbeddingOnQueue(done)
                    if let raw = voiceEngine.transcribeOnQueue(done) {
                        tCb?(TextProcessing.processSenseVoice(rawText: raw.text, langField: raw.lang, emotionField: raw.emotion, eventField: raw.event, asrMs: raw.asrMs, rmsPeak: Double(peak), embedding: emb))
                    }
                }
                streamingController.completeUtteranceAfterFinalOnQueue { [weak self] t in
                    if self?.withLock({ self?.isListening == true && self?.generation == gen }) == true { pHook?(t) }
                }
            }
        } else { preRoll.append(contentsOf: frame) }
    }

    private func resetSegmentationOnQueue() {
        voiceEngine.resetVADOnQueue(); preRoll.removeAll(); uttSamples.removeAll()
        inUtt = false; speechFrames = 0; silenceSamples = 0; uttRmsPeak = 0
    }

    private func stopCapture(clearCallbacks: Bool, emitUiReset: Bool) {
        let (eng, pHook, lHook) = withLock { () -> (AVAudioEngine?, ((String) -> Void)?, ((Float) -> Void)?) in
            isListening = false; generation &+= 1
            if clearCallbacks { onTranscript = nil; onPartial = nil }
            let e = audioEngine; audioEngine = nil; return (e, onPartialTextHook, onVoiceLevelHook)
        }
        if let e = eng { e.stop(); e.inputNode.removeTap(onBus: 0); if e.inputNode.isVoiceProcessingEnabled { try? e.inputNode.setVoiceProcessingEnabled(false) } }
        drainQueue.async { [weak self] in self?.drainBuffer.removeAll(); self?.levelSmoother.reset(); self?.lastLevelEmitTime = 0 }
        voiceEngine.serialQueue.async { [weak self] in self?.resetSegmentationOnQueue(); self?.streamingController.resetSilentOnQueue() }
        if emitUiReset { pHook?(""); lHook?(0) }
    }

    func stopListening() { stopCapture(clearCallbacks: true, emitUiReset: true) }
}
