import Foundation

/// High-speed zero-recompile text cleaning, SenseVoice tag extraction, and approval parsing.
public enum TextProcessing {
    public static let nonSpeechAED: Set<String> = ["BGM", "Laughter", "Cough", "Applause", "Sneeze", "Cry"]
    public static let hallucinationExact: Set<String> = ["谢谢观看", "感谢观看", "请订阅", "字幕由", "谢谢大家", "thankyouforwatching"]
    public static let abortWords: [String] = ["停一下", "暂停", "立刻停", "别动", "别点", "停止", "取消", "我操", "算了", "停下", "停止修改"]

    private static let langs: Set<String> = ["zh", "en", "yue", "ja", "ko", "nospeech"]
    private static let emotions: Set<String> = ["NEUTRAL", "HAPPY", "SAD", "ANGRY", "FEARFUL", "DISGUSTED", "SURPRISED", "EMO_UNKNOWN"]
    private static let events: Set<String> = ["Speech", "BGM", "Laughter", "Cough", "Applause", "Sneeze", "Cry", "Event_UNK"]
    private static let tagTrim = CharacterSet(charactersIn: "<>|")
    private static let yesSet: Set<String> = ["确认", "确认执行", "批准", "同意", "执行", "可以", "行", "好", "好的", "ok", "yes"]
    private static let noWords: [String] = ["取消", "拒绝", "不要", "停", "算了", "不行", "不同意", "不可以", "别执行", "不执行"]
    private static let noEnRegex = try! NSRegularExpression(pattern: "\\b(?:cancel|reject|abort|deny|refuse)\\b")
    private static let voiceTrim = CharacterSet(charactersIn: " \t\r\n。！.!，,")

    private static let homophoneRegexes: [(NSRegularExpression, String)] = [
        ("sky\\s*代|斯凯代|思凯代|死开代", "Skydive"),
        ("qwen\\s*代|千问代", "QwenDive"),
        ("ge\\s*他\\s*hub|给特哈布|给它哈布|git\\s*哈布|给特\\s*hub|基特哈布", "GitHub"),
        ("anti\\s*gravity|ant\\s*gravity|安\\s*gravity", "Antigravity"),
        ("vs\\s*扣的|vs\\s*考的|v\\s*s\\s*code", "VS Code"),
        ("pyython|派森|拍森", "Python"),
        ("chorme|克罗姆", "Chrome"),
    ].map { (try! NSRegularExpression(pattern: $0.0, options: [.caseInsensitive]), $0.1) }

    // Fast scalar check: skip all 7 regex passes (~50ns) when none of the trigger glyphs appear.
    @inline(__always)
    private static func mayHaveHomophone(_ text: String) -> Bool {
        for u in text.unicodeScalars {
            let v = u.value
            if v == 0x4EE3 || v == 0x5E03 || v == 0x6263 || v == 0x8003 || v == 0x68EE || v == 0x59C6
                || v == 0x65AF || v == 0x601D || v == 0x6B7B || v == 0x5343 || v == 0x7ED9 || v == 0x57FA || v == 0x5B89 { return true }
            if v == 0x73 || v == 0x53 || v == 0x71 || v == 0x51 || v == 0x67 || v == 0x47
                || v == 0x61 || v == 0x41 || v == 0x76 || v == 0x56 || v == 0x70 || v == 0x50 || v == 0x63 || v == 0x43 { return true }
        }
        return false
    }

    public static func normalizeTechHomophones(_ text: String) -> String {
        guard !text.isEmpty, mayHaveHomophone(text) else { return text }
        var s = text
        for (rx, repl) in homophoneRegexes {
            let ns = s as NSString
            let r = NSRange(location: 0, length: ns.length)
            if rx.firstMatch(in: s, options: [], range: r) != nil {
                s = rx.stringByReplacingMatches(in: s, options: [], range: r, withTemplate: repl)
            }
        }
        return s
    }

