import AppKit
import ApplicationServices
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import ScreenCaptureKit
import QwenDiveCore

// MARK: - Screen capture with ScreenCaptureKit + CGWindowList fallback and red pen compositing

enum ScreenCaptureHelper {
    private final class CaptureBox {
        let lock = NSLock()
        var image: CGImage?
        var done = false
    }

    static func captureScreenJPEG(maxWidth: Int, maxHeight: Int, strokes: [InkStroke]) -> ScreenshotResult? {
        // Off-main is preferred; main thread also works because waitUntil pumps the run loop.
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let screenSize = CGSize(width: max(1, Int(mainBounds.width)), height: max(1, Int(mainBounds.height)))

        var rawImage = captureViaScreenCaptureKit(screenBounds: mainBounds)
        if rawImage == nil {
            rawImage = CGWindowListCreateImage(
                mainBounds,
                .optionOnScreenOnly,
                kCGNullWindowID,
                [.boundsIgnoreFraming, .bestResolution]
            )
        }
        guard let baseImage = rawImage else { return nil }
        let targetW = maxWidth > 0 ? maxWidth : 1920
        let targetH = maxHeight > 0 ? maxHeight : 1080
        guard let jpeg = renderJPEG(
            baseImage: baseImage,
            targetWidth: targetW,
            targetHeight: targetH,
            strokes: strokes,
            screenSize: screenSize
        ) else { return nil }

        return ScreenshotResult(jpegData: jpeg, base64: jpeg.base64EncodedString(), width: targetW, height: targetH)
    }

    private static func captureViaScreenCaptureKit(screenBounds: CGRect) -> CGImage? {
        let box = CaptureBox()
        let cfg = SCStreamConfiguration()
        cfg.showsCursor = true
        // Capture at native backing pixel resolution to preserve sharp text before resize.
        let nativeW = Int(CGDisplayPixelsWide(CGMainDisplayID()))
        let nativeH = Int(CGDisplayPixelsHigh(CGMainDisplayID()))
        if nativeW > 0 && nativeH > 0 {
            cfg.width = nativeW
            cfg.height = nativeH
        }

        SCShareableContent.getWithCompletionHandler { content, _ in
            guard let content = content, let display = content.displays.first else {
                box.lock.lock()
                box.done = true
                box.lock.unlock()
                return
            }
            // Prefer the main display when SCDisplay order differs.
            let mainID = CGMainDisplayID()
            let chosenDisplay = content.displays.first(where: { $0.displayID == mainID }) ?? display
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownApps = content.applications.filter { $0.processID == ownPID }
            let filter = SCContentFilter(display: chosenDisplay, excludingApplications: ownApps, exceptingWindows: [])
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { image, _ in
                box.lock.lock()
                box.image = image
                box.done = true
                box.lock.unlock()
            }
        }

        waitUntil(timeout: 4.0) {
            box.lock.lock()
            defer { box.lock.unlock() }
            return box.done
        }
        box.lock.lock()
        defer { box.lock.unlock() }
        return box.image
    }

    private static func waitUntil(timeout: TimeInterval, isDone: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !isDone() && Date() < deadline {
            if Thread.isMainThread {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            } else {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    // Direct resize to (targetWidth, targetHeight) matches Python PIL im.resize((1920, 1080)) used by server/model.
    // Strokes arrive in main-screen Quartz top-left point coordinates and are stateless per call.
    static func renderJPEG(baseImage: CGImage, targetWidth: Int, targetHeight: Int, strokes: [InkStroke], screenSize: CGSize) -> Data? {
        let w = max(1, targetWidth)
        let h = max(1, targetHeight)
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        if !strokes.isEmpty {
            let sw = screenSize.width > 0 ? screenSize.width : Double(w)
            let sh = screenSize.height > 0 ? screenSize.height : Double(h)
            ctx.setStrokeColor(NSColor.red.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(max(3.0, 5.0 * Double(w) / 1920.0))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            func mapPoint(_ p: CGPoint) -> CGPoint {
                let x = Double(p.x) / Double(sw) * Double(w)
                // CGContext has bottom-left origin; Quartz screen points have top-left origin.
                let y = Double(h) - (Double(p.y) / Double(sh) * Double(h))
                return CGPoint(x: x, y: y)
            }

            for stroke in strokes where !stroke.points.isEmpty {
                if stroke.points.count == 1, let only = stroke.points.first {
                    let p0 = mapPoint(only)
                    ctx.move(to: p0)
                    ctx.addLine(to: CGPoint(x: p0.x + 0.2, y: p0.y))
                } else {
                    for (idx, pt) in stroke.points.enumerated() {
                        let p = mapPoint(pt)
                        if idx == 0 { ctx.move(to: p) } else { ctx.addLine(to: p) }
                    }
                }
                ctx.strokePath()
            }
        }

        guard let outImage = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: outImage)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82])
    }
}

// MARK: - Window context and AX tree inspection

enum WindowContextCollector {
    static func mainScreenPointSize() -> (Int, Int) {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        if bounds.width > 0 && bounds.height > 0 {
            return (Int(bounds.width), Int(bounds.height))
        }
        return (1920, 1080)
    }

