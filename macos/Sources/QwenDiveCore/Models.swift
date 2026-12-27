import Foundation

public struct UIAElement: Equatable {
    public var id: Int; public var t: String; public var n: String; public var x: Int; public var y: Int
    public init(id: Int, t: String, n: String, x: Int, y: Int) {
        self.id = id; self.t = t; self.n = n; self.x = x; self.y = y
    }
    public func toJSONObject() -> [String: Any] { ["id": id, "t": t, "n": n, "x": x, "y": y] }
}

public struct WinContext: Equatable {
    public var screenW: Int; public var screenH: Int; public var foregroundTitle: String
    public var openWindows: [String]; public var cursorXY: [Int]
    public var uia: [UIAElement]?; public var platform: String?; public var coordWarning: String?
    public init(screenW: Int = 1920, screenH: Int = 1080, foregroundTitle: String = "", openWindows: [String] = [], cursorXY: [Int] = [0, 0], uia: [UIAElement]? = nil, platform: String? = "macos", coordWarning: String? = nil) {
        self.screenW = screenW; self.screenH = screenH; self.foregroundTitle = foregroundTitle
        self.openWindows = openWindows; self.cursorXY = cursorXY; self.uia = uia; self.platform = platform; self.coordWarning = coordWarning
    }
    public func toJSONObject() -> [String: Any] {
        var d: [String: Any] = [
            "screen_w": screenW, "screen_h": screenH, "foreground_title": foregroundTitle,
            "open_windows": Array(openWindows.prefix(14)),
            "cursor_xy": cursorXY.count >= 2 ? Array(cursorXY.prefix(2)) : [0, 0],
        ]
        if let uia { d["uia"] = uia.prefix(32).map { $0.toJSONObject() } }
        if let platform { d["platform"] = platform }
        if let coordWarning { d["coord_warning"] = coordWarning }
        return d
    }
}

public struct ExecAction: Equatable {
    public var act: String; public var app: String?; public var x: Int?; public var y: Int?
    public var text: String?; public var title: String?; public var clear: Bool?
    public var pressEnter: Bool?; public var clickFirst: Bool?; public var keys: [String]?
    public var dy: Int?; public var ms: Int?; public var circle: Bool?; public var durationMs: Int?
    public var cmd: String?; public var query: String?; public var minutes: Double?; public var label: String?
    public init(act: String, app: String? = nil, x: Int? = nil, y: Int? = nil, text: String? = nil, title: String? = nil, clear: Bool? = nil, pressEnter: Bool? = nil, clickFirst: Bool? = nil, keys: [String]? = nil, dy: Int? = nil, ms: Int? = nil, circle: Bool? = nil, durationMs: Int? = nil, cmd: String? = nil, query: String? = nil, minutes: Double? = nil, label: String? = nil) {
        self.act = act; self.app = app; self.x = x; self.y = y; self.text = text; self.title = title
        self.clear = clear; self.pressEnter = pressEnter; self.clickFirst = clickFirst; self.keys = keys
        self.dy = dy; self.ms = ms; self.circle = circle; self.durationMs = durationMs
        self.cmd = cmd; self.query = query; self.minutes = minutes; self.label = label
    }
    public static func from(jsonObject j: [String: Any]) -> ExecAction? {
        guard let act = JSONCoerce.string(j["act"]), !act.isEmpty else { return nil }
        return ExecAction(
            act: act, app: JSONCoerce.string(j["app"]), x: JSONCoerce.int(j["x"]), y: JSONCoerce.int(j["y"]),
            text: JSONCoerce.string(j["text"]), title: JSONCoerce.string(j["title"]), clear: JSONCoerce.bool(j["clear"]),
            pressEnter: JSONCoerce.bool(j["press_enter"]), clickFirst: JSONCoerce.bool(j["click_first"]),
            keys: (j["keys"] as? [Any])?.compactMap { JSONCoerce.string($0) }, dy: JSONCoerce.int(j["dy"]),
            ms: JSONCoerce.int(j["ms"]), circle: JSONCoerce.bool(j["circle"]), durationMs: JSONCoerce.int(j["duration_ms"]),
            cmd: JSONCoerce.string(j["cmd"]), query: JSONCoerce.string(j["query"]),
            minutes: JSONCoerce.double(j["minutes"]), label: JSONCoerce.string(j["label"])
        )
    }
}

