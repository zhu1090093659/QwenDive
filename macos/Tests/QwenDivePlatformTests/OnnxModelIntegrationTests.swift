import Foundation
import XCTest
import QwenDiveCore
@testable import QwenDivePlatform

final class OnnxModelIntegrationTests: XCTestCase {

    private func makeSine(freq: Double, seconds: Double, sampleRate: Int = 16000, amplitude: Double = 0.2) -> [Float] {
        let count = Int(seconds * Double(sampleRate))
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            out[i] = Float(sin(2.0 * Double.pi * freq * t) * amplitude)
        }
        return out
    }

    private func l2Norm(_ v: [Float]) -> Double {
        var s = 0.0
        for x in v { s += Double(x) * Double(x) }
        return s.squareRoot()
    }

    private func dot(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count else { return 0 }
        var s = 0.0
        for i in 0..<a.count { s += Double(a[i]) * Double(b[i]) }
        return s
    }

    func testRealOnnxModelsLoadAndRunInference() throws {
        let dir = AppConfig.defaultModelsDir()
        let fm = FileManager.default
        let vadPath = (dir as NSString).appendingPathComponent("silero_vad.onnx")
        let spkPath = (dir as NSString).appendingPathComponent("3dspeaker_campplus.onnx")
        let asrModel = (dir as NSString).appendingPathComponent("sense-voice-int8/model.int8.onnx")
        let asrTokens = (dir as NSString).appendingPathComponent("sense-voice-int8/tokens.txt")

        for p in [vadPath, spkPath, asrModel, asrTokens] where !fm.fileExists(atPath: p) {
            throw XCTSkip("Model file not present on this machine: \(p)")
        }

        // Also verify default MacPlatformServices construction is non-blocking (lazy model loading).
        let initStart = CFAbsoluteTimeGetCurrent()
        let services = MacPlatformServices(modelsDir: nil)
        let initMs = (CFAbsoluteTimeGetCurrent() - initStart) * 1000.0
        XCTAssertNotNil(services)
        XCTAssertLessThan(initMs, 2000.0, "init must not synchronously load 228MB ASR model")
        print(String(format: "[QD-ONNX] MacPlatformServices init ms=%.2f", initMs))

        var engine: OnDeviceVoiceEngine? = OnDeviceVoiceEngine(modelsDir: dir)
        guard let eng = engine else { return XCTFail("engine nil") }

        // 1. Silero VAD initialization + frame-by-frame inference.
        let status = eng.ensureModelsLoadedSync()
        XCTAssertTrue(status.vadReady, "Silero VAD failed to initialize")
        print("[QD-ONNX] VAD ready=\(status.vadReady)")

        var vadFrames: [[Float]] = []
        for _ in 0..<10 { vadFrames.append([Float](repeating: 0, count: 512)) }
        let sine512 = Array(makeSine(freq: 440, seconds: 0.64).prefix(512 * 20))
        for i in stride(from: 0, to: sine512.count, by: 512) {
            vadFrames.append(Array(sine512[i..<(i + 512)]))
        }
        let vadResults = eng.runVADFramesForTesting(vadFrames)
        XCTAssertEqual(vadResults.count, vadFrames.count)
        let speechFlagCount = vadResults.filter { $0 }.count
        print("[QD-ONNX] VAD inference ran frames=\(vadResults.count) speechFlagged=\(speechFlagCount) firstSilenceFlag=\(vadResults.first ?? true)")

        // 2. CAM++ speaker embedding extraction (192-dim on 3D-Speaker CAM++, check actual dim & stability).
        XCTAssertTrue(status.speakerReady, "CAM++ extractor failed to initialize")
        XCTAssertGreaterThan(status.speakerDim, 0)
        let sine440 = makeSine(freq: 440, seconds: 1.0, amplitude: 0.2)
        let sine300 = makeSine(freq: 300, seconds: 1.0, amplitude: 0.2)

        let emb1 = eng.computeSpeakerEmbeddingSync(samples: sine440)
        let emb2 = eng.computeSpeakerEmbeddingSync(samples: sine300)
        XCTAssertFalse(emb1.isEmpty, "CAM++ returned empty embedding for 1s signal")
        XCTAssertFalse(emb2.isEmpty, "CAM++ returned empty embedding for second signal")
        XCTAssertEqual(emb1.count, status.speakerDim)
        XCTAssertEqual(emb2.count, status.speakerDim)
        XCTAssertTrue(emb1.allSatisfy { $0.isFinite && !$0.isNaN })
        XCTAssertTrue(emb2.allSatisfy { $0.isFinite && !$0.isNaN })

        let norm1 = l2Norm(emb1)
        let norm2 = l2Norm(emb2)
        let cosine = dot(emb1, emb2) / max(1e-9, norm1 * norm2)
        XCTAssertLessThan(abs(norm1 - 1.0), 1e-3, "pipeline embedding should be L2-normalised like Python")
        XCTAssertLessThan(abs(norm2 - 1.0), 1e-3)
        XCTAssertTrue(cosine.isFinite && cosine >= -1.001 && cosine <= 1.001)
        print(String(format: "[QD-ONNX] CAM++ dim=%d extractorDim=%d norm1=%.4f norm2=%.4f cosine(440Hz,300Hz)=%.4f allFinite=true", emb1.count, status.speakerDim, norm1, norm2, cosine))

        // 3. SenseVoice ASR model load + real decode pass.
        XCTAssertTrue(status.asrReady, "SenseVoice recognizer failed to initialize")
        guard let raw = eng.transcribeSync(samples: sine440) else {
            return XCTFail("SenseVoice decode returned nil")
        }
        XCTAssertGreaterThanOrEqual(raw.asrMs, 0)
        let processed = TextProcessing.processSenseVoice(
            rawText: raw.text,
            langField: raw.lang,
            emotionField: raw.emotion,
            eventField: raw.event,
            asrMs: raw.asrMs,
            rmsPeak: 0.2,
            embedding: emb1
        )
        XCTAssertEqual(processed.embedding.count, emb1.count)
        XCTAssertEqual(processed.rmsPeak, 0.2, accuracy: 1e-6)
        print(String(format: "[QD-ONNX] SenseVoice decode ok=true asrMs=%.1f lang=%@ emotion=%@ event=%@ rawTextLen=%d text='%@' processedNonSpeech=%d", raw.asrMs, raw.lang, raw.emotion, raw.event, raw.text.count, raw.text, processed.isNonSpeechEvent ? 1 : 0))

        // 4. Release model references at end of test.
        engine = nil
        print("[QD-ONNX] released model references")
    }
}