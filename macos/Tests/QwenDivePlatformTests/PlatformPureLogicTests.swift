import AppKit
import CoreGraphics
import Foundation
import XCTest
import QwenDiveCore
@testable import QwenDivePlatform

final class PlatformPureLogicTests: XCTestCase {

    func testKeyCodeMappingUsesMacHardwareVirtualKeys() {
        XCTAssertEqual(MacKeyMap.keyCode(for: "enter"), 36)
        XCTAssertEqual(MacKeyMap.keyCode(for: "return"), 36)
        XCTAssertEqual(MacKeyMap.keyCode(for: "esc"), 53)
        XCTAssertEqual(MacKeyMap.keyCode(for: "escape"), 53)
        XCTAssertEqual(MacKeyMap.keyCode(for: "tab"), 48)
        XCTAssertEqual(MacKeyMap.keyCode(for: "space"), 49)
        XCTAssertEqual(MacKeyMap.keyCode(for: "backspace"), 51)
        XCTAssertEqual(MacKeyMap.keyCode(for: "delete"), 51)
        XCTAssertEqual(MacKeyMap.keyCode(for: "forward_delete"), 117)
        XCTAssertEqual(MacKeyMap.keyCode(for: "left"), 123)
        XCTAssertEqual(MacKeyMap.keyCode(for: "right"), 124)
        XCTAssertEqual(MacKeyMap.keyCode(for: "down"), 125)
        XCTAssertEqual(MacKeyMap.keyCode(for: "up"), 126)
        XCTAssertEqual(MacKeyMap.keyCode(for: "home"), 115)
        XCTAssertEqual(MacKeyMap.keyCode(for: "end"), 119)
        XCTAssertEqual(MacKeyMap.keyCode(for: "pageup"), 116)
        XCTAssertEqual(MacKeyMap.keyCode(for: "pagedown"), 121)

        // Carbon ANSI layout is NOT ASCII alphabetical: a=0, s=1, d=2, z=6.
        XCTAssertEqual(MacKeyMap.keyCode(for: "a"), 0)
        XCTAssertEqual(MacKeyMap.keyCode(for: "s"), 1)
        XCTAssertEqual(MacKeyMap.keyCode(for: "D"), 2)
        XCTAssertEqual(MacKeyMap.keyCode(for: "z"), 6)
        XCTAssertEqual(MacKeyMap.keyCode(for: "1"), 18)
        XCTAssertEqual(MacKeyMap.keyCode(for: "0"), 29)
        XCTAssertEqual(MacKeyMap.keyCode(for: "f1"), 122)
        XCTAssertEqual(MacKeyMap.keyCode(for: "f12"), 111)

        XCTAssertNil(MacKeyMap.keyCode(for: "definitely_not_a_key"))
    }

    func testModifierFlagsAndHotkeySpecParsing() {
        let flags = MacKeyMap.modifierFlags(for: ["cmd", "option", "ctrl", "shift"])
        XCTAssertTrue(flags.contains(.maskCommand))
        XCTAssertTrue(flags.contains(.maskAlternate))
        XCTAssertTrue(flags.contains(.maskControl))
        XCTAssertTrue(flags.contains(.maskShift))

        let aliases = MacKeyMap.modifierFlags(for: ["win", "super", "alt", "control"])
        XCTAssertTrue(aliases.contains(.maskCommand))
        XCTAssertTrue(aliases.contains(.maskAlternate))
        XCTAssertTrue(aliases.contains(.maskControl))

        let p1 = MacKeyMap.parseHotkeySpec("option+d")
        XCTAssertEqual(p1.keyCode, 2)
        XCTAssertEqual(p1.flags, .maskAlternate)

        let p2 = MacKeyMap.parseHotkeySpec("cmd + shift + s")
        XCTAssertEqual(p2.keyCode, 1)
        XCTAssertEqual(p2.flags, [.maskCommand, .maskShift])

        let p3 = MacKeyMap.parseHotkeySpec("esc")
        XCTAssertEqual(p3.keyCode, 53)
        XCTAssertEqual(p3.flags, [])
    }

