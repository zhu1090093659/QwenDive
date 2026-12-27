import AppKit
import Combine
import QuartzCore
import SwiftUI

func approvalSummaryHeight(_ summary: String) -> CGFloat {
    let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    let rect = (summary as NSString).boundingRect(
        with: NSSize(width: 472, height: 1000),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: [.font: font],
        context: nil
    )
    return min(50, max(18, ceil(rect.height)))
}

struct HeadUnitActions {
    var onToggleActive: () -> Void
    var onSubmitText: (String) -> Void
    var onStop: () -> Void
    var onApprove: (Bool) -> Void
}

enum IslandDisplayMode: String {
    case compact
    case active
    case expanded
}

final class HeadUnitUIState: ObservableObject {
    @Published var showInput = false
    @Published var draft = ""
    @Published var mode: IslandDisplayMode = .compact
    @Published var dynamicIslandEnabled = true
    @Published var usesNotchPosition = false
    @Published var notchWidth: CGFloat = 179
    @Published var previewActive = false
    @Published var inputFocused = false
    @Published var focusRequestID = 0

    var onExpandRequest: ((Bool) -> Void)?
    var onCollapseRequest: (() -> Void)?
    var onUserInteraction: (() -> Void)?
}

// Shapes for seamless notch integration.
// Pure #000000 matching the physical MacBook notch cutout bezel so it merges seamlessly.
private enum IslandPalette {
    static let notchBlack = Color.black
    static let capsuleFill = Color(red: 0.06, green: 0.07, blue: 0.10)
    static let captionText = Color.white.opacity(0.85)
    static let neutralFill = Color.white.opacity(0.20)
    static let neutralStroke = Color.white.opacity(0.15)
    static let inputFill = Color.white.opacity(0.12)
    static let placeholderText = Color.white.opacity(0.55)
    static let wakeBlue = Color.blue.opacity(0.95)
    static let stopRed = Color.red.opacity(0.9)
    static let approveGreen = Color(red: 0.15, green: 0.68, blue: 0.36)
    static let summaryText = Color(red: 1.0, green: 0.93, blue: 0.75)
    static let cyan = Color(red: 0.13, green: 0.78, blue: 0.93)
    static let actionOrange = Color.orange
    static let speakGreen = Color(red: 0.2, green: 0.85, blue: 0.45)
    static let idleGray = Color(white: 0.55)
}

private struct WaveformBars: View {
    let color: Color

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.14)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<5, id: \.self) { i in
                    let raw = abs(sin(t * 5.8 + Double(i) * 1.3) * 0.65 + sin(t * 9.7 + Double(i) * 0.7) * 0.35)
                    let h = 4.0 + 16.0 * min(1.0, raw)
                    RoundedRectangle(cornerRadius: 1.75, style: .continuous)
                        .fill(color)
                        .frame(width: 3.5, height: h)
                }
            }
            .frame(width: 28, height: 24, alignment: .center)
        }
        .frame(width: 28, height: 24)
    }
}


// Bottom-rounded black bar that sits flush at the very top row (same height row as the notch).
private struct CompactNotchBarShape: Shape {
    var bottomRadius: CGFloat = 16
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = min(bottomRadius, rect.height / 2, rect.width / 2)
        let topR: CGFloat = 3
        p.move(to: CGPoint(x: topR, y: 0))
        p.addLine(to: CGPoint(x: rect.maxX - topR, y: 0))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: topR), control: CGPoint(x: rect.maxX, y: 0))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: 0, y: rect.maxY - r), control: CGPoint(x: 0, y: rect.maxY))
        p.addLine(to: CGPoint(x: 0, y: topR))
        p.addQuadCurve(to: CGPoint(x: topR, y: 0), control: CGPoint(x: 0, y: 0))
        p.closeSubpath()
        return p
    }
}

