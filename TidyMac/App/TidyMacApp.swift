import SwiftUI
import AppKit

@main
struct TidyMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel
    @State private var didPresentInitialWindow = false
    @Environment(\.openWindow) private var openWindow

    init() {
        let repository: any Repository
        do {
            repository = try FileBackedRepository()
        } catch {
            // 无法创建持久化文件时退回内存仓储，但明确告知用户记录不会保存。
            repository = InMemoryRepository()
        }
        _model = State(initialValue: AppModel(repository: repository))
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanel()
                .environment(model)
        } label: {
            Image(systemName: "tray")
                .onAppear {
                    guard !didPresentInitialWindow,
                          !CommandLine.arguments.contains("--tech-spike"),
                          !CommandLine.arguments.contains("--dev-flow") else { return }
                    didPresentInitialWindow = true
                    openWindowFromNotification()
                }
                // 菜单栏标签始终存在；MenuBarExtra 的内容视图是懒加载的，
                // 因此把跨场景的窗口打开请求挂在这里。
                .onReceive(NotificationCenter.default.publisher(for: .tidymacOpenReviewWindow)) { _ in
                    openWindowFromNotification()
                }
        }
        .menuBarExtraStyle(.window)

        Window("整理建议", id: WindowID.review) {
            ReviewWindow()
                .environment(model)
        }
        .defaultSize(width: 1_000, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        Window("整理记录", id: WindowID.history) {
            HistoryWindow()
                .environment(model)
        }
        .defaultSize(width: 720, height: 480)

        Window("设置", id: WindowID.settings) {
            SettingsWindow()
                .environment(model)
        }
        .windowResizability(.contentSize)
    }

    private func openWindowFromNotification() {
        openWindow(id: WindowID.review)
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension Notification.Name {
    static let tidymacOpenReviewWindow = Notification.Name("TidyMac.openReviewWindow")
}

final class AppDelegate: NSObject, NSApplicationDelegate {    func applicationDidFinishLaunching(_ notification: Notification) {
        // M0 技术验证：在真实沙盒进程里跑一遍。
        if TechSpike.runIfRequested() {
            NSApp.terminate(nil)
            return
        }

        // 开发流程验证：在真实沙盒里跑完整流程（需显式传目录）。
        // 它在完成后自行退出进程，因此这里不要再调用 terminate。
        if DevDriver.runIfRequested() {
            return
        }

        // 菜单栏应用不显示 Dock 图标（Info.plist 已设 LSUIElement）。
        NSApp.setActivationPolicy(.accessory)

        // 手动验收／截图用：直接打开整理窗口，省去点击菜单栏图标。
        // 只在显式传参时生效，不影响正常运行。
        if CommandLine.arguments.contains("--open-review") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: .tidymacOpenReviewWindow, object: nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NotificationCenter.default.post(name: .tidymacOpenReviewWindow, object: nil)
        return true
    }
}
