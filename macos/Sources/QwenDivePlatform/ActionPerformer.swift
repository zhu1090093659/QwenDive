import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import QwenDiveCore

// MARK: - Pure input planning (no system API; safe for offline unit tests)

enum TypeStep: Equatable {
    case click(x: Int, y: Int)
    case verifyFocus
    case cmdA
    case backspace
    case unicode(String)
    case enter
    case sleepMs(Int)
}

enum TypePlanResult: Equatable {
    case success([TypeStep])
    case failure(String)
}

// Pure planner for type actions. Ironclad rule: unless the observed focus after the optional
// click lands on a text input role (AXTextField/AXTextArea/AXComboBox/AXSearchField) or an
// isEditable == true element, planning fails and emits NO clear/input/enter steps at all.
enum TypeInputPlanner {
    static func isTextInputFocus(role: String?, isEditable: Bool) -> Bool {
        if isEditable { return true }
        guard let role = role else { return false }
        return AXRoleMapper.isTextInputRole(role)
    }

    // Click decision depends ONLY on clickFirst and both coordinates being non-nil.
    // (500, 500) is a normal screen coordinate, never a sentinel.
    static func clickTarget(x: Int?, y: Int?, clickFirst: Bool, screenW: Int, screenH: Int) -> (x: Int, y: Int)? {
        guard clickFirst, let x = x, let y = y else { return nil }
        let (px, py) = MacCoords.pointFromNormalized(x: x, y: y, screenW: screenW, screenH: screenH)
        return (x: px, y: py)
    }

    static func focusNotInputMessage(role: String?) -> String {
        "focus_not_input: 未聚焦到文本输入框（当前焦点 role=\(role ?? "nil")），已拒绝清空与输入"
    }

