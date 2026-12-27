import AppKit
import Combine
import QuartzCore
import SwiftUI

func approvalSummaryHeight(_ summary: String) -> CGFloat {
    let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    let rect = (summary as NSString).boundingRect(
        with: NSSize(width: 384, height: 200),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: [.font: font],
        context: nil
    )
    return min(34, max(30, ceil(rect.height)))
}

enum IslandMetrics {
    static let compactExtraHeight: CGFloat = 8
    static let compactCornerRadius: CGFloat = 8
    static let ledDotSize: CGFloat = 4.5
    static let activeWidth: CGFloat = 304
    static let activeHeight: CGFloat = 38
    static let expandedWidth: CGFloat = 412
    static let expandedHeight: CGFloat = 80
    static let notchGapBelowChin: CGFloat = 0
    static let notchWingWidth: CGFloat = 52
    static let fallbackTopInset: CGFloat = 38
    static let fallbackCompactWidth: CGFloat = 248
    static let fallbackCompactHeight: CGFloat = 32

    static func approvalHeight(for summary: String) -> CGFloat {
        // top 10 + header 22 + gap 6 + summary + gap 10 + bottom 22 + bottom 12
        82 + approvalSummaryHeight(summary)
    }

    static func panelSizeAndTopOffset(
        mode: IslandDisplayMode,
        hasApproval: Bool,
        approvalSummary: String,
        isNotch: Bool,
        notchWidth: CGFloat,
        notchHeight: CGFloat
    ) -> (size: CGSize, topOffsetFromScreenTop: CGFloat) {
        switch mode {
        case .compact:
            if isNotch {
                // Seamlessly inside physical notch bounds (y=0..notchHeight); zero pixels below chin.
                return (CGSize(width: max(120, notchWidth), height: notchHeight), 0)
            }
            return (CGSize(width: fallbackCompactWidth, height: fallbackCompactHeight), fallbackTopInset)
        case .active:
            if isNotch {
                // Notch-integrated wings: same height as physical notch, widens sideways around camera cutout.
                return (CGSize(width: notchWidth + notchWingWidth * 2, height: notchHeight), 0)
            }
            return (CGSize(width: activeWidth, height: activeHeight), fallbackTopInset)
        case .expanded:
            if isNotch {
                if hasApproval {
                    // Approval panel hugs notch chin with ZERO gap (seamless black continuation).
                    return (CGSize(width: expandedWidth, height: approvalHeight(for: approvalSummary)), notchHeight)
                }
                // Never drop an input card below notch: non-approval expanded renders as wider notch wings.
                return (CGSize(width: notchWidth + notchWingWidth * 2, height: notchHeight), 0)
            }
            let h = hasApproval ? approvalHeight(for: approvalSummary) : expandedHeight
            return (CGSize(width: hasApproval ? expandedWidth : activeWidth, height: h), fallbackTopInset)
        }
    }
}

struct HeadUnitActions {
    var onToggleActive: () -> Void
    var onSubmitText: (String) -> Void
    var onStop: () -> Void
    var onApprove: (Bool) -> Void
    var onOpenConsole: () -> Void = {}
}

enum IslandDisplayMode: String {
    case compact
    case active
    case expanded
}

enum IslandMotion {
    static let duration: CFTimeInterval = 0.32
    static let curve = Animation.timingCurve(0.2, 0.85, 0.25, 1.0, duration: 0.32)
    static let caCurve = CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.25, 1.0)
    static let viewTransition = AnyTransition.opacity.combined(with: .scale(scale: 0.96, anchor: .top))
}

final class HeadUnitUIState: ObservableObject {
    @Published var showInput = false
    @Published var draft = ""
    @Published var mode: IslandDisplayMode = .compact
    @Published var dynamicIslandEnabled = true
    @Published var usesNotchPosition = false
    @Published var notchWidth: CGFloat = 179
    @Published var notchHeight: CGFloat = 32
    @Published var previewActive = false
    @Published var inputFocused = false
    @Published var focusRequestID = 0

