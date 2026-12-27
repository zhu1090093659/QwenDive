import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import QwenDiveCore

enum TypeStep: Equatable { case click(x: Int, y: Int), verifyFocus, cmdA, backspace, unicode(String), enter, sleepMs(Int) }
enum TypePlanResult: Equatable { case success([TypeStep]), failure(String) }

/// Focus-guarded pure typing planner: every destructive step is preceded by .verifyFocus.
enum TypeInputPlanner {
    static func isTextInputFocus(role: String?, isEditable: Bool) -> Bool { isEditable || (role.map(AXRoleMapper.isTextInputRole) ?? false) }
    static func clickTarget(x: Int?, y: Int?, clickFirst: Bool, screenW: Int, screenH: Int) -> (x: Int, y: Int)? {
        guard clickFirst, let x, let y else { return nil }
        let (px, py) = MacCoords.safeClickPoint(x: x, y: y, screenW: screenW, screenH: screenH)
        return (px, py)
    }
    static func focusNotInputMessage(role: String?) -> String { "focus_not_input: 未聚焦到文本输入框（当前焦点 role=\(role ?? "nil")），已拒绝清空与输入" }

    static func makePlan(text: String, x: Int?, y: Int?, clickFirst: Bool = true, clear: Bool = false, pressEnter: Bool = false, screenW: Int, screenH: Int, checkFocus: () -> (role: String?, isEditable: Bool)) -> TypePlanResult {
        var steps: [TypeStep] = []
        if let t = clickTarget(x: x, y: y, clickFirst: clickFirst, screenW: screenW, screenH: screenH) { steps += [.click(x: t.x, y: t.y), .sleepMs(120)] }
        steps.append(.verifyFocus)
        let focus = checkFocus()
        guard isTextInputFocus(role: focus.role, isEditable: focus.isEditable) else { return .failure(focusNotInputMessage(role: focus.role)) }
        if clear { steps += [.cmdA, .sleepMs(40), .verifyFocus, .backspace, .sleepMs(40), .verifyFocus] }
        steps += [.unicode(text), .sleepMs(60)]
        if pressEnter { steps += [.verifyFocus, .enter] }
        return .success(steps)
    }
}

final class PhysicalActionPerformer {
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private static let axPressRoles: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXCheckBox", "AXRadioButton"]
    private static let mediaKeyMap: [String: Int] = ["play_pause": 16, "playpause": 16, "play": 16, "pause": 16, "media_play": 16, "next": 17, "next_track": 17, "media_next": 17, "previous": 18, "prev": 18, "previous_track": 18, "media_previous": 18]

    static func mainScreenSize() -> (Int, Int) { WindowContextCollector.mainScreenPointSize() }
    static func isAXPressAllowedRole(_ role: String?) -> Bool { role.map { axPressRoles.contains($0) } ?? false }
    func isCursorInFailsafeCorner() -> Bool { (CGEvent(source: nil)?.location).map { $0.x <= 4 && $0.y <= 4 } ?? false }
    private func makeError(_ msg: String, domain: String = "QwenDivePlatform") -> NSError { NSError(domain: domain, code: 1001, userInfo: [NSLocalizedDescriptionKey: msg]) }

    func execute(_ action: ExecAction, abortFlag: () -> Bool) throws -> String {
        if abortFlag() { throw makeError("已中断") }
        let (sw, sh) = Self.mainScreenSize()
        switch action.act {
        case "focus_window":
            let t = action.app ?? action.title ?? action.label ?? "", r = focusWindow(named: t); Thread.sleep(forTimeInterval: 0.18)
            if r.hasPrefix("NOT_FOUND") { throw makeError("focus_not_found: 未找到正在运行的窗口 \(t)") }
            return "focus:\(r)"
        case "open_app":
            let t = action.app ?? action.title ?? action.label ?? "", d = openOrFocusApp(t); Thread.sleep(forTimeInterval: 0.18)
            if d.contains("NOT_FOUND") || d.hasPrefix("open_url_failed:") { throw makeError("open_app_failed: \(d)") }
            return d
        case "wait":
            let ms = max(40, min(1200, action.ms ?? 400)); try sleepInterruptible(ms: ms, abortFlag: abortFlag); return "wait:\(ms)ms"
        case "click":
            let (px, py) = MacCoords.safeClickPoint(x: action.x, y: action.y, screenW: sw, screenH: sh), pt = CGPoint(x: px, y: py)
            if tryAXPress(at: pt) { usleep(60_000); return "ax_press(\(px),\(py))" }
            smoothMove(to: pt); leftClickOnce(at: pt); usleep(50_000); return "click(\(px),\(py))"
        case "double_click":
            let (px, py) = MacCoords.safeClickPoint(x: action.x, y: action.y, screenW: sw, screenH: sh), pt = CGPoint(x: px, y: py)
            smoothMove(to: pt); leftClickOnce(at: pt, clickState: 1); usleep(30_000); leftClickOnce(at: pt, clickState: 2); usleep(60_000); return "dblclick(\(px),\(py))"
        case "right_click":
            let (px, py) = MacCoords.safeClickPoint(x: action.x, y: action.y, screenW: sw, screenH: sh), pt = CGPoint(x: px, y: py)
            smoothMove(to: pt); postMouse(.rightMouseDown, .right, at: pt); usleep(15_000); postMouse(.rightMouseUp, .right, at: pt); usleep(60_000); return "rclick(\(px),\(py))"
        case "type": return try executeType(action, screenW: sw, screenH: sh, abortFlag: abortFlag)
        case "hotkey": let ks = action.keys ?? []; postHotkey(keys: ks); usleep(60_000); return "hotkey:\(ks.joined(separator: "+"))"
        case "scroll": let dy = action.dy ?? -400; postScroll(dy: dy); usleep(60_000); return "scroll:\(dy)"
        default: throw makeError("不支持的动作: \(action.act)")
        }
    }

