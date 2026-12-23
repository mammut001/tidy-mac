import Foundation
import Observation

/// 「模拟器」的状态。读设备信息、清缓存和日志要个人文件夹的授权；删除、抹掉、系统版本交给终端里的 `xcrun simctl`。
/// 规矩见 SimulatorCleanup.swift 开头。
@MainActor
@Observable
final class SimulatorsModel {
    private(set) var devices: [SimulatorDevice] = []
    private(set) var testClones: SimulatorTestClones = .empty
    private(set) var scannedAt: Date = .distantPast
    private(set) var isScanning = false
    private(set) var isCleaning = false
    /// 标了「保留」的设备（UDID）。
    private(set) var kept: Set<String> = []
    /// 上一次清缓存和日志的结果。
    private(set) var lastCacheResult: (devices: Int, freed: Int64, skipped: Int, simulatorAppRunning: Bool, failed: Int)?
    /// 上一次重置壁纸数据的结果。
    private(set) var lastPosterResult: (devices: Int, freed: Int64, skipped: Int, simulatorAppRunning: Bool, failed: Int)?
    /// 上一次清掉已下载系统资源的结果。
    private(set) var lastMobileAssetsResult: (devices: Int, freed: Int64, skipped: Int, simulatorAppRunning: Bool, failed: Int)?
    /// 清掉过的缓存、日志、壁纸数据和系统资源（直接删除，不能恢复）。
    private(set) var log: [DevCleanupLogEntry] = []
    /// 上一次写清理记录失败了：界面上要提示，不能让直接删除悄悄没记下来。
    private(set) var logSaveFailed = false
    /// 在终端里运行过命令后的提示：放在模型里，切走再切回页面也还在。
    var note: String?
    /// 在终端里运行过命令：回到 Tidy Mac 时重新检查（放在模型里免得切走页面就丢）。
    @ObservationIgnored var rescanState = RescanOnActivateState()

    @ObservationIgnored private let access: any DevRootAccessing
    @ObservationIgnored private let scanner: SimulatorScanner
    @ObservationIgnored private let keepList: SimulatorKeepList
    @ObservationIgnored private let logStore: DevCleanupLog
    @ObservationIgnored private let scanGate = ScanGate()
    @ObservationIgnored private let mutator: any FileSystemMutating
    @ObservationIgnored private let isSimulatorAppRunning: @Sendable () -> Bool

    init(access: any DevRootAccessing,
         scanner: SimulatorScanner = SimulatorScanner(),
         defaults: UserDefaults = .standard,
         logStore: DevCleanupLog = .simulators,
         mutator: any FileSystemMutating = POSIXFileSystemMutator(),
         isSimulatorAppRunning: @escaping @Sendable () -> Bool = SimulatorCacheCleaner.isSimulatorAppRunning) {
        self.access = access
        self.scanner = scanner
        self.keepList = SimulatorKeepList(defaults: defaults)
        self.logStore = logStore
        self.mutator = mutator
        self.isSimulatorAppRunning = isSimulatorAppRunning
        kept = keepList.load()
        log = logStore.load()
        CleanupActivity.register(self) { $0.isCleaning }
    }

    var hasAccess: Bool { access.hasHomeAccess }
    /// 交给终端的脚本写在哪里（个人文件夹授权下，见 TerminalLauncher）。
    var terminalStaging: TerminalScriptStaging { TerminalScriptStaging(access: access) }
    var totalSize: Int64 { devices.reduce(0) { $0 + $1.size } + testClones.size }

    /// 建议项和理由：只有残留和重复的设备；标了保留、开着的不算（规则 3）。
    var suggestions: [String: SimulatorSuggestion] { SimulatorSuggestions.reasons(for: devices, kept: kept) }
    var suggestedIDs: Set<String> { Set(suggestions.keys) }

    /// 建议项的大小：残留、重复的设备，加上测试副本（没在跑测试时）。
    func preselectedSize() -> Int64 {
        let ids = suggestedIDs
        return devices.filter { ids.contains($0.udid) }.reduce(0) { $0 + $1.size }
            + (testClones.anyBooted ? 0 : testClones.size)
    }

    /// 能清掉的缓存和日志（关着的、不是残留的设备）。
    var clearableCacheSize: Int64 {
        devices.filter { !$0.isBooted && !$0.isRemnant }.reduce(0) { $0 + $1.breakdown.cachesAndLogs }
    }

    /// 有设备在用的系统版本（规则 9）。
    var runtimesInUse: [SimulatorRuntimeUsage] { SimulatorScanner.runtimesInUse(devices) }

    func isKept(_ udid: String) -> Bool { kept.contains(udid) }