    static func captureWindowContext(includeUIA: Bool) -> WinContext {
        let (screenW, screenH) = mainScreenPointSize()
        let cursor = CGEvent(source: nil)?.location ?? .zero
        let cursorXY = [Int(cursor.x), Int(cursor.y)]

        let frontApp = NSWorkspace.shared.frontmostApplication
        var appName = frontApp?.localizedName ?? ""
        if appName.hasSuffix(".app") { appName = String(appName.dropLast(4)) }

        var fgTitle = appName
        var focusedWindow: AXUIElement?
        if let frontApp = frontApp, AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.1)
            if let win = axElement(axApp, kAXFocusedWindowAttribute) {
                focusedWindow = win
            } else if let mainWin = axElement(axApp, kAXMainWindowAttribute) {
                focusedWindow = mainWin
            }
            if let win = focusedWindow, let t = axString(win, kAXTitleAttribute), !t.isEmpty {
                fgTitle = appName.isEmpty ? t : "\(appName) | \(t)"
            }
        }

        let openWindows = listOpenWindows(limit: 14)

        var uiaElements: [UIAElement]? = nil
        if includeUIA {
            if let frontApp = frontApp, AXIsProcessTrusted() {
                uiaElements = collectUIA(
                    pid: frontApp.processIdentifier,
                    preferredWindow: focusedWindow,
                    screenW: screenW,
                    screenH: screenH
                )
            } else {
                uiaElements = []
            }
        }

