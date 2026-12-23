import Foundation

/// 执行结果。
struct ExecutionOutcome: Sendable {
    var plan: OperationPlan
    /// 是否因为记账失败而中断（剩余条目未执行）。
    var abortedByLoggingFailure: Bool
    /// 是否因为用户停止而中断。
    var stoppedByUser: Bool
}

/// 停止标志。
///
/// 与执行器分开保存，使得文件操作进行中（actor 被占用）时，
/// 界面仍能立即登记"停止后续项"，不需要等待当前项完成。
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.withLock { value }
    }

    func set() {
        lock.withLock { value = true }
    }

    func reset() {
        lock.withLock { value = false }
    }
}

/// 「还是不是当初那一份文件」的统一判断。执行器与恢复服务共用，避免界面说能恢复、执行时却拒绝。
///
/// 同卷内的重命名（归档、移到废纸篓、移回原处）都保留设备号与 inode，所以身份就是判断依据：
/// 原地编辑只改大小与修改时间，仍是同一个文件，移回原处不会丢内容，也不会覆盖（RENAME_EXCL）。
/// 身份不同说明已被替换（另存、重新下载、废纸篓被清空后又落进一个同名文件），绝不能当成原文件搬动。
/// 不比较 ctime：每次重命名都会改变它。
enum FileIdentityCheck {
    /// 返回 nil 表示 `url` 上是预期类型的条目且身份与 `expected` 一致；否则返回不能操作的原因。
    static func issue(at url: URL, expected: FileVersion, allowDirectory: Bool = false) -> OperationIssue? {
        guard let fileType = try? FileInspection.fileType(at: url) else { return .sourceMissing }
        if allowDirectory {
            guard fileType == .directory, !FileInspection.isPackage(at: url) else { return .notRegularFile }
        } else {
            guard fileType == .regular else { return .notRegularFile }
        }
        guard let current = try? FileInspection.version(at: url) else { return .identityUnavailable }
        guard current.identity == expected.identity else { return .sourceChanged }
        return nil
    }

    /// 判断路径是否仍位于废纸篓目录（路径段包含 `.Trash` 或 `.Trashes`）内。
    static func isInsideTrash(_ url: URL) -> Bool {
        let components = url.standardizedFileURL.pathComponents.dropLast()
        return components.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }
}

