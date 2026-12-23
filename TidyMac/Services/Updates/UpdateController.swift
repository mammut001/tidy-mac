import AppKit
import Combine
import Sparkle

/// 应用内更新（Sparkle 2），做法与 Kanjo 相同。
///
/// 默认自动更新：每 6 小时检查一次，有新版本就在后台下载；下载好后，等 Tidy Mac 空闲
/// （没有在扫描或移动文件、没有打开的窗口）时安装并重新打开，见 `UpdateInstallPolicy`。
/// 重新打开后菜单栏面板顶部显示一行「已更新到 X」。
///
/// 在设置里关掉「自动下载并安装」后回到提醒模式：定时检查发现的更新如果直接弹窗，会被压在所有窗口后面；
/// 所以用 gentle reminder 代理把它变成面板顶部的一行「Tidy Mac X 可用 — 更新」，点它再把 Sparkle 的窗口带到前台。
///
/// 沙盒：下载与安装都走 Sparkle 自带的 XPC 服务（Info.plist 的 `SUEnableDownloaderService` /
/// `SUEnableInstallerLauncherService`），应用本体没有网络权限。
@MainActor
final class UpdateController: NSObject, ObservableObject {
    static let shared = UpdateController()

    /// 是否真的启动了 Sparkle；false 时设置里没有「更新」一节，面板里也没有提醒行。
    let isActive: Bool

    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var isChecking = false
    @Published var automaticallyChecksForUpdates = false {
        didSet {
            guard let updater = updaterController?.updater,
                  updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates else { return }
            updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }
    @Published private(set) var lastUpdateCheckDate: Date?
    /// 定时检查发现、你还没看过的更新版本号，驱动面板里的提醒行。
    @Published private(set) var pendingUpdateVersion: String?
    /// 自动下载并安装更新（关掉时只提醒）。
    @Published var automaticallyDownloadsUpdates = false {
        didSet {
            guard let updater = updaterController?.updater,
                  updater.automaticallyDownloadsUpdates != automaticallyDownloadsUpdates else { return }
            updater.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
        }
    }
    /// 已下载好、等空闲时安装的版本号。
    @Published private(set) var stagedUpdateVersion: String?
    /// 刚被自动更新到的版本（这次启动前是旧版本）；面板里显示一行，关掉后不再显示。
    @Published private(set) var justUpdatedVersion: String?
    /// 最近一次真正成功的检查与失败记录（不依赖 Sparkle 的 lastUpdateCheckDate，因为后者失败时也会被更新）。
    /// 每次变化都存进 UserDefaults：重启后仍然显示上次成功检查的时间。
    @Published private(set) var health = UpdateHealth() {
        didSet { if isActive { Self.save(health) } }
    }

    /// 应用是否正忙（扫描、移动、撤销、清理）。由 App 在创建模型后设置；静态的，免得提前创建更新器。
    static var isAppBusy: @MainActor () -> Bool = { false }

    private var immediateInstall: (() -> Void)?
    private var installTimer: Timer?
    private var userRequestedInstall = false
    /// 防止同一轮失败同时触发 didAbortWithError 与 didFinishUpdateCycleFor 时重复计数。
    private var didRecordAbortInCurrentCycle = false
    static let lastLaunchedVersionKey = "TidyMac.LastLaunchedVersion"
    /// 上次成功检查的时间、上次失败的内容与时间：存在 UserDefaults 里，重启后仍然显示，
    /// 否则每次启动设置里都回到「还没检查过」，要等下一次定时检查（最多 6 小时）。
    static let lastSuccessfulCheckKey = "TidyMac.LastSuccessfulCheck"
    static let lastFailureMessageKey = "TidyMac.LastFailureMessage"
    static let lastFailureDateKey = "TidyMac.LastFailureDate"

    private var updaterController: SPUStandardUpdaterController?
    private var cancellables = Set<AnyCancellable>()

    private override init() {
        isActive = UpdateGate.shouldStartUpdater(
            bundleURL: Bundle.main.bundleURL,
            infoDictionary: Bundle.main.infoDictionary,
            isIsolated: RuntimeEnvironment.isIsolated,
            isProbe: AppDelegate.isProbe
        )
        super.init()
        guard isActive else { return }
        health = Self.loadHealth()

        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let defaults = UserDefaults.standard
        justUpdatedVersion = UpdateInstallPolicy.justUpdated(
            previous: defaults.string(forKey: Self.lastLaunchedVersionKey),
            current: current
        )
        defaults.set(current, forKey: Self.lastLaunchedVersionKey)

        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        updaterController = controller
        let updater = controller.updater

        canCheckForUpdates = updater.canCheckForUpdates
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate

        updater.publisher(for: \.automaticallyDownloadsUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                guard let self, self.automaticallyDownloadsUpdates != value else { return }
                self.automaticallyDownloadsUpdates = value
            }
            .store(in: &cancellables)

        updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                self?.canCheckForUpdates = value
                self?.isChecking = false
            }
            .store(in: &cancellables)

        updater.publisher(for: \.automaticallyChecksForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                guard let self, self.automaticallyChecksForUpdates != value else { return }
                self.automaticallyChecksForUpdates = value
            }
            .store(in: &cancellables)

        updater.publisher(for: \.lastUpdateCheckDate)
            .receive(on: RunLoop.main)
            .sink { [weak self] value in self?.lastUpdateCheckDate = value }
            .store(in: &cancellables)
    }

