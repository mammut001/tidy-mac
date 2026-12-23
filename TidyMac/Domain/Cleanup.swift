import Foundation

// 「清理」：找出下载目录里可以移到废纸篓的文件。
//
// 安全规矩（每一条都有测试锁住，见 CleanupScannerTests）：
// 1. 只看授权目录顶层的普通文件；文件夹、符号链接、包、隐藏文件一律不碰。
// 2. 只移到废纸篓，经执行器复核身份与版本，记入整理记录，可以恢复；从不直接删除。
// 3. 判断「重复」只看内容是否逐字节相同，不看文件名；有任何差别就不算重复。
// 4. 用户表达过意图的文件（这次保留、稍后提醒、始终忽略、不要自动整理）不列出。
// 5. 最近 10 分钟内改动过的文件不列出：可能还在下载或正在使用。
// 6. 文件名或内容看起来敏感的文件（证件、私钥、财务）单独一组，永远不算建议项；判断只在本机进行。
// 7. 只有理由充分的才算建议项（已装好的安装包、内容相同的副本、已解压的压缩包、陈旧的下载残留、空文件）；
//    「又大又久」只列出给你看。界面默认不勾选任何东西，点「全选建议项」才按这些规则勾上。

/// 一个可以清理的文件。
struct CleanupCandidate: Identifiable, Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// 安装包（dmg／pkg／iso／xip，或装着 App 的 zip）；`installedApp` 是 /Applications 里对应的 App 名。
        case installer(installedApp: String?)
        /// 中断的下载留下的残余（.crdownload／.part，或数据文件已不在的 .aria2）。
        case incompleteDownload
        /// 与 `keeper` 内容逐字节相同的副本。
        case duplicate(keeper: String)
        /// 旁边的同名文件夹里已经有压缩包的全部内容。
        case extractedArchive(folder: String)
        /// 0 字节文件。
        case emptyFile
        /// 很大、很久没改动。只列出，不算建议项。
        case largeAndOld
    }

    enum Group: Int, CaseIterable, Sendable, Comparable {
        case duplicates, installers, extractedArchives, incompleteDownloads, emptyFiles, largeAndOld, sensitive

        static func < (lhs: Group, rhs: Group) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// 相对授权目录的路径；顶层文件即文件名。
    var id: String { relativePath }
    let fileID: UUID
    let relativePath: String
    let version: FileVersion
    let reason: Reason
    /// 文件名或内容看起来敏感。
    let isSensitive: Bool
    /// 默认是否勾选。
    let isPreselected: Bool

    var displayName: String { (relativePath as NSString).lastPathComponent }
    var size: Int64 { version.size }

    /// 比较用户确认过的内容是否一致（忽略 `fileID`：未进索引的文件每次扫描都会重新生成随机 ID）。
    func matchesConfirmed(_ other: CleanupCandidate) -> Bool {
        relativePath == other.relativePath
            && version == other.version
            && reason == other.reason
            && isSensitive == other.isSensitive
            && isPreselected == other.isPreselected
    }

    /// 同一批里「保留的那份」也在其中的副本的 id。
    ///
    /// 「保留的那份」自己也可能因为别的理由（已装好的安装包、已解压、又大又久）被列出；两份都移走就一个不剩，
    /// 所以这样的副本不能和它的原件一起动：副本留下，只移动原件（原件自己的理由成立）。
    static func copiesWithKeeperAlsoIn(_ candidates: [CleanupCandidate]) -> Set<String> {
        let paths = Set(candidates.map(\.relativePath))
        return Set(candidates.compactMap { candidate in
            if case .duplicate(let keeper) = candidate.reason, paths.contains(keeper) { return candidate.id }
            return nil
        })
    }

    var group: Group {
        if isSensitive { return .sensitive }
        switch reason {
        case .duplicate: return .duplicates
        case .installer: return .installers
        case .extractedArchive: return .extractedArchives
        case .incompleteDownload: return .incompleteDownloads
        case .emptyFile: return .emptyFiles
        case .largeAndOld: return .largeAndOld
        }
    }
}

/// 一次清理扫描的结果。
struct CleanupReport: Equatable, Sendable {
    var candidates: [CleanupCandidate]
    var scannedAt: Date

    static let empty = CleanupReport(candidates: [], scannedAt: .distantPast)

    var groups: [(group: CleanupCandidate.Group, items: [CleanupCandidate])] {
        Dictionary(grouping: candidates, by: \.group)
            .sorted { $0.key < $1.key }
            .map { (group: $0.key, items: $0.value.sorted { $0.size > $1.size }) }
    }

    /// 建议项。副本的原件也是建议项时，只建议原件，不建议副本（否则两份都会被移走）。
    var preselectedIDs: Set<String> {
        let preselected = candidates.filter(\.isPreselected)
        return Set(preselected.map(\.id)).subtracting(CleanupCandidate.copiesWithKeeperAlsoIn(preselected))
    }

    /// 建议项的数量和总大小（不含「又大又久」「可能含敏感信息」等非建议项，也不含原件也在列表里的副本）。
    var suggestedSummary: (count: Int, size: Int64)? {
        let ids = preselectedIDs
        guard !ids.isEmpty else { return nil }
        return (ids.count, totalSize(of: ids))
    }

    /// 这个副本的原件也在清理列表里（界面据此给一句提示）。
    func keeperIsAlsoListed(_ candidate: CleanupCandidate) -> Bool {
        CleanupCandidate.copiesWithKeeperAlsoIn(candidates).contains(candidate.id)
    }

    func totalSize(of ids: Set<String>) -> Int64 {
        candidates.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.size }
    }

    /// 选中这些项、点「移到废纸篓」之后真正会移动的数量和大小：副本和它的原件同时选中时只动原件，副本留下，不计入。
    func moveSummary(of ids: Set<String>) -> CleanupMoveSummary {
        CleanupMoveSummary(candidates: candidates.filter { ids.contains($0.id) })
    }
}

/// 一批选中的清理候选里真正会移动的部分（副本和它的原件同时在批里时，副本不动）。
struct CleanupMoveSummary: Equatable, Sendable {
    let movingCount: Int
    let movingSize: Int64
    /// 因原件也在批里而留下不动的副本数。
    let pairedCopyCount: Int

    init(candidates: [CleanupCandidate]) {
        let paired = CleanupCandidate.copiesWithKeeperAlsoIn(candidates)
        let moving = candidates.filter { !paired.contains($0.id) }
        movingCount = moving.count
        movingSize = moving.reduce(0) { $0 + $1.size }
        pairedCopyCount = paired.count
    }
}
