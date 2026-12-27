import AppKit
import Combine
import QuartzCore
import SwiftUI

func approvalSummaryHeight(_ summary: String) -> CGFloat {
    let rect = (summary as NSString).boundingRect(with: NSSize(width: 384, height: 200), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium)], context: nil)
    return min(34, max(30, ceil(rect.height)))
}

enum IslandDisplayMode: String { case compact, active, expanded }

enum IslandMetrics {
    static let activeWidth: CGFloat = 304, activeHeight: CGFloat = 38, expandedWidth: CGFloat = 412, expandedHeight: CGFloat = 80
    static let notchWingWidth: CGFloat = 52, fallbackTopInset: CGFloat = 38, fallbackCompactWidth: CGFloat = 248, fallbackCompactHeight: CGFloat = 32

    static func panelSizeAndTopOffset(mode: IslandDisplayMode, hasApproval: Bool, approvalSummary: String, isNotch: Bool, notchWidth: CGFloat, notchHeight: CGFloat) -> (size: CGSize, topOffsetFromScreenTop: CGFloat) {
        let appH = 82 + approvalSummaryHeight(approvalSummary)
        switch mode {
        case .compact: return isNotch ? (CGSize(width: max(120, notchWidth), height: notchHeight), 0) : (CGSize(width: fallbackCompactWidth, height: fallbackCompactHeight), fallbackTopInset)
        case .active: return isNotch ? (CGSize(width: notchWidth + notchWingWidth * 2, height: notchHeight), 0) : (CGSize(width: activeWidth, height: activeHeight), fallbackTopInset)
        case .expanded:
            if isNotch { return hasApproval ? (CGSize(width: expandedWidth, height: appH), notchHeight) : (CGSize(width: notchWidth + notchWingWidth * 2, height: notchHeight), 0) }
            return (CGSize(width: hasApproval ? expandedWidth : activeWidth, height: hasApproval ? appH : expandedHeight), fallbackTopInset)
        }
    }
}

struct HeadUnitActions {
    var onToggleActive: () -> Void; var onSubmitText: (String) -> Void; var onStop: () -> Void; var onApprove: (Bool) -> Void; var onOpenConsole: () -> Void = {}
}

enum IslandMotion {
    static let duration: CFTimeInterval = 0.32
    static let curve = Animation.timingCurve(0.2, 0.85, 0.25, 1.0, duration: 0.32)
    static let caCurve = CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.25, 1.0)
    static let viewTransition = AnyTransition.opacity.combined(with: .scale(scale: 0.96, anchor: .top))
}

final class HeadUnitUIState: ObservableObject {
    @Published var showInput = false; @Published var draft = ""; @Published var mode: IslandDisplayMode = .compact
    @Published var dynamicIslandEnabled = true; @Published var usesNotchPosition = false
    @Published var notchWidth: CGFloat = 179; @Published var notchHeight: CGFloat = 32
    @Published var inputFocused = false; @Published var focusRequestID = 0
    var onExpandRequest: ((Bool) -> Void)?; var onCollapseRequest: (() -> Void)?; var onUserInteraction: (() -> Void)?
}

private enum IslandPalette {
    static let notchBlack = Color.black, floatingFill = Color(red: 0.07, green: 0.08, blue: 0.10)
    static let captionText = Color.white.opacity(0.78), inputFill = Color.white.opacity(0.10), placeholderText = Color.white.opacity(0.42)
    static let sendBlue = Color(red: 0.12, green: 0.56, blue: 1.0), approveGreen = Color(red: 0.18, green: 0.64, blue: 0.36)
    static let summaryText = Color(red: 1.0, green: 0.92, blue: 0.74), cyan = Color(red: 0.16, green: 0.70, blue: 0.94)
    static let actionOrange = Color(red: 0.96, green: 0.56, blue: 0.18), speakGreen = Color(red: 0.22, green: 0.78, blue: 0.46), idleGray = Color(red: 0.46, green: 0.58, blue: 0.72)
}

