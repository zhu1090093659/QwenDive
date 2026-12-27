import Combine
import Foundation
import QwenDiveCore

struct LogEntry: Identifiable, Equatable {
    let id = UUID()
    let timeText: String
    let message: String

    var displayLine: String { "[" + timeText + "] " + message }
}

struct ApprovalInfo: Equatable {
    let summary: String
    let sensitive: Bool
    let expiresAt: Date
}

/// Main-thread published UI state shared by menu bar, HUD, console, and overlays.
final class AppState: ObservableObject {
    @Published var sessionActive: Bool = false
    @Published var socketConnected: Bool = false
    @Published var gatewayReady: Bool = false
    @Published var serverState: String = "sleeping"
    @Published var caption: String = "待唤醒"
    @Published var liveTranscript: String = ""
    @Published var voiceLevel: Float = 0
    @Published var voiceprintEnabled: Bool = true
    @Published var voiceprintStatus: String = ""
    @Published var listenMode: String = "smart"
    @Published var safetyMode: String = "smart"
    @Published var annotateOnly: Bool = false
    @Published var voiceReplyEnabled: Bool = false
    @Published var redPenMode: Bool = false
    @Published var showHeadUnit: Bool = true
    @Published var logs: [LogEntry] = []
    @Published var approval: ApprovalInfo? = nil

    let serverURLDisplay: String

    init(serverURLDisplay: String) {
        self.serverURLDisplay = serverURLDisplay
    }

    func appendLog(_ entry: LogEntry) {
        let work = { [weak self] in
            guard let self else { return }
            self.logs.append(entry)
            if self.logs.count > 300 {
                self.logs.removeFirst(self.logs.count - 300)
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func clearLogs() {
        if Thread.isMainThread { logs.removeAll() } else { DispatchQueue.main.async { [weak self] in self?.logs.removeAll() } }
    }

    func applySettings(_ s: UserSettings) {
        let work = { [weak self] in
            guard let self else { return }
            self.listenMode = s.listenMode
            self.safetyMode = s.safetyMode
            self.annotateOnly = s.annotateOnly
            self.voiceReplyEnabled = s.voiceReplyEnabled
            self.voiceprintEnabled = s.voiceprintEnabled
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    var statusTitle: String {
        switch serverState {
        case "sleeping": return sessionActive ? "聆听中" : "休眠"
        case "listening": return sessionActive ? "聆听中" : "待唤醒"
        case "acting": return "执行中"
        case "speaking": return "播报中"
        case "interrupted": return "已中断"
        case "idle": return sessionActive ? "聆听中" : "待唤醒"
        default: return sessionActive ? "聆听中" : "待唤醒"
        }
    }

    var statusSummaryText: String {
        let link: String
        if gatewayReady {
            link = "已连接服务器"
        } else if socketConnected {
            link = "正在握手"
        } else {
            link = "未连接服务器"
        }
        let mode = sessionActive ? statusTitle : "待唤醒"
        return "状态：" + mode + " · " + link
    }
}
