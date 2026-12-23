import Foundation

// 「文件去哪了」：回答三个问题——刚刚搬去了哪、现在在哪、以后会去哪。
//
// 这里只有纯数据与纯函数：从执行结果、操作记录、自动整理预览和规则表推出界面要画的东西，
// 不读文件系统，方便用单元测试固定下来。

// MARK: - 刚刚：一次整理搬了什么

/// 一个文件这一次被搬到了哪。
struct MoveEvent: Identifiable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    /// 相对授权目录的原路径。
    let fromRelativePath: String
    /// 相对授权目录的新路径；移到废纸篓时为 nil。
    let toRelativePath: String?
    let action: OperationAction
    let kind: FileKind?

    /// 落脚的文件夹（相对授权目录），例如「文档」「已归档/票据」；在根目录时为空串。
    var destinationFolder: String {
        guard let toRelativePath else { return "" }
        return (toRelativePath as NSString).deletingLastPathComponent
    }

    /// 给人看的去处，例如「文档」「废纸篓」「下载（原位置）」。
    func destinationLabel(rootName: String) -> String {
        switch action {
        case .trash: return String(localized: "废纸篓", comment: "Destination label: the system Trash")
        case .restore, .restoreFromTrash:
            let folder = destinationFolder
            return folder.isEmpty ? String(localized: "\(rootName)（原位置）", comment: "Destination label: %@ is the authorized folder name, e.g. Downloads") : folder
        case .archive:
            let folder = destinationFolder
            return folder.isEmpty ? rootName : folder
        }
    }

    /// 完整的面包屑，例如「下载 › 文档 › 报告.pdf」。
    func breadcrumb(rootName: String) -> [String] {
        guard let toRelativePath else { return [String(localized: "废纸篓", comment: "Destination label: the system Trash"), displayName] }
        return [rootName] + toRelativePath.split(separator: "/").map(String.init)
    }

    /// 去处的图标：类别图标、废纸篓或普通文件夹。
    var destinationSymbol: String {
        switch action {
        case .trash: "trash"
        case .restore, .restoreFromTrash: "arrow.uturn.backward"
        case .archive: kind?.systemImage ?? "folder"
        }
    }
}

/// 一次整理（自动或手动确认）实际搬动的文件。
struct MoveBatch: Identifiable, Equatable, Sendable {
    let id: UUID
    let at: Date
    let origin: PlanOrigin
    /// 授权目录在 Finder 里的名字，例如「下载」。
    let rootName: String
    let moves: [MoveEvent]

    init(id: UUID = UUID(), at: Date = Date(), origin: PlanOrigin, rootName: String, moves: [MoveEvent]) {
        self.id = id
        self.at = at
        self.origin = origin
        self.rootName = rootName
        self.moves = moves
    }

