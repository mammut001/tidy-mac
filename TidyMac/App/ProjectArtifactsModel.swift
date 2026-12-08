import Foundation
import Observation

/// 「项目构建产物」的状态：读和删都在个人文件夹的授权里做。
@MainActor
@Observable
final class ProjectArtifactsModel {
    private(set) var items: [ProjectArtifact] = []
    private(set) var scannedAt: Date = .distantPast
    private(set) var isScanning = false
    private(set) var isCleaning = false
    private(set) var lastResult: (removed: Int, freed: Int64, skipped: Int, permanently: Bool)?
    /// 动过哪些构建产物、去了哪里（直接删除的不可恢复）。
    private(set) var log: [DevCleanupLogEntry] = []

    @ObservationIgnored private let access: any DevRootAccessing
    @ObservationIgnored private let scanner: ProjectArtifactScanner
    @ObservationIgnored private let mutator: any FileSystemMutating
    @ObservationIgnored private let logStore: DevCleanupLog

    init(access: any DevRootAccessing, scanner: ProjectArtifactScanner = ProjectArtifactScanner(),
         mutator: any FileSystemMutating = POSIXFileSystemMutator(),
         logStore: DevCleanupLog = .projectArtifacts) {
        self.access = access
        self.scanner = scanner
        self.mutator = mutator
        self.logStore = logStore
        log = logStore.load()
    }

    var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }
    var preselectedIDs: Set<String> { Set(items.filter(\.isPreselected).map(\.id)) }
    var preselectedSize: Int64 { items.filter(\.isPreselected).reduce(0) { $0 + $1.size } }

    func scan() async {
        guard !isScanning, !isCleaning, let home = access.beginHome() else { return }
        isScanning = true
        defer { isScanning = false }
        let scanner = scanner
        items = await Task.detached(priority: .userInitiated) { scanner.scan(home: home.url, now: Date()) }.value
        home.end()
        scannedAt = Date()
    }

    func remove(ids: Set<String>, permanently: Bool = false) async {
        guard !ids.isEmpty, !isCleaning, !isScanning, let home = access.beginHome() else { return }
        isCleaning = true
        let selected = items.filter { ids.contains($0.id) && !$0.isRecent }
        let scanner = scanner
        let mutator = mutator
        let result = await Task.detached(priority: .userInitiated) {
            scanner.remove(selected, home: home.url, now: Date(), mutator: mutator, permanently: permanently)
        }.value
        home.end()
        let now = Date()
        logStore.append(result.removed.map { removal in
            DevCleanupLogEntry(id: UUID(), at: now, homeRelativePath: Self.logPath(removal.item.path, home: home.url),
                               size: removal.item.size, trashPath: removal.trashPath)
        })
        log = logStore.load()
        lastResult = (result.removed.count, result.removed.reduce(0) { $0 + $1.item.size }, result.skipped, permanently)
        isCleaning = false
        await scan()
    }

    /// 记录里的路径：个人文件夹里的记相对路径，之外的记绝对路径。
    private static func logPath(_ path: String, home: URL) -> String {
        let prefix = home.path + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }
}
