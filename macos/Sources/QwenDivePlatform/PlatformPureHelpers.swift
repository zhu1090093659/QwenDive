import Carbon.HIToolbox
import CoreGraphics
import Foundation

enum MacKeyMap {
    static let letterCodes: [String: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C), "d": CGKeyCode(kVK_ANSI_D),
        "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F), "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H),
        "i": CGKeyCode(kVK_ANSI_I), "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O), "p": CGKeyCode(kVK_ANSI_P),
        "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R), "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T),
        "u": CGKeyCode(kVK_ANSI_U), "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
    ]
    static let digitCodes: [String: CGKeyCode] = [
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2), "3": CGKeyCode(kVK_ANSI_3),
        "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5), "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7),
        "8": CGKeyCode(kVK_ANSI_8), "9": CGKeyCode(kVK_ANSI_9),
    ]
    static let specialCodes: [String: CGKeyCode] = [
        "enter": CGKeyCode(kVK_Return), "return": CGKeyCode(kVK_Return), "esc": CGKeyCode(kVK_Escape), "escape": CGKeyCode(kVK_Escape),
        "tab": CGKeyCode(kVK_Tab), "space": CGKeyCode(kVK_Space), "backspace": CGKeyCode(kVK_Delete), "delete": CGKeyCode(kVK_Delete),
        "forward_delete": CGKeyCode(kVK_ForwardDelete), "forwarddelete": CGKeyCode(kVK_ForwardDelete),
        "up": CGKeyCode(kVK_UpArrow), "arrowup": CGKeyCode(kVK_UpArrow), "down": CGKeyCode(kVK_DownArrow), "arrowdown": CGKeyCode(kVK_DownArrow),
        "left": CGKeyCode(kVK_LeftArrow), "arrowleft": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow), "arrowright": CGKeyCode(kVK_RightArrow),
        "home": CGKeyCode(kVK_Home), "end": CGKeyCode(kVK_End), "pageup": CGKeyCode(kVK_PageUp), "pgup": CGKeyCode(kVK_PageUp),
        "pagedown": CGKeyCode(kVK_PageDown), "pgdn": CGKeyCode(kVK_PageDown), "capslock": CGKeyCode(kVK_CapsLock),
        "minus": CGKeyCode(kVK_ANSI_Minus), "-": CGKeyCode(kVK_ANSI_Minus), "equal": CGKeyCode(kVK_ANSI_Equal), "=": CGKeyCode(kVK_ANSI_Equal),
        "left_bracket": CGKeyCode(kVK_ANSI_LeftBracket), "right_bracket": CGKeyCode(kVK_ANSI_RightBracket),
        "semicolon": CGKeyCode(kVK_ANSI_Semicolon), "quote": CGKeyCode(kVK_ANSI_Quote), "comma": CGKeyCode(kVK_ANSI_Comma),
        "period": CGKeyCode(kVK_ANSI_Period), "slash": CGKeyCode(kVK_ANSI_Slash), "backslash": CGKeyCode(kVK_ANSI_Backslash), "grave": CGKeyCode(kVK_ANSI_Grave),
        "f1": CGKeyCode(kVK_F1), "f2": CGKeyCode(kVK_F2), "f3": CGKeyCode(kVK_F3), "f4": CGKeyCode(kVK_F4), "f5": CGKeyCode(kVK_F5),
        "f6": CGKeyCode(kVK_F6), "f7": CGKeyCode(kVK_F7), "f8": CGKeyCode(kVK_F8), "f9": CGKeyCode(kVK_F9), "f10": CGKeyCode(kVK_F10),
        "f11": CGKeyCode(kVK_F11), "f12": CGKeyCode(kVK_F12), "f13": CGKeyCode(kVK_F13), "f14": CGKeyCode(kVK_F14), "f15": CGKeyCode(kVK_F15),
        "f16": CGKeyCode(kVK_F16), "f17": CGKeyCode(kVK_F17), "f18": CGKeyCode(kVK_F18), "f19": CGKeyCode(kVK_F19), "f20": CGKeyCode(kVK_F20),
    ]
    private static let modTable: [String: (CGEventFlags, CGKeyCode)] = [
        "cmd": (.maskCommand, CGKeyCode(kVK_Command)), "command": (.maskCommand, CGKeyCode(kVK_Command)),
        "win": (.maskCommand, CGKeyCode(kVK_Command)), "windows": (.maskCommand, CGKeyCode(kVK_Command)),
        "super": (.maskCommand, CGKeyCode(kVK_Command)), "meta": (.maskCommand, CGKeyCode(kVK_Command)),
        "option": (.maskAlternate, CGKeyCode(kVK_Option)), "alt": (.maskAlternate, CGKeyCode(kVK_Option)), "opt": (.maskAlternate, CGKeyCode(kVK_Option)),
        "ctrl": (.maskControl, CGKeyCode(kVK_Control)), "control": (.maskControl, CGKeyCode(kVK_Control)),
        "shift": (.maskShift, CGKeyCode(kVK_Shift)), "fn": (.maskSecondaryFn, CGKeyCode(kVK_Function)), "function": (.maskSecondaryFn, CGKeyCode(kVK_Function)),
    ]
    private static let modCodeSet: Set<Int> = [
        Int(kVK_Command), Int(kVK_RightCommand), Int(kVK_Option), Int(kVK_RightOption),
        Int(kVK_Control), Int(kVK_RightControl), Int(kVK_Shift), Int(kVK_RightShift), Int(kVK_Function), Int(kVK_CapsLock),
    ]

    static func modifierFlag(for raw: String) -> CGEventFlags? { modTable[raw.trimmingCharacters(in: .whitespaces).lowercased()]?.0 }
    static func modifierKeyCode(for raw: String) -> CGKeyCode? { modTable[raw.trimmingCharacters(in: .whitespaces).lowercased()]?.1 }
    static func isModifierKeyCode(_ code: CGKeyCode) -> Bool { modCodeSet.contains(Int(code)) }

    static func keyCode(for raw: String) -> CGKeyCode? {
        let k = raw.trimmingCharacters(in: .whitespaces).lowercased()
        return modTable[k]?.1 ?? letterCodes[k] ?? digitCodes[k] ?? specialCodes[k]
    }

    static func modifierFlags(for keys: [String]) -> CGEventFlags {
        keys.reduce(into: CGEventFlags()) { if let f = modifierFlag(for: $1) { $0.insert(f) } }
    }

    static func parseHotkeySpec(_ spec: String) -> (flags: CGEventFlags, keyCode: CGKeyCode?, modifierKeyCodes: [CGKeyCode]) {
        let parts = spec.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return ([.maskAlternate], keyCode(for: "d"), [CGKeyCode(kVK_Option)]) }
        var flags: CGEventFlags = [], modCodes: [CGKeyCode] = [], mainKey: CGKeyCode?
        for p in parts {
            if let (mf, mk) = modTable[p] {
                flags.insert(mf)
                if !modCodes.contains(mk) { modCodes.append(mk) }
            } else { mainKey = keyCode(for: p) }
        }
        if mainKey == nil, let last = parts.last, let mk = modifierKeyCode(for: last) { mainKey = mk }
        return (flags, mainKey, modCodes)
    }
}