    var onExpandRequest: ((Bool) -> Void)?
    var onCollapseRequest: (() -> Void)?
    var onUserInteraction: (() -> Void)?
}

private enum IslandPalette {
    static let notchBlack = Color(red: 0, green: 0, blue: 0)
    static let floatingFill = Color(red: 0.07, green: 0.08, blue: 0.10)
    static let captionText = Color.white.opacity(0.78)
    static let inputFill = Color.white.opacity(0.10)
    static let placeholderText = Color.white.opacity(0.42)
    static let sendBlue = Color(red: 0.12, green: 0.56, blue: 1.0)
    static let approveGreen = Color(red: 0.18, green: 0.64, blue: 0.36)
    static let summaryText = Color(red: 1.0, green: 0.92, blue: 0.74)
    static let cyan = Color(red: 0.16, green: 0.70, blue: 0.94)
    static let actionOrange = Color(red: 0.96, green: 0.56, blue: 0.18)
    static let speakGreen = Color(red: 0.22, green: 0.78, blue: 0.46)
    static let idleGray = Color(red: 0.46, green: 0.58, blue: 0.72)
}

// Thin 5-bar waveform driven by real microphone level with gentle idle breathing.
private struct WaveformBars: View {
    let level: Float
    let color: Color
    @State private var smoothLevel: Float = 0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.05)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let lv = min(1.0, max(0.0, Double(smoothLevel)))
            HStack(spacing: 2.5) {
                ForEach(0..<5, id: \.self) { i in
                    let gains: [Double] = [0.68, 0.92, 1.0, 0.86, 0.62]
                    let breath = (sin(t * 2.4 + Double(i) * 0.95) + 1.0) * 0.5
                    let shimmer = (sin(t * 10.5 + Double(i) * 1.7) + 1.0) * 0.5
                    let idleH = 3.5 + 2.5 * breath
                    let voiceH = 4.5 + lv * 13.5 * (gains[i] * 0.7 + shimmer * 0.3)
                    let blend = min(1.0, lv * 2.5)
                    let h = min(18.0, max(3.0, idleH * (1.0 - blend) + voiceH * blend))
                    RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                        .fill(color)
                        .frame(width: 2.5, height: h)
                }
            }
            .frame(width: 23, height: 22, alignment: .center)
        }
        .frame(width: 23, height: 22)
        .onChange(of: level) { _, newValue in
            withAnimation(.linear(duration: 0.12)) { smoothLevel = newValue }
        }
    }
}

struct HeadUnitView: View {
    @ObservedObject var state: AppState
    @ObservedObject var ui: HeadUnitUIState
    let actions: HeadUnitActions

    @FocusState private var inputFocused: Bool
    @State private var approvalProgress: Double = 1.0
    @State private var remainingSeconds: Int = 25
    @State private var breathe = false
    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var displayTitle: String {
        ui.previewActive ? "聆听中" : state.statusTitle
    }

    // Live streaming ASR partial takes priority over the settled caption.
    private var displayCaption: String {
        if ui.previewActive && state.liveTranscript.isEmpty {
            return "正在聆听语音指令，可帮你整理会议纪要"
        }
        let live = state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !live.isEmpty { return live }
        return state.caption
    }

    private var dotColor: Color {
        if ui.previewActive { return IslandPalette.cyan }
        switch state.serverState {
        case "acting": return IslandPalette.actionOrange
        case "speaking": return IslandPalette.speakGreen
        case "listening", "user_speaking": return state.sessionActive || !state.liveTranscript.isEmpty ? IslandPalette.cyan : IslandPalette.idleGray
        case "interrupted": return IslandPalette.actionOrange
        default: return state.sessionActive ? IslandPalette.cyan : IslandPalette.idleGray
        }
    }

    private var waveformColor: Color {
        if ui.previewActive { return IslandPalette.cyan }
        switch state.serverState {
        case "acting": return IslandPalette.actionOrange
        case "speaking": return IslandPalette.speakGreen
        default: return IslandPalette.cyan
        }
    }