    func setKept(_ udid: String, _ isKept: Bool) {
        keepList.set(udid, kept: isKept)
        kept = keepList.load()
    }

    /// 清空依赖个人文件夹的扫描结果（保留清理记录和「保留」列表）。
    func clearResults() {
        devices = []
        testClones = .empty
        note = nil
        rescanState = RescanOnActivateState()
        scannedAt = .distantPast
    }

    /// 扫描默认在 .utility 优先级跑（定时检查传 .background）。
    /// `requireFresh`：刚在终端里删过模拟器，必须扫一次请求之后才开始的结果（见 `ScanGate`）。
    func scan(priority: TaskPriority = .utility, requireFresh: Bool = false) async {
        guard !isCleaning, await scanGate.acquire(requireFresh: requireFresh) else { return }
        var discarded = true
        defer { scanGate.finish(discarded: discarded) }
        guard let home = access.beginHome() else {
            if !access.hasHomeAccess { clearResults() }
            return
        }
        isScanning = true
        defer { isScanning = false }
        let scanner = scanner
        let result = await runCancellable(priority: priority) { isCancelled in
            (scanner.scan(home: home.url, isCancelled: isCancelled), scanner.testClones(home: home.url, isCancelled: isCancelled))
        }
        home.end()
        // 被取消：结果不完整，保留上一次的；授权已移除：清空旧结果，不把扫描期间的数据写回去。
        guard !Task.isCancelled else { return }
        guard access.hasHomeAccess else {
            clearResults()
            return
        }
        discarded = false
        devices = result.0
        testClones = result.1
        scannedAt = Date()
        // 自动重查机会用完（或手动重查已重置）后，成功扫完再收起终端提示；还剩机会时留着提示。
        if !rescanState.isArmed { note = nil }
    }

    private enum CleanKind: Sendable {
        case caches
        case posterData
        case mobileAssets
    }

    /// 清掉选中设备的缓存和日志（规则 7）：逐台再核对，开着的、「模拟器」App 在运行时跳过。
    /// 返回是否真的处理了这一批：正在检查时什么都不做、返回 false（界面要说明）。
    @discardableResult
    func clearCaches(udids: Set<String>) async -> Bool {
        await clean(udids: udids, kind: .caches)
    }

    /// 重置选中设备的壁纸数据（规则 7b）：守卫和清缓存一样；永远是单独的操作，不是建议项。
    @discardableResult
    func resetPosterData(udids: Set<String>) async -> Bool {
        await clean(udids: udids, kind: .posterData)
    }

    /// 清掉选中设备已下载的系统资源（规则 7c）：守卫和清缓存一样；永远是单独的操作，不是建议项。
    @discardableResult
    func clearMobileAssets(udids: Set<String>) async -> Bool {
        await clean(udids: udids, kind: .mobileAssets)
    }

    @discardableResult
    private func clean(udids: Set<String>, kind: CleanKind) async -> Bool {
        let targets = devices.filter { udids.contains($0.udid) && !$0.isRemnant && !$0.isBooted }.map(\.udid)
        guard !targets.isEmpty, !isCleaning, !isScanning, let home = access.beginHome() else { return false }
        isCleaning = true
        let mutator = mutator
        let isRunning = isSimulatorAppRunning
        let result = await runDetached(priority: .utility) {
            switch kind {
            case .caches:
                SimulatorCacheCleaner.clear(targets, home: home.url, isSimulatorAppRunning: isRunning, mutator: mutator)
            case .posterData:
                SimulatorCacheCleaner.resetPosterData(targets, home: home.url, isSimulatorAppRunning: isRunning, mutator: mutator)
            case .mobileAssets:
                SimulatorCacheCleaner.clearMobileAssets(targets, home: home.url, isSimulatorAppRunning: isRunning, mutator: mutator)
            }
        }
        home.end()
        // 记录写不进去（权限、磁盘满）要说出来：这些是直接删除，不能悄悄没记下。
        if !result.removed.isEmpty {
            logSaveFailed = !logStore.append(result.removed)
        }
        log = logStore.load()
        // skipped 只数没动手的设备；动了手但有文件删不掉的单独算 failed。
        let summary = (result.cleanedDevices, result.freedSize,
                       result.skipped.filter { $0.reason != .removalFailed }.count,
                       result.skipped.contains { $0.reason == .simulatorAppRunning },
                       result.skipped.filter { $0.reason == .removalFailed }.count)
        // 只显示最近一次操作的结果。
        lastCacheResult = kind == .caches ? summary : nil
        lastPosterResult = kind == .posterData ? summary : nil
        lastMobileAssetsResult = kind == .mobileAssets ? summary : nil
        isCleaning = false
        await scan()
        return true
    }
}
