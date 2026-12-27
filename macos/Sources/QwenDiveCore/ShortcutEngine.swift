import Foundation

/// Local zero-LLM everyday shortcuts, ported from client/local_shortcuts.py with macOS actions.
public final class ShortcutEngine: ShortcutMatching {
    public init() {}

    private static let fastAppMap: [String: String] = [
        "notepad": "TextEdit",
        "记事本": "TextEdit",
        "文本编辑": "TextEdit",
        "备忘录": "Notes",
        "calc": "Calculator",
        "calculator": "Calculator",
        "计算器": "Calculator",
        "msedge": "Safari",
        "edge": "Safari",
        "浏览器": "Safari",
        "safari": "Safari",
        "chrome": "Google Chrome",
        "谷歌浏览器": "Google Chrome",
        "explorer": "Finder",
        "文件管理器": "Finder",
        "资源管理器": "Finder",
        "我的电脑": "Finder",
        "访达": "Finder",
        "finder": "Finder",
        "cmd": "Terminal",
        "命令提示符": "Terminal",
        "powershell": "Terminal",
        "终端": "Terminal",
        "terminal": "Terminal",
        "settings": "System Settings",
        "设置": "System Settings",
        "系统设置": "System Settings",
        "taskmgr": "Activity Monitor",
        "任务管理器": "Activity Monitor",
    ];

    private static let prefixRegex = try! NSRegularExpression(
        pattern: #"^(?:hey\s*)?(?:qwendive|skydive|千跃|问跃|天问|小云|助手|请|麻烦|帮我|给我|帮忙|能不能|可以|把|一下)+\s*"#,
        options: [.caseInsensitive]
    );
    private static let suffixRegex = try! NSRegularExpression(
        pattern: #"(?:吧|啊|呀|一下|好吗|行吗|谢谢|了)+$"#,
        options: [.caseInsensitive]
    );
    private static let stripCharsRegex = try! NSRegularExpression(
        pattern: #"[\s，。！？、,.!?;；：:]+"#,
        options: []
    );