    private func axHitAt(_ point: CGPoint) -> (AXUIElement, pid_t)? {
        guard AXIsProcessTrusted(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let sys = AXUIElementCreateSystemWide(); AXUIElementSetMessagingTimeout(sys, 0.08)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float32(point.x), Float32(point.y), &hit) == .success, let start = hit else { return nil }
        return (start, pid)
    }

    func tryAXPress(at point: CGPoint) -> Bool {
        guard let (start, pid) = axHitAt(point) else { return false }
        var chain: [AXUIElement] = [], cur: AXUIElement? = start
        for _ in 0...3 {
            guard let el = cur else { break }
            AXUIElementSetMessagingTimeout(el, 0.08); guard pidOf(el) == pid else { return false }
            chain.append(el); cur = WindowContextCollector.axElement(el, kAXParentAttribute)
        }
        if chain.contains(where: { WindowContextCollector.axString($0, kAXRoleAttribute).map(AXRoleMapper.isTextInputRole) ?? false }) { return false }
        for el in chain where Self.isAXPressAllowedRole(WindowContextCollector.axString(el, kAXRoleAttribute)) {
            var names: CFArray?
            if AXUIElementCopyActionNames(el, &names) == .success, (names as? [String])?.contains("AXPress") == true {
                return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
            }
            return false
        }
        return false
    }

    @discardableResult func tryAXFocusInput(at point: CGPoint) -> Bool {
        guard let (start, pid) = axHitAt(point) else { return false }
        var cur: AXUIElement? = start, focused = false
        for _ in 0..<8 {
            guard let el = cur else { break }
            AXUIElementSetMessagingTimeout(el, 0.08); guard pidOf(el) == pid else { break }
            if isTextInputLike(el), AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success { focused = true }
            cur = WindowContextCollector.axElement(el, kAXParentAttribute)
        }
        return focused
    }

    private func executeType(_ action: ExecAction, screenW: Int, screenH: Int, abortFlag: () -> Bool) throws -> String {
        let text = action.text ?? "", clickFirst = action.clickFirst ?? true
        let clickPt = TypeInputPlanner.clickTarget(x: action.x, y: action.y, clickFirst: clickFirst, screenW: screenW, screenH: screenH)
        if let pt = clickPt {
            if abortFlag() { throw makeError("已中断") }
            let target = CGPoint(x: pt.x, y: pt.y); _ = tryAXFocusInput(at: target)
            if abortFlag() { throw makeError("已中断") }
            smoothMove(to: target); leftClickOnce(at: target); usleep(120_000)
        }
        if abortFlag() { throw makeError("已中断") }
        let plan = TypeInputPlanner.makePlan(text: text, x: action.x, y: action.y, clickFirst: clickFirst, clear: action.clear == true, pressEnter: action.pressEnter == true, screenW: screenW, screenH: screenH, checkFocus: { self.pollTextInputFocus(maxAttempts: 5, intervalUs: 50_000) })
        guard case .success(let steps) = plan else {
            if case .failure(let msg) = plan { throw makeError(msg, domain: "QwenDiveInput") }
            throw makeError("type_plan_failed", domain: "QwenDiveInput")
        }
        for step in steps.dropFirst((clickPt != nil ? 2 : 0) + 1) {
            if abortFlag() { throw makeError("已中断") }
            switch step {
            case .click: continue
            case .sleepMs(let ms): try sleepInterruptible(ms: ms, abortFlag: abortFlag)
            case .verifyFocus: try requireTextInputFocusNow()
            case .cmdA: try requireTextInputFocusNow(); postHotkey(keys: ["cmd", "a"])
            case .backspace: try requireTextInputFocusNow(); postHotkey(keys: ["backspace"])
            case .unicode(let s): try requireTextInputFocusNow(); postUnicodeText(s)
            case .enter: try requireTextInputFocusNow(); postHotkey(keys: ["return"]); usleep(120_000)
            }
        }
        return clickPt.map { "type@\($0.x),\($0.y):\(String(text.prefix(20)))" } ?? "type:focus-ok:\(String(text.prefix(20)))"
    }

