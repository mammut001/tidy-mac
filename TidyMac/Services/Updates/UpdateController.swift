import AppKit
import Combine
import Sparkle

/// 应用内更新（Sparkle 2），做法与 Kanjo 相同。
///
/// Tidy Mac 是菜单栏应用（`LSUIElement`），自动安装是关的：只有你在 Sparkle 的窗口里点了安装才会装。
/// 定时检查发现的更新如果直接弹窗，会被压在所有窗口后面、永远不抢焦点；所以用 gentle reminder 代理
/// 把它变成菜单栏面板顶部的一行「Tidy Mac X 可用 — 更新」，点它再把 Sparkle 的窗口带到前台。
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

        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: self
        )
        updaterController = controller
        let updater = controller.updater

        canCheckForUpdates = updater.canCheckForUpdates
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate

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
