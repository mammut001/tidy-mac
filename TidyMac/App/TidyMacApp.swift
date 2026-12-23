import SwiftUI
import AppKit
import Combine
import UserNotifications

@main
struct TidyMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel
    /// 开发者空间清理：与下载目录的状态分开。
    @State private var devCleanup: DevCleanupModel
    /// 清理窗口的概览：磁盘容量、空间分布、定时检查。
    @State private var overview: CleanupOverviewModel
    /// AI 会话（Claude Code、Codex 的对话记录）。
    @State private var agentSessions: AgentSessionsModel
    @State private var worktrees: WorktreesModel
    @State private var tempFiles: TempFilesModel
    @State private var didPresentInitialWindow = false
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.reviewCommands) private var reviewCommands

    init() {
        if RuntimeEnvironment.isIsolated {
            // 测试宿主：绝不读取真实状态文件、真实授权目录或真实设置，也不启动扫描与监视。
            let homeAccess = NeverHomeDevRootAccess()
            let isolatedModel = AppModel(
                repository: InMemoryRepository(),
                homeAccess: homeAccess,
                settingsStore: InMemorySettingsStore(),
                watcher: ManualDirectoryWatcher(),
                loginItems: NoopLoginItems(),
                notifications: SilentNotifications(),
                automaticallyBootstrap: false
            )
            _model = State(initialValue: isolatedModel)
            let cleanup = Self.makeCleanupModels(app: isolatedModel, access: homeAccess)
            _devCleanup = State(initialValue: cleanup.dev)
            _overview = State(initialValue: cleanup.overview)
            _agentSessions = State(initialValue: cleanup.sessions)
            _worktrees = State(initialValue: cleanup.worktrees)
            _tempFiles = State(initialValue: cleanup.tempFiles)
            return
        }

        // 同一个应用只运行一份。两份进程共用同一个状态文件，各自从启动时的缓存整文件改写，
        // 后写的会悄悄丢掉另一份的操作记录与日志；还会对同一目录重复整理。
        // （例如 Finder 里双击了另一份构建出来的副本，bundle ID 相同。）
        // 从只有中文的旧版升级：保持中文界面（系统是英文也不突然换语言）。必须在读任何界面文字之前。
        if !AppDelegate.isProbe {
            InterfaceLanguage.migrateFromChineseOnlyVersion()
        }
        // 记下本次启动实际生效的语言：设置里改语言后界面要重启才变，靠它判断要不要提示重启。
        InterfaceLanguage.recordLaunch()

        // 换界面语言后的重新启动：先等旧的那一份退出，再做「只运行一份」的检查。
        if ProcessInfo.processInfo.arguments.contains(SingleInstance.relaunchArgument) {
            SingleInstance.waitForOtherInstancesToExit(timeout: 10)
        }
        if !AppDelegate.isProbe, SingleInstance.anotherInstanceIsRunning() {
            SingleInstance.activateExistingAndExit()
        }

        let repository: any Repository
        let storageIssue: String?
        var startupNotice: String?
        do {
            let fileBacked = try FileBackedRepository()
            repository = fileBacked
            // 状态文件无法读取时会从空白状态开始；必须告诉用户，不能悄悄丢掉历史。
            startupNotice = fileBacked.loadNotice
            // 读不出又没能备份：只读运行，不能执行任何会写记录的文件操作。
            storageIssue = fileBacked.isReadOnly ? fileBacked.loadNotice : nil
        } catch {
            repository = InMemoryRepository()
            storageIssue = String(localized: "无法保存整理记录，文件操作暂不可用。请检查可用空间和应用数据目录，重启后再试。")
        }
        let homeAccess = BookmarkDevRootAccess()
        let appModel = AppModel(
            repository: repository,
            homeAccess: homeAccess,
            storageIssue: storageIssue,
            startupNotice: startupNotice,
            automaticallyBootstrap: !AppDelegate.isProbe
        )
        _model = State(initialValue: appModel)
        let cleanup = Self.makeCleanupModels(app: appModel, access: homeAccess)
        _devCleanup = State(initialValue: cleanup.dev)
        _overview = State(initialValue: cleanup.overview)
        _agentSessions = State(initialValue: cleanup.sessions)
        _worktrees = State(initialValue: cleanup.worktrees)
        _tempFiles = State(initialValue: cleanup.tempFiles)
        // 自动更新只在空闲时安装：扫描、自动整理、撤销和核对记录、任何一种清理进行中都不打断。
        UpdateController.isAppBusy = { [weak appModel] in
            CleanupActivity.isBusy || (appModel?.isBusyForRestart ?? false)
        }
        // 退出只挡住真正会动文件的操作（清理、整理、归档、恢复），普通扫描和启动检查不挡。
        AppDelegate.isMovingFiles = { [weak appModel] in
            appModel?.isExecuting ?? false
        }
        if !AppDelegate.isProbe {
            BackgroundWake.start(for: appModel)
            // 整理搬动了文件：在屏幕右上角用动画告诉你搬去了哪（设置里可关）。
            appModel.onMovesCompleted = { [weak appModel] batch in
                guard let appModel, appModel.settings.showMoveToast else { return }
                MoveToastPresenter.shared.show(batch, model: appModel)
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanel()
                .environment(model)
                .environment(devCleanup)
                .environment(overview)
        } label: {
            let iconState = MenuBarIconState.from(model)
            Image(systemName: iconState.systemImage)
                .accessibilityLabel(iconState.accessibilityLabel)
                .onAppear {
                    guard !didPresentInitialWindow,
                          !AppDelegate.isProbe,
                          !RuntimeEnvironment.isIsolated else { return }
                    didPresentInitialWindow = true
                    Task {
                        await model.waitUntilBootstrapped()
                        guard InitialWindowPolicy.shouldOpenMainWindow(
                            launchedAsLoginItem: AppDelegate.launchedAsLoginItem,
                            launchedAfterAutoUpdate: AppDelegate.launchedAfterAutoUpdate,
                            hasGrant: model.grant != nil,
                            grantIsActive: model.grant?.status == .active,
                            hasUrgentIssue: model.hasUrgentStartupIssue
                        ) else { return }
                        openWindowFromNotification()
                    }
                }
                // 菜单栏标签始终存在；MenuBarExtra 的内容视图是懒加载的，
                // 因此把跨场景的窗口打开请求挂在这里。
                .onReceive(NotificationCenter.default.publisher(for: .tidymacOpenReviewWindow)) { _ in
                    MainWindowRouter.shared.showReview()
                    openWindowFromNotification()
                }
                .onReceive(NotificationCenter.default.publisher(for: .tidymacReopenMainWindow)) { _ in
                    // 重新打开应用只把主窗口带到前面，留在原来的页（不丢清理页上的勾选）。
                    openWindowFromNotification()
                }
                .onReceive(NotificationCenter.default.publisher(for: .tidymacOpenCleanup)) { _ in
                    openCleanup()
                }
                .onReceive(NotificationCenter.default.publisher(for: .tidymacOpenWhereabouts)) { _ in
                    openWindow(id: WindowID.whereabouts)
                    NSApp.activate(ignoringOtherApps: true)
                }
                .onReceive(NotificationCenter.default.publisher(for: .tidymacAppBecameActive)) { _ in
                    Task { await model.resumeAfterActivation() }
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    Task { await model.resumeAfterActivation() }
                }
                .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
                    Task {
                        await model.checkDuePrompts()
                        // 到点重检：文件的「等待时间」到了就重新扫描并整理，不必等下一个文件事件。
                        model.runScheduledScanIfNeeded()
                        // 定时检查能腾出多少空间（只读；设置在清理窗口的概览里）。
                        if !RuntimeEnvironment.isIsolated, !AppDelegate.isProbe, !model.settings.isPaused {
                            await overview.runScheduledCheckIfDue()
                        }
                    }
                }
        }
        .menuBarExtraStyle(.window)

        Window("整理建议", id: WindowID.review) {
            ReviewWindow()
                .environment(model)
                .environment(devCleanup)
                .environment(overview)
                .environment(agentSessions)
                .environment(worktrees)
                .environment(tempFiles)
        }
        .defaultSize(width: 1_000, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("选择整理目录…") { DirectoryPicker.present(for: model) }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(model.isExecuting || model.isScanning)
                Button("重新扫描") { model.startScan(userInitiated: true) }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!model.canStartScan)
            }
            CommandGroup(after: .appSettings) {
                Button("设置…") { openWindow(id: WindowID.settings) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("整理") {
                Button("整理建议") {
                    // 和菜单栏「查看整理建议」一致：主窗口停在清理页时也要切回来。
                    MainWindowRouter.shared.showReview()
                    openWindowFromNotification()
                }
                    .keyboardShortcut("1", modifiers: .command)
                Button("整理记录") { openWindow(id: WindowID.history) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("文件去向") { openWindow(id: WindowID.whereabouts) }
                    .keyboardShortcut("3", modifiers: .command)
                Button("清理…") { openCleanup() }
                    .keyboardShortcut("4", modifiers: .command)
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

        Window("文件去向", id: WindowID.whereabouts) {
            WhereaboutsWindow()
                .environment(model)
        }
        .defaultSize(width: 620, height: 680)

        Window("设置", id: WindowID.settings) {
            SettingsWindow()
                .environment(model)
                .environment(devCleanup)
        }
        .defaultSize(width: 800, height: 660)
        .windowResizability(.contentMinSize)

        Window("使用说明", id: WindowID.help) {
            GettingStartedView()
        }
        .defaultSize(width: 580, height: 560)
    }

    @MainActor
    private static func makeCleanupModels(app model: AppModel, access: any DevRootAccessing)
        -> (dev: DevCleanupModel, overview: CleanupOverviewModel, sessions: AgentSessionsModel,
            worktrees: WorktreesModel, tempFiles: TempFilesModel) {
        let dev = DevCleanupModel(access: access)
        // 清理页授权个人文件夹后：若当前整理目录处于失效状态，自动尝试用 ~ 授权恢复并重新监视。
        dev.onHomeGranted = { [weak model] in
            guard let model else { return }
            Task { @MainActor in
                await model.retryAccessIfNeeded()
            }
        }
        // 目录选择窗口共用清理页的个人文件夹授权入口：授权一成功窗口就继续，扫描在后台做。
        model.requestHomeAccess = { [weak dev] in
            guard let dev else { return false }
            guard dev.requestHomeGrantOnly(notifyApp: false) else { return false }
            Task { @MainActor in
                await dev.scan(requireFresh: true)
            }
            return true
        }
        let sessions = AgentSessionsModel(access: dev.rootAccess)
        let worktrees = WorktreesModel(access: dev.rootAccess)
        let tempFiles = TempFilesModel(homeAccess: dev.rootAccess)
        let simulators = SimulatorsModel(access: dev.rootAccess)
        let artifacts = ProjectArtifactsModel(access: dev.rootAccess)
        let overview = CleanupOverviewModel(
            dev: dev,
            sessions: sessions,
            worktrees: worktrees,
            tempFiles: tempFiles,
            simulators: simulators,
            artifacts: artifacts,
            scanDownloads: { [weak model] priority in await model?.scanForCleanup(priority: priority) },
            // 概览的「已移到废纸篓、还没清空」要算所有目录的记录：换过目录、移除授权后，
            // 旧目录移进废纸篓的文件还在那里占着空间。历史与恢复仍只看当前目录（AppModel.records）。
            downloadRecords: { [weak model] in model?.trashEstimateRecords ?? [] },
            isPaused: { [weak model] in model?.settings.isPaused ?? false }
        )
        // 移除个人文件夹授权后：立刻清空依赖它的各页旧结果，让概览的旧检查失效，并重新扫描开发者空间。
        dev.onHomeRevoked = { [weak dev, weak sessions, weak worktrees, weak simulators, weak artifacts, weak overview] in
            sessions?.clearResults()
            worktrees?.clearResults()
            simulators?.clearResults()
            artifacts?.clearResults()
            overview?.homeAccessRevoked()
            guard let dev else { return }
            Task { @MainActor in
                await dev.scan(requireFresh: true)
            }
        }
        // 暂停时停掉概览里已经跑起来的定时检查：菜单栏、面板、设置三处都走 setPaused，挂在这里都覆盖到。
        model.onPaused = { [weak overview] in overview?.cancelScheduledCheck() }
        return (dev, overview, sessions, worktrees, tempFiles)
    }

    /// 清理在主窗口里：切到「清理 › 概览」并打开主窗口。
    private func openCleanup(_ scope: CleanupWindow.CleanupScope = .overview) {
        MainWindowRouter.shared.showCleanup(scope)
        openWindowFromNotification()
    }

    private func openWindowFromNotification() {
        openWindow(id: WindowID.review)
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension Notification.Name {
    static let tidymacOpenReviewWindow = Notification.Name("TidyMac.openReviewWindow")
    static let tidymacReopenMainWindow = Notification.Name("TidyMac.reopenMainWindow")
    static let tidymacOpenCleanup = Notification.Name("TidyMac.openCleanup")
    static let tidymacAppBecameActive = Notification.Name("TidyMac.appBecameActive")
}

/// 启动后是否自动打开主窗口（纯逻辑，方便单测）。
enum InitialWindowPolicy {
    static let postAutoUpdateLaunchKey = "TidyMac.PostAutoUpdateLaunch.v1"

    /// 只有「登录时启动」或「自动更新后重启」才默认留在菜单栏不弹窗；
    /// 但还没选过整理目录、授权失效或有必须马上处理的问题时，仍然打开窗口。
    static func shouldOpenMainWindow(
        launchedAsLoginItem: Bool,
        launchedAfterAutoUpdate: Bool,
        hasGrant: Bool,
        grantIsActive: Bool,
        hasUrgentIssue: Bool
    ) -> Bool {
        if !hasGrant || !grantIsActive || hasUrgentIssue {
            return true
        }
        return !launchedAsLoginItem && !launchedAfterAutoUpdate
    }

    /// 检查启动 Apple Event 是否来自登录项启动。
    ///
    /// 系统两种写法都用过：早期的把 `keyAELaunchedAsLogInItem` 当关键字塞一个布尔参数，
    /// 现在常见的是把它作为 `kAEOpenApplication` 事件里 `keyAEPropData` 参数的枚举值。任一种成立就算。
    static func isLoginItemLaunchEvent(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == AEEventID(kAEOpenApplication) else { return false }
        let loginItemCode = AEKeyword(keyAELaunchedAsLogInItem)
        if event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem))?.booleanValue == true {
            return true
        }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == loginItemCode
    }

    /// 自动更新（非用户手动点击）开始安装时写一次性标记。
    static func markAutoUpdateInstallStarting(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: postAutoUpdateLaunchKey)
    }

    /// 启动时读取并立即清除「自动更新后重启」的一次性标记。
    static func consumePostAutoUpdateLaunch(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.bool(forKey: postAutoUpdateLaunchKey) else { return false }
        defaults.removeObject(forKey: postAutoUpdateLaunchKey)
        return true
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// 只在 `applicationDidFinishLaunching` 里写、在菜单栏标签出现时读，都在主线程。
    @MainActor static var launchedAsLoginItem = false
    @MainActor static var launchedAfterAutoUpdate = false

    static var isProbe: Bool {
        #if DEV_TOOLS
        CommandLine.arguments.contains { argument in
            ["--tech-spike", "--dev-flow", "--model-probe", "--maintenance-probe", "--maintenance-flow",
             "--autosort-demo", "--fm-spike", "--cleanup-probe"].contains(argument)
        }
        #else
        false
        #endif
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 判断本次启动是否为登录项启动或自动更新后重启（一次性标记立刻清掉）。
        if !RuntimeEnvironment.isIsolated, !Self.isProbe {
            Self.launchedAsLoginItem = InitialWindowPolicy.isLoginItemLaunchEvent(
                NSAppleEventManager.shared().currentAppleEvent
            )
            Self.launchedAfterAutoUpdate = InitialWindowPolicy.consumePostAutoUpdateLaunch()
        }
        // 摘要通知点击要切回「整理建议」页；隔离测试宿主和探针不碰系统通知中心。
        // 必须在 applicationDidFinishLaunching 返回前设置，点击通知冷启动应用时才能收到回调。
        if !RuntimeEnvironment.isIsolated, !Self.isProbe {
            UNUserNotificationCenter.current().delegate = self
        }
        // 开发／验收探针只存在于定义了 DEV_TOOLS 的构建里（Debug）。
        // 用户用的试用包不含这些代码，也不认这些命令行开关。
        #if DEV_TOOLS
        // M0 技术验证：在真实沙盒进程里跑一遍。
        // 注意：--model-probe 与 --maintenance-probe 是异步的，自行负责退出进程，
        // 不能在这里 terminate，否则会杀掉还没跑完的探测。
        if TechSpike.runIfRequested() {
            return
        }
        if CleanupProbe.runIfRequested() {
            return
        }

        // 开发流程验证：在真实沙盒里跑完整流程（需显式传目录）。
        // 它在完成后自行退出进程，因此这里不要再调用 terminate。
        if DevDriver.runIfRequested() {
            return
        }


        if CommandLine.arguments.contains("--toast-demo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                MoveToastPresenter.shared.showDemo()
            }
        }
        #endif

        // 菜单栏应用不显示 Dock 图标（Info.plist 已设 LSUIElement）。
        NSApp.setActivationPolicy(.accessory)

        // 界面固定深色：窗口标题栏、面板和系统控件都要跟着深色，才不会和画布脱节。
        NSApp.appearance = NSAppearance(named: .darkAqua)

        // 应用内更新：启动时就创建，定时检查才会按计划进行（面板没打开过也一样）。
        // 测试宿主、开发探针和没有发布公钥的本地试用包里它什么都不做。
        _ = UpdateController.shared

        // 手动验收／截图用：直接打开整理窗口，省去点击菜单栏图标。
        // 只在显式传参时生效，不影响正常运行。
        if CommandLine.arguments.contains("--open-review") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: .tidymacOpenReviewWindow, object: nil)
            }
        }
        if CommandLine.arguments.contains("--open-cleanup") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                NotificationCenter.default.post(name: .tidymacOpenCleanup, object: nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 整理、归档、废纸篓或恢复批次是否正在执行（由 TidyMacApp.init 接上，不放进全局 CleanupActivity）。
    @MainActor static var isMovingFiles: @MainActor () -> Bool = { false }

    /// 退出请求的答复：清理、整理或恢复还在进行就先挡下。
    @MainActor func terminateReply(warn: @MainActor () -> Void = CleanupActivity.presentQuitBlockedAlert) -> NSApplication.TerminateReply {
        CleanupActivity.terminateReply(isBusy: CleanupActivity.isBusy || Self.isMovingFiles(), warn: warn)
    }

    /// 清理、整理或恢复还在进行就不退出（菜单栏的「退出」和 ⌘Q 都走这里）。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminateReply()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 重新打开应用只把主窗口带到前面，留在原来的页；切回整理建议留给 ⌘1、「查看整理建议」和通知点击。
        NotificationCenter.default.post(name: .tidymacReopenMainWindow, object: nil)
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // 补做到期检查：应用可能在后台错过了提醒时间点。
        NotificationCenter.default.post(name: .tidymacAppBecameActive, object: nil)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(Self.presentationOptions(for: notification.request.identifier))
    }

    nonisolated static func presentationOptions(for identifier: String) -> UNNotificationPresentationOptions {
        identifier.hasPrefix("tidymac.digest.") ? [.banner, .list] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let identifier = response.notification.request.identifier
        let actionIdentifier = response.actionIdentifier
        Task { @MainActor in
            _ = Self.handleNotificationClick(identifier: identifier, actionIdentifier: actionIdentifier)
            completionHandler()
        }
    }

    /// 摘要通知点击：先把请求记进路由器（冷启动时菜单栏标签还没挂上也不会丢），再发通知打开主窗口。
    @MainActor
    @discardableResult
    static func handleNotificationClick(
        identifier: String,
        actionIdentifier: String = UNNotificationDefaultActionIdentifier,
        router: MainWindowRouter? = nil,
        notificationCenter: NotificationCenter = .default
    ) -> Bool {
        guard actionIdentifier == UNNotificationDefaultActionIdentifier,
              identifier.hasPrefix("tidymac.digest.") else { return false }
        (router ?? .shared).showReview()
        notificationCenter.post(name: .tidymacOpenReviewWindow, object: nil)
        return true
    }
}