        return WinContext(
            screenW: screenW,
            screenH: screenH,
            foregroundTitle: fgTitle,
            openWindows: openWindows,
            cursorXY: cursorXY,
            uia: uiaElements,
            platform: "macos"
        )
    }

    private static func listOpenWindows(limit: Int) -> [String] {
        guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let ownPID = Int(ProcessInfo.processInfo.processIdentifier)
        var out: [String] = []
        var seen = Set<String>()
        for dict in raw {
            if out.count >= limit { break }
            let layer = (dict[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            if layer != 0 { continue }
            let pid = (dict[kCGWindowOwnerPID as String] as? NSNumber)?.intValue ?? -1
            if pid == ownPID { continue }
            if let boundsDict = dict[kCGWindowBounds as String] as? [String: Any] {
                let w = (boundsDict["Width"] as? NSNumber)?.doubleValue ?? 0
                let h = (boundsDict["Height"] as? NSNumber)?.doubleValue ?? 0
                if w < 80 || h < 80 { continue }
            }
            let owner = (dict[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (dict[kCGWindowName as String] as? String) ?? ""
            if owner.isEmpty && title.isEmpty { continue }
            let entry = title.isEmpty ? owner : (owner.isEmpty ? title : "\(owner) | \(title)")
            if seen.insert(entry).inserted {
                out.append(entry)
            }
        }
        return out
    }

    private static func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &value)
        guard err == .success, let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let result = v as! AXUIElement
        return result
    }

    private static func axArray(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &value)
        guard err == .success, let v = value, CFGetTypeID(v) == CFArrayGetTypeID() else { return [] }
        guard let cfArr = v as? [Any] else { return [] }
        return cfArr.compactMap { item -> AXUIElement? in
            let anyObj = item as AnyObject
            guard CFGetTypeID(anyObj) == AXUIElementGetTypeID() else { return nil }
            let el = anyObj as! AXUIElement
            return el
        }
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &value)
        guard err == .success, let v = value, CFGetTypeID(v) == CFStringGetTypeID() else { return nil }
        return (v as! CFString) as String
    }

    private static func axPointSize(_ el: AXUIElement) -> (CGPoint, CGSize)? {
        var posVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
              let pv = posVal, CFGetTypeID(pv) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero
        let pvAx = pv as! AXValue
        guard AXValueGetType(pvAx) == .cgPoint, AXValueGetValue(pvAx, .cgPoint, &pos) else { return nil }

        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let sv = sizeVal, CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        let svAx = sv as! AXValue
        guard AXValueGetType(svAx) == .cgSize, AXValueGetValue(svAx, .cgSize, &size) else { return nil }
        return (pos, size)
    }

    private static func axActionable(_ el: AXUIElement) -> Bool {
        var actions: CFArray?
        guard AXUIElementCopyActionNames(el, &actions) == .success, let arr = actions as? [String] else {
            return false
        }
        return arr.contains("AXPress") || arr.contains("AXShowMenu")
    }

    static func collectUIA(pid: pid_t, preferredWindow: AXUIElement?, screenW: Int, screenH: Int) -> [UIAElement] {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.1)
        // Expose full web/Electron trees in Chromium-based and hybrid macOS apps.
        // Unsupported apps ignore these safely; deadline budget below bounds any tree expansion.
        _ = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        var roots: [AXUIElement] = []
        if let win = preferredWindow {
            roots.append(win)
        } else if let win = axElement(axApp, kAXFocusedWindowAttribute) {
            roots.append(win)
        } else {
            let wins = axArray(axApp, kAXWindowsAttribute)
            if let first = wins.first {
                roots.append(first)
            } else if let mainWin = axElement(axApp, kAXMainWindowAttribute) {
                roots.append(mainWin)
            }
        }

        let maxDepth = 16
        let maxVisited = 500
        let maxResults = 28
        let deadline = CFAbsoluteTimeGetCurrent() + 0.09

        var results: [UIAElement] = []
        var visited = 0
        var seenNameType = Set<String>()

        func walk(_ el: AXUIElement, depth: Int) {
            if depth > maxDepth || visited >= maxVisited || results.count >= maxResults { return }
            if CFAbsoluteTimeGetCurrent() > deadline { return }
            visited += 1

            let role = axString(el, kAXRoleAttribute) ?? ""
            var collect = false
            var t = "UI"
            var name = ""

            if !AXRoleMapper.shouldSkipAlways(role: role) {
                if let rawTitle = axString(el, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
                    name = rawTitle
                } else if let desc = axString(el, kAXDescriptionAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                    name = desc
                } else if let val = axString(el, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                    name = val
                }
                name = name.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)

                t = AXRoleMapper.typeCode(forAXRole: role)
                if AXRoleMapper.isContainerRole(role) {
                    collect = false
                } else if role.isEmpty {
                    collect = false
                } else if t == "UI" {
                    collect = !name.isEmpty && (AXRoleMapper.isOtherInteractiveRole(role) || axActionable(el))
                } else {
                    // Matches Python uia_inspector: unnamed non-Input controls are skipped.
                    collect = !name.isEmpty || t == "Input"
                    if t == "Input" && name.isEmpty { name = "Input" }
                }
            }

            if collect, let (pos, size) = axPointSize(el),
               MacCoords.isMainScreenVisible(pos: pos, size: size, screenW: Double(screenW), screenH: Double(screenH)) {
                let (nx, ny) = MacCoords.normalizedCenter(pos: pos, size: size, screenW: Double(screenW), screenH: Double(screenH))
                let shortName = String(name.prefix(28))
                let key = "\(t)|\(shortName)|\(nx / 10)|\(ny / 10)"
                if !seenNameType.contains(key) {
                    seenNameType.insert(key)
                    results.append(UIAElement(id: results.count + 1, t: t, n: shortName, x: nx, y: ny))
                }
            }

            if results.count >= maxResults || visited >= maxVisited || CFAbsoluteTimeGetCurrent() > deadline { return }
            for child in axArray(el, kAXChildrenAttribute) {
                walk(child, depth: depth + 1)
                if results.count >= maxResults || visited >= maxVisited || CFAbsoluteTimeGetCurrent() > deadline { break }
            }
        }

        for r in roots {
            walk(r, depth: 0)
            if results.count >= maxResults || visited >= maxVisited || CFAbsoluteTimeGetCurrent() > deadline { break }
        }
        return results
    }
}