import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import QwenDiveCore

// Executes physical GUI actions and local shortcut primitives on macOS.
final class PhysicalActionPerformer {
    private let eventSource: CGEventSource?

    init() {
        eventSource = CGEventSource(stateID: .hidSystemState)
    }

    static func mainScreenSize() -> (Int, Int) {
        WindowContextCollector.mainScreenPointSize()
    }

    func isCursorInFailsafeCorner() -> Bool {
        guard let p = CGEvent(source: nil)?.location else { return false }
        return p.x <= 4 && p.y <= 4
    }

    private func makeError(_ msg: String) -> NSError {
        NSError(domain: "QwenDivePlatform", code: 1001, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    func execute(_ action: ExecAction, abortFlag: () -> Bool) throws -> String {
        if abortFlag() { throw makeError("已中断") }
        let (screenW, screenH) = Self.mainScreenSize()
        switch action.act {
        case "focus_window":
            let target = action.app ?? action.title ?? action.label ?? ""
            let result = focusWindow(named: target)
            Thread.sleep(forTimeInterval: 0.18)
            return "focus:\(result)"

        case "open_app":
            let target = action.app ?? action.title ?? action.label ?? ""
            let detail = openOrFocusApp(target)
            Thread.sleep(forTimeInterval: 0.18)
            return detail

        case "wait":
            let ms = max(40, min(1200, action.ms ?? 400))
            var remainingUs = ms * 1000
            while remainingUs > 0 {
                if abortFlag() { throw makeError("已中断") }
                let step = min(remainingUs, 30_000)
                usleep(UInt32(step))
                remainingUs -= step
            }
            return "wait:\(ms)ms"

        case "click":
            let (px, py) = MacCoords.pointFromNormalized(x: action.x, y: action.y, screenW: screenW, screenH: screenH)
            // Prefer native AXPress when an actionable control sits at the target point:
            // works even if partially obscured and leaves the user mouse cursor untouched.
            if tryAXPress(at: CGPoint(x: px, y: py)) {
                usleep(60_000)
                return "ax_press(\(px),\(py))"
            }
            smoothMove(to: CGPoint(x: px, y: py))
            leftClickOnce(clickState: 1)
            usleep(50_000)
            return "click(\(px),\(py))"

        case "double_click":
            let (px, py) = MacCoords.pointFromNormalized(x: action.x, y: action.y, screenW: screenW, screenH: screenH)
            smoothMove(to: CGPoint(x: px, y: py))
            leftClickOnce(clickState: 1)
            usleep(30_000)
            leftClickOnce(clickState: 2)
            usleep(60_000)
            return "dblclick(\(px),\(py))"

        case "right_click":
            let (px, py) = MacCoords.pointFromNormalized(x: action.x, y: action.y, screenW: screenW, screenH: screenH)
            smoothMove(to: CGPoint(x: px, y: py))
            if let down = CGEvent(mouseEventSource: eventSource, mouseType: .rightMouseDown, mouseCursorPosition: CGPoint(x: px, y: py), mouseButton: .right) {
                down.post(tap: .cghidEventTap)
            }
            usleep(15_000)
            if let up = CGEvent(mouseEventSource: eventSource, mouseType: .rightMouseUp, mouseCursorPosition: CGPoint(x: px, y: py), mouseButton: .right) {
                up.post(tap: .cghidEventTap)
            }
            usleep(60_000)
            return "rclick(\(px),\(py))"

        case "type":
            let text = action.text ?? ""
            let xn = MacCoords.clamp01k(action.x ?? 500)
            let yn = MacCoords.clamp01k(action.y ?? 500)
            let clickFirst = action.clickFirst ?? true
            if abortFlag() { throw makeError("已中断") }
            if clickFirst && (xn != 500 || yn != 500) {
                let (px, py) = MacCoords.pointFromNormalized(x: xn, y: yn, screenW: screenW, screenH: screenH)
                let target = CGPoint(x: px, y: py)
                tryAXFocusInput(at: target)
                if abortFlag() { throw makeError("已中断") }
                smoothMove(to: target)
                leftClickOnce(clickState: 1)
                usleep(120_000)
            }
            if action.clear == true {
                if abortFlag() { throw makeError("已中断") }
                postHotkey(keys: ["cmd", "a"])
                usleep(40_000)
                postHotkey(keys: ["backspace"])
                usleep(40_000)
            }
            if abortFlag() { throw makeError("已中断") }
            postUnicodeText(text)
            usleep(60_000)
            if action.pressEnter == true {
                postHotkey(keys: ["return"])
                usleep(120_000)
            }
            return "type:\(String(text.prefix(20)))"

        case "hotkey":
            let keys = action.keys ?? []
            postHotkey(keys: keys)
            usleep(60_000)
            let label = keys.joined(separator: "+")
            return "hotkey:\(label)"

        case "scroll":
            let dy = action.dy ?? -400
            postScroll(dy: dy)
            usleep(60_000)
            return "scroll:\(dy)"

        default:
            throw makeError("不支持的动作: \(action.act)")
        }
    }

    // Hit-test AX controls at screen point without moving the pointer. Walks up to 5 parents
    // to find an element advertising AXPress, with tight IPC timeouts so apps cannot stall us.
    func tryAXPress(at point: CGPoint) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.08)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float32(point.x), Float32(point.y), &hit) == .success, let start = hit else {
            return false
        }
        var current: AXUIElement? = start
        for _ in 0..<5 {
            guard let el = current else { break }
            AXUIElementSetMessagingTimeout(el, 0.08)
            var names: CFArray?
            if AXUIElementCopyActionNames(el, &names) == .success, let arr = names as? [String], arr.contains("AXPress") {
                return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
            }
            var parentVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentVal) == .success,
                  let pv = parentVal, CFGetTypeID(pv) == AXUIElementGetTypeID() else { break }
            current = unsafeBitCast(pv, to: AXUIElement.self)
        }
        return false
    }

    // Best-effort AX focus for text inputs at screen point. Never calls AXPress on inputs.
    // Checks hit element plus up to 2 ancestor levels with tight IPC timeouts so apps cannot stall us.
    func tryAXFocusInput(at point: CGPoint) {
        guard AXIsProcessTrusted() else { return }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.08)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float32(point.x), Float32(point.y), &hit) == .success, let start = hit else {
            return
        }
        var current: AXUIElement? = start
        for _ in 0..<3 {
            guard let el = current else { break }
            AXUIElementSetMessagingTimeout(el, 0.08)
            var roleVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleVal) == .success,
               let role = roleVal as? String,
               AXRoleMapper.isTextInputRole(role) {
                AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                return
            }
            var parentVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentVal) == .success,
                  let pv = parentVal, CFGetTypeID(pv) == AXUIElementGetTypeID() else { break }
            current = unsafeBitCast(pv, to: AXUIElement.self)
        }
    }

    // MARK: Mouse and keyboard event helpers

    func smoothMove(to target: CGPoint) {
        let start = CGEvent(source: nil)?.location ?? target
        let steps = 4
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
            if let ev = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) {
                ev.post(tap: .cghidEventTap)
            }
            usleep(5_000)
        }
    }

    private func leftClickOnce(clickState: Int64) {
        let pt = CGEvent(source: nil)?.location ?? .zero
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left) {
            down.setIntegerValueField(.mouseEventClickState, value: clickState)
            down.post(tap: .cghidEventTap)
        }
        usleep(15_000)
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
            up.setIntegerValueField(.mouseEventClickState, value: clickState)
            up.post(tap: .cghidEventTap)
        }
    }

    func postHotkey(keys: [String]) {
        guard !keys.isEmpty else { return }
        var modifierKeys: [(code: CGKeyCode, flag: CGEventFlags)] = []
        var normalKeys: [CGKeyCode] = []

        for k in keys {
            if let mf = MacKeyMap.modifierFlag(for: k), let mk = MacKeyMap.modifierKeyCode(for: k) {
                if !modifierKeys.contains(where: { $0.code == mk }) {
                    modifierKeys.append((mk, mf))
                }
            } else if let vk = MacKeyMap.keyCode(for: k), !MacKeyMap.isModifierKeyCode(vk) {
                if !normalKeys.contains(vk) { normalKeys.append(vk) }
            }
        }

        var currentFlags: CGEventFlags = []
        // Press modifier virtual keys first so raw modifier key events also carry flags.
        for m in modifierKeys {
            currentFlags.insert(m.flag)
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: m.code, keyDown: true) {
                ev.flags = currentFlags
                ev.post(tap: .cghidEventTap)
            }
            usleep(8_000)
        }

        let comboFlags = MacKeyMap.modifierFlags(for: keys)
        if normalKeys.isEmpty {
            for m in modifierKeys.reversed() {
                currentFlags.remove(m.flag)
                if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: m.code, keyDown: false) {
                    ev.flags = currentFlags
                    ev.post(tap: .cghidEventTap)
                }
                usleep(8_000)
            }
            usleep(20_000)
            return
        }

        for vk in normalKeys {
            if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: vk, keyDown: true) {
                down.flags = comboFlags
                down.post(tap: .cghidEventTap)
            }
            usleep(8_000)
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: vk, keyDown: false) {
                up.flags = comboFlags
                up.post(tap: .cghidEventTap)
            }
            usleep(8_000)
        }

        for m in modifierKeys.reversed() {
            currentFlags.remove(m.flag)
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: m.code, keyDown: false) {
                ev.flags = currentFlags
                ev.post(tap: .cghidEventTap)
            }
            usleep(8_000)
        }
        usleep(20_000)
    }

    // Unicode string injection bypasses keyboard layout and IME, so Chinese text never produces wrong glyphs.
    func postUnicodeText(_ text: String) {
        guard !text.isEmpty else { return }
        // Small batches (<=16 Characters, <=20 UTF-16 units) on Character boundaries, 15ms apart.
        let chunks = MacTextBatcher.batches(for: text, maxCharacters: 16, maxUTF16Units: 20)
        for chunk in chunks {
            let units = Array(chunk.utf16)
            guard !units.isEmpty else { continue }
            units.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true) {
                    down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
                    down.post(tap: .cghidEventTap)
                }
                usleep(5_000)
                if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) {
                    up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
                    up.post(tap: .cghidEventTap)
                }
            }
            usleep(15_000)
        }
    }

    func postScroll(dy: Int) {
        // Quartz wheel1 > 0 scrolls UP, wheel1 < 0 scrolls DOWN. Contract: dy < 0 scrolls DOWN, dy > 0 scrolls UP.
        let wheel = MacCoords.scrollWheel1(forDY: dy)
        if let ev = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .line,
            wheelCount: 1,
            wheel1: wheel,
            wheel2: 0,
            wheel3: 0
        ) {
            ev.post(tap: .cghidEventTap)
        }
    }

    // MARK: Window focus and app launch

    func focusWindow(named target: String) -> String {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "NOT_FOUND:" }
        let needle = trimmed.lowercased()
        let candidate = AppMapping.candidates(for: trimmed)
        let namesLower = candidate.names.map { $0.lowercased() }

        let running = NSWorkspace.shared.runningApplications
        let matches: [NSRunningApplication] = running.filter { app in
            let loc = (app.localizedName ?? "").lowercased()
            let bid = (app.bundleIdentifier ?? "").lowercased()
            if loc == needle || bid == needle { return true }
            if !loc.isEmpty && loc.contains(needle) { return true }
            if namesLower.contains(where: { !$0.isEmpty && (loc == $0 || loc.contains($0)) }) { return true }
            if candidate.bundleIds.contains(where: { $0.lowercased() == bid }) { return true }
            return false
        }

        // Prefer exact name match and regular activation policy apps.
        let sorted = matches.sorted { a, b in
            let aExact = (a.localizedName ?? "").lowercased() == needle
            let bExact = (b.localizedName ?? "").lowercased() == needle
            if aExact != bExact { return aExact }
            let aReg = a.activationPolicy == .regular
            let bReg = b.activationPolicy == .regular
            if aReg != bReg { return aReg }
            return false
        }

        guard let app = sorted.first else {
            return "NOT_FOUND:\(trimmed)"
        }

        _ = app.activate(options: [.activateAllWindows])
        if AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.15)
            AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
               let arr = value as? [Any], !arr.isEmpty {
                for item in arr {
                    let obj = item as AnyObject
                    if CFGetTypeID(obj) == AXUIElementGetTypeID() {
                        let win = obj as! AXUIElement
                        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                        break
                    }
                }
            }
        }
        return app.localizedName ?? trimmed
    }

    // Returns "open:<app>" on launch success, or "focus_existing:<name>" when an existing window is focused.
    func openOrFocusApp(_ rawName: String) -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "open:" }

        let candidate = AppMapping.candidates(for: name)

        // 1. Bundle identifier open (exact, locale-independent).
        for bundle in candidate.bundleIds {
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) != nil {
                if runOpenTool(arguments: ["-b", bundle]) {
                    return "open:\(name)"
                }
            }
        }

        // 2. `open -a <AppName>` for canonical and raw app names.
        var tried = Set<String>()
        for appName in candidate.names {
            let key = appName.lowercased()
            if tried.contains(key) { continue }
            tried.insert(key)
            if runOpenTool(arguments: ["-a", appName]) {
                return "open:\(name)"
            }
        }

        // 3. File path or URL fallback.
        if name.hasPrefix("/") || name.hasPrefix("~/") || name.lowercased().hasSuffix(".app") {
            let path = NSString(string: name).expandingTildeInPath
            if FileManager.default.fileExists(atPath: path), runOpenTool(arguments: [path]) {
                return "open:\(name)"
            }
        }
        if name.hasPrefix("http://") || name.hasPrefix("https://") {
            if let url = AppMapping.webURL(from: name) {
                let encodedURL = url.absoluteString
                if NSWorkspace.shared.open(url) || runOpenTool(arguments: [encodedURL]) {
                    return "open:\(name)"
                }
            }
        }

        // 4. Fallback to focusing an already-open matching window.
        let focused = focusWindow(named: name)
        if !focused.hasPrefix("NOT_FOUND:") {
            return "focus_existing:\(focused)"
        }
        return "open:NOT_FOUND:\(name)"
    }

    @discardableResult
    private func runOpenTool(arguments: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return false
        }
        // `open` returns immediately once LaunchServices accepts the request.
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    // MARK: Media keys and shell helpers for shortcuts

    func postMediaKey(_ key: String) {
        let k = key.lowercased()
        let keyType: Int
        switch k {
        case "play_pause", "playpause", "play", "pause", "media_play":
            keyType = 16 // NX_KEYTYPE_PLAY
        case "next", "next_track", "media_next":
            keyType = 17 // NX_KEYTYPE_NEXT
        case "previous", "prev", "previous_track", "media_previous":
            keyType = 18 // NX_KEYTYPE_PREVIOUS
        default:
            return
        }
        // Standard macOS systemDefined media key sequence: subtype 8, data1 = (keyType << 16) | (down ? 0xA00 : 0xB00).
        for isDown in [true, false] {
            let subBits: UInt = isDown ? 0xA00 : 0xB00
            let data1 = Int(keyType << 16) | Int(subBits)
            if let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: subBits),
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            ) {
                _ = ev.cgEvent?.post(tap: .cghidEventTap)
            }
            usleep(10_000)
        }
    }

    @discardableResult
    func runProcess(path: String, arguments: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }
}