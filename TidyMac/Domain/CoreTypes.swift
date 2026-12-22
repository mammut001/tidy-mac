import Foundation

// MARK: - 时钟

/// 可注入的时钟。时间边界（7 天保留、提醒到期）必须能用固定时钟测试。
protocol DateProviding: Sendable {
    var now: Date { get }
}

struct SystemDateProvider: DateProviding, Sendable {
    var now: Date { Date() }
}

/// 测试用时钟。
final class MutableDateProvider: DateProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        current = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(interval)
    }

    func set(_ date: Date) {
        lock.lock()
        defer { lock.unlock() }
        current = date
    }
}

// MARK: - 文件身份与版本

/// 文件系统身份。用设备号 + inode 表示，比文件名可靠。
/// 身份相同说明仍是"同一个文件"；文件名被复用不代表身份不变。
struct FileIdentity: Hashable, Sendable, Codable {
    let deviceID: UInt64
    let fileID: UInt64
}

/// 认出「还是同一个文件夹，只是设备号变了」。
///
/// `deviceID` 是 `st_dev`，macOS 每次挂载都可能给不同的值；inode 和卷 UUID 不变。
/// 只有这三条同时成立才换：根 inode 相同、卷 UUID 相同（或老授权没存过）、设备号确实不同。
/// 卷 UUID 不同说明换了一块盘，绝不能把旧设备号套到新盘上。
enum VolumeIdentity {
    /// 需要把 `from` 换成 `to` 时返回设备号对；否则返回 nil（不动）。
    static func remap(
        stored: FileIdentity,
        storedVolume: String?,
        current: FileIdentity,
        currentVolume: String?
    ) -> (from: UInt64, to: UInt64)? {
        guard stored.fileID == current.fileID, stored.deviceID != current.deviceID else { return nil }
        // 卷没有 UUID：没有可靠依据。
        guard let currentVolume else { return nil }
        if let storedVolume, storedVolume != currentVolume { return nil }
        return (stored.deviceID, current.deviceID)
    }
}

/// 文件版本快照。
///
/// 注意：这是元数据快照，不能证明文件内容完全相同，也不等价于内容哈希。
/// 它只用于判断"建议是否已经失效"，执行前仍必须重新读取实际状态。
struct FileVersion: Hashable, Sendable, Codable {
    var identity: FileIdentity
    var size: Int64
    var modifiedAt: Date
    var statusChangedAt: Date

    var identityMatches: (FileVersion) -> Bool {
        { other in self.identity == other.identity }
    }

    /// 「还是同一份内容吗」：身份、大小与修改时间一致（时间允许 1 毫秒以内的差异）。
    ///
    /// 不比较 ctime（`statusChangedAt`）：打开文件、打标签、Finder 预览、去掉隔离属性
    /// 都会改 ctime，但内容没变。以前把它算进来，用户点了「这次保留」，
    /// 之后只要在 Finder 里打开一次，这个决定就失效，自动整理照样把文件搬走。
    /// 执行器复核也只看身份 + 大小 + 修改时间，两处口径一致。
    ///
    /// 时间容差：旧版本的状态文件以「毫秒」存时间，约 2.4% 的纳秒精度 mtime
    /// 往返后会差一个浮点最后一位。`Hashable` 仍使用精确相等。
    func matches(_ other: FileVersion) -> Bool {
        identity == other.identity
            && size == other.size
            && abs(modifiedAt.timeIntervalSince(other.modifiedAt)) < 0.001
    }

    /// 把设备号换成新的（同一块盘重新挂载后 `st_dev` 变了，inode 不变）。
    func remappingDeviceID(from oldDeviceID: UInt64, to newDeviceID: UInt64) -> FileVersion {
        guard identity.deviceID == oldDeviceID else { return self }
        var copy = self
        copy.identity = FileIdentity(deviceID: newDeviceID, fileID: identity.fileID)
        return copy
    }
}

// MARK: - 授权目录

enum GrantStatus: String, Sendable, Codable {
    /// 书签可解析，目录可读写。
    case active
    /// 书签存在但解析失败，需要用户重新授权。
    case stale
    /// 用户或系统拒绝访问。
    case denied
    /// 用户移除了授权。保留这一行（不含书签）只为让同一目录再次授权时沿用原 ID，
    /// 「始终忽略」等决定和整理记录不会断开；它不会被选中，也不能用来访问目录。
    case removed
}