    /// 按去处分组、去处按文件数从多到少，用于动画里「飞向哪几个文件夹」。
    var destinations: [(label: String, symbol: String, count: Int)] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        var symbols: [String: String] = [:]
        for move in moves {
            let label = move.destinationLabel(rootName: rootName)
            if counts[label] == nil { order.append(label) }
            counts[label, default: 0] += 1
            symbols[label] = symbols[label] ?? move.destinationSymbol
        }
        return order
            .enumerated()
            .sorted { lhs, rhs in
                let l = counts[lhs.element] ?? 0, r = counts[rhs.element] ?? 0
                return l != r ? l > r : lhs.offset < rhs.offset
            }
            .map { (label: $0.element, symbol: symbols[$0.element] ?? "folder", count: counts[$0.element] ?? 0) }
    }

    /// 一句话标题，例如「自动整理了 3 个文件」。
    var title: String {
        let count = moves.count
        let isItems = moves.allSatisfy { $0.kind == nil && $0.action == .archive }
        switch moves.first?.action {
        case .trash:
            return isItems
                ? String(localized: "移到废纸篓了 \(count) 个项目")
                : String(localized: "移到废纸篓了 \(count) 个文件")
        case .restore, .restoreFromTrash:
            return isItems
                ? String(localized: "放回原位了 \(count) 个项目")
                : String(localized: "放回原位了 \(count) 个文件")
        default:
            if origin == .autoSort {
                return isItems
                    ? String(localized: "自动整理了 \(count) 个项目")
                    : String(localized: "自动整理了 \(count) 个文件")
            }
            return isItems
                ? String(localized: "整理了 \(count) 个项目")
                : String(localized: "整理了 \(count) 个文件")
        }
    }

    /// 从执行完的计划里取出成功的条目。没有成功的条目时返回 nil（不打扰用户）。
    static func from(
        plans: [OperationPlan],
        origin: PlanOrigin,
        rootName: String,
        at: Date = Date()
    ) -> MoveBatch? {
        var moves: [MoveEvent] = []
        for plan in plans {
            for item in plan.items where item.status == .succeeded {
                // 混合类别批次里每项的类别不同：先取条目自己的，旧计划回落到计划上的那个。
                let kind = (item.categoryID ?? plan.targetCategoryID).flatMap(FileKind.from(categoryID:))
                let destination: String?
                switch plan.action {
                case .trash: destination = nil
                case .archive, .restore, .restoreFromTrash:
                    destination = item.actualRelativePath ?? item.targetRelativePath
                }
                moves.append(MoveEvent(
                    id: item.id,
                    displayName: (item.sourceRelativePath as NSString).lastPathComponent,
                    fromRelativePath: item.sourceRelativePath,
                    toRelativePath: destination,
                    action: plan.action,
                    kind: kind
                ))
            }
        }
        guard !moves.isEmpty else { return nil }
        return MoveBatch(at: at, origin: origin, rootName: rootName, moves: moves)
    }
}

// MARK: - 现在：Tidy Mac 放进各个文件夹的文件

/// 一个落脚文件夹，以及 Tidy Mac 放进去、还没被放回原位的文件。
struct DestinationFolder: Identifiable, Equatable, Sendable {
    /// 相对授权目录的文件夹路径，例如「文档」「已归档/票据」。
    let relativePath: String
    let kind: FileKind?
    /// 最新的在前。
    let files: [PlacedFile]

    var id: String { relativePath }
    var displayName: String { kind?.displayName ?? (relativePath as NSString).lastPathComponent }
    var systemImage: String { kind?.systemImage ?? "folder" }
    var autoSortedCount: Int { files.filter { $0.origin == .autoSort }.count }

    struct PlacedFile: Identifiable, Equatable, Sendable {
        let id: UUID
        let displayName: String
        let originalRelativePath: String
        let currentRelativePath: String
        let origin: PlanOrigin
        let at: Date
    }
}

