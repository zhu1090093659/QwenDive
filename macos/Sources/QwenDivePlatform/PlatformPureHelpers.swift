import Carbon.HIToolbox
import CoreGraphics
import Foundation

// MARK: - Keyboard mapping (pure, testable without posting events)

enum MacKeyMap {
    static let letterCodes: [String: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
    ]

    static let digitCodes: [String: CGKeyCode] = [
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
    ]

    static let specialCodes: [String: CGKeyCode] = [
        "enter": CGKeyCode(kVK_Return), "return": CGKeyCode(kVK_Return),
        "esc": CGKeyCode(kVK_Escape), "escape": CGKeyCode(kVK_Escape),
        "tab": CGKeyCode(kVK_Tab), "space": CGKeyCode(kVK_Space),
        "backspace": CGKeyCode(kVK_Delete), "delete": CGKeyCode(kVK_Delete),
        "forward_delete": CGKeyCode(kVK_ForwardDelete), "forwarddelete": CGKeyCode(kVK_ForwardDelete),
        "up": CGKeyCode(kVK_UpArrow), "arrowup": CGKeyCode(kVK_UpArrow),
        "down": CGKeyCode(kVK_DownArrow), "arrowdown": CGKeyCode(kVK_DownArrow),
        "left": CGKeyCode(kVK_LeftArrow), "arrowleft": CGKeyCode(kVK_LeftArrow),
        "right": CGKeyCode(kVK_RightArrow), "arrowright": CGKeyCode(kVK_RightArrow),
        "home": CGKeyCode(kVK_Home), "end": CGKeyCode(kVK_End),
        "pageup": CGKeyCode(kVK_PageUp), "pgup": CGKeyCode(kVK_PageUp),
        "pagedown": CGKeyCode(kVK_PageDown), "pgdn": CGKeyCode(kVK_PageDown),
        "capslock": CGKeyCode(kVK_CapsLock),
        "minus": CGKeyCode(kVK_ANSI_Minus), "-": CGKeyCode(kVK_ANSI_Minus),
        "equal": CGKeyCode(kVK_ANSI_Equal), "=": CGKeyCode(kVK_ANSI_Equal),
        "left_bracket": CGKeyCode(kVK_ANSI_LeftBracket), "right_bracket": CGKeyCode(kVK_ANSI_RightBracket),
        "semicolon": CGKeyCode(kVK_ANSI_Semicolon), "quote": CGKeyCode(kVK_ANSI_Quote),
        "comma": CGKeyCode(kVK_ANSI_Comma), "period": CGKeyCode(kVK_ANSI_Period),
        "slash": CGKeyCode(kVK_ANSI_Slash), "backslash": CGKeyCode(kVK_ANSI_Backslash),
        "grave": CGKeyCode(kVK_ANSI_Grave),
        "f1": CGKeyCode(kVK_F1), "f2": CGKeyCode(kVK_F2), "f3": CGKeyCode(kVK_F3), "f4": CGKeyCode(kVK_F4),
        "f5": CGKeyCode(kVK_F5), "f6": CGKeyCode(kVK_F6), "f7": CGKeyCode(kVK_F7), "f8": CGKeyCode(kVK_F8),
        "f9": CGKeyCode(kVK_F9), "f10": CGKeyCode(kVK_F10), "f11": CGKeyCode(kVK_F11), "f12": CGKeyCode(kVK_F12),
        "f13": CGKeyCode(kVK_F13), "f14": CGKeyCode(kVK_F14), "f15": CGKeyCode(kVK_F15), "f16": CGKeyCode(kVK_F16),
        "f17": CGKeyCode(kVK_F17), "f18": CGKeyCode(kVK_F18), "f19": CGKeyCode(kVK_F19), "f20": CGKeyCode(kVK_F20),
    ]