    /// 从 UserDefaults 读回上次的成功与失败记录（只在更新启用时读）。
    static func loadHealth(defaults: UserDefaults = .standard) -> UpdateHealth {
        var health = UpdateHealth()
        if let date = defaults.object(forKey: lastSuccessfulCheckKey) as? Date {
            health.recordSuccess(at: date)
        }
        if let message = defaults.string(forKey: lastFailureMessageKey),
           let date = defaults.object(forKey: lastFailureDateKey) as? Date {
            health.recordFailure(message: message, at: date)
        }
        return health
    }

    /// 存起来，重启后仍然显示上次成功检查的时间（失败的内容也留着）。
    static func save(_ health: UpdateHealth, defaults: UserDefaults = .standard) {
        if let date = health.lastSuccessfulCheck {
            defaults.set(date, forKey: lastSuccessfulCheckKey)
        } else {
            defaults.removeObject(forKey: lastSuccessfulCheckKey)
        }
        if let failure = health.lastFailure {
            defaults.set(failure.message, forKey: lastFailureMessageKey)
            defaults.set(failure.date, forKey: lastFailureDateKey)
        } else {
            defaults.removeObject(forKey: lastFailureMessageKey)
            defaults.removeObject(forKey: lastFailureDateKey)
        }
    }

    /// 把 Sparkle 的更新窗口带到前台。定时检查已经找到的更新会直接显示，不会重新检查。
    func checkForUpdates() {
        guard let updater = updaterController?.updater else { return }
        isChecking = true
        NSApp.activate(ignoringOtherApps: true)
        updater.checkForUpdates()
        // 一般 canCheckForUpdates 会在检查结束后翻回 true；这里只兜底，别让转圈卡住。
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.isChecking = false
        }
    }

    /// 面板提醒行被点：清掉提醒，再把 Sparkle 的窗口带到前台。
    func showPendingUpdate() {
        pendingUpdateVersion = nil
        checkForUpdates()
    }

    /// 面板里「已更新到 X」那一行被关掉。
    func dismissJustUpdated() {
        justUpdatedVersion = nil
    }

    /// 面板里点了「现在更新」：空闲就立即安装，正忙则记下意图等空闲时自动装。
    func installStagedUpdate() {
        guard immediateInstall != nil else { return }
        userRequestedInstall = true
        scheduleInstallWhenIdle()
    }

    /// 清掉已暂存的更新状态与定时器（例如更新周期中止、或安装失败时），避免卡住不再检查。
    func clearStagedUpdate() {
        installTimer?.invalidate()
        installTimer = nil
        immediateInstall = nil
        stagedUpdateVersion = nil
        userRequestedInstall = false
        _ = InitialWindowPolicy.consumePostAutoUpdateLaunch()
    }

    /// 测试和代理共用：记录一次更新周期结束，真实失败时清掉暂存状态。
    func handleCycleOutcome(isBenign: Bool, errorMessage: String?, at date: Date = Date(), clearStagedOnFailure: Bool = true) {
        health.recordCycle(isBenign: isBenign, errorMessage: errorMessage, at: date)
        if !isBenign, clearStagedOnFailure {
            clearStagedUpdate()
        }
    }

    /// 测试和代理共用：找到了有效新版本（提醒模式与自动下载模式都会走到这里）。
    func recordValidUpdateFound(at date: Date = Date()) {
        didRecordAbortInCurrentCycle = false
        health.recordSuccess(at: date)
    }

    /// 供测试或触发器模拟 Sparkle 的暂存回调。
    func setStagedUpdateForTesting(version: String?, install: (() -> Void)?) {
        stagedUpdateVersion = version
        immediateInstall = install
        userRequestedInstall = false
    }

    /// 更新已下载好：空闲就立即安装，否则每分钟再看一次。
    private func scheduleInstallWhenIdle() {
        installTimer?.invalidate()
        if tryInstallNow() { return }
        installTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.tryInstallNow() { self.installTimer?.invalidate() }
            }
        }
    }

    private func tryInstallNow() -> Bool {
        guard let install = immediateInstall else { return true }
        let hasVisibleWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
        let isUserInitiated = userRequestedInstall
        let canInstall = isUserInitiated
            ? !Self.isAppBusy()
            : UpdateInstallPolicy.canInstallNow(
                isBusy: Self.isAppBusy(),
                hasVisibleWindow: hasVisibleWindow,
                autoInstall: automaticallyDownloadsUpdates
            )
        guard canInstall else { return false }
        // 若退出被取消（例如刚确认了清理，或确认框挡住了退出），immediateInstall 必须保留：
        // 只在 clearStagedUpdate() 里清掉。同时清掉 userRequestedInstall，避免定时重试在窗口开着时反复要求退出。
        userRequestedInstall = false
        if !isUserInitiated {
            // 自动更新重启后留在菜单栏，不主动弹出主窗口抢焦点。
            InitialWindowPolicy.markAutoUpdateInstallStarting()
        }
        install()   // Sparkle 退出本应用、替换、再重新打开
        // 若退出被取消、闭包仍在，继续保留 60 秒定时器，等空闲且无可见窗口时再自动试。
        return immediateInstall == nil
    }

    var formattedCurrentVersion: String {
        let info = Bundle.main.infoDictionary
        return UpdateFormatting.versionString(
            marketing: info?["CFBundleShortVersionString"] as? String,
            build: info?["CFBundleVersion"] as? String
        )
    }

    var formattedLastCheckDate: String {
        UpdateFormatting.lastCheckDescription(date: lastUpdateCheckDate)
    }

    var formattedLastSuccessDate: String {
        UpdateFormatting.lastCheckDescription(date: health.lastSuccessfulCheck)
    }
}

