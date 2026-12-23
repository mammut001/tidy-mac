import Foundation

// MARK: - 动作类型

/// 第一版只支持两种文件变更。二者必须分开提交，不存在含义模糊的"清理"。
enum OperationAction: String, Sendable, Codable {
    /// 移动到授权目录内的 `已归档/<类别>`。
    case archive
    /// 移到系统废纸篓。
    case trash
    /// 恢复：把已归档文件移回原位置。
    case restore
    /// 从废纸篓恢复到原位置。源路径在授权目录之外，需单独校验。
    case restoreFromTrash

    var localizedName: String {
        switch self {
        case .archive: String(localized: "归档", comment: "Operation name: archive a file")
        case .trash: String(localized: "移到废纸篓")
        case .restore: String(localized: "恢复", comment: "Operation name: restore an archived file to its original location")
        case .restoreFromTrash: String(localized: "从废纸篓恢复")
        }
    }

    var isRestore: Bool {
        self == .restore || self == .restoreFromTrash
    }

    /// 同一批次只允许一种动作。
    var isDestructiveToLocation: Bool { !isRestore }
}

// MARK: - 计划来源与冲突策略

/// 计划的发起方式。
///
/// ROADMAP 要求 `confirmed` 代表用户在应用内确认了明确列表。自动整理没有逐次确认，
/// 它依赖用户事先开启「自动整理」并看过预览的长期同意，因此在数据里单独标记，
/// 历史记录与审计都能区分「你点了确认」与「按你的长期设置自动执行」。
enum PlanOrigin: String, Sendable, Codable {
    case manual
    case autoSort
}

/// 目标已存在同名文件时的处理。
enum CollisionPolicy: String, Sendable, Codable {
    /// 跳过并说明（手动整理的默认行为）。
    case skip
    /// 在文件名后加「 (2)」「 (3)」…，仍然不覆盖（自动整理使用：重复下载同名文件很常见）。
    case appendSuffix
}

// MARK: - 计划状态

enum PlanStatus: String, Sendable, Codable {
    case draft
    case confirmed
    case running
    case completed
    case completedWithIssues
    /// 用户取消或执行器拒绝继续。
    case cancelled
}

enum ItemStatus: String, Sendable, Codable {
    case prepared
    case executing
    case succeeded
    case skipped
    case failed
    /// 崩溃或记账失败后状态不明，必须由用户或启动核对处理。
    case needsReconciliation
}

// MARK: - 失败原因

/// 逐项失败／跳过原因。文案在界面层本地化，日志保留稳定代码。
enum OperationIssue: String, Sendable, Codable, CaseIterable {
    case sourceMissing
    case sourceChanged
    case identityUnavailable
    case notRegularFile
    case targetExists
    case targetDirectoryUnavailable
    case pathEscapesGrant
    case symbolicLinkChain
    case grantUnavailable
    case permissionDenied
    /// 文件被锁定（Finder「已锁定」，UF_IMMUTABLE／SF_IMMUTABLE）或系统拒绝改名（EPERM）。
    case fileLocked
    /// 这个卷不支持不覆盖的原子改名（ENOTSUP，例如 exFAT）。
    case volumeUnsupported
    case userStopped
    case unknown

    /// 0.3.2 及更早的版本认识的值。更晚加的值写盘时降级成 `unknown`（精确原因另存），
    /// 否则旧版本解码整份快照失败，会把授权、历史、恢复记录全丢掉、从空白开始。
    static let legacyCases: Set<OperationIssue> = [
        .sourceMissing, .sourceChanged, .identityUnavailable, .notRegularFile, .targetExists,
        .targetDirectoryUnavailable, .pathEscapesGrant, .symbolicLinkChain, .grantUnavailable,
        .permissionDenied, .userStopped, .unknown,
    ]

    /// 写进 `issue` 的值：旧版本不认识的一律写 `unknown`。
    var persistedRawValue: String {
        Self.legacyCases.contains(self) ? rawValue : OperationIssue.unknown.rawValue
    }

    /// 从 `issue`（可能来自更新的版本）和 `issueDetail` 还原：先看精确原因，不认识就退回 `issue`。
    static func persisted(raw: String?, detail: String?) -> OperationIssue? {
        if let detail, let issue = OperationIssue(rawValue: detail) { return issue }
        guard let raw else { return nil }
        return OperationIssue(rawValue: raw) ?? .unknown
    }