    private static let openAppRegex = try! NSRegularExpression(pattern: #"^(?:打开|启动|开一下|打开一下)(.+)$"#)
    private static let baiduSearchRegex = try! NSRegularExpression(
        pattern: #"^(?:打开|去|到|上|在)*(?:帮我|给我|请|麻烦)*(?:百度|baidu)(?:里面|里|上)?(?:给我|帮我)?(?:搜索|搜一下|搜|查找|查一下|查)(.+)$"#,
        options: [.caseInsensitive]
    )
    private static let biliSearchRegex = try! NSRegularExpression(
        pattern: #"^(?:打开|去|到|上|在)*(?:帮我|给我|请|麻烦)*(?:哔哩哔哩|bilibili|b站)(?:里面|里|上)?(?:给我|帮我)?(?:搜索|搜一下|搜|查找|查一下)(.+)$"#,
        options: [.caseInsensitive]
    )
    private static let googleSearchRegex = try! NSRegularExpression(
        pattern: #"^(?:打开|去|到|上|在)*(?:帮我|给我|请|麻烦)*(?:谷歌|google)(?:里面|里|上)?(?:给我|帮我)?(?:搜索|搜一下|搜|查找|查一下)(.+)$"#,
        options: [.caseInsensitive]
    )
    private static let searchKeywordPrefixes = ["给我", "帮我", "一下", "几个", "一些", "有没有", "在", "里"]
    private static let inputBoxPhrases = [
        "这个搜索框", "搜索框里", "搜索框里面", "这个输入框", "输入框里", "输入框里面",
        "搜索框", "输入框",
    ]

    private static let muteSet: Set<String> = ["静音", "取消静音", "声音关掉", "关声音", "静音电脑"]
    private static let volUpSet: Set<String> = ["音量调大", "声音大一点", "大声点", "调大音量", "声音放大", "加音量", "音量加", "音量加大", "声音调大"]
    private static let volDownSet: Set<String> = ["音量调小", "声音小一点", "小声点", "调小音量", "声音放小", "减音量", "音量减", "音量减小", "声音调小"]
    private static let playPauseSet: Set<String> = ["暂停播放", "继续播放", "播放暂停"]

    public func match(_ text: String, annotateOnly: Bool) -> LocalShortcutAction? {
        if annotateOnly { return nil }
        // Explicit on-page input/search box references belong to the planner's in-page path.
        if Self.inputBoxPhrases.contains(where: { text.contains($0) }) { return nil }
        let cmd = Self.normalize(text)
        if cmd.isEmpty || cmd.count > 28 { return nil }

        // 1. Exact single-app launch only (compound commands go to the planner).
        if let groups = fullMatch(Self.openAppRegex, cmd), let appKey = groups.first {
            let key = appKey.trimmingCharacters(in: .whitespaces).lowercased()
            if let appName = Self.fastAppMap[key] {
                return .openApp(name: appName)
            }
        }

        // 2. Direct web searches.
        if let groups = fullMatch(Self.biliSearchRegex, cmd), let rawQ = groups.first {
            let q = Self.cleanSearchKeyword(rawQ)
            if !q.isEmpty { return .webSearch(engine: "bilibili", query: q) }
        }
        if let groups = fullMatch(Self.googleSearchRegex, cmd), let rawQ = groups.first {
            let q = Self.cleanSearchKeyword(rawQ)
            if !q.isEmpty { return .webSearch(engine: "google", query: q) }
        }
        if let groups = fullMatch(Self.baiduSearchRegex, cmd), let rawQ = groups.first {
            let q = Self.cleanSearchKeyword(rawQ)
            if !q.isEmpty { return .webSearch(engine: "baidu", query: q) }
        }

        // 3. Volume & media controls.
        if Self.muteSet.contains(cmd) { return .muteToggle }
        if Self.volUpSet.contains(cmd) { return .volume(delta: 10) }
        if Self.volDownSet.contains(cmd) { return .volume(delta: -10) }
        if Self.playPauseSet.contains(cmd) { return .mediaKey(key: "play_pause") }

        // 4. Crisp scrolling (dy < 0 scrolls down).
        if ["往下滑", "向下滚动", "往下滚", "下一页", "往下翻", "滚一下屏幕", "往下滚一下"].contains(cmd) {
            return .scroll(dy: -540)
        }
        if ["往上滑", "向上滚动", "往上滚", "上一页", "往上翻"].contains(cmd) {
            return .scroll(dy: 540)
        }
        if ["滑到底部", "滚到底部", "去最下面"].contains(cmd) { return .hotkey(keys: ["end"]) }
        if ["回到顶部", "滚到顶部", "去最上面"].contains(cmd) { return .hotkey(keys: ["home"]) }

        // 5. Screenshot and editing / window hotkeys (macOS key equivalents).
        if cmd == "截屏" || cmd == "截图" { return .screenshot }

        let hotkeys: [String: [String]] = [
            "复制": ["cmd", "c"],
            "粘贴": ["cmd", "v"],
            "剪切": ["cmd", "x"],
            "全选": ["cmd", "a"],
            "撤销": ["cmd", "z"],
            "撤回": ["cmd", "z"],
            "保存": ["cmd", "s"],
            "刷新": ["f5"],
            "刷新页面": ["cmd", "r"],
            "全屏": ["ctrl", "cmd", "f"],
            "退出全屏": ["ctrl", "cmd", "f"],
            "回到桌面": ["cmd", "f3"],
            "显示桌面": ["cmd", "f3"],
            "切换窗口": ["cmd", "tab"],
            "上一个窗口": ["cmd", "tab"],
            "关闭标签页": ["cmd", "w"],
            "新建标签页": ["cmd", "t"],
            "恢复标签页": ["cmd", "shift", "t"],
        ]
        if let keys = hotkeys[cmd] { return .hotkey(keys: keys) }
        return nil
    }

    public func spokenReply(for action: LocalShortcutAction) -> String {
        switch action {
        case .openApp(let name):
            let friendly: [String: String] = [
                "TextEdit": "记事本", "Notes": "备忘录", "Calculator": "计算器",
                "Safari": "浏览器", "Finder": "访达", "Terminal": "终端",
                "System Settings": "设置", "Activity Monitor": "活动监视器",
            ]
            return "已打开\(friendly[name] ?? name)。"
        case .webSearch(let engine, let query):
            let shortQ = String(query.prefix(10))
            switch engine.lowercased() {
            case "baidu": return "已打开百度搜\(shortQ)。"
            case "bilibili": return "已打开B站搜\(shortQ)。"
            case "google": return "已打开谷歌搜\(shortQ)。"
            default: return "好的。"
            }
        case .volume(let delta):
            return delta >= 0 ? "音量调大了。" : "音量调小了。"
        case .muteToggle:
            return "已切换静音。"
        case .mediaKey:
            return "好的。"
        case .screenshot:
            return "已截图保存。"
        case .hotkey(let keys):
            if keys == ["cmd", "s"] { return "已保存。" }
            if keys == ["cmd", "shift", "t"] { return "已恢复刚关的标签页。" }
            return ""
        case .scroll, .openURL:
            return ""
        }
    }

    // MARK: - Normalisation helpers (exact _normalize_cmd port)

    private static func normalize(_ text: String) -> String {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ns = raw as NSString
        var s = stripCharsRegex.stringByReplacingMatches(
            in: raw, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: ""
        )
        var prev = ""
        while prev != s {
            prev = s
            s = prefixRegex.stringByReplacingMatches(
                in: s, options: [], range: NSRange(location: 0, length: (s as NSString).length), withTemplate: ""
            )
            s = suffixRegex.stringByReplacingMatches(
                in: s, options: [], range: NSRange(location: 0, length: (s as NSString).length), withTemplate: ""
            )
        }
        return s
    }

    private static func cleanSearchKeyword(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed && !s.isEmpty {
            changed = false
            for p in searchKeywordPrefixes where s.hasPrefix(p) {
                s = String(s.dropFirst(p.count))
                changed = true
                break
            }
        }
        let tailChars: Set<Character> = ["吧", "呢", "啊", "呀", "嘛", "啦", "。", ".", "！", "!", "？", "?", "，", ",", "、", "～", "~"]
        while let last = s.last, tailChars.contains(last) {
            s.removeLast()
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fullMatch(_ regex: NSRegularExpression, _ s: String) -> [String]? {
        let ns = s as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard let m = regex.firstMatch(in: s, options: [], range: fullRange), m.range == fullRange else {
            return nil
        }
        var out: [String] = []
        for i in 1..<m.numberOfRanges {
            let r = m.range(at: i)
            if r.location == NSNotFound { out.append("") } else { out.append(ns.substring(with: r)) }
        }
        return out
    }
}
