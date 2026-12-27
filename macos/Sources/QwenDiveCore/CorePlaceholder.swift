import Foundation

public final class PlaceholderSessionEngine: SessionControlling {
    public var settings = UserSettings()
    public var callbacks = SessionUICallbacks()
    public private(set) var sessionActive = false
    public var redPenMode = false
    public init() {}
    public func start() {}; public func stop() {}
    public func setSessionActive(_ active: Bool) { sessionActive = active }
    public func setSafetyMode(_ mode: String) { settings.safetyMode = mode }
    public func setListenMode(_ mode: String) { settings.listenMode = mode }
    public func setAnnotateOnly(_ enabled: Bool) { settings.annotateOnly = enabled }
    public func setVoiceprintEnabled(_ enabled: Bool) { settings.voiceprintEnabled = enabled }
    public func setVoiceReplyEnabled(_ enabled: Bool) { settings.voiceReplyEnabled = enabled }
    public func resetVoiceprint() {}; public func triggerStop() {}; public func submitText(_ text: String) {}
    public func decideApproval(_ approved: Bool) {}; public func handleEscape() {}; public func toggleRedPen() {}
}