enum MacCoords {
    static func clamp01k(_ v: Int) -> Int { max(0, min(1000, v)) }

    static func pointFromNormalized(x: Int?, y: Int?, screenW: Int, screenH: Int) -> (Int, Int) {
        let w = max(1, screenW), h = max(1, screenH)
        return (Int(Double(clamp01k(x ?? 500)) / 1000.0 * Double(w)), Int(Double(clamp01k(y ?? 500)) / 1000.0 * Double(h)))
    }

    /// Screen-bounded physical click target strictly inside [0, screenW-1] x [0, screenH-1] so x=1000 never leaks onto a secondary display.
    static func safeClickPoint(x: Int?, y: Int?, screenW: Int, screenH: Int) -> (Int, Int) {
        let w = max(1, screenW), h = max(1, screenH)
        let (px, py) = pointFromNormalized(x: x, y: y, screenW: w, screenH: h)
        return (min(w - 1, max(0, px)), min(h - 1, max(0, py)))
    }

    static func isMainScreenVisible(pos: CGPoint, size: CGSize, screenW: Double, screenH: Double) -> Bool {
        size.width >= 8 && size.height >= 8 && screenW > 0 && screenH > 0
            && pos.x >= -20 && pos.y >= -20 && pos.x + size.width <= screenW + 20 && pos.y + size.height <= screenH + 20
    }

