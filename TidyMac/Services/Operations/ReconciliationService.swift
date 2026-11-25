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
    }

    /// 核对所有处于 running／confirmed 的计划，以及仍有未定条目的已结束计划。
    func reconcilePendingWork() async -> Report {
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
            guard plan.status != .draft, plan.status != .cancelled else { return false }
            return plan.status == .running || plan.status == .confirmed
                || plan.items.contains { !$0.isResolved }
        }

        for plan in pendingPlans {
            var updatedPlan = plan
            guard let grant = snapshot.grants.first(where: { $0.id == plan.grantID }) else {
                updatedPlan.status = .completedWithIssues
                updatedPlan.finishedAt = clock.now
                for index in updatedPlan.items.indices where !updatedPlan.items[index].isResolved {
                    updatedPlan.items[index].status = .needsReconciliation
                    updatedPlan.items[index].issue = .grantUnavailable
                }
                try? await repository.updatePlan(updatedPlan)
                report.needsAttention += updatedPlan.items.filter {
                    $0.status == .needsReconciliation
                }.count
                continue
            }

            let grantAccess: GrantAccess
            do {
                grantAccess = try access.beginAccess(grant: grant)
            } catch {
                report.grantsUnavailable.append(grant.id)
                // 授权不可用时不做任何猜测，只保留状态待用户重新授权。
                continue
            }
            defer { grantAccess.end() }

            for index in updatedPlan.items.indices {
                let item = updatedPlan.items[index]
                guard !item.isResolved else { continue }
                report.inspectedItems += 1

                let outcome = inspect(
                    item: item,
                    plan: plan,
                    root: grantAccess.rootURL,
                    existingRecords: snapshot.records
                )
                switch outcome {
                case let .recorded(record):
                    updatedPlan.items[index].status = .succeeded
                    // 上一次核对可能留下 .unknown；确认成功后不再带着旧原因。
                    updatedPlan.items[index].issue = nil
                    updatedPlan.items[index].finishedAt = clock.now
                    updatedPlan.items[index].actualRelativePath = record.resultingRelativePath
                    updatedPlan.items[index].actualTrashPath = record.resultingTrashPath
                    if let trashBookmark = record.trashBookmark {
                        updatedPlan.items[index].trashBookmark = trashBookmark
                    }
                    // 补记：已执行但未记账的操作必须写入历史，否则用户失去找回入口。
                    // 已有同一条目记录时更新，否则新增。
                    do {
                        if snapshot.records.contains(where: { $0.id == record.id }) {
                            try await repository.updateRecord(record)
                        } else {
                            try await repository.appendRecord(record)
                        }
                    } catch {
                        // 补记失败：保持待核对，不谎报成功。
                        updatedPlan.items[index].status = .needsReconciliation
                        report.needsAttention += 1
                        continue
                    }
                    report.completedRecords += 1
                case .unperformed:
                    updatedPlan.items[index].status = .skipped
                    updatedPlan.items[index].issue = .sourceMissing
                    updatedPlan.items[index].finishedAt = clock.now
                    report.markedUnperformed += 1
                case .ambiguous:
                    updatedPlan.items[index].status = .needsReconciliation
                    updatedPlan.items[index].issue = .unknown
                    report.needsAttention += 1
                }
            }

            // 只有全部条目都已确定时才收尾，否则保持 running 让用户看到待核对。
            if updatedPlan.items.allSatisfy(\.isResolved) {
                updatedPlan.status = updatedPlan.finalStatus()
                updatedPlan.finishedAt = clock.now
            }
            try? await repository.updatePlan(updatedPlan)
        }

        return report
    }

    private enum InspectionOutcome {
        case recorded(OperationRecord)
        case unperformed
        case ambiguous
    }

    private func inspect(
        item: OperationItem,
        plan: OperationPlan,
        root: URL,
        existingRecords: [OperationRecord]
    ) -> InspectionOutcome {
        let action = plan.action
        let sourceURL = try? PathSafety.resolve(relative: item.sourceRelativePath, under: root)
        let sourceExists = sourceURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let sourceMatchesExpected = sourceURL.map {
            FileIdentityCheck.issue(at: $0, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil
        } ?? false

        switch action {
        case .archive:
            // 记录里已有该项结果说明只是日志更新失败，不需要重新判断文件。
            if let existing = existingRecords.first(where: { $0.itemID == item.id }),
               existing.status == .succeeded {
                return .recorded(existing)
            }

            guard let targetRelative = item.targetRelativePath else { return .ambiguous }
            guard let targetURL = try? PathSafety.resolve(relative: targetRelative, under: root) else {
                return .ambiguous
            }
            let targetExists = FileManager.default.fileExists(atPath: targetURL.path)

            // 无论源位置现在有什么（例如浏览器重新下载了同名文件），先在已知目的地核对身份：
            // 优先检查执行器已拿到的 actualRelativePath，再检查目标与冲突后缀候选。
            // 只要找到身份一致的文件，说明归档确实已完成，立即补记。
            var candidates = Self.candidateTargets(for: targetRelative, policy: plan.collisionPolicy)
            if let actual = item.actualRelativePath {
                candidates.removeAll { $0 == actual }
                candidates.insert(actual, at: 0)
            }
            for relative in candidates {
                guard let url = try? PathSafety.resolve(relative: relative, under: root),
                      FileIdentityCheck.issue(at: url, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil,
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
            if sourceMatchesExpected, !targetExists {
                return .unperformed
            }
            return .ambiguous

        case .trash:
            if let existing = existingRecords.first(where: { $0.itemID == item.id }),
               existing.status == .succeeded {
                return .recorded(existing)
            }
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
            if let existing = existingRecords.first(where: { $0.itemID == item.id }),
               existing.status == .succeeded {
                return .recorded(existing)
            }
            let targetURL = item.targetRelativePath.flatMap {
                try? PathSafety.resolve(relative: $0, under: root)
            }
            let targetExists = targetURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

            if !sourceExists, targetExists {
                // 原位置上必须就是被恢复的那个文件（移回原处保留 inode）。别的同名文件不能补记成功，
                // 否则会把它的版本写进原文件的索引。
                guard let targetURL,
                      FileIdentityCheck.issue(at: targetURL, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil,
                      let targetVersion = try? FileInspection.version(at: targetURL)
                else { return .ambiguous }
                return .recorded(makeRecord(
                    item: item,
                    plan: plan,
                    resultingRelative: item.targetRelativePath,
                    resultingTrash: nil,
                    versionAfter: targetVersion
                ))
            }
            if sourceExists, !targetExists { return .unperformed }
            return .ambiguous

        case .restoreFromTrash:
            // 废纸篓恢复：源在授权根之外，只能判断目标位置。
            if let existing = existingRecords.first(where: { $0.itemID == item.id }),
               existing.status == .succeeded {
                return .recorded(existing)
            }
            guard let targetRelative = item.targetRelativePath,
                  let targetURL = try? PathSafety.resolve(relative: targetRelative, under: root)
            else { return .ambiguous }

            if FileManager.default.fileExists(atPath: targetURL.path) {
                // 同样只认身份一致的文件；原位置上是别的同名文件时无法断定，交给用户。
                guard FileIdentityCheck.issue(at: targetURL, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil,
                      let targetVersion = try? FileInspection.version(at: targetURL)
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
            categoryID: plan.targetCategoryID,
            status: .succeeded,
            issue: nil,
            recordedAt: clock.now,
            restoresRecordID: plan.restoresRecordID,
            origin: plan.origin,
            isDirectory: item.isDirectory
        )
    }
}