/// 文件操作执行器。
///
/// 关键不变量：
/// 1. 只处理本次确认计划中的条目，每批只有一种动作。
/// 2. 计划与条目先落盘；落盘失败不改任何文件。
/// 3. 执行前重新读取实际身份、版本与目标目录；不一致就跳过。
/// 4. 使用不会覆盖的底层语义；仅 fileExists 预检查不足以消除冲突。
/// 5. 每完成一项立即记账；记账失败则停止后续文件操作，保留该项供重启核对。
/// 6. 不把批量操作承诺为一个可整体回滚的事务。
actor OperationExecutor {
    private let repository: any Repository
    private let mutator: any FileSystemMutating
    private let access: any DirectoryAccessing
    private let clock: any DateProviding
    private let thresholds: AppThresholds

    /// 用户点击"停止"后置位，仅阻止后续条目。非隔离，便于执行中随时设置。
    nonisolated let stopFlag = StopFlag()
    /// 同一 plan 只执行一次，防止双击重复处理。
    private var executedPlanIDs: Set<UUID> = []
    /// 上次收尾时没能落盘的最终计划（例如磁盘刚满）。保留在内存里供后续执行或重新核对时重试。
    private var unsavedFinalPlans: [UUID: OperationPlan] = [:]

    init(
        repository: any Repository,
        mutator: any FileSystemMutating = POSIXFileSystemMutator(),
        access: any DirectoryAccessing,
        clock: any DateProviding = SystemDateProvider(),
        thresholds: AppThresholds = .default
    ) {
        self.repository = repository
        self.mutator = mutator
        self.access = access
        self.clock = clock
        self.thresholds = thresholds
    }

    func requestStop() {
        stopFlag.set()
    }

    /// 执行一个已确认的计划。
    func execute(
        plan: OperationPlan,
        grant: DirectoryGrant,
        chainStop: StopFlag? = nil,
        onItemUpdate: (@Sendable (OperationItem) -> Void)? = nil
    ) async throws -> ExecutionOutcome {
        guard plan.status == .confirmed, !plan.items.isEmpty else {
            return ExecutionOutcome(plan: plan, abortedByLoggingFailure: false, stoppedByUser: false)
        }
        guard plan.grantID == grant.id else {
            throw ExecutorError.planGrantMismatch
        }
        // 同一计划只执行一次。
        guard !executedPlanIDs.contains(plan.id) else {
            return ExecutionOutcome(plan: plan, abortedByLoggingFailure: false, stoppedByUser: false)
        }
        executedPlanIDs.insert(plan.id)
        stopFlag.reset()
        await flushUnsavedFinalPlans()

        // 步骤 1：先把 running 状态落盘。失败则完全不触碰文件。
        var running = plan
        running.status = .running
        do {
            // 用 savePlan 而非 updatePlan：计划可能尚未入仓储，
            // 执行器必须自己保证"持久化失败不改文件"。
            try await repository.savePlan(running)
        } catch {
            executedPlanIDs.remove(plan.id)
            throw ExecutorError.planPersistenceFailed
        }

        let grantAccess: GrantAccess
        do {
            grantAccess = try access.beginAccess(grant: grant)
        } catch {
            // 授权不可用：全部标记为跳过，不触碰文件。
            var failed = running
            for index in failed.items.indices {
                failed.items[index].status = .skipped
                failed.items[index].issue = .grantUnavailable
                failed.items[index].finishedAt = clock.now
            }
            failed.status = .completedWithIssues
            failed.finishedAt = clock.now
            let saved = await saveFinalPlan(failed)
            return ExecutionOutcome(plan: failed, abortedByLoggingFailure: !saved, stoppedByUser: false)
        }
        defer { grantAccess.end() }

        let root = grantAccess.rootURL
        var abortedByLoggingFailure = false
        var stoppedByUser = false

        for index in running.items.indices {
            // 执行器的停止标记会为每个计划重置，整条自动整理链的停止标记必须保留。
            if stopFlag.isSet || chainStop?.isSet == true {
                running.items[index].status = .skipped
                running.items[index].issue = .userStopped
                running.items[index].finishedAt = clock.now
                stoppedByUser = true
                onItemUpdate?(running.items[index])
                continue
            }

            var item = running.items[index]

            // 步骤 2：执行前复核。类别先取条目自己的（混合类别批次），旧计划回落到计划上的那个。
            let validation = validate(
                item: item,
                action: running.action,
                root: root,
                categoryID: item.categoryID ?? running.targetCategoryID,
                origin: running.origin
            )
            if case let .invalid(issue) = validation {
                item.status = .skipped
                item.issue = issue
                item.finishedAt = clock.now
                running.items[index] = item
                onItemUpdate?(item)
                // 跳过也要记账；记账失败则停止后续。
                if !(await persist(item: item, plan: &running, root: root)) {
                    abortedByLoggingFailure = true
                    break
                }
                continue
            }

            // 步骤 3：先记录并持久化 executing，再动文件。
            item.status = .executing
            item.startedAt = clock.now
            running.items[index] = item
            do {
                try await repository.updatePlan(running)
            } catch {
                // 无法记录 executing：从未动过文件，直接标记为跳过并停止后续。
                abortedByLoggingFailure = true
                running.items[index].status = .skipped
                running.items[index].issue = nil
                running.items[index].finishedAt = clock.now
                break
            }
            onItemUpdate?(item)

            // 步骤 4：执行文件操作。
            let result = perform(
                item: item,
                action: running.action,
                root: root,
                categoryID: item.categoryID ?? running.targetCategoryID,
                policy: running.collisionPolicy
            )

            switch result {
            case let .success(actualRelative, actualTrash, bookmark):
                item.status = .succeeded
                item.actualRelativePath = actualRelative
                item.actualTrashPath = actualTrash
                item.trashBookmark = bookmark
                item.finishedAt = clock.now
            case let .skipped(issue):
                item.status = .skipped
                item.issue = issue
                item.finishedAt = clock.now
            case let .failed(issue):
                item.status = .failed
                item.issue = issue
                item.finishedAt = clock.now
            case .indeterminate:
                // 文件可能已移动但没有拿到确认。保留待核对，绝不猜。
                item.status = .needsReconciliation
                item.finishedAt = clock.now
            }

            running.items[index] = item
            onItemUpdate?(item)

            // 步骤 5：立即记账。失败则停止后续文件操作。
            if !(await persist(item: item, plan: &running, root: root)) {
                abortedByLoggingFailure = true
                if item.status == .succeeded {
                    // 已执行但记账失败：保留待核对，等重启核对补记。
                    running.items[index].status = .needsReconciliation
                }
                break
            }
        }

        // 收尾：从未开始执行（prepared）的条目直接标记为跳过（与核对服务结论一致）；
        // 仍是 executing 的条目交给启动核对，不盲目重试。
        for index in running.items.indices {
            switch running.items[index].status {
            case .prepared:
                running.items[index].status = .skipped
                running.items[index].issue = nil
                running.items[index].finishedAt = clock.now
            case .executing:
                running.items[index].status = .needsReconciliation
            default:
                break
            }
        }

        running.status = running.finalStatus()
        running.finishedAt = clock.now
        let saved = await saveFinalPlan(running)

        return ExecutionOutcome(
            plan: running,
            abortedByLoggingFailure: abortedByLoggingFailure || !saved,
            stoppedByUser: stoppedByUser
        )
    }

    /// 重试落盘之前没能保存的最终计划。返回目标范围内的计划是否全部落盘成功。
    @discardableResult
    func flushUnsavedFinalPlans(grantID: UUID? = nil) async -> Bool {
        guard !unsavedFinalPlans.isEmpty else { return true }
        var allSaved = true
        for (id, plan) in unsavedFinalPlans {
            if let grantID, plan.grantID != grantID { continue }
            do {
                try await repository.updatePlan(plan)
                unsavedFinalPlans.removeValue(forKey: id)
            } catch {
                allSaved = false
            }
        }
        return allSaved
    }

    /// 清除操作记录后丢弃内存里未落盘的计划，避免下一次重试把旧计划写回仓储。
    func discardUnsavedFinalPlans() {
        unsavedFinalPlans.removeAll()
    }

    private func saveFinalPlan(_ plan: OperationPlan) async -> Bool {
        do {
            try await repository.updatePlan(plan)
            unsavedFinalPlans.removeValue(forKey: plan.id)
            return true
        } catch {
            unsavedFinalPlans[plan.id] = plan
            return false
        }
    }

    // MARK: 记账

    /// 写一条操作记录并更新计划。返回 false 表示记账失败。
    private func persist(item: OperationItem, plan: inout OperationPlan, root: URL) async -> Bool {
        let versionAfter: FileVersion?
        if item.status == .succeeded {
            let resultingURL = item.actualRelativePath.map { root.appendingPathComponent($0) }
                ?? item.actualTrashPath.map { URL(fileURLWithPath: $0) }
            versionAfter = resultingURL.flatMap { try? FileInspection.version(at: $0) }
        } else {
            versionAfter = nil
        }
        let record = OperationRecord(
            planID: plan.id,
            itemID: item.id,
            fileID: item.fileID,
            grantID: plan.grantID,
            action: plan.action,
            originalRelativePath: item.sourceRelativePath,
            originalDisplayName: (item.sourceRelativePath as NSString).lastPathComponent,
            resultingRelativePath: item.actualRelativePath,
            resultingTrashPath: item.actualTrashPath,
            trashBookmark: item.trashBookmark,
            versionBefore: item.expectedVersion,
            versionAfter: versionAfter,
            categoryID: item.categoryID ?? plan.targetCategoryID,
            status: item.status,
            issue: item.issue,
            recordedAt: clock.now,
            restoresRecordID: plan.restoresRecordID,
            origin: plan.origin,
            isDirectory: item.isDirectory
        )

        do {
            // 记录与计划在同一次写入里落盘：整份状态只编码、fsync 一次，
            // 也不会留下「记录已写、计划还显示执行中」的中间态。
            try await repository.appendRecordAndUpdatePlan(record, plan: plan)
        } catch {
            return false
        }
        return true
    }

    // MARK: 校验

    private enum Validation {
        case valid(URL)
        case invalid(OperationIssue)
    }

    private func validate(
        item: OperationItem,
        action: OperationAction,
        root: URL,
        categoryID: String?,
        origin: PlanOrigin
    ) -> Validation {
        // 从废纸篓恢复：源在授权根之外，必须走书签校验，不能套用根目录约束。
        if action == .restoreFromTrash {
            guard item.targetRelativePath != nil else {
                return .invalid(.targetDirectoryUnavailable)
            }
            guard item.trashBookmark != nil else {
                return .invalid(.identityUnavailable)
            }
            return .valid(root)
        }

        let sourceURL: URL
        do {
            sourceURL = try PathSafety.resolve(relative: item.sourceRelativePath, under: root)
            try PathSafety.ensureNoSymbolicLinkInParents(of: sourceURL, under: root)
        } catch PathSafetyError.escapesGrant, PathSafetyError.notRelative {
            return .invalid(.pathEscapesGrant)
        } catch PathSafetyError.containsSymbolicLink {
            return .invalid(.symbolicLinkChain)
        } catch {
            return .invalid(.pathEscapesGrant)
        }

        guard let fileType = try? FileInspection.fileType(at: sourceURL) else {
            return .invalid(.sourceMissing)
        }
        if item.isDirectory {
            // 文件夹只允许在手动操作中被移动；自动整理永不触碰文件夹。
            guard origin == .manual else {
                return .invalid(.notRegularFile)
            }
            guard fileType == .directory, !FileInspection.isPackage(at: sourceURL) else {
                return .invalid(.notRegularFile)
            }
        } else {
            guard fileType == .regular else {
                return .invalid(.notRegularFile)
            }
        }

        guard let current = try? FileInspection.version(at: sourceURL) else {
            return .invalid(.identityUnavailable)
        }
        // 锁定的文件改名一定失败（EPERM）。在动文件之前就说清楚原因，别把它记成「未知错误」。
        if FileInspection.isLocked(at: sourceURL) {
            return .invalid(.fileLocked)
        }
        // 身份必须一致；版本变化说明文件已被修改或替换，旧计划失效。
        guard current.identity == item.expectedVersion.identity else {
            return .invalid(.sourceChanged)
        }
        // 恢复只要求身份一致（见 FileIdentityCheck）：归档后被原地编辑过的文件仍是同一个文件，
        // 可以移回原处；以前这里也比大小与时间，界面提供「恢复」却每次都以「已变化」失败。
        // 归档／移到废纸篓仍要求版本一致：用户确认的是预览时的那个版本。
        if action != .restore {
            if item.isDirectory {
                guard abs(current.modifiedAt.timeIntervalSince(item.expectedVersion.modifiedAt)) < 0.001 else {
                    return .invalid(.sourceChanged)
                }
            } else {
                // 时间允许 1 毫秒容差：旧版本状态文件以毫秒保存时间，往返后约 2.4% 的文件会差一个
                // 浮点最后一位。精确相等会把没改过的文件判成「已变化」，导致重启后无法恢复。
                guard current.size == item.expectedVersion.size,
                      abs(current.modifiedAt.timeIntervalSince(item.expectedVersion.modifiedAt)) < 0.001
                else {
                    return .invalid(.sourceChanged)
                }
            }
        }

        if action == .archive {
            guard let categoryID,
                  FileKind.from(categoryID: categoryID) != nil
                    || categoryID == FolderArchive.categoryID
                    || ArchiveCategories.category(id: categoryID) != nil
            else {
                return .invalid(.targetDirectoryUnavailable)
            }
        }

        if action == .restore {
            guard item.targetRelativePath != nil else {
                return .invalid(.targetDirectoryUnavailable)
            }
        }

        return .valid(sourceURL)
    }

    // MARK: 执行

    private enum PerformResult {
        case success(actualRelative: String?, actualTrash: String?, trashBookmark: Data?)
        case skipped(OperationIssue)
        case failed(OperationIssue)
        /// 操作已下发但结果不确定（例如记账前崩溃、系统未返回位置）。
        case indeterminate
    }

    /// 底层改名被拒绝时，给出能说明原因的具体结论，而不是笼统的「未知错误」。
    ///
    /// - EPERM：文件带 UF_IMMUTABLE／SF_IMMUTABLE（Finder「已锁定」），或系统拒绝这次改名。
    /// - ENOTSUP：这个卷不支持 RENAME_EXCL（例如 exFAT）。绝不退回会覆盖的改名方式。
    /// - EACCES：没有写入权限。
    static func issue(forRejectedCode code: Int32) -> OperationIssue {
        switch code {
        case EPERM: .fileLocked
        case ENOTSUP: .volumeUnsupported
        case EACCES: .permissionDenied
        default: .unknown
        }
    }

    /// 条目里是否出现了「这个卷不支持安全移动」的失败。
    static func containsUnsupportedVolume(_ plan: OperationPlan) -> Bool {
        plan.items.contains { $0.status == .failed && $0.issue == .volumeUnsupported }
    }

    private func perform(
        item: OperationItem,
        action: OperationAction,
        root: URL,
        categoryID: String?,
        policy: CollisionPolicy
    ) -> PerformResult {
        switch action {
        case .archive:
            return performArchive(item: item, root: root, categoryID: categoryID, policy: policy)
        case .trash:
            return performTrash(item: item, root: root)
        case .restore:
            return performRestore(item: item, root: root)
        case .restoreFromTrash:
            return performRestoreFromTrash(item: item, root: root)
        }
    }
    private func performArchive(
        item: OperationItem,
        root: URL,
        categoryID: String?,
        policy: CollisionPolicy
    ) -> PerformResult {
        guard let categoryID else {
            return .skipped(.targetDirectoryUnavailable)
        }

        let sourceURL: URL
        do {
            sourceURL = try PathSafety.resolve(relative: item.sourceRelativePath, under: root)
        } catch {
            return .skipped(.pathEscapesGrant)
        }

        // 目标目录解析：新的直观类别（文档／软件／图片…）和文件夹归档直接放在根下；
        // 旧的手动归档类别保留在「已归档」子目录，避免两套结构混在一起。
        let targetDirectory: URL
        let relativeDirectory: String
        if let kind = FileKind.from(categoryID: categoryID) {
            relativeDirectory = kind.directoryName
            targetDirectory = root.appendingPathComponent(kind.directoryName, isDirectory: true)
        } else if categoryID == FolderArchive.categoryID {
            relativeDirectory = FolderArchive.directoryName
            targetDirectory = root.appendingPathComponent(FolderArchive.directoryName, isDirectory: true)
        } else if let legacy = ArchiveCategories.category(id: categoryID) {
            relativeDirectory = "\(ArchiveCategories.archiveRootName)/\(legacy.directoryName)"
            targetDirectory = root
                .appendingPathComponent(ArchiveCategories.archiveRootName, isDirectory: true)
                .appendingPathComponent(legacy.directoryName, isDirectory: true)
        } else {
            return .skipped(.targetDirectoryUnavailable)
        }

        if item.isDirectory {
            let stdSource = sourceURL.standardizedFileURL.path
            let stdTarget = targetDirectory.standardizedFileURL.path
            if stdSource == stdTarget || stdTarget.hasPrefix(stdSource + "/") {
                return .skipped(.pathEscapesGrant)
            }
        }

        // 目录只在确认含有该目标的操作后才创建。
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: targetDirectory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                return .skipped(.targetDirectoryUnavailable)
            }
            // 已存在的目录同样不能是符号链接，避免越界写入。
            if (try? FileInspection.fileType(at: targetDirectory)) == .symlink {
                return .skipped(.symbolicLinkChain)
            }
        } else {
            do {
                try mutator.createDirectory(at: targetDirectory)
            } catch {
                return .failed(.targetDirectoryUnavailable)
            }
        }

        let fileName = (item.sourceRelativePath as NSString).lastPathComponent
        let targetURL = targetDirectory.appendingPathComponent(fileName, isDirectory: false)

        do {
            try PathSafety.ensureNoSymbolicLinkInParents(of: targetURL, under: root)
        } catch {
            return .skipped(.symbolicLinkChain)
        }

        var finalFileName = fileName
        do {
            // 目标文件名按原样字节传给系统（见 `moveWithoutOverwrite(from:toParent:leafName:)`），
            // 否则 NFC 的文件名会被改写成 NFD。
            try mutator.moveWithoutOverwrite(from: sourceURL, toParent: targetDirectory, leafName: fileName)
        } catch FileSystemMutationError.targetExists {
            // 手动整理：同名跳过，让用户自己处理。
            guard policy == .appendSuffix else { return .skipped(.targetExists) }

            // 自动整理：重复下载同名文件很常见（整理走原文件后，浏览器会直接沿用原名）。
            // 依次尝试「名称 (2).扩展名」…，每一次仍是原子的 RENAME_EXCL，绝不覆盖。
            let stem = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            var placed: String?
            for number in 2...99 {
                let candidate = ext.isEmpty ? "\(stem) (\(number))" : "\(stem) (\(number)).\(ext)"
                do {
                    try mutator.moveWithoutOverwrite(from: sourceURL, toParent: targetDirectory, leafName: candidate)
                    placed = candidate
                    break
                } catch FileSystemMutationError.targetExists {
                    continue
                } catch let FileSystemMutationError.operationRejected(code) {
                    return .failed(Self.issue(forRejectedCode: code))
                } catch {
                    return .failed(.unknown)
                }
            }
            guard let placed else { return .skipped(.targetExists) }
            finalFileName = placed
        } catch let FileSystemMutationError.operationRejected(code) {
            return .failed(Self.issue(forRejectedCode: code))
        } catch {
            return .failed(.unknown)
        }

        let relative = [relativeDirectory, finalFileName].joined(separator: "/")
        return .success(actualRelative: relative, actualTrash: nil, trashBookmark: nil)
    }

    private func performTrash(item: OperationItem, root: URL) -> PerformResult {
        let sourceURL: URL
        do {
            sourceURL = try PathSafety.resolve(relative: item.sourceRelativePath, under: root)
        } catch {
            return .skipped(.pathEscapesGrant)
        }

        do {
            let resulting = try mutator.moveToTrash(sourceURL)
            // 立即为废纸篓位置创建书签。M0 实测重启后仍可用，
            // 但废纸篓被清空后同样会失效，因此只作为"有条件的恢复"。
            let bookmark = try? resulting.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            return .success(actualRelative: nil, actualTrash: resulting.path, trashBookmark: bookmark)
        } catch FileSystemMutationError.trashUnavailable {
            // 系统报错时文件多半根本没动（被锁定、所在卷没有废纸篓…）。原处仍是同一个文件，
            // 就是明确的失败；以前一律记成「结果不明」，计划带着待核对项结束，提示永远不消失。
            if FileIdentityCheck.issue(at: sourceURL, expected: item.expectedVersion, allowDirectory: item.isDirectory) == nil {
                return .failed(.unknown)
            }
            // 原处已不见又拿不到新位置：可能已部分完成，不能猜，交给核对。
            return .indeterminate
        } catch {
            return .failed(.unknown)
        }
    }

    private func performRestore(item: OperationItem, root: URL) -> PerformResult {
        guard let targetRelative = item.targetRelativePath else {
            return .skipped(.targetDirectoryUnavailable)
        }
        let sourceURL: URL
        let targetURL: URL
        do {
            sourceURL = try PathSafety.resolve(relative: item.sourceRelativePath, under: root)
            targetURL = try PathSafety.resolve(relative: targetRelative, under: root)
            try PathSafety.ensureNoSymbolicLinkInParents(of: targetURL, under: root, allowMissingParents: true)
        } catch {
            return .skipped(.pathEscapesGrant)
        }

        let parent = targetURL.deletingLastPathComponent()
        if (try? FileInspection.fileType(at: parent)) == nil {
            do {
                try mutator.createDirectory(at: parent)
            } catch {
                return .failed(.targetDirectoryUnavailable)
            }
        }
        do {
            try PathSafety.ensureNoSymbolicLinkInParents(of: targetURL, under: root)
        } catch {
            return .skipped(.pathEscapesGrant)
        }

        do {
            // 恢复也要把原文件名按原样字节写回：否则归档时没改的名字，恢复时反倒被改成 NFD。
            // 名字取自记录里的相对路径（扫描时列出来的原样字符串），不从 URL 取：URL 会分解它。
            try mutator.moveWithoutOverwrite(
                from: sourceURL,
                toParent: parent,
                leafName: (targetRelative as NSString).lastPathComponent
            )
        } catch FileSystemMutationError.targetExists {
            return .skipped(.targetExists)
        } catch let FileSystemMutationError.operationRejected(code) {
            return .failed(Self.issue(forRejectedCode: code))
        } catch {
            return .failed(.unknown)
        }
        return .success(actualRelative: targetRelative, actualTrash: nil, trashBookmark: nil)
    }

    /// 从废纸篓恢复。
    ///
    /// 源路径在授权目录之外（系统废纸篓），因此不走 `PathSafety` 的根目录约束，
    /// 而是必须用记录里保存的 security-scoped bookmark 解析。
    /// 文件已不存在（废纸篓被清空）或书签失效时，明确失败，不猜测路径。
    private func performRestoreFromTrash(item: OperationItem, root: URL) -> PerformResult {
        guard let bookmark = item.trashBookmark else {
            return .skipped(.identityUnavailable)
        }
        guard let targetRelative = item.targetRelativePath else {
            return .skipped(.targetDirectoryUnavailable)
        }

        var isStale = false
        guard let trashURL = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return .skipped(.identityUnavailable)
        }

        let started = trashURL.startAccessingSecurityScopedResource()
        defer { if started { trashURL.stopAccessingSecurityScopedResource() } }

        guard FileManager.default.fileExists(atPath: trashURL.path) else {
            // 废纸篓被清空，或用户手动删掉了。
            return .skipped(.sourceMissing)
        }

        // 书签按路径优先解析：原文件被清空后，同一路径上另一个同名文件也会解析成功（isStale 为真，
        // 甚至原文件仍在别处时也一样）。所以无论 isStale 与否都必须核对身份，不一致就不动它。
        if let issue = FileIdentityCheck.issue(
            at: trashURL,
            expected: item.expectedVersion,
            allowDirectory: item.isDirectory
        ) {
            return .skipped(issue)
        }

        // 书签也会跟随同一个 inode 解析到新位置：如果用户已经把文件从废纸篓移走（如 Finder「放回原处」
        // 或拖到其他文件夹），解析出的路径已不在废纸篓内，绝不能再把它从用户放的地方搬回来。
        guard Self.isInsideTrash(trashURL) else {
            return .skipped(.sourceMissing)
        }

        guard let targetURL = try? PathSafety.resolve(relative: targetRelative, under: root),
              (try? PathSafety.ensureNoSymbolicLinkInParents(of: targetURL, under: root, allowMissingParents: true)) != nil else {
            return .skipped(.pathEscapesGrant)
        }
        let parent = targetURL.deletingLastPathComponent()
        if (try? FileInspection.fileType(at: parent)) == nil {
            do {
                try mutator.createDirectory(at: parent)
            } catch {
                return .failed(.targetDirectoryUnavailable)
            }
        }
        guard (try? PathSafety.ensureNoSymbolicLinkInParents(of: targetURL, under: root)) != nil else {
            return .skipped(.pathEscapesGrant)
        }
        if (try? FileInspection.fileType(at: targetURL)) != nil {
            return .skipped(.targetExists)
        }

        do {
            // 从废纸篓恢复也要保留原来的名字写法（取自记录，不从 URL 取：URL 会分解它）。
            try mutator.moveWithoutOverwrite(
                from: trashURL,
                toParent: parent,
                leafName: (targetRelative as NSString).lastPathComponent
            )
        } catch FileSystemMutationError.targetExists {
            return .skipped(.targetExists)
        } catch let FileSystemMutationError.operationRejected(code) {
            return .failed(Self.issue(forRejectedCode: code))
        } catch {
            return .failed(.permissionDenied)
        }
        return .success(actualRelative: targetRelative, actualTrash: nil, trashBookmark: nil)
    }

    static func isInsideTrash(_ url: URL) -> Bool {
        FileIdentityCheck.isInsideTrash(url)
    }
}

enum ExecutorError: Error, Equatable {
    case planGrantMismatch
    case planPersistenceFailed
}