// Sealed neck matching notch width at screen top, flaring out to rounded panel below the notch chin.
private struct NotchMergeShape: Shape {
    var neckWidth: CGFloat
    var neckHeight: CGFloat
    var bottomRadius: CGFloat
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let nw = min(neckWidth, w - 24)
        let sx = (w - nw) / 2
        let ex = sx + nw
        let nh = min(neckHeight, max(8, h - 24))
        let r = min(bottomRadius, h / 2)
        let shoulderY = min(nh - 6, h - r - 2)
        let flareEndY = min(nh + 18, h - r)
        var p = Path()
        p.move(to: CGPoint(x: sx, y: 0))
        p.addLine(to: CGPoint(x: ex, y: 0))
        p.addLine(to: CGPoint(x: ex, y: shoulderY))
        p.addQuadCurve(to: CGPoint(x: w, y: flareEndY), control: CGPoint(x: ex + (w - ex) * 0.45, y: flareEndY))
        p.addLine(to: CGPoint(x: w, y: h - r))
        p.addQuadCurve(to: CGPoint(x: w - r, y: h), control: CGPoint(x: w, y: h))
        p.addLine(to: CGPoint(x: r, y: h))
        p.addQuadCurve(to: CGPoint(x: 0, y: h - r), control: CGPoint(x: 0, y: h))
        p.addLine(to: CGPoint(x: 0, y: flareEndY))
        p.addQuadCurve(to: CGPoint(x: sx, y: shoulderY), control: CGPoint(x: sx - (sx) * 0.55, y: flareEndY))
        p.addLine(to: CGPoint(x: sx, y: 0))
        p.closeSubpath()
        return p
    }
}


// Single concrete Shape type so background and clipShape share one Shape conformer.
private struct IslandContainerShape: Shape {
    var isNotch: Bool
    var mode: IslandDisplayMode
    var notchWidth: CGFloat
    var fallbackRadius: CGFloat
    func path(in rect: CGRect) -> Path {
        if isNotch && mode == .compact {
            return CompactNotchBarShape(bottomRadius: 16).path(in: rect)
        }
        if isNotch {
            return NotchMergeShape(neckWidth: notchWidth, neckHeight: 34, bottomRadius: mode == .active ? 22 : 24).path(in: rect)
        }
        return RoundedRectangle(cornerRadius: fallbackRadius, style: .continuous).path(in: rect)
    }
}