    func testAXRoleMappingToTenContractTypes() {
        let allowed: Set<String> = ["Btn", "Chk", "Combo", "Input", "Link", "Item", "Menu", "Radio", "Tab", "UI"]
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXButton"), "Btn")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXCheckBox"), "Chk")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXComboBox"), "Combo")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXPopUpButton"), "Combo")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXTextField"), "Input")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXTextArea"), "Input")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXSearchField"), "Input")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXLink"), "Link")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXRow"), "Item")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXCell"), "Item")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXMenuItem"), "Menu")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXMenuBarItem"), "Menu")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXMenu"), "Menu")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXRadioButton"), "Radio")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXTabGroup"), "Tab")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXTab"), "Tab")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXSlider"), "UI")
        XCTAssertEqual(AXRoleMapper.typeCode(forAXRole: "AXGroup"), "UI")

        for role in ["AXButton", "AXSlider", "AXUnknownRole", "AXGroup", "AXWindow"] {
            XCTAssertTrue(allowed.contains(AXRoleMapper.typeCode(forAXRole: role)))
        }
        XCTAssertTrue(AXRoleMapper.isContainerRole("AXGroup"))
        XCTAssertTrue(AXRoleMapper.isContainerRole("AXScrollArea"))
        XCTAssertFalse(AXRoleMapper.isContainerRole("AXButton"))
        XCTAssertTrue(AXRoleMapper.shouldSkipAlways(role: "AXStaticText"))
    }

    func testCoordinateConversionsAndClamping() {
        let c0 = MacCoords.pointFromNormalized(x: nil, y: nil, screenW: 1440, screenH: 900)
        XCTAssertEqual(c0.0, 720)
        XCTAssertEqual(c0.1, 450)

        let cClamp = MacCoords.pointFromNormalized(x: -50, y: 1500, screenW: 1440, screenH: 900)
        XCTAssertEqual(cClamp.0, 0)
        XCTAssertEqual(cClamp.1, 900)

        let cOdd = MacCoords.pointFromNormalized(x: 333, y: 777, screenW: 1513, screenH: 982)
        XCTAssertEqual(cOdd.0, 503)
        XCTAssertEqual(cOdd.1, 763)

        let nc = MacCoords.normalizedCenter(
            pos: CGPoint(x: 100, y: 50),
            size: CGSize(width: 100, height: 100),
            screenW: 300,
            screenH: 200
        )
        XCTAssertEqual(nc.0, 500)
        XCTAssertEqual(nc.1, 500)

        let ncEdge = MacCoords.normalizedCenter(
            pos: CGPoint(x: 500, y: 500),
            size: CGSize(width: 100, height: 100),
            screenW: 300,
            screenH: 200
        )
        XCTAssertEqual(ncEdge.0, 1000)
        XCTAssertEqual(ncEdge.1, 1000)

        XCTAssertTrue(MacCoords.isMainScreenVisible(pos: CGPoint(x: 10, y: 10), size: CGSize(width: 80, height: 30), screenW: 1440, screenH: 900))
        XCTAssertFalse(MacCoords.isMainScreenVisible(pos: CGPoint(x: 10, y: 10), size: CGSize(width: 4, height: 4), screenW: 1440, screenH: 900))
        XCTAssertFalse(MacCoords.isMainScreenVisible(pos: CGPoint(x: -100, y: 10), size: CGSize(width: 80, height: 30), screenW: 1440, screenH: 900))
    }

    func testScrollWheelSignConvention() {
        // Contract: dy < 0 scrolls DOWN -> wheel1 negative; dy > 0 scrolls UP -> wheel1 positive.
        XCTAssertEqual(MacCoords.scrollWheel1(forDY: -400), -10)
        XCTAssertLessThan(MacCoords.scrollWheel1(forDY: -400), 0)
        XCTAssertEqual(MacCoords.scrollWheel1(forDY: 400), 10)
        XCTAssertGreaterThan(MacCoords.scrollWheel1(forDY: 400), 0)
        XCTAssertEqual(MacCoords.scrollWheel1(forDY: 0), 0)
        XCTAssertEqual(MacCoords.scrollWheel1(forDY: -5), -1)
        XCTAssertEqual(MacCoords.scrollWheel1(forDY: 5), 1)
    }

    func testWebSearchURLEncodingRoundTrip() {
        let trickyQuery = "Swift 并发 & C++ / 50%"
        guard let baidu = AppMapping.webSearchURL(engine: "baidu", query: trickyQuery) else {
            return XCTFail("baidu URL nil")
        }
        XCTAssertEqual(baidu.host, "www.baidu.com")
        XCTAssertEqual(baidu.path, "/s")
        let baiduItems = URLComponents(url: baidu, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(baiduItems?.first?.name, "wd")
        XCTAssertEqual(baiduItems?.first?.value, trickyQuery)
        let rawBaidu = baidu.absoluteString
        XCTAssertFalse(rawBaidu.contains("中") || rawBaidu.contains("文"))

        for engine in ["bilibili", "B站", "哔哩哔哩"] {
            guard let u = AppMapping.webSearchURL(engine: engine, query: "豆学生 第3课") else {
                return XCTFail("bilibili URL nil for \(engine)")
            }
            XCTAssertEqual(u.host, "search.bilibili.com")
            XCTAssertEqual(u.path, "/all")
            let items = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(items?.first?.name, "keyword")
            XCTAssertEqual(items?.first?.value, "豆学生 第3课")
        }

        for engine in ["google", "谷歌"] {
            guard let u = AppMapping.webSearchURL(engine: engine, query: "QwenDive 用法") else {
                return XCTFail("google URL nil for \(engine)")
            }
            XCTAssertEqual(u.host, "www.google.com")
            XCTAssertEqual(u.path, "/search")
            let items = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(items?.first?.name, "q")
            XCTAssertEqual(items?.first?.value, "QwenDive 用法")
        }
    }

    func testChineseAppAliasMapping() {
        XCTAssertTrue(AppMapping.candidates(for: "记事本").names.contains("TextEdit"))
        XCTAssertTrue(AppMapping.candidates(for: "记事本").bundleIds.contains("com.apple.TextEdit"))
        XCTAssertTrue(AppMapping.candidates(for: "资源管理器").names.contains("Finder"))
        XCTAssertTrue(AppMapping.candidates(for: "文件管理器").names.contains("Finder"))
        XCTAssertTrue(AppMapping.candidates(for: "访达").names.contains("Finder"))
        XCTAssertTrue(AppMapping.candidates(for: "终端").names.contains("Terminal"))
        XCTAssertTrue(AppMapping.candidates(for: "设置").names.contains("System Settings"))
        XCTAssertTrue(AppMapping.candidates(for: "计算器").names.contains("Calculator"))
        XCTAssertTrue(AppMapping.candidates(for: "备忘录").names.contains("Notes"))
        XCTAssertTrue(AppMapping.candidates(for: "浏览器").names.contains("Safari"))
        XCTAssertTrue(AppMapping.candidates(for: "谷歌浏览器").names.contains("Google Chrome"))
        XCTAssertEqual(AppMapping.candidates(for: "TextEdit.app").names.first, "TextEdit")
    }

    private func makeBlueImage(width: Int, height: Int) -> CGImage? {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        ctx?.setFillColor(CGColor(red: 0.05, green: 0.1, blue: 0.95, alpha: 1))
        ctx?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx?.makeImage()
    }

    func testRedPenCompositingAndResizeIsStateless() throws {
        let baseImage = try XCTUnwrap(makeBlueImage(width: 320, height: 200))
        let stroke = InkStroke(points: [CGPoint(x: 40, y: 100), CGPoint(x: 160, y: 100)])
        let shotJPEG = try XCTUnwrap(ScreenCaptureHelper.renderJPEG(
            baseImage: baseImage,
            targetWidth: 640,
            targetHeight: 360,
            strokes: [stroke],
            screenSize: CGSize(width: 320, height: 200)
        ))
        XCTAssertEqual(shotJPEG.first, 0xFF)
        XCTAssertEqual(shotJPEG.dropFirst().first, 0xD8)

        let rep1 = try XCTUnwrap(NSBitmapImageRep(data: shotJPEG))
        XCTAssertEqual(rep1.pixelsWide, 640)
        XCTAssertEqual(rep1.pixelsHigh, 360)

        // Stroke at screen y=100 (half of 200) -> image row 180 (half of 360).
        // x between 80 and 320 -> test x=200.
        // JPEG 4:2:0 chroma subsampling softens thin red lines over blue, so compare stroke vs clean render at the same pixels.

        let farCorner = try XCTUnwrap(rep1.colorAt(x: 20, y: 20)?.usingColorSpace(.deviceRGB))
        var rf: CGFloat = 0, gf: CGFloat = 0, bf: CGFloat = 0, af: CGFloat = 0
        farCorner.getRed(&rf, green: &gf, blue: &bf, alpha: &af)
        XCTAssertGreaterThan(bf, 0.8, "untouched background stays blue")
        XCTAssertLessThan(rf, 0.2)

        // Render clean image without strokes: verifies no red ink and no state carry-over to next screenshot.
        let cleanJPEG = try XCTUnwrap(ScreenCaptureHelper.renderJPEG(
            baseImage: baseImage,
            targetWidth: 640,
            targetHeight: 360,
            strokes: [],
            screenSize: CGSize(width: 320, height: 200)
        ))
        let rep2 = try XCTUnwrap(NSBitmapImageRep(data: cleanJPEG))
        var maxRedDelta: CGFloat = 0
        var maxBlueDrop: CGFloat = 0
        for y in 174...186 {
            for x in 194...206 {
                guard let sc = rep1.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      let cc = rep2.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                var rs: CGFloat = 0, gs: CGFloat = 0, bs: CGFloat = 0, as1: CGFloat = 0
                var rc: CGFloat = 0, gc: CGFloat = 0, bc: CGFloat = 0, ac: CGFloat = 0
                sc.getRed(&rs, green: &gs, blue: &bs, alpha: &as1)
                cc.getRed(&rc, green: &gc, blue: &bc, alpha: &ac)
                maxRedDelta = max(maxRedDelta, rs - rc)
                maxBlueDrop = max(maxBlueDrop, bc - bs)
            }
        }
        XCTAssertGreaterThan(maxRedDelta, 0.4, "stroke must strongly raise red channel vs clean render")
        XCTAssertGreaterThan(maxBlueDrop, 0.3, "stroke must lower blue channel vs clean render")
        let cleanCenter = try XCTUnwrap(rep2.colorAt(x: 200, y: 180)?.usingColorSpace(.deviceRGB))
        var rCleanC: CGFloat = 0, gCleanC: CGFloat = 0, bCleanC: CGFloat = 0, aCleanC: CGFloat = 0
        cleanCenter.getRed(&rCleanC, green: &gCleanC, blue: &bCleanC, alpha: &aCleanC)
        XCTAssertLessThan(rCleanC, 0.2, "no leftover red ink on next screenshot")
        XCTAssertGreaterThan(bCleanC, 0.8)
    }

    func testAbortFlagAndWaitActionDoNotPostInputEvents() throws {
        let services = MacPlatformServices()
        let aborted = ExecAction(act: "click", x: 500, y: 500)
        XCTAssertThrowsError(try services.executeAction(aborted, abortFlag: { true })) { err in
            let ns = err as NSError
            XCTAssertEqual(ns.localizedDescription, "已中断")
        }

        // Safe: `wait` never posts mouse or keyboard events.
        let lowMs = ExecAction(act: "wait", ms: 10)
        let r1 = try services.executeAction(lowMs, abortFlag: { false })
        XCTAssertEqual(r1, "wait:40ms")

        let normal = ExecAction(act: "wait", ms: 50)
        let r2 = try services.executeAction(normal, abortFlag: { false })
        XCTAssertEqual(r2, "wait:50ms")
    }

    func testPermissionStatusesPreflightOnlyAndProtocolConformance() {
        let services: PlatformServices = MacPlatformServices()
        let statuses = services.permissionStatuses()
        XCTAssertEqual(statuses.count, 4)
        for kind in PermissionKind.allCases {
            XCTAssertNotNil(statuses[kind], "missing permission key \(kind)")
        }
        print("[QD-PERM] accessibility=\(statuses[.accessibility] ?? false) screenRecording=\(statuses[.screenRecording] ?? false) microphone=\(statuses[.microphone] ?? false) inputMonitoring=\(statuses[.inputMonitoring] ?? false)")

        let ctx = services.captureWindowContext(includeUIA: false)
        XCTAssertGreaterThan(ctx.screenW, 0)
        XCTAssertGreaterThan(ctx.screenH, 0)
        XCTAssertEqual(ctx.cursorXY.count, 2)
        XCTAssertLessThanOrEqual(ctx.openWindows.count, 14)
        XCTAssertFalse(ctx.foregroundTitle.contains(".exe"))
        XCTAssertEqual(ctx.platform, "macos")
        print("[QD-WINCTX] screen=\(ctx.screenW)x\(ctx.screenH) openWindows=\(ctx.openWindows.count) fgTitleLen=\(ctx.foregroundTitle.count)")
    }
}