    private func requireTextInputFocusNow() throws {
        let f = readFrontmostFocusedState()
        guard TypeInputPlanner.isTextInputFocus(role: f.role, isEditable: f.isEditable) else { throw makeError(TypeInputPlanner.focusNotInputMessage(role: f.role), domain: "QwenDiveInput") }
    }

    private func sleepInterruptible(ms: Int, abortFlag: () -> Bool) throws {
        var rem = max(0, ms) * 1000
        while rem > 0 { if abortFlag() { throw makeError("已中断") }; let s = min(rem, 20_000); usleep(UInt32(s)); rem -= s }
    }

    private func pollTextInputFocus(maxAttempts: Int, intervalUs: useconds_t) -> (role: String?, isEditable: Bool) {
        var last: (String?, Bool) = (nil, false)
        for i in 0..<max(1, maxAttempts) {
            last = readFrontmostFocusedState()
            if TypeInputPlanner.isTextInputFocus(role: last.0, isEditable: last.1) { return last }
            if i < maxAttempts - 1 { usleep(intervalUs) }
        }
        return last
    }

    private func readFrontmostFocusedState() -> (role: String?, isEditable: Bool) {
        guard AXIsProcessTrusted(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return (nil, false) }
        let axApp = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(axApp, 0.08)
        guard let el = WindowContextCollector.axElement(axApp, kAXFocusedUIElementAttribute) else { return (nil, false) }
        AXUIElementSetMessagingTimeout(el, 0.08); guard pidOf(el) == pid else { return (nil, false) }
        let role = WindowContextCollector.axString(el, kAXRoleAttribute)
        return (role, (role.map(AXRoleMapper.isTextInputRole) == true) ? false : isEditableElement(el))
    }

    private func pidOf(_ el: AXUIElement) -> pid_t? { var p: pid_t = 0; return AXUIElementGetPid(el, &p) == .success ? p : nil }
    private func boolAX(_ el: AXUIElement, _ attr: String) -> Bool {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v else { return false }
        return CFGetTypeID(v) == CFBooleanGetTypeID() ? CFBooleanGetValue(unsafeBitCast(v, to: CFBoolean.self)) : ((v as? Bool) ?? false)
    }
    private func isEditableElement(_ el: AXUIElement) -> Bool { boolAX(el, kAXIsEditableAttribute) || boolAX(el, "AXEditable") }
    private func isTextInputLike(_ el: AXUIElement) -> Bool { (WindowContextCollector.axString(el, kAXRoleAttribute).map(AXRoleMapper.isTextInputRole) ?? false) || isEditableElement(el) }