struct HeadUnitView: View

 {
    @ObservedObject var state: AppState
    @ObservedObject var ui: HeadUnitUIState
    let actions: HeadUnitActions

    @FocusState private var inputFocused: Bool
    @State private var approvalProgress: Double = 1.0
    @State private var remainingSeconds: Int = 25
    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var displayTitle: String {
        ui.previewActive ? "聆听中" : state.statusTitle
    }

    private var displayCaption: String {
        ui.previewActive ? "正在聆听语音指令，可帮你整理屏幕上的会议纪要" : state.caption
    }

    private var compactTitle: String {
        if ui.previewActive || state.sessionActive { return displayTitle }
        if state.serverState == "acting" { return "执行中" }
        if state.serverState == "speaking" { return "播报中" }
        return "待唤醒"
    }

    private var dotColor: Color {
        if ui.previewActive { return IslandPalette.cyan }
        switch state.serverState {
        case "listening": return state.sessionActive ? IslandPalette.cyan : IslandPalette.idleGray
        case "acting": return IslandPalette.actionOrange
        case "speaking": return IslandPalette.speakGreen
        case "interrupted": return IslandPalette.stopRed
        case "sleeping": return IslandPalette.idleGray
        default: return state.sessionActive ? IslandPalette.cyan : IslandPalette.idleGray
        }
    }

    private var waveformColor: Color {
        if ui.previewActive { return IslandPalette.cyan }
        switch state.serverState {
        case "acting": return IslandPalette.actionOrange
        case "speaking": return IslandPalette.speakGreen
        case "listening", "user_speaking": return IslandPalette.cyan
        default: return state.sessionActive ? IslandPalette.cyan : IslandPalette.idleGray
        }
    }

    private var compactHeight: CGFloat {
        ui.usesNotchPosition ? 33 : 40
    }

    private var capsuleCornerRadius: CGFloat {
        switch ui.mode {
        case .compact: return compactHeight / 2
        case .active: return 23
        case .expanded: return 20
        }
    }

    var body: some View {
        Group {
            switch ui.mode {
            case .compact:
                compactBody
            case .active:
                activeBody
            case .expanded:
                expandedBody
            }
        }

        .padding(.top, ui.usesNotchPosition && ui.mode != .compact ? 56 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: ui.mode == .expanded ? .topLeading : .center)
        .background(
            IslandContainerShape(isNotch: ui.usesNotchPosition, mode: ui.mode, notchWidth: ui.notchWidth, fallbackRadius: capsuleCornerRadius)
                .fill(ui.usesNotchPosition ? Color.black : IslandPalette.capsuleFill)
        )
        .clipShape(
            IslandContainerShape(isNotch: ui.usesNotchPosition, mode: ui.mode, notchWidth: ui.notchWidth, fallbackRadius: capsuleCornerRadius)
        )

        .animation(.easeInOut(duration: 0.25), value: ui.mode)
        .onReceive(timer) { _ in
            if let approval = state.approval {
                let rem = approval.expiresAt.timeIntervalSince(Date())
                approvalProgress = max(0.0, min(1.0, rem / 25.0))
                remainingSeconds = max(0, Int(ceil(rem)))
            } else if approvalProgress != 1.0 {
                approvalProgress = 1.0
                remainingSeconds = 25
            }
        }
        .onChange(of: ui.focusRequestID) {
            inputFocused = true
        }
        .onChange(of: inputFocused) {
            if ui.inputFocused != inputFocused {
                ui.inputFocused = inputFocused
                if inputFocused { ui.onUserInteraction?() }
            }
        }
        .onChange(of: ui.mode) {
            if ui.mode != .expanded { inputFocused = false }
        }
    }

    private var compactBody: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { ui.onExpandRequest?(true) }
            if ui.usesNotchPosition {
                HStack(spacing: 0) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .frame(maxWidth: .infinity)
                    Color.clear
                        .frame(width: ui.notchWidth)
                    Image(systemName: "waveform")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color.white.opacity(0.9))
                        .frame(maxWidth: .infinity)
                }
                .allowsHitTesting(false)
            } else {
                HStack(spacing: 7) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .shadow(color: dotColor.opacity(0.55), radius: 3)
                    Image(systemName: "waveform")
                    .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(Color.white.opacity(0.85))
                    Text(compactTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .fixedSize()
                    if !displayCaption.isEmpty {
                        Text(displayCaption)
                            .font(.system(size: 12))
                            .foregroundColor(IslandPalette.captionText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .allowsHitTesting(false)
                .padding(.horizontal, 14)
            }
        }
        .help("点击展开 QwenDive 控制面板")
    }

    private var activeBody: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { ui.onExpandRequest?(true) }
            HStack(spacing: 10) {
                WaveformBars(color: waveformColor)
                    .allowsHitTesting(false)
                Text(displayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .fixedSize()
                    .allowsHitTesting(false)
                Text(displayCaption)
                    .font(.system(size: 12))
                    .foregroundColor(IslandPalette.captionText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .allowsHitTesting(false)
                pillButton("停止", fill: IslandPalette.stopRed, height: 26, horizontalPadding: 11, fontSize: 11.5) {
                    actions.onStop()
                }
            }
            .padding(.horizontal, 15)
        }
    }

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 9, height: 9)
                    .shadow(color: dotColor.opacity(0.6), radius: 4)
                Text(displayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .fixedSize()
                Text(displayCaption)
                    .font(.system(size: 12))
                    .foregroundColor(IslandPalette.captionText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                pillButton("收起", fill: IslandPalette.neutralFill, stroked: true, height: 26, horizontalPadding: 10, fontSize: 11.5) {
                    ui.onCollapseRequest?()
                }
            }
            .frame(height: 30)

            HStack(spacing: 8) {
                ZStack(alignment: .leading) {
                    if ui.draft.isEmpty {
                        Text("输入指令，回车直接发送")
                            .font(.system(size: 12.5))
                            .foregroundColor(IslandPalette.placeholderText)
                            .allowsHitTesting(false)
                    }
                    TextField("", text: $ui.draft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundColor(.white)
                        .focused($inputFocused)
                        .accessibilityLabel("指令输入")
                        .onSubmit { submitDraft() }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(IslandPalette.inputFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(inputFocused ? IslandPalette.wakeBlue.opacity(0.85) : Color.white.opacity(0.12), lineWidth: 1)
                        )
                )

                pillButton("发送", fill: IslandPalette.wakeBlue, height: 28, horizontalPadding: 13) {
                    ui.onUserInteraction?()
                    submitDraft()
                }
            }
            .frame(height: 32)

            HStack(spacing: 8) {
                pillButton(
                    state.sessionActive ? "休眠" : "唤醒",
                    fill: state.sessionActive ? IslandPalette.neutralFill : IslandPalette.wakeBlue,
                    stroked: state.sessionActive,
                    height: 26,
                    horizontalPadding: 12,
                    fontSize: 11.5
                ) {
                    ui.onUserInteraction?()
                    actions.onToggleActive()
                }
                pillButton("停止", fill: IslandPalette.stopRed, height: 26, horizontalPadding: 12, fontSize: 11.5) {
                    ui.onUserInteraction?()
                    actions.onStop()
                }
                Spacer(minLength: 0)
            }
            .frame(height: 26)

            if let approval = state.approval {
                approvalCard(approval)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 12)
    }

    private func approvalCard(_ approval: ApprovalInfo) -> some View {
        let summaryH = approvalSummaryHeight(approval.summary)
        return VStack(alignment: .leading, spacing: 6) {
            Text(approval.summary)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(IslandPalette.summaryText)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(width: 472, height: summaryH, alignment: .topLeading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.12))
                    Capsule()
                        .fill(approvalProgress < 0.2 ? IslandPalette.stopRed : IslandPalette.cyan)
                        .frame(width: max(0, geo.size.width * CGFloat(approvalProgress)))
                }
            }
            .frame(height: 4)

            HStack(spacing: 8) {
                if approval.sensitive {
                    Text("敏感操作")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color.orange.opacity(0.95))
                }
                Text("\(remainingSeconds)s")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundColor(Color.white.opacity(0.65))
                Spacer(minLength: 0)
                pillButton("拒绝", fill: IslandPalette.neutralFill, stroked: true, height: 26, horizontalPadding: 12, fontSize: 11.5) {
                    actions.onApprove(false)
                }
                pillButton("批准", fill: IslandPalette.approveGreen, height: 26, horizontalPadding: 12, fontSize: 11.5) {
                    actions.onApprove(true)
                }
            }
            .frame(height: 26)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.orange.opacity(0.32), lineWidth: 1)
                )
        )
    }

    private func pillButton(
        _ title: String,
        fill: Color,
        stroked: Bool = false,
        height: CGFloat = 26,
        horizontalPadding: CGFloat = 11,
        fontSize: CGFloat = 12,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, horizontalPadding)
                .frame(height: height)
                .background(
                    Capsule()
                        .fill(fill)
                        .overlay(
                            Capsule().stroke(stroked ? IslandPalette.neutralStroke : Color.clear, lineWidth: 1)
                        )
                )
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
    private struct NotchGeometry {
        let hasNotch: Bool
        let notchWidth: CGFloat
        let safeTop: CGFloat
        let auxLeftWidth: CGFloat
        let auxRightWidth: CGFloat
    }

    private let panel: NSPanel
    private let hostingView: NSHostingView<HeadUnitView>
    private let uiState: HeadUnitUIState
    private let state: AppState
    private let actions: HeadUnitActions
    private var cancellables = Set<AnyCancellable>()

    private let isPreviewExpanded: Bool
    private let isPreviewActive: Bool
    private var lastInteractionDate = Date()
    private var lastActiveSignalDate = Date.distantPast
    private var lastCaptionChangeDate = Date.distantPast
    private var lastCaptionValue: String
    private var suppressActiveUntil = Date.distantPast
    private var suppressedServerState: String? = nil
    private var wasApprovalPresent = false

    init(state: AppState, actions: HeadUnitActions) {
        self.state = state
        self.actions = actions
        let args = CommandLine.arguments
        let previewExpanded = args.contains("--island-preview-expanded")
        self.isPreviewExpanded = previewExpanded
        self.isPreviewActive = args.contains("--island-preview-active")
        self.lastCaptionValue = state.caption
        self.wasApprovalPresent = state.approval != nil

        let ui = HeadUnitUIState()
        ui.dynamicIslandEnabled = UserDefaults.standard.object(forKey: "qwendive.dynamicIslandMode") as? Bool ?? true
        ui.previewActive = isPreviewActive
        if previewExpanded {
            ui.mode = .expanded
            ui.showInput = true
        } else if isPreviewActive {
            ui.mode = .active
        }
        self.uiState = ui

        let root = HeadUnitView(state: state, ui: ui, actions: actions)
        hostingView = NSHostingView(rootView: root)
        panel = HeadUnitPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 128),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()

        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.ignoresMouseEvents = false
        panel.isReleasedWhenClosed = false

        // Use hostingView directly as contentView with clear background: no rectangular
        // visual-effect backing can bleed outside the custom merged-notch shape corners.
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView

        ui.onExpandRequest = { [weak self] focusInput in
            self?.expandInteractive(focusInput: focusInput)
        }
        ui.onCollapseRequest = { [weak self] in
            self?.collapseToCompact()
        }
        ui.onUserInteraction = { [weak self] in
            self?.lastInteractionDate = Date()
        }

        applyLayout(animated: false)
        panel.orderFrontRegardless()

        let stateChanges: [AnyPublisher<Void, Never>] = [
            state.$serverState.map { _ in () }.eraseToAnyPublisher(),
            state.$sessionActive.map { _ in () }.eraseToAnyPublisher(),
            state.$caption.map { _ in () }.eraseToAnyPublisher(),
            state.$approval.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(stateChanges)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.handleStateChange() }
            .store(in: &cancellables)

        Publishers.CombineLatest(ui.$mode, ui.$dynamicIslandEnabled)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode, _ in
                guard let self else { return }
                if self.uiState.showInput != (mode == .expanded) {
                    self.uiState.showInput = (mode == .expanded)
                }
                self.applyLayout(animated: true)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSNotification.Name("QwenDiveDynamicIslandModeChanged"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.uiState.dynamicIslandEnabled = UserDefaults.standard.object(forKey: "qwendive.dynamicIslandMode") as? Bool ?? true
                self.evaluateMode()
                self.applyLayout(animated: true)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyLayout(animated: false) }
            .store(in: &cancellables)

        Timer.publish(every: 0.5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.evaluateMode() }
            .store(in: &cancellables)

        if previewExpanded || isPreviewActive {
            writeIslandDiagnostics()
        }
    }

    private func writeIslandDiagnostics() {
        let screen = NSScreen.screens.first
        let geo = screen.map { notchGeometry(for: $0) }
        let f = panel.frame
        let appearanceName = panel.appearance?.name.rawValue ?? "nil"
        let msg = String(
            format: "ISLAND_DIAG mode=%@ hasNotch=%d safeTop=%.1f auxLeftW=%.1f auxRightW=%.1f notchW=%.1f frame=%.1f,%.1f,%.1fx%.1f level=%ld darkAqua=%@ ignoresMouse=%d\n",
            uiState.mode.rawValue,
            (geo?.hasNotch ?? false) ? 1 : 0,
            geo?.safeTop ?? 0,
            geo?.auxLeftWidth ?? 0,
            geo?.auxRightWidth ?? 0,
            geo?.notchWidth ?? 0,
            f.origin.x, f.origin.y, f.size.width, f.size.height,
            panel.level.rawValue,
            appearanceName,
            panel.ignoresMouseEvents ? 1 : 0
        )
        FileHandle.standardOutput.write(Data(msg.utf8))
    }

    private func notchGeometry(for screen: NSScreen) -> NotchGeometry {
        let insets = screen.safeAreaInsets
        let auxL = screen.auxiliaryTopLeftArea ?? .zero
        let auxR = screen.auxiliaryTopRightArea ?? .zero
        let validAux = auxL.width > 0 && auxR.width > 0 && auxL.maxX < auxR.minX
        let hasNotch = insets.top > 0 || (screen.auxiliaryTopLeftArea != nil && validAux)
        var width = validAux ? (screen.frame.width - (auxL.width + auxR.width)) : 200
        if width <= 0 { width = 200 }
        width = min(230, max(160, width))
        return NotchGeometry(
            hasNotch: hasNotch,
            notchWidth: width,
            safeTop: insets.top,
            auxLeftWidth: auxL.width,
            auxRightWidth: auxR.width
        )
    }

    private func computeLayout(for mode: IslandDisplayMode) -> (rect: NSRect, cornerRadius: CGFloat) {
        guard let screen = NSScreen.screens.first else {
            return (NSRect(x: 0, y: 0, width: 380, height: 46), 23)
        }
        let geo = notchGeometry(for: screen)
        let notchPlacement = uiState.dynamicIslandEnabled && geo.hasNotch
        let centerX = screen.frame.midX
        let belowBarTopY = min(screen.frame.maxY - 36, screen.visibleFrame.maxY - 4)

        let width: CGFloat
        let height: CGFloat
        let radius: CGFloat
        let topY: CGFloat
        switch mode {
        case .compact:
            if notchPlacement {
                // Flush at screen top (y=0 Quartz): black bar merges with the physical notch row,
                // small status indicators sit on the real-pixel wings left/right of the camera.
                width = min(340, geo.notchWidth + 56)
                height = 33
                topY = screen.frame.maxY
            } else {
                width = 320
                height = 40
                topY = belowBarTopY
            }
            radius = height / 2
        case .active:
            width = 390
            height = notchPlacement ? (56 + 46) : 46
            radius = 23
            // Merged shape neck embeds into the notch from screen top; content starts below chin (+34).
            topY = notchPlacement ? screen.frame.maxY : belowBarTopY
        case .expanded:
            width = 540
            let innerH = (state.approval != nil) ? (170 + approvalSummaryHeight(state.approval?.summary ?? "")) : 102
            height = notchPlacement ? (56 + innerH) : innerH
            radius = 24
            topY = notchPlacement ? screen.frame.maxY : belowBarTopY
        }
        uiState.notchWidth = geo.notchWidth

        let w = min(width, screen.frame.width - 40)
        let rect = NSRect(x: centerX - w / 2, y: topY - height, width: w, height: height)
        return (rect, radius)
    }

    private func applyLayout(animated: Bool) {
        let notchPlacement: Bool = {
            guard let screen = NSScreen.screens.first else { return false }
            return uiState.dynamicIslandEnabled && notchGeometry(for: screen).hasNotch
        }()
        if uiState.usesNotchPosition != notchPlacement {
            uiState.usesNotchPosition = notchPlacement
        }

        let layout = computeLayout(for: uiState.mode)
        if let effectView = panel.contentView as? NSVisualEffectView {
            effectView.layer?.cornerRadius = layout.cornerRadius
            effectView.layer?.masksToBounds = true
        }

        let f = panel.frame
        let t = layout.rect
        if abs(f.origin.x - t.origin.x) < 0.5,
           abs(f.origin.y - t.origin.y) < 0.5,
           abs(f.size.width - t.size.width) < 0.5,
           abs(f.size.height - t.size.height) < 0.5 {
            return
        }

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(t, display: true)
            }
        } else {
            panel.setFrame(t, display: true, animate: false)
        }
    }

    func positionTopCenter() {
        applyLayout(animated: false)
    }

    func resizePanel(animated: Bool) {
        applyLayout(animated: animated)
    }

    private func handleStateChange() {
        applyStateTransition()
        applyLayout(animated: true)
    }

    private func applyStateTransition() {
        let now = Date()
        if state.approval != nil {
            if !wasApprovalPresent { lastInteractionDate = now }
            wasApprovalPresent = true
            if uiState.mode != .expanded {
                uiState.mode = .expanded
            } else {
                applyLayout(animated: true)
            }
            return
        }

        if wasApprovalPresent {
            wasApprovalPresent = false
            if uiState.mode == .expanded, uiState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !uiState.inputFocused {
                lastActiveSignalDate = state.sessionActive ? now : lastActiveSignalDate
                uiState.mode = restingMode(now: now)
                return
            }
            lastInteractionDate = now
        }

        if state.caption != lastCaptionValue {
            lastCaptionValue = state.caption
            if !state.caption.isEmpty, !state.caption.hasPrefix("待唤醒"), state.caption != "休眠中" {
                lastCaptionChangeDate = now
            }
        }
        evaluateMode()
    }

    private var isActiveNow: Bool {
        if isPreviewActive { return true }
        let activeStates: Set<String> = ["listening", "acting", "speaking", "user_speaking"]
        return state.sessionActive && activeStates.contains(state.serverState)
    }

    private func restingMode(now: Date) -> IslandDisplayMode {
        if isActiveNow { return .active }
        let lastSignal = max(lastActiveSignalDate, lastCaptionChangeDate)
        if now.timeIntervalSince(lastSignal) < 5.0 { return .active }
        return .compact
    }

    private func evaluateMode() {
        if isPreviewExpanded {
            if uiState.mode != .expanded { uiState.mode = .expanded }
            return
        }
        if state.approval != nil {
            if uiState.mode != .expanded { uiState.mode = .expanded }
            return
        }

        let now = Date()
        if isActiveNow {
            lastActiveSignalDate = now
            if state.serverState != suppressedServerState {
                suppressActiveUntil = .distantPast
            }
        }

        if uiState.mode == .expanded {
            let canAutoCollapse = state.approval == nil
                && !uiState.inputFocused
                && uiState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if canAutoCollapse && now.timeIntervalSince(lastInteractionDate) >= 9.0 {
                lastInteractionDate = .distantPast
                uiState.mode = restingMode(now: now)
            }
            return
        }

        var target = restingMode(now: now)
        if target == .active, now < suppressActiveUntil, state.serverState == suppressedServerState, !isPreviewActive {
            target = .compact
        }
        if uiState.mode != target {
            uiState.mode = target
        }
    }

    private func expandInteractive(focusInput: Bool) {
        lastInteractionDate = Date()
        suppressActiveUntil = .distantPast
        if uiState.mode != .expanded {
            uiState.mode = .expanded
        } else {
            applyLayout(animated: true)
        }
        if focusInput {
            uiState.focusRequestID += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self, self.panel.isVisible, self.uiState.mode == .expanded else { return }
                self.panel.makeKey()
            }
        }
    }

    private func collapseToCompact() {
        lastInteractionDate = Date()
        suppressActiveUntil = Date().addingTimeInterval(8.0)
        suppressedServerState = state.serverState
        if uiState.mode != .compact {
            uiState.mode = .compact
        }
    }

    func setVisible(_ visible: Bool) {
        if visible {
            applyLayout(animated: false)
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }
}
