import AppKit
import CoreGraphics
import Foundation
import QwenDiveCore
import QwenDivePlatform

final class OverlayWindowController {
    let window: NSWindow
    let overlayView: OverlayCanvasView
    private let platform: MacPlatformServices
    private var cursorPushed = false

    var onStrokeFinished: ((Int) -> Void)? { didSet { overlayView.onStrokeFinished = onStrokeFinished } }
    var onExitPenRequested: (() -> Void)? { didSet { overlayView.onExitPenRequested = onExitPenRequested } }

    init(platform: MacPlatformServices) {
        self.platform = platform
        let f = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        window = NSWindow(contentRect: f, styleMask: [.borderless], backing: .buffered, defer: false)
        overlayView = OverlayCanvasView(frame: NSRect(origin: .zero, size: f.size))
        window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = false
        window.ignoresMouseEvents = true; window.level = .statusBar; window.sharingType = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.hidesOnDeactivate = false; window.isReleasedWhenClosed = false; window.acceptsMouseMovedEvents = true
        window.contentView = overlayView
        window.setFrame(f, display: false)
        window.orderFrontRegardless()
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func screenChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let s = NSScreen.screens.first else { return }
            self.window.setFrame(s.frame, display: true); self.overlayView.needsDisplay = true
        }
    }

    private func onMain(_ work: @escaping () -> Void) { if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) } }

    func updateSession(state: String, active: Bool) {
        onMain { [weak self] in self?.overlayView.serverState = state; self?.overlayView.sessionActive = active }
    }

    func setRedPenMode(_ enabled: Bool) {
        onMain { [weak self] in
            guard let self else { return }
            self.overlayView.redPenActive = enabled
            self.window.ignoresMouseEvents = !enabled
            self.window.invalidateCursorRects(for: self.overlayView)
            self.overlayView.updateTrackingAreas()
            if enabled {
                self.window.orderFrontRegardless()
                if !self.cursorPushed { NSCursor.crosshair.push(); self.cursorPushed = true }
                NSCursor.crosshair.set()
            } else if self.cursorPushed {
                NSCursor.pop(); self.cursorPushed = false
            }
            self.overlayView.needsDisplay = true
        }
    }

    func addAnnotation(x: Int, y: Int, label: String, kind: String, durationMs: Int) {
        overlayView.addAnnotation(x: x, y: y, label: label, kind: kind, durationMs: durationMs)
    }
    func addCallout(x: Int, y: Int, title: String, text: String, circle: Bool, durationMs: Int) {
        overlayView.addCallout(x: x, y: y, title: title, text: text, circle: circle, durationMs: durationMs)
    }
    func clearTransientOverlays() { onMain { [weak self] in self?.overlayView.clearTransient() } }

    func buildAnnotatedFrameBase64() -> String? {
        let snap = overlayView.takeStrokesSnapshot()
        guard !snap.isEmpty else { return nil }
        return platform.captureScreenJPEG(maxWidth: 1920, maxHeight: 1080, strokes: snap)?.base64
    }
}

final class OverlayCanvasView: NSView {
    private struct AnnotationItem { let point: CGPoint; let label: String; let kind: String; let born: Date; let expiresAt: Date }
    private struct CalloutItem { let point: CGPoint; let title: String; let text: String; let circle: Bool; let born: Date; let expiresAt: Date }

    private let strokesLock = NSLock()
    private var strokes: [[CGPoint]] = []
    private var drawingInProgress = false
    private var annotations: [AnnotationItem] = []
    private var callouts: [CalloutItem] = []
    private var animTimer: Timer?