    private var fallbackCornerRadius: CGFloat {
        ui.mode == .expanded ? 20 : IslandMetrics.activeHeight / 2
    }

    var body: some View {
        Group {
            if ui.usesNotchPosition && ui.mode == .compact {
                notchCompactBody
                    .transition(.opacity)
            } else if ui.usesNotchPosition && state.approval == nil {
                // All non-approval notch states stay INSIDE the notch-height wing band (never a card below).
                notchWingContent
                    .transition(.opacity)
            } else if ui.usesNotchPosition {
                expandedContent
                    .background(UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 14, bottomTrailingRadius: 14, topTrailingRadius: 0, style: .continuous).fill(IslandPalette.notchBlack))
                    .transition(.opacity)
            } else {
                // Fallback below the menu bar: unified dark rounded capsule/card style.
                if ui.mode == .compact {
                    fallbackCompactContent
                        .background(Capsule().fill(IslandPalette.floatingFill))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 0.5))
                        .transition(IslandMotion.viewTransition)
                } else if ui.mode == .active {
                    activeContent
                        .background(Capsule().fill(IslandPalette.floatingFill))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 0.5))
                        .transition(IslandMotion.viewTransition)
                } else {
                    expandedContent
                        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(IslandPalette.floatingFill))
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.5))
                        .transition(IslandMotion.viewTransition)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: ui.mode == .expanded ? .top : .center)
        .animation(IslandMotion.curve, value: ui.mode)
        .animation(.easeInOut(duration: 0.25), value: state.serverState)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                breathe = true
            }
        }
        .onReceive(timer) { _ in
            if let approval = state.approval {
                // AppDelegate owns the 25s auto-reject timer; view only renders progress.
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
        .onChange(of: ui.draft) {
            ui.onUserInteraction?()
        }
        .onChange(of: ui.mode) {
            if ui.mode != .expanded { inputFocused = false }
        }
    }

    private func notchTopFlushShape(_ radius: CGFloat) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: radius, bottomTrailingRadius: radius, topTrailingRadius: 0, style: .continuous)
    }

    // Compact notch mode: pure-black notch fill with top corners flush to screen top and tiny LED INSIDE chin.
    private var notchCompactBody: some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(IslandPalette.notchBlack)
                .frame(width: max(120, ui.notchWidth), height: ui.notchHeight)
            Circle()
                .fill(dotColor.opacity(breathe ? 0.65 : 1.0))
                .frame(width: IslandMetrics.ledDotSize, height: IslandMetrics.ledDotSize)
                .shadow(color: dotColor.opacity(0.5), radius: 2.0)
                .padding(.top, max(0, ui.notchHeight - 9))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .onTapGesture { actions.onOpenConsole() }
        .help("QwenDive：点击打开控制台")
    }

    // Notch-wing active/expanded view: same height as notch (y=0..notchHeight).
    // Left wing shows dot + smooth waveform; center camera cutout stays clear; right wing shows short status title.
    private var notchWingContent: some View {
        let wingW = IslandMetrics.notchWingWidth
        let gapW = max(0, ui.notchWidth - 2)
        return ZStack {
            notchTopFlushShape(10)
                .fill(IslandPalette.notchBlack)
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 4.5, height: 4.5)
                    WaveformBars(level: state.voiceLevel, color: waveformColor)
                        .scaleEffect(0.78)
                        .frame(width: 19, height: 18)
                        .allowsHitTesting(false)
                }
                .frame(width: wingW, alignment: .center)

                Spacer()
                    .frame(width: gapW)
                    .allowsHitTesting(false)

                Text(displayTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: displayTitle)
                    .frame(width: wingW, alignment: .center)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { actions.onOpenConsole() }
        .help("QwenDive：点击查看详情或在控制台输入指令")
    }

    private var fallbackCompactContent: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(displayTitle)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.white)
                .fixedSize()
            if !displayCaption.isEmpty && displayCaption != displayTitle {
                Text(displayCaption)
                    .font(.system(size: 11))
                    .foregroundColor(IslandPalette.captionText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Capsule())
        .onTapGesture { ui.onExpandRequest?(true) }
        .help("QwenDive：悬停或点击展开")
    }

    private var activeContent: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                WaveformBars(level: state.voiceLevel, color: waveformColor)
                    .allowsHitTesting(false)
                Text(displayTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white)
                    .fixedSize()
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: displayTitle)
                if !displayCaption.isEmpty && displayCaption != displayTitle {
                    Text(displayCaption)
                        .font(.system(size: 11.5))
                        .foregroundColor(IslandPalette.captionText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { ui.onExpandRequest?(true) }

            Button {
                ui.onUserInteraction?()
                actions.onStop()
            } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.42).opacity(0.9))
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("停止 / 打断")
        }
        .padding(.horizontal, 14)
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            expandedHeaderRow
                .frame(height: state.approval == nil ? 24 : 22)
            if let approval = state.approval {
                Spacer().frame(height: 6)
                Text(approval.summary)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(IslandPalette.summaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: approvalSummaryHeight(approval.summary), alignment: .topLeading)
                Spacer().frame(height: 10)
                approvalBottomRow(approval)
                    .frame(height: 22)
            } else {
                Spacer().frame(height: 8)
                inputRow
                    .frame(height: 28)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, state.approval == nil ? 10 : 10)
        .padding(.bottom, state.approval == nil ? 10 : 12)
    }

    private var expandedHeaderRow: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(displayTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
                .fixedSize()
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.2), value: displayTitle)
            if state.approval?.sensitive == true {
                Text("敏感")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(IslandPalette.actionOrange)
                    .fixedSize()
            }
            Text(displayCaption)
                .font(.system(size: 11.5))
                .foregroundColor(IslandPalette.captionText)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Button {
                    ui.onUserInteraction?()
                    actions.onToggleActive()
                } label: {
                    Image(systemName: state.sessionActive ? "mic.fill" : "mic.slash")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.8))
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(state.sessionActive ? "休眠（关闭麦克风）" : "唤醒（开启麦克风）")

                Button {
                    ui.onUserInteraction?()
                    actions.onStop()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.white.opacity(0.8))
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("停止 / 打断")

                Button {
                    ui.onUserInteraction?()
                    ui.onCollapseRequest?()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.8))
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("收起面板")
            }
        }
    }

    private var inputRow: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                if ui.draft.isEmpty {
                    Text("输入指令…")
                        .font(.system(size: 12))
                        .foregroundColor(IslandPalette.placeholderText)
                        .allowsHitTesting(false)
                }
                TextField("", text: $ui.draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(.white)
                    .focused($inputFocused)
                    .accessibilityLabel("指令输入")
                    .onSubmit { submitDraft() }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(IslandPalette.inputFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(inputFocused ? IslandPalette.sendBlue.opacity(0.65) : Color.white.opacity(0.08), lineWidth: 1)
                    )
            )

            Button {
                ui.onUserInteraction?()
                submitDraft()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 22))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, IslandPalette.sendBlue)
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("发送指令")
        }
    }

    private func approvalBottomRow(_ approval: ApprovalInfo) -> some View {
        HStack(spacing: 8) {
            Text("\(remainingSeconds)s")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundColor(Color.white.opacity(0.62))
                .fixedSize()

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.12))
                    Capsule()
                        .fill(approvalProgress < 0.2 ? IslandPalette.actionOrange : IslandPalette.cyan)
                        .frame(width: max(0, geo.size.width * CGFloat(approvalProgress)))
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 2)

            Button {
                actions.onApprove(false)
            } label: {
                Text("拒绝")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 22)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .help("拒绝此操作")

            Button {
                actions.onApprove(true)
            } label: {
                Text("批准")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 22)
                    .background(Capsule().fill(IslandPalette.approveGreen))
            }
            .buttonStyle(.plain)
            .help("批准此操作")
        }
    }

    private func submitDraft() {
        let text = ui.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        ui.draft = ""
        actions.onSubmitText(text)
    }
}