    /// 写盘用的一对：`issue` 只写旧版本认识的值，精确原因放 `issueDetail`（与 `issue` 相同时不重复写）。
    /// 两个类型（`OperationItem`、`OperationRecord`）共用，保证行为一致。
    struct Persisted {
        let issue: String?
        let issueDetail: String?

        init(_ issue: OperationIssue?) {
            self.issue = issue?.persistedRawValue
            self.issueDetail = issue.flatMap { $0.persistedRawValue == $0.rawValue ? nil : $0.rawValue }
        }
    }

    var localizedDescription: String {
        switch self {
        case .sourceMissing: String(localized: "源文件已不在原位")
        case .sourceChanged: String(localized: "文件在确认后发生变化")
        case .identityUnavailable: String(localized: "无法确认文件身份")
        case .notRegularFile: String(localized: "不是普通文件")
        case .targetExists: String(localized: "目标位置已有同名文件，已跳过")
        case .targetDirectoryUnavailable: String(localized: "无法创建或访问目标目录")
        case .pathEscapesGrant: String(localized: "路径超出授权范围")
        case .symbolicLinkChain: String(localized: "路径中包含符号链接")
        case .grantUnavailable: String(localized: "目录授权不可用，请重新授权")
        case .permissionDenied: String(localized: "没有写入权限")
        case .fileLocked: String(localized: "文件已锁定，系统不允许移动", comment: "Operation issue: the file has the Finder \"Locked\" flag or the system refused the rename")
        case .volumeUnsupported: String(localized: "这个磁盘不支持安全的移动方式", comment: "Operation issue: the volume does not support RENAME_EXCL, e.g. exFAT")
        case .userStopped: String(localized: "已按你的要求停止")
        case .unknown: String(localized: "未知错误")
        }
    }
}

// MARK: - 计划条目

struct OperationItem: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    let fileID: UUID
    let sourceRelativePath: String
    /// 预期目标相对路径；trash 动作为 nil（位置由系统决定）。
    let targetRelativePath: String?
    /// 归档目标类别。一批里每项可以不同（混合类别批次）；旧状态文件没有这个字段，按计划上的类别算。
    let categoryID: String?
    /// 计划确认时的文件版本。`var` 只为一种情况：卷重新挂载后设备号变了，
    /// 需要把整批记录里的旧设备号换成新的（`RepositoryRules.remapDeviceID`）；其余时候不改。
    var expectedVersion: FileVersion
    var status: ItemStatus
    var issue: OperationIssue?
    /// 实际完成后的相对路径（归档）或系统返回的废纸篓路径（可能不可再访问）。
    var actualRelativePath: String?
    var actualTrashPath: String?
    /// 废纸篓位置的访问书签（若系统允许创建）。
    var trashBookmark: Data?
    var startedAt: Date?
    var finishedAt: Date?
    /// 是否是手动处理的顶层文件夹（默认 false 兼容旧状态文件）。
    let isDirectory: Bool

    init(
        id: UUID = UUID(),
        fileID: UUID,
        sourceRelativePath: String,
        targetRelativePath: String?,
        categoryID: String? = nil,
        expectedVersion: FileVersion,
        status: ItemStatus = .prepared,
        issue: OperationIssue? = nil,
        actualRelativePath: String? = nil,
        actualTrashPath: String? = nil,
        trashBookmark: Data? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        isDirectory: Bool = false
    ) {
        self.id = id
        self.fileID = fileID
        self.sourceRelativePath = sourceRelativePath
        self.targetRelativePath = targetRelativePath
        self.categoryID = categoryID
        self.expectedVersion = expectedVersion
        self.status = status
        self.issue = issue
        self.actualRelativePath = actualRelativePath
        self.actualTrashPath = actualTrashPath
        self.trashBookmark = trashBookmark
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.isDirectory = isDirectory
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        fileID = try c.decode(UUID.self, forKey: .fileID)
        sourceRelativePath = try c.decode(String.self, forKey: .sourceRelativePath)
        targetRelativePath = try c.decodeIfPresent(String.self, forKey: .targetRelativePath)
        categoryID = try c.decodeIfPresent(String.self, forKey: .categoryID)
        expectedVersion = try c.decode(FileVersion.self, forKey: .expectedVersion)
        status = try c.decode(ItemStatus.self, forKey: .status)
        issue = OperationIssue.persisted(raw: try c.decodeIfPresent(String.self, forKey: .issue),
                                         detail: try c.decodeIfPresent(String.self, forKey: .issueDetail))
        actualRelativePath = try c.decodeIfPresent(String.self, forKey: .actualRelativePath)
        actualTrashPath = try c.decodeIfPresent(String.self, forKey: .actualTrashPath)
        trashBookmark = try c.decodeIfPresent(Data.self, forKey: .trashBookmark)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        finishedAt = try c.decodeIfPresent(Date.self, forKey: .finishedAt)
        isDirectory = try c.decodeIfPresent(Bool.self, forKey: .isDirectory) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case id, fileID, sourceRelativePath, targetRelativePath, categoryID, expectedVersion, status
        case issue, issueDetail, actualRelativePath, actualTrashPath, trashBookmark, startedAt, finishedAt, isDirectory
    }

    /// 不用合成的编码：`issue` 只写旧版本认识的值，精确原因另存 `issueDetail`（见 `OperationIssue.legacyCases`）。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(fileID, forKey: .fileID)
        try c.encode(sourceRelativePath, forKey: .sourceRelativePath)
        try c.encodeIfPresent(targetRelativePath, forKey: .targetRelativePath)
        try c.encodeIfPresent(categoryID, forKey: .categoryID)
        try c.encode(expectedVersion, forKey: .expectedVersion)
        try c.encode(status, forKey: .status)
        let persisted = OperationIssue.Persisted(issue)
        try c.encodeIfPresent(persisted.issue, forKey: .issue)
        try c.encodeIfPresent(persisted.issueDetail, forKey: .issueDetail)
        try c.encodeIfPresent(actualRelativePath, forKey: .actualRelativePath)
        try c.encodeIfPresent(actualTrashPath, forKey: .actualTrashPath)
        try c.encodeIfPresent(trashBookmark, forKey: .trashBookmark)
        try c.encodeIfPresent(startedAt, forKey: .startedAt)
        try c.encodeIfPresent(finishedAt, forKey: .finishedAt)
        try c.encode(isDirectory, forKey: .isDirectory)
    }

    var isResolved: Bool {
        switch status {
        case .succeeded, .skipped, .failed: true
        case .prepared, .executing, .needsReconciliation: false
        }
    }
}