/// 目录选择入口：优先在应用内展示个人文件夹里的目录；未授权或用户选择其他位置时可退回系统选择窗口。
@MainActor
enum DirectoryPicker {
    // 系统选择面板由独立进程显示，不能依赖应用容器内的临时目录。
    private static let emptyStartDirectory = URL(fileURLWithPath: "/private/var/empty", isDirectory: true)

    private static var activePanel: NSOpenPanel?
    private static var activeWindow: NSWindow?
    private static var activePicker: OrganizeFolderPickerModel?
    private static var activeWindowDelegate: PickerWindowDelegate?

    private final class PickerWindowDelegate: NSObject, NSWindowDelegate {
        let onBecomeKey: @MainActor (NSWindow) -> Void
        let onClose: @MainActor (NSWindow) -> Void
        init(
            onBecomeKey: @escaping @MainActor (NSWindow) -> Void,
            onClose: @escaping @MainActor (NSWindow) -> Void
        ) {
            self.onBecomeKey = onBecomeKey
            self.onClose = onClose
        }
        func windowDidBecomeKey(_ notification: Notification) {
            guard let window = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated { onBecomeKey(window) }
        }
        func windowWillClose(_ notification: Notification) {
            guard let window = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated { onClose(window) }
        }
    }

    private static func closeActiveWindow() {
        let window = activeWindow
        activeWindow = nil
        activePicker = nil
        activeWindowDelegate = nil
        window?.delegate = nil
        window?.close()
    }