    static func modifierFlag(for raw: String) -> CGEventFlags? {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "cmd", "command", "win", "windows", "super", "meta": return .maskCommand
        case "option", "alt", "opt": return .maskAlternate
        case "ctrl", "control": return .maskControl
        case "shift": return .maskShift
        case "fn", "function": return .maskSecondaryFn
        default: return nil
        }
    }

    static func modifierKeyCode(for raw: String) -> CGKeyCode? {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "cmd", "command", "win", "windows", "super", "meta": return CGKeyCode(kVK_Command)
        case "option", "alt", "opt": return CGKeyCode(kVK_Option)
        case "ctrl", "control": return CGKeyCode(kVK_Control)
        case "shift": return CGKeyCode(kVK_Shift)
        case "fn", "function": return CGKeyCode(kVK_Function)
        default: return nil
        }
    }

    static func keyCode(for raw: String) -> CGKeyCode? {
        let key = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if let c = keyCode(for: key, allowModifier: true) { return c }
        return nil
    }

    private static func keyCode(for key: String, allowModifier: Bool) -> CGKeyCode? {
        if allowModifier, let mc = modifierKeyCode(for: key) { return mc }
        if let c = letterCodes[key] { return c }
        if let c = digitCodes[key] { return c }
        if let c = specialCodes[key] { return c }
        return nil
    }

    static func modifierFlags(for keys: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for k in keys {
            if let f = modifierFlag(for: k) { flags.insert(f) }
        }
        return flags
    }

    static func isModifierKeyCode(_ code: CGKeyCode) -> Bool {
        switch Int(code) {
        case Int(kVK_Command), Int(kVK_RightCommand), Int(kVK_Option), Int(kVK_RightOption),
             Int(kVK_Control), Int(kVK_RightControl), Int(kVK_Shift), Int(kVK_RightShift),
             Int(kVK_Function), Int(kVK_CapsLock):
            return true
        default:
            return false
        }
    }

    // Parses e.g. "option+d" or "cmd+shift+s" for hotkey monitors.
    static func parseHotkeySpec(_ spec: String) -> (flags: CGEventFlags, keyCode: CGKeyCode?, modifierKeyCodes: [CGKeyCode]) {
        let parts = spec.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        if parts.isEmpty {
            return ([.maskAlternate], keyCode(for: "d"), [CGKeyCode(kVK_Option)])
        }
        var flags: CGEventFlags = []
        var modCodes: [CGKeyCode] = []
        var mainKey: CGKeyCode?
        for p in parts {
            if let mf = modifierFlag(for: p), let mk = modifierKeyCode(for: p) {
                flags.insert(mf)
                if !modCodes.contains(mk) { modCodes.append(mk) }
            } else {
                mainKey = keyCode(for: p)
            }
        }
        if mainKey == nil, let last = parts.last, let mk = modifierKeyCode(for: last) {
            mainKey = mk
        }
        return (flags, mainKey, modCodes)
    }
}

// MARK: - Coordinate and scroll conversions

enum MacCoords {
    static func clamp01k(_ v: Int) -> Int { max(0, min(1000, v)) }

    static func pointFromNormalized(x: Int?, y: Int?, screenW: Int, screenH: Int) -> (Int, Int) {
        let xn = clamp01k(x ?? 500)
        let yn = clamp01k(y ?? 500)
        let w = max(1, screenW)
        let h = max(1, screenH)
        let px = Int(Double(xn) / 1000.0 * Double(w))
        let py = Int(Double(yn) / 1000.0 * Double(h))
        return (px, py)
    }

    static func isMainScreenVisible(pos: CGPoint, size: CGSize, screenW: Double, screenH: Double) -> Bool {
        guard size.width >= 8, size.height >= 8, screenW > 0, screenH > 0 else { return false }
        if pos.x < -20 || pos.y < -20 { return false }
        if pos.x + size.width > screenW + 20 || pos.y + size.height > screenH + 20 { return false }
        return true
    }

    static func normalizedCenter(pos: CGPoint, size: CGSize, screenW: Double, screenH: Double) -> (Int, Int) {
        let cx = pos.x + size.width / 2.0
        let cy = pos.y + size.height / 2.0
        let w = max(1, screenW)
        let h = max(1, screenH)
        let nx = max(0, min(1000, Int((cx / w) * 1000.0)))
        let ny = max(0, min(1000, Int((cy / h) * 1000.0)))
        return (nx, ny)
    }