// MARK: - 计划

/// 操作计划。`confirmed` 表示用户在应用内确认了明确列表，
/// 不是代码里设一个布尔值来代替授权。
struct OperationPlan: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    let grantID: UUID
    let action: OperationAction
    /// 归档目标类别；其他动作为 nil。
    let targetCategoryID: String?
    /// 恢复操作指回被恢复的原始记录 ID，用于阻止重复恢复。
    let restoresRecordID: UUID?
    var items: [OperationItem]
    var status: PlanStatus
    let createdAt: Date
    var confirmedAt: Date?
    var finishedAt: Date?
    /// 发起方式。旧数据没有该字段，按手动处理。
    let origin: PlanOrigin
    let collisionPolicy: CollisionPolicy

    init(
        id: UUID = UUID(),
        grantID: UUID,
        action: OperationAction,
        targetCategoryID: String?,
        restoresRecordID: UUID? = nil,
        items: [OperationItem],
        status: PlanStatus = .draft,
        createdAt: Date,
        confirmedAt: Date? = nil,
        finishedAt: Date? = nil,
        origin: PlanOrigin = .manual,
        collisionPolicy: CollisionPolicy = .skip
    ) {
        self.id = id
        self.grantID = grantID
        self.action = action
        self.targetCategoryID = targetCategoryID
        self.restoresRecordID = restoresRecordID
        self.items = items
        self.status = status
        self.createdAt = createdAt
        self.confirmedAt = confirmedAt
        self.finishedAt = finishedAt
        self.origin = origin
        self.collisionPolicy = collisionPolicy
    }

    /// 兼容旧状态文件：新增字段缺失时取默认值，不因解码失败丢掉全部历史。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        grantID = try c.decode(UUID.self, forKey: .grantID)
        action = try c.decode(OperationAction.self, forKey: .action)
        targetCategoryID = try c.decodeIfPresent(String.self, forKey: .targetCategoryID)
        restoresRecordID = try c.decodeIfPresent(UUID.self, forKey: .restoresRecordID)
        items = try c.decode([OperationItem].self, forKey: .items)
        status = try c.decode(PlanStatus.self, forKey: .status)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        confirmedAt = try c.decodeIfPresent(Date.self, forKey: .confirmedAt)
        finishedAt = try c.decodeIfPresent(Date.self, forKey: .finishedAt)
        origin = try c.decodeIfPresent(PlanOrigin.self, forKey: .origin) ?? .manual
        collisionPolicy = try c.decodeIfPresent(CollisionPolicy.self, forKey: .collisionPolicy) ?? .skip
    }

    var succeededCount: Int { items.filter { $0.status == .succeeded }.count }
    var skippedCount: Int { items.filter { $0.status == .skipped }.count }
    var failedCount: Int { items.filter { $0.status == .failed }.count }
    var pendingReconciliationCount: Int {
        items.filter { $0.status == .needsReconciliation }.count
    }

    /// 执行结束后批次不可追加，状态由逐项结果决定。
    func finalStatus() -> PlanStatus {
        if pendingReconciliationCount > 0 { return .completedWithIssues }
        if failedCount > 0 || skippedCount > 0 { return .completedWithIssues }
        return .completed
    }
}