    /// 打开应用内的目录选择窗口；同时只开一个，再次调用就把它带到前面。
    static func present(for model: AppModel) {
        if let existing = activeWindow {
            if activePicker?.isProcessing != true {
                activePicker?.refresh()
            }
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            return
        }
        if let existing = activePanel {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            return
        }
        guard !model.isExecuting else { return }

        let picker = OrganizeFolderPickerModel(
            homeAccess: model.homeAccess,
            currentGrantPath: model.grant?.displayPath,
            requestHome: { model.requestHomeAccess?() ?? false },
            authorizeFolder: { url in await model.authorizeInsideHome(url: url) },
            isBusy: { model.isExecuting },
            consentText: { url in consentStatement(for: url, model: model) },
            onAuthorized: { model.startScan() },
            onFallbackToSystemPanel: { reason in
                if let reason {
                    let alert = NSAlert()
                    alert.messageText = String(localized: "无法直接授权这个文件夹")
                    alert.informativeText = reason
                    alert.addButton(withTitle: String(localized: "好", comment: "Alert button"))
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
                presentSystemPanel(for: model)
            },
            onClose: { closeActiveWindow() }
        )

        let hosting = NSHostingController(rootView: OrganizeFolderPickerView(picker: picker))
        let window = NSPanel(contentViewController: hosting)
        window.title = String(localized: "选择整理目录")
        window.styleMask = [.titled, .closable]
        window.isFloatingPanel = false
        window.hidesOnDeactivate = false
        window.level = .normal
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let delegate = PickerWindowDelegate(
            onBecomeKey: { keyWindow in
                guard activeWindow === keyWindow, activePicker?.isProcessing != true else { return }
                activePicker?.refresh()
            },
            onClose: { closedWindow in
                guard activeWindow === closedWindow else { return }
                activeWindow = nil
                activePicker = nil
                activeWindowDelegate = nil
            }
        )
        window.delegate = delegate
        activeWindow = window
        activePicker = picker
        activeWindowDelegate = delegate
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// 「重新授权」按钮的检查结果。
    enum ReauthorizeOutcome: Equatable {
        case ignored
        case rescanned
        case permissionDenied
        case openedPicker
    }

    /// 「重新授权」按钮统一入口：先用个人文件夹授权尝试自动恢复；
    /// 恢复后若系统仍拒绝列目录，说明被「文件与文件夹」权限拦截，提醒用户并退回系统选择面板。
    static func reauthorize(for model: AppModel) {
        guard !model.isExecuting, !model.isScanning else { return }
        Task { @MainActor in
            await performReauthorize(for: model)
        }
    }

    /// 供「重新授权」与测试共用：返回结果便于直接断言分支，不依赖固定等待。
    @discardableResult
    static func performReauthorize(
        for model: AppModel,
        isPermissionDenied: @escaping @Sendable (URL) -> Bool = { FileInspection.isPermissionDeniedListing(at: $0) },
        presentPermissionDenied: (@MainActor (String) -> Void)? = nil,
        presentPicker: (@MainActor () -> Void)? = nil
    ) async -> ReauthorizeOutcome {
        guard !model.isExecuting, !model.isScanning else { return .ignored }
        if await model.recoverGrantFromHome() {
            guard let recovered = model.grant else {
                (presentPicker ?? { present(for: model) })()
                return .openedPicker
            }
            let denied = await isRecoveredGrantListingDenied(
                recovered,
                access: model.access,
                isPermissionDenied: isPermissionDenied
            )
            guard !model.isExecuting, !model.isScanning, model.grant?.id == recovered.id else {
                return .ignored
            }
            if denied {
                if let presentPermissionDenied {
                    presentPermissionDenied(recovered.displayPath)
                } else {
                    presentPermissionDeniedAlert(for: recovered.displayPath)
                    presentSystemPanel(for: model)
                }
                return .permissionDenied
            }
            model.startScan(userInitiated: true, allowHomeRecovery: false)
            return .rescanned
        }
        (presentPicker ?? { present(for: model) })()
        return .openedPicker
    }

    private static func isRecoveredGrantListingDenied(
        _ grant: DirectoryGrant,
        access: any DirectoryAccessing,
        isPermissionDenied: @escaping @Sendable (URL) -> Bool
    ) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard let session = try? access.beginAccess(grant: grant) else {
                return false
            }
            defer { session.end() }
            return isPermissionDenied(session.rootURL)
        }.value
    }