// Layer-backed hosting view with dynamic tracking area for hover-to-expand UX.
private final class HeadUnitHostingView: NSHostingView<HeadUnitView> {
    var onHoverChange: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverArea {
            removeTrackingArea(existing)
            hoverArea = nil
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChange?(false)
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
        let notchHeight: CGFloat
        let safeTop: CGFloat
        let auxLeftWidth: CGFloat
        let auxRightWidth: CGFloat
    }

    private let panel: NSPanel
    private let hostingView: HeadUnitHostingView
    private let uiState: HeadUnitUIState
    private let state: AppState
    private let actions: HeadUnitActions
    private var cancellables = Set<AnyCancellable>()

    private let isPreviewExpanded: Bool
    private let isPreviewActive: Bool
    private var lastInteractionDate = Date()
    private var lastActiveSignalDate = Date.distantPast
    private var lastLiveTranscriptDate = Date.distantPast
    private var lastCaptionChangeDate = Date.distantPast
    private var lastCaptionValue: String
    private var suppressActiveUntil = Date.distantPast
    private var suppressedServerState: String? = nil
    private var wasApprovalPresent = false
    private var isHovering = false
    private var hoverExpandItem: DispatchWorkItem?
    private var hoverCollapseItem: DispatchWorkItem?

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
        hostingView = HeadUnitHostingView(rootView: root)
        panel = HeadUnitPanel(
            contentRect: NSRect(x: 0, y: 0, width: 412, height: 80),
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

        // Transparent hostingView directly as contentView: nothing bleeds around rounded corners.
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView

        hostingView.onHoverChange = { [weak self] hovering in
            self?.handleHoverChange(hovering)
        }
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

        state.$liveTranscript
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                guard let self else { return }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.lastLiveTranscriptDate = Date()
                }
                self.evaluateMode()
                self.applyLayout(animated: true)
            }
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

    deinit {
        hoverExpandItem?.cancel()
        hoverCollapseItem?.cancel()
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
        var width = validAux ? (screen.frame.width - (auxL.width + auxR.width)) : (insets.top > 0 ? 179 : 200)
        if width <= 0 { width = 179 }
        width = min(230, max(160, width))
        let notchH: CGFloat = auxL.height > 0 ? auxL.height : (insets.top > 0 ? insets.top : 32)
        return NotchGeometry(
            hasNotch: hasNotch,
            notchWidth: width,
            notchHeight: notchH,
            safeTop: insets.top,
            auxLeftWidth: auxL.width,
            auxRightWidth: auxR.width
        )
    }

    private func computeLayout(for mode: IslandDisplayMode) -> (rect: NSRect, cornerRadius: CGFloat) {
        guard let screen = NSScreen.screens.first else {
            return (NSRect(x: 0, y: 0, width: IslandMetrics.activeWidth, height: IslandMetrics.activeHeight), 19)
        }
        let geo = notchGeometry(for: screen)
        let notchPlacement = uiState.dynamicIslandEnabled && geo.hasNotch
        if uiState.notchWidth != geo.notchWidth { uiState.notchWidth = geo.notchWidth }
        if uiState.notchHeight != geo.notchHeight { uiState.notchHeight = geo.notchHeight }

        let summary = state.approval?.summary ?? ""
        let spec = IslandMetrics.panelSizeAndTopOffset(
            mode: mode,
            hasApproval: state.approval != nil,
            approvalSummary: summary,
            isNotch: notchPlacement,
            notchWidth: geo.notchWidth,
            notchHeight: geo.notchHeight
        )
        let w = min(spec.size.width, screen.frame.width - 40)
        let h = spec.size.height
        let topY = screen.frame.maxY - spec.topOffsetFromScreenTop
        let rect = NSRect(x: screen.frame.midX - w / 2, y: topY - h, width: w, height: h)
        let radius: CGFloat = (mode == .compact && !notchPlacement) ? h / 2 : (mode == .active ? h / 2 : 20)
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
                context.duration = IslandMotion.duration
                context.timingFunction = IslandMotion.caCurve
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

    private func setMode(_ next: IslandDisplayMode) {
        guard uiState.mode != next else { return }
        withAnimation(IslandMotion.curve) {
            uiState.mode = next
        }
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
                setMode(.expanded)
            }
            return
        }

        if wasApprovalPresent {
            wasApprovalPresent = false
            if uiState.mode == .expanded, uiState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !uiState.inputFocused {
                lastActiveSignalDate = state.sessionActive ? now : lastActiveSignalDate
                setMode(restingMode(now: now))
                return
            }
            lastInteractionDate = now
        }

        if state.caption != lastCaptionValue {
            lastCaptionValue = state.caption
            if !state.caption.isEmpty, !state.caption.hasPrefix("待唤醒"), state.caption != "休眠" {
                lastCaptionChangeDate = now
            }
        }
        evaluateMode()
    }

    private var isActiveNow: Bool {
        if isPreviewActive { return true }
        if state.serverState == "acting" || state.serverState == "speaking" { return true }
        // Keep the notch-wing band visibly expanded whenever listening on an active session;
        // only retract to plain notch micro-LED when sleeping / inactive (idle standby).
        if state.sessionActive && (state.serverState == "listening" || state.serverState == "user_speaking") { return true }
        if !state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           Date().timeIntervalSince(lastLiveTranscriptDate) < 2.5 { return true }
        return false
    }

    private func restingMode(now: Date) -> IslandDisplayMode {
        if isActiveNow { return .active }
        let lastSignal = max(lastActiveSignalDate, lastCaptionChangeDate)
        if now.timeIntervalSince(lastSignal) < 5.0 { return .active }
        return .compact
    }

    private func evaluateMode() {
        if isPreviewExpanded {
            if uiState.mode != .expanded { setMode(.expanded) }
            return
        }
        if state.approval != nil {
            if uiState.mode != .expanded { setMode(.expanded) }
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
                && !isHovering
                && !uiState.inputFocused
                && uiState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if canAutoCollapse && now.timeIntervalSince(lastInteractionDate) >= 9.0 {
                lastInteractionDate = .distantPast
                setMode(restingMode(now: now))
            }
            return
        }

        var target = restingMode(now: now)
        if target == .active, now < suppressActiveUntil, state.serverState == suppressedServerState, !isPreviewActive {
            target = .compact
        }
        if uiState.mode != target {
            setMode(target)
        }
    }

    private func handleHoverChange(_ hovering: Bool) {
        isHovering = hovering
        hoverCollapseItem?.cancel()
        hoverCollapseItem = nil

        if hovering {
            lastInteractionDate = Date()
            hoverExpandItem?.cancel()
            guard uiState.mode == .compact, !isPreviewExpanded, !isPreviewActive, state.approval == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard self.isHovering, self.panel.isVisible, self.uiState.mode == .compact, self.state.approval == nil else { return }
                self.setMode(.active)
            }
            hoverExpandItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: item)
        } else {
            hoverExpandItem?.cancel()
            hoverExpandItem = nil
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard !self.isHovering, self.panel.isVisible, self.state.approval == nil else { return }
                guard !self.uiState.inputFocused,
                      self.state.approval == nil,
                      self.uiState.mode != .compact,
                      !self.isPreviewExpanded else { return }
                self.setMode(self.restingMode(now: Date()))
            }
            hoverCollapseItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
        }
    }

    private func expandInteractive(focusInput: Bool) {
        lastInteractionDate = Date()
        suppressActiveUntil = .distantPast
        if uiState.mode != .expanded {
            setMode(.expanded)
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
            setMode(.compact)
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

// MARK: - Off-screen visual preview (no persistent window, no mic, no network)

private final class IslandPreviewBackdropView: NSView {
    private let rowCount = 4
    private let rowHeight: CGFloat = 300
    private let canvasWidth: CGFloat = 1200

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        for i in 0..<rowCount {
            let rowTop = CGFloat(i) * rowHeight
            let pageRect = NSRect(x: 0, y: rowTop, width: canvasWidth, height: rowHeight)
            let gradient = NSGradient(
                starting: NSColor(calibratedRed: 0.62, green: 0.82, blue: 0.95, alpha: 1),
                ending: NSColor(calibratedRed: 0.78, green: 0.90, blue: 0.99, alpha: 1)
            )
            gradient?.draw(in: pageRect, angle: -90)

            // Subtle webpage content blocks on both sides, away from the center island column.
            let cardColor = NSColor.white.withAlphaComponent(0.42)
            for cardX in [70.0, 810.0] as [CGFloat] {
                let card = NSBezierPath(roundedRect: NSRect(x: cardX, y: rowTop + 92, width: 320, height: 156), xRadius: 10, yRadius: 10)
                cardColor.setFill()
                card.fill()
                for line in 0..<5 {
                    let lineRect = NSRect(x: cardX + 22, y: rowTop + 114 + CGFloat(line) * 24, width: CGFloat(line % 3 == 2 ? 190 : 270), height: 8)
                    NSColor(calibratedWhite: 0.45, alpha: 0.25).setFill()
                    NSBezierPath(roundedRect: lineRect, xRadius: 4, yRadius: 4).fill()
                }
            }

            // Menu bar strip + menu titles so spacing next to the notch is easy to judge.
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: rowTop, width: canvasWidth, height: 32)).fill()
            NSColor.black.withAlphaComponent(0.08).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: rowTop + 31.5, width: canvasWidth, height: 0.5)).fill()

            let menuAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: NSColor(calibratedWhite: 0.18, alpha: 1.0),
            ]
            ("访达   文件   编辑   显示   前往   窗口   帮助" as NSString).draw(
                at: NSPoint(x: 36, y: rowTop + 8),
                withAttributes: menuAttrs
            )
            let clock = "100%   10:24" as NSString
            let clockSize = clock.size(withAttributes: menuAttrs)
            clock.draw(
                at: NSPoint(x: canvasWidth - 36 - clockSize.width, y: rowTop + 8),
                withAttributes: menuAttrs
            )

            // Simulated physical hardware notch: 179 x 32 pure #000000 + camera/sensor circles.
            let notchRect = NSRect(x: (canvasWidth - 179) / 2, y: rowTop, width: 179, height: 32)
            NSColor(calibratedRed: 0, green: 0, blue: 0, alpha: 1).setFill()
            NSBezierPath(rect: notchRect).fill()
            NSColor(calibratedWhite: 0.05, alpha: 1.0).setFill()
            for cx in [notchRect.midX - 20, notchRect.midX + 20] {
                NSBezierPath(ovalIn: NSRect(x: cx - 12, y: notchRect.minY + 4, width: 24, height: 24)).fill()
            }

            // Row label placed far to the bottom-left, away from the island.
            let labels = [
                "A · 刘海常态（纯黑融入物理刘海 · 下巴内侧微灯）",
                "B · 刘海内活跃态（同刘海高度 · 左翼声纹 / 右翼状态 · 避开摄像头）",
                "C · 刘海内展开态（同刘海高度 · 不再向下掉卡片）",
                "C · 审批态（紧贴刘海下巴 · 无白缝一体延伸）",
            ]
            let labelAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor(calibratedWhite: 0.22, alpha: 1.0),
            ]
            (labels[i] as NSString).draw(at: NSPoint(x: 40, y: rowTop + 262), withAttributes: labelAttrs)
        }
    }
}