private struct WaveformBars: View {
    let level: Float; let color: Color
    @State private var smoothLevel: Float = 0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.05)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate, lv = min(1.0, max(0.0, Double(smoothLevel)))
            let gains: [Double] = [0.68, 0.92, 1.0, 0.86, 0.62], blend = min(1.0, lv * 2.5)
            HStack(spacing: 2.5) {
                ForEach(0..<5, id: \.self) { i in
                    let idleH = 3.5 + 2.5 * (sin(t * 2.4 + Double(i) * 0.95) + 1) * 0.5
                    let voiceH = 4.5 + lv * 13.5 * (gains[i] * 0.7 + (sin(t * 10.5 + Double(i) * 1.7) + 1) * 0.15)
                    RoundedRectangle(cornerRadius: 1.25, style: .continuous).fill(color).frame(width: 2.5, height: min(18, max(3, idleH * (1 - blend) + voiceH * blend)))
                }
            }.frame(width: 23, height: 22)
        }.frame(width: 23, height: 22).onChange(of: level) { _, v in withAnimation(.linear(duration: 0.12)) { smoothLevel = v } }
    }
}

struct HeadUnitView: View {
    @ObservedObject var state: AppState; @ObservedObject var ui: HeadUnitUIState; let actions: HeadUnitActions
    @FocusState private var inputFocused: Bool
    @State private var approvalProgress: Double = 1.0; @State private var remainingSeconds = 25; @State private var breathe = false
    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var displayCaption: String { let l = state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines); return l.isEmpty ? state.caption : l }
    private var dotColor: Color {
        switch state.serverState {
        case "acting", "interrupted": return IslandPalette.actionOrange
        case "speaking": return IslandPalette.speakGreen
        default: return (state.sessionActive || !state.liveTranscript.isEmpty) ? IslandPalette.cyan : IslandPalette.idleGray
        }
    }
    private var waveformColor: Color { state.serverState == "acting" ? IslandPalette.actionOrange : (state.serverState == "speaking" ? IslandPalette.speakGreen : IslandPalette.cyan) }

    var body: some View {
        Group {
            if ui.usesNotchPosition && ui.mode == .compact { notchCompactBody.transition(.opacity) }
            else if ui.usesNotchPosition && state.approval == nil { notchWingContent.transition(.opacity) }
            else if ui.usesNotchPosition { expandedContent.background(notchShape(14).fill(IslandPalette.notchBlack)).transition(.opacity) }
            else if ui.mode == .compact { fallbackCapsule(fallbackCompactContent) }
            else if ui.mode == .active { fallbackCapsule(activeContent) }
            else {
                expandedContent.background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(IslandPalette.floatingFill))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.5))
                    .transition(IslandMotion.viewTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: ui.mode == .expanded ? .top : .center)
        .animation(IslandMotion.curve, value: ui.mode).animation(.easeInOut(duration: 0.25), value: state.serverState)
        .onAppear { withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { breathe = true } }
        .onReceive(timer) { _ in
            if let ap = state.approval { let rem = ap.expiresAt.timeIntervalSince(Date()); approvalProgress = max(0, min(1, rem / 25)); remainingSeconds = max(0, Int(ceil(rem))) }
            else if approvalProgress != 1 { approvalProgress = 1; remainingSeconds = 25 }
        }
        .onChange(of: ui.focusRequestID) { inputFocused = true }
        .onChange(of: inputFocused) { if ui.inputFocused != inputFocused { ui.inputFocused = inputFocused; if inputFocused { ui.onUserInteraction?() } } }
        .onChange(of: ui.draft) { ui.onUserInteraction?() }
        .onChange(of: ui.mode) { if ui.mode != .expanded { inputFocused = false } }
    }

    private func notchShape(_ r: CGFloat) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: r, bottomTrailingRadius: r, topTrailingRadius: 0, style: .continuous)
    }
    private func fallbackCapsule<C: View>(_ content: C) -> some View {
        content.background(Capsule().fill(IslandPalette.floatingFill)).clipShape(Capsule()).overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 0.5)).transition(IslandMotion.viewTransition)
    }

    private var notchCompactBody: some View {
        ZStack(alignment: .top) {
            Rectangle().fill(IslandPalette.notchBlack).frame(width: max(120, ui.notchWidth), height: ui.notchHeight)
            Circle().fill(dotColor.opacity(breathe ? 0.65 : 1)).frame(width: 4.5, height: 4.5).shadow(color: dotColor.opacity(0.5), radius: 2).padding(.top, max(0, ui.notchHeight - 9))
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).contentShape(Rectangle()).onTapGesture { actions.onOpenConsole() }.help("QwenDive：点击打开控制台")
    }

    private var notchWingContent: some View {
        ZStack {
            notchShape(10).fill(IslandPalette.notchBlack)
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    Circle().fill(dotColor).frame(width: 4.5, height: 4.5)
                    WaveformBars(level: state.voiceLevel, color: waveformColor).scaleEffect(0.78).frame(width: 19, height: 18).allowsHitTesting(false)
                }.frame(width: IslandMetrics.notchWingWidth)
                Spacer().frame(width: max(0, ui.notchWidth - 2)).allowsHitTesting(false)
                Text(state.statusTitle).font(.system(size: 11.5, weight: .semibold)).foregroundColor(.white).lineLimit(1).minimumScaleFactor(0.8)
                    .contentTransition(.opacity).animation(.easeInOut(duration: 0.2), value: state.statusTitle).frame(width: IslandMetrics.notchWingWidth).allowsHitTesting(false)
            }
        }.contentShape(Rectangle()).onTapGesture { actions.onOpenConsole() }.help("QwenDive：点击查看详情或在控制台输入指令")
    }

    private var fallbackCompactContent: some View {
        HStack(spacing: 7) {
            Circle().fill(dotColor).frame(width: 6, height: 6)
            Text(state.statusTitle).font(.system(size: 11.5, weight: .medium)).foregroundColor(.white).fixedSize()
            if !displayCaption.isEmpty && displayCaption != state.statusTitle {
                Text(displayCaption).font(.system(size: 11)).foregroundColor(IslandPalette.captionText).lineLimit(1).truncationMode(.tail)
            }
        }.padding(.horizontal, 13).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Capsule()).onTapGesture { ui.onExpandRequest?(true) }.help("QwenDive：悬停或点击展开")
    }

    private var activeContent: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                WaveformBars(level: state.voiceLevel, color: waveformColor).allowsHitTesting(false)
                Text(state.statusTitle).font(.system(size: 12, weight: .medium)).foregroundColor(.white).fixedSize()
                if !displayCaption.isEmpty && displayCaption != state.statusTitle {
                    Text(displayCaption).font(.system(size: 11.5)).foregroundColor(IslandPalette.captionText).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                }
            }.contentShape(Rectangle()).onTapGesture { ui.onExpandRequest?(true) }
            Button { ui.onUserInteraction?(); actions.onStop() } label: {
                Image(systemName: "stop.circle.fill").font(.system(size: 18)).foregroundStyle(Color(red: 1, green: 0.45, blue: 0.42).opacity(0.9)).frame(width: 22, height: 26).contentShape(Rectangle())
            }.buttonStyle(.plain).help("停止 / 打断")
        }.padding(.horizontal, 14)
    }

    private func headerBtn(_ sym: String, size: CGFloat, help: String, action: @escaping () -> Void) -> some View {
        Button { ui.onUserInteraction?(); action() } label: {
            Image(systemName: sym).font(.system(size: size, weight: .medium)).foregroundStyle(Color.white.opacity(0.8)).frame(width: 22, height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain).help(help)
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Circle().fill(dotColor).frame(width: 6, height: 6)
                Text(state.statusTitle).font(.system(size: 12, weight: .medium)).foregroundColor(.white).fixedSize()
                if state.approval?.sensitive == true { Text("敏感").font(.system(size: 10, weight: .medium)).foregroundColor(IslandPalette.actionOrange).fixedSize() }
                Text(displayCaption).font(.system(size: 11.5)).foregroundColor(IslandPalette.captionText).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    headerBtn(state.sessionActive ? "mic.fill" : "mic.slash", size: 14, help: state.sessionActive ? "休眠（关闭麦克风）" : "唤醒（开启麦克风）", action: actions.onToggleActive)
                    headerBtn("stop.circle.fill", size: 15, help: "停止 / 打断", action: actions.onStop)
                    headerBtn("chevron.up", size: 12, help: "收起面板") { ui.onCollapseRequest?() }
                }
            }.frame(height: state.approval == nil ? 24 : 22)
            if let ap = state.approval {
                Spacer().frame(height: 6)
                Text(ap.summary).font(.system(size: 11.5, weight: .medium)).foregroundColor(IslandPalette.summaryText).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading).frame(height: approvalSummaryHeight(ap.summary), alignment: .topLeading)
                Spacer().frame(height: 10)
                HStack(spacing: 8) {
                    Text("\(remainingSeconds)s").font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundColor(Color.white.opacity(0.62)).fixedSize()
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.12))
                            Capsule().fill(approvalProgress < 0.2 ? IslandPalette.actionOrange : IslandPalette.cyan).frame(width: max(0, g.size.width * CGFloat(approvalProgress)))
                        }
                    }.frame(maxWidth: .infinity, maxHeight: 2)
                    Button { actions.onApprove(false) } label: { Text("拒绝").font(.system(size: 11, weight: .medium)).foregroundColor(.white).padding(.horizontal, 11).frame(height: 22).background(Capsule().fill(Color.white.opacity(0.14))) }.buttonStyle(.plain)
                    Button { actions.onApprove(true) } label: { Text("批准").font(.system(size: 11, weight: .medium)).foregroundColor(.white).padding(.horizontal, 11).frame(height: 22).background(Capsule().fill(IslandPalette.approveGreen)) }.buttonStyle(.plain)
                }.frame(height: 22)
            } else {
                Spacer().frame(height: 8)
                HStack(spacing: 8) {
                    ZStack(alignment: .leading) {
                        if ui.draft.isEmpty { Text("输入指令…").font(.system(size: 12)).foregroundColor(IslandPalette.placeholderText).allowsHitTesting(false) }
                        TextField("", text: $ui.draft).textFieldStyle(.plain).font(.system(size: 12)).foregroundColor(.white).focused($inputFocused).accessibilityLabel("指令输入").onSubmit { submitDraft() }
                    }.padding(.horizontal, 10).frame(height: 28).background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(IslandPalette.inputFill).overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(inputFocused ? IslandPalette.sendBlue.opacity(0.65) : Color.white.opacity(0.08), lineWidth: 1)))
                    Button { ui.onUserInteraction?(); submitDraft() } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 22)).symbolRenderingMode(.palette).foregroundStyle(Color.white, IslandPalette.sendBlue).frame(width: 24, height: 28).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("发送指令")
                }.frame(height: 28)
            }
        }.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, state.approval == nil ? 10 : 12)
    }

    private func submitDraft() { let t = ui.draft.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { return }; ui.draft = ""; actions.onSubmitText(t) }
}