    static func permissionDeniedAlertContent(for path: String) -> (message: String, detail: String) {
        (
            message: String(localized: "没有权限读取这个文件夹"),
            detail: String(localized: "没有权限读取 \(path)。请到「系统设置 › 隐私与安全性 › 文件与文件夹」里允许 Tidy Mac 访问，或在接下来的窗口里直接选择它。")
        )
    }

    private static func presentPermissionDeniedAlert(for path: String) {
        let content = permissionDeniedAlertContent(for: path)
        let alert = NSAlert()
        alert.messageText = content.message
        alert.informativeText = content.detail
        alert.addButton(withTitle: String(localized: "好", comment: "Alert button"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// 原来的系统文件夹选择窗口逻辑（含二次确认），供退回或选其他文件夹时使用。
    static func presentSystemPanel(for model: AppModel) {
        if let existing = activePanel {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            return
        }
        guard !model.isExecuting else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.message = String(localized: "选择要整理的目录。只检查顶层文件。手动整理会先请你确认；「自动整理」需要你另外开启，开启前会先给你看预览。")
        if model.grant == nil {
            panel.message = (panel.message ?? "") + "\n\n"
                + String(localized: "为防误触，面板默认打开的是空目录，请在左侧选择你要整理的目录。")
        }
        panel.prompt = String(localized: "选择并扫描")
        // 已有授权就回到那个目录；还没有授权时打开系统空目录，而不是真实「下载」。
        // 面板默认落在下载目录时，一次误触「选择并扫描」就会把真实下载目录授权出去。
        panel.directoryURL = model.grant.map { URL(fileURLWithPath: $0.displayPath) }
            ?? emptyStartDirectory
        activePanel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            Task { @MainActor in
                if activePanel === panel {
                    activePanel = nil
                }
                guard response == .OK, let url = panel.url else { return }
                guard url.resolvingSymlinksInPath().path != emptyStartDirectory.resolvingSymlinksInPath().path
                else { return }
                guard confirmDirectory(url, model: model) else { return }
                await model.authorize(url: url)
                model.startScan()
            }
        }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            guard activePanel === panel else { return }
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
        }
    }

    /// 选中目录后再确认一次：面板的默认位置和误触都可能把不想要的目录交出去，
    /// 而授权一旦建立，app 就能读写那个目录。
    ///
    /// 文案按状态选：这个目录的自动整理同意会沿用下来时，说清「会直接移动」，
    /// 而不是说「移动任何文件前都会先问你」——那种情况下扫描完就会自动整理，不再询问。
    private static func confirmDirectory(_ url: URL, model: AppModel) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "将整理这个目录？")
        alert.informativeText = url.path + "\n\n" + consentStatement(for: url, model: model)
        alert.addButton(withTitle: String(localized: "开始扫描"))
        alert.addButton(withTitle: String(localized: "取消"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 确认框里的那句承诺。自动整理的同意会为这个目录沿用下来时不能再说「移动前都会先问」：
    /// 扫描后符合条件的文件会直接移入分类文件夹，那正是用户决定是否授权的那一刻。
    static func consentStatement(for url: URL, model: AppModel) -> String {
        if model.autoSortConsentSurvives(for: url) {
            return String(localized: "Tidy Mac 只读取顶层文件；你已经为这个目录开启自动整理，扫描后符合条件的文件会直接移入对应文件夹，不再逐个询问。")
        }
        return String(localized: "Tidy Mac 只读取顶层文件；移动任何文件前都会先问你。")
    }
}

/// 单实例保护。
enum SingleInstance {
    /// 换语言后自己重新启动时带上的参数（见 `InterfaceLanguage.relaunch`）。
    static let relaunchArgument = "--tidymac-relaunch"

    static func waitForOtherInstancesToExit(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while anotherInstanceIsRunning(), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    static func anotherInstanceIsRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.processIdentifier != me && !$0.isTerminated }
    }

    /// 把已在运行的那一份带到前面（打开整理窗口），然后安静地退出这一份。
    /// 这时还没有读写任何状态，也没有开始监视目录。
    static func activateExistingAndExit() -> Never {
        if let bundleID = Bundle.main.bundleIdentifier {
            let me = ProcessInfo.processInfo.processIdentifier
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first { $0.processIdentifier != me }?
                .activate()
        }
        exit(0)
    }
}

/// 无人使用时的后台唤醒。
///
/// 菜单栏应用没有可见窗口时，macOS 的 App Nap 会合并、拖延进程内的定时器，
/// 「到点重检」只靠 60 秒的 Timer 在你离开电脑期间可能被拖得很晚。
/// `NSBackgroundActivityScheduler` 是系统认可的做法：由系统挑省电的时机唤醒、对 App Nap 友好。
/// 它与菜单栏的 60 秒定时器互为补充，调用的是同一个幂等的检查（没到点就什么也不做）。
///
/// 局限：Mac 睡眠（合盖、系统休眠）期间任何进程内机制都无法运行；醒来后会立刻补上。
@MainActor
enum BackgroundWake {
    private static var scheduler: NSBackgroundActivityScheduler?

