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

    /// 由选中项构造归档或废纸篓计划。一批只能有一个动作；归档类别可以每项不同。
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
                    categoryID: category,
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

        // 一批可以有多个归档类别：确认弹窗逐条列出每个文件的目标路径，足够复核。
        // 计划上的类别只在整批同一个类别时保留（兼容旧记录与依赖它的界面）。
        let singleCategory = resolvedCategories.count == 1 ? resolvedCategories.first : nil

        return OperationPlan(
            grantID: grantID,
            action: action,
            targetCategoryID: action == .archive ? singleCategory : nil,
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
