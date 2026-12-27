import AppKit
import CoreGraphics
import Foundation
import QwenDiveCore
import QwenDivePlatform

final class OverlayWindowController {
    let window: NSWindow
    let overlayView: OverlayCanvasView
    private let platform: MacPlatformServices

    var onStrokeFinished: ((Int) -> Void)? {
        didSet { overlayView.onStrokeFinished = onStrokeFinished }
    }
    var onExitPenRequested: (() -> Void)? {
        didSet { overlayView.onExitPenRequested = onExitPenRequested }
    }

    private var cursorPushed = false

    init(platform: MacPlatformServices) {
        self.platform = platform
        let screenFrame = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        window = NSWindow(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        overlayView = OverlayCanvasView(frame: NSRect(origin: .zero, size: screenFrame.size))

        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.sharingType = .none
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.contentView = overlayView
        window.setFrame(screenFrame, display: false)
        window.orderFrontRegardless()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func screenParametersDidChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let screen = NSScreen.screens.first else { return }
            self.window.setFrame(screen.frame, display: true)
            self.overlayView.needsDisplay = true
        }
    }

    func updateSession(state: String, active: Bool) {
        let work = { [weak self] in
            guard let self else { return }
            self.overlayView.serverState = state
            self.overlayView.sessionActive = active
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func setRedPenMode(_ enabled: Bool) {
        let work = { [weak self] in
            guard let self else { return }
            self.overlayView.redPenActive = enabled
            self.window.ignoresMouseEvents = !enabled
            self.window.invalidateCursorRects(for: self.overlayView)
            self.overlayView.updateTrackingAreas()
            if enabled {
                self.window.orderFrontRegardless()
                if !self.cursorPushed {
                    NSCursor.crosshair.push()
                    self.cursorPushed = true
                }
                NSCursor.crosshair.set()
            } else {
                if self.cursorPushed {
                    NSCursor.pop()
                    self.cursorPushed = false
                }
            }
            self.overlayView.needsDisplay = true
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func addAnnotation(x: Int, y: Int, label: String, kind: String, durationMs: Int) {
        overlayView.addAnnotation(x: x, y: y, label: label, kind: kind, durationMs: durationMs)
    }

    func addCallout(x: Int, y: Int, title: String, text: String, circle: Bool, durationMs: Int) {
        overlayView.addCallout(x: x, y: y, title: title, text: text, circle: circle, durationMs: durationMs)
    }

    func clearTransientOverlays() {
        let work = { [weak self] in
            guard let self else { return }
            self.overlayView.clearTransient()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Called on Core's background uplinkQueue: never touches main.sync.
    func buildAnnotatedFrameBase64() -> String? {
        let snapshot = overlayView.takeStrokesSnapshot()
        guard !snapshot.isEmpty else { return nil }
        return platform.captureScreenJPEG(maxWidth: 1920, maxHeight: 1080, strokes: snapshot)?.base64
    }
}

final class OverlayCanvasView: NSView {
    private struct AnnotationItem {
        let point: CGPoint
        let label: String
        let kind: String
        let born: Date
        let expiresAt: Date
    }

    private struct CalloutItem {
        let point: CGPoint
        let title: String
        let text: String
        let circle: Bool
        let born: Date
        let expiresAt: Date
    }

    private let strokesLock = NSLock()
    private var strokes: [[CGPoint]] = []
    private var drawingInProgress = false

    var redPenActive = false {
        didSet { needsDisplay = true }
    }
    var sessionActive = false {
        didSet { needsDisplay = true }
    }
    var serverState = "sleeping" {
        didSet { needsDisplay = true }
    }

    private var annotations: [AnnotationItem] = []
    private var callouts: [CalloutItem] = []
    private var animTimer: Timer?

    var onStrokeFinished: ((Int) -> Void)?
    var onExitPenRequested: (() -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        if redPenActive {
            addTrackingArea(NSTrackingArea(
                rect: bounds,
                options: [.activeAlways, .cursorUpdate, .mouseEnteredAndExited],
                owner: self,
                userInfo: nil
            ))
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if redPenActive {
            NSCursor.crosshair.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    // MARK: - Stroke capture (Quartz main-screen top-left point coordinates)

    private func quartzPoint(from event: NSEvent) -> CGPoint {
        let locInView = convert(event.locationInWindow, from: nil)
        let winFrame = window?.frame ?? .zero
        let screenFrame = NSScreen.screens.first?.frame ?? .zero
        let originX = winFrame.origin.x - screenFrame.origin.x
        let originY = (screenFrame.origin.y + screenFrame.height) - (winFrame.origin.y + winFrame.height)
        return CGPoint(x: locInView.x + originX, y: locInView.y + originY)
    }

    private func viewPoint(fromQuartz p: CGPoint) -> CGPoint {
        let winFrame = window?.frame ?? .zero
        let screenFrame = NSScreen.screens.first?.frame ?? .zero
        let originX = winFrame.origin.x - screenFrame.origin.x
        let originY = (screenFrame.origin.y + screenFrame.height) - (winFrame.origin.y + winFrame.height)
        return CGPoint(x: p.x - originX, y: p.y - originY)
    }

    override func mouseDown(with event: NSEvent) {
        guard redPenActive else { return super.mouseDown(with: event) }
        let pt = quartzPoint(from: event)
        strokesLock.lock()
        strokes.append([pt])
        drawingInProgress = true
        strokesLock.unlock()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard redPenActive else { return }
        let pt = quartzPoint(from: event)
        strokesLock.lock()
        if drawingInProgress && !strokes.isEmpty {
            let lastIdx = strokes.count - 1
            if strokes[lastIdx].count < 20000 {
                strokes[lastIdx].append(pt)
            }
        }
        strokesLock.unlock()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard redPenActive else { return super.mouseUp(with: event) }
        strokesLock.lock()
        drawingInProgress = false
        let count = strokes.count
        strokesLock.unlock()
        needsDisplay = true
        // Mirrors Python client: auto-exit draw mode after one stroke, keep ink on screen.
        onStrokeFinished?(count)
        onExitPenRequested?()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard redPenActive else { return super.rightMouseDown(with: event) }
        onExitPenRequested?()
    }

    /// Thread-safe: called from Core's uplinkQueue. Never dispatches sync to main.
    func takeStrokesSnapshot() -> [InkStroke] {
        strokesLock.lock()
        let snapshot = strokes
        if !strokes.isEmpty {
            strokes.removeAll(keepingCapacity: false)
        }
        drawingInProgress = false
        strokesLock.unlock()

        if !snapshot.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.needsDisplay = true
            }
        }
        return snapshot.map { InkStroke(points: $0) }
    }

    // MARK: - Annotations and callouts (main thread only)

    func addAnnotation(x: Int, y: Int, label: String, kind: String, durationMs: Int) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.addAnnotation(x: x, y: y, label: label, kind: kind, durationMs: durationMs)
            }
            return
        }
        let screenFrame = NSScreen.screens.first?.frame ?? .zero
        let nx = Double(max(0, min(1000, x))) / 1000.0
        let ny = Double(max(0, min(1000, y))) / 1000.0
        // Normalised target is relative to main screen; convert to Quartz screen points.
        let quartz = CGPoint(
            x: screenFrame.origin.x + nx * Double(screenFrame.width),
            y: screenFrame.origin.y + ny * Double(screenFrame.height)
        )
        let now = Date()
        let life = max(0.4, Double(durationMs) / 1000.0)
        annotations.append(AnnotationItem(point: quartz, label: label, kind: kind, born: now, expiresAt: now.addingTimeInterval(life)))
        if annotations.count > 8 {
            annotations.removeFirst(annotations.count - 8)
        }
        startAnimationTimerIfNeeded()
        needsDisplay = true
    }

    func addCallout(x: Int, y: Int, title: String, text: String, circle: Bool, durationMs: Int) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.addCallout(x: x, y: y, title: title, text: text, circle: circle, durationMs: durationMs)
            }
            return
        }
        let screenFrame = NSScreen.screens.first?.frame ?? .zero
        let nx = Double(max(0, min(1000, x))) / 1000.0
        let ny = Double(max(0, min(1000, y))) / 1000.0
        let quartz = CGPoint(
            x: screenFrame.origin.x + nx * Double(screenFrame.width),
            y: screenFrame.origin.y + ny * Double(screenFrame.height)
        )
        let cleanTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        let cleanText = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
        let now = Date()
        let life = max(2.5, Double(durationMs > 0 ? durationMs : 14000) / 1000.0)
        callouts.append(CalloutItem(
            point: quartz,
            title: cleanTitle.isEmpty ? "QwenDive" : cleanTitle,
            text: cleanText,
            circle: circle,
            born: now,
            expiresAt: now.addingTimeInterval(life)
        ))
        if callouts.count > 3 {
            callouts.removeFirst(callouts.count - 3)
        }
        startAnimationTimerIfNeeded()
        needsDisplay = true
    }

    func clearTransient() {
        annotations.removeAll()
        callouts.removeAll()
        animTimer?.invalidate()
        animTimer = nil
        strokesLock.lock()
        strokes.removeAll()
        drawingInProgress = false
        strokesLock.unlock()
        needsDisplay = true
    }

    private func startAnimationTimerIfNeeded() {
        guard animTimer == nil else { return }
        let t = Timer(timeInterval: 0.05, target: self, selector: #selector(animationTick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        animTimer = t
    }

    @objc private func animationTick() {
        let now = Date()
        annotations.removeAll { $0.expiresAt <= now }
        callouts.removeAll { $0.expiresAt <= now }
        needsDisplay = true
        if annotations.isEmpty && callouts.isEmpty {
            animTimer?.invalidate()
            animTimer = nil
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width
        let h = bounds.height
        ctx.saveGState()
        ctx.setShouldAntialias(true)
        defer { ctx.restoreGState() }

        drawBorder(in: ctx, width: w, height: h)
        drawUserStrokes(in: ctx)
        drawAnnotations(in: ctx, width: w, height: h)
        drawCallouts(in: ctx, width: w, height: h, screenWidth: w, screenHeight: h)
    }

    private func borderColor() -> NSColor {
        if redPenActive { return NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1) }
        switch serverState {
        case "listening": return NSColor(calibratedRed: 0.13, green: 0.83, blue: 0.93, alpha: 1)
        case "acting": return NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.18, alpha: 1)
        case "speaking": return NSColor(calibratedRed: 0.2, green: 0.85, blue: 0.45, alpha: 1)
        case "interrupted": return NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
        default: return NSColor(calibratedRed: 0.13, green: 0.83, blue: 0.93, alpha: 1)
        }
    }

    private func drawBorder(in ctx: CGContext, width w: CGFloat, height h: CGFloat) {
        guard sessionActive || redPenActive else { return }
        if redPenActive {
            ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.05).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        let base = borderColor()
        let coreAlpha: CGFloat = redPenActive ? 0.55 : (sessionActive ? 0.42 : 0)
        ctx.setLineWidth(8)
        ctx.setStrokeColor(base.withAlphaComponent(0.06).cgColor)
        ctx.stroke(CGRect(x: 4, y: 4, width: max(0, w - 8), height: max(0, h - 8)))
        ctx.setLineWidth(4)
        ctx.setStrokeColor(base.withAlphaComponent(0.14).cgColor)
        ctx.stroke(CGRect(x: 2, y: 2, width: max(0, w - 4), height: max(0, h - 4)))
        if coreAlpha > 0 {
            ctx.setLineWidth(2)
            ctx.setStrokeColor(base.withAlphaComponent(coreAlpha).cgColor)
            ctx.stroke(CGRect(x: 1, y: 1, width: max(0, w - 2), height: max(0, h - 2)))
        }
    }

    private func drawUserStrokes(in ctx: CGContext) {
        strokesLock.lock()
        let snapshot = strokes
        strokesLock.unlock()
        guard !snapshot.isEmpty else { return }

        ctx.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.85).cgColor)
        ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(4.5)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for stroke in snapshot where !stroke.isEmpty {
            if stroke.count == 1 {
                let p = viewPoint(fromQuartz: stroke[0])
                ctx.fillEllipse(in: CGRect(x: p.x - 2.25, y: p.y - 2.25, width: 4.5, height: 4.5))
            } else {
                let path = CGMutablePath()
                path.move(to: viewPoint(fromQuartz: stroke[0]))
                for pt in stroke.dropFirst() {
                    path.addLine(to: viewPoint(fromQuartz: pt))
                }
                ctx.addPath(path)
                ctx.strokePath()
            }
        }
    }

    private func addWobbleEllipse(to ctx: CGContext, center: CGPoint, rx: CGFloat, ry: CGFloat, seed: CGFloat) {
        let steps = 48
        let path = CGMutablePath()
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps) * CGFloat.pi * 2
            let wobble = 1.0 + 0.05 * sin(t * 3 + seed) + 0.035 * cos(t * 2 + seed * 0.5)
            let p = CGPoint(x: center.x + cos(t) * rx * wobble, y: center.y + sin(t) * ry * wobble)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        ctx.addPath(path)
    }

    private func drawAnnotations(in ctx: CGContext, width w: CGFloat, height h: CGFloat) {
        let now = Date()
        for item in annotations where item.expiresAt > now {
            let c = viewPoint(fromQuartz: item.point)
            let rem = item.expiresAt.timeIntervalSince(now)
            let age = now.timeIntervalSince(item.born)
            let alpha = CGFloat(min(1.0, rem / 0.5) * min(1.0, age / 0.12 + 0.2))

            if item.kind == "circle" {
                let ringColor = NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
                ctx.setLineWidth(7)
                ctx.setStrokeColor(ringColor.withAlphaComponent(0.2 * alpha).cgColor)
                ctx.addEllipse(in: CGRect(x: c.x - 32, y: c.y - 32, width: 64, height: 64))
                ctx.strokePath()

                ctx.setLineWidth(3)
                ctx.setStrokeColor(ringColor.withAlphaComponent(0.92 * alpha).cgColor)
                ctx.addEllipse(in: CGRect(x: c.x - 32, y: c.y - 32, width: 64, height: 64))
                ctx.strokePath()

                if !item.label.isEmpty {
                    let font = NSFont.boldSystemFont(ofSize: 12)
                    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
                    let textSize = (item.label as NSString).size(withAttributes: attrs)
                    let tw = min(w - 24, ceil(textSize.width) + 20)
                    let th: CGFloat = 24
                    let lx = min(max(12, c.x - tw / 2), max(12, w - tw - 12))
                    let ly = max(12, c.y - 32 - th - 10)
                    let box = CGRect(x: lx, y: ly, width: tw, height: th)
                    ctx.setFillColor(NSColor(calibratedWhite: 0.05, alpha: 0.88 * alpha).cgColor)
                    ctx.addPath(CGPath(roundedRect: box, cornerWidth: 8, cornerHeight: 8, transform: nil))
                    ctx.fillPath()
                    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18 * alpha).cgColor)
                    ctx.setLineWidth(1)
                    ctx.strokePath()
                    (item.label as NSString).draw(
                        in: box.insetBy(dx: 6, dy: 4),
                        withAttributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(alpha)]
                    )
                }
            } else {
                let ageProgress = CGFloat(age.truncatingRemainder(dividingBy: 1.2)) / 1.2
                let radius = 14 + 34 * ageProgress
                let rippleColor = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1)
                ctx.setLineWidth(2.6)
                ctx.setStrokeColor(rippleColor.withAlphaComponent((1.0 - ageProgress) * 0.85 * alpha).cgColor)
                ctx.addEllipse(in: CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2))
                ctx.strokePath()

                ctx.setLineWidth(2)
                ctx.setStrokeColor(rippleColor.withAlphaComponent(0.8 * alpha).cgColor)
                ctx.addEllipse(in: CGRect(x: c.x - 14, y: c.y - 14, width: 28, height: 28))
                ctx.strokePath()
            }
        }
    }

    private func drawCallouts(in ctx: CGContext, width w: CGFloat, height h: CGFloat, screenWidth: CGFloat, screenHeight: CGFloat) {
        let now = Date()
        let bodyFont = NSFont.systemFont(ofSize: 12.5)
        let titleFont = NSFont.boldSystemFont(ofSize: 13)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 2

        for item in callouts where item.expiresAt > now {
            let rem = item.expiresAt.timeIntervalSince(now)
            let alpha = CGFloat(min(1.0, rem / 0.6))
            let targetView = viewPoint(fromQuartz: item.point)

            // Quartz coordinates for placement math, converted back to view at the end.
            let px = item.point.x
            let py = item.point.y
            let cardW = min(340, max(180, screenWidth - 40))

            let textAreaW = cardW - 28
            let measured = (item.text as NSString).boundingRect(
                with: NSSize(width: textAreaW, height: 2000),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: bodyFont, .paragraphStyle: paragraph],
                context: nil
            )
            let bodyH = max(19, ceil(measured.height))
            let cardH = min(340, max(76, 34 + bodyH + 28))

            var cardX = px + 50
            if cardX + cardW > screenWidth {
                cardX = px - 50 - cardW
            }
            cardX = max(16, cardX)
            cardX = min(cardX, max(16, screenWidth - cardW - 16))

            var cardY = py - 20
            cardY = min(max(16, cardY), max(16, screenHeight - cardH - 16))

            let localOrigin = viewPoint(fromQuartz: CGPoint(x: cardX, y: cardY))
            let cardRect = CGRect(x: localOrigin.x, y: localOrigin.y, width: cardW, height: cardH)

            // Connector curve and target circle.
            if item.circle {
                let ringColor = NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
                ctx.setLineWidth(5)
                ctx.setStrokeColor(ringColor.withAlphaComponent(0.18 * alpha).cgColor)
                addWobbleEllipse(to: ctx, center: targetView, rx: 36, ry: 34, seed: 0.6)
                ctx.strokePath()

                ctx.setLineWidth(3)
                ctx.setStrokeColor(ringColor.withAlphaComponent(0.95 * alpha).cgColor)
                addWobbleEllipse(to: ctx, center: targetView, rx: 36, ry: 34, seed: 0.6)
                ctx.strokePath()

                // Choose nearest card edge anchor.
                let cxClamped = min(max(targetView.x, cardRect.minX + 16), cardRect.maxX - 16)
                let cyClamped = min(max(targetView.y, cardRect.minY + 16), cardRect.maxY - 16)
                let candidates: [(CGPoint, Bool)] = [
                    (CGPoint(x: cardRect.minX, y: cyClamped), true),
                    (CGPoint(x: cardRect.maxX, y: cyClamped), false),
                    (CGPoint(x: cxClamped, y: cardRect.minY), true),
                    (CGPoint(x: cxClamped, y: cardRect.maxY), false),
                ]
                var bestAnchor = candidates[0].0
                var bestDist = CGFloat.greatestFiniteMagnitude
                for (pt, _) in candidates {
                    let d = hypot(pt.x - targetView.x, pt.y - targetView.y)
                    if d < bestDist {
                        bestDist = d
                        bestAnchor = pt
                    }
                }

                if bestDist > 56 {
                    let dx = targetView.x - bestAnchor.x
                    let dy = targetView.y - bestAnchor.y
                    let len = max(1, hypot(dx, dy))
                    let ux = dx / len
                    let uy = dy / len
                    let endPt = CGPoint(x: targetView.x - ux * 38, y: targetView.y - uy * 38)
                    let ctrl = CGPoint(x: (bestAnchor.x + endPt.x) / 2, y: (bestAnchor.y + endPt.y) / 2 - 20)

                    let linePath = CGMutablePath()
                    linePath.move(to: bestAnchor)
                    linePath.addQuadCurve(to: endPt, control: ctrl)
                    let blue = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1)
                    ctx.setStrokeColor(blue.withAlphaComponent(0.92 * alpha).cgColor)
                    ctx.setLineWidth(2.2)
                    ctx.setLineCap(.round)
                    ctx.addPath(linePath)
                    ctx.strokePath()

                    // Open V arrowhead at circle rim.
                    let headLen: CGFloat = 9
                    let ax1 = endPt.x - ux * headLen - uy * 4.5
                    let ay1 = endPt.y - uy * headLen + ux * 4.5
                    let ax2 = endPt.x - ux * headLen + uy * 4.5
                    let ay2 = endPt.y - uy * headLen - ux * 4.5
                    let head = CGMutablePath()
                    head.move(to: CGPoint(x: ax1, y: ay1))
                    head.addLine(to: endPt)
                    head.addLine(to: CGPoint(x: ax2, y: ay2))
                    ctx.addPath(head)
                    ctx.strokePath()
                }
            }

            // Dark frosted card with 1pt blue rim.
            let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 12, cornerHeight: 12, transform: nil)
            ctx.setFillColor(NSColor(calibratedRed: 0x17 / 255, green: 0x1C / 255, blue: 0x28 / 255, alpha: 0.92 * alpha).cgColor)
            ctx.addPath(cardPath)
            ctx.fillPath()
            ctx.setStrokeColor(NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.9 * alpha).cgColor)
            ctx.setLineWidth(1)
            ctx.addPath(cardPath)
            ctx.strokePath()

            // Small blue diamond + title.
            let dx = cardRect.minX + 18
            let dy = cardRect.minY + 22
            let diamond = CGMutablePath()
            diamond.move(to: CGPoint(x: dx, y: dy - 4.5))
            diamond.addLine(to: CGPoint(x: dx + 4.5, y: dy))
            diamond.addLine(to: CGPoint(x: dx, y: dy + 4.5))
            diamond.addLine(to: CGPoint(x: dx - 4.5, y: dy))
            diamond.closeSubpath()
            ctx.setFillColor(NSColor(calibratedRed: 0.49, green: 0.77, blue: 1, alpha: alpha).cgColor)
            ctx.addPath(diamond)
            ctx.fillPath()

            (item.title as NSString).draw(
                at: NSPoint(x: cardRect.minX + 28, y: cardRect.minY + 13),
                withAttributes: [
                    .font: titleFont,
                    .foregroundColor: NSColor(calibratedRed: 0x7C / 255, green: 0xC4 / 255, blue: 1, alpha: alpha),
                ]
            )

            let bodyRect = CGRect(
                x: cardRect.minX + 14,
                y: cardRect.minY + 34,
                width: cardW - 28,
                height: max(16, cardH - 40)
            )
            (item.text as NSString).draw(
                with: bodyRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [
                    .font: bodyFont,
                    .foregroundColor: NSColor.white.withAlphaComponent(0.92 * alpha),
                    .paragraphStyle: paragraph,
                ],
                context: nil
            )
        }
    }
}
