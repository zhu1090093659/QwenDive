import Foundation

/// Local zero-LLM everyday shortcuts with macOS keybindings and space-preserving search queries.
public final class ShortcutEngine: ShortcutMatching {
    public init() {}

    private static let fastAppMap: [String: String] = [
        "notepad": "TextEdit", "记事本": "TextEdit", "文本编辑": "TextEdit", "备忘录": "Notes",
        "calc": "Calculator", "calculator": "Calculator", "计算器": "Calculator",
        "msedge": "Safari", "edge": "Safari", "浏览器": "Safari", "safari": "Safari",
        "chrome": "Google Chrome", "谷歌浏览器": "Google Chrome",
        "explorer": "Finder", "文件管理器": "Finder", "资源管理器": "Finder", "我的电脑": "Finder", "访达": "Finder", "finder": "Finder",
        "cmd": "Terminal", "命令提示符": "Terminal", "powershell": "Terminal", "终端": "Terminal", "terminal": "Terminal",
        "settings": "System Settings", "设置": "System Settings", "系统设置": "System Settings",
        "taskmgr": "Activity Monitor", "任务管理器": "Activity Monitor",
    ]
    private static let muteSet: Set<String> = ["静音", "取消静音", "声音关掉", "关声音", "静音电脑"]
    private static let volUpSet: Set<String> = ["音量调大", "声音大一点", "大声点", "调大音量", "声音放大", "加音量", "音量加", "音量加大", "声音调大"]
    private static let volDownSet: Set<String> = ["音量调小", "声音小一点", "小声点", "调小音量", "声音放小", "减音量", "音量减", "音量减小", "声音调小"]
    private static let playPauseSet: Set<String> = ["暂停播放", "继续播放", "播放暂停"]
    private static let scrollDownSet: Set<String> = ["往下滑", "向下滚动", "往下滚", "下一页", "往下翻", "滚一下屏幕", "往下滚一下"]
    private static let scrollUpSet: Set<String> = ["往上滑", "向上滚动", "往上滚", "上一页", "往上翻"]
    private static let scrollBottomSet: Set<String> = ["滑到底部", "滚到底部", "去最下面"]
    private static let scrollTopSet: Set<String> = ["回到顶部", "滚到顶部", "去最上面"]
    private static let hotkeys: [String: [String]] = [
        "复制": ["cmd", "c"], "粘贴": ["cmd", "v"], "剪切": ["cmd", "x"], "全选": ["cmd", "a"],
        "撤销": ["cmd", "z"], "撤回": ["cmd", "z"], "保存": ["cmd", "s"],
        "刷新": ["cmd", "r"], "刷新页面": ["cmd", "r"], "全屏": ["ctrl", "cmd", "f"], "退出全屏": ["ctrl", "cmd", "f"],
        "回到桌面": ["cmd", "f3"], "显示桌面": ["cmd", "f3"], "切换窗口": ["cmd", "tab"], "上一个窗口": ["cmd", "tab"],
        "关闭标签页": ["cmd", "w"], "新建标签页": ["cmd", "t"], "恢复标签页": ["cmd", "shift", "t"],
    ]
    private static let friendlyApps: [String: String] = [
        "TextEdit": "记事本", "Notes": "备忘录", "Calculator": "计算器", "Safari": "浏览器",
        "Finder": "访达", "Terminal": "终端", "System Settings": "设置", "Activity Monitor": "活动监视器",
    ]
    private static let inputBoxPhrases = ["搜索框", "输入框"]
    private static let searchPrefixes = ["给我", "帮我", "一下", "几个", "一些", "有没有", "在", "里"]
    private static let tailChars: Set<Character> = ["吧", "呢", "啊", "呀", "嘛", "啦", "。", ".", "！", "!", "？", "?", "，", ",", "、", "～", "~"]
    private static let politePrefixes = ["hey qwendive", "hey skydive", "qwendive", "skydive", "千跃", "问跃", "天问", "小云", "助手", "请", "麻烦", "帮我", "给我", "帮忙", "能不能", "可以", "把", "一下"]
    private static let politeSuffixes = ["一下", "好吗", "行吗", "谢谢", "吧", "啊", "呀", "了"]
    private static let openPrefixes = ["打开一下", "开一下", "打开", "启动"]
    private static let searchRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:打开|去|到|上|在|帮我|给我|请|麻烦)\s*)*(哔哩哔哩|bilibili|b\s*站|谷歌|google|百度|baidu)\s*(?:里面|里|上)?\s*(?:给我|帮我)?\s*(?:搜索|搜一下|搜|查找|查一下|查)\s*(.+)$"#,
        options: [.caseInsensitive]
    )

    public func match(_ text: String, annotateOnly: Bool) -> LocalShortcutAction? {
        if annotateOnly || text.isEmpty { return nil }
        if Self.inputBoxPhrases.contains(where: { text.contains($0) }) { return nil }
        let spaced = Self.normalizeKeepingSpaces(text)
        let compact = spaced.filter { $0 != " " }
        if compact.isEmpty || compact.count > 28 { return nil }

        // 1. O(1) volume, media, scrolling, screenshot & hotkeys.
        if Self.muteSet.contains(compact) { return .muteToggle }
        if Self.volUpSet.contains(compact) { return .volume(delta: 10) }
        if Self.volDownSet.contains(compact) { return .volume(delta: -10) }
        if Self.playPauseSet.contains(compact) { return .mediaKey(key: "play_pause") }
        if Self.scrollDownSet.contains(compact) { return .scroll(dy: -540) }
        if Self.scrollUpSet.contains(compact) { return .scroll(dy: 540) }
        if Self.scrollBottomSet.contains(compact) { return .hotkey(keys: ["end"]) }
        if Self.scrollTopSet.contains(compact) { return .hotkey(keys: ["home"]) }
        if compact == "截屏" || compact == "截图" { return .screenshot }
        if let keys = Self.hotkeys[compact] { return .hotkey(keys: keys) }

        // 2. Single-app launch.
        for pre in Self.openPrefixes where compact.hasPrefix(pre) {
            let key = String(compact.dropFirst(pre.count))
            if let app = Self.fastAppMap[key] { return .openApp(name: app) }
            break
        }

        // 3. Direct web search (fast substring precheck avoids regex on non-search utterances).
        if spaced.contains("搜") || spaced.contains("查") {
            let ns = spaced as NSString
            if let m = Self.searchRegex.firstMatch(in: spaced, options: [], range: NSRange(location: 0, length: ns.length)),
               m.range.location == 0 && m.range.length == ns.length {
                let siteRaw = ns.substring(with: m.range(at: 1)).lowercased()
                let q = Self.cleanSearchKeyword(ns.substring(with: m.range(at: 2)))
                if !q.isEmpty {
                    let engine = (siteRaw.contains("b") && !siteRaw.contains("baidu")) || siteRaw.contains("哔") ? "bilibili"
                        : (siteRaw.contains("g") || siteRaw.contains("谷") ? "google" : "baidu")
                    return .webSearch(engine: engine, query: q)
                }
            }
        }
        return nil
    }

    public func spokenReply(for action: LocalShortcutAction) -> String {
        switch action {
        case .openApp(let n): return "已打开\(Self.friendlyApps[n] ?? n)。"
        case .webSearch(let e, let q):
            let s = String(q.prefix(10))
            switch e.lowercased() {
            case "baidu": return "已打开百度搜\(s)。"
            case "bilibili": return "已打开B站搜\(s)。"
            case "google": return "已打开谷歌搜\(s)。"
            default: return "好的。"
            }
        case .volume(let d): return d >= 0 ? "音量调大了。" : "音量调小了。"
        case .muteToggle: return "已切换静音。"
        case .mediaKey: return "好的。"
        case .screenshot: return "已截图保存。"
        case .hotkey(let ks): return ks == ["cmd", "s"] ? "已保存。" : (ks == ["cmd", "shift", "t"] ? "已恢复刚关的标签页。" : "")
        case .scroll, .openURL: return ""
        }
    }

    private static func normalizeKeepingSpaces(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        var lastWasSpace = true
        for u in text.unicodeScalars {
            let v = u.value
            if v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D {
                if !lastWasSpace { out.append(" "); lastWasSpace = true }
            } else if v == 0xFF0C || v == 0x3002 || v == 0xFF01 || v == 0xFF1F || v == 0x3001
                || v == 0x2C || v == 0x2E || v == 0x21 || v == 0x3F || v == 0x3B || v == 0xFF1B || v == 0xFF1A || v == 0x3A {
                continue
            } else if v >= 65 && v <= 90 {
                out.append(Unicode.Scalar(v + 32)!); lastWasSpace = false
            } else {
                out.append(u); lastWasSpace = false
            }
        }
        var s = String(out).trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed && !s.isEmpty {
            changed = false
            for p in politePrefixes where s.hasPrefix(p) {
                s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
                changed = true; break
            }
            for suf in politeSuffixes where s.hasSuffix(suf) {
                s = String(s.dropLast(suf.count)).trimmingCharacters(in: .whitespaces)
                changed = true; break
            }
        }
        return s
    }

    private static func cleanSearchKeyword(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed && !s.isEmpty {
            changed = false
            for p in searchPrefixes where s.hasPrefix(p) {
                s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
                changed = true; break
            }
        }
        while let last = s.last, tailChars.contains(last) { s.removeLast() }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