    // macOS Quartz scroll wheel1: positive scrolls UP, negative scrolls DOWN (same sign as Windows MOUSEEVENTF_WHEEL data=dy).
    // With .line units, wheel1 = dy / 40 maps Windows -120 (one notch down, ~3 lines) to about -3 lines, and -400 to -10 lines down.
    static func scrollWheel1(forDY dy: Int) -> Int32 {
        let clamped = max(-1200, min(1200, dy))
        var v = Int32(clamped / 40)
        v = max(-20, min(20, v))
        if v == 0 && dy != 0 { return dy < 0 ? -1 : 1 }
        return v
    }
}

// MARK: - AX role mapping to the 10 UIA short types

enum AXRoleMapper {
    static func typeCode(forAXRole role: String) -> String {
        switch role {
        case "AXButton", "AXPushButton", "AXDisclosureTriangle": return "Btn"
        case "AXCheckBox", "AXToggle": return "Chk"
        case "AXComboBox", "AXPopUpButton": return "Combo"
        case "AXTextField", "AXTextArea", "AXSearchField": return "Input"
        case "AXLink": return "Link"
        case "AXRow", "AXCell", "AXListItem": return "Item"
        case "AXMenuItem", "AXMenuBarItem", "AXMenu": return "Menu"
        case "AXRadioButton": return "Radio"
        case "AXTabGroup", "AXTab": return "Tab"
        default: return "UI"
        }
    }

    static let containerRoles: Set<String> = [
        "AXGroup", "AXScrollArea", "AXWindow", "AXSheet", "AXDrawer", "AXSplitGroup",
        "AXLayoutArea", "AXLayoutItem", "AXList", "AXOutline", "AXTable", "AXColumn",
        "AXToolbar", "AXMenuBar", "AXApplication", "AXRadioGroup", "AXSplitPane",
        "AXBrowser", "AXRuler", "AXRulerMarker", "AXGrowArea", "AXHandle",
    ]

    static func isContainerRole(_ role: String) -> Bool {
        containerRoles.contains(role)
    }

    // Pure text and non-interactive chrome are skipped (Windows UIA only queries interactive types).
    static func shouldSkipAlways(role: String) -> Bool {
        role == "AXStaticText" || role == "AXScrollBar" || role == "AXValueIndicator"
    }

    static func isOtherInteractiveRole(_ role: String) -> Bool {
        ["AXSlider", "AXStepper", "AXIncrementor", "AXColorWell", "AXProgressIndicator", "AXDateTimeArea"].contains(role)
    }

    static func isTextInputRole(_ role: String) -> Bool {
        ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role)
    }
}

// MARK: - Unicode text batching (pure, Character-boundary safe)

enum MacTextBatcher {
    // Splits on Character boundaries into batches of at most maxCharacters Characters and
    // at most maxUTF16Units UTF-16 units per CGEvent (CGEventKeyboardSetUnicodeString cap is 20 units).
    static func batches(for text: String, maxCharacters: Int = 16, maxUTF16Units: Int = 20) -> [String] {
        guard !text.isEmpty else { return [] }
        let maxChars = max(1, maxCharacters)
        let maxUnits = max(1, maxUTF16Units)
        var result: [String] = []
        var current = ""
        var currentChars = 0
        var currentUnits = 0
        for ch in text {
            let chStr = String(ch)
            let chUnits = chStr.utf16.count
            if !current.isEmpty && (currentChars + 1 > maxChars || currentUnits + chUnits > maxUnits) {
                result.append(current)
                current = ""
                currentChars = 0
                currentUnits = 0
            }
            current.append(ch)
            currentChars += 1
            currentUnits += chUnits
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }
}

// MARK: - App alias mapping and web search URL building

enum AppMapping {
    struct AppCandidate {
        let names: [String]
        let bundleIds: [String]
    }

