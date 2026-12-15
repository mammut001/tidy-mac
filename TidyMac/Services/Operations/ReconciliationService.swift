import Foundation

/// 启动时核对未完成的操作。
///
/// 规则（ROADMAP 第 6 节第 5 条）：
/// - 源存在且目标不存在：可标记为未执行，但绝不自动重新执行。
/// - 源缺失且目标身份可确认：补记结果。
/// - 两边都有、都没有或身份不明：标记 `needsReconciliation`，交给用户。
actor ReconciliationService {
    private let repository: any Repository
    private let access: any DirectoryAccessing
    private let clock: any DateProviding

    init(
        repository: any Repository,
        access: any DirectoryAccessing,
        clock: any DateProviding = SystemDateProvider()
    ) {
        self.repository = repository
        self.access = access
        self.clock = clock
    }

    struct Report: Sendable {
        var inspectedItems: Int
        var completedRecords: Int
        var markedUnperformed: Int
        var needsAttention: Int
        var grantsUnavailable: [UUID]
        var writeFailed = false
    }

    /// 核对所有处于 running／confirmed 的计划，以及仍有未定条目的已结束计划。
    func reconcilePendingWork(grantID: UUID? = nil) async -> Report {
        let snapshot = await repository.snapshot()
        var report = Report(
            inspectedItems: 0,
            completedRecords: 0,
            markedUnperformed: 0,
            needsAttention: 0,
            grantsUnavailable: []
        )

        // 不能只看 running／confirmed：执行器收尾时若仍有待核对项（记账失败、执行中状态没写进去），
        // 计划会以 completedWithIssues 落盘。以前这类计划从不再核对，移动过的文件没有记录，
        // 「需要核对」的提示也永远不消失。草稿从未执行，不核对。
        let pendingPlans = snapshot.plans.filter { plan in
            guard grantID == nil || plan.grantID == grantID,
                  plan.status != .draft, plan.status != .cancelled else { return false }
            return plan.status == .running || plan.status == .confirmed
                || plan.items.contains { !$0.isResolved }
        }

        let successesByPlan = Dictionary(
            grouping: snapshot.records.lazy.filter { $0.status == .succeeded },
            by: \.planID
        )
        for plan in pendingPlans {
            var updatedPlan = plan
            let successesByItem = Dictionary(
                (successesByPlan[plan.id] ?? []).lazy.filter { $0.grantID == plan.grantID }
                    .map { ($0.itemID, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            // 已持久化的结果和未开始的条目都可以直接收尾，不需要重开目录。
            for index in updatedPlan.items.indices where !updatedPlan.items[index].isResolved {
                let item = updatedPlan.items[index]
                if let record = successesByItem[item.id] {
                    applyRecordedMove(record, to: &updatedPlan.items[index])
                    report.inspectedItems += 1
                    report.completedRecords += 1
                } else if item.status == .prepared {
                    // 执行器必须先把 executing 落盘才会搬文件。prepared 从未开始。
                    updatedPlan.items[index].status = .skipped
                    updatedPlan.items[index].issue = nil
                    updatedPlan.items[index].finishedAt = clock.now
                    report.inspectedItems += 1
                    report.markedUnperformed += 1
                }
            }

            if updatedPlan.items.contains(where: { !$0.isResolved }) {
                let grant = snapshot.grants.first { $0.id == plan.grantID && $0.status == .active }
                if let grant, let grantAccess = try? access.beginAccess(grant: grant) {
                    await inspectUnresolvedItems(
                        in: &updatedPlan, root: grantAccess.rootURL, report: &report
                    )
                    grantAccess.end()
                } else {
                    report.grantsUnavailable.append(plan.grantID)
                    for index in updatedPlan.items.indices where !updatedPlan.items[index].isResolved {
                        updatedPlan.items[index].status = .needsReconciliation
                        updatedPlan.items[index].issue = .grantUnavailable
                        report.needsAttention += 1
                    }
                }
            }

            if updatedPlan.items.allSatisfy(\.isResolved) {
                updatedPlan.status = updatedPlan.finalStatus()
                updatedPlan.finishedAt = clock.now
            }
            if updatedPlan != plan {
                do {
                    try await repository.updatePlan(updatedPlan)
                } catch {
                    report.writeFailed = true
                }
            }
        }

        return report
    }

    private func inspectUnresolvedItems(
        in plan: inout OperationPlan, root: URL, report: inout Report
    ) async {
        for index in plan.items.indices where !plan.items[index].isResolved {
            let item = plan.items[index]
            report.inspectedItems += 1
            switch inspect(item: item, plan: plan, root: root) {
            case let .recorded(record):
                do {
                    try await repository.appendRecord(record)
                    applyRecordedMove(record, to: &plan.items[index])
                    report.completedRecords += 1
                } catch {
                    report.writeFailed = true
                    plan.items[index].status = .needsReconciliation
                    report.needsAttention += 1
                }
            case .unperformed:
                plan.items[index].status = .skipped
                plan.items[index].issue = nil
                plan.items[index].finishedAt = clock.now
                report.markedUnperformed += 1
            case .ambiguous:
                plan.items[index].status = .needsReconciliation
                plan.items[index].issue = .unknown
                report.needsAttention += 1
            }
        }
    }

    private func applyRecordedMove(_ record: OperationRecord, to item: inout OperationItem) {
        item.status = .succeeded
        item.issue = nil
        item.finishedAt = record.recordedAt
        item.actualRelativePath = record.resultingRelativePath
        item.actualTrashPath = record.resultingTrashPath
        if let trashBookmark = record.trashBookmark { item.trashBookmark = trashBookmark }
    }

    private enum InspectionOutcome {
        case recorded(OperationRecord)
        case unperformed
        case ambiguous
    }

    private func inspect(
        item: OperationItem,
        plan: OperationPlan,
        root: URL
    ) -> InspectionOutcome {
        let source: (url: URL, exists: Bool)?
        if plan.action == .restoreFromTrash {
            source = nil
        } else {
            guard let location = inspectPath(item.sourceRelativePath, under: root) else { return .ambiguous }
            source = location
        }
        let sourceMatchesExpected = source.map {
            FileIdentityCheck.issue(at: $0.url, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil
        } ?? false

        switch plan.action {
        case .archive:
            guard let targetRelative = item.targetRelativePath,
                  let target = inspectPath(targetRelative, under: root) else { return .ambiguous }

            // 无论源位置现在有什么（例如浏览器重新下载了同名文件），先在已知目的地核对身份：
            // 优先检查执行器已拿到的 actualRelativePath，再检查目标与冲突后缀候选。
            // 只要找到身份一致的文件，说明归档确实已完成，立即补记。
            var candidates = Self.candidateTargets(for: targetRelative, policy: plan.collisionPolicy)
            if let actual = item.actualRelativePath {
                candidates.removeAll { $0 == actual }
                candidates.insert(actual, at: 0)
            }
            for relative in candidates {
                guard let url = try? PathSafety.resolve(relative: relative, under: root) else { return .ambiguous }
                if url.deletingLastPathComponent() != target.url.deletingLastPathComponent(),
                   inspectPath(relative, under: root) == nil {
                    return .ambiguous
                }
                guard FileIdentityCheck.issue(at: url, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil,
                      let version = try? FileInspection.version(at: url)
                else { continue }
                return .recorded(makeRecord(
                    item: item,
                    plan: plan,
                    resultingRelative: relative,
                    resultingTrash: nil,
                    versionAfter: version
                ))
            }

            // 只有源位置上的文件本身就是计划里那一份（身份一致）且目标不存在时，才标记为未执行；
            // 同名重下载的新文件身份不同，不能当成未执行。
            if sourceMatchesExpected, !target.exists {
                return .unperformed
            }
            return .ambiguous

        case .trash:
            // 若条目里已有废纸篓书签或实际路径（移入废纸篓成功但记账失败），
            // 在安全作用域内解析并确认文件仍在废纸篓且身份一致，即可补记结果并保留恢复书签。
            if let record = inspectTrashDestination(item: item, plan: plan) {
                return .recorded(record)
            }
            // 废纸篓：只有源位置上的文件仍是当初那一份（身份一致）时才说明未执行；
            // 后来重新下载的同名文件不能算作未执行。其余情况保持待核对，交给用户。
            if sourceMatchesExpected { return .unperformed }
            return .ambiguous

        case .restore:
            guard let source, let relative = item.targetRelativePath,
                  let target = inspectPath(relative, under: root) else { return .ambiguous }

            if !source.exists, target.exists {
                // 原位置上必须就是被恢复的那个文件（移回原处保留 inode）。别的同名文件不能补记成功，
                // 否则会把它的版本写进原文件的索引。
                guard FileIdentityCheck.issue(at: target.url, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil,
                      let targetVersion = try? FileInspection.version(at: target.url)
                else { return .ambiguous }
                return .recorded(makeRecord(
                    item: item,
                    plan: plan,
                    resultingRelative: item.targetRelativePath,
                    resultingTrash: nil,
                    versionAfter: targetVersion
                ))
            }
            if sourceMatchesExpected, !target.exists { return .unperformed }
            return .ambiguous

        case .restoreFromTrash:
            // 废纸篓恢复：源在授权根之外，只能判断目标位置。
            guard let targetRelative = item.targetRelativePath,
                  let target = inspectPath(targetRelative, under: root)
            else { return .ambiguous }

            if target.exists {
                // 同样只认身份一致的文件；原位置上是别的同名文件时无法断定，交给用户。
                guard FileIdentityCheck.issue(at: target.url, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil,
                      let targetVersion = try? FileInspection.version(at: target.url)
                else { return .ambiguous }
                return .recorded(makeRecord(
                    item: item,
                    plan: plan,
                    resultingRelative: targetRelative,
                    resultingTrash: nil,
                    versionAfter: targetVersion
                ))
            }
            // 目标不存在：可能还没恢复，也可能废纸篓已被清空。无法断定，交给用户。
            return .ambiguous
        }
    }

    private func inspectPath(_ relative: String, under root: URL) -> (url: URL, exists: Bool)? {
        do {
            let url = try PathSafety.resolve(relative: relative, under: root)
            try PathSafety.ensureNoSymbolicLinkInParents(of: url, under: root, allowMissingParents: true)
            do {
                _ = try FileInspection.fileType(at: url)
                return (url, true)
            } catch let error as POSIXError where error.code == .ENOENT {
                return (url, false)
            }
        } catch {
            return nil
        }
    }

    /// 计划目标本身，以及（自动整理的冲突策略下）加了后缀的候选路径。
    static func candidateTargets(for targetRelative: String, policy: CollisionPolicy) -> [String] {
        var result = [targetRelative]
        guard policy == .appendSuffix else { return result }
        let directory = (targetRelative as NSString).deletingLastPathComponent
        let name = (targetRelative as NSString).lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for number in 2...99 {
            let candidate = ext.isEmpty ? "\(stem) (\(number))" : "\(stem) (\(number)).\(ext)"
            result.append(directory.isEmpty ? candidate : directory + "/" + candidate)
        }
        return result
    }

    static func isInsideTrash(_ url: URL) -> Bool {
        FileIdentityCheck.isInsideTrash(url)
    }

    private func inspectTrashDestination(
        item: OperationItem,
        plan: OperationPlan
    ) -> OperationRecord? {
        var candidateURLs: [URL] = []
        if let data = item.trashBookmark {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                candidateURLs.append(resolved)
            }
        }
        if let actualTrashPath = item.actualTrashPath {
            let pathURL = URL(fileURLWithPath: actualTrashPath)
            if !candidateURLs.contains(pathURL) {
                candidateURLs.append(pathURL)
            }
        }

        for trashURL in candidateURLs {
            let started = trashURL.startAccessingSecurityScopedResource()
            defer { if started { trashURL.stopAccessingSecurityScopedResource() } }

            guard Self.isInsideTrash(trashURL),
                  FileIdentityCheck.issue(at: trashURL, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil,
                  let version = try? FileInspection.version(at: trashURL)
            else { continue }

            let resultingPath: String
            if let actual = item.actualTrashPath,
               URL(fileURLWithPath: actual).resolvingSymlinksInPath() == trashURL.resolvingSymlinksInPath() {
                resultingPath = actual
            } else {
                resultingPath = trashURL.path
            }
            let bookmark = item.trashBookmark ?? (try? trashURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ))
            return makeRecord(
                item: item,
                plan: plan,
                resultingRelative: nil,
                resultingTrash: resultingPath,
                trashBookmark: bookmark,
                versionAfter: version
            )
        }
        return nil
    }

    private func makeRecord(
        item: OperationItem,
        plan: OperationPlan,
        resultingRelative: String?,
        resultingTrash: String?,
        trashBookmark: Data? = nil,
        versionAfter: FileVersion?
    ) -> OperationRecord {
        // 补记的记录要和执行器写的一样完整：来源（自动整理要在历史里单独标记）、
        // 废纸篓书签与 restoresRecordID（否则原记录不会被标成「已恢复过」）。
        OperationRecord(
            id: UUID(),
            planID: plan.id,
            itemID: item.id,
            fileID: item.fileID,
            grantID: plan.grantID,
            action: plan.action,
            originalRelativePath: item.sourceRelativePath,
            originalDisplayName: (item.sourceRelativePath as NSString).lastPathComponent,
            resultingRelativePath: resultingRelative,
            resultingTrashPath: resultingTrash,
            trashBookmark: trashBookmark,
            versionBefore: item.expectedVersion,
            versionAfter: versionAfter,
            categoryID: item.categoryID ?? plan.targetCategoryID,
            status: .succeeded,
            issue: nil,
            recordedAt: clock.now,
            restoresRecordID: plan.restoresRecordID,
            origin: plan.origin,
            isDirectory: item.isDirectory
        )
    }
}
