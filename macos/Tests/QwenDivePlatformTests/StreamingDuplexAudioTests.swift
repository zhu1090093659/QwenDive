import AVFoundation
import Foundation
import QwenDiveCore
import XCTest
@testable import QwenDivePlatform

final class StreamingDuplexAudioTests: XCTestCase {

    private let targetPhrase = "你好，请帮我搜索一下小姐姐跳舞的视频"

    private func modelsDir() -> String {
        return AppConfig.defaultModelsDir()
    }

    // Generates speech offline with macOS `say` (file only, never plays through speaker) and reads
    // it via AVAudioFile into a 16 kHz mono Float32 array. Caller cleans up via `defer`.
    private func synthesizeSpeech16k(text: String, toWavPath path: String) throws -> [Float] {
        let sayURL = URL(fileURLWithPath: "/usr/bin/say")
        try? FileManager.default.removeItem(atPath: path)

        func runSay(extraArgs: [String]) -> Bool {
            let p = Process()
            p.executableURL = sayURL
            p.arguments = extraArgs + ["-o", path, text]
            let pipe = Pipe()
            p.standardError = pipe
            p.standardOutput = pipe
            do {
                try p.run()
                p.waitUntilExit()
                return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: path)
            } catch {
                return false
            }
        }

        var ok = runSay(extraArgs: ["-v", "Tingting", "--file-format=WAVE", "--data-format=LEI16@16000"])
        if !ok {
            ok = runSay(extraArgs: ["--file-format=WAVE", "--data-format=LEI16@16000"])
        }
        if !ok {
            ok = runSay(extraArgs: [])
        }
        XCTAssertTrue(ok, "say command failed to generate audio file")
        guard ok else { return [] }

