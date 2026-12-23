import Foundation

/// 清理的两步：扫描出候选，以及在用户确认后、交给执行器之前再核对一遍。
///
/// 不持有任何状态，也不做文件变更；文件只由 `OperationExecutor` 移到废纸篓（它还会再核对身份与版本）。
/// 一次下载目录清理扫描：根目录、授权 ID、状态快照、当前时间、取消检查 → 报告。
typealias CleanupScanRun = @Sendable (URL, UUID, RepositorySnapshot, Date, @Sendable () -> Bool) -> CleanupReport

enum CleanupService {
    /// 真正的扫描：`scan` 加上读已安装的 App 名。
    static let defaultScanRun: CleanupScanRun = { root, grantID, snapshot, now, isCancelled in
        scan(root: root, grantID: grantID, snapshot: snapshot, now: now,
             installedAppNames: CleanupScanner.installedApplicationNames(), isCancelled: isCancelled)
    }

    /// 用户表达过意图的文件：始终忽略、不要自动整理，以及仍然有效的这次保留／稍后提醒。
    static func protectedIdentities(decisions: [UserDecision], now: Date) -> Set<FileIdentity> {
        var result = ReviewComposer.ignoredIdentities(in: decisions)
            .union(ReviewComposer.noAutoSortIdentities(in: decisions))
        for decision in decisions where decision.isActive(at: now) {
            result.insert(decision.fileVersion.identity)
        }
        return result
    }

    static func scan(
        root: URL,
        grantID: UUID,
        snapshot: RepositorySnapshot,
        now: Date,
        installedAppNames: [String],
        scanner: CleanupScanner = CleanupScanner(),
        hashCache: CleanupHashCache? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> CleanupReport {
        var known: [FileIdentity: UUID] = [:]
        for file in snapshot.files where file.grantID == grantID {
            known[file.version.identity] = file.id
        }
        let input = CleanupScanner.Input(
            root: root,
            entries: CleanupScanner.listTopLevel(root: root, isCloudPlaceholder: scanner.isCloudPlaceholder),
            now: now,
            protectedIdentities: protectedIdentities(decisions: snapshot.decisions, now: now),
            knownFileIDs: known,
            installedAppNames: installedAppNames,
            hashCache: hashCache
        )
        return scanner.scan(input, isCancelled: isCancelled)
    }

    /// 确认之后、执行之前再核对：文件还是扫描时的那个版本；重复的「保留的那份」还在且内容仍然相同；
    /// 已解压的文件夹仍然完整；副本的原件不在同一批里（否则两份都移走会一个不剩）。任何一条不再成立的就不移动（返回在 `dropped` 里）。
    static func verify(
        _ candidates: [CleanupCandidate],
        root: URL,
        scanner: CleanupScanner = CleanupScanner()
    ) -> (kept: [CleanupCandidate], dropped: [CleanupCandidate]) {
        var kept: [CleanupCandidate] = []
        var dropped: [CleanupCandidate] = []
        let folders = Set(CleanupScanner.listTopLevel(root: root, isCloudPlaceholder: scanner.isCloudPlaceholder).filter(\.isDirectory).map(\.name))
        // 副本和它「保留的那份」同时在这一批里：只动原件，副本留下，不能一个都不剩。
        let pairedCopies = CleanupCandidate.copiesWithKeeperAlsoIn(candidates)
        // 只在本次 verify 调用内缓存哈希（绝不使用跨扫描缓存，确保删除前重新读盘核对）。
        // 多份副本指向同一个未变动的原件时，原件只读一遍。
        var hashedInCall: [FileVersion: String] = [:]
        func freshHash(_ url: URL, version: FileVersion) -> String? {
            if let existing = hashedInCall[version] { return existing }
            guard let digest = scanner.hasher(url, { false }) else { return nil }
            hashedInCall[version] = digest
            return digest
        }
        for candidate in candidates {
            if pairedCopies.contains(candidate.id) {
                dropped.append(candidate)
                continue
            }
            let url = root.appendingPathComponent(candidate.relativePath)
            // iCloud 没下载的占位项：删掉腾不出空间，读内容还会让 macOS 下载，所以不动。
            guard !scanner.isCloudPlaceholder(url),
                  (try? FileInspection.fileType(at: url)) == .regular,
                  let current = try? FileInspection.version(at: url),
                  current.identity == candidate.version.identity,
                  current.size == candidate.version.size,
                  abs(current.modifiedAt.timeIntervalSince(candidate.version.modifiedAt)) < 0.001
            else {
                dropped.append(candidate)
                continue
            }
            switch candidate.reason {
            case .duplicate(let keeper):
                let keeperURL = root.appendingPathComponent(keeper)
                // 「保留的那份」没下载到本地时不能拿来比对：读它会触发下载，而且它根本不在磁盘上。
                guard !scanner.isCloudPlaceholder(keeperURL),
                      (try? FileInspection.fileType(at: keeperURL)) == .regular,
                      let keeperVersion = try? FileInspection.version(at: keeperURL),
                      let a = freshHash(url, version: current),
                      let b = freshHash(keeperURL, version: keeperVersion),
                      a == b
                else {
                    dropped.append(candidate)
                    continue
                }
            case .extractedArchive:
                let entry = CleanupScanner.Entry(name: candidate.relativePath, version: current, isDirectory: false)
                guard scanner.extractedArchiveFolder(entry, root: root, folders: folders) != nil else {
                    dropped.append(candidate)
                    continue
                }
            case .installer, .incompleteDownload, .emptyFile, .largeAndOld:
                break
            }
            kept.append(candidate)
        }
        return (kept, dropped)
    }

    /// 移到废纸篓的计划。来源记为手动：是用户在清理窗口里勾选并确认的。
    static func trashPlan(for candidates: [CleanupCandidate], grantID: UUID, now: Date) -> OperationPlan {
        OperationPlan(
            grantID: grantID,
            action: .trash,
            targetCategoryID: nil,
            items: candidates.map {
                OperationItem(
                    fileID: $0.fileID,
                    sourceRelativePath: $0.relativePath,
                    targetRelativePath: nil,
                    expectedVersion: $0.version
                )
            },
            status: .confirmed,
            createdAt: now,
            confirmedAt: now,
            origin: .manual
        )
    }
}
