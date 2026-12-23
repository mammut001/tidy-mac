import Foundation
import Observation

/// 「AI 会话」清理的状态。要访问整个个人文件夹（会话在 ~/.claude、~/.codex 里）。
@MainActor
@Observable
final class AgentSessionsModel {
    private(set) var report: AgentSessionReport = .empty
    private(set) var isScanning = false
    private(set) var scanProgress: AgentSessionScanProgress?
    private(set) var isCancellingScan = false
    @ObservationIgnored private var scanStop: StopFlag?
    @ObservationIgnored private let scanGate = ScanGate()
    private(set) var isCleaning = false
    private var savedHistory: [AgentSessionLogEntry] = []
    private var unsavedHistory: [AgentSessionLogEntry] = []
    private var historyReadFailed = false

    var log: [AgentSessionLogEntry] {
        unsavedHistory.isEmpty ? savedHistory : AgentSessionLog.merging(unsavedHistory, into: savedHistory)
    }

    var historyIssue: String? {
        if !unsavedHistory.isEmpty {
            return String(localized: "部分清理记录尚未保存。请在退出应用前重试。")
        }
        if historyReadFailed {
            return String(localized: "无法读取会话清理记录。")
        }
        return nil
    }
    private(set) var lastResult: (moved: Int, freed: Int64, partial: Int, skipped: Int)?
    private(set) var restoreNotice: String?

    @ObservationIgnored private let access: any DevRootAccessing
    @ObservationIgnored private let mutator: any FileSystemMutating
    @ObservationIgnored private let logStore: AgentSessionLog
    @ObservationIgnored private let cache: AgentSessionCache?
    @ObservationIgnored private let scanner: AgentSessionScanner
    @ObservationIgnored private let now: @Sendable () -> Date
    /// 读出正在运行的会话（在后台线程里调用）。返回 `nil` 表示读不出来，所有 Claude 会话都当作活跃。测试里可以换掉。
    @ObservationIgnored private let runningSessions: @Sendable (URL) -> Set<String>?

    init(
        access: any DevRootAccessing,
        mutator: any FileSystemMutating = POSIXFileSystemMutator(),
        logStore: AgentSessionLog = .standard,
        cache: AgentSessionCache? = .standard,
        scanner: AgentSessionScanner = AgentSessionScanner(),
        now: @escaping @Sendable () -> Date = { Date() },
        runningSessions: @escaping @Sendable (URL) -> Set<String>? = { AgentSessionScanner.runningClaudeSessions(home: $0) }
    ) {
        self.access = access
        self.mutator = mutator
        self.logStore = logStore
        self.cache = cache
        self.scanner = scanner
        self.now = now
        self.runningSessions = runningSessions
        refreshHistory()
        CleanupActivity.register(self) { $0.isCleaning }
    }

    var hasAccess: Bool { access.hasHomeAccess }

    func refreshHistory() {
        do {
            savedHistory = try logStore.append(unsavedHistory)
            unsavedHistory.removeAll()
            historyReadFailed = false
        } catch {
            historyReadFailed = true
        }
    }

    /// 清空依赖个人文件夹的扫描结果（保留清理记录）。
    func clearResults() {
        report = .empty
    }