        let fileURL = URL(fileURLWithPath: path)
        let audioFile = try AVAudioFile(forReading: fileURL)
        let processingFormat = audioFile.processingFormat
        let frameCount = AVAudioFrameCount(audioFile.length)
        guard frameCount > 0, let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: frameCount) else {
            XCTFail("Unable to allocate AVAudioPCMBuffer for say output")
            return []
        }
        try audioFile.read(into: buffer)
        guard let channelData = buffer.floatChannelData else {
            XCTFail("say buffer has no float channel data")
            return []
        }
        let raw = Array(UnsafeBufferPointer(start: channelData[0], count: Int(buffer.frameLength)))
        let rate = buffer.format.sampleRate
        if abs(rate - 16000) < 1.0 && buffer.format.channelCount == 1 {
            return raw
        }
        // Resample non-16k mono fallback to 16 kHz mono.
        let resampler = StreamingPCM16kResampler()
        let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        guard let monoBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(raw.count)) else { return raw }
        monoBuf.frameLength = AVAudioFrameCount(raw.count)
        raw.withUnsafeBufferPointer { src in
            monoBuf.floatChannelData![0].update(from: src.baseAddress!, count: raw.count)
        }
        return resampler.convert(monoBuf)
    }

    func testStreamingModelFilesPresentAndRecognizerLoads() throws {
        let dir = modelsDir()
        let modelDir = StreamingOnlineASR.modelDirectory(modelsDir: dir)
        let fm = FileManager.default
        for name in [StreamingOnlineASR.encoderFile, StreamingOnlineASR.decoderFile, StreamingOnlineASR.joinerFile, StreamingOnlineASR.tokensFile] {
            let p = (modelDir as NSString).appendingPathComponent(name)
            guard fm.fileExists(atPath: p) else {
                throw XCTSkip("Streaming model file missing: \(p)")
            }
        }

        let serialQueue = DispatchQueue(label: "qwendive.voice.streaming.test.load", qos: .userInitiated)
        let loaded = serialQueue.sync { () -> Bool in
            let asr = StreamingOnlineASR(modelsDir: dir)
            return asr.ensureLoadedOnQueue()
        }
        XCTAssertTrue(loaded, "OnlineRecognizer failed to initialize from int8 bilingual model")
    }

    func testStreamingASREmitsGrowingPartialsAndFinalOnSaySpeech() throws {
        let dir = modelsDir()
        guard FileManager.default.fileExists(atPath: StreamingOnlineASR.modelDirectory(modelsDir: dir)) else {
            throw XCTSkip("Streaming model directory missing")
        }
        let wavPath = "/tmp/qd_streaming_asr_\(UUID().uuidString).wav"
        defer { try? FileManager.default.removeItem(atPath: wavPath) }

        let samples = try synthesizeSpeech16k(text: targetPhrase, toWavPath: wavPath)
        XCTAssertGreaterThan(samples.count, 16000, "Expected more than 1s of speech samples")
        print("[QD-STREAM] synthesized samples=\(samples.count) durationSec=\(String(format: "%.3f", Double(samples.count) / 16000.0))")

        // Run all sherpa calls serially on one dedicated serial queue.
        let serialQueue = DispatchQueue(label: "qwendive.voice.streaming.test.feed", qos: .userInitiated)
        var partialEvents: [(chunk: Int, audioTime: Double, text: String)] = []
        var earlyAbortTexts: [String] = []
        var finalText = ""
        var clearEventsAfterFinal = 0

        serialQueue.sync {
            let controller = StreamingPartialController(modelsDir: dir)
            guard controller.ensureLoadedOnQueue() else { return }

            var chunkIndex = 0
            var offset = 0
            while offset + 512 <= samples.count {
                let frame = Array(samples[offset..<(offset + 512)])
                offset += 512
                chunkIndex += 1
                // Simulated real-time audio clock (32 ms per frame): deterministic 120 ms throttle.
                let simulatedNow = CFAbsoluteTime(Double(chunkIndex) * 0.032)
                controller.processChunkOnQueue(
                    frame,
                    now: simulatedNow,
                    onPartialText: { text in
                        partialEvents.append((chunkIndex, simulatedNow, text))
                    },
                    onEarlyAbortText: { text in
                        earlyAbortTexts.append(text)
                    }
                )
            }
            // Handle any tail samples padded to 512.
            if offset < samples.count {
                var tail = Array(samples[offset...])
                tail.append(contentsOf: [Float](repeating: 0, count: 512 - tail.count))
                chunkIndex += 1
                let simulatedNow = CFAbsoluteTime(Double(chunkIndex) * 0.032)
                controller.processChunkOnQueue(
                    tail,
                    now: simulatedNow,
                    onPartialText: { text in
                        partialEvents.append((chunkIndex, simulatedNow, text))
                    }
                )
            }

            let partialCountBeforeFlush = partialEvents.count
            finalText = controller.flushFinalOnQueue()

            // Verify Core clear-caption contract helper emits a single empty string.
            controller.completeUtteranceAfterFinalOnQueue { text in
                if text.isEmpty { clearEventsAfterFinal += 1 }
            }

            print("[QD-STREAM] totalChunks=\(chunkIndex) partialCallbackCount=\(partialCountBeforeFlush) earlyAbortCount=\(earlyAbortTexts.count) clearEvents=\(clearEventsAfterFinal)")
            for (idx, ev) in partialEvents.enumerated() {
                print(String(format: "[QD-STREAM] partial[%d] chunk=%d t=%.3fs text='%@'", idx, ev.chunk, ev.audioTime, ev.text))
            }
            print("[QD-STREAM] finalText='\(finalText)'")
        }

        XCTAssertGreaterThanOrEqual(partialEvents.count, 2, "Expected at least 2 distinct non-empty streaming partial callbacks before final")
        let distinctTexts = Set(partialEvents.map { $0.text })
        XCTAssertGreaterThanOrEqual(distinctTexts.count, 2, "Partial texts should differ as more speech arrives")
        XCTAssertTrue(partialEvents.allSatisfy { !$0.text.isEmpty })

        // Verify evolution/growth: some later partial has >= characters and differs from an earlier one.
        var foundGrowthOrEvolution = false
        for i in 0..<partialEvents.count {
            for j in (i + 1)..<partialEvents.count where partialEvents[j].chunk > partialEvents[i].chunk {
                if partialEvents[j].text.count >= partialEvents[i].text.count && partialEvents[j].text != partialEvents[i].text {
                    foundGrowthOrEvolution = true
                    break
                }
            }
            if foundGrowthOrEvolution { break }
        }
        XCTAssertTrue(foundGrowthOrEvolution, "Expected partial text to grow or evolve across chunks")
        XCTAssertEqual(earlyAbortTexts.count, partialEvents.count, "Early-abort path should receive the same streaming partials")
        XCTAssertEqual(clearEventsAfterFinal, 1, "completeUtteranceAfterFinal should emit empty clear callback once")

        XCTAssertFalse(finalText.isEmpty, "Final streaming text should not be empty")
        let keywords = ["你好", "搜索", "跳舞", "视频"]
        let matched = keywords.filter { finalText.contains($0) }
        print("[QD-STREAM] matchedKeywords=\(matched.count)/\(keywords.count) -> \(matched)")
        XCTAssertGreaterThanOrEqual(matched.count, 2, "Final streaming text should capture gist of spoken phrase, got: \(finalText)")
    }

    func testVoiceLevelSmootherSineAndSilence() {
        var smoother = VoiceLevelSmoother()
        let amp: Double = 0.3
        let freq: Double = 440.0
        var activeLevels: [Float] = []
        for frameIdx in 0..<20 {
            var frame = [Float](repeating: 0, count: 512)
            for i in 0..<512 {
                let t = Double(frameIdx * 512 + i) / 16000.0
                frame[i] = Float(sin(2.0 * Double.pi * freq * t) * amp)
            }
            activeLevels.append(smoother.processFrame(frame))
        }
        let silentLevels = (0..<30).map { _ -> Float in
            smoother.processFrame([Float](repeating: 0, count: 512))
        }

        XCTAssertTrue(activeLevels.allSatisfy { $0 >= 0 && $0 <= 1 && $0.isFinite })
        XCTAssertTrue(silentLevels.allSatisfy { $0 >= 0 && $0 <= 1 && $0.isFinite })
        let firstActive = activeLevels.first ?? 0
        let lastActive = activeLevels.last ?? 0
        let after5Silent = silentLevels[4]
        let finalSilent = silentLevels.last ?? 1
        XCTAssertGreaterThan(firstActive, 0.1, "Attack should be fast on first 32ms frame")
        XCTAssertGreaterThan(lastActive, 0.1, "Sine level should stay well above 0.1")
        XCTAssertLessThan(finalSilent, 0.01, "Silence should decay close to 0")
        for k in 1..<silentLevels.count {
            XCTAssertLessThanOrEqual(silentLevels[k], silentLevels[k - 1] + 1e-6, "Release should be monotonic without input")
        }
        XCTAssertEqual(VoiceLevelSmoother.targetLevel(forRms: 0), 0)
        XCTAssertLessThanOrEqual(VoiceLevelSmoother.targetLevel(forRms: 10), 1.0)
        print(String(format: "[QD-LEVEL] firstActive=%.4f lastActive=%.4f after5Silent=%.4f finalSilent=%.4f", firstActive, lastActive, after5Silent, finalSilent))
    }

    func testResamplerHandlesVoiceProcessingFormatsAndChanges() {
        let resampler = StreamingPCM16kResampler()

        // Feed consecutive 1024-frame tap buffers on the SAME resampler across format switches,
        // simulating real microphone tap delivery and VoiceProcessingIO format changes.
        func feedTapStream(label: String, format: AVAudioFormat, taps: Int) -> (total: Int, expected: Double, minRms: Float) {
            var total = 0
            var phase = 0
            var minRms: Float = 10
            for t in 0..<taps {
                let n: AVAudioFrameCount = 1024
                let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
                b.frameLength = n
                for i in 0..<Int(n) {
                    let v = sin(2.0 * Double.pi * 440.0 * Double(phase) / format.sampleRate) * 0.25
                    phase += 1
                    if format.commonFormat == .pcmFormatInt16 {
                        b.int16ChannelData![0][i] = Int16(v * 32767.0)
                    } else {
                        for ch in 0..<Int(format.channelCount) {
                            b.floatChannelData![ch][i] = Float(v)
                        }
                    }
                }
                let out = resampler.convert(b)
                total += out.count
                if t > 0 { minRms = min(minRms, OnDeviceVoiceEngine.rms(out)) }
            }
            let expected = Double(1024 * taps) / format.sampleRate * 16000.0
            print("[QD-RESAMPLE] \(label) taps=\(taps) totalOut=\(total) expected=\(String(format: "%.1f", expected)) diff=\(String(format: "%.1f", Double(total) - expected)) minChunkRms=\(String(format: "%.4f", minRms))")
            XCTAssertLessThan(abs(Double(total) - expected), 40.0, "\(label) cumulative sample count should track 16 kHz without drift")
            XCTAssertGreaterThan(minRms, 0.05, "\(label) every tap chunk should preserve signal energy")
            return (total, expected, minRms)
        }

        let mono48Fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
        let stereo48Fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
        let int44Fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44100, channels: 1, interleaved: false)!

        _ = feedTapStream(label: "48kMono", format: mono48Fmt, taps: 20)
        _ = feedTapStream(label: "48kStereo", format: stereo48Fmt, taps: 20)
        _ = feedTapStream(label: "44.1kInt16Mono", format: int44Fmt, taps: 20)
    }

    func testVoiceProcessingToggleAndGatePolicyWithoutMicrophone() {
        let services = MacPlatformServices(modelsDir: nil)
        services.setRealtimeHooks(onPartialText: { _ in }, onVoiceLevel: { _ in })

        services.setVoiceProcessingEnabled(true)
        XCTAssertTrue(services.isVoiceProcessingEnabledForTesting)
        services.setVoiceProcessingEnabled(false)
        XCTAssertFalse(services.isVoiceProcessingEnabledForTesting)

        // Inspect soft/hard gate decision on listener directly without opening mic hardware.
        let engine = OnDeviceVoiceEngine(modelsDir: modelsDir())
        let listener = StreamingDuplexListener(voiceEngine: engine, modelsDir: modelsDir())

        listener.setMicrophoneGateMuted(true)
        XCTAssertTrue(listener.isHardGateMutedForTesting(), "AEC off: gateMuted should hard-mute mic frames")

        listener.setVoiceProcessingEnabled(true)
        XCTAssertTrue(listener.isVoiceProcessingEnabledForTesting())
        XCTAssertFalse(listener.isHardGateMutedForTesting(), "AEC on: gateMuted must degrade to soft gate (frames kept for barge-in)")

        listener.setMicrophoneGateMuted(false)
        XCTAssertFalse(listener.isHardGateMutedForTesting())
        listener.setMicrophoneGateMuted(true)
        XCTAssertFalse(listener.isHardGateMutedForTesting())

        listener.setVoiceProcessingEnabled(false)
        XCTAssertFalse(listener.isVoiceProcessingEnabledForTesting())
        XCTAssertTrue(listener.isHardGateMutedForTesting(), "Turning AEC back off while muted restores hard gate")

        // Stopping when never started must be safe and emit UI reset hooks.
        var clearedPartial = false
        var zeroLevelSeen = false
        let exp = expectation(description: "stop hooks emitted")
        listener.setRealtimeHooks(
            onPartialText: { t in if t.isEmpty { clearedPartial = true; exp.fulfill() } },
            onVoiceLevel: { v in if v == 0 { zeroLevelSeen = true } }
        )
        listener.stopListening()
        wait(for: [exp], timeout: 1.0)
        XCTAssertTrue(clearedPartial)
        XCTAssertTrue(zeroLevelSeen)
        listener.setMicrophoneGateMuted(false)
    }
}