/// Type-sound JSON coercions: never confuses CFBoolean with Int/Double/String, rejects NaN/Inf and invalid bool strings.
public enum JSONCoerce {
    private static func isCFBool(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }
    public static func string(_ v: Any?) -> String? {
        guard let v, !(v is NSNull) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber, !isCFBool(n) { return n.stringValue }
        return nil
    }
    public static func int(_ v: Any?) -> Int? {
        guard let v, !(v is NSNull) else { return nil }
        if let n = v as? NSNumber {
            guard !isCFBool(n) else { return nil }
            let d = n.doubleValue
            guard d.isFinite, d >= Double(Int.min), d <= Double(Int.max) else { return nil }
            return Int(d)
        }
        if let i = v as? Int { return i }
        if let s = v as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }
    public static func double(_ v: Any?) -> Double? {
        guard let v, !(v is NSNull) else { return nil }
        if let n = v as? NSNumber {
            guard !isCFBool(n) else { return nil }
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let d = v as? Double { return d.isFinite ? d : nil }
        if let s = v as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)), d.isFinite { return d }
        return nil
    }
    public static func bool(_ v: Any?) -> Bool? {
        guard let v, !(v is NSNull) else { return nil }
        if let n = v as? NSNumber {
            if isCFBool(n) { return n.boolValue }
            let i = n.intValue
            return (i == 0 || i == 1) && n.doubleValue == Double(i) ? (i == 1) : nil
        }
        if let b = v as? Bool { return b }
        if let s = v as? String {
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }
}

public enum OutgoingMessage {
    case config(safetyMode: String?, listenMode: String?, annotateOnly: Bool?, ttsEngine: String?, voiceKey: String?, platform: String)
    case localTranscript(uttId: String, text: String, asrMs: Double, aedTags: [String], emotion: String, voiceprintScore: Double?, voiceprintZone: String, rmsPeak: Double, winCtx: WinContext, memoryRecent: [String], drawOverlayBase64: String?)
    case winCtx(WinContext)
    case frame(imageBase64: String, winCtx: WinContext?)
    case execResult(reqId: String, result: ExecBatchResult)
    case ttsState(playing: Bool)
    case manualBargeIn
    case textInput(text: String)
    case localPartial(text: String)
    case approvalDecision(approved: Bool)

    public func jsonObject() -> [String: Any] {
        switch self {
        case let .config(sm, lm, ao, te, vk, plat):
            var d: [String: Any] = ["type": "config", "platform": plat]
            if let sm { d["safety_mode"] = sm }; if let lm { d["listen_mode"] = lm }
            if let ao { d["annotate_only"] = ao }; if let te { d["tts_engine"] = te }; if let vk { d["voice_key"] = vk }
            return d
        case let .localTranscript(id, text, asrMs, aed, emo, vpScore, vpZone, rms, wc, mem, draw):
            var d: [String: Any] = [
                "type": "local_transcript", "utt_id": id, "text": text, "asr_ms": round(asrMs * 10) / 10,
                "aed_tags": aed, "emotion": emo, "voiceprint_score": vpScore ?? NSNull(),
                "voiceprint_zone": vpZone, "rms_peak": round(rms * 10000) / 10000,
                "win_ctx": wc.toJSONObject(), "memory_recent": mem,
            ]
            if let draw { d["draw_overlay_b64"] = draw }
            return d
        case .winCtx(let c): return ["type": "win_ctx", "win_ctx": c.toJSONObject()]
        case let .frame(b64, wc):
            var d: [String: Any] = ["type": "frame", "image_b64": b64]
            if let wc { d["win_ctx"] = wc.toJSONObject() }
            return d
        case let .execResult(reqId, res):
            var d: [String: Any] = ["type": "exec_result", "req_id": reqId, "ok": res.ok, "detail": res.detail, "memory_notes": res.memoryNotes]
            if let wc = res.winContext { d["win_ctx"] = wc.toJSONObject() }
            if let err = res.error { d["error"] = err }
            return d
        case .ttsState(let p): return ["type": "tts_state", "playing": p]
        case .manualBargeIn: return ["type": "manual_barge_in"]
        case .textInput(let t): return ["type": "text_input", "text": t]
        case .localPartial(let t): return ["type": "local_partial", "text": t]
        case .approvalDecision(let a): return ["type": "approval_decision", "approved": a]
        }
    }
    public func jsonData() throws -> Data { try JSONSerialization.data(withJSONObject: jsonObject(), options: []) }
}

