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

    init(state: AppState, actions: Actions) {
        self.state = state
        self.actions = actions
        super.init()
    }

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        refreshIcon()
        rebuildMenuItems()

        let triggers: [AnyPublisher<Void, Never>] = [
            state.$sessionActive.map { _ in () }.eraseToAnyPublisher(),
            state.$socketConnected.map { _ in () }.eraseToAnyPublisher(),
            state.$gatewayReady.map { _ in () }.eraseToAnyPublisher(),
            state.$serverState.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(triggers)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIcon() }
            .store(in: &cancellables)
    }

    private func refreshIcon() {
        let symbol: String
        if state.sessionActive {
            symbol = "waveform.circle.fill"
        } else if state.socketConnected || state.gatewayReady {
            symbol = "waveform.circle"
        } else {
            symbol = "circle.dotted"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "QwenDive")
        image?.isTemplate = true
        statusItem?.button?.image = image
        statusItem?.button?.toolTip = "QwenDive · " + state.statusSummaryText
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenuItems()
    }

    private func addItem(_ title: String, action: Selector? = nil, stateValue: NSControl.StateValue = .off, enabled: Bool = true, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = action == nil ? nil : self
        item.state = stateValue
        item.isEnabled = enabled
        menu.addItem(item)
        return item
    }

    private func addMenuItemTo(_ targetMenu: NSMenu, _ title: String, action: Selector, stateValue: NSControl.StateValue = .off, represented: Any? = nil) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = stateValue
        item.representedObject = represented
        targetMenu.addItem(item)
    }

    private func rebuildMenuItems() {
        menu.removeAllItems()
        _ = addItem(state.statusSummaryText, enabled: false)
        menu.addItem(.separator())

        _ = addItem(state.sessionActive ? "休眠（关闭麦克风）" : "唤醒 QwenDive", action: #selector(onToggleActive))
        _ = addItem("发送文本指令…", action: #selector(onPromptText))
        menu.addItem(.separator())

        let listenItem = NSMenuItem(title: "监听模式", action: nil, keyEquivalent: "")
        let listenMenu = NSMenu()
        addMenuItemTo(listenMenu, "智能", action: #selector(onListenModeItem(_:)), stateValue: state.listenMode == "smart" ? .on : .off, represented: "smart")
        addMenuItemTo(listenMenu, "唤醒词", action: #selector(onListenModeItem(_:)), stateValue: state.listenMode == "wake" ? .on : .off, represented: "wake")
        addMenuItemTo(listenMenu, "持续", action: #selector(onListenModeItem(_:)), stateValue: state.listenMode == "always" ? .on : .off, represented: "always")
        listenItem.submenu = listenMenu
        menu.addItem(listenItem)

        let safetyItem = NSMenuItem(title: "安全模式", action: nil, keyEquivalent: "")
        let safetyMenu = NSMenu()
        addMenuItemTo(safetyMenu, "智能审批", action: #selector(onSafetyModeItem(_:)), stateValue: state.safetyMode == "smart" ? .on : .off, represented: "smart")
        addMenuItemTo(safetyMenu, "严格审批", action: #selector(onSafetyModeItem(_:)), stateValue: state.safetyMode == "strict" ? .on : .off, represented: "strict")
        addMenuItemTo(safetyMenu, "自动", action: #selector(onSafetyModeItem(_:)), stateValue: state.safetyMode == "auto" ? .on : .off, represented: "auto")
        safetyItem.submenu = safetyMenu
        menu.addItem(safetyItem)

        _ = addItem("仅标注画圈不执行", action: #selector(onToggleAnnotateOnly), stateValue: state.annotateOnly ? .on : .off)
        _ = addItem("语音播报", action: #selector(onToggleVoiceReply), stateValue: state.voiceReplyEnabled ? .on : .off)
        _ = addItem("提示音效", action: #selector(onToggleFeedbackSound), stateValue: FeedbackSoundPlayer.shared.isEnabled ? .on : .off)
        _ = addItem("声纹门禁", action: #selector(onToggleVoiceprint), stateValue: state.voiceprintEnabled ? .on : .off)
        _ = addItem("重置声纹学习", action: #selector(onResetVoiceprint))
        menu.addItem(.separator())

        _ = addItem("红笔圈选切换 (Option+D)", action: #selector(onToggleRedPen), stateValue: state.redPenMode ? .on : .off)
        _ = addItem("立即急停", action: #selector(onStop))
        _ = addItem("显示 / 隐藏悬浮状态条", action: #selector(onToggleHeadUnit), stateValue: state.showHeadUnit ? .on : .off)
        let islandOn = UserDefaults.standard.object(forKey: "qwendive.dynamicIslandMode") as? Bool ?? true
        _ = addItem("刘海灵动岛模式", action: #selector(onToggleDynamicIslandMode), stateValue: islandOn ? .on : .off)
        menu.addItem(.separator())

        _ = addItem("打开控制台", action: #selector(onOpenConsole), key: "c")
        _ = addItem("权限自检与设置…", action: #selector(onOpenPermissions))
        menu.addItem(.separator())
        _ = addItem("退出 QwenDive", action: #selector(onQuit), key: "q")
    }

    @objc private func onToggleActive() { actions.onToggleActive() }
    @objc private func onPromptText() { actions.onPromptText() }

    @objc private func onListenModeItem(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? String { actions.onListenMode(mode) }
    }

    @objc private func onSafetyModeItem(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? String { actions.onSafetyMode(mode) }
    }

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
        let current = UserDefaults.standard.object(forKey: "qwendive.dynamicIslandMode") as? Bool ?? true
        let next = !current
        UserDefaults.standard.set(next, forKey: "qwendive.dynamicIslandMode")
        NotificationCenter.default.post(name: NSNotification.Name("QwenDiveDynamicIslandModeChanged"), object: nil)
    }
    @objc private func onOpenConsole() { actions.onOpenConsole() }
    @objc private func onOpenPermissions() { actions.onOpenPermissions() }
    @objc private func onQuit() { actions.onQuit() }
}