// MARK: - 操作记录

/// 操作记录既是历史查询来源，也是恢复入口。
/// 尚未核对的条目可以在历史页查看，即使还没有对应的操作记录。
struct PendingOperationEntry: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let planID: UUID
        let itemID: UUID
    }

    let id: ID
    let grantID: UUID
    let action: OperationAction
    let origin: PlanOrigin
    let directoryPath: String?
    let sourcePath: String
    let targetPath: String?
    let issue: OperationIssue?
}

/// 日志先落盘再动文件；恢复基于这里的实际路径与版本。
struct OperationRecord: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    let planID: UUID
    let itemID: UUID
    let fileID: UUID
    let grantID: UUID
    let action: OperationAction
    let originalRelativePath: String
    let originalDisplayName: String
    let resultingRelativePath: String?
    let resultingTrashPath: String?
    /// 废纸篓位置的 security-scoped bookmark。
    ///
    /// M0 实测：沙盒应用重启后可通过该书记读取废纸篓文件
    /// （见 docs/TECH-SPIKE.md）。即使如此，恢复仍按记录逐项校验，
    /// 不承诺永久可撤销 —— 废纸篓被清空后书签也会失效。
    let trashBookmark: Data?
    let versionBefore: FileVersion
    let versionAfter: FileVersion?
    let categoryID: String?
    let status: ItemStatus
    let issue: OperationIssue?
    let recordedAt: Date
    /// 恢复记录指回原始操作。
    let restoresRecordID: UUID?
    /// 手动确认还是自动整理。旧数据没有该字段，按手动处理。
    let origin: PlanOrigin
    /// 是否是对顶层文件夹的手动操作。旧数据没有该字段，按文件处理。
    let isDirectory: Bool

    init(
        id: UUID = UUID(),
        planID: UUID,
        itemID: UUID,
        fileID: UUID,
        grantID: UUID,
        action: OperationAction,
        originalRelativePath: String,
        originalDisplayName: String,
        resultingRelativePath: String?,
        resultingTrashPath: String?,
        trashBookmark: Data? = nil,
        versionBefore: FileVersion,
        versionAfter: FileVersion?,
        categoryID: String?,
        status: ItemStatus,
        issue: OperationIssue?,
        recordedAt: Date,
        restoresRecordID: UUID? = nil,
        origin: PlanOrigin = .manual,
        isDirectory: Bool = false
    ) {
        self.origin = origin
        self.isDirectory = isDirectory
        self.id = id
        self.planID = planID
        self.itemID = itemID
        self.fileID = fileID
        self.grantID = grantID
        self.action = action
        self.originalRelativePath = originalRelativePath
        self.originalDisplayName = originalDisplayName
        self.resultingRelativePath = resultingRelativePath
        self.resultingTrashPath = resultingTrashPath
        self.trashBookmark = trashBookmark
        self.versionBefore = versionBefore
        self.versionAfter = versionAfter
        self.categoryID = categoryID
        self.status = status
        self.issue = issue
        self.recordedAt = recordedAt
        self.restoresRecordID = restoresRecordID
    }

    /// 兼容旧状态文件：新增字段缺失时取默认值。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        planID = try c.decode(UUID.self, forKey: .planID)
        itemID = try c.decode(UUID.self, forKey: .itemID)
        fileID = try c.decode(UUID.self, forKey: .fileID)
        grantID = try c.decode(UUID.self, forKey: .grantID)
        action = try c.decode(OperationAction.self, forKey: .action)
        originalRelativePath = try c.decode(String.self, forKey: .originalRelativePath)
        originalDisplayName = try c.decode(String.self, forKey: .originalDisplayName)
        resultingRelativePath = try c.decodeIfPresent(String.self, forKey: .resultingRelativePath)
        resultingTrashPath = try c.decodeIfPresent(String.self, forKey: .resultingTrashPath)
        trashBookmark = try c.decodeIfPresent(Data.self, forKey: .trashBookmark)
        versionBefore = try c.decode(FileVersion.self, forKey: .versionBefore)
        versionAfter = try c.decodeIfPresent(FileVersion.self, forKey: .versionAfter)
        categoryID = try c.decodeIfPresent(String.self, forKey: .categoryID)
        status = try c.decode(ItemStatus.self, forKey: .status)
        issue = OperationIssue.persisted(raw: try c.decodeIfPresent(String.self, forKey: .issue),
                                         detail: try c.decodeIfPresent(String.self, forKey: .issueDetail))
        recordedAt = try c.decode(Date.self, forKey: .recordedAt)
        restoresRecordID = try c.decodeIfPresent(UUID.self, forKey: .restoresRecordID)
        origin = try c.decodeIfPresent(PlanOrigin.self, forKey: .origin) ?? .manual
        isDirectory = try c.decodeIfPresent(Bool.self, forKey: .isDirectory) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case id, planID, itemID, fileID, grantID, action, originalRelativePath, originalDisplayName
        case resultingRelativePath, resultingTrashPath, trashBookmark, versionBefore, versionAfter
        case categoryID, status, issue, issueDetail, recordedAt, restoresRecordID, origin, isDirectory
    }

    /// 不用合成的编码：`issue` 只写旧版本认识的值，精确原因另存 `issueDetail`（见 `OperationIssue.legacyCases`）。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(planID, forKey: .planID)
        try c.encode(itemID, forKey: .itemID)
        try c.encode(fileID, forKey: .fileID)
        try c.encode(grantID, forKey: .grantID)
        try c.encode(action, forKey: .action)
        try c.encode(originalRelativePath, forKey: .originalRelativePath)
        try c.encode(originalDisplayName, forKey: .originalDisplayName)
        try c.encodeIfPresent(resultingRelativePath, forKey: .resultingRelativePath)
        try c.encodeIfPresent(resultingTrashPath, forKey: .resultingTrashPath)
        try c.encodeIfPresent(trashBookmark, forKey: .trashBookmark)
        try c.encode(versionBefore, forKey: .versionBefore)
        try c.encodeIfPresent(versionAfter, forKey: .versionAfter)
        try c.encodeIfPresent(categoryID, forKey: .categoryID)
        try c.encode(status, forKey: .status)
        let persisted = OperationIssue.Persisted(issue)
        try c.encodeIfPresent(persisted.issue, forKey: .issue)
        try c.encodeIfPresent(persisted.issueDetail, forKey: .issueDetail)
        try c.encode(recordedAt, forKey: .recordedAt)
        try c.encodeIfPresent(restoresRecordID, forKey: .restoresRecordID)
        try c.encode(origin, forKey: .origin)
        try c.encode(isDirectory, forKey: .isDirectory)
    }

    var isRestorable: Bool {
        guard status == .succeeded else { return false }
        return action == .archive && resultingRelativePath != nil
    }

    /// 卷重新挂载后设备号变了：换成新的版本（其余字段不动）。
    func replacingVersions(before: FileVersion, after: FileVersion?) -> OperationRecord {
        OperationRecord(
            id: id,
            planID: planID,
            itemID: itemID,
            fileID: fileID,
            grantID: grantID,
            action: action,
            originalRelativePath: originalRelativePath,
            originalDisplayName: originalDisplayName,
            resultingRelativePath: resultingRelativePath,
            resultingTrashPath: resultingTrashPath,
            trashBookmark: trashBookmark,
            versionBefore: before,
            versionAfter: after,
            categoryID: categoryID,
            status: status,
            issue: issue,
            recordedAt: recordedAt,
            restoresRecordID: restoresRecordID,
            origin: origin,
            isDirectory: isDirectory
        )
    }

    var currentRelativePath: String? {
        resultingRelativePath ?? originalRelativePath
    }
}