public enum BinaryFrameCodec {
    public static func keyframe(jpegData: Data, width: Int, height: Int) -> Data {
        var data = Data(capacity: 5 + jpegData.count)
        let w = UInt16(clamping: max(0, width)), h = UInt16(clamping: max(0, height))
        data.append(contentsOf: [0x01, UInt8(w >> 8), UInt8(w & 0xFF), UInt8(h >> 8), UInt8(h & 0xFF)])
        data.append(jpegData)
        return data
    }
}

public enum ServerEvent: Equatable {
    case ready(session: String), state(state: String, caption: String)
    case transcriptFinal(text: String, turnId: Int?), transcriptPartial(text: String)
    case speakText(turnId: Int, text: String), ttsAudio(mime: String, audioBase64: String, text: String, turnId: Int)
    case annotate(x: Int, y: Int, label: String, kind: String, durationMs: Int)
    case callout(x: Int, y: Int, title: String, text: String, circle: Bool, durationMs: Int)
    case execBatch(reqId: String, mode: String, actions: [ExecAction])
    case approvalRequest(summary: String, sensitive: Bool), approvalClosed
    case bargeIn(turnId: Int, reason: String), captureNow
    case steeringAck(text: String), queued(text: String, queueLen: Int)
    case ignored(text: String, reason: String, llmMs: Double), commandConfirmed(uttId: String)
    case unknown(type: String)