    @inline(__always)
    static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if (0x4E00...0x9FFF).contains(v) || (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) { return true }
        return scalar.properties.isAlphabetic || CharacterSet.decimalDigits.contains(scalar)
    }

    private static func nonWordStrippedLower(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for u in text.unicodeScalars where isWordScalar(u) {
            if u.value >= 65 && u.value <= 90 {
                out.append(Unicode.Scalar(u.value + 32)!)
            } else {
                out.append(u)
            }
        }
        return String(out)
    }

    public static func isJunkText(_ text: String) -> Bool {
        let cleaned = nonWordStrippedLower(text)
        if cleaned.isEmpty { return true }
        var run = 0, count = 0
        var prev: Character? = nil
        var allSame = true
        for ch in cleaned {
            count += 1
            if ch == prev {
                run += 1
                if run >= 5 { return true }
            } else {
                if prev != nil { allSame = false }
                prev = ch
                run = 1
            }
        }
        if count >= 4 && allSame { return true }
        return hallucinationExact.contains(cleaned)
    }

    public static func containsNonZhEnScripts(_ text: String) -> Bool {
        for u in text.unicodeScalars {
            let v = u.value
            if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) { return true }
        }
        return false
    }

    private static func stripNonZhEnScripts(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for u in text.unicodeScalars {
            let v = u.value
            if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) { continue }
            out.append(u)
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func containsCJKOrAlnum(_ text: String) -> Bool {
        for u in text.unicodeScalars {
            let v = u.value
            if (0x4E00...0x9FFF).contains(v) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) { return true }
        }
        return false
    }

    public static func extractTags(_ raw: String) -> (tags: [String], clean: String) {
        guard raw.contains("<|") else { return ([], raw.trimmingCharacters(in: .whitespacesAndNewlines)) }
        var tags: [String] = []
        var clean = ""
        clean.reserveCapacity(raw.count)
        var cursor = raw.startIndex
        while cursor < raw.endIndex {
            if raw[cursor] == "<", let open = raw.range(of: "<|", range: cursor..<raw.endIndex), open.lowerBound == cursor,
               let close = raw.range(of: "|>", range: open.upperBound..<raw.endIndex) {
                let inner = raw[open.upperBound..<close.lowerBound]
                if !inner.isEmpty && !inner.contains("|") {
                    tags.append(String(inner))
                    cursor = close.upperBound
                    continue
                }
            }
            clean.append(raw[cursor])
            cursor = raw.index(after: cursor)
        }
        return (tags, clean.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func processSenseVoice(
        rawText: String, langField: String = "", emotionField: String = "", eventField: String = "",
        asrMs: Double = 0, rmsPeak: Double = 0, embedding: [Float] = []
    ) -> EdgeTranscriptInfo {
        let parsed = extractTags(rawText)
        var lang = "zh", emotion = "NEUTRAL", aed: [String] = []
        for t in parsed.tags {
            let tl = t.lowercased()
            if langs.contains(tl) { lang = tl }
            else if emotions.contains(t.uppercased()) { emotion = t.uppercased() }
            else if events.contains(t) { aed.append(t) }
        }
        let lf = langField.trimmingCharacters(in: tagTrim).lowercased()
        let ef = emotionField.trimmingCharacters(in: tagTrim).uppercased()
        let evf = eventField.trimmingCharacters(in: tagTrim)
        if !lf.isEmpty { lang = lf }; if !ef.isEmpty { emotion = ef }
        if !evf.isEmpty && !aed.contains(evf) { aed.append(evf) }

        var clean = parsed.clean
        if containsNonZhEnScripts(clean) { clean = stripNonZhEnScripts(clean) }
        if (lang == "ja" || lang == "ko") && !containsCJKOrAlnum(clean) { clean = "" }
        if !clean.isEmpty { clean = normalizeTechHomophones(clean) }

        let nonSpeech = lang == "nospeech" || (aed.contains(where: { nonSpeechAED.contains($0) }) && nonWordStrippedLower(clean).count <= 4)
        if isJunkText(clean) { clean = "" }
        return EdgeTranscriptInfo(text: clean, lang: lang, emotion: emotion, aedTags: aed, asrMs: asrMs, rmsPeak: rmsPeak, embedding: embedding, isNonSpeechEvent: nonSpeech)
    }

    public static func isAbortPhrase(_ text: String) -> Bool { abortWords.contains(where: { text.contains($0) }) }

    public static func voiceDecision(_ text: String) -> Bool? {
        let reply = text.lowercased().trimmingCharacters(in: voiceTrim)
        guard !reply.isEmpty else { return nil }
        if yesSet.contains(reply) { return true }
        if reply == "no" || noWords.contains(where: { reply.contains($0) }) { return false }
        let ns = reply as NSString
        if noEnRegex.firstMatch(in: reply, options: [], range: NSRange(location: 0, length: ns.length)) != nil { return false }
        return nil
    }
}