    var redPenActive = false { didSet { needsDisplay = true } }
    var sessionActive = false { didSet { needsDisplay = true } }
    var serverState = "sleeping" { didSet { needsDisplay = true } }
    var onStrokeFinished: ((Int) -> Void)?
    var onExitPenRequested: (() -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        if redPenActive {
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .cursorUpdate, .mouseEnteredAndExited], owner: self, userInfo: nil))
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if redPenActive { NSCursor.crosshair.set() } else { super.cursorUpdate(with: event) }
    }

    private func windowOriginDelta() -> CGPoint {
        let wf = window?.frame ?? .zero, sf = NSScreen.screens.first?.frame ?? .zero
        return CGPoint(x: wf.origin.x - sf.origin.x, y: (sf.origin.y + sf.height) - (wf.origin.y + wf.height))
    }
    private func quartzPoint(from event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil), d = windowOriginDelta()
        return CGPoint(x: p.x + d.x, y: p.y + d.y)
    }
    private func viewPoint(fromQuartz p: CGPoint) -> CGPoint {
        let d = windowOriginDelta()
        return CGPoint(x: p.x - d.x, y: p.y - d.y)
    }

    override func mouseDown(with event: NSEvent) {
        guard redPenActive else { return super.mouseDown(with: event) }
        let pt = quartzPoint(from: event)
        strokesLock.lock(); strokes.append([pt]); drawingInProgress = true; strokesLock.unlock()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard redPenActive else { return }
        let pt = quartzPoint(from: event)
        strokesLock.lock()
        if drawingInProgress, !strokes.isEmpty, strokes[strokes.count - 1].count < 20000 { strokes[strokes.count - 1].append(pt) }
        strokesLock.unlock()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard redPenActive else { return super.mouseUp(with: event) }
        strokesLock.lock(); drawingInProgress = false; let n = strokes.count; strokesLock.unlock()
        needsDisplay = true
        onStrokeFinished?(n); onExitPenRequested?()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard redPenActive else { return super.rightMouseDown(with: event) }
        onExitPenRequested?()
    }

    func takeStrokesSnapshot() -> [InkStroke] {
        strokesLock.lock()
        let snap = strokes
        if !strokes.isEmpty { strokes.removeAll(keepingCapacity: false) }
        drawingInProgress = false
        strokesLock.unlock()
        if !snap.isEmpty { DispatchQueue.main.async { [weak self] in self?.needsDisplay = true } }
        return snap.map { InkStroke(points: $0) }
    }

    private func normalizedToQuartz(x: Int, y: Int) -> CGPoint {
        let sf = NSScreen.screens.first?.frame ?? .zero
        return CGPoint(x: sf.origin.x + Double(max(0, min(1000, x))) / 1000.0 * Double(sf.width),
                       y: sf.origin.y + Double(max(0, min(1000, y))) / 1000.0 * Double(sf.height))
    }

    func addAnnotation(x: Int, y: Int, label: String, kind: String, durationMs: Int) {
        guard Thread.isMainThread else { DispatchQueue.main.async { [weak self] in self?.addAnnotation(x: x, y: y, label: label, kind: kind, durationMs: durationMs) }; return }
        let now = Date()
        annotations.append(AnnotationItem(point: normalizedToQuartz(x: x, y: y), label: label, kind: kind, born: now, expiresAt: now.addingTimeInterval(max(0.4, Double(durationMs) / 1000.0))))
        if annotations.count > 8 { annotations.removeFirst(annotations.count - 8) }
        startTimerIfNeeded(); needsDisplay = true
    }

    func addCallout(x: Int, y: Int, title: String, text: String, circle: Bool, durationMs: Int) {
        guard Thread.isMainThread else { DispatchQueue.main.async { [weak self] in self?.addCallout(x: x, y: y, title: title, text: text, circle: circle, durationMs: durationMs) }; return }
        let now = Date()
        let ct = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        callouts.append(CalloutItem(
            point: normalizedToQuartz(x: x, y: y),
            title: ct.isEmpty ? "QwenDive" : ct,
            text: String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240)),
            circle: circle, born: now,
            expiresAt: now.addingTimeInterval(max(2.5, Double(durationMs > 0 ? durationMs : 14000) / 1000.0))
        ))
        if callouts.count > 3 { callouts.removeFirst(callouts.count - 3) }
        startTimerIfNeeded(); needsDisplay = true
    }

    func clearTransient() {
        annotations.removeAll(); callouts.removeAll()
        animTimer?.invalidate(); animTimer = nil
        strokesLock.lock(); strokes.removeAll(); drawingInProgress = false; strokesLock.unlock()
        needsDisplay = true
    }

    private func startTimerIfNeeded() {
        guard animTimer == nil else { return }
        let t = Timer(timeInterval: 0.05, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common); animTimer = t
    }

    @objc private func tick() {
        let now = Date()
        annotations.removeAll { $0.expiresAt <= now }; callouts.removeAll { $0.expiresAt <= now }
        needsDisplay = true
        if annotations.isEmpty && callouts.isEmpty { animTimer?.invalidate(); animTimer = nil }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState(); ctx.setShouldAntialias(true); defer { ctx.restoreGState() }
        drawBorder(in: ctx, w: bounds.width, h: bounds.height)
        drawUserStrokes(in: ctx)
        drawAnnotations(in: ctx, w: bounds.width)
        drawCallouts(in: ctx, w: bounds.width, h: bounds.height)
    }

    private func drawBorder(in ctx: CGContext, w: CGFloat, h: CGFloat) {
        guard sessionActive || redPenActive else { return }
        if redPenActive { ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.05).cgColor); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h)) }
        let base: NSColor = redPenActive || serverState == "interrupted" ? NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
            : serverState == "acting" ? NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.18, alpha: 1)
            : serverState == "speaking" ? NSColor(calibratedRed: 0.2, green: 0.85, blue: 0.45, alpha: 1)
            : NSColor(calibratedRed: 0.13, green: 0.83, blue: 0.93, alpha: 1)
        for (lw, inset, alpha) in [(CGFloat(8), CGFloat(4), CGFloat(0.06)), (4, 2, 0.14), (2, 1, redPenActive ? 0.55 : 0.42)] {
            ctx.setLineWidth(lw); ctx.setStrokeColor(base.withAlphaComponent(alpha).cgColor)
            ctx.stroke(CGRect(x: inset, y: inset, width: max(0, w - inset * 2), height: max(0, h - inset * 2)))
        }
    }

    private func drawUserStrokes(in ctx: CGContext) {
        strokesLock.lock(); let snap = strokes; strokesLock.unlock()
        guard !snap.isEmpty else { return }
        let red = NSColor.systemRed.withAlphaComponent(0.85).cgColor
        ctx.setStrokeColor(red); ctx.setFillColor(red); ctx.setLineWidth(4.5); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        for s in snap where !s.isEmpty {
            if s.count == 1 { let p = viewPoint(fromQuartz: s[0]); ctx.fillEllipse(in: CGRect(x: p.x - 2.25, y: p.y - 2.25, width: 4.5, height: 4.5)) }
            else {
                let path = CGMutablePath(); path.move(to: viewPoint(fromQuartz: s[0]))
                for pt in s.dropFirst() { path.addLine(to: viewPoint(fromQuartz: pt)) }
                ctx.addPath(path); ctx.strokePath()
            }
        }
    }

    private func wobblePath(center: CGPoint, rx: CGFloat, ry: CGFloat, seed: CGFloat) -> CGPath {
        let p = CGMutablePath()
        for i in 0...48 {
            let t = CGFloat(i) / 48 * .pi * 2
            let w = 1.0 + 0.05 * sin(t * 3 + seed) + 0.035 * cos(t * 2 + seed * 0.5)
            let pt = CGPoint(x: center.x + cos(t) * rx * w, y: center.y + sin(t) * ry * w)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath(); return p
    }

    private func drawAnnotations(in ctx: CGContext, w: CGFloat) {
        let now = Date()
        for item in annotations where item.expiresAt > now {
            let c = viewPoint(fromQuartz: item.point)
            let age = now.timeIntervalSince(item.born)
            let alpha = CGFloat(min(1.0, item.expiresAt.timeIntervalSince(now) / 0.5) * min(1.0, age / 0.12 + 0.2))
            if item.kind == "circle" {
                let ring = NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
                for (lw, a) in [(CGFloat(7), CGFloat(0.2)), (3, 0.92)] {
                    ctx.setLineWidth(lw); ctx.setStrokeColor(ring.withAlphaComponent(a * alpha).cgColor)
                    ctx.addEllipse(in: CGRect(x: c.x - 32, y: c.y - 32, width: 64, height: 64)); ctx.strokePath()
                }
                if !item.label.isEmpty {
                    let font = NSFont.boldSystemFont(ofSize: 12)
                    let tw = min(w - 24, ceil((item.label as NSString).size(withAttributes: [.font: font]).width) + 20)
                    let box = CGRect(x: min(max(12, c.x - tw / 2), max(12, w - tw - 12)), y: max(12, c.y - 66), width: tw, height: 24)
                    let rp = CGPath(roundedRect: box, cornerWidth: 8, cornerHeight: 8, transform: nil)
                    ctx.setFillColor(NSColor(calibratedWhite: 0.05, alpha: 0.88 * alpha).cgColor); ctx.addPath(rp); ctx.fillPath()
                    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18 * alpha).cgColor); ctx.setLineWidth(1); ctx.addPath(rp); ctx.strokePath()
                    (item.label as NSString).draw(in: box.insetBy(dx: 6, dy: 4), withAttributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(alpha)])
                }
            } else {
                let p = CGFloat(age.truncatingRemainder(dividingBy: 1.2)) / 1.2
                let r = 14 + 34 * p
                let col = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1)
                for (lw, rad, a) in [(CGFloat(2.6), r, (1 - p) * 0.85), (2, 14, 0.8)] {
                    ctx.setLineWidth(lw); ctx.setStrokeColor(col.withAlphaComponent(a * alpha).cgColor)
                    ctx.addEllipse(in: CGRect(x: c.x - rad, y: c.y - rad, width: rad * 2, height: rad * 2)); ctx.strokePath()
                }
            }
        }
    }

    private func drawCallouts(in ctx: CGContext, w: CGFloat, h: CGFloat) {
        let now = Date(), bodyFont = NSFont.systemFont(ofSize: 12.5), titleFont = NSFont.boldSystemFont(ofSize: 13)
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byWordWrapping; para.lineSpacing = 2
        for item in callouts where item.expiresAt > now {
            let alpha = CGFloat(min(1.0, item.expiresAt.timeIntervalSince(now) / 0.6))
            let tv = viewPoint(fromQuartz: item.point)
            let cardW = min(340, max(180, w - 40))
            let bodyH = max(19, ceil((item.text as NSString).boundingRect(with: NSSize(width: cardW - 28, height: 2000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: bodyFont, .paragraphStyle: para], context: nil).height))
            let cardH = min(340, max(76, 62 + bodyH))
            let cx = min(max(16, item.point.x + 50 + cardW > w ? item.point.x - 50 - cardW : item.point.x + 50), max(16, w - cardW - 16))
            let cy = min(max(16, item.point.y - 20), max(16, h - cardH - 16))
            let cardRect = CGRect(origin: viewPoint(fromQuartz: CGPoint(x: cx, y: cy)), size: CGSize(width: cardW, height: cardH))

            if item.circle {
                let ring = NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
                let wp = wobblePath(center: tv, rx: 36, ry: 34, seed: 0.6)
                for (lw, a) in [(CGFloat(5), CGFloat(0.18)), (3, 0.95)] {
                    ctx.setLineWidth(lw); ctx.setStrokeColor(ring.withAlphaComponent(a * alpha).cgColor); ctx.addPath(wp); ctx.strokePath()
                }
                let cxC = min(max(tv.x, cardRect.minX + 16), cardRect.maxX - 16), cyC = min(max(tv.y, cardRect.minY + 16), cardRect.maxY - 16)
                let anchor = [CGPoint(x: cardRect.minX, y: cyC), CGPoint(x: cardRect.maxX, y: cyC), CGPoint(x: cxC, y: cardRect.minY), CGPoint(x: cxC, y: cardRect.maxY)]
                    .min(by: { hypot($0.x - tv.x, $0.y - tv.y) < hypot($1.x - tv.x, $1.y - tv.y) })!
                let dist = hypot(anchor.x - tv.x, anchor.y - tv.y)
                if dist > 56 {
                    let ux = (tv.x - anchor.x) / dist, uy = (tv.y - anchor.y) / dist
                    let endPt = CGPoint(x: tv.x - ux * 38, y: tv.y - uy * 38)
                    let lp = CGMutablePath(); lp.move(to: anchor); lp.addQuadCurve(to: endPt, control: CGPoint(x: (anchor.x + endPt.x) / 2, y: (anchor.y + endPt.y) / 2 - 20))
                    ctx.setStrokeColor(NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.92 * alpha).cgColor)
                    ctx.setLineWidth(2.2); ctx.setLineCap(.round); ctx.addPath(lp); ctx.strokePath()
                    let head = CGMutablePath()
                    head.move(to: CGPoint(x: endPt.x - ux * 9 - uy * 4.5, y: endPt.y - uy * 9 + ux * 4.5))
                    head.addLine(to: endPt)
                    head.addLine(to: CGPoint(x: endPt.x - ux * 9 + uy * 4.5, y: endPt.y - uy * 9 - ux * 4.5))
                    ctx.addPath(head); ctx.strokePath()
                }
            }

            let cp = CGPath(roundedRect: cardRect, cornerWidth: 12, cornerHeight: 12, transform: nil)
            ctx.setFillColor(NSColor(calibratedRed: 0x17 / 255, green: 0x1C / 255, blue: 0x28 / 255, alpha: 0.92 * alpha).cgColor); ctx.addPath(cp); ctx.fillPath()
            ctx.setStrokeColor(NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.9 * alpha).cgColor); ctx.setLineWidth(1); ctx.addPath(cp); ctx.strokePath()
            let (dx, dy) = (cardRect.minX + 18, cardRect.minY + 22)
            let d = CGMutablePath(); d.move(to: CGPoint(x: dx, y: dy - 4.5)); d.addLine(to: CGPoint(x: dx + 4.5, y: dy)); d.addLine(to: CGPoint(x: dx, y: dy + 4.5)); d.addLine(to: CGPoint(x: dx - 4.5, y: dy)); d.closeSubpath()
            ctx.setFillColor(NSColor(calibratedRed: 0.49, green: 0.77, blue: 1, alpha: alpha).cgColor); ctx.addPath(d); ctx.fillPath()
            (item.title as NSString).draw(at: NSPoint(x: cardRect.minX + 28, y: cardRect.minY + 13), withAttributes: [.font: titleFont, .foregroundColor: NSColor(calibratedRed: 0x7C / 255, green: 0xC4 / 255, blue: 1, alpha: alpha)])
            (item.text as NSString).draw(with: CGRect(x: cardRect.minX + 14, y: cardRect.minY + 34, width: cardW - 28, height: max(16, cardH - 40)), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: bodyFont, .foregroundColor: NSColor.white.withAlphaComponent(0.92 * alpha), .paragraphStyle: para], context: nil)
        }
    }
}