func renderIslandDesignPreviewPNG(to path: String) -> Bool {
    let width: CGFloat = 1200
    let height: CGFloat = 1200
    let rowHeight: CGFloat = 300
    let notchWidth: CGFloat = 179
    let notchHeight: CGFloat = 32

    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: width, height: height),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.appearance = NSAppearance(named: .darkAqua)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.isReleasedWhenClosed = false

    let backdrop = IslandPreviewBackdropView(frame: NSRect(x: 0, y: 0, width: width, height: height))
    backdrop.wantsLayer = true
    window.contentView = backdrop

    let noopActions = HeadUnitActions(
        onToggleActive: {},
        onSubmitText: { _ in },
        onStop: {},
        onApprove: { _ in }
    )

    // Scene builders for A, B, C and approval C at the exact production sizes/offsets.
    func makeScene(row: Int, configureState: (AppState) -> Void, configureUI: (HeadUnitUIState) -> Void, draft: String = "") {
        let appState = AppState(serverURLDisplay: "preview")
        configureState(appState)
        let ui = HeadUnitUIState()
        ui.dynamicIslandEnabled = true
        ui.usesNotchPosition = true
        ui.notchWidth = notchWidth
        ui.notchHeight = notchHeight
        ui.draft = draft
        configureUI(ui)

        let spec = IslandMetrics.panelSizeAndTopOffset(
            mode: ui.mode,
            hasApproval: appState.approval != nil,
            approvalSummary: appState.approval?.summary ?? "",
            isNotch: true,
            notchWidth: notchWidth,
            notchHeight: notchHeight
        )
        let root = HeadUnitView(state: appState, ui: ui, actions: noopActions)
        let hosting = NSHostingView(rootView: root)
        hosting.wantsLayer = true
        let rowTop = CGFloat(row) * rowHeight
        hosting.frame = NSRect(
            x: (width - spec.size.width) / 2,
            y: rowTop + spec.topOffsetFromScreenTop,
            width: spec.size.width,
            height: spec.size.height
        )
        backdrop.addSubview(hosting)
    }

    makeScene(
        row: 0,
        configureState: { s in
            s.sessionActive = false
            s.serverState = "sleeping"
            s.caption = "待唤醒"
        },
        configureUI: { ui in
            ui.mode = .compact
        }
    )

    makeScene(
        row: 1,
        configureState: { s in
            s.sessionActive = true
            s.serverState = "listening"
            s.caption = "聆听中"
            s.liveTranscript = "帮我把这段会议纪要整理成三点结论"
            s.voiceLevel = 0.68
        },
        configureUI: { ui in
            ui.mode = .active
        }
    )

    makeScene(
        row: 2,
        configureState: { s in
            s.sessionActive = true
            s.serverState = "listening"
            s.caption = "好的，我来帮你梳理这份文档的重点内容"
            s.voiceLevel = 0.15
        },
        configureUI: { ui in
            ui.mode = .expanded
        }
    )

    makeScene(
        row: 3,
        configureState: { s in
            s.sessionActive = true
            s.serverState = "acting"
            s.caption = "等待确认后执行"
            s.approval = ApprovalInfo(
                summary: "即将执行终端命令：清理过期构建缓存目录，释放磁盘空间。此操作会删除临时文件。",
                sensitive: true,
                expiresAt: Date().addingTimeInterval(19)
            )
        },
        configureUI: { ui in
            ui.mode = .expanded
        }
    )

    // Lay out and let SwiftUI + timers render offscreen without ordering any window on screen.
    backdrop.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    backdrop.displayIfNeeded()
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.45))
    backdrop.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    CATransaction.flush()

    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(width),
        pixelsHigh: Int(height),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 32
    ) else { return false }

    guard let graphics = NSGraphicsContext(bitmapImageRep: rep) else { return false }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphics
    let ctx = graphics.cgContext
    ctx.translateBy(x: 0, y: height)
    ctx.scaleBy(x: 1, y: -1)
    backdrop.layer?.render(in: ctx)
    NSGraphicsContext.restoreGraphicsState()

    window.contentView = nil
    window.close()

    guard let data = rep.representation(using: .png, properties: [:]) else { return false }
    do {
        try data.write(to: URL(fileURLWithPath: path))
        FileHandle.standardOutput.write(Data("island_preview_saved path=\(path) size=\(Int(width))x\(Int(height))\n".utf8))
        return true
    } catch {
        FileHandle.standardOutput.write(Data("island_preview_error \(error)\n".utf8))
        return false
    }
}
