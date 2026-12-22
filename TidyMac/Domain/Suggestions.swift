import Foundation

// MARK: - 归档类别

/// 归档类别由程序管理，模型只能返回类别 ID。
struct ArchiveCategory: Identifiable, Hashable, Sendable, Codable {
    /// 稳定的机器 ID，模型输出必须落在这里列出的 ID 上。
    let id: String
    /// 归档子目录名（磁盘上的文件夹名，不随界面语言变化）。
    let directoryName: String
    /// 界面显示名（随界面语言本地化）。
    let displayName: String
}

enum ArchiveCategories {
    /// 授权目录内唯一的归档根目录名。
    static let archiveRootName = "已归档" // l10n:data

    static let receipts = ArchiveCategory(
        id: "receipts",
        directoryName: "票据", // l10n:data
        displayName: String(localized: "票据", comment: "Archive category: receipts and invoices")
    )
    static let research = ArchiveCategory(
        id: "research",
        directoryName: "研究资料", // l10n:data
        displayName: String(localized: "研究资料", comment: "Archive category: research material")
    )
    static let work = ArchiveCategory(
        id: "work",
        directoryName: "工作文档", // l10n:data
        displayName: String(localized: "工作文档", comment: "Archive category: work documents")
    )
    static let images = ArchiveCategory(
        id: "images",
        directoryName: "图片", // l10n:data
        displayName: String(localized: "图片", comment: "Archive category: images")
    )
    static let other = ArchiveCategory(
        id: "other",
        directoryName: "其他", // l10n:data
        displayName: String(localized: "其他", comment: "Archive category: other")
    )

    static let all: [ArchiveCategory] = [receipts, research, work, images, other]

    static func category(id: String) -> ArchiveCategory? {
        all.first { $0.id == id }
    }

    static var validIDs: Set<String> { Set(all.map(\.id)) }

    /// 供分类选择器展示的旧手动类别（去重与 `FileKind.images` 同 ID 的 `images`）。
    static var legacyNonAutoCategories: [ArchiveCategory] {
        all.filter { $0.id != FileKind.images.categoryID }
    }

    /// 是否可作为偏好规则与手动归档的有效目标类别。
    static func isValidTargetCategory(_ categoryID: String) -> Bool {
        if let kind = FileKind.from(categoryID: categoryID), kind.isAutoMovable {
            return true
        }
        return category(id: categoryID) != nil
    }

    /// 统一解析各类别 ID（自动整理分类、文件夹归档、旧手动归档分类）对应的中文显示名。
    static func displayName(for categoryID: String) -> String {
        if let kind = FileKind.from(categoryID: categoryID), kind != .unsorted {
            return kind.displayName
        }
        if categoryID == FolderArchive.categoryID {
            return FolderArchive.displayName
        }
        if let legacy = category(id: categoryID) {
            return legacy.displayName
        }
        return categoryID
    }
}

// MARK: - 建议

enum SuggestionKind: Hashable, Sendable, Codable {
    case archive(categoryID: String)
    /// 安装包／压缩包：进入待检查清单，不判断"可删除"。
    case reviewTemporary
    /// 无法判断，交给用户。模型输出无效时也退回到这里。
    case needsReview

    var categoryID: String? {
        if case let .archive(categoryID) = self { return categoryID }
        return nil
    }
}

enum SuggestionSource: String, Sendable, Codable {
    case rule
    case model
}

enum SuggestionStatus: String, Sendable, Codable {
    case active
    case superseded
    case dismissed
}

struct Suggestion: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    /// 建议必须绑定文件版本；版本变化后旧建议失效。
    let fileID: UUID
    let fileVersion: FileVersion
    let kind: SuggestionKind
    let source: SuggestionSource
    /// 一句依据。程序生成的确定事实与模型推测在界面上分开显示。
    let rationale: String
    let createdAt: Date
    var status: SuggestionStatus

    init(
        id: UUID = UUID(),
        fileID: UUID,
        fileVersion: FileVersion,
        kind: SuggestionKind,
        source: SuggestionSource,
        rationale: String,
        createdAt: Date,
        status: SuggestionStatus = .active
    ) {
        self.id = id
        self.fileID = fileID
        self.fileVersion = fileVersion
        self.kind = kind
        self.source = source
        self.rationale = rationale
        self.createdAt = createdAt
        self.status = status
    }

    /// 卷重新挂载后设备号变了：换成新的版本（其余字段不动）。
    func replacingFileVersion(_ version: FileVersion) -> Suggestion {
        Suggestion(
            id: id,
            fileID: fileID,
            fileVersion: version,
            kind: kind,
            source: source,
            rationale: rationale,
            createdAt: createdAt,
            status: status
        )
    }
}

// MARK: - 用户决策

enum DecisionKind: String, Sendable, Codable {
    /// 这次保留：抑制当前版本的建议 7 天。
    case keep
    /// 稍后提醒：到期后重新评估，不直接执行旧动作。
    case snooze
    /// 始终忽略：作用于文件身份，直到用户撤销或文件身份失效。
    case ignore
    /// 不自动整理：跟着文件身份走，不过期；不影响整理建议和手动归档，只让自动整理和安全箱纠正跳过它。
    case noAutoSort
}

struct UserDecision: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    let fileID: UUID
    /// keep／snooze 作用于此版本；ignore／noAutoSort 只使用其中的 identity。
    let fileVersion: FileVersion
    let kind: DecisionKind
    /// ignore／noAutoSort 为 nil（不自动到期）；keep／snooze 为到期时间。
    let expiresAt: Date?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        fileID: UUID,
        fileVersion: FileVersion,
        kind: DecisionKind,
        expiresAt: Date?,
        createdAt: Date
    ) {
        self.id = id
        self.fileID = fileID
        self.fileVersion = fileVersion
        self.kind = kind
        self.expiresAt = expiresAt
        self.createdAt = createdAt
    }

    /// 在给定时刻，这条决策是否仍然生效。
    func isActive(at date: Date) -> Bool {
        guard let expiresAt else { return true }
        return date < expiresAt
    }
}

// MARK: - 偏好规则

enum PreferenceCondition: Hashable, Sendable, Codable {
    case fileExtension(String)
    case uniformType(String)

    var localizedDescription: String {
        switch self {
        case let .fileExtension(ext): String(localized: "扩展名为 .\(ext)")
        case let .uniformType(identifier): String(localized: "文件类型为 \(identifier)")
        }
    }
}

/// 明确偏好只用来生成待确认建议，不打开自动执行。
struct PreferenceRule: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    let condition: PreferenceCondition
    let targetCategoryID: String
    var isEnabled: Bool
    let createdAt: Date

    init(
        id: UUID = UUID(),
        condition: PreferenceCondition,
        targetCategoryID: String,
        isEnabled: Bool = true,
        createdAt: Date
    ) {
        self.id = id
        self.condition = condition
        self.targetCategoryID = targetCategoryID
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }
}