enum Whereabouts {
    /// 从操作记录推出「Tidy Mac 把哪些文件放在了哪」。
    ///
    /// 只算成功的归档；之后又被「恢复」放回原处的不算（它已经不在那个文件夹了）。
    /// 记录是最新在前；同一文件被归档多次时只认最近一次。
    /// `missingRecordIDs`：已确认原归档位置不再存在文件的记录 ID；必须在 `seenFiles.insert` 之后跳过，
    /// 避免把同一文件更早的旧记录重新带出来。
    static func destinations(
        from records: [OperationRecord],
        grantID: UUID? = nil,
        missingRecordIDs: Set<UUID> = []
    ) -> [DestinationFolder] {
        let restored = Set(records.compactMap { record -> UUID? in
            guard record.action.isRestore, record.status == .succeeded else { return nil }
            return record.restoresRecordID
        })
        var seenFiles: Set<UUID> = []
        var byFolder: [String: [DestinationFolder.PlacedFile]] = [:]
        var kinds: [String: FileKind] = [:]
        var order: [String] = []

        for record in records.sorted(by: { $0.recordedAt > $1.recordedAt }) {
            if let grantID, record.grantID != grantID { continue }
            guard record.action == .archive, record.status == .succeeded,
                  !restored.contains(record.id),
                  let path = record.resultingRelativePath,
                  seenFiles.insert(record.fileID).inserted
            else { continue }
            if missingRecordIDs.contains(record.id) { continue }
            let folder = (path as NSString).deletingLastPathComponent
            if byFolder[folder] == nil { order.append(folder) }
            byFolder[folder, default: []].append(.init(
                id: record.id,
                displayName: (path as NSString).lastPathComponent,
                originalRelativePath: record.originalRelativePath,
                currentRelativePath: path,
                origin: record.origin,
                at: record.recordedAt
            ))
            if let kind = record.categoryID.flatMap(FileKind.from(categoryID:)) {
                kinds[folder] = kinds[folder] ?? kind
            }
        }

        // 固定顺序：先按类别表的顺序（文档、软件、图片…），其余（文件夹、已归档/…）按名字。
        let kindOrder = Dictionary(uniqueKeysWithValues: FileKind.allCases.enumerated().map { ($1.directoryName, $0) })
        return order
            .sorted { lhs, rhs in
                let l = kindOrder[lhs] ?? Int.max, r = kindOrder[rhs] ?? Int.max
                return l != r ? l < r : lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
            .map { DestinationFolder(relativePath: $0, kind: kinds[$0], files: byFolder[$0] ?? []) }
    }

    // MARK: - 以后：规则表

    /// 一条「这类文件以后会去哪」的规则。
    struct Route: Identifiable, Equatable, Sendable {
        enum Source: Equatable, Sendable {
            /// 你在设置里加的偏好（扩展名 → 类别）。
            case preference
            /// 内置的按扩展名分类。
            case builtIn
            /// 文件名像证件、私钥、财务材料。
            case sensitive
            /// 认不出：留在原地。
            case stays
        }

        let id: String
        let source: Source
        /// 「什么样的文件」，例如「PDF、Word、Excel 等 61 种」。
        let matches: String
        /// 去处（相对授权目录），留在原地时为 nil。
        let folder: String?
        let systemImage: String
    }

    /// 以后新下载的文件会被放到哪。顺序与自动整理的判断顺序一致：偏好 → 敏感 → 扩展名 → 认不出。
    static func routes(preferenceRules: [PreferenceRule]) -> [Route] {
        var routes: [Route] = []
        for rule in preferenceRules where rule.isEnabled {
            guard let kind = FileKind.from(categoryID: rule.targetCategoryID), kind.isAutoMovable else { continue }
            routes.append(Route(
                id: "pref-\(rule.id)",
                source: .preference,
                matches: rule.condition.localizedDescription,
                folder: kind.directoryName,
                systemImage: kind.systemImage
            ))
        }
        routes.append(Route(
            id: "sensitive",
            source: .sensitive,
            matches: String(localized: "文件名像证件、签证、私钥、密码导出"),
            folder: FileKind.safeBox.directoryName,
            systemImage: FileKind.safeBox.systemImage
        ))
        let tables: [(FileKind, Set<String>)] = [
            (.documents, FileKindClassifier.documents),
            (.apps, FileKindClassifier.apps),
            (.images, FileKindClassifier.images),
            (.media, FileKindClassifier.media),
            (.archives, FileKindClassifier.archives),
        ]
        for (kind, extensions) in tables {
            routes.append(Route(
                id: "kind-\(kind.rawValue)",
                source: .builtIn,
                matches: examples(for: kind, all: extensions),
                folder: kind.directoryName,
                systemImage: kind.systemImage
            ))
        }
        routes.append(Route(
            id: "stays",
            source: .stays,
            matches: String(localized: "认不出类型的、文件夹、还在下载的"),
            folder: nil,
            systemImage: FileKind.unsorted.systemImage
        ))
        return routes
    }

    /// 每类挑几个人人认得的扩展名打头，再说一共多少种。
    static let featuredExtensions: [FileKind: [String]] = [
        .documents: ["pdf", "docx", "xlsx", "pptx", "pages", "txt"],
        .apps: ["dmg", "pkg", "app"],
        .images: ["png", "jpg", "heic", "gif", "psd"],
        .media: ["mp4", "mov", "mp3", "m4a", "srt"],
        .archives: ["zip", "rar", "7z", "tar.gz"],
    ]

    static func examples(for kind: FileKind, all: Set<String>) -> String {
        let featured = (featuredExtensions[kind] ?? []).map { ".\($0)" }
        let head = featured.prefix(5).joined(separator: " ")
        return all.count > featured.count ? String(localized: "\(head) 等 \(all.count) 种", comment: "%@ is a few example file extensions, %lld the total number of extensions") : head
    }
}
