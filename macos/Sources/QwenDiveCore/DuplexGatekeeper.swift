import Foundation

/// Pure-logic rules for full-duplex partial uplink throttling, voice-level throttling and interrupt intent.
struct DuplexGatekeeper {
    static let partialUploadMinInterval: TimeInterval = 0.180
    static let partialUploadMinChars = 2
    static let voiceLevelMinInterval: TimeInterval = 0.065
    static let earlyStopCooldown: TimeInterval = 1.0
    static let stopPhraseMaxChars = 10
    static let interruptDedupWindow: TimeInterval = 1.5
    private static let eps: TimeInterval = 1e-9

    static let strongStopKeywords = [
        "停一下", "停下", "停止", "立刻停", "别动", "别点", "暂停", "取消", "算了",
        "别说了", "别讲", "打住", "停下来", "先停", "闭嘴", "等一下", "等下",
    ]
    static let correctionPrefixes = ["不是", "不对"]
    static let correctionKeywords = ["换一个", "换个", "换成", "重来", "别这样", "不要这个", "不是这个"]

    private var lastPartialText = ""
    private var lastPartialTime: TimeInterval = -1000
    private var lastVoiceTime: TimeInterval = -1000
    private var lastEarlyStopTime: TimeInterval = -1000

    static func normalized(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func isStopCommand(_ text: String) -> Bool {
        let t = normalized(text)
        guard !t.isEmpty else { return false }
        return strongStopKeywords.contains(where: { t.contains($0) }) || (t.count <= stopPhraseMaxChars && TextProcessing.isAbortPhrase(t))
    }

    static func isInterruptIntent(_ text: String) -> Bool {
        let t = normalized(text)
        guard !t.isEmpty else { return false }
        return isStopCommand(t) || correctionPrefixes.contains(where: { t.hasPrefix($0) }) || correctionKeywords.contains(where: { t.contains($0) })
    }

    static func shouldInterruptDuringPlayback(text: String, voiceprintPass: Bool) -> Bool {
        voiceprintPass && isInterruptIntent(text)
    }

    mutating func shouldSendLocalPartial(text: String, now: TimeInterval) -> Bool {
        let t = Self.normalized(text)
        guard t.count >= Self.partialUploadMinChars, TextProcessing.containsCJKOrAlnum(t), t != lastPartialText,
              now - lastPartialTime >= Self.partialUploadMinInterval - Self.eps else { return false }
        lastPartialText = t; lastPartialTime = now
        return true
    }

    mutating func shouldForwardVoiceLevel(now: TimeInterval) -> Bool {
        guard now - lastVoiceTime >= Self.voiceLevelMinInterval - Self.eps else { return false }
        lastVoiceTime = now; return true
    }

    mutating func shouldTriggerEarlyStop(now: TimeInterval) -> Bool {
        guard now - lastEarlyStopTime >= Self.earlyStopCooldown - Self.eps else { return false }
        lastEarlyStopTime = now; return true
    }

    mutating func reset() {
        lastPartialText = ""; lastPartialTime = -1000; lastVoiceTime = -1000; lastEarlyStopTime = -1000
    }
}