extension UpdateController: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // 刚启动时 Sparkle 会把窗口做成 key window：保持。其他时机交给面板里的提醒行。
        immediateFocus
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard !state.userInitiated, !handleShowingUpdate else { return }
        let version = update.displayVersionString
        MainActor.assumeIsolated { pendingUpdateVersion = version }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated { pendingUpdateVersion = nil }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { pendingUpdateVersion = nil }
    }
}

extension UpdateController: SPUUpdaterDelegate {
    private nonisolated static func isBenignError(_ error: (any Error)?) -> Bool {
        guard let error else { return true }
        let nsError = error as NSError
        return nsError.domain == SUSparkleErrorDomain && (
            nsError.code == SUError.noUpdateError.rawValue
            || nsError.code == SUError.installationCanceledError.rawValue
        )
    }

    /// 找到了新版本（提醒模式和自动下载模式都会走到这里）：这次检查本身已经成功，
    /// 否则提醒模式下「上次检查失败」会一直留到用户处理更新。
    /// 如果随后的下载或安装失败，didAbortWithError 会再记下新的失败。
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        MainActor.assumeIsolated {
            recordValidUpdateFound()
        }
    }

    /// 自动下载好的更新要在退出时安装：我们接手，空闲时就装（见 `UpdateInstallPolicy`）。
    nonisolated func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        let version = item.displayVersionString
        // Sparkle 在主线程回调；若退出被取消，这个闭包可能会被再次调用，只在 clearStagedUpdate() 里清掉。
        nonisolated(unsafe) let install = immediateInstallHandler
        MainActor.assumeIsolated {
            didRecordAbortInCurrentCycle = false
            stagedUpdateVersion = version
            immediateInstall = install
            // 找到了新版本并下载好，这就是一次成功的检查：Sparkle 不会再来一次成功周期，
            // 不记的话「上次检查失败」会一直和「已下载」并排显示。
            health.recordSuccess()
            scheduleInstallWhenIdle()
        }
        return true
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        let isBenign = Self.isBenignError(error)
        let message = error.localizedDescription
        MainActor.assumeIsolated {
            didRecordAbortInCurrentCycle = true
            handleCycleOutcome(isBenign: isBenign, errorMessage: message)
        }
    }

    nonisolated func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        let isBenign = Self.isBenignError(error)
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            if didRecordAbortInCurrentCycle {
                didRecordAbortInCurrentCycle = false
                if !isBenign { clearStagedUpdate() }
                return
            }
            handleCycleOutcome(isBenign: isBenign, errorMessage: message)
        }
    }
}