    // Builds the full logical plan. checkFocus reports the focus state AFTER the optional click
    // (mocked in offline tests; backed by real AX polling on the execution path).
    static func makePlan(
        text: String,
        x: Int?,
        y: Int?,
        clickFirst: Bool = true,
        clear: Bool = false,
        pressEnter: Bool = false,
        screenW: Int,
        screenH: Int,
        checkFocus: () -> (role: String?, isEditable: Bool)
    ) -> TypePlanResult {
        var steps: [TypeStep] = []
        if let t = clickTarget(x: x, y: y, clickFirst: clickFirst, screenW: screenW, screenH: screenH) {
            steps.append(.click(x: t.x, y: t.y))
            steps.append(.sleepMs(120))
        }
        steps.append(.verifyFocus)

        let focus = checkFocus()
        guard isTextInputFocus(role: focus.role, isEditable: focus.isEditable) else {
            return .failure(focusNotInputMessage(role: focus.role))
        }

        if clear {
            steps.append(.cmdA)
            steps.append(.sleepMs(40))
            steps.append(.backspace)
            steps.append(.sleepMs(40))
            steps.append(.verifyFocus)
        }

        steps.append(.unicode(text))
        steps.append(.sleepMs(60))

        if pressEnter {
            // Runtime re-verifies focus at this .verifyFocus step before allowing .enter.
            steps.append(.verifyFocus)
            steps.append(.enter)
        }
        return .success(steps)
    }
}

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

    private func makeInputError(_ msg: String) -> NSError {
        NSError(domain: "QwenDiveInput", code: 1001, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    func execute(_ action: ExecAction, abortFlag: () -> Bool) throws -> String {
        if abortFlag() { throw makeError("已中断") }
        let (screenW, screenH) = Self.mainScreenSize()
        switch action.act {
        case "focus_window":
            let target = action.app ?? action.title ?? action.label ?? ""
            let result = focusWindow(named: target)
            Thread.sleep(forTimeInterval: 0.18)
            if result.hasPrefix("NOT_FOUND") {
                throw makeError("focus_not_found: 未找到正在运行的窗口 \(target)")
            }
            return "focus:\(result)"

        case "open_app":
            let target = action.app ?? action.title ?? action.label ?? ""
            let detail = openOrFocusApp(target)
            Thread.sleep(forTimeInterval: 0.18)
            if detail.contains("NOT_FOUND") || detail.hasPrefix("open_url_failed:") {
                throw makeError("open_app_failed: \(detail)")
            }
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
            let target = CGPoint(x: px, y: py)
            smoothMove(to: target)
            leftClickOnce(at: target, clickState: 1)
            usleep(50_000)
            return "click(\(px),\(py))"

        case "double_click":
            let (px, py) = MacCoords.pointFromNormalized(x: action.x, y: action.y, screenW: screenW, screenH: screenH)
            let target = CGPoint(x: px, y: py)
            smoothMove(to: target)
            leftClickOnce(at: target, clickState: 1)
            usleep(30_000)
            leftClickOnce(at: target, clickState: 2)
            usleep(60_000)
            return "dblclick(\(px),\(py))"

        case "right_click":
            let (px, py) = MacCoords.pointFromNormalized(x: action.x, y: action.y, screenW: screenW, screenH: screenH)
            let target = CGPoint(x: px, y: py)
            smoothMove(to: target)
            if let down = CGEvent(mouseEventSource: eventSource, mouseType: .rightMouseDown, mouseCursorPosition: target, mouseButton: .right) {
                down.flags = []
                down.post(tap: .cghidEventTap)
            }
            usleep(15_000)
            if let up = CGEvent(mouseEventSource: eventSource, mouseType: .rightMouseUp, mouseCursorPosition: target, mouseButton: .right) {
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
            usleep(60_000)
            return "rclick(\(px),\(py))"

        case "type":
            return try executeType(action, screenW: screenW, screenH: screenH, abortFlag: abortFlag)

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

    // Pure role whitelist for AXPress: only explicit action roles qualify. Text inputs and
    // plain containers (AXGroup/AXScrollArea/etc.) never take AXPress here.
    static func isAXPressAllowedRole(_ role: String?) -> Bool {
        guard let role = role else { return false }
        switch role {
        case "AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXCheckBox", "AXRadioButton":
            return true
        default:
            return false
        }
    }

    // Hit-test AX controls at screen point without moving the pointer. Only presses explicit
    // action roles within 3 ancestor hops that belong to the frontmost app and advertise AXPress.
    // Any text-input role on the hit element or within 3 ancestor levels vetoes AXPress so we
    // fall back to a normal physical click (Chrome advertises AXPress on AXTextField).
    func tryAXPress(at point: CGPoint) -> Bool {
        guard AXIsProcessTrusted(), let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return false
        }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.08)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float32(point.x), Float32(point.y), &hit) == .success, let start = hit else {
            return false
        }

        var chain: [AXUIElement] = []
        var current: AXUIElement? = start
        for _ in 0...3 {
            guard let el = current else { break }
            AXUIElementSetMessagingTimeout(el, 0.08)
            guard pidOf(el) == frontPID else { return false }
            chain.append(el)
            current = copyAXElement(el, kAXParentAttribute as CFString)
        }

        // Veto if hit element or any of up to 3 ancestors is a text input role.
        for el in chain {
            if let role = copyAXString(el, kAXRoleAttribute as CFString), AXRoleMapper.isTextInputRole(role) {
                return false
            }
        }

        // Press the nearest explicit action role that advertises AXPress; skip plain containers.
        for el in chain {
            let role = copyAXString(el, kAXRoleAttribute as CFString)
            guard Self.isAXPressAllowedRole(role) else { continue }
            var names: CFArray?
            if AXUIElementCopyActionNames(el, &names) == .success, let arr = names as? [String], arr.contains("AXPress") {
                return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
            }
            return false
        }
        return false
    }

    // Best-effort AX focus for text inputs at screen point. Never calls AXPress on inputs.
    // Verifies every element's PID matches the frontmost app, checks AXSet return codes, and
    // walks up to 8 ancestor levels with tight IPC timeouts so apps cannot stall us.
    @discardableResult
    func tryAXFocusInput(at point: CGPoint) -> Bool {
        guard AXIsProcessTrusted(), let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return false
        }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.08)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float32(point.x), Float32(point.y), &hit) == .success, let start = hit else {
            return false
        }
        var current: AXUIElement? = start
        var focused = false
        for _ in 0..<8 {
            guard let el = current else { break }
            AXUIElementSetMessagingTimeout(el, 0.08)
            guard pidOf(el) == frontPID else { break }
            if isTextInputLike(el) {
                let err = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if err == .success { focused = true }
            }
            current = copyAXElement(el, kAXParentAttribute as CFString)
        }
        return focused
    }

    // MARK: Closed-loop type execution and AX state helpers

    private func executeType(_ action: ExecAction, screenW: Int, screenH: Int, abortFlag: () -> Bool) throws -> String {
        let text = action.text ?? ""
        let clickFirst = action.clickFirst ?? true
        let clear = action.clear == true
        let pressEnter = action.pressEnter == true

        let clickPt = TypeInputPlanner.clickTarget(
            x: action.x, y: action.y, clickFirst: clickFirst, screenW: screenW, screenH: screenH
        )
        if let pt = clickPt {
            if abortFlag() { throw makeError("已中断") }
            let target = CGPoint(x: pt.x, y: pt.y)
            _ = tryAXFocusInput(at: target)
            if abortFlag() { throw makeError("已中断") }
            smoothMove(to: target)
            leftClickOnce(at: target, clickState: 1)
            usleep(120_000)
        }

        if abortFlag() { throw makeError("已中断") }
        let planResult = TypeInputPlanner.makePlan(
            text: text,
            x: action.x,
            y: action.y,
            clickFirst: clickFirst,
            clear: clear,
            pressEnter: pressEnter,
            screenW: screenW,
            screenH: screenH,
            checkFocus: { () -> (role: String?, isEditable: Bool) in
                self.pollTextInputFocus(maxAttempts: 5, intervalUs: 50_000)
            }
        )

        let steps: [TypeStep]
        switch planResult {
        case .failure(let reason):
            throw makeInputError(reason)
        case .success(let planned):
            steps = planned
        }

        // The click (and its 120ms settle) plus the initial .verifyFocus already ran above to
        // produce the planner's focus input. Execute the remaining steps with live guards.
        let completedPrefix = (clickPt != nil ? 2 : 0) + 1
        for step in steps.dropFirst(completedPrefix) {
            if abortFlag() { throw makeError("已中断") }
            switch step {
            case .click:
                continue
            case .sleepMs(let ms):
                try sleepInterruptible(ms: ms, abortFlag: abortFlag)
            case .verifyFocus:
                try requireTextInputFocusNow()
            case .cmdA:
                try requireTextInputFocusNow()
                postHotkey(keys: ["cmd", "a"])
            case .backspace:
                postHotkey(keys: ["backspace"])
            case .unicode(let s):
                try requireTextInputFocusNow()
                postUnicodeText(s)
            case .enter:
                try requireTextInputFocusNow()
                postHotkey(keys: ["return"])
                usleep(120_000)
            }
        }

        let preview = String(text.prefix(20))
        if let pt = clickPt {
            return "type@\(pt.x),\(pt.y):\(preview)"
        }
        return "type:focus-ok:\(preview)"
    }

    private func requireTextInputFocusNow() throws {
        let f = readFrontmostFocusedState()
        guard TypeInputPlanner.isTextInputFocus(role: f.role, isEditable: f.isEditable) else {
            throw makeInputError(TypeInputPlanner.focusNotInputMessage(role: f.role))
        }
    }

    private func sleepInterruptible(ms: Int, abortFlag: () -> Bool) throws {
        var remainingUs = max(0, ms) * 1000
        while remainingUs > 0 {
            if abortFlag() { throw makeError("已中断") }
            let step = min(remainingUs, 20_000)
            usleep(UInt32(step))
            remainingUs -= step
        }
    }

    // Polls frontmost app's kAXFocusedUIElementAttribute up to maxAttempts times with intervalUs between tries.
    private func pollTextInputFocus(maxAttempts: Int, intervalUs: useconds_t) -> (role: String?, isEditable: Bool) {
        var last: (role: String?, isEditable: Bool) = (nil, false)
        let attempts = max(1, maxAttempts)
        for i in 0..<attempts {
            last = readFrontmostFocusedState()
            if TypeInputPlanner.isTextInputFocus(role: last.role, isEditable: last.isEditable) {
                return last
            }
            if i < attempts - 1 {
                usleep(intervalUs)
            }
        }
        return last
    }

    private func readFrontmostFocusedState() -> (role: String?, isEditable: Bool) {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else {
            return (nil, false)
        }
        let frontPID = app.processIdentifier
        let axApp = AXUIElementCreateApplication(frontPID)
        AXUIElementSetMessagingTimeout(axApp, 0.08)
        guard let el = copyAXElement(axApp, kAXFocusedUIElementAttribute as CFString) else {
            return (nil, false)
        }
        AXUIElementSetMessagingTimeout(el, 0.08)
        guard pidOf(el) == frontPID else { return (nil, false) }
        let role = copyAXString(el, kAXRoleAttribute as CFString)
        if let role = role, AXRoleMapper.isTextInputRole(role) {
            return (role, false)
        }
        return (role, isEditableElement(el))
    }

    private func pidOf(_ el: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success else { return nil }
        return pid
    }

    private func copyAXElement(_ el: AXUIElement, _ attr: CFString) -> AXUIElement? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &val) == .success,
              let v = val, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(v, to: AXUIElement.self)
    }

    private func copyAXString(_ el: AXUIElement, _ attr: CFString) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &val) == .success else { return nil }
        return val as? String
    }

    private func boolAXAttribute(_ el: AXUIElement, _ attr: CFString) -> Bool {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &val) == .success, let v = val else { return false }
        if CFGetTypeID(v) == CFBooleanGetTypeID() {
            return CFBooleanGetValue(v as! CFBoolean)
        }
        return (v as? Bool) ?? false
    }

    private func isEditableElement(_ el: AXUIElement) -> Bool {
        boolAXAttribute(el, kAXIsEditableAttribute as CFString) || boolAXAttribute(el, "AXEditable" as CFString)
    }

    private func isTextInputLike(_ el: AXUIElement) -> Bool {
        if let role = copyAXString(el, kAXRoleAttribute as CFString), AXRoleMapper.isTextInputRole(role) {
            return true
        }
        return isEditableElement(el)
    }

    // MARK: Mouse and keyboard event helpers

    func smoothMove(to target: CGPoint) {
        let start = CGEvent(source: nil)?.location ?? target
        let steps = 4
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
            if let ev = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) {
                ev.flags = []
                ev.post(tap: .cghidEventTap)
            }
            usleep(5_000)
        }
    }

    func leftClickOnce(at target: CGPoint, clickState: Int64 = 1) {
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left) {
            down.setIntegerValueField(.mouseEventClickState, value: clickState)
            down.flags = []
            down.post(tap: .cghidEventTap)
        }
        usleep(15_000)
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left) {
            up.setIntegerValueField(.mouseEventClickState, value: clickState)
            up.flags = []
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
                    down.flags = []
                    down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
                    down.post(tap: .cghidEventTap)
                }
                usleep(5_000)
                if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) {
                    up.flags = []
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

        // URLs must be opened directly before AppMapping alias substring matching: URL substrings
        // like "mail"/"edge"/"calc"/"cmd" in domain or query would otherwise launch those apps.
        if name.hasPrefix("http://") || name.hasPrefix("https://") {
            if let url = AppMapping.webURL(from: name) {
                let encodedURL = url.absoluteString
                if NSWorkspace.shared.open(url) || runOpenTool(arguments: [encodedURL]) {
                    return "open:\(name)"
                }
            }
            return "open_url_failed:\(name)"
        }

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
