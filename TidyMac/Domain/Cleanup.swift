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

    var preselectedIDs: Set<String> {
        Set(candidates.filter(\.isPreselected).map(\.id))
    }

    func totalSize(of ids: Set<String>) -> Int64 {
        candidates.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.size }
    }
}
