import AppKit
import SwiftUI
import QwenDiveCore
import QwenDivePlatform

final class PermissionsViewModel: ObservableObject {
    @Published var statuses: [PermissionKind: Bool] = [:]
    private let platform: MacPlatformServices

    init(platform: MacPlatformServices) {
        self.platform = platform
        refresh()
    }

    func refresh() {
        statuses = platform.permissionStatuses()
    }

    func request(_ kind: PermissionKind) {
        platform.requestPermission(kind) { [weak self] _ in
            DispatchQueue.main.async {
                self?.refresh()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refresh()
        }
    }

    func openSettings(_ kind: PermissionKind) {
        platform.openPermissionSettings(kind)
    }
}

struct PermissionsView: View {
    @ObservedObject var model: PermissionsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 8) {
                ForEach(PermissionKind.allCases, id: \.self) { kind in
                    let granted = model.statuses[kind] ?? false
                    HStack(spacing: 12) {
                        Text(kind.displayName)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                        Text(granted ? "已授权" : "未授权")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(granted ? .green : .orange)
                            .frame(width: 52, alignment: .leading)
                        Spacer(minLength: 4)
                        Button("请求授权") { model.request(kind) }
                        Button("系统设置") { model.openSettings(kind) }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(NSColor.controlBackgroundColor)))
                }
            }

            Text("屏幕录制与辅助功能权限在首次授权后可能需要重启 App 才能生效。")
                .font(.system(size: 11))
                .foregroundColor(.secondary)

            HStack {
                Button("全部重新检测") { model.refresh() }
                Spacer()
            }
        }
        .padding(16)
    }
}

final class PermissionsWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let viewModel: PermissionsViewModel
    var onWindowClosed: (() -> Void)?
    private var hasCentered = false

    init(platform: MacPlatformServices) {
        let vm = PermissionsViewModel(platform: platform)
        viewModel = vm
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 370),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = "权限自检与设置"
        window.isReleasedWhenClosed = false
        let hosting = NSHostingController(rootView: PermissionsView(model: vm))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.contentMinSize = NSSize(width: 560, height: 340)
        window.minSize = NSSize(width: 560, height: 340)
        window.setContentSize(NSSize(width: 620, height: 360))
        window.animationBehavior = .none
        window.delegate = self
    }

    var isWindowVisible: Bool { window.isVisible }

    func showWindow() {
        viewModel.refresh()
        NSApp.setActivationPolicy(.regular)
        if !hasCentered {
            window.center()
            hasCentered = true
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.onWindowClosed?()
        }
    }
}
