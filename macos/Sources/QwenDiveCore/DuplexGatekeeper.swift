import Foundation

/// Pure-logic rules for full-duplex partial uplink throttling, voice-level throttling and interrupt intent.
/// Mutating throttle methods are confined to SessionEngine.sessionQueue; classifiers are stateless static funcs.
struct DuplexGatekeeper {
    static let partialUploadMinInterval: TimeInterval = 0.180
    static let partialUploadMinChars = 2
    static let voiceLevelMinInterval: TimeInterval = 0.065
    static let earlyStopCooldown: TimeInterval = 1.0
    static let stopPhraseMaxChars = 10
    static let interruptDedupWindow: TimeInterval = 1.5

    // Strong stop commands still match when trailing words are already present in a partial.
    static let strongStopKeywords: [String] = [
        "停一下", "停下", "停止", "立刻停", "别动", "别点", "暂停", "取消", "算了",
        "别说了", "别讲", "打住", "停下来", "先停", "闭嘴", "等一下", "等下",
    ]

    // Clear steering corrections while speaking, e.g. "不是，换一个".
    static let correctionPrefixes: [String] = ["不是", "不对"]
    static let correctionKeywords: [String] = ["换一个", "换个", "换成", "重来", "别这样", "不要这个", "不是这个"]

    private static let timeEpsilon: TimeInterval = 1e-9

    private var lastPartialSentText = ""
    private var lastPartialSentTime: TimeInterval = -1000
    private var lastVoiceLevelTime: TimeInterval = -1000
    private var lastEarlyStopTime: TimeInterval = -1000

    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isStopCommand(_ text: String) -> Bool {
        let t = normalized(text)
        guard !t.isEmpty else { return false }
        if strongStopKeywords.contains(where: { t.contains($0) }) { return true }
        return t.count <= stopPhraseMaxChars && TextProcessing.isAbortPhrase(t)
    }

    static func isInterruptIntent(_ text: String) -> Bool {
        if isStopCommand(text) { return true }
        let t = normalized(text)
        guard !t.isEmpty else { return false }
        if correctionPrefixes.contains(where: { t.hasPrefix($0) }) { return true }
        return correctionKeywords.contains(where: { t.contains($0) })
    }

    static func shouldInterruptDuringPlayback(text: String, voiceprintPass: Bool) -> Bool {
        guard voiceprintPass else { return false }
        return isInterruptIntent(text)
    }

    mutating func shouldSendLocalPartial(text: String, now: TimeInterval) -> Bool {
        let t = Self.normalized(text)
        guard t.count >= Self.partialUploadMinChars else { return false }
        guard TextProcessing.containsCJKOrAlnum(t) else { return false }
        guard t != lastPartialSentText else { return false }
        guard now - lastPartialSentTime >= Self.partialUploadMinInterval - Self.timeEpsilon else { return false }
        lastPartialSentText = t
        lastPartialSentTime = now
        return true
    }

    mutating func shouldForwardVoiceLevel(now: TimeInterval) -> Bool {
        guard now - lastVoiceLevelTime >= Self.voiceLevelMinInterval - Self.timeEpsilon else { return false }
        lastVoiceLevelTime = now
        return true
    }

    mutating func shouldTriggerEarlyStop(now: TimeInterval) -> Bool {
        guard now - lastEarlyStopTime >= Self.earlyStopCooldown - Self.timeEpsilon else { return false }
        lastEarlyStopTime = now
        return true
    }

    mutating func reset() {
        lastPartialSentText = ""
        lastPartialSentTime = -1000
        lastVoiceLevelTime = -1000
        lastEarlyStopTime = -1000
    }
}
