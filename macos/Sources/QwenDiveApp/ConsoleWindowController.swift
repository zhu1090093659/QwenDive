import AppKit
import SwiftUI
import QwenDiveCore

struct ConsoleActions {
    var onSubmitText: (String) -> Void
    var onToggleActive: () -> Void
    var onToggleRedPen: () -> Void
    var onStop: () -> Void
    var onOpenPermissions: () -> Void
    var onClearLogs: () -> Void
}

struct ConsoleView: View {
    @ObservedObject var state: AppState
    let actions: ConsoleActions
    @State private var draft = ""

    private var linkColor: Color {
        if state.gatewayReady { return .green }
        if state.socketConnected { return .orange }
        return .red
    }

    private var logText: String {
        state.logs.map { $0.displayLine }.joined(separator: "\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle().fill(linkColor).frame(width: 9, height: 9)
                Text(state.serverURLDisplay)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                Text(state.statusTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
                Button("打开权限设置") { actions.onOpenPermissions() }
                Button("清空日志") { actions.onClearLogs() }
            }
            .padding(12)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(logText.isEmpty ? "暂无日志" : logText)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("bottomAnchor")
                    }
                    .padding(10)
                }
                .background(Color(NSColor.textBackgroundColor))
                .onChange(of: state.logs.last?.id) {
                    proxy.scrollTo("bottomAnchor", anchor: .bottom)
                }
                .onAppear {
                    proxy.scrollTo("bottomAnchor", anchor: .bottom)
                }
            }

            Divider()

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    TextField("输入指令后回车发送（例如：打开备忘录记一句话）", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { sendDraft() }
                    Button("发送") { sendDraft() }
                }
                HStack(spacing: 8) {
                    Button(state.sessionActive ? "休眠" : "唤醒") { actions.onToggleActive() }
                    Button(state.redPenMode ? "退出红笔圈选" : "红笔圈选") { actions.onToggleRedPen() }
                    Button("急停") { actions.onStop() }
                    Spacer()
                }
            }
            .padding(12)
        }
    }

    private func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        actions.onSubmitText(text)
    }
}

final class ConsoleWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    var onWindowClosed: (() -> Void)?
    private var hasCentered = false

    init(state: AppState, actions: ConsoleActions) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = "QwenDive 控制台"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 360)
        let hosting = NSHostingController(rootView: ConsoleView(state: state, actions: actions))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.contentMinSize = NSSize(width: 560, height: 360)
        window.minSize = NSSize(width: 560, height: 360)
        window.setContentSize(NSSize(width: 760, height: 540))
        window.animationBehavior = .none
        window.delegate = self
    }

    var isWindowVisible: Bool { window.isVisible }

    func showWindow() {
        NSApp.setActivationPolicy(.regular)
        if !hasCentered {
            window.center()
            hasCentered = true
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.onWindowClosed?()
        }
    }
}