    // Canonical Mac app mappings for Chinese / Windows-centric spoken names.
    private static let aliases: [String: AppCandidate] = [
        "记事本": AppCandidate(names: ["TextEdit"], bundleIds: ["com.apple.TextEdit"]),
        "文本编辑": AppCandidate(names: ["TextEdit"], bundleIds: ["com.apple.TextEdit"]),
        "textedit": AppCandidate(names: ["TextEdit"], bundleIds: ["com.apple.TextEdit"]),
        "notepad": AppCandidate(names: ["TextEdit"], bundleIds: ["com.apple.TextEdit"]),
        "资源管理器": AppCandidate(names: ["Finder"], bundleIds: ["com.apple.finder"]),
        "文件管理器": AppCandidate(names: ["Finder"], bundleIds: ["com.apple.finder"]),
        "我的电脑": AppCandidate(names: ["Finder"], bundleIds: ["com.apple.finder"]),
        "访达": AppCandidate(names: ["Finder"], bundleIds: ["com.apple.finder"]),
        "finder": AppCandidate(names: ["Finder"], bundleIds: ["com.apple.finder"]),
        "explorer": AppCandidate(names: ["Finder"], bundleIds: ["com.apple.finder"]),
        "终端": AppCandidate(names: ["Terminal"], bundleIds: ["com.apple.Terminal"]),
        "terminal": AppCandidate(names: ["Terminal"], bundleIds: ["com.apple.Terminal"]),
        "命令提示符": AppCandidate(names: ["Terminal"], bundleIds: ["com.apple.Terminal"]),
        "powershell": AppCandidate(names: ["Terminal"], bundleIds: ["com.apple.Terminal"]),
        "cmd": AppCandidate(names: ["Terminal"], bundleIds: ["com.apple.Terminal"]),
        "设置": AppCandidate(names: ["System Settings", "System Preferences"], bundleIds: ["com.apple.systempreferences"]),
        "系统设置": AppCandidate(names: ["System Settings", "System Preferences"], bundleIds: ["com.apple.systempreferences"]),
        "settings": AppCandidate(names: ["System Settings", "System Preferences"], bundleIds: ["com.apple.systempreferences"]),
        "system settings": AppCandidate(names: ["System Settings", "System Preferences"], bundleIds: ["com.apple.systempreferences"]),
        "计算器": AppCandidate(names: ["Calculator"], bundleIds: ["com.apple.calculator"]),
        "calculator": AppCandidate(names: ["Calculator"], bundleIds: ["com.apple.calculator"]),
        "calc": AppCandidate(names: ["Calculator"], bundleIds: ["com.apple.calculator"]),
        "备忘录": AppCandidate(names: ["Notes"], bundleIds: ["com.apple.Notes"]),
        "notes": AppCandidate(names: ["Notes"], bundleIds: ["com.apple.Notes"]),
        "浏览器": AppCandidate(names: ["Safari"], bundleIds: ["com.apple.Safari"]),
        "safari": AppCandidate(names: ["Safari"], bundleIds: ["com.apple.Safari"]),
        "edge": AppCandidate(names: ["Microsoft Edge", "Safari"], bundleIds: ["com.microsoft.edgemac"]),
        "chrome": AppCandidate(names: ["Google Chrome"], bundleIds: ["com.google.Chrome"]),
        "google chrome": AppCandidate(names: ["Google Chrome"], bundleIds: ["com.google.Chrome"]),
        "谷歌浏览器": AppCandidate(names: ["Google Chrome"], bundleIds: ["com.google.Chrome"]),
        "预览": AppCandidate(names: ["Preview"], bundleIds: ["com.apple.Preview"]),
        "preview": AppCandidate(names: ["Preview"], bundleIds: ["com.apple.Preview"]),
        "画图": AppCandidate(names: ["Preview"], bundleIds: ["com.apple.Preview"]),
        "paint": AppCandidate(names: ["Preview"], bundleIds: ["com.apple.Preview"]),
        "邮件": AppCandidate(names: ["Mail"], bundleIds: ["com.apple.mail"]),
        "mail": AppCandidate(names: ["Mail"], bundleIds: ["com.apple.mail"]),
        "日历": AppCandidate(names: ["Calendar"], bundleIds: ["com.apple.iCal"]),
        "calendar": AppCandidate(names: ["Calendar"], bundleIds: ["com.apple.iCal"]),
        "照片": AppCandidate(names: ["Photos"], bundleIds: ["com.apple.Photos"]),
        "photos": AppCandidate(names: ["Photos"], bundleIds: ["com.apple.Photos"]),
        "音乐": AppCandidate(names: ["Music"], bundleIds: ["com.apple.Music"]),
        "music": AppCandidate(names: ["Music"], bundleIds: ["com.apple.Music"]),
        "钥匙串": AppCandidate(names: ["Keychain Access"], bundleIds: ["com.apple.keychainaccess"]),
        "keychain": AppCandidate(names: ["Keychain Access"], bundleIds: ["com.apple.keychainaccess"]),
        "任务管理器": AppCandidate(names: ["Activity Monitor"], bundleIds: ["com.apple.ActivityMonitor"]),
        "活动监视器": AppCandidate(names: ["Activity Monitor"], bundleIds: ["com.apple.ActivityMonitor"]),
        "taskmgr": AppCandidate(names: ["Activity Monitor"], bundleIds: ["com.apple.ActivityMonitor"]),
        "微信": AppCandidate(names: ["WeChat"], bundleIds: ["com.tencent.xinWeChat"]),
        "wechat": AppCandidate(names: ["WeChat"], bundleIds: ["com.tencent.xinWeChat"]),
        "飞书": AppCandidate(names: ["Lark", "Feishu"], bundleIds: []),
        "lark": AppCandidate(names: ["Lark", "Feishu"], bundleIds: []),
    ]