    static func normalizedCenter(pos: CGPoint, size: CGSize, screenW: Double, screenH: Double) -> (Int, Int) {
        let w = max(1.0, screenW), h = max(1.0, screenH)
        return (
            clamp01k(Int(((pos.x + size.width * 0.5) / w) * 1000.0)),
            clamp01k(Int(((pos.y + size.height * 0.5) / h) * 1000.0))
        )
    }

    static func scrollWheel1(forDY dy: Int) -> Int32 {
        let v = max(-20, min(20, Int32(max(-1200, min(1200, dy)) / 40)))
        return (v == 0 && dy != 0) ? (dy < 0 ? -1 : 1) : v
    }
}

enum AXRoleMapper {
    static let containerRoles: Set<String> = [
        "AXGroup", "AXScrollArea", "AXWindow", "AXSheet", "AXDrawer", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem",
        "AXList", "AXOutline", "AXTable", "AXColumn", "AXToolbar", "AXMenuBar", "AXApplication", "AXRadioGroup",
        "AXSplitPane", "AXBrowser", "AXRuler", "AXRulerMarker", "AXGrowArea", "AXHandle",
    ]
    private static let otherInteractive: Set<String> = ["AXSlider", "AXStepper", "AXIncrementor", "AXColorWell", "AXProgressIndicator", "AXDateTimeArea"]
    private static let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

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
    static func isContainerRole(_ role: String) -> Bool { containerRoles.contains(role) }
    static func shouldSkipAlways(role: String) -> Bool { role == "AXStaticText" || role == "AXScrollBar" || role == "AXValueIndicator" }
    static func isOtherInteractiveRole(_ role: String) -> Bool { otherInteractive.contains(role) }
    static func isTextInputRole(_ role: String) -> Bool { textInputRoles.contains(role) }
}

enum MacTextBatcher {
    static func batches(for text: String, maxCharacters: Int = 16, maxUTF16Units: Int = 20) -> [String] {
        guard !text.isEmpty else { return [] }
        let maxC = max(1, maxCharacters), maxU = max(1, maxUTF16Units)
        var result: [String] = []
        result.reserveCapacity((text.count / maxC) + 1)
        var start = text.startIndex, idx = start, curC = 0, curU = 0
        while idx < text.endIndex {
            let next = text.index(after: idx)
            let u = text[idx..<next].utf16.count
            if curC > 0 && (curC + 1 > maxC || curU + u > maxU) {
                result.append(String(text[start..<idx]))
                start = idx; curC = 0; curU = 0
            }
            curC += 1; curU += u; idx = next
        }
        if start < text.endIndex { result.append(String(text[start..<text.endIndex])) }
        return result
    }
}

enum AppMapping {
    struct AppCandidate { let names: [String]; let bundleIds: [String] }