    public static func parse(jsonData: Data) throws -> ServerEvent {
        guard let obj = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return .unknown(type: "non_object") }
        return parse(jsonObject: obj)
    }
    public static func parse(jsonObject d: [String: Any]) -> ServerEvent {
        let t = JSONCoerce.string(d["type"]) ?? ""
        switch t {
        case "ready": return .ready(session: JSONCoerce.string(d["session"]) ?? "")
        case "state": return .state(state: JSONCoerce.string(d["state"]) ?? "listening", caption: JSONCoerce.string(d["caption"]) ?? "")
        case "transcript_final": return .transcriptFinal(text: JSONCoerce.string(d["text"]) ?? "", turnId: JSONCoerce.int(d["turn_id"]))
        case "transcript_partial": return .transcriptPartial(text: JSONCoerce.string(d["text"]) ?? "")
        case "speak_text": return .speakText(turnId: JSONCoerce.int(d["turn_id"]) ?? 0, text: JSONCoerce.string(d["text"]) ?? "")
        case "tts_audio": return .ttsAudio(mime: JSONCoerce.string(d["mime"]) ?? "audio/mpeg", audioBase64: JSONCoerce.string(d["audio_b64"]) ?? "", text: JSONCoerce.string(d["text"]) ?? "", turnId: JSONCoerce.int(d["turn_id"]) ?? 0)
        case "annotate": return .annotate(x: JSONCoerce.int(d["x"]) ?? 500, y: JSONCoerce.int(d["y"]) ?? 500, label: JSONCoerce.string(d["label"]) ?? "", kind: JSONCoerce.string(d["kind"]) ?? "circle", durationMs: JSONCoerce.int(d["duration_ms"]) ?? 2800)
        case "callout": return .callout(x: JSONCoerce.int(d["x"]) ?? 500, y: JSONCoerce.int(d["y"]) ?? 500, title: JSONCoerce.string(d["title"]) ?? "QwenDive", text: JSONCoerce.string(d["text"]) ?? "", circle: JSONCoerce.bool(d["circle"]) ?? true, durationMs: JSONCoerce.int(d["duration_ms"]) ?? 14000)
        case "exec_batch":
            let reqId = JSONCoerce.string(d["req_id"]) ?? String(UUID().uuidString.prefix(10))
            let rawActs = d["actions"] as? [[String: Any]] ?? []
            return .execBatch(reqId: reqId, mode: JSONCoerce.string(d["mode"]) ?? "fast", actions: rawActs.compactMap { ExecAction.from(jsonObject: $0) })
        case "approval_request": return .approvalRequest(summary: JSONCoerce.string(d["summary"]) ?? "敏感操作", sensitive: JSONCoerce.bool(d["sensitive"]) ?? true)
        case "approval_closed": return .approvalClosed
        case "barge_in": return .bargeIn(turnId: JSONCoerce.int(d["turn_id"]) ?? 0, reason: JSONCoerce.string(d["reason"]) ?? "user_esc")
        case "capture_now": return .captureNow
        case "steering_ack": return .steeringAck(text: JSONCoerce.string(d["text"]) ?? "")
        case "queued": return .queued(text: JSONCoerce.string(d["text"]) ?? "", queueLen: JSONCoerce.int(d["queue_len"]) ?? 1)
        case "ignored": return .ignored(text: JSONCoerce.string(d["text"]) ?? "", reason: JSONCoerce.string(d["reason"]) ?? "旁白", llmMs: JSONCoerce.double(d["llm_ms"]) ?? 0)
        case "command_confirmed": return .commandConfirmed(uttId: JSONCoerce.string(d["utt_id"]) ?? "")
        default: return .unknown(type: t)
        }
    }
}

public struct AppConfig: Equatable {
    public var serverURL: String; public var token: String; public var modelsDir: String
    public var safetyMode: String; public var listenMode: String
    public var voiceReplyEnabled: Bool; public var voiceprintEnabled: Bool; public var annotateOnly: Bool
    public var hotkeyRedPen: String; public var ttsVoice: String; public var certFingerprintSHA256: String