    private func postMouse(_ type: CGEventType, _ btn: CGMouseButton, at pt: CGPoint, clickState: Int64? = nil) {
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) else { return }
        if let cs = clickState { ev.setIntegerValueField(.mouseEventClickState, value: cs) }
        ev.flags = []; ev.post(tap: .cghidEventTap)
    }
    func smoothMove(to target: CGPoint) {
        let start = CGEvent(source: nil)?.location ?? target
        for i in 1...4 { let t = CGFloat(i) / 4; postMouse(.mouseMoved, .left, at: CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)); usleep(5_000) }
    }
    func leftClickOnce(at target: CGPoint, clickState: Int64 = 1) { postMouse(.leftMouseDown, .left, at: target, clickState: clickState); usleep(15_000); postMouse(.leftMouseUp, .left, at: target, clickState: clickState) }
    private func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: down) else { return }
        ev.flags = flags; ev.post(tap: .cghidEventTap)
    }

    func postHotkey(keys: [String]) {
        guard !keys.isEmpty else { return }
        var mods: [(CGKeyCode, CGEventFlags)] = [], normals: [CGKeyCode] = []
        for k in keys {
            if let mf = MacKeyMap.modifierFlag(for: k), let mk = MacKeyMap.modifierKeyCode(for: k) { if !mods.contains(where: { $0.0 == mk }) { mods.append((mk, mf)) } }
            else if let vk = MacKeyMap.keyCode(for: k), !MacKeyMap.isModifierKeyCode(vk), !normals.contains(vk) { normals.append(vk) }
        }
        var cur: CGEventFlags = []
        for (mk, mf) in mods { cur.insert(mf); postKey(mk, down: true, flags: cur); usleep(8_000) }
        let combo = MacKeyMap.modifierFlags(for: keys)
        for vk in normals { postKey(vk, down: true, flags: combo); usleep(8_000); postKey(vk, down: false, flags: combo); usleep(8_000) }
        for (mk, mf) in mods.reversed() { cur.remove(mf); postKey(mk, down: false, flags: cur); usleep(8_000) }
        usleep(20_000)
    }

    func postUnicodeText(_ text: String) {
        guard !text.isEmpty else { return }
        for chunk in MacTextBatcher.batches(for: text, maxCharacters: 16, maxUTF16Units: 20) {
            let units = Array(chunk.utf16); guard !units.isEmpty else { continue }
            units.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                if let d = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true) { d.flags = []; d.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base); d.post(tap: .cghidEventTap) }
                usleep(5_000); postKey(0, down: false, flags: [])
            }
            usleep(15_000)
        }
    }

    func postScroll(dy: Int) { CGEvent(scrollWheelEvent2Source: eventSource, units: .line, wheelCount: 1, wheel1: MacCoords.scrollWheel1(forDY: dy), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap) }

    func focusWindow(named target: String) -> String {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return "NOT_FOUND:" }
        let needle = trimmed.lowercased(), cand = AppMapping.candidates(for: trimmed)
        let namesL = cand.names.map { $0.lowercased() }, bidsL = Set(cand.bundleIds.map { $0.lowercased() })
        let match = NSWorkspace.shared.runningApplications.filter { a in
            let loc = (a.localizedName ?? "").lowercased(), bid = (a.bundleIdentifier ?? "").lowercased()
            return loc == needle || bid == needle || (!loc.isEmpty && loc.contains(needle)) || namesL.contains { !$0.isEmpty && (loc == $0 || loc.contains($0)) } || bidsL.contains(bid)
        }.sorted { a, b in
            let ae = (a.localizedName ?? "").lowercased() == needle, be = (b.localizedName ?? "").lowercased() == needle
            return ae != be ? ae : (a.activationPolicy == .regular && b.activationPolicy != .regular)
        }.first
        guard let app = match else { return "NOT_FOUND:\(trimmed)" }
        _ = app.activate(options: [.activateAllWindows])
        if AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(app.processIdentifier); AXUIElementSetMessagingTimeout(axApp, 0.15)
            AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            if let win = WindowContextCollector.axArray(axApp, kAXWindowsAttribute).first { AXUIElementPerformAction(win, kAXRaiseAction as CFString) }
        }
        return app.localizedName ?? trimmed
    }

    func openOrFocusApp(_ rawName: String) -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines); guard !name.isEmpty else { return "open:NOT_FOUND:" }
        if name.hasPrefix("http://") || name.hasPrefix("https://") {
            return (AppMapping.webURL(from: name).map { NSWorkspace.shared.open($0) || runProcess(path: "/usr/bin/open", arguments: [$0.absoluteString]) == 0 } == true) ? "open:\(name)" : "open_url_failed:\(name)"
        }
        let cand = AppMapping.candidates(for: name)
        for bid in cand.bundleIds where NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) != nil && runProcess(path: "/usr/bin/open", arguments: ["-b", bid]) == 0 { return "open:\(name)" }
        var tried = Set<String>()
        for a in cand.names where tried.insert(a.lowercased()).inserted && runProcess(path: "/usr/bin/open", arguments: ["-a", a]) == 0 { return "open:\(name)" }
        if name.hasPrefix("/") || name.hasPrefix("~/") || name.lowercased().hasSuffix(".app") {
            let p = NSString(string: name).expandingTildeInPath
            if FileManager.default.fileExists(atPath: p), runProcess(path: "/usr/bin/open", arguments: [p]) == 0 { return "open:\(name)" }
        }
        let f = focusWindow(named: name)
        return f.hasPrefix("NOT_FOUND:") ? "open:NOT_FOUND:\(name)" : "focus_existing:\(f)"
    }

    func postMediaKey(_ key: String) {
        guard let keyType = Self.mediaKeyMap[key.lowercased()] else { return }
        for bits: UInt in [0xA00, 0xB00] {
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: .init(rawValue: bits), timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, subtype: 8, data1: (keyType << 16) | Int(bits), data2: -1)?.cgEvent?.post(tap: .cghidEventTap)
            usleep(10_000)
        }
    }

    @discardableResult func runProcess(path: String, arguments: [String]) -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }
}