    private static let aliasGroups: [([String], [String], [String])] = [
        (["记事本", "文本编辑", "textedit", "notepad"], ["TextEdit"], ["com.apple.TextEdit"]),
        (["资源管理器", "文件管理器", "我的电脑", "访达", "finder", "explorer"], ["Finder"], ["com.apple.finder"]),
        (["终端", "terminal", "命令提示符", "powershell", "cmd"], ["Terminal"], ["com.apple.Terminal"]),
        (["设置", "系统设置", "settings", "system settings"], ["System Settings", "System Preferences"], ["com.apple.systempreferences"]),
        (["计算器", "calculator", "calc"], ["Calculator"], ["com.apple.calculator"]),
        (["备忘录", "notes"], ["Notes"], ["com.apple.Notes"]),
        (["浏览器", "safari"], ["Safari"], ["com.apple.Safari"]),
        (["edge"], ["Microsoft Edge", "Safari"], ["com.microsoft.edgemac"]),
        (["chrome", "google chrome", "谷歌浏览器"], ["Google Chrome"], ["com.google.Chrome"]),
        (["预览", "preview", "画图", "paint"], ["Preview"], ["com.apple.Preview"]),
        (["邮件", "mail"], ["Mail"], ["com.apple.mail"]),
        (["日历", "calendar"], ["Calendar"], ["com.apple.iCal"]),
        (["照片", "photos"], ["Photos"], ["com.apple.Photos"]),
        (["音乐", "music"], ["Music"], ["com.apple.Music"]),
        (["钥匙串", "keychain"], ["Keychain Access"], ["com.apple.keychainaccess"]),
        (["任务管理器", "活动监视器", "taskmgr"], ["Activity Monitor"], ["com.apple.ActivityMonitor"]),
        (["微信", "wechat"], ["WeChat"], ["com.tencent.xinWeChat"]),
        (["飞书", "lark"], ["Lark", "Feishu"], []),
    ]
    private static let aliases: [String: AppCandidate] = {
        var m: [String: AppCandidate] = [:]
        for (keys, names, bids) in aliasGroups {
            let c = AppCandidate(names: names, bundleIds: bids)
            for k in keys { m[k] = c }
        }
        return m
    }()
    private static let queryParamAllowed: CharacterSet = {
        var cs = CharacterSet.urlQueryAllowed; cs.remove(charactersIn: "&=+?/#"); return cs
    }()
    private static let urlStructAllowed: CharacterSet = {
        var cs = CharacterSet.urlQueryAllowed; cs.insert(charactersIn: ":/?&=%+#@,;!$*'()-._~"); return cs
    }()

    private static let aliasList: [(String, AppCandidate)] = aliases.filter { $0.key.count >= 2 }.map { ($0.key, $0.value) }

    static func candidates(for rawName: String) -> AppCandidate {
        var trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 4, trimmed.hasSuffix(".app") || trimmed.hasSuffix(".APP") { trimmed = String(trimmed.dropLast(4)) }
        let key = trimmed.lowercased()
        if let hit = aliases[key] {
            var names = hit.names
            if !trimmed.isEmpty && !names.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { names.append(trimmed) }
            return AppCandidate(names: names, bundleIds: hit.bundleIds)
        }
        var names: [String] = [], bundles: [String] = []
        for (k, c) in aliasList where key.contains(k) {
            for n in c.names where !names.contains(where: { $0.caseInsensitiveCompare(n) == .orderedSame }) { names.append(n) }
            for b in c.bundleIds where !bundles.contains(where: { $0.caseInsensitiveCompare(b) == .orderedSame }) { bundles.append(b) }
        }
        if !trimmed.isEmpty && !names.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { names.append(trimmed) }
        return AppCandidate(names: names, bundleIds: bundles)
    }

    static func webSearchURL(engine: String, query: String) -> URL? {
        let e = engine.lowercased()
        let (base, param) = (e.contains("bili") || e.contains("b站") || engine.contains("哔哩")) ? ("https://search.bilibili.com/all", "keyword")
            : ((e.contains("google") || engine.contains("谷歌")) ? ("https://www.google.com/search", "q") : ("https://www.baidu.com/s", "wd"))
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: queryParamAllowed) else { return nil }
        return URL(string: "\(base)?\(param)=\(encoded)")
    }

    /// Encodes spaces, CJK, and bare '%' (while preserving valid %XX escapes) so output is always a valid idempotent URL.
    static func percentEncodedURLString(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(trimmed.utf8)
        var escapedBare = ""
        escapedBare.reserveCapacity(trimmed.count + 8)
        func isHex(_ b: UInt8) -> Bool { (b >= 48 && b <= 57) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102) }
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25 { // '%'
                if i + 2 < bytes.count && isHex(bytes[i + 1]) && isHex(bytes[i + 2]) {
                    escapedBare.append("%")
                } else {
                    escapedBare.append("%25")
                }
                i += 1
            } else {
                var j = i + 1
                while j < bytes.count && bytes[j] != 0x25 { j += 1 }
                escapedBare.append(String(decoding: bytes[i..<j], as: UTF8.self))
                i = j
            }
        }
        return escapedBare.addingPercentEncoding(withAllowedCharacters: urlStructAllowed) ?? escapedBare
    }

    static func webURL(from raw: String) -> URL? {
        let encoded = percentEncodedURLString(from: raw)
        if let url = URL(string: encoded), url.scheme != nil, url.host != nil { return url }
        return URL(string: raw)
    }
}
