import Combine
import Foundation
import QwenDiveCore

struct LogEntry: Identifiable, Equatable {
    let id = UUID()
    let timeText: String
    let message: String
    var displayLine: String { "[\(timeText)] \(message)" }
}

struct ApprovalInfo: Equatable {
    let summary: String
    let sensitive: Bool
    let expiresAt: Date
}

final class AppState: ObservableObject {
    @Published var sessionActive = false
    @Published var socketConnected = false
    @Published var gatewayReady = false
    @Published var serverState = "sleeping"
    @Published var caption = "待唤醒"
    @Published var liveTranscript = ""
    @Published var voiceLevel: Float = 0
    @Published var voiceprintEnabled = true
    @Published var voiceprintStatus = ""
    @Published var listenMode = "smart"
    @Published var safetyMode = "smart"
    @Published var annotateOnly = false
    @Published var voiceReplyEnabled = false
    @Published var redPenMode = false
    @Published var showHeadUnit = true
    @Published var logs: [LogEntry] = []
    @Published var approval: ApprovalInfo?

    let serverURLDisplay: String

    init(serverURLDisplay: String) { self.serverURLDisplay = serverURLDisplay }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func appendLog(_ entry: LogEntry) {
        onMain { [weak self] in
            guard let self else { return }
            self.logs.append(entry)
            if self.logs.count > 300 { self.logs.removeFirst(self.logs.count - 300) }
        }
    }

    func clearLogs() { onMain { [weak self] in self?.logs.removeAll() } }

    func applySettings(_ s: UserSettings) {
        onMain { [weak self] in
            guard let self else { return }
            self.listenMode = s.listenMode; self.safetyMode = s.safetyMode
            self.annotateOnly = s.annotateOnly; self.voiceReplyEnabled = s.voiceReplyEnabled
            self.voiceprintEnabled = s.voiceprintEnabled
        }
    }

    var statusTitle: String {
        switch serverState {
        case "sleeping": return sessionActive ? "聆听中" : "休眠"
        case "acting": return "执行中"
        case "speaking": return "播报中"
        case "interrupted": return "已中断"
        default: return sessionActive ? "聆听中" : "待唤醒"
        }
    }

    var statusSummaryText: String {
        let link = gatewayReady ? "已连接服务器" : (socketConnected ? "正在握手" : "未连接服务器")
        return "状态：\(sessionActive ? statusTitle : "待唤醒") · \(link)"
    }
}
