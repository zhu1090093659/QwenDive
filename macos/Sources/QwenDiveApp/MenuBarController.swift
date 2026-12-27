import AppKit
import Combine
import Foundation
import QwenDiveCore

final class MenuBarController: NSObject, NSMenuDelegate {
    struct Actions {
        var onToggleActive: () -> Void
        var onPromptText: () -> Void
        var onListenMode: (String) -> Void
        var onSafetyMode: (String) -> Void
        var onAnnotateOnly: (Bool) -> Void
        var onVoiceReply: (Bool) -> Void
        var onVoiceprint: (Bool) -> Void
        var onResetVoiceprint: () -> Void
        var onToggleRedPen: () -> Void
        var onStop: () -> Void
        var onToggleHeadUnit: () -> Void
        var onOpenConsole: () -> Void
        var onOpenPermissions: () -> Void
        var onQuit: () -> Void
    }

    private let state: AppState
    private let actions: Actions
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var cancellables = Set<AnyCancellable>()

    init(state: AppState, actions: Actions) { self.state = state; self.actions = actions; super.init() }

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        refreshIcon()
        rebuildMenuItems()

        Publishers.MergeMany([
            state.$sessionActive.map { _ in () }.eraseToAnyPublisher(),
            state.$socketConnected.map { _ in () }.eraseToAnyPublisher(),
            state.$gatewayReady.map { _ in () }.eraseToAnyPublisher(),
            state.$serverState.map { _ in () }.eraseToAnyPublisher(),
        ]).receive(on: DispatchQueue.main).sink { [weak self] in self?.refreshIcon() }.store(in: &cancellables)
    }

    private func refreshIcon() {
        let sym = state.sessionActive ? "waveform.circle.fill" : ((state.socketConnected || state.gatewayReady) ? "waveform.circle" : "circle.dotted")
        let img = NSImage(systemSymbolName: sym, accessibilityDescription: "QwenDive")
        img?.isTemplate = true
        statusItem?.button?.image = img
        statusItem?.button?.toolTip = "QwenDive · \(state.statusSummaryText)"
    }

    func menuWillOpen(_ menu: NSMenu) { rebuildMenuItems() }

    private func add(_ title: String, to m: NSMenu? = nil, action: Selector? = nil, on: Bool = false, enabled: Bool = true, key: String = "", rep: Any? = nil) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = action == nil ? nil : self
        item.state = on ? .on : .off
        item.isEnabled = enabled
        item.representedObject = rep
        (m ?? menu).addItem(item)
    }

    private func addSubmenu(_ title: String, options: [(String, String)], current: String, action: Selector) {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (label, val) in options { add(label, to: sub, action: action, on: current == val, rep: val) }
        parent.submenu = sub
        menu.addItem(parent)
    }

    private func rebuildMenuItems() {
        menu.removeAllItems()
        add(state.statusSummaryText, enabled: false)
        menu.addItem(.separator())
        add(state.sessionActive ? "休眠（关闭麦克风）" : "唤醒 QwenDive", action: #selector(onToggleActive))
        add("发送文本指令…", action: #selector(onPromptText))
        menu.addItem(.separator())
        addSubmenu("监听模式", options: [("智能", "smart"), ("唤醒词", "wake"), ("持续", "always")], current: state.listenMode, action: #selector(onListenModeItem(_:)))
        addSubmenu("安全模式", options: [("智能审批", "smart"), ("严格审批", "strict"), ("自动", "auto")], current: state.safetyMode, action: #selector(onSafetyModeItem(_:)))
        add("仅标注画圈不执行", action: #selector(onToggleAnnotateOnly), on: state.annotateOnly)
        add("语音播报", action: #selector(onToggleVoiceReply), on: state.voiceReplyEnabled)
        add("提示音效", action: #selector(onToggleFeedbackSound), on: FeedbackSoundPlayer.shared.isEnabled)
        add("声纹门禁", action: #selector(onToggleVoiceprint), on: state.voiceprintEnabled)
        add("重置声纹学习", action: #selector(onResetVoiceprint))
        menu.addItem(.separator())
        add("红笔圈选切换 (Option+D)", action: #selector(onToggleRedPen), on: state.redPenMode)
        add("立即急停", action: #selector(onStop))
        add("显示 / 隐藏悬浮状态条", action: #selector(onToggleHeadUnit), on: state.showHeadUnit)
        let islandOn = UserDefaults.standard.object(forKey: "qwendive.dynamicIslandMode") as? Bool ?? true
        add("刘海灵动岛模式", action: #selector(onToggleDynamicIslandMode), on: islandOn)
        menu.addItem(.separator())
        add("打开控制台", action: #selector(onOpenConsole), key: "c")
        add("权限自检与设置…", action: #selector(onOpenPermissions))
        menu.addItem(.separator())
        add("退出 QwenDive", action: #selector(onQuit), key: "q")
    }

    @objc private func onToggleActive() { actions.onToggleActive() }
    @objc private func onPromptText() { actions.onPromptText() }
    @objc private func onListenModeItem(_ s: NSMenuItem) { if let m = s.representedObject as? String { actions.onListenMode(m) } }
    @objc private func onSafetyModeItem(_ s: NSMenuItem) { if let m = s.representedObject as? String { actions.onSafetyMode(m) } }
    @objc private func onToggleAnnotateOnly() { actions.onAnnotateOnly(!state.annotateOnly) }
    @objc private func onToggleVoiceReply() { actions.onVoiceReply(!state.voiceReplyEnabled) }
    @objc private func onToggleFeedbackSound() {
        let next = !FeedbackSoundPlayer.shared.isEnabled
        FeedbackSoundPlayer.shared.isEnabled = next
        if next { FeedbackSoundPlayer.shared.play(.wake, force: true) }
        rebuildMenuItems()
    }
    @objc private func onToggleVoiceprint() { actions.onVoiceprint(!state.voiceprintEnabled) }
    @objc private func onResetVoiceprint() { actions.onResetVoiceprint() }
    @objc private func onToggleRedPen() { actions.onToggleRedPen() }
    @objc private func onStop() { actions.onStop() }
    @objc private func onToggleHeadUnit() { actions.onToggleHeadUnit() }
    @objc private func onToggleDynamicIslandMode() {
        let cur = UserDefaults.standard.object(forKey: "qwendive.dynamicIslandMode") as? Bool ?? true
        UserDefaults.standard.set(!cur, forKey: "qwendive.dynamicIslandMode")
        NotificationCenter.default.post(name: NSNotification.Name("QwenDiveDynamicIslandModeChanged"), object: nil)
    }
    @objc private func onOpenConsole() { actions.onOpenConsole() }
    @objc private func onOpenPermissions() { actions.onOpenPermissions() }
    @objc private func onQuit() { actions.onQuit() }
}
