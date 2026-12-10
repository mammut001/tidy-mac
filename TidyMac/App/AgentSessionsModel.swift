import Foundation
import Observation

/// 「AI 会话」清理的状态。要访问整个个人文件夹（会话在 ~/.claude、~/.codex 里）。
@MainActor
@Observable
final class AgentSessionsModel {
    private(set) var report: AgentSessionReport = .empty
    private(set) var isScanning = false
    private(set) var isCleaning = false
    private(set) var log: [AgentSessionLogEntry] = []
    private(set) var lastResult: (moved: Int, freed: Int64, skipped: Int)?

    @ObservationIgnored private let access: any DevRootAccessing
    @ObservationIgnored private let mutator: any FileSystemMutating
    @ObservationIgnored private let logStore: AgentSessionLog
    @ObservationIgnored private let cache: AgentSessionCache?
    @ObservationIgnored private let scanner: AgentSessionScanner
    @ObservationIgnored private let now: @Sendable () -> Date

    init(
        access: any DevRootAccessing,
        mutator: any FileSystemMutating = POSIXFileSystemMutator(),
        logStore: AgentSessionLog = .standard,
        cache: AgentSessionCache? = .standard,
        scanner: AgentSessionScanner = AgentSessionScanner(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.access = access
        self.mutator = mutator
        self.logStore = logStore
        self.cache = cache
        self.scanner = scanner
        self.now = now
        log = logStore.load()
    }

    var hasAccess: Bool { access.hasHomeAccess }

    /// 扫描默认在 .utility 优先级跑（定时检查传 .background）。
    func scan(priority: TaskPriority = .utility) async {
        guard !isScanning, !isCleaning, let home = access.beginHome() else { return }
        isScanning = true
        defer { isScanning = false }
        let scanner = scanner
        let cache = cache
        let stamp = now()
        report = await Task.detached(priority: priority) {
            let running = AgentSessionScanner.runningClaudeSessions(home: home.url)
            return scanner.scan(home: home.url, now: stamp, running: running, cache: cache)
        }.value
        home.end()
    }

    /// 把确认过的会话移到废纸篓（移动前逐个再核对）。
    func trash(_ batch: AgentSessionTrashSelection) async {
        guard batch.scannedAt == report.scannedAt, !batch.ids.isEmpty,
              !isCleaning, !isScanning, let home = access.beginHome() else { return }
        isCleaning = true
        let selected = report.sessions.filter { batch.ids.contains($0.id) && !$0.isActive }
        let mutator = mutator
        let stamp = now()
        let result = await Task.detached(priority: .userInitiated) {
            let running = AgentSessionScanner.runningClaudeSessions(home: home.url)
            return AgentSessionCleanupService.trash(selected, home: home.url, running: running, mutator: mutator, now: stamp)
        }.value
        home.end()
        logStore.append(result.moved)
        log = logStore.load()
        lastResult = (result.moved.count, result.freedSize, result.skipped.count)
        isCleaning = false
        await scan()
    }
}
