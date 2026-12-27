import AVFoundation
import CoreGraphics
import Foundation
import XCTest
@testable import QwenDiveCore
@testable import QwenDivePlatform

final class BenchmarkAndAccuracyTests: XCTestCase {
    private struct BenchMetric: Encodable {
        let medianUs: Double
        let minUs: Double
        let opsPerSec: Double
        let iterations: Int
    }

    private struct CategoryResult: Encodable {
        let passed: Int
        let total: Int
        let accuracyPct: Double
        let failures: [String]
    }

    private struct SwiftBenchReport: Encodable {
        let speed: [String: BenchMetric]
        let totalPassed: Int
        let totalCases: Int
        let overallAccuracyPct: Double
        let byCategory: [String: CategoryResult]
    }

    private func measureMedianUs(iterations: Int, rounds: Int = 5, _ block: () -> Void) -> BenchMetric {
        block() // warmup
        var samples: [Double] = []
        samples.reserveCapacity(rounds)
        for _ in 0..<rounds {
            let t0 = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iterations {
                block()
            }
            let dtNs = DispatchTime.now().uptimeNanoseconds - t0
            samples.append(Double(dtNs) / 1000.0 / Double(iterations))
        }
        samples.sort()
        let med = samples[samples.count / 2]
        let minV = samples.first ?? med
        let ops = med > 0 ? (1_000_000.0 / med) : 0
        return BenchMetric(
            medianUs: (med * 1000).rounded() / 1000,
            minUs: (minV * 1000).rounded() / 1000,
            opsPerSec: (ops * 10).rounded() / 10,
            iterations: iterations
        )
    }

