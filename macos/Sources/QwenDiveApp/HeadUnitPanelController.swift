import AppKit
import Combine
import SwiftUI

func approvalSummaryHeight(_ summary: String) -> CGFloat {
    let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    let rect = (summary as NSString).boundingRect(
        with: NSSize(width: 416, height: 1000),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: [.font: font],
        context: nil
    )
    return min(54, max(18, ceil(rect.height)))
}

struct HeadUnitActions {
    var onToggleActive: () -> Void
    var onSubmitText: (String) -> Void
    var onStop: () -> Void
    var onApprove: (Bool) -> Void
}

final class HeadUnitUIState: ObservableObject {
    @Published var showInput = false
    @Published var draft = ""
}

struct HeadUnitView: View {
    @ObservedObject var state: AppState
    @ObservedObject var ui: HeadUnitUIState
    let actions: HeadUnitActions

    @State private var approvalProgress: Double = 1.0
    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var dotColor: Color {
        switch state.serverState {
        case "listening": return state.sessionActive ? Color(red: 0.13, green: 0.78, blue: 0.93) : Color.gray
        case "acting": return Color.orange
        case "speaking": return Color(red: 0.2, green: 0.85, blue: 0.45)
        case "interrupted": return Color.red
        case "sleeping": return Color.gray
        default: return Color(red: 0.13, green: 0.78, blue: 0.93)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 9, height: 9)
                    .shadow(color: dotColor.opacity(0.6), radius: 4)

                Text(state.statusTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .fixedSize()

                Text(state.caption)
                    .font(.system(size: 12))
                    .foregroundColor(Color.white.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                pillButton(state.sessionActive ? "休眠" : "唤醒", fill: state.sessionActive ? Color(white: 0.28).opacity(0.9) : Color.blue.opacity(0.9)) {
                    actions.onToggleActive()
                }

                pillButton("输入", fill: Color(white: 0.28).opacity(0.9)) {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        ui.showInput.toggle()
                    }
                }

                pillButton("停止", fill: Color.red.opacity(0.82)) {
                    actions.onStop()
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 56)

            if ui.showInput {
                HStack(spacing: 8) {
                    TextField("输入指令后回车发送", text: $ui.draft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.32)))
                        .onSubmit { submitDraft() }

                    pillButton("发送", fill: Color.blue.opacity(0.85)) {
                        submitDraft()
                    }
                }
                .frame(height: 30)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }

            if let approval = state.approval {
                VStack(alignment: .leading, spacing: 8) {
                    Text(approval.summary)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(Color(red: 1.0, green: 0.9, blue: 0.66))
                        .lineLimit(3)
                        .frame(height: approvalSummaryHeight(approval.summary), alignment: .topLeading)

                    ProgressView(value: approvalProgress, total: 1.0)
                        .progressViewStyle(.linear)
                        .frame(height: 5)
                        .tint(Color(red: 0.25, green: 0.75, blue: 0.98))

                    HStack(spacing: 8) {
                        if approval.sensitive {
                            Text("敏感操作")
                                .font(.system(size: 11))
                                .foregroundColor(Color.orange.opacity(0.95))
                        }
                        Spacer()
                        pillButton("拒绝", fill: Color(white: 0.28).opacity(0.9)) {
                            actions.onApprove(false)
                        }
                        pillButton("批准", fill: Color(red: 0.16, green: 0.72, blue: 0.38)) {
                            actions.onApprove(true)
                        }
                    }
                    .frame(height: 26)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black.opacity(0.3))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange.opacity(0.5), lineWidth: 1))
                )
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .onReceive(timer) { _ in
            if let approval = state.approval {
                let rem = approval.expiresAt.timeIntervalSince(Date())
                approvalProgress = max(0.0, min(1.0, rem / 25.0))
            } else if approvalProgress != 1.0 {
                approvalProgress = 1.0
            }
        }
    }

    private func pillButton(_ title: String, fill: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Capsule().fill(fill))
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func submitDraft() {
        let text = ui.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        ui.draft = ""
        actions.onSubmitText(text)
    }
}

private final class HeadUnitPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class HeadUnitWindowController: NSObject {
    private let panel: NSPanel
    private let hostingView: NSHostingView<HeadUnitView>
    private let uiState: HeadUnitUIState
    private let state: AppState
    private var cancellables = Set<AnyCancellable>()
    private let panelWidth: CGFloat = 460

    init(state: AppState, actions: HeadUnitActions) {
        self.state = state
        let ui = HeadUnitUIState()
        self.uiState = ui
        let root = HeadUnitView(state: state, ui: ui, actions: actions)
        hostingView = NSHostingView(rootView: root)
        panel = HeadUnitPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 56),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false

        let effectView = NSVisualEffectView()
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 16
        effectView.layer?.masksToBounds = true

        hostingView.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: effectView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
        ])
        panel.contentView = effectView

        positionTopCenter()
        resizePanel(animated: false)
        panel.orderFrontRegardless()

        Publishers.CombineLatest(state.$approval, uiState.$showInput)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.resizePanel(animated: true)
                }
            }
            .store(in: &cancellables)
    }

    func positionTopCenter() {
        guard let screen = NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        let x = (vf.midX - panelWidth / 2).rounded()
        let topY = vf.maxY - 8
        let f = panel.frame
        panel.setFrameOrigin(NSPoint(x: x, y: topY - f.height))
    }

    func resizePanel(animated: Bool) {
        var height: CGFloat = 56
        if uiState.showInput { height += 40 }
        if let approval = state.approval {
            height += approvalSummaryHeight(approval.summary) + 81
        }
        var f = panel.frame
        guard abs(f.height - height) > 0.5 else { return }
        let topY = f.origin.y + f.height
        f.origin.y = topY - height
        f.size = NSSize(width: panelWidth, height: height)
        panel.setFrame(f, display: true, animate: animated)
    }

    func setVisible(_ visible: Bool) {
        if visible {
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }
}
