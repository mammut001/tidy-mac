import Foundation
import UniformTypeIdentifiers

/// 访问授权目录的能力抽象。
///
/// 真实实现负责 security-scoped bookmark 的解析与 start/stopAccessing；
/// 测试可以直接传入临时目录。
protocol DirectoryAccessing: Sendable {
    /// 解析授权并开始访问。返回可用于枚举的根 URL。
    func beginAccess(grant: DirectoryGrant) throws -> GrantAccess
}

/// 一次访问会话。必须 `end()` 释放 security scope。
final class GrantAccess: @unchecked Sendable {
    let rootURL: URL
    private let release: @Sendable () -> Void
    private let lock = NSLock()
    private var isEnded = false

    init(rootURL: URL, release: @escaping @Sendable () -> Void) {
        self.rootURL = rootURL
        self.release = release
    }

    func end() {
        lock.lock()
        defer { lock.unlock() }
        guard !isEnded else { return }
        isEnded = true
        release()
    }

    deinit {
        end()
    }
}

enum DirectoryAccessError: Error, Equatable {
    case bookmarkResolutionFailed
    case bookmarkStale
    case rootMissing
    case rootNotDirectory
    case denied
}

// MARK: - 扫描器

struct ScanOptions: Sendable {
    /// 稳定性观察间隔。两次元数据观察之间等待该时长。
    var stabilityInterval: Duration
    /// 判定为"下载中"的文件，保留在跳过列表。
    var detectTemporaryDownloads: Bool
    /// 只有最近这么多秒内改动过、且与上次扫描不同的文件才做两次观察。
    ///
    /// 早就没有变化的文件不可能还在下载。以前对每个文件都固定等待一个间隔（350ms），
    /// 1,000 个文件要扫 6 分钟，扫描期间到来的目录事件还会被丢弃。
    /// 设为 `.infinity` 表示每个文件都观察。
    var quietPeriod: TimeInterval = AppThresholds.default.stabilityQuietPeriodSeconds
    /// 两次元数据观察之间的等待方式。默认 `Thread.sleep`；测试可注入回调以确定性地模拟并发写入或统计等待次数。
    var wait: @Sendable (Duration) -> Void = { duration in
        Thread.sleep(forTimeInterval: max(0, duration.seconds))
    }

    static func defaultOptions(_ thresholds: AppThresholds = .default) -> ScanOptions {
        ScanOptions(
            stabilityInterval: thresholds.stabilityObservationInterval,
            detectTemporaryDownloads: true,
            quietPeriod: thresholds.stabilityQuietPeriodSeconds
        )
    }
}

/// 顶层扫描器。
///
/// 职责边界：
/// - 只做元数据枚举，不读取正文，不展开压缩包，不触发云端下载。
/// - 只列出顶层普通文件；文件夹、包、符号链接明确跳过并给出原因。
/// - 对每个候选文件做两次元数据观察，两次之间发生变化则跳过，留待下次检查。
/// - 隐藏项（「.」开头、UF_HIDDEN、Office「~$」文件）、下载中的文件（含旁边还有中间文件的同名文件）、
///   0 字节文件都不建档，建议与自动整理都看不到它们。
final class DirectoryScanner: Sendable {
    private let thresholds: AppThresholds
    private let clock: any DateProviding

    init(thresholds: AppThresholds = .default, clock: any DateProviding = SystemDateProvider()) {
        self.thresholds = thresholds
        self.clock = clock
    }

    struct ScanOutput: Sendable {
        var records: [FileRecord]
        var skipped: [SkippedItem]
        var listedFiles: Int
        var wasCancelled: Bool
        var folders: [TopLevelFolder] = []
    }

    /// 第一遍扫描后等待复核的文件。
    private struct PendingFile {
        let url: URL
        let name: String
        let firstVersion: FileVersion
        let needsObservation: Bool
    }

