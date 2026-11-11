import SwiftUI
import AppKit
import Combine

@main
struct TidyMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel
    @State private var didPresentInitialWindow = false
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.reviewCommands) private var reviewCommands

    init() {
        let repository: any Repository
        let storageIssue: String?
        do {
            repository = try FileBackedRepository()
            storageIssue = nil
        } catch {
            repository = InMemoryRepository()
            storageIssue = "无法保存整理记录，文件操作暂不可用。请检查可用空间和应用数据目录，重启后再试。"
        }
        _model = State(initialValue: AppModel(repository: repository, storageIssue: storageIssue, automaticallyBootstrap: !AppDelegate.isProbe))
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanel()
                .environment(model)
        } label: {
            Image(systemName: "tray")
                .accessibilityLabel("Tidy Mac 下载整理")
                .onAppear {
                    guard !didPresentInitialWindow,
                          !AppDelegate.isProbe else { return }
                    didPresentInitialWindow = true
                    openWindowFromNotification()
                }
                // 菜单栏标签始终存在；MenuBarExtra 的内容视图是懒加载的，
                // 因此把跨场景的窗口打开请求挂在这里。
                .onReceive(NotificationCenter.default.publisher(for: .tidymacOpenReviewWindow)) { _ in
                    openWindowFromNotification()
                }
                .onReceive(NotificationCenter.default.publisher(for: .tidymacAppBecameActive)) { _ in
                    Task { await model.resumeAfterActivation() }
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    Task { await model.resumeAfterActivation() }
                }
                .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
                    Task { await model.checkDuePrompts() }
                }
        }
        .menuBarExtraStyle(.window)

        Window("整理建议", id: WindowID.review) {
            ReviewWindow()
                .environment(model)
        }
        .defaultSize(width: 1_000, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("选择整理目录…") { DirectoryPicker.present(for: model) }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(model.isExecuting || model.isScanning)
                Button("重新扫描") { model.startScan() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.grant == nil || model.isScanning || model.isExecuting || model.settings.isPaused)
            }
            CommandGroup(after: .appSettings) {
                Button("设置…") { openWindow(id: WindowID.settings) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("整理") {
                Button("整理建议") { openWindowFromNotification() }
                    .keyboardShortcut("1", modifiers: .command)
                Button("整理记录") { openWindow(id: WindowID.history) }
                    .keyboardShortcut("2", modifiers: .command)
                Divider()
                Button("勾选可见文件") { reviewCommands?.selectAll() }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                    .disabled(reviewCommands?.hasVisibleItems != true)
                Button("切换当前文件勾选") { reviewCommands?.toggleCurrent() }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .disabled(reviewCommands?.canToggleCurrent != true)
                Button("清除文件勾选") { reviewCommands?.clear() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(reviewCommands?.hasSelection != true)
                Divider()
                Button(model.settings.isPaused ? "恢复持续维护" : "暂停持续维护") {
                    Task { await model.setPaused(!model.settings.isPaused) }
                }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .help) {
                Button("Tidy Mac 使用说明") { openWindow(id: WindowID.help) }
            }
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

        Window("使用说明", id: WindowID.help) {
            GettingStartedView()
        }
        .defaultSize(width: 580, height: 560)
    }

    private func openWindowFromNotification() {
        openWindow(id: WindowID.review)
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension Notification.Name {
    static let tidymacOpenReviewWindow = Notification.Name("TidyMac.openReviewWindow")
    static let tidymacAppBecameActive = Notification.Name("TidyMac.appBecameActive")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var isProbe: Bool {
        CommandLine.arguments.contains { argument in
            ["--tech-spike", "--dev-flow", "--model-probe", "--maintenance-probe", "--maintenance-flow"].contains(argument)
        }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        // M0 技术验证：在真实沙盒进程里跑一遍。
        // 注意：--model-probe 与 --maintenance-probe 是异步的，自行负责退出进程，
        // 不能在这里 terminate，否则会杀掉还没跑完的探测。
        if TechSpike.runIfRequested() {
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

    func applicationDidBecomeActive(_ notification: Notification) {
        // 补做到期检查：应用可能在后台错过了提醒时间点。
        NotificationCenter.default.post(name: .tidymacAppBecameActive, object: nil)
    }
}

/// 只有系统目录选择器返回用户选择后才创建授权；所有窗口共用同一入口。
@MainActor
enum DirectoryPicker {
    static func present(for model: AppModel) {
        guard !model.isExecuting, !model.isScanning else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.message = "选择要整理的目录。只检查顶层文件，移动前会请你确认。"
        panel.prompt = "选择并扫描"
        panel.directoryURL = model.grant.map { URL(fileURLWithPath: $0.displayPath) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                await model.authorize(url: url)
                model.startScan()
            }
        }
    }
}

struct GettingStartedView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("开始使用 Tidy Mac").font(.title2).accessibilityAddTraits(.isHeader)
                Text("下载后照常使用文件；需要收尾时，再确认归档或清理。")
                section("1. 选择目录", "按 ⌘O 选择下载目录，也可以先选专用测试目录。应用只检查顶层普通文件；文件夹、应用包和下载中的文件会跳过。")
                section("2. 查看并勾选", "点击文件查看详情，再点击左侧复选框勾选。方向键浏览列表，⌘⇧Return 切换当前文件勾选，⌘⇧A 勾选可见文件，⌘⇧D 清除勾选。搜索没有结果时可清除搜索或切换分类；切换搜索条件会清除勾选。")
                section("3. 确定去向", "用底部“归档类别”统一选择去向，再点“归档所选”。归档放入当前目录的“已归档”子目录，不释放磁盘空间。不同类别分批处理，重名不覆盖。")
                section("4. 查找与恢复", "按 ⌘2 打开整理记录，可查看实际位置并尝试恢复。文件已被外部修改、原位置重名或废纸篓清空后，可能无法恢复。")
                section("本地 AI", "在设置的数据与隐私中开启。系统模型未就绪时继续使用规则和手动分类；应用不会自动切换云端。可以稍后重新检查。")
                section("持续维护", "应用运行并获得目录授权后会在后台检查新文件。开启「自动整理」时，过了缓冲期的文件会按类型移入「文档」「软件」「图片」「音视频」「压缩包」，含私钥、证件、签证等敏感特征的移入「安全箱」。认不出的留在原地。用 ⌘⇧P 暂停或恢复；关闭窗口后仍在菜单栏运行，⌘Q 才会退出。通知和登录时启动默认关闭。")
                section("快捷键", "⌘O 选择目录　⌘R 扫描\n⌘1 整理建议　⌘2 整理记录\n⌘⇧A 勾选可见项　⌘⇧D 清除勾选\n⌘⇧Return 切换当前勾选\n⌘, 设置　⌘⇧P 暂停／恢复\n⌘Q 退出；使用说明位于帮助菜单")
                Text("当前为本机试用构建。登录项、通知投递、macOS 26 真机和正式分发仍需单独验证。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(24)
            .textSelection(.enabled)
        }
        .frame(minWidth: 480, minHeight: 420)
    }

    private func section(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