    /// 扫描默认在 .utility 优先级跑（定时检查传 .background）。
    /// `requireFresh`：刚授权了个人文件夹，必须扫一次请求之后才开始的结果（见 `ScanGate`）。
    func scan(priority: TaskPriority = .utility, requireFresh: Bool = false) async {
        // 切页会取消上一页的 .task；被取消的扫描还在收尾时，新页面的 scan() 要排在它后面，
        // 它的结果被丢掉了就轮到自己扫（见 ScanGate），不能因为「正在扫」就白白返回。
        // 调用它的任务已经被取消（比如页面已离开）：不要再开一次整盘解析。
        guard !Task.isCancelled, !isCleaning, await scanGate.acquire(requireFresh: requireFresh) else { return }
        var discarded = true
        defer { scanGate.finish(discarded: discarded) }
        // 排队等待期间可能开始了清理或授权没了：这时不扫。
        guard !isScanning, !isCleaning else { return }
        guard let home = access.beginHome() else {
            if !access.hasHomeAccess { clearResults() }
            return
        }
        isScanning = true
        let stop = StopFlag()
        scanStop = stop
        scanProgress = nil
        defer {
            home.end()
            scanStop = nil
            scanProgress = nil
            isScanning = false
            isCancellingScan = false
        }
        let scanner = scanner
        let cache = cache
        let stamp = now()
        let updateProgress: @Sendable (AgentSessionScanProgress) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.scanStop === stop, !stop.isSet,
                      progress.checked >= (self.scanProgress?.checked ?? 0) else { return }
                self.scanProgress = progress
            }
        }
        let runningSessions = runningSessions
        // 不用裸的 Task.detached 再等 .value：从主线程等它会把 .background / .utility 提级（见 CancellableWork.swift）。
        // runCancellable 让外层任务的取消也传进遍历；取消后得到的是不完整的结果，丢掉。
        let scanned = await runCancellable(priority: priority) { cancelled in
            let running = runningSessions(home.url)
            return scanner.scan(
                home: home.url, now: stamp, running: running, cache: cache,
                isCancelled: { stop.isSet || cancelled() }, onProgress: updateProgress
            )
        }
        // 用户点了「取消」：不算被丢掉的，排在后面的请求不必再扫。外层任务被取消才让后来的请求补扫。
        guard !stop.isSet else { discarded = false; return }
        guard !Task.isCancelled else { return }
        guard access.hasHomeAccess else {
            clearResults()
            return
        }
        discarded = false
        report = scanned
    }

    func cancelScan() {
        guard let scanStop else { return }
        isCancellingScan = true
        scanStop.set()
    }

    /// 把勾选的会话移到废纸篓（移动前逐个再核对）。
    /// 返回是否真的处理了这一批：正在检查时什么都不做、返回 false（界面要说明，并保留勾选）。
    @discardableResult
    func trash(_ batch: AgentSessionTrashSelection) async -> Bool {
        guard batch.scannedAt == report.scannedAt, !batch.ids.isEmpty,
              !isCleaning, !isScanning, let home = access.beginHome() else { return false }
        isCleaning = true
        restoreNotice = nil
        let selected = report.sessions.filter { batch.ids.contains($0.id) && !$0.isUnselectable }
        let mutator = mutator
        let stamp = now()
        let runningSessions = runningSessions
        let logStore = logStore
        let homeURL = home.url
        let result = await Task.detached(priority: .userInitiated) {
            // 每移走一个文件就写一次记录：中途退出或崩溃时，已经在废纸篓里的也能从记录里放回。
            // 这里写失败不要紧：批量结束后整批还会再写一次（同一个 id，不会重复）。
            return AgentSessionCleanupService.trash(selected, home: homeURL, running: { runningSessions(homeURL) }, mutator: mutator, now: stamp,
                                                    onEntry: { _ = try? logStore.append([$0]) })
        }.value
        home.end()
        if !result.moved.isEmpty {
            unsavedHistory.insert(contentsOf: result.moved, at: 0)
            refreshHistory()
        }
        let complete = result.moved.filter { $0.wasPartial != true }
        lastResult = (complete.count, complete.reduce(0) { $0 + $1.size },
                      result.moved.count - complete.count, result.skipped.count)
        isCleaning = false
        await scan()
        return true
    }

    func restore(_ id: UUID) async {
        guard !isCleaning, !isScanning, var entry = log.first(where: { $0.id == id }) else { return }
        let items = entry.itemsToRestore
        guard !items.isEmpty else { return }
        guard let home = access.beginHome() else {
            restoreNotice = OperationIssue.grantUnavailable.localizedDescription
            return
        }

        isCleaning = true
        restoreNotice = nil
        let mutator = mutator
        let result = await Task.detached(priority: .userInitiated) {
            AgentSessionCleanupService.restore(items, home: home.url, mutator: mutator)
        }.value
        home.end()

        if !result.restored.isEmpty {
            entry.restoredPaths = (entry.restoredPaths ?? []) + result.restored
            unsavedHistory.removeAll { $0.id == id }
            unsavedHistory.insert(entry, at: 0)
            refreshHistory()
            lastResult = nil
        }

        let restoredCount = result.restored.count
        let failureCount = result.failures.count
        if let issue = result.failures.first {
            let summary = String(localized: "已恢复 \(restoredCount) 项，\(failureCount) 项被跳过或失败。")
            let reason = issue == .sourceMissing ? String(localized: "文件已不在废纸篓中") : issue.localizedDescription
            restoreNotice = LocalizedText.sentences([summary, reason])
        } else {
            restoreNotice = String(localized: "已恢复 \(restoredCount) 项。")
        }
        isCleaning = false
        if !result.restored.isEmpty { await scan() }
    }
}