    /// 扫描授权根目录的顶层。
    ///
    /// - Parameters:
    ///   - root: 已开始访问的根 URL。
    ///   - grantID: 记录归属。
    ///   - existing: 已有记录，用于保留 `firstSeenAt` 与稳定 ID。
    ///   - isCancelled: 取消检查闭包；取消后不再写入任何结果。
    func scan(
        root: URL,
        grantID: UUID,
        existing: [FileRecord],
        options: ScanOptions,
        progress: (@Sendable (Int) -> Void)? = nil,
        isCancelled: @Sendable () -> Bool
    ) throws -> ScanOutput {
        let standardizedRoot = root.standardizedFileURL

        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: standardizedRoot,
                includingPropertiesForKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                    .isPackageKey,
                    .contentTypeKey,
                    .fileSizeKey,
                    .isUbiquitousItemKey,
                    .ubiquitousItemDownloadingStatusKey,
                ],
                options: [.skipsSubdirectoryDescendants]
            )
        } catch {
            throw DirectoryAccessError.denied
        }

        // 不用 Dictionary(uniqueKeysWithValues:)：已有记录里万一有同路径重复，那会直接崩溃。
        var existingByPath: [String: FileRecord] = [:]
        for record in existing where record.grantID == grantID {
            existingByPath[record.relativePath] = record
        }

        // 同一次列举里的全部名字：用来认出旁边还有「.part」「.aria2」等下载中间文件的同名文件。
        let listedNames = Set(contents.map(\.lastPathComponent))

        var records: [FileRecord] = []
        var skipped: [SkippedItem] = []
        var folders: [TopLevelFolder] = []
        var listed = 0
        var pending: [PendingFile] = []

        for url in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if isCancelled() {
                return ScanOutput(records: [], skipped: skipped, listedFiles: listed, wasCancelled: true)
            }

            let name = url.lastPathComponent

            if FileInspection.isHidden(at: url) {
                skipped.append(SkippedItem(relativePath: name, reason: .hidden))
                continue
            }
            if name == ArchiveCategories.archiveRootName {
                skipped.append(SkippedItem(relativePath: name, reason: .archiveFolder))
                continue
            }
            // 自动分类目录与手动文件夹归档目录同样跳过，否则会当成待整理项。
            if FileKindClassifier.allDirectoryNames.contains(name) || name == FolderArchive.directoryName {
                skipped.append(SkippedItem(relativePath: name, reason: .archiveFolder))
                continue
            }
            // 中间文件本身（.download、.crdownload、.part、.aria2）。
            // 放在 fileType 之前：Safari 的 .download 是包目录，在前面判断才能统一记为 temporaryDownload。
            if options.detectTemporaryDownloads,
               FileInspection.isTemporaryDownload(at: url) {
                skipped.append(SkippedItem(relativePath: name, reason: .temporaryDownload))
                continue
            }

            let fileType: FileType
            do {
                fileType = try FileInspection.fileType(at: url)
            } catch {
                skipped.append(SkippedItem(relativePath: name, reason: .unreadable))
                continue
            }

            switch fileType {
            case .symlink:
                skipped.append(SkippedItem(relativePath: name, reason: .symbolicLink))
                continue
            case .directory:
                let isPackage = FileInspection.isPackage(at: url)
                let reason: SkipReason = isPackage ? .package : .directory
                skipped.append(SkippedItem(relativePath: name, reason: reason))
                if !isPackage {
                    // 枚举子项要读整个目录：期间取消就返回「已取消」，不拿半份结果当结论。
                    let inspected = Self.inspectTopLevelFolder(
                        at: url, name: name, listedNames: listedNames, isCancelled: isCancelled
                    )
                    if inspected.cancelled {
                        return ScanOutput(records: [], skipped: skipped, listedFiles: listed, wasCancelled: true)
                    }
                    if let folder = inspected.folder { folders.append(folder) }
                }
                continue
            case .other:
                skipped.append(SkippedItem(relativePath: name, reason: .other))
                continue
            case .regular:
                break
            }

            if FileInspection.isCloudPlaceholder(at: url) {
                skipped.append(SkippedItem(relativePath: name, reason: .cloudPlaceholder))
                continue
            }

            guard FileInspection.isReadable(at: url) else {
                skipped.append(SkippedItem(relativePath: name, reason: .unreadable))
                continue
            }

            // 第一次元数据观察
            let firstVersion: FileVersion
            do {
                firstVersion = try FileInspection.version(at: url)
            } catch {
                skipped.append(SkippedItem(relativePath: name, reason: .unreadable))
                continue
            }

            // 已占用最终名、旁边还有下载中间文件的文件：
            // 0 字节文件只要旁边有任何下载中兄弟项（如 Firefox 的 .part）就按下载中跳过；
            // 非空文件只在旁边有 .aria2 控制文件时跳过，残留的 .part／.crdownload／.download 不会把已完成文件藏起来。
            // 单独存在的 0 字节文件照常建档，让用户能在整理清单里手动处理（自动整理不会移动它）。
            if options.detectTemporaryDownloads,
               FileInspection.hasInProgressDownloadSibling(
                   name: name,
                   size: firstVersion.size,
                   siblingNames: listedNames
               ) {
                skipped.append(SkippedItem(relativePath: name, reason: .temporaryDownload))
                continue
            }

            // 稳定性检查：新发现的文件（索引里还没有）也要观察一次——正在被拷进来、
            // 却保留了很旧修改时间的文件，第一次扫描原本看不出它还在变大。
            // 修改时间在未来（时钟异常）时 age 为负，同样会被观察。
            let unchangedSinceLastScan = existingByPath[name]
                .map { $0.version.matches(firstVersion) } ?? false
            let age = clock.now.timeIntervalSince(firstVersion.modifiedAt)
            // 与上次扫描相比变了（比如拷贝中的大文件在变大，哪怕它保留了很旧的修改时间）也要观察。
            let changedSinceLastScan = existingByPath[name] != nil && !unchangedSinceLastScan
            let isNewFile = existingByPath[name] == nil
            let needsObservation = isNewFile
                || (!unchangedSinceLastScan && (age < options.quietPeriod || changedSinceLastScan))
            pending.append(PendingFile(
                url: url, name: name, firstVersion: firstVersion, needsObservation: needsObservation
            ))
        }

        // 需要观察的文件一起等一次再统一复核：逐个等待会让 N 个文件等 N 次。
        if pending.contains(where: \.needsObservation) {
            options.wait(options.stabilityInterval)
            if isCancelled() {
                return ScanOutput(records: [], skipped: skipped, listedFiles: listed, wasCancelled: true)
            }
        }

        // 第二遍：第二次元数据观察、复核、建档。
        for file in pending {
            if isCancelled() {
                return ScanOutput(records: [], skipped: skipped, listedFiles: listed, wasCancelled: true)
            }

            let secondVersion: FileVersion
            if file.needsObservation {
                do {
                    secondVersion = try FileInspection.version(at: file.url)
                } catch {
                    skipped.append(SkippedItem(relativePath: file.name, reason: .unreadable))
                    continue
                }

                let isStable = file.firstVersion.size == secondVersion.size
                    && file.firstVersion.modifiedAt == secondVersion.modifiedAt
                    && file.firstVersion.identity == secondVersion.identity

                guard isStable else {
                    // 仍在写入或正在被替换，本次不建档，下次再检查。
                    skipped.append(SkippedItem(relativePath: file.name, reason: .unstable))
                    continue
                }
            } else {
                secondVersion = file.firstVersion
            }

            if options.detectTemporaryDownloads, FileInspection.isTemporaryDownload(at: file.url) {
                skipped.append(SkippedItem(relativePath: file.name, reason: .temporaryDownload))
                continue
            }

            listed += 1
            progress?(listed)

            // 同一路径上的文件身份没变，才是同一个文件，沿用 ID 与首次发现时间；
            // 身份变了（整理走后又下载的同名文件、被替换的文件）是另一个文件，不继承旧记录。
            let sameFile = existingByPath[file.name].flatMap {
                $0.version.identity == secondVersion.identity ? $0 : nil
            }
            let record = FileRecord(
                id: sameFile?.id ?? UUID(),
                grantID: grantID,
                relativePath: file.name,
                displayName: file.name,
                version: secondVersion,
                contentTypeIdentifier: FileInspection.contentType(at: file.url)?.identifier,
                byteCount: secondVersion.size,
                // firstSeenAt 必须保留原值，刷新不能改成当前时间。
                firstSeenAt: sameFile?.firstSeenAt ?? clock.now,
                lastSeenAt: clock.now,
                // 文件此刻就在原位，不是「已归档」。
                archivedRelativePath: nil,
                isPresentAtSource: true
            )
            records.append(record)
            existingByPath[file.name] = record
        }

        return ScanOutput(
            records: records,
            skipped: skipped,
            listedFiles: listed,
            wasCancelled: false,
            folders: folders
        )
    }

    private static func inspectTopLevelFolder(
        at url: URL,
        name: String,
        listedNames: Set<String>,
        isCancelled: @Sendable () -> Bool
    ) -> (folder: TopLevelFolder?, cancelled: Bool) {
        guard FileInspection.isReadable(at: url),
              let version = try? FileInspection.version(at: url)
        else { return (nil, false) }

        // 只要一个数量和六个示例名字，却把整个目录列出来、再把每个名字跑一遍
        // localizedStandardCompare：解压出来的数据集或照片导出有两千个直接子项时，
        // 每次扫描都要为此花掉几秒和上百 MB 临时内存。改成逐项枚举、边数边留最小的六个。
        var childCount = 0
        var sample: [String] = []
        sample.reserveCapacity(6)
        if let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) {
            var sinceLastCheck = 0
            for case let child as URL in enumerator {
                childCount += 1
                let childName = child.lastPathComponent
                // 只维护最小的六个：比现在最大的那个还大就直接丢掉，不做整表排序。
                if sample.count < 6 {
                    sample.append(childName)
                    sample.sort { $0.localizedStandardCompare($1) == .orderedAscending }
                } else if let last = sample.last,
                          childName.localizedStandardCompare(last) == .orderedAscending {
                    sample[sample.count - 1] = childName
                    sample.sort { $0.localizedStandardCompare($1) == .orderedAscending }
                }
                // 大目录里每几百项看一眼取消：以前只有顶层条目之间才检查，扫描卡在这里时
                // 点「取消」或暂停都不生效。
                sinceLastCheck += 1
                if sinceLastCheck >= 256 {
                    sinceLastCheck = 0
                    if isCancelled() { return (nil, true) }
                }
            }
        }
        if isCancelled() { return (nil, true) }

        let companionBase: String?
        if name.hasSuffix("_files") {
            companionBase = String(name.dropLast("_files".count))
        } else if name.hasSuffix(".files") {
            companionBase = String(name.dropLast(".files".count))
        } else {
            companionBase = nil
        }
        let isCompanion = companionBase.map { base in
            !base.isEmpty && ["html", "htm", "xhtml", "shtml"].contains { ext in
                listedNames.contains("\(base).\(ext)")
            }
        } ?? false

        return (TopLevelFolder(
            id: name,
            relativePath: name,
            displayName: name,
            version: version,
            directItemCount: childCount,
            sampleChildren: sample,
            isCompanionWebFolder: isCompanion
        ), false)
    }
}

extension Duration {
    var seconds: Double {
        let components = self.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