    public init(serverURL: String = "wss://192.168.31.50:8151/ws/skydive-native", token: String = "", modelsDir: String = "", safetyMode: String = "smart", listenMode: String = "smart", voiceReplyEnabled: Bool = false, voiceprintEnabled: Bool = true, annotateOnly: Bool = false, hotkeyRedPen: String = "option+d", ttsVoice: String = "zh-CN", certFingerprintSHA256: String = "") {
        self.serverURL = serverURL; self.token = token; self.modelsDir = modelsDir
        self.safetyMode = safetyMode; self.listenMode = listenMode; self.voiceReplyEnabled = voiceReplyEnabled
        self.voiceprintEnabled = voiceprintEnabled; self.annotateOnly = annotateOnly
        self.hotkeyRedPen = hotkeyRedPen; self.ttsVoice = ttsVoice; self.certFingerprintSHA256 = certFingerprintSHA256
    }
    public static func defaultConfigURL() -> URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".qwendive/config.json") }
    public static func defaultModelsDir() -> String { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".qwendive/models").path }

    public static func load(from path: String? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) -> AppConfig {
        var c = AppConfig(modelsDir: defaultModelsDir())
        let url = path.map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) } ?? defaultConfigURL()
        if let data = try? Data(contentsOf: url), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let v = JSONCoerce.string(o["server_url"]), !v.isEmpty { c.serverURL = v }
            if let v = JSONCoerce.string(o["token"]), !v.isEmpty { c.token = v }
            if let v = JSONCoerce.string(o["models_dir"]), !v.isEmpty { c.modelsDir = v }
            if let v = JSONCoerce.string(o["safety_mode"]), !v.isEmpty { c.safetyMode = v }
            if let v = JSONCoerce.string(o["listen_mode"]), !v.isEmpty { c.listenMode = v }
            if let v = JSONCoerce.bool(o["voice_reply_enabled"]) { c.voiceReplyEnabled = v }
            if let v = JSONCoerce.bool(o["voiceprint_enabled"]) { c.voiceprintEnabled = v }
            if let v = JSONCoerce.bool(o["annotate_only"]) { c.annotateOnly = v }
            if let v = JSONCoerce.string(o["hotkey_red_pen"]), !v.isEmpty { c.hotkeyRedPen = v }
            if let v = JSONCoerce.string(o["tts_voice"]), !v.isEmpty { c.ttsVoice = v }
            if let v = JSONCoerce.string(o["cert_fingerprint_sha256"]), !v.isEmpty { c.certFingerprintSHA256 = v }
        }
        if let v = environment["QWENDIVE_SERVER"], !v.isEmpty { c.serverURL = v }
        if let v = environment["QWENDIVE_TOKEN"], !v.isEmpty { c.token = v }
        if let v = environment["QWENDIVE_MODELS_DIR"], !v.isEmpty { c.modelsDir = v }
        c.modelsDir = NSString(string: c.modelsDir).expandingTildeInPath
        return c
    }

    public func save(to path: String? = nil) throws {
        let url = path.map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) } ?? Self.defaultConfigURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var d: [String: Any] = [
            "server_url": serverURL, "token": token, "models_dir": modelsDir, "safety_mode": safetyMode,
            "listen_mode": listenMode, "voice_reply_enabled": voiceReplyEnabled, "voiceprint_enabled": voiceprintEnabled,
            "annotate_only": annotateOnly, "hotkey_red_pen": hotkeyRedPen, "tts_voice": ttsVoice,
        ]
        if !certFingerprintSHA256.isEmpty { d["cert_fingerprint_sha256"] = certFingerprintSHA256 }
        try JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public struct EdgeTranscriptInfo {
    public var text: String; public var lang: String; public var emotion: String; public var aedTags: [String]
    public var asrMs: Double; public var rmsPeak: Double; public var embedding: [Float]; public var isNonSpeechEvent: Bool
    public init(text: String = "", lang: String = "zh", emotion: String = "NEUTRAL", aedTags: [String] = [], asrMs: Double = 0, rmsPeak: Double = 0, embedding: [Float] = [], isNonSpeechEvent: Bool = false) {
        self.text = text; self.lang = lang; self.emotion = emotion; self.aedTags = aedTags
        self.asrMs = asrMs; self.rmsPeak = rmsPeak; self.embedding = embedding; self.isNonSpeechEvent = isNonSpeechEvent
    }
}

public enum LocalShortcutAction: Equatable {
    case openApp(name: String), openURL(String), webSearch(engine: String, query: String)
    case volume(delta: Int), muteToggle, mediaKey(key: String), hotkey(keys: [String]), scroll(dy: Int), screenshot
    public var summary: String {
        switch self {
        case .openApp(let n): return "打开应用: \(n)"
        case .openURL(let u): return "打开链接: \(u)"
        case .webSearch(let e, let q): return "搜索(\(e)): \(q)"
        case .volume(let d): return "音量 \(d >= 0 ? "+" : "")\(d)"
        case .muteToggle: return "静音切换"
        case .mediaKey(let k): return "媒体键 \(k)"
        case .hotkey(let ks): return "快捷键 \(ks.joined(separator: "+"))"
        case .scroll(let dy): return "滚屏 \(dy)"
        case .screenshot: return "截图"
        }
    }
}