private final class HeadUnitHostingView: NSHostingView<HeadUnitView> {
    var onHoverChange: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = hoverArea { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a); hoverArea = a
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateTrackingAreas() }
    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); onHoverChange?(true) }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); onHoverChange?(false) }
}

private final class HeadUnitPanel: NSPanel { override var canBecomeKey: Bool { true }; override var canBecomeMain: Bool { false } }

final class HeadUnitWindowController: NSObject {
    private let panel: NSPanel, hostingView: HeadUnitHostingView, uiState: HeadUnitUIState, state: AppState
    private var cancellables = Set<AnyCancellable>()
    private var lastInteractionDate = Date(), lastActiveSignalDate = Date.distantPast, lastLiveTranscriptDate = Date.distantPast, lastCaptionChangeDate = Date.distantPast
    private var lastCaptionValue: String, suppressActiveUntil = Date.distantPast, suppressedServerState: String?, wasApprovalPresent: Bool, isHovering = false
    private var hoverExpandItem: DispatchWorkItem?, hoverCollapseItem: DispatchWorkItem?

    init(state: AppState, actions: HeadUnitActions) {
        self.state = state; self.lastCaptionValue = state.caption; self.wasApprovalPresent = state.approval != nil
        let ui = HeadUnitUIState()
        ui.dynamicIslandEnabled = UserDefaults.standard.object(forKey: "qwendive.dynamicIslandMode") as? Bool ?? true
        self.uiState = ui
        hostingView = HeadUnitHostingView(rootView: HeadUnitView(state: state, ui: ui, actions: actions))
        panel = HeadUnitPanel(contentRect: NSRect(x: 0, y: 0, width: 412, height: 80), styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()

        panel.appearance = NSAppearance(named: .darkAqua); panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.level = .statusBar; panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false; panel.isMovableByWindowBackground = false; panel.becomesKeyOnlyIfNeeded = true
        panel.ignoresMouseEvents = false; panel.isReleasedWhenClosed = false
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor; panel.contentView = hostingView
        hostingView.onHoverChange = { [weak self] in self?.handleHoverChange($0) }
        ui.onExpandRequest = { [weak self] in self?.expandInteractive(focusInput: $0) }
        ui.onCollapseRequest = { [weak self] in self?.collapseToCompact() }
        ui.onUserInteraction = { [weak self] in self?.lastInteractionDate = Date() }
        applyLayout(animated: false); panel.orderFrontRegardless()

        Publishers.MergeMany([state.$serverState.map { _ in () }.eraseToAnyPublisher(), state.$sessionActive.map { _ in () }.eraseToAnyPublisher(), state.$caption.map { _ in () }.eraseToAnyPublisher(), state.$approval.map { _ in () }.eraseToAnyPublisher()])
            .receive(on: DispatchQueue.main).sink { [weak self] in self?.applyStateTransition(); self?.applyLayout(animated: true) }.store(in: &cancellables)
        state.$liveTranscript.receive(on: DispatchQueue.main).sink { [weak self] t in
            guard let self else { return }
            if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self.lastLiveTranscriptDate = Date() }
            self.evaluateMode(); self.applyLayout(animated: true)
        }.store(in: &cancellables)
        Publishers.CombineLatest(ui.$mode, ui.$dynamicIslandEnabled).receive(on: DispatchQueue.main).sink { [weak self] m, _ in
            guard let self else { return }
            if self.uiState.showInput != (m == .expanded) { self.uiState.showInput = (m == .expanded) }
            self.applyLayout(animated: true)
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSNotification.Name("QwenDiveDynamicIslandModeChanged")).receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.uiState.dynamicIslandEnabled = UserDefaults.standard.object(forKey: "qwendive.dynamicIslandMode") as? Bool ?? true
            self.evaluateMode(); self.applyLayout(animated: true)
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification).receive(on: DispatchQueue.main).sink { [weak self] _ in self?.applyLayout(animated: false) }.store(in: &cancellables)
        Timer.publish(every: 0.5, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.evaluateMode() }.store(in: &cancellables)
    }

    deinit { hoverExpandItem?.cancel(); hoverCollapseItem?.cancel() }

    private func notchGeo(for screen: NSScreen) -> (hasNotch: Bool, w: CGFloat, h: CGFloat) {
        let ins = screen.safeAreaInsets, l = screen.auxiliaryTopLeftArea ?? .zero, r = screen.auxiliaryTopRightArea ?? .zero
        let validAux = l.width > 0 && r.width > 0 && l.maxX < r.minX
        let hasNotch = ins.top > 0 || (screen.auxiliaryTopLeftArea != nil && validAux)
        let rawW = validAux ? (screen.frame.width - l.width - r.width) : (ins.top > 0 ? 179 : 200)
        return (hasNotch, min(230, max(160, rawW <= 0 ? 179 : rawW)), l.height > 0 ? l.height : (ins.top > 0 ? ins.top : 32))
    }

    private func applyLayout(animated: Bool) {
        guard let screen = NSScreen.screens.first else { return }
        let geo = notchGeo(for: screen), notch = uiState.dynamicIslandEnabled && geo.hasNotch
        if uiState.usesNotchPosition != notch { uiState.usesNotchPosition = notch }
        if uiState.notchWidth != geo.w { uiState.notchWidth = geo.w }
        if uiState.notchHeight != geo.h { uiState.notchHeight = geo.h }
        let spec = IslandMetrics.panelSizeAndTopOffset(mode: uiState.mode, hasApproval: state.approval != nil, approvalSummary: state.approval?.summary ?? "", isNotch: notch, notchWidth: geo.w, notchHeight: geo.h)
        let w = min(spec.size.width, screen.frame.width - 40), h = spec.size.height
        let t = NSRect(x: screen.frame.midX - w / 2, y: screen.frame.maxY - spec.topOffsetFromScreenTop - h, width: w, height: h), f = panel.frame
        guard abs(f.origin.x - t.origin.x) >= 0.5 || abs(f.origin.y - t.origin.y) >= 0.5 || abs(f.size.width - t.size.width) >= 0.5 || abs(f.size.height - t.size.height) >= 0.5 else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in ctx.duration = IslandMotion.duration; ctx.timingFunction = IslandMotion.caCurve; ctx.allowsImplicitAnimation = true; panel.animator().setFrame(t, display: true) }
        } else { panel.setFrame(t, display: true, animate: false) }
    }

    private func setMode(_ next: IslandDisplayMode) { if uiState.mode != next { withAnimation(IslandMotion.curve) { uiState.mode = next } } }

    private func applyStateTransition() {
        let now = Date()
        if state.approval != nil { if !wasApprovalPresent { lastInteractionDate = now }; wasApprovalPresent = true; setMode(.expanded); return }
        if wasApprovalPresent {
            wasApprovalPresent = false
            if uiState.mode == .expanded, uiState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !uiState.inputFocused {
                if state.sessionActive { lastActiveSignalDate = now }; setMode(restingMode(now: now)); return
            }
            lastInteractionDate = now
        }
        if state.caption != lastCaptionValue {
            lastCaptionValue = state.caption
            if !state.caption.isEmpty, !state.caption.hasPrefix("待唤醒"), state.caption != "休眠" { lastCaptionChangeDate = now }
        }
        evaluateMode()
    }

    private var isActiveNow: Bool {
        state.serverState == "acting" || state.serverState == "speaking"
            || (state.sessionActive && (state.serverState == "listening" || state.serverState == "user_speaking"))
            || (!state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && Date().timeIntervalSince(lastLiveTranscriptDate) < 2.5)
    }
    private func restingMode(now: Date) -> IslandDisplayMode { isActiveNow || now.timeIntervalSince(max(lastActiveSignalDate, lastCaptionChangeDate)) < 5.0 ? .active : .compact }

    private func evaluateMode() {
        if state.approval != nil { setMode(.expanded); return }
        let now = Date()
        if isActiveNow { lastActiveSignalDate = now; if state.serverState != suppressedServerState { suppressActiveUntil = .distantPast } }
        if uiState.mode == .expanded {
            if !isHovering && !uiState.inputFocused && uiState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && now.timeIntervalSince(lastInteractionDate) >= 9 {
                lastInteractionDate = .distantPast; setMode(restingMode(now: now))
            }
            return
        }
        var target = restingMode(now: now)
        if target == .active && now < suppressActiveUntil && state.serverState == suppressedServerState { target = .compact }
        setMode(target)
    }

    private func handleHoverChange(_ hovering: Bool) {
        isHovering = hovering; hoverCollapseItem?.cancel(); hoverCollapseItem = nil; hoverExpandItem?.cancel(); hoverExpandItem = nil
        if hovering {
            lastInteractionDate = Date()
            guard uiState.mode == .compact, state.approval == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                if let self, self.isHovering, self.panel.isVisible, self.uiState.mode == .compact, self.state.approval == nil { self.setMode(.active) }
            }
            hoverExpandItem = item; DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: item)
        } else {
            let item = DispatchWorkItem { [weak self] in
                if let self, !self.isHovering, self.panel.isVisible, self.state.approval == nil, !self.uiState.inputFocused, self.uiState.mode != .compact { self.setMode(self.restingMode(now: Date())) }
            }
            hoverCollapseItem = item; DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
        }
    }

    private func expandInteractive(focusInput: Bool) {
        lastInteractionDate = Date(); suppressActiveUntil = .distantPast
        if uiState.mode != .expanded { setMode(.expanded) } else { applyLayout(animated: true) }
        if focusInput {
            uiState.focusRequestID += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in if let self, self.panel.isVisible, self.uiState.mode == .expanded { self.panel.makeKey() } }
        }
    }

    private func collapseToCompact() { lastInteractionDate = Date(); suppressActiveUntil = Date().addingTimeInterval(8); suppressedServerState = state.serverState; setMode(.compact) }
    func setVisible(_ visible: Bool) { if visible { applyLayout(animated: false); panel.orderFrontRegardless() } else { panel.orderOut(nil) } }
}