struct DirectoryGrant: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    var bookmark: Data
    var displayPath: String
    var rootIdentity: FileIdentity?
    var createdAt: Date
    var lastVerifiedAt: Date?
    var status: GrantStatus
    /// 分类文件夹用哪种语言命名（授权时定下，之后不变）。旧版本的授权没有这个字段 → 简体中文。
    var folderLanguage: FolderNaming.Language?
    /// 卷的持久 UUID（`volumeUUIDString`）。
    ///
    /// `FileIdentity.deviceID` 是 `st_dev`，同一块盘重新挂载后可能变；卷 UUID 不会变。
    /// 有了它才能认出「还是同一个文件夹，只是设备号变了」，把记录里的旧设备号换成新的。
    /// 旧版本的授权没有这个字段；卷没有 UUID 的（某些网络卷）留空，此时不做任何换算。
    var volumeUUID: String?

    var folderNaming: FolderNaming {
        folderLanguage.map(FolderNaming.init(language:)) ?? .legacy
    }

    init(
        id: UUID = UUID(),
        bookmark: Data,
        displayPath: String,
        rootIdentity: FileIdentity? = nil,
        createdAt: Date,
        lastVerifiedAt: Date? = nil,
        status: GrantStatus = .active,
        folderLanguage: FolderNaming.Language? = nil,
        volumeUUID: String? = nil
    ) {
        self.id = id
        self.bookmark = bookmark
        self.displayPath = displayPath
        self.rootIdentity = rootIdentity
        self.createdAt = createdAt
        self.lastVerifiedAt = lastVerifiedAt
        self.status = status
        self.folderLanguage = folderLanguage
        self.volumeUUID = volumeUUID
    }
}

// MARK: - 文件记录

/// 索引中的文件记录。`firstSeenAt` 一旦写入不再改动，
/// 刷新或"保留"都不能把它改成当前时间。
struct FileRecord: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    var grantID: UUID
    /// 相对于授权根目录的路径。只处理顶层普通文件，因此通常等于文件名。
    var relativePath: String
    var displayName: String
    var version: FileVersion
    var contentTypeIdentifier: String?
    var byteCount: Int64
    let firstSeenAt: Date
    var lastSeenAt: Date
    /// 归档后的相对路径（相对授权根）。仍存在的原始文件此值为 nil。
    var archivedRelativePath: String?
    /// 文件是否仍在原始位置。
    var isPresentAtSource: Bool

    var isArchived: Bool { archivedRelativePath != nil }
}

// MARK: - 顶层检查结果

enum SkipReason: String, Sendable, Codable, CaseIterable {
    case hidden
    case directory
    case package
    case symbolicLink
    case temporaryDownload
    case cloudPlaceholder
    case unreadable
    case unstable
    case archiveFolder
    case other

    var localizedDescription: String {
        switch self {
        case .hidden: String(localized: "隐藏项目")
        case .directory: String(localized: "文件夹", comment: "Skip reason: the item is a folder")
        case .package: String(localized: "应用包或文稿包")
        case .symbolicLink: String(localized: "符号链接")
        case .temporaryDownload: String(localized: "下载中的临时文件")
        case .cloudPlaceholder: String(localized: "云端占位项（不会自动下载）")
        case .unreadable: String(localized: "无法读取")
        case .unstable: String(localized: "状态仍在变化，下次再检查")
        case .archiveFolder: String(localized: "Tidy Mac 归档目录")
        case .other: String(localized: "其他不支持的项目")
        }
    }
}

struct SkippedItem: Identifiable, Hashable, Sendable, Codable {
    let relativePath: String
    let reason: SkipReason

    var id: String { relativePath }
}

// MARK: - 顶层文件夹（仅手动整理）

enum FolderArchive {
    static let categoryID = "folders"
    /// 磁盘目录名：随当前授权目录固定的命名语言（见 `FolderNaming`）。
    static var directoryName: String { FolderNaming.current.folderArchiveDirectoryName }
    /// 「文件夹」分类的界面显示名（磁盘目录名见 `directoryName`）。
    static var displayName: String { String(localized: "文件夹", comment: "Category name: top-level folders filed by the user") }
}

/// 顶层普通文件夹的只读快照。
///
/// 不参与自动整理，仅在整理窗口的「文件夹」分类中展示供用户手动移入「文件夹/」或废纸篓。
struct TopLevelFolder: Identifiable, Hashable, Sendable {
    let id: String
    var relativePath: String
    var displayName: String
    var version: FileVersion
    var directItemCount: Int
    var sampleChildren: [String]
    var isCompanionWebFolder: Bool
}

/// 一次扫描的结果摘要。
struct ScanSummary: Sendable, Hashable {
    var startedAt: Date
    var finishedAt: Date
    var listedFiles: Int
    var addedRecords: Int
    var updatedRecords: Int
    var skipped: [SkippedItem]
    var wasCancelled: Bool

    static func empty(at date: Date) -> ScanSummary {
        ScanSummary(
            startedAt: date,
            finishedAt: date,
            listedFiles: 0,
            addedRecords: 0,
            updatedRecords: 0,
            skipped: [],
            wasCancelled: false
        )
    }

    var duration: TimeInterval { finishedAt.timeIntervalSince(startedAt) }

    func skippedCount(for reason: SkipReason) -> Int {
        skipped.filter { $0.reason == reason }.count
    }
}