    static func start(for model: AppModel) {
        guard scheduler == nil else { return }
        let scheduler = NSBackgroundActivityScheduler(identifier: "com.example.TidyMac.scheduled-scan")
        scheduler.repeats = true
        scheduler.interval = 5 * 60
        scheduler.tolerance = 3 * 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { completion in
            Task { @MainActor in
                model.runScheduledScanIfNeeded()
                completion(.finished)
            }
        }
        Self.scheduler = scheduler
    }
}

/// 开启自动整理前的确认。
///
/// 自动整理会在没有逐次确认的情况下移动文件，所以必须由用户明确开启，
/// 并且开启前先看到「会立刻移动什么」。用系统警告框：菜单栏面板里的 sheet 不稳定。
@MainActor
enum AutoSortConsent {
    private static var isPresenting = false

    private static func presentMissingGrantAlert() {
        let alert = NSAlert()
        alert.messageText = String(localized: "先选择要整理的目录")
        alert.informativeText = String(localized: "自动整理只对你选定的目录生效。按 ⌘O 选择目录后，会先给你看预览，再决定是否开启。")
        alert.addButton(withTitle: String(localized: "好", comment: "Alert button"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// 询问并在用户同意后开启。返回是否已开启。
    @discardableResult
    static func requestEnable(for model: AppModel) async -> Bool {
        guard !isPresenting else { return false }
        isPresenting = true
        defer { isPresenting = false }

        guard let grant = model.grant, grant.status == .active else {
            presentMissingGrantAlert()
            return false
        }
        // 预览必须基于当前目录一次已完成的扫描，否则可能说「不会移动任何东西」，确认后却搬走整批积压。
        switch await model.prepareAutoSortPreview() {
        case .ready:
            break
        case .paused:
            let alert = NSAlert()
            alert.messageText = String(localized: "维护已暂停")
            alert.informativeText = String(localized: "请先恢复维护（⌘⇧P），再开启自动整理。")
            alert.addButton(withTitle: String(localized: "好", comment: "Alert button"))
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return false
        case .scanIncomplete:
            let alert = NSAlert()
            alert.messageText = String(localized: "还没扫描完")
            alert.informativeText = String(localized: "这个目录还没有完成一次扫描，暂时无法预览会移动什么。请稍后再试。")
            alert.addButton(withTitle: String(localized: "好", comment: "Alert button"))
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return false
        case .noActiveGrant:
            presentMissingGrantAlert()
            return false
        }
        let preview = model.autoSortPreview
        let delay = AppSettings.delayText(minutes: model.settings.autoSortDelayMinutes)

        var lines: [String] = [
            String(localized: "开启后，下载的文件在最后修改、且进入目录都超过 \(delay)后，会按类型移入「文档」「软件」「图片」「音视频」「压缩包」。疑似私钥、密码导出、证件、签证和出入境材料（含行程单、录取通知、在职证明）、银行与税务记录、医疗记录移入「安全箱」（只是单独的文件夹，没有加密）。认不出类型的留在原地。", comment: "%@ is a wait duration such as 1 hour"),
            String(localized: "只移动、不删除；重名时在文件名后加「 (2)」，不会覆盖。通常可以在「整理记录」里移回原位置；文件被移走或废纸篓清空后不能。"),
        ]
        if preview.movableNowCount > 0 {
            lines.append(String(localized: "现在就有 \(preview.movableNowCount) 个文件符合条件，开启后会立刻移动：\(preview.movableSummary)。"))
        }
        if preview.reclassifiedCount > 0 {
            // 这些文件不在顶层，`movableNowCount` 看不到它们，但开启时同样会被立刻搬走。
            lines.append(String(localized: "分类文件夹里另有 \(preview.reclassifiedCount) 个文件名看起来像私钥、证件或密码导出，开启后会立刻移入「安全箱」。", comment: "The files already sit in category folders and will be moved to Safe Box as soon as auto-sort is turned on"))
        }
        if preview.immediateMoveCount == 0 {
            lines.append(String(localized: "现在没有符合条件的文件，不会立刻移动任何东西。"))
        }
        if preview.waitingCount > 0 {
            lines.append(String(localized: "另有 \(preview.waitingCount) 个文件还在等待时间，到点后自动整理。"))
        }

        if !model.topLevelFolderNames.isEmpty {
            lines.append(String(localized: "顶层的 \(model.topLevelFolderNames.count) 个文件夹不会被移动：自动整理不处理文件夹。"))
        }

        let alert = NSAlert()
        alert.messageText = String(localized: "为「\((grant.displayPath as NSString).lastPathComponent)」开启自动整理？")
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: String(localized: "开启自动整理"))
        alert.addButton(withTitle: String(localized: "取消", comment: "Alert button"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        // 对话框开着的时候用户可能换了目录：同意只对刚才预览的那个目录有效。
        guard model.grant?.id == grant.id else { return false }
        await model.chooseAutoSort(true)
        return true
    }
}

struct GettingStartedView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("开始使用 Tidy Mac").font(.title2).accessibilityAddTraits(.isHeader)
                Text("下载后照常使用文件。可以手动勾选整理，也可以开启「自动整理」，让新下载的文件过一会儿自动归位。")
                section("1. 选择目录", "按 ⌘O 选择整理目录。授权一次个人文件夹后，可以直接在应用里选择其中的目录，之后清理页也不用再授权；也可以只选一个目录。应用只自动扫描顶层普通文件；应用包、符号链接和下载中的文件会跳过，顶层文件夹可在整理窗口的「文件夹」分类中单独手动处理。")
                section("2. 查看、排序并勾选", "在整理窗口可按默认分组、大小、发现时间或名称排序。点击文件查看详情和自动整理状态，再点击左侧复选框勾选。方向键浏览列表，⌘⇧Return 切换当前文件勾选，⌘⇧A 勾选可见项，⌘⇧D 清除勾选。搜索或切换分类会清除勾选。")
                section("3. 确定去向与偏好", "在右侧预览或底部「归档类别」选择去向，再点「归档所选」；对有扩展名的文件也可一键「记住：总是归入某类」（同条件规则会更新而不会重复）。归档分类与自动整理共用「文档／软件／图片／音视频／压缩包／安全箱」（或手动旧分类），不释放磁盘空间，重名不覆盖；文件夹可手动移入「文件夹/」或移到废纸篓。")
                section("4. 菜单栏、查找与恢复", "菜单栏图标和头部徽标会提示当前状态（未选目录／需重新授权／待核对／已暂停／整理中／自动中／仅手动）。点击「最近整理」中的任意一行可在 Finder 中直接显示；不想等时可点「立即整理」。按 ⌘2 打开整理记录，支持按自动整理／手动／废纸篓／可恢复筛选，也可「显示」定位或尝试「恢复」。")
                section("本地 AI", "在设置的数据与隐私中开启。系统模型未就绪时继续使用规则和手动分类；应用不会自动切换云端。可以稍后重新检查。")
                section("自动整理", "默认关闭，授权目录后会问你一次（这个选择只对当前目录有效，换目录会再问）；开启前会先预览「现在会移动什么」。开启后，文件在最后修改、且进入目录都超过设定的等待时间（默认 1 小时，可在设置里选 10 分钟／30 分钟／1 小时／6 小时／24 小时）后，按类型移入「文档」「软件」「图片」「音视频」「压缩包」（涵盖 .aar/.xip/.cpgz 等）；疑似私钥、密码导出、证件、签证和出入境材料（含行程单、录取通知、在职证明）、银行与税务记录、医疗记录移入「安全箱」——它只是单独的文件夹，没有加密。认不出的留在原地，重名时加「 (2)」，只移动不删除。你把某个文件从分类文件夹拿回来，或在记录里恢复它，之后就不会再自动整理它（标记为「不自动整理」，不挡手动归档，也可随时点「允许自动整理」恢复）。")
                section("什么时候会整理", "应用在菜单栏运行、Mac 没有睡眠时，每分钟检查一次有没有文件「到点」，到点就整理；Mac 睡眠或应用没在运行时无法整理，醒来或启动后会马上补上。想让它整夜工作，需要保持 Mac 唤醒，并开启「登录时启动」。")
                section("持续维护", "应用运行并获得目录授权后会在后台检查新文件。用 ⌘⇧P 暂停或恢复；关闭窗口后仍在菜单栏运行，可在菜单栏底部点「退出」或按 ⌘Q 退出。通知和登录时启动默认关闭。")
                section("清理", "整理只移动文件；删除只发生在「清理」窗口。可通过菜单栏面板「清理…」、⌘4 或主窗口侧栏打开。打开页面不会默认勾选任何项，删什么都由你决定；移到废纸篓不会立即释放磁盘空间，清空废纸篓后才会腾出空间。各页面分别处理：概览（显示磁盘占用、可腾出空间和最大的几项；可以用「清理建议项…」把各页的建议项一次移到废纸篓，动手前先让你确认）；下载目录（重复副本、安装包、压缩包等，移到废纸篓）；开发者空间（目录表里写明的缓存和更新包，移到废纸篓或直接删除）；模拟器（缓存和日志直接删除，抹掉内容或删除设备在终端运行确认后的脚本）；项目构建产物（依赖和编译输出，移到废纸篓或直接删除，Rust target 也可精简）；AI 会话（本机对话记录，移到废纸篓）；Git 工作树（已合并且无改动的工作树，在终端运行确认后的脚本）；临时文件（/tmp 和系统临时文件夹里的陈旧文件，移到废纸篓或直接删除）。涉及终端的操作都会先请你确认，且无法撤销。")
                section("快捷键", "⌘O 选择目录　⌘R 扫描\n⌘1 整理建议　⌘2 整理记录\n⌘3 文件去向　⌘4 清理\n⌘⇧A 勾选可见项　⌘⇧D 清除勾选\n⌘⇧Return 切换当前勾选\n⌘, 设置　⌘⇧P 暂停／恢复\n⌘Q 退出；使用说明位于菜单栏面板")
                Text("正式版本通过 Sparkle 自动检查并更新（可在设置中调整）。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(24)
            .textSelection(.enabled)
        }
        .frame(minWidth: 480, minHeight: 420)
        .tidyAppearance()
    }

    private func section(_ title: LocalizedStringKey, _ body: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