    func testRunSwiftBenchmarksAndAccuracy() throws {
        guard ProcessInfo.processInfo.environment["QWENDIVE_RUN_BENCH"] == "1" else {
            return
        }
        let reportOnly = ProcessInfo.processInfo.environment["QWENDIVE_BENCH_REPORT_ONLY"] == "1"
        var speed: [String: BenchMetric] = [:]

        // S1: TextProcessing.processSenseVoice (10 utterances per iter)
        let rawUtterances = [
            "<|zh|><|NEUTRAL|><|Speech|>帮我打开 ge 他 hub 查看 sky代 和 vs扣的 项目",
            "<|zh|><|HAPPY|><|Speech|>用 chorme 打开 qwen代 写点 pyython 代码",
            "<|zh|><|NEUTRAL|><|BGM|>啦啦",
            "<|zh|><|NEUTRAL|><|Speech|>帮我在哔哩哔哩搜一下小姐姐跳舞的视频",
            "<|en|><|NEUTRAL|><|Speech|>open anti gravity and run tests",
            "<|zh|><|NEUTRAL|><|Speech|>谢谢观看",
            "<|ja|><|NEUTRAL|><|Speech|>ありがとう打开浏览器",
            "<|zh|><|NEUTRAL|><|Speech|>啊啊啊啊啊啊啊",
            "<|zh|><|NEUTRAL|><|Speech|>请把当前页面截图保存一下",
            "<|zh|><|NEUTRAL|><|Speech|>停一下别动",
        ]
        speed["S1_text_process_10utt"] = measureMedianUs(iterations: 200) {
            for r in rawUtterances {
                _ = TextProcessing.processSenseVoice(rawText: r)
            }
        }

        // S2: WindowContextCollector.prioritizeUIA (120 candidates -> top 32)
        var candidates: [UIACandidate] = []
        for i in 0..<120 {
            let isAddr = (i == 0)
            let isBm = (i >= 1 && i <= 15)
            let isWeb = (i >= 20)
            let t = isAddr ? "Input" : (isBm ? "Combo" : (i % 11 == 0 ? "Input" : (i % 3 == 0 ? "Link" : "Btn")))
            candidates.append(UIACandidate(
                t: t,
                n: "   控件   名称\t第 \(i) 项   extra   ",
                cxNorm: (i * 37) % 1000,
                cyNorm: isAddr ? 42 : (isBm ? 95 : 150 + (i * 7) % 800),
                isInWebArea: isWeb,
                isBrowserAddressBar: isAddr,
                isBookmarkBar: isBm
            ))
        }
        speed["S2_prioritize_uia_120"] = measureMedianUs(iterations: 150) {
            _ = WindowContextCollector.prioritizeUIA(candidates)
        }

        // S3: ShortcutEngine.match (12 commands)
        let engine = ShortcutEngine()
        let shortcutInputs = [
            "帮我打开记事本一下吧",
            "千跃请帮我在b站搜索 swift async await",
            "把声音调大一点",
            "往下滑",
            "帮我复制一下",
            "刷新",
            "截屏",
            "用这个搜索框搜一下苹果",
            "请帮我打开谷歌浏览器",
            "帮我整理桌面上所有文件然后发邮件",
            "关闭标签页",
            "静音",
        ]
        speed["S3_shortcut_match_12"] = measureMedianUs(iterations: 150) {
            for s in shortcutInputs {
                _ = engine.match(s, annotateOnly: false)
            }
        }

        // S4: SessionEngine.isDismissPhrase (10 utterances)
        let dismissInputs = [
            "退下吧",
            "没事了，退下吧！",
            "不用你了，休息一下吧",
            "帮我打开浏览器",
            "退一下吧，不用你了",
            "继续帮我搜索",
            "休息吧",
            "退下，先休息",
            "今天天气不错",
            "好的，退下吧",
        ]
        speed["S4_dismiss_phrase_10"] = measureMedianUs(iterations: 200) {
            for s in dismissInputs {
                _ = SessionEngine.isDismissPhrase(s)
            }
        }

        // S5: VoiceprintProfile.evaluate (192-dim CAM++ vector, 100 evals)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("qd_bench_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let vpPath = tmpDir.appendingPathComponent("vp.json").path
        let vp = VoiceprintProfile(profilePath: vpPath)
        let emb1 = (0..<192).map { i -> Float in sin(Float(i) * 0.17) }
        let emb2 = (0..<192).map { i -> Float in sin(Float(i) * 0.17) + 0.05 * cos(Float(i) * 0.31) }
        let embQ = (0..<192).map { i -> Float in sin(Float(i) * 0.17) + 0.02 * cos(Float(i) * 0.11) }
        vp.stashCandidate(uttId: "u1", embedding: emb1)
        _ = vp.confirmOwnerUtterance("u1")
        vp.stashCandidate(uttId: "u2", embedding: emb2)
        _ = vp.confirmOwnerUtterance("u2")
        speed["S5_voiceprint_eval_100x192d"] = measureMedianUs(iterations: 20) {
            for _ in 0..<100 {
                _ = vp.evaluate(embedding: embQ)
            }
        }

        // S6: OnDeviceVoiceEngine.rms (1000 frames of 512 samples = 32s audio)
        let frame512 = (0..<512).map { i -> Float in sin(Float(i) * 0.23) * 0.1 }
        speed["S6_audio_rms_1000x512"] = measureMedianUs(iterations: 20) {
            var acc: Float = 0
            for _ in 0..<1000 {
                acc += OnDeviceVoiceEngine.rms(frame512)
            }
            precondition(acc >= 0)
        }

        // S7: MemoryStore record + search (populate 250 rows + 150 thumbs, then benchmark record & search)
        let dbPath = tmpDir.appendingPathComponent("mem.db").path
        let thumbDir = tmpDir.appendingPathComponent("thumbs").path
        let mem = MemoryStore(dbPath: dbPath, thumbDir: thumbDir)
        let dummyJpeg = Data(repeating: 0xAB, count: 2048)
        for i in 0..<250 {
            mem.record(
                fgWindow: "Google Chrome | 页面\(i)",
                userText: "帮我搜一下第\(i)个关键词",
                aiReply: "已搜索第\(i)项",
                actionsSummary: "open_app:url_\(i)",
                mode: "fast",
                thumbnailJPEG: i < 150 ? dummyJpeg : nil
            )
        }
        speed["S7_memory_record_with_thumb"] = measureMedianUs(iterations: 10, rounds: 5) {
            mem.record(
                fgWindow: "Safari | Apple",
                userText: "打开设置",
                aiReply: "好的",
                actionsSummary: "open_app",
                mode: "fast",
                thumbnailJPEG: dummyJpeg
            )
        }
        speed["S8_memory_search_250rows"] = measureMedianUs(iterations: 100, rounds: 5) {
            _ = mem.search(query: "第123个", minutesAgo: 60, limit: 5)
        }

        // S9: MacTextBatcher.batches + AppMapping.candidates
        let longMixed = String(repeating: "你好世界Hello🚀测试Swift异步编程", count: 10)
        speed["S9_text_batcher_and_app_map"] = measureMedianUs(iterations: 200) {
            _ = MacTextBatcher.batches(for: longMixed)
            _ = AppMapping.candidates(for: "谷歌浏览器")
            _ = AppMapping.candidates(for: "我的电脑")
            _ = AppMapping.candidates(for: "Visual Studio Code")
        }

        // S10: Audio drain framing using production FloatRingBuffer (O(1) circular ring vs baseline O(N) Array.removeFirst)
        let chunk1024 = [Float](repeating: 0.05, count: 1024)
        let seed16k = [Float](repeating: 0.01, count: 16384)
        speed["S10_audio_frame_drain_200chunks"] = measureMedianUs(iterations: 20) {
            var buf = FloatRingBuffer(capacity: 32768)
            var count = 0
            buf.append(contentsOf: seed16k)
            for _ in 0..<200 {
                buf.append(contentsOf: chunk1024)
                while buf.count >= 512 {
                    _ = buf.first ?? 0
                    buf.dropFirst(512)
                    count += 1
                }
            }
            precondition(count > 0)
        }

        // ===================== SWIFT ACCURACY EVALUATION (48 cases) =====================
        var categories: [String: [(String, Bool)]] = [:]

        // 1. Voiceprint & Numerics (8 cases)
        let vpCheck = VoiceprintProfile(profilePath: tmpDir.appendingPathComponent("vp_acc.json").path)
        let baseV = [Float](repeating: 1.0, count: 16)
        vpCheck.stashCandidate(uttId: "a", embedding: baseV)
        _ = vpCheck.confirmOwnerUtterance("a")
        vpCheck.stashCandidate(uttId: "b", embedding: baseV)
        _ = vpCheck.confirmOwnerUtterance("b")
        let infEval = vpCheck.evaluate(embedding: [Float.infinity] + [Float](repeating: 0, count: 15))
        let nanEval = vpCheck.evaluate(embedding: [Float.nan] + [Float](repeating: 0, count: 15))
        let dimEval = vpCheck.evaluate(embedding: [1.0, 0.0]) // mismatched dimension (2 vs 16)
        let ownerEval = vpCheck.evaluate(embedding: baseV)
        let antipodalVP = VoiceprintProfile(profilePath: tmpDir.appendingPathComponent("vp_anti.json").path)
        antipodalVP.stashCandidate(uttId: "x1", embedding: [1, 0, 0, 0])
        _ = antipodalVP.confirmOwnerUtterance("x1")
        antipodalVP.stashCandidate(uttId: "x2", embedding: [-1, 0, 0, 0])
        let antiConfirm = antipodalVP.confirmOwnerUtterance("x2")
        let infVP = VoiceprintProfile(profilePath: tmpDir.appendingPathComponent("vp_inf.json").path)
        infVP.stashCandidate(uttId: "i1", embedding: [Float.infinity, 1.0])
        _ = infVP.confirmOwnerUtterance("i1")
        infVP.stashCandidate(uttId: "i2", embedding: [Float.infinity, 1.0])
        _ = infVP.confirmOwnerUtterance("i2")
        let infOwnerEval = infVP.evaluate(embedding: [1.0, 1.0])

        categories["Swift_Voiceprint"] = [
            ("owner_passes_with_finite_score", ownerEval.pass && ownerEval.zone == "owner" && (ownerEval.score ?? -9).isFinite),
            ("inf_input_never_produces_nan_score", !(infEval.score?.isNaN ?? false) && infEval.zone == "uncalibrated"),
            ("nan_input_never_produces_nan_score", !(nanEval.score?.isNaN ?? false) && nanEval.zone == "uncalibrated"),
            ("dim_mismatch_rejected_not_partial_dot", dimEval.zone != "owner"),
            ("antipodal_seeds_do_not_lock_broken_profile", !antiConfirm),
            ("inf_seed_cannot_poison_owner_profile", infOwnerEval.zone != "stranger" && !(infOwnerEval.score?.isNaN ?? false)),
            ("rms_empty_is_zero", OnDeviceVoiceEngine.rms([]) == 0),
            ("rms_finite_on_normal_wave", OnDeviceVoiceEngine.rms(frame512).isFinite && OnDeviceVoiceEngine.rms(frame512) > 0),
        ]

        // 2. Shortcut & URL & TextProcessing Accuracy (14 cases)
        let eng = ShortcutEngine()
        let spaceSearch = eng.match("谷歌搜 swift async await", annotateOnly: false)
        let refreshAct = eng.match("刷新", annotateOnly: false)
        let pctURL = AppMapping.percentEncodedURLString(from: "https://www.baidu.com/s?wd=C++ 100% 教程")
        let pctParsed = URL(string: pctURL)
        let alreadyEncoded = AppMapping.percentEncodedURLString(from: "https://example.com/s?q=%E4%BD%A0%E5%A5%BD")
        let voiceCancel = TextProcessing.voiceDecision("please cancel")
        let homophone = TextProcessing.normalizeTechHomophones("打开 ge 他 hub 和 vs扣的")
        categories["Swift_Shortcut_URL_Text"] = [
            ("english_search_preserves_spaces", spaceSearch == .webSearch(engine: "google", query: "swift async await")),
            ("macos_refresh_uses_cmd_r", refreshAct == .hotkey(keys: ["cmd", "r"])),
            ("annotate_only_blocks_shortcuts", eng.match("打开计算器", annotateOnly: true) == nil),
            ("page_box_skips_shortcut", eng.match("用这个搜索框搜苹果", annotateOnly: false) == nil),
            ("raw_percent_in_url_encoded_valid", pctParsed != nil && pctURL.contains("100%25")),
            ("existing_pct_encoding_preserved", alreadyEncoded == "https://example.com/s?q=%E4%BD%A0%E5%A5%BD"),
            ("voice_decision_please_cancel_false", voiceCancel == false),
            ("voice_decision_confirm_true", TextProcessing.voiceDecision("确认执行。") == true),
            ("homophone_github_vscode", homophone.contains("GitHub") && homophone.contains("VS Code")),
            ("junk_repeated_chars", TextProcessing.isJunkText("啊啊啊啊啊") == true),
            ("non_junk_normal_cmd", TextProcessing.isJunkText("打开备忘录") == false),
            ("extract_tags_strip_sensevoice", TextProcessing.extractTags("<|zh|><|Speech|>你好").clean == "你好"),
            ("dismiss_multi_clause", SessionEngine.isDismissPhrase("没事了，退下吧！") == true),
            ("dismiss_false_on_action", SessionEngine.isDismissPhrase("退下并打开终端") == false),
        ]

        // 3. Coords, Geometry, Models & JSONCoerce Accuracy (14 cases)
        let maxPt = MacCoords.safeClickPoint(x: 1000, y: 1000, screenW: 1440, screenH: 900)
        let minPt = MacCoords.safeClickPoint(x: -50, y: -50, screenW: 1440, screenH: 900)
        let nanGeo = WindowContextCollector.isGeometryMismatched(axW: 1000, axH: 800, cgW: Double.nan, cgH: 800)
        let negGeo = WindowContextCollector.isGeometryMismatched(axW: 1000, axH: 800, cgW: -10, cgH: 800)
        let boolAsInt = JSONCoerce.int(NSNumber(value: true))
        let boolAsDouble = JSONCoerce.double(NSNumber(value: false))
        let garbageBool = JSONCoerce.bool("banana")
        let falseStrBool = JSONCoerce.bool("false")
        let trueStrBool = JSONCoerce.bool("true")
        let nanAsInt = JSONCoerce.int(NSNumber(value: Double.nan))
        let infAsDouble = JSONCoerce.double(NSNumber(value: Double.infinity))
        let validUIA = WindowContextCollector.prioritizeUIA(candidates)
        let idsSequential = validUIA.enumerated().allSatisfy { $0.element.id == $0.offset + 1 }
        let coordsClamped = validUIA.allSatisfy { (0...1000).contains($0.x) && (0...1000).contains($0.y) }

        categories["Swift_Coords_Models"] = [
            ("max_norm_1000_inside_screen_bounds", maxPt.0 < 1440 && maxPt.1 < 900),
            ("neg_norm_clamped_to_zero", minPt.0 == 0 && minPt.1 == 0),
            ("scroll_sign_down_negative", MacCoords.scrollWheel1(forDY: -400) < 0),
            ("scroll_sign_up_positive", MacCoords.scrollWheel1(forDY: 400) > 0),
            ("scroll_small_nonzero_stays_nonzero", MacCoords.scrollWheel1(forDY: -1) == -1 && MacCoords.scrollWheel1(forDY: 1) == 1),
            ("geometry_nan_treated_as_mismatched", nanGeo == true),
            ("geometry_neg_treated_as_mismatched", negGeo == true),
            ("json_coerce_bool_not_int", boolAsInt == nil),
            ("json_coerce_bool_not_double", boolAsDouble == nil),
            ("json_coerce_garbage_str_not_false", garbageBool == nil),
            ("json_coerce_false_str_is_false", falseStrBool == false),
            ("json_coerce_true_str_is_true", trueStrBool == true),
            ("json_coerce_nan_inf_rejected", nanAsInt == nil && infAsDouble == nil),
            ("uia_ids_sequential_and_clamped", validUIA.count <= 32 && idsSequential && coordsClamped),
        ]

        // 4. MemoryStore & SessionEngine Safety Accuracy (12 cases)
        let memEsc = MemoryStore(dbPath: tmpDir.appendingPathComponent("mem_esc.db").path, thumbDir: tmpDir.appendingPathComponent("t_esc").path)
        memEsc.record(fgWindow: "Safari", userText: "普通查询一", aiReply: "答一", actionsSummary: "", mode: "qa", thumbnailJPEG: nil)
        memEsc.record(fgWindow: "Safari", userText: "进度100%完成", aiReply: "答二", actionsSummary: "", mode: "qa", thumbnailJPEG: nil)
        let pctHits = memEsc.search(query: "%", minutesAgo: nil, limit: 10)
        let underscoreHits = memEsc.search(query: "_", minutesAgo: nil, limit: 10)

        // Test SessionEngine open_app + click target transition bug & appNamesMatch precision
        let mockT = BenchMockTransport()
        let mockP = BenchMockPlatform()
        mockP.currentFG = "Safari | Apple"
        mockP.onOpenApp = { app in
            mockP.currentFG = "\(app) | Main"
            return "open:\(app)"
        }
        let sess = SessionEngine(config: AppConfig(), transport: mockT, platform: mockP)
        sess.start()
        sess.submitText("打开计算器并点击")
        Thread.sleep(forTimeInterval: 0.05)
        mockT.emit(.execBatch(reqId: "r1", mode: "fast", actions: [
            ExecAction(act: "open_app", app: "Calculator"),
            ExecAction(act: "click", x: 500, y: 500),
        ]))
        let deadline = Date().addingTimeInterval(2.0)
        while mockT.lastExecOK == nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let openThenClickOK = (mockT.lastExecOK == true)
        sess.stop()

        // Test TypeInputPlanner focus guard + clear backspace focus verification
        let nonInputPlan = TypeInputPlanner.makePlan(
            text: "hello", x: 500, y: 500, clickFirst: true, clear: true, pressEnter: true,
            screenW: 1440, screenH: 900, checkFocus: { ("AXGroup", false) }
        )
        let clearPlan = TypeInputPlanner.makePlan(
            text: "hello", x: 500, y: 500, clickFirst: true, clear: true, pressEnter: true,
            screenW: 1440, screenH: 900, checkFocus: { ("AXTextField", false) }
        )
        let clearHasVerifyBeforeBackspace: Bool = {
            guard case .success(let steps) = clearPlan,
                  let bsIdx = steps.firstIndex(of: .backspace) else { return false }
            return bsIdx > 0 && steps[bsIdx - 1] == .verifyFocus
        }()
        let codeMatchesXcode: Bool = {
            // Mirror checking SessionEngine.appNamesMatch via foreground mismatch on Code -> Xcode
            let mt = BenchMockTransport()
            let mp = BenchMockPlatform()
            mp.currentFG = "Code | main.swift"
            let se = SessionEngine(config: AppConfig(), transport: mt, platform: mp)
            se.start()
            se.submitText("点一下按钮")
            Thread.sleep(forTimeInterval: 0.05)
            mp.currentFG = "Xcode | Project"
            mt.emit(.execBatch(reqId: "r2", mode: "fast", actions: [ExecAction(act: "click", x: 300, y: 300)]))
            let dl = Date().addingTimeInterval(2.0)
            while mt.lastExecOK == nil && Date() < dl {
                Thread.sleep(forTimeInterval: 0.02)
            }
            let blocked = (mt.lastExecOK == false)
            se.stop()
            return blocked
        }()

        // Empty open_app must fail cleanly
        let performer = PhysicalActionPerformer()
        let emptyOpenFailed: Bool = {
            do {
                _ = try performer.execute(ExecAction(act: "open_app", app: ""), abortFlag: { false })
                return false
            } catch {
                return true
            }
        }()

        categories["Swift_Memory_Session_Safety"] = [
            ("memory_like_percent_escaped", pctHits.count == 1 && pctHits.first?.userText.contains("100%") == true),
            ("memory_like_underscore_escaped", underscoreHits.isEmpty),
            ("session_open_app_then_click_allowed", openThenClickOK),
            ("session_code_does_not_match_xcode", codeMatchesXcode),
            ("type_non_input_focus_rejected", { if case .failure = nonInputPlan { return true }; return false }()),
            ("type_clear_verifies_focus_before_backspace", clearHasVerifyBeforeBackspace),
            ("empty_open_app_throws_error", emptyOpenFailed),
            ("duplex_stop_command_detected", DuplexGatekeeper.isStopCommand("停一下") == true),
            ("duplex_interrupt_requires_vp_pass", DuplexGatekeeper.shouldInterruptDuringPlayback(text: "停一下", voiceprintPass: false) == false),
            ("duplex_interrupt_allows_vp_pass", DuplexGatekeeper.shouldInterruptDuringPlayback(text: "不是，换一个", voiceprintPass: true) == true),
            ("ax_press_denies_text_field", PhysicalActionPerformer.isAXPressAllowedRole("AXTextField") == false),
            ("ax_press_allows_button", PhysicalActionPerformer.isAXPressAllowedRole("AXButton") == true),
        ]

        var byCat: [String: CategoryResult] = [:]
        var totalPass = 0
        var totalCases = 0
        for (cat, items) in categories.sorted(by: { $0.key < $1.key }) {
            let p = items.filter { $0.1 }.count
            let n = items.count
            totalPass += p
            totalCases += n
            let fails = items.filter { !$0.1 }.map { $0.0 }
            byCat[cat] = CategoryResult(
                passed: p,
                total: n,
                accuracyPct: n > 0 ? ((Double(p) * 1000.0 / Double(n)).rounded() / 10.0) : 0,
                failures: fails
            )
        }
        let overallPct = totalCases > 0 ? ((Double(totalPass) * 1000.0 / Double(totalCases)).rounded() / 10.0) : 0
        let report = SwiftBenchReport(
            speed: speed,
            totalPassed: totalPass,
            totalCases: totalCases,
            overallAccuracyPct: overallPct,
            byCategory: byCat
        )

        print("=== SWIFT SPEED BENCHMARKS ===")
        for k in speed.keys.sorted() {
            if let v = speed[k] {
                print(String(format: "  %-34s  median=%10.2f us  (%10.1f ops/s)", (k as NSString).utf8String!, v.medianUs, v.opsPerSec))
            }
        }
        print("=== SWIFT ACCURACY: \(totalPass)/\(totalCases) (\(overallPct)%) ===")
        for k in byCat.keys.sorted() {
            if let v = byCat[k] {
                let failStr = v.failures.isEmpty ? "" : "  FAILS=\(v.failures)"
                print("  \(k): \(v.passed)/\(v.total) (\(v.accuracyPct)%)\(failStr)")
            }
        }

        if let outPath = ProcessInfo.processInfo.environment["QWENDIVE_BENCH_OUT"], !outPath.isEmpty {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(report)
            try data.write(to: URL(fileURLWithPath: outPath))
        }

        if !reportOnly {
            XCTAssertEqual(totalPass, totalCases, "Swift accuracy failures: \(byCat.values.flatMap { $0.failures })")
        }
    }
}

