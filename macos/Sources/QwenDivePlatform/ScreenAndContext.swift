import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit
import QwenDiveCore

enum ScreenCaptureHelper {
    static func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult? {
        let b = CGDisplayBounds(CGMainDisplayID())
        let sz = CGSize(width: max(1, Int(b.width)), height: max(1, Int(b.height)))
        let img = captureViaScreenCaptureKit() ?? CGWindowListCreateImage(b, .optionOnScreenOnly, kCGNullWindowID, [.boundsIgnoreFraming, .bestResolution])
        guard let img else { print("[Capture] ScreenCaptureKit and CGWindowList fallback both returned nil"); return nil }
        let tw = maxWidth > 0 ? maxWidth : 1920, th = maxHeight > 0 ? maxHeight : 1080
        guard let jpeg = renderJPEG(baseImage: img, targetWidth: tw, targetHeight: th, strokes: strokes, screenSize: sz) else { return nil }
        return ScreenshotResult(jpegData: jpeg, base64: jpeg.base64EncodedString(), width: tw, height: th)
    }

    private static func captureViaScreenCaptureKit() -> CGImage? {
        let sem = DispatchSemaphore(value: 0), lock = NSLock()
        var result: CGImage?, done = false
        let cfg = SCStreamConfiguration(); cfg.showsCursor = true
        let nw = Int(CGDisplayPixelsWide(CGMainDisplayID())), nh = Int(CGDisplayPixelsHigh(CGMainDisplayID()))
        if nw > 0 && nh > 0 { cfg.width = nw; cfg.height = nh }
        SCShareableContent.getWithCompletionHandler { content, err in
            if let err { print("[Capture] SCShareableContent error: \(err.localizedDescription)") }
            guard let content, let first = content.displays.first else { lock.lock(); done = true; lock.unlock(); sem.signal(); return }
            let chosen = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? first
            let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: chosen, excludingApplications: own, exceptingWindows: []), configuration: cfg) { image, imgErr in
                if let imgErr { print("[Capture] SCScreenshotManager error: \(imgErr.localizedDescription)") }
                lock.lock(); result = image; done = true; lock.unlock(); sem.signal()
            }
        }
        if Thread.isMainThread {
            let dl = Date().addingTimeInterval(4.0)
            while Date() < dl {
                lock.lock(); let d = done; lock.unlock(); if d { break }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        } else { _ = sem.wait(timeout: .now() + 4.0) }
        lock.lock(); defer { lock.unlock() }; return result
    }

    static func renderJPEG(baseImage: CGImage, targetWidth: Int, targetHeight: Int, strokes: [InkStroke], screenSize: CGSize) -> Data? {
        let w = max(1, targetWidth), h = max(1, targetHeight)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        if !strokes.isEmpty {
            let sw = screenSize.width > 0 ? screenSize.width : Double(w), sh = screenSize.height > 0 ? screenSize.height : Double(h)
            ctx.setStrokeColor(NSColor.red.withAlphaComponent(0.85).cgColor); ctx.setLineWidth(max(3, 5 * Double(w) / 1920)); ctx.setLineCap(.round); ctx.setLineJoin(.round)
            let mapPt: (CGPoint) -> CGPoint = { CGPoint(x: Double($0.x) / Double(sw) * Double(w), y: Double(h) - Double($0.y) / Double(sh) * Double(h)) }
            for s in strokes where !s.points.isEmpty {
                let p0 = mapPt(s.points[0]); ctx.move(to: p0)
                if s.points.count == 1 { ctx.addLine(to: CGPoint(x: p0.x + 0.2, y: p0.y)) } else { for pt in s.points.dropFirst() { ctx.addLine(to: mapPt(pt)) } }
                ctx.strokePath()
            }
        }
        return ctx.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.82]) }
    }
}

struct UIACandidate {
    var t: String; var n: String; var cxNorm: Int; var cyNorm: Int
    var isInWebArea: Bool; var isBrowserAddressBar: Bool; var isBookmarkBar: Bool
    init(t: String, n: String, cxNorm: Int, cyNorm: Int, isInWebArea: Bool = false, isBrowserAddressBar: Bool = false, isBookmarkBar: Bool = false) {
        self.t = t; self.n = n; self.cxNorm = cxNorm; self.cyNorm = cyNorm; self.isInWebArea = isInWebArea; self.isBrowserAddressBar = isBrowserAddressBar; self.isBookmarkBar = isBookmarkBar
    }
}