    static func candidates(for rawName: String) -> AppCandidate {
        var trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".app") {
            trimmed = String(trimmed.dropLast(4))
        }
        let key = trimmed.lowercased()
        var names: [String] = []
        var bundles: [String] = []
        if let hit = aliases[key] {
            names.append(contentsOf: hit.names)
            bundles.append(contentsOf: hit.bundleIds)
        } else {
            // Substring fallback for longer Chinese / English aliases (avoid 1-char false hits).
            for (aliasKey, candidate) in aliases where aliasKey.count >= 2 {
                if key.contains(aliasKey) {
                    names.append(contentsOf: candidate.names)
                    bundles.append(contentsOf: candidate.bundleIds)
                }
            }
        }
        if !trimmed.isEmpty { names.append(trimmed) }
        // Preserve order, drop duplicates case-insensitively.
        var seen = Set<String>()
        let uniqNames = names.filter { seen.insert($0.lowercased()).inserted }
        var seenB = Set<String>()
        let uniqB = bundles.filter { seenB.insert($0.lowercased()).inserted }
        return AppCandidate(names: uniqNames, bundleIds: uniqB)
    }

    static func webSearchURL(engine: String, query: String) -> URL? {
        let e = engine.lowercased()
        let base: String
        let param: String
        if e.contains("bili") || engine.contains("b站") || engine.contains("B站") || engine.contains("哔哩") {
            base = "https://search.bilibili.com/all"
            param = "keyword"
        } else if e.contains("google") || engine.contains("谷歌") {
            base = "https://www.google.com/search"
            param = "q"
        } else {
            base = "https://www.baidu.com/s"
            param = "wd"
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?/#")
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "\(base)?\(param)=\(encoded)")
    }

    // Preserves URL structure delimiters (: / ? & = % # + etc.) while percent-encoding Chinese, spaces, and unsafe chars.
    static func percentEncodedURLString(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: ":/?&=%+#@,;!$*'()-._~")
        return trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? trimmed
    }

    static func webURL(from raw: String) -> URL? {
        let encoded = percentEncodedURLString(from: raw)
        if let url = URL(string: encoded), url.scheme != nil, url.host != nil {
            return url
        }
        return URL(string: raw)
    }
}
