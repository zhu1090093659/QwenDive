import AppKit
import Foundation
import QwenDiveCore
import QwenDiveNet
import QwenDivePlatform

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let logger = AppLogger()
    private var appState: AppState!
    private var config: AppConfig!
    private var platform: MacPlatformServices!
    private var rawTransport: URLSessionTransport!
    private var bridge: ObservingTransportBridge!
    private var sessionEngine: SessionEngine!
    private var menuBarController: MenuBarController!
    private var headUnitController: HeadUnitWindowController!
    private var overlayController: OverlayWindowController!
    private var consoleController: ConsoleWindowController!
    private var permissionsController: PermissionsWindowController!

    private var smokeConnect = false
    private var showConsoleOnLaunch = false
    private var selfTestActions = false
    private var renderOverlayPreview = false
    private var autoSubmitText: String?
    private var smokeReadyHandled = false
    private var smokeTimeoutItem: DispatchWorkItem?
    private var didAutoSubmitText = false
    private var approvalTimeoutItem: DispatchWorkItem?
    private var didAutoShowPermissions = false
    private let launchUptime = ProcessInfo.processInfo.systemUptime

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
        parseLaunchArguments()

        config = AppConfig.load()
        let cleanServer = sanitizedServerURL(config.serverURL)
        appState = AppState(serverURLDisplay: cleanServer)
        appState.listenMode = config.listenMode; appState.safetyMode = config.safetyMode
        appState.annotateOnly = config.annotateOnly; appState.voiceReplyEnabled = config.voiceReplyEnabled
        appState.voiceprintEnabled = config.voiceprintEnabled

        logger.attach(appState: appState, extraSensitiveTokens: [config.token])
        logger.log("QwenDive macOS App 启动，日志文件：\(logger.logFilePath)")
        logger.log("配置加载完成：server=\(cleanServer)，listenMode=\(config.listenMode)，safetyMode=\(config.safetyMode)，annotateOnly=\(config.annotateOnly)，语音播报=\(config.voiceReplyEnabled)，证书指纹=\(config.certFingerprintSHA256.isEmpty ? "未配置" : "已配置")")

        platform = MacPlatformServices(modelsDir: config.modelsDir, ttsVoice: config.ttsVoice)
        platform.hotkeyRedPen = config.hotkeyRedPen
        rawTransport = URLSessionTransport(config: config)
        rawTransport.onLog = { [weak self] in self?.logger.log("[Net] \($0)") }
        bridge = ObservingTransportBridge(underlying: rawTransport)
        sessionEngine = SessionEngine(config: config, transport: bridge, platform: platform)

        installUIControllers()
        installCallbacks()
        bridge.setAppObservers(event: { [weak self] in self?.handleObservedServerEvent($0) },
                               connection: { [weak self] in self?.handleObservedConnection(connected: $0, detail: $1) })

        if renderOverlayPreview { runOverlayPreviewRender(); return }
        if CommandLine.arguments.contains("--probe-uia") {
            let ctx = platform.captureWindowContext(includeUIA: true)
            let sample = (ctx.uia ?? []).prefix(8).map { "\($0.t):\($0.n)(\($0.x),\($0.y))" }.joined(separator: ", ")
            FileHandle.standardOutput.write(Data("PROBE_UIA fg=\(ctx.foregroundTitle) screen=\(ctx.screenW)x\(ctx.screenH) wins=\(ctx.openWindows.count) uiaCount=\(ctx.uia?.count ?? -1) sample=[\(sample)]\n".utf8))
            exit(0)
        }

        logger.log("启动 SessionEngine（启动后自动唤醒，开启麦克风监听）")
        sessionEngine.start(); sessionEngine.setSessionActive(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in self?.runDeferredPermissionCheck() }
        if showConsoleOnLaunch { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.consoleController.showWindow() } }
        if selfTestActions { runSelfTestActions() }
        if smokeConnect {
            logger.log("已启用 --smoke-connect，等待网关 .ready（20 秒超时）")
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.smokeReadyHandled else { return }
                self.logger.log("[SMOKE] timeout_waiting_ready"); self.logger.flush(); self.sessionEngine.stop(); exit(2)
            }
            smokeTimeoutItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 20.0, execute: item)
        }
    }

    func applicationWillTerminate(_ notification: Notification) { logger.log("App 正在退出"); sessionEngine?.stop(); logger.flush() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { sessionEngine?.stop(); logger.flush(); return .terminateNow }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if ProcessInfo.processInfo.systemUptime - launchUptime > 4.0 { consoleController?.showWindow() }
        return true
    }

    private func parseLaunchArguments() {
        let args = CommandLine.arguments
        smokeConnect = args.contains("--smoke-connect"); showConsoleOnLaunch = args.contains("--show-console")
        selfTestActions = args.contains("--self-test-actions"); renderOverlayPreview = args.contains("--render-overlay-preview")
        if let i = args.firstIndex(of: "--submit-text"), i + 1 < args.count { autoSubmitText = args[i + 1] }
        else if let a = args.first(where: { $0.hasPrefix("--submit-text=") }) { autoSubmitText = String(a.dropFirst("--submit-text=".count)) }
    }

    private func installMainMenu() {
        let main = NSMenu(), appItem = NSMenuItem(), editItem = NSMenuItem()
        let appMenu = NSMenu(), editMenu = NSMenu(title: "Edit")
        appMenu.addItem(withTitle: "退出 QwenDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        for (t, a, k) in [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            editMenu.addItem(withTitle: t, action: a, keyEquivalent: k)
        }
        appItem.submenu = appMenu; editItem.submenu = editMenu
        main.addItem(appItem); main.addItem(editItem); NSApp.mainMenu = main
    }

    private func installUIControllers() {
        overlayController = OverlayWindowController(platform: platform)
        overlayController.onStrokeFinished = { [weak self] n in
            guard let self, n > 0 else { return }
            self.appState.caption = "已圈选(\(n)笔) · 请直接说话或发送文本"
            self.logger.log("红笔圈选完成，共 \(n) 笔，已自动恢复鼠标穿透")
        }
        overlayController.onExitPenRequested = { [weak self] in
            guard let self else { return }
            if self.sessionEngine.redPenMode { self.sessionEngine.handleEscape() }
            else { self.overlayController.setRedPenMode(false); self.appState.redPenMode = false }
        }

        headUnitController = HeadUnitWindowController(state: appState, actions: HeadUnitActions(
            onToggleActive: { [weak self] in self?.toggleSessionActive() },
            onSubmitText: { [weak self] in self?.submitTextFromUI($0) },
            onStop: { [weak self] in self?.triggerStopAll() },
            onApprove: { [weak self] in self?.decideApproval($0) },
            onOpenConsole: { [weak self] in self?.consoleController.showWindow() }
        ))
        consoleController = ConsoleWindowController(state: appState, actions: ConsoleActions(
            onSubmitText: { [weak self] in self?.submitTextFromUI($0) },
            onToggleActive: { [weak self] in self?.toggleSessionActive() },
            onToggleRedPen: { [weak self] in self?.sessionEngine.toggleRedPen() },
            onStop: { [weak self] in self?.triggerStopAll() },
            onOpenPermissions: { [weak self] in self?.permissionsController.showWindow() },
            onClearLogs: { [weak self] in self?.appState.clearLogs() }
        ))
        consoleController.onWindowClosed = { [weak self] in self?.restoreAccessoryPolicyIfPossible() }
        permissionsController = PermissionsWindowController(platform: platform)
        permissionsController.onWindowClosed = { [weak self] in self?.restoreAccessoryPolicyIfPossible() }

        let syncSettings = { [weak self] in if let self { self.appState.applySettings(self.sessionEngine.settings) } }
        menuBarController = MenuBarController(state: appState, actions: MenuBarController.Actions(
            onToggleActive: { [weak self] in self?.toggleSessionActive() },
            onPromptText: { [weak self] in self?.promptTextCommand() },
            onListenMode: { [weak self] in self?.sessionEngine.setListenMode($0); syncSettings() },
            onSafetyMode: { [weak self] in self?.sessionEngine.setSafetyMode($0); syncSettings() },
            onAnnotateOnly: { [weak self] in self?.sessionEngine.setAnnotateOnly($0); syncSettings() },
            onVoiceReply: { [weak self] en in
                guard let self else { return }
                let wasActive = self.sessionEngine.sessionActive
                self.sessionEngine.setVoiceReplyEnabled(en); syncSettings()
                if wasActive { self.sessionEngine.setSessionActive(false); self.sessionEngine.setSessionActive(true) }
            },
            onVoiceprint: { [weak self] in self?.sessionEngine.setVoiceprintEnabled($0); syncSettings() },
            onResetVoiceprint: { [weak self] in self?.sessionEngine.resetVoiceprint() },
            onToggleRedPen: { [weak self] in self?.sessionEngine.toggleRedPen() },
            onStop: { [weak self] in self?.triggerStopAll() },
            onToggleHeadUnit: { [weak self] in
                guard let self else { return }
                self.appState.showHeadUnit.toggle(); self.headUnitController.setVisible(self.appState.showHeadUnit)
            },
            onOpenConsole: { [weak self] in self?.consoleController.showWindow() },
            onOpenPermissions: { [weak self] in self?.permissionsController.showWindow() },
            onQuit: { [weak self] in self?.logger.log("用户通过菜单退出 QwenDive"); self?.sessionEngine.stop(); self?.logger.flush(); NSApp.terminate(nil) }
        ))
        menuBarController.install()
    }

    private func installCallbacks() {
        let cb = SessionUICallbacks()
        cb.onState = { [weak self] state, caption in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let prev = self.appState.serverState
                self.appState.serverState = state
                if !caption.isEmpty { self.appState.caption = caption }
                self.appState.sessionActive = self.sessionEngine.sessionActive
                self.overlayController.updateSession(state: state, active: self.sessionEngine.sessionActive)
                if prev != state { self.logger.log("会话状态：\(state)（\(caption)）") }
                if state == "listening", prev == "sleeping", self.appState.sessionActive { FeedbackSoundPlayer.shared.play(.wake) }
                else if state == "listening", (caption.contains("这步没做成") || caption.contains("已安全停下")), !self.sessionEngine.settings.voiceReplyEnabled { FeedbackSoundPlayer.shared.play(.error) }
            }
        }
        cb.onLog = { [weak self] in self?.logger.log($0) }
        cb.onCaption = { [weak self] t in DispatchQueue.main.async { self?.appState.caption = t } }
        cb.onAnnotate = { [weak self] x, y, l, k, d in DispatchQueue.main.async { self?.overlayController.addAnnotation(x: x, y: y, label: l, kind: k, durationMs: d) } }
        cb.onCallout = { [weak self] x, y, t, txt, c, d in DispatchQueue.main.async { self?.overlayController.addCallout(x: x, y: y, title: t, text: txt, circle: c, durationMs: d) } }
        cb.onApprovalRequest = { [weak self] s, sens in DispatchQueue.main.async { self?.showApproval(summary: s, sensitive: sens) } }
        cb.onApprovalClosed = { [weak self] in DispatchQueue.main.async { self?.hideApproval() } }
        cb.onVoiceprintStatus = { [weak self] en, st in
            DispatchQueue.main.async { self?.appState.voiceprintEnabled = en; self?.appState.voiceprintStatus = st }
            self?.logger.log("声纹状态更新：enabled=\(en)，\(st)")
        }
        cb.onIgnored = { [weak self] text, reason in
            self?.logger.log("[已忽略 · \(reason)] \(text)")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.appState.caption = "已忽略(\(reason))"
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
                    guard let self, self.appState.caption.hasPrefix("已忽略(") else { return }
                    self.appState.caption = self.appState.sessionActive ? "聆听中" : "待唤醒"
                }
            }
        }
        cb.onRedPenModeChanged = { [weak self] en in
            DispatchQueue.main.async { [weak self] in
                self?.appState.redPenMode = en; self?.overlayController.setRedPenMode(en)
                if en { self?.logger.log("红笔圈选模式已开启（左键圈选后自动退出画笔，Esc 或 Option+D 也可退出）") }
            }
        }
        cb.buildAnnotatedFrameBase64 = { [weak self] in self?.overlayController.buildAnnotatedFrameBase64() }
        cb.onVoiceLevel = { [weak self] lv in DispatchQueue.main.async { self?.appState.voiceLevel = max(0, min(1, lv)) } }
        cb.onLiveTranscript = { [weak self] t in DispatchQueue.main.async { self?.appState.liveTranscript = t } }
        sessionEngine.callbacks = cb
    }

    private func handleObservedConnection(connected: Bool, detail: String) {
        logger.log("网关连接状态变化：connected=\(connected)，detail=\(detail)")
        DispatchQueue.main.async { [weak self] in
            self?.appState.socketConnected = connected
            if !connected { self?.appState.gatewayReady = false }
        }
    }

    private func handleObservedServerEvent(_ event: ServerEvent) {
        switch event {
        case .ready(let session):
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.appState.gatewayReady = true; self.appState.socketConnected = true
                self.logger.log("收到服务端 .ready 事件（session=\(session.isEmpty ? "default" : session)）")
                if self.smokeConnect, !self.smokeReadyHandled {
                    self.smokeReadyHandled = true; self.smokeTimeoutItem?.cancel(); self.smokeTimeoutItem = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        self?.logger.log("[SMOKE] ready_received"); self?.logger.flush(); self?.sessionEngine.stop(); NSApp.terminate(nil)
                    }
                } else if let text = self.autoSubmitText, !self.didAutoSubmitText {
                    self.didAutoSubmitText = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        self?.logger.log("[SMOKE] auto_submitted_text"); self?.sessionEngine.submitText(text)
                    }
                }
            }
        case .bargeIn, .approvalClosed: DispatchQueue.main.async { [weak self] in self?.hideApproval() }
        default: break
        }
    }

    private func toggleSessionActive() {
        let next = !sessionEngine.sessionActive
        sessionEngine.setSessionActive(next); appState.sessionActive = next
        logger.log(next ? "用户请求唤醒（开启麦克风监听）" : "用户请求休眠（关闭麦克风）")
    }

    private func submitTextFromUI(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        logger.log("下发文本指令（\(t.count) 字）：\(String(t.prefix(80)))")
        sessionEngine.submitText(t)
    }

    private func triggerStopAll() {
        FeedbackSoundPlayer.shared.play(.stop); sessionEngine.triggerStop()
        overlayController.clearTransientOverlays(); hideApproval(); logger.log("用户触发急停")
    }

    private func showApproval(summary: String, sensitive: Bool) {
        approvalTimeoutItem?.cancel()
        appState.approval = ApprovalInfo(summary: summary, sensitive: sensitive, expiresAt: Date().addingTimeInterval(25))
        logger.log("收到审批请求（sensitive=\(sensitive)）：\(summary)")
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.appState.approval != nil else { return }
            self.logger.log("审批 25 秒未响应，自动拒绝并隐藏审批条")
            self.appState.approval = nil; self.sessionEngine.decideApproval(false)
        }
        approvalTimeoutItem = item; DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: item)
    }

    private func hideApproval() { approvalTimeoutItem?.cancel(); approvalTimeoutItem = nil; appState.approval = nil }
    private func decideApproval(_ ok: Bool) { hideApproval(); sessionEngine.decideApproval(ok); logger.log(ok ? "用户批准了审批请求" : "用户拒绝了审批请求") }

    private func promptTextCommand() {
        let alert = NSAlert()
        alert.messageText = "发送文本指令"; alert.informativeText = "输入希望 QwenDive 执行的指令："
        alert.addButton(withTitle: "发送"); alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.placeholderString = "例如：打开备忘录记一句话"
        alert.accessoryView = field; alert.layout()
        NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field; alert.window.makeFirstResponder(field)
        let resp = alert.runModal()
        restoreAccessoryPolicyIfPossible()
        if resp == .alertFirstButtonReturn { submitTextFromUI(field.stringValue) }
    }

    private func restoreAccessoryPolicyIfPossible() {
        if !(consoleController?.isWindowVisible ?? false) && !(permissionsController?.isWindowVisible ?? false) {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func runDeferredPermissionCheck() {
        let st = platform.permissionStatuses()
        logger.log("权限自检结果：" + PermissionKind.allCases.map { "\($0.displayName)=\((st[$0] ?? false) ? "已授权" : "未授权")" }.joined(separator: "，"))
        guard !smokeConnect, !didAutoShowPermissions, !(st[.accessibility] ?? false) || !(st[.screenRecording] ?? false) else { return }
        didAutoShowPermissions = true; logger.log("辅助功能或屏幕录制未授权，自动弹出权限自检窗口"); permissionsController.showWindow()
    }

    private func runOverlayPreviewRender() {
        let sf = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1470, height: 956)
        let win = NSWindow(contentRect: sf, styleMask: [.borderless], backing: .buffered, defer: false)
        let view = OverlayCanvasView(frame: NSRect(origin: .zero, size: sf.size))
        win.contentView = view; view.serverState = "listening"; view.sessionActive = true
        view.addCallout(x: 280, y: 360, title: "SyntaxError 语法错误", text: "这是 Python 的语法错误：第 12 行解析时遇到文件结尾（EOF），缺少一个右括号。请检查对应函数的参数列表并补全括号。", circle: true, durationMs: 30000)
        view.addCallout(x: 960, y: 260, title: "当前屏幕概览", text: "屏幕上展示了 macOS 桌面与代码窗口，底部为常用程序坞图标。", circle: true, durationMs: 30000)
        view.addAnnotation(x: 720, y: 660, label: "异常行", kind: "circle", durationMs: 30000)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(sf.width), pixelsHigh: Int(sf.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let g = NSGraphicsContext(bitmapImageRep: rep) else { exit(2) }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = g
        g.cgContext.setFillColor(NSColor(calibratedRed: 0.86, green: 0.88, blue: 0.92, alpha: 1).cgColor); g.cgContext.fill(CGRect(origin: .zero, size: sf.size))
        NSGraphicsContext.restoreGraphicsState()
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: "/tmp/qd_overlay_preview.png")) }
        FileHandle.standardOutput.write(Data("preview_saved size=\(Int(sf.width))x\(Int(sf.height))\n".utf8))
        win.close(); exit(0)
    }

    private func runSelfTestActions() {
        consoleController.showWindow()
        let orig = CGEvent(source: nil)?.location ?? CGPoint(x: 300, y: 300)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self else { exit(4) }
            self.logger.log("SELF_TEST_MARKER_BEFORE_CLEAR")
            guard let c = self.findButtonCenter(title: "清空日志") else { self.writeSelfTestResult(ok: false, detail: "button_not_found", originalCursor: orig); exit(3) }
            let wc = self.platform.captureWindowContext(includeUIA: false)
            let xn = max(0, min(1000, Int(c.x / Double(max(1, wc.screenW)) * 1000))), yn = max(0, min(1000, Int(c.y / Double(max(1, wc.screenH)) * 1000)))
            let detail: String
            do { detail = try self.platform.executeAction(ExecAction(act: "click", x: xn, y: yn), abortFlag: { false }) } catch { detail = "thrown: \(error.localizedDescription)" }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { exit(4) }
                let rem = self.appState.logs.count
                self.writeSelfTestResult(ok: rem == 0, detail: "\(detail) center=(\(Int(c.x)),\(Int(c.y))) norm=(\(xn),\(yn)) screen=(\(wc.screenW),\(wc.screenH)) remainingLogs=\(rem)", originalCursor: orig)
                exit(rem == 0 ? 0 : 1)
            }
        }
    }

    private func writeSelfTestResult(ok: Bool, detail: String, originalCursor: CGPoint) {
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: originalCursor, mouseButton: .left)?.post(tap: .cghidEventTap)
        if let d = try? JSONSerialization.data(withJSONObject: ["ok": ok, "detail": detail]) { try? d.write(to: URL(fileURLWithPath: "/tmp/qd_selftest_result.json")) }
        logger.flush()
    }

    private func findButtonCenter(title: String) -> CGPoint? {
        let appEl = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        guard let wins = axCopy(appEl, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        var budget = 400
        for w in wins { if let pt = walkForButton(w, title: title, depth: 0, budget: &budget) { return pt } }
        return nil
    }

    private func walkForButton(_ el: AXUIElement, title: String, depth: Int, budget: inout Int) -> CGPoint? {
        if budget <= 0 || depth > 12 { return nil }
        budget -= 1
        let role = axCopy(el, kAXRoleAttribute) as? String ?? ""
        let name = (axCopy(el, kAXTitleAttribute) as? String) ?? (axCopy(el, kAXDescriptionAttribute) as? String) ?? ""
        if role == (kAXButtonRole as String) && name == title {
            var pos = CGPoint.zero, size = CGSize.zero
            if let p = axCopy(el, kAXPositionAttribute) { AXValueGetValue(p as! AXValue, .cgPoint, &pos) }
            if let s = axCopy(el, kAXSizeAttribute) { AXValueGetValue(s as! AXValue, .cgSize, &size) }
            if size.width > 0 && size.height > 0 { return CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2) }
        }
        if let kids = axCopy(el, kAXChildrenAttribute) as? [AnyObject] {
            for k in kids { if let pt = walkForButton(k as! AXUIElement, title: title, depth: depth + 1, budget: &budget) { return pt } }
        }
        return nil
    }

    private func axCopy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var raw: CFTypeRef?; return AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success ? raw : nil
    }

    private func sanitizedServerURL(_ raw: String) -> String {
        guard var comp = URLComponents(string: raw) else { return "wss://invalid-url" }
        comp.query = nil; comp.fragment = nil; return comp.string ?? raw
    }
}