private final class BenchMockTransport: TransportBridge {
    var onEvent: ((ServerEvent) -> Void)?
    var onConnectionState: ((Bool, String) -> Void)?
    private let lock = NSLock()
    private var _lastExecOK: Bool?
    var lastExecOK: Bool? { lock.lock(); defer { lock.unlock() }; return _lastExecOK }

    func connect() {}
    func disconnect() {}
    func send(_ message: OutgoingMessage) {
        if case .execResult(_, let res) = message {
            lock.lock()
            _lastExecOK = res.ok
            lock.unlock()
        }
    }
    func sendBinaryKeyframe(_ data: Data) {}
    func emit(_ event: ServerEvent) { onEvent?(event) }
}

private final class BenchMockPlatform: PlatformServices {
    var currentFG = "Safari | Apple"
    var onOpenApp: ((String) -> String)?
    func captureWindowContext(includeUIA: Bool) -> WinContext {
        WinContext(screenW: 1440, screenH: 900, foregroundTitle: currentFG)
    }
    func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult? {
        ScreenshotResult(jpegData: Data([0xFF, 0xD8, 0xFF]), base64: "/9j/", width: 1440, height: 900)
    }
    func executeAction(_ action: ExecAction, abortFlag: () -> Bool) throws -> String {
        if action.act == "open_app", let app = action.app, let fn = onOpenApp {
            return fn(app)
        }
        return "\(action.act)_ok"
    }
}