enum WindowContextCollector {
    private static let allowedUIATypes: Set<String> = ["Btn", "Chk", "Combo", "Input", "Link", "Item", "Menu", "Radio", "Tab", "UI"]
    private static let pageInteractiveTypes: Set<String> = ["Link", "Btn", "Chk", "Menu", "Radio", "Tab"]
    private static let axEnhanceLock = NSLock()
    private static var axEnhancedPIDs = Set<pid_t>()

    static func mainScreenPointSize() -> (Int, Int) {
        let b = CGDisplayBounds(CGMainDisplayID()); return (b.width > 0 && b.height > 0) ? (Int(b.width), Int(b.height)) : (1920, 1080)
    }

    static func captureWindowContext(includeUIA: Bool) -> WinContext {
        let (screenW, screenH) = mainScreenPointSize(), cursor = CGEvent(source: nil)?.location ?? .zero, frontApp = NSWorkspace.shared.frontmostApplication
        var appName = frontApp?.localizedName ?? ""; if appName.hasSuffix(".app") { appName = String(appName.dropLast(4)) }
        var fgTitle = appName, focusedWin: AXUIElement?
        if let frontApp, AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(frontApp.processIdentifier); AXUIElementSetMessagingTimeout(axApp, 0.1)
            focusedWin = axElement(axApp, kAXFocusedWindowAttribute) ?? axElement(axApp, kAXMainWindowAttribute)
            if let win = focusedWin, let t = axString(win, kAXTitleAttribute), !t.isEmpty { fgTitle = appName.isEmpty ? t : "\(appName) | \(t)" }
        }
        let winList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let coordWarning = geometryWarning(frontApp: frontApp, window: focusedWin, winList: winList)
        let uia: [UIAElement]? = (includeUIA && coordWarning == nil) ? ((frontApp != nil && AXIsProcessTrusted()) ? collectUIA(pid: frontApp!.processIdentifier, preferredWindow: focusedWin, screenW: screenW, screenH: screenH) : []) : nil
        return WinContext(screenW: screenW, screenH: screenH, foregroundTitle: fgTitle, openWindows: listOpenWindows(from: winList, limit: 14), cursorXY: [Int(cursor.x), Int(cursor.y)], uia: uia, platform: "macos", coordWarning: coordWarning)
    }

    private static func geometryWarning(frontApp: NSRunningApplication?, window: AXUIElement?, winList: [[String: Any]]) -> String? {
        guard let frontApp, let win = window, AXIsProcessTrusted() else { return nil }
        AXUIElementSetMessagingTimeout(win, 0.1)
        guard let (pos, size) = axPointSize(win) else { return nil }
        let mb = CGDisplayBounds(CGMainDisplayID())
        if mb.width > 0, mb.height > 0, !mb.contains(CGPoint(x: pos.x + size.width * 0.5, y: pos.y + size.height * 0.5)) { return "window_on_secondary_display" }
        guard size.width > 0 else { return nil }
        var cgW = 0.0, cgH = 0.0; let pid = Int(frontApp.processIdentifier)
        for d in winList where (d[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 && (d[kCGWindowOwnerPID as String] as? NSNumber)?.intValue == pid {
            if let b = d[kCGWindowBounds as String] as? [String: Any] {
                cgW = max(cgW, (b["Width"] as? NSNumber)?.doubleValue ?? 0); cgH = max(cgH, (b["Height"] as? NSNumber)?.doubleValue ?? 0)
            }
        }
        return isGeometryMismatched(axW: Double(size.width), axH: Double(size.height), cgW: cgW, cgH: cgH) ? "window_not_active_space" : nil
    }

    static func isGeometryMismatched(axW: Double, axH: Double, cgW: Double, cgH: Double) -> Bool {
        guard axW > 0, axH > 0, axW.isFinite, axH.isFinite else { return false }
        guard cgW.isFinite, cgH.isFinite, cgW > 0, cgH > 0 else { return true }
        return (cgW / axW) < 0.5 || (cgH / axH) < 0.5
    }

    /// Zero-regex single-pass whitespace collapser (~100x faster than NSRegularExpression).
    @inline(__always) static func collapseSpaces(_ raw: String, maxChars: Int = 24) -> String {
        var out = ""; out.reserveCapacity(min(raw.count, maxChars))
        var count = 0, pending = false
        for ch in raw {
            if ch.isWhitespace || ch.isNewline { if count > 0 { pending = true } }
            else {
                if pending { if count >= maxChars { break }; out.append(" "); count += 1; pending = false }
                if count >= maxChars { break }
                out.append(ch); count += 1
            }
        }
        return out
    }

    private static func uiaPriorityRank(_ c: UIACandidate) -> Int {
        if c.isBrowserAddressBar { return 4 }
        if c.isBookmarkBar { return 5 }
        if c.t == "Input" { return c.isInWebArea ? 0 : 1 }
        return (c.isInWebArea && pageInteractiveTypes.contains(c.t)) ? 2 : 3
    }

    static func prioritizeUIA(_ candidates: [UIACandidate]) -> [UIAElement] {
        let ordered = candidates.enumerated().sorted { a, b in
            let r1 = uiaPriorityRank(a.element), r2 = uiaPriorityRank(b.element)
            if r1 != r2 { return r1 < r2 }
            if a.element.cyNorm != b.element.cyNorm { return a.element.cyNorm < b.element.cyNorm }
            if a.element.cxNorm != b.element.cxNorm { return a.element.cxNorm < b.element.cxNorm }
            return a.offset < b.offset
        }
        var result: [UIAElement] = [], seen = Set<String>(), bookmarkKept = 0
        result.reserveCapacity(32); seen.reserveCapacity(48)
        for item in ordered where result.count < 32 {
            let c = item.element, safeT = allowedUIATypes.contains(c.t) ? c.t : "UI"
            let name = c.isBrowserAddressBar ? "浏览器地址栏" : { let cl = collapseSpaces(c.n, maxChars: 24); return (cl.isEmpty && safeT == "Input") ? "Input" : cl }()
            let x = MacCoords.clamp01k(c.cxNorm), y = MacCoords.clamp01k(c.cyNorm)
            guard seen.insert("\(safeT)|\(name)|\(x)|\(y)").inserted else { continue }
            if c.isBookmarkBar { if bookmarkKept >= 3 { continue }; bookmarkKept += 1 }
            result.append(UIAElement(id: result.count + 1, t: safeT, n: name, x: x, y: y))
        }
        return result
    }

    private static func listOpenWindows(from raw: [[String: Any]], limit: Int) -> [String] {
        let ownPID = Int(ProcessInfo.processInfo.processIdentifier)
        var out: [String] = [], seen = Set<String>()
        for d in raw where out.count < limit {
            guard (d[kCGWindowLayer as String] as? NSNumber)?.intValue == 0, (d[kCGWindowOwnerPID as String] as? NSNumber)?.intValue != ownPID else { continue }
            if let b = d[kCGWindowBounds as String] as? [String: Any], ((b["Width"] as? NSNumber)?.doubleValue ?? 0) < 80 || ((b["Height"] as? NSNumber)?.doubleValue ?? 0) < 80 { continue }
            let o = (d[kCGWindowOwnerName as String] as? String) ?? "", t = (d[kCGWindowName as String] as? String) ?? ""
            guard !o.isEmpty || !t.isEmpty else { continue }
            let e = t.isEmpty ? o : (o.isEmpty ? t : "\(o) | \(t)")
            if seen.insert(e).inserted { out.append(e) }
        }
        return out
    }

    static func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(v, to: AXUIElement.self)
    }

    static func axArray(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let arr = v as? [Any] else { return [] }
        return arr.compactMap { let o = $0 as AnyObject; return CFGetTypeID(o) == AXUIElementGetTypeID() ? unsafeBitCast(o, to: AXUIElement.self) : nil }
    }

    static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?; return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? (v as? String) : nil
    }

    private static func axPointSize(_ el: AXUIElement) -> (CGPoint, CGSize)? {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success, let pv, CFGetTypeID(pv) == AXValueGetTypeID(),
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success, let sv, CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        let pAx = unsafeBitCast(pv, to: AXValue.self), sAx = unsafeBitCast(sv, to: AXValue.self)
        guard AXValueGetType(pAx) == .cgPoint, AXValueGetValue(pAx, .cgPoint, &pos), AXValueGetType(sAx) == .cgSize, AXValueGetValue(sAx, .cgSize, &size) else { return nil }
        return (pos, size)
    }

    private static func axActionable(_ el: AXUIElement) -> Bool {
        var a: CFArray?
        guard AXUIElementCopyActionNames(el, &a) == .success, let arr = a as? [String] else { return false }
        return arr.contains("AXPress") || arr.contains("AXShowMenu")
    }

    static func collectUIA(pid: pid_t, preferredWindow: AXUIElement?, screenW: Int, screenH: Int) -> [UIAElement] {
        let deadline = CFAbsoluteTimeGetCurrent() + 0.22, axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.035)
        axEnhanceLock.lock(); let inserted = axEnhancedPIDs.insert(pid).inserted; axEnhanceLock.unlock()
        if inserted {
            _ = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        guard let root = preferredWindow ?? axElement(axApp, kAXFocusedWindowAttribute) ?? axArray(axApp, kAXWindowsAttribute).first ?? axElement(axApp, kAXMainWindowAttribute) else { return [] }
        var candidates: [UIACandidate] = [], visited = 0
        func walk(_ el: AXUIElement, depth: Int, inWeb: Bool) {
            if depth > 34 || visited >= 1200 || CFAbsoluteTimeGetCurrent() > deadline { return }
            visited += 1
            let role = axString(el, kAXRoleAttribute) ?? "", nextWeb = inWeb || role == "AXWebArea"
            if !role.isEmpty && role != "AXWebArea" && !AXRoleMapper.isContainerRole(role) && !AXRoleMapper.shouldSkipAlways(role: role) {
                var rawName = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute].lazy.compactMap { axString(el, $0) }.map { collapseSpaces($0, maxChars: 48) }.first { !$0.isEmpty } ?? ""
                let t = AXRoleMapper.typeCode(forAXRole: role)
                if rawName.isEmpty && t != "Input" && t != "UI" {
                    for ch in axArray(el, kAXChildrenAttribute).prefix(2) {
                        if let s = [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].lazy.compactMap({ axString(ch, $0) }).map({ collapseSpaces($0, maxChars: 48) }).first(where: { !$0.isEmpty }) {
                            rawName = s; break
                        }
                    }
                }
                let ok = (t == "UI") ? (!rawName.isEmpty && (AXRoleMapper.isOtherInteractiveRole(role) || axActionable(el))) : (!rawName.isEmpty || t == "Input")
                if ok, let (pos, size) = axPointSize(el), MacCoords.isMainScreenVisible(pos: pos, size: size, screenW: Double(screenW), screenH: Double(screenH)) {
                    let (nx, ny) = MacCoords.normalizedCenter(pos: pos, size: size, screenW: Double(screenW), screenH: Double(screenH))
                    let name = (t == "Input" && rawName.isEmpty) ? "Input" : String(rawName.prefix(24))
                    let isAddr = t == "Input" && (ny < 75 || ((name.contains("地址") || name.range(of: "address", options: .caseInsensitive) != nil) && ny < 90))
                    candidates.append(UIACandidate(t: t, n: name, cxNorm: nx, cyNorm: ny, isInWebArea: inWeb, isBrowserAddressBar: isAddr, isBookmarkBar: t == "Combo" && ny >= 75 && ny <= 125))
                }
            }
            if depth >= 34 || visited >= 1200 || CFAbsoluteTimeGetCurrent() > deadline { return }
            for child in axArray(el, kAXChildrenAttribute) {
                walk(child, depth: depth + 1, inWeb: nextWeb)
                if visited >= 1200 || CFAbsoluteTimeGetCurrent() > deadline { break }
            }
        }
        walk(root, depth: 0, inWeb: false)
        return prioritizeUIA(candidates)
    }
}

func prioritizeUIA(_ candidates: [UIACandidate]) -> [UIAElement] { WindowContextCollector.prioritizeUIA(candidates) }
func isGeometryMismatched(axW: Double, axH: Double, cgW: Double, cgH: Double) -> Bool { WindowContextCollector.isGeometryMismatched(axW: axW, axH: axH, cgW: cgW, cgH: cgH) }
