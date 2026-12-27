import Foundation

// Direct Swift port of client/edge_audio.py text cleaning and server/approval.py voice_decision.
public enum TextProcessing {
    public static let nonSpeechAED: Set<String> = ["BGM", "Laughter", "Cough", "Applause", "Sneeze", "Cry"]
    public static let hallucinationExact: Set<String> = [
        "谢谢观看", "感谢观看", "请订阅", "字幕由", "谢谢大家", "thankyouforwatching",
    ]
    public static let abortWords: [String] = [
        "停一下", "暂停", "立刻停", "别动", "别点", "停止", "取消", "我操", "算了", "停下", "停止修改",
    ]

    private static let homophoneRules: [(pattern: String, replacement: String)] = [
        ("sky\\s*代|斯凯代|思凯代|死开代", "Skydive"),
        ("qwen\\s*代|千问代", "QwenDive"),
        ("ge\\s*他\\s*hub|给特哈布|给它哈布|git\\s*哈布|给特\\s*hub|基特哈布", "GitHub"),
        ("anti\\s*gravity|ant\\s*gravity|安\\s*gravity", "Antigravity"),
        ("vs\\s*扣的|vs\\s*考的|v\\s*s\\s*code", "VS Code"),
        ("pyython|派森|拍森", "Python"),
        ("chorme|克罗姆", "Chrome"),
    ]

    public static func normalizeTechHomophones(_ text: String) -> String {
        var s = text
        for rule in homophoneRules {
            s = s.replacingOccurrences(of: rule.pattern, with: rule.replacement, options: [.regularExpression, .caseInsensitive])
        }
        return s
    }

    private static func nonWordStripped(_ text: String) -> String {
        // Python: re.sub(r"[\W_]+", "", text) keeps Unicode letters & digits.
        return text.replacingOccurrences(of: "[^\\p{L}\\p{N}]+", with: "", options: .regularExpression)
    }

    public static func isJunkText(_ text: String) -> Bool {
        let cleaned = nonWordStripped(text).lowercased()
        if cleaned.isEmpty { return true }
        let chars = Array(cleaned)
        if chars.count >= 5 {
            var run = 1
            for i in 1..<chars.count {
                if chars[i] == chars[i - 1] {
                    run += 1
                    if run >= 5 { return true }
                } else {
                    run = 1
                }
            }
        }
        if chars.count >= 4 && Set(chars).count <= 1 { return true }
        return hallucinationExact.contains(cleaned)
    }

    public static func containsNonZhEnScripts(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) { return true }
        }
        return false
    }

    private static func stripNonZhEnScripts(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) { continue }
            out.append(scalar)
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func containsCJKOrAlnum(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) { return true }
            if v >= 65 && v <= 90 || v >= 97 && v <= 122 || v >= 48 && v <= 57 { return true }
        }
        return false
    }

    // Mirrors edge_audio.py parse_sensevoice_output (lines 77-91).
    public static func extractTags(_ raw: String) -> (tags: [String], clean: String) {
        var tags: [String] = []
        var clean = ""
        var cursor = raw.startIndex
        while cursor < raw.endIndex {
            if let openRange = raw.range(of: "<|", range: cursor..<raw.endIndex), openRange.lowerBound == cursor {
                let afterOpen = openRange.upperBound
                if let closeRange = raw.range(of: "|>", range: afterOpen..<raw.endIndex) {
                    let inner = String(raw[afterOpen..<closeRange.lowerBound])
                    if !inner.isEmpty && !inner.contains("|") {
                        tags.append(inner)
                        cursor = closeRange.upperBound
                        continue
                    }
                }
            }
            clean.append(raw[cursor])
            cursor = raw.index(after: cursor)
        }
        return (tags, clean.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // Full equivalent of LocalSenseVoiceEngine post-processing (edge_audio.py:343-364).
    public static func processSenseVoice(
        rawText: String,
        langField: String = "",
        emotionField: String = "",
        eventField: String = "",
        asrMs: Double = 0,
        rmsPeak: Double = 0,
        embedding: [Float] = []
    ) -> EdgeTranscriptInfo {
        let parsed = extractTags(rawText)
        var lang = "zh"
        var emotion = "NEUTRAL"
        var aed: [String] = []
        let emotions: Set<String> = ["NEUTRAL", "HAPPY", "SAD", "ANGRY", "FEARFUL", "DISGUSTED", "SURPRISED", "EMO_UNKNOWN"]
        let events: Set<String> = ["Speech", "BGM", "Laughter", "Cough", "Applause", "Sneeze", "Cry", "Event_UNK"]
        for t in parsed.tags {
            let tl = t.lowercased()
            if ["zh", "en", "yue", "ja", "ko", "nospeech"].contains(tl) { lang = tl }
            else if emotions.contains(t.uppercased()) { emotion = t.uppercased() }
            else if events.contains(t) { aed.append(t) }
        }
        let lf = langField.trimmingCharacters(in: CharacterSet(charactersIn: "<>|")).lowercased()
        let ef = emotionField.trimmingCharacters(in: CharacterSet(charactersIn: "<>|")).uppercased()
        let evf = eventField.trimmingCharacters(in: CharacterSet(charactersIn: "<>|"))
        if !lf.isEmpty { lang = lf }
        if !ef.isEmpty { emotion = ef }
        if !evf.isEmpty && !aed.contains(evf) { aed.append(evf) }

        var clean = parsed.clean
        if containsNonZhEnScripts(clean) { clean = stripNonZhEnScripts(clean) }
        if (lang == "ja" || lang == "ko") && !containsCJKOrAlnum(clean) { clean = "" }
        if !clean.isEmpty { clean = normalizeTechHomophones(clean) }

        let nonSpeech = (lang == "nospeech") || (aed.contains(where: { nonSpeechAED.contains($0) }) && nonWordStripped(clean).count <= 4)
        if isJunkText(clean) { clean = "" }

        return EdgeTranscriptInfo(
            text: clean, lang: lang, emotion: emotion, aedTags: aed,
            asrMs: asrMs, rmsPeak: rmsPeak, embedding: embedding, isNonSpeechEvent: nonSpeech
        )
    }

    public static func isAbortPhrase(_ text: String) -> Bool {
        if abortWords.contains(where: { text.contains($0) }) { return true }
        return false
    }

    // Exact port of server/approval.py voice_decision.
    public static func voiceDecision(_ text: String) -> Bool? {
        let trimmedChars = CharacterSet(charactersIn: " \t\r\n。！.!，,")
        let reply = text.lowercased().trimmingCharacters(in: trimmedChars)
        let yesSet: Set<String> = ["确认", "确认执行", "批准", "同意", "执行", "可以", "行", "好", "好的", "ok", "yes"]
        if yesSet.contains(reply) { return true }
        if reply == "no" || reply == "cancel" { return false }
        for word in ["取消", "拒绝", "不要", "停", "算了", "不行", "不同意", "不可以", "别执行", "不执行"] {
            if reply.contains(word) { return false }
        }
        return nil
    }
}
