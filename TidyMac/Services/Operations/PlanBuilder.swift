import Foundation

/// 把用户在界面上的选择变成可执行的计划。
///
/// 纯函数：不读文件系统、不碰应用状态，只做「选了什么 → 搬到哪」的校验与组装。
/// AppModel 负责先确认存储与授权可用，再交给这里；执行仍然只由 `OperationExecutor` 完成。
enum PlanBuilder {
    enum Failure: Error, Equatable {
        case nothingSelected
        case mixedActions
        case missingCategory
        case notConfirmed
        case unavailableSelection
        case storageUnavailable
    }

    /// 按 ID 取回勾选的条目，并带上用户在窗口里临时改的类别。
    ///
    /// 窗口以 ID 集合保存勾选状态，不能依赖 ReviewItem 初始为 false 的 isSelected。
    static func selection(
        ids: Set<UUID>,
        from reviewItems: [ReviewItem],
        categoryOverrides: [UUID: String]
    ) throws -> [ReviewItem] {
        guard !ids.isEmpty else { throw Failure.nothingSelected }
        let selected = reviewItems.filter { ids.contains($0.id) }
        guard selected.count == ids.count,
              selected.allSatisfy({ $0.suppression == nil }) else {
            throw Failure.unavailableSelection
        }
        return selected.map { item in
            var copy = item
            copy.isSelected = true
            copy.overriddenCategoryID = categoryOverrides[item.id]
            return copy
        }
    }

    /// 由选中项构造归档或废纸篓计划。一批只能有一个动作、一个归档类别。
    static func reviewPlan(
        action: OperationAction,
        items: [ReviewItem],
        fallbackCategoryID: String?,
        grantID: UUID,
        now: Date
    ) throws -> OperationPlan {
        let actionable = items.filter(\.isSelected)
        guard !actionable.isEmpty else { throw Failure.nothingSelected }

        var operationItems: [OperationItem] = []
        // 归档批次必须落在一个类别上，否则执行前无法确定目标目录。
        var resolvedCategories: Set<String> = []

        for item in actionable {
            switch action {
            case .archive:
                // 用户改过的类别优先，其次是建议，最后是调用方给的兜底类别。
                // needsReview 的文件必须由用户明确选择类别才能归档。
                guard let category = item.overriddenCategoryID
                        ?? item.suggestion.kind.categoryID
                        ?? fallbackCategoryID,
                      let directoryName = archiveDirectoryName(for: category)
                else { throw Failure.missingCategory }

                resolvedCategories.insert(category)
                operationItems.append(OperationItem(
                    fileID: item.file.id,
                    sourceRelativePath: item.file.relativePath,
                    targetRelativePath: "\(directoryName)/\(item.file.displayName)",
                    expectedVersion: item.file.version
                ))
            case .trash:
                operationItems.append(OperationItem(
                    fileID: item.file.id,
                    sourceRelativePath: item.file.relativePath,
                    targetRelativePath: nil,
                    expectedVersion: item.file.version
                ))
            case .restore, .restoreFromTrash:
                throw Failure.mixedActions
            }
        }

        // 一批只能有一个归档类别，避免一次确认里出现多个去向难以复核。
        guard resolvedCategories.count <= 1 else { throw Failure.mixedActions }

        return OperationPlan(
            grantID: grantID,
            action: action,
            targetCategoryID: action == .archive ? resolvedCategories.first : nil,
            items: operationItems,
            status: .confirmed,
            createdAt: now,
            confirmedAt: now
        )
    }

    /// 为选中的顶层文件夹构造手动计划（移入「文件夹」或移到废纸篓）。
    static func folderPlan(
        action: OperationAction,
        folderIDs: Set<String>,
        available: [TopLevelFolder],
        grantID: UUID,
        now: Date
    ) throws -> OperationPlan {
        guard !folderIDs.isEmpty else { throw Failure.nothingSelected }
        guard action == .archive || action == .trash else { throw Failure.mixedActions }

        let selected = available.filter { folderIDs.contains($0.id) }
        guard selected.count == folderIDs.count else { throw Failure.unavailableSelection }

        let items = selected.map { folder in
            OperationItem(
                fileID: UUID(),
                sourceRelativePath: folder.relativePath,
                targetRelativePath: action == .archive
                    ? "\(FolderArchive.directoryName)/\(folder.displayName)"
                    : nil,
                expectedVersion: folder.version,
                isDirectory: true
            )
        }

        return OperationPlan(
            grantID: grantID,
            action: action,
            targetCategoryID: action == .archive ? FolderArchive.categoryID : nil,
            items: items,
            status: .confirmed,
            createdAt: now,
            confirmedAt: now,
            origin: .manual,
            collisionPolicy: .skip
        )
    }

    /// 类别 ID → 目标目录相对路径（不含文件名）。
    ///
    /// 与 `OperationExecutor.performArchive` 使用同一套规则：
    /// 直观类别（文档／软件／图片…）和文件夹归档直接放在根下；旧的手动类别保留在「已归档」下。
    /// 抽成一处避免「预览说的位置」与「实际移动到的位置」走偏。
    static func archiveDirectoryName(for categoryID: String) -> String? {
        if let kind = FileKind.from(categoryID: categoryID) {
            return kind.directoryName
        }
        if categoryID == FolderArchive.categoryID {
            return FolderArchive.directoryName
        }
        if let legacy = ArchiveCategories.category(id: categoryID) {
            return "\(ArchiveCategories.archiveRootName)/\(legacy.directoryName)"
        }
        return nil
    }
}
