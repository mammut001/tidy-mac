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
    private(set) var lastResult: (removed: Int, freed: Int64, skipped: Int)?

    @ObservationIgnored private let access: any DevRootAccessing
    @ObservationIgnored private let scanner: ProjectArtifactScanner
    @ObservationIgnored private let mutator: any FileSystemMutating

    init(access: any DevRootAccessing, scanner: ProjectArtifactScanner = ProjectArtifactScanner(),
         mutator: any FileSystemMutating = POSIXFileSystemMutator()) {
        self.access = access
        self.scanner = scanner
        self.mutator = mutator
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

    func remove(ids: Set<String>) async {
        guard !ids.isEmpty, !isCleaning, !isScanning, let home = access.beginHome() else { return }
        isCleaning = true
        let selected = items.filter { ids.contains($0.id) && !$0.isRecent }
        let scanner = scanner
        let mutator = mutator
        let result = await Task.detached(priority: .userInitiated) {
            scanner.remove(selected, home: home.url, now: Date(), mutator: mutator)
        }.value
        home.end()
        lastResult = (result.removed.count, result.removed.reduce(0) { $0 + $1.size }, result.skipped)
        isCleaning = false
        await scan()
    }
}
