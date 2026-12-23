import Foundation

/// 已归档文件的重评估输入。
///
/// 这些文件不在顶层，扫描器看不到它们（扫描器只列顶层、不递归），
/// 因此需要单独枚举分类目录来拿到。
struct FiledFile: Sendable, Equatable {
    var fileID: UUID
    /// 相对授权根的路径，例如 `文档/report.pdf`。
    var relativePath: String
    var displayName: String
    /// 当前所在的分类目录。
    var currentKind: FileKind
    var version: FileVersion
}

/// 自动分类结果。
struct AutoSortDecision: Sendable, Equatable {
    var fileID: UUID
    var relativePath: String
    var displayName: String
    var kind: FileKind
    /// 是否应当自动移动。`unsorted` 或存在风险时为 false。
    var shouldMove: Bool
    /// 给用户看的一句话依据。确定性事实，不含推测。
    var reason: String
    /// 唯一的阻碍是「还没到时间」时，这是它最早可以被整理的时刻；否则为 nil。
    /// 调度器据此在到点时重新检查，界面据此告诉用户「还有几个文件在等」。
    var waitUntil: Date? = nil
}

/// 自动分类器。
///
/// 设计原则（用户明确要求"下了东西就分类好"）：
/// - **按扩展名判断**，不读内容。确定、可解释、不会把文件送到意外位置。
///   唯一例外是敏感文件名命中：宁可放进安全箱，也不要把证件或私钥当普通文档。
/// - 认得出来就移，认不出来留在原地等用户判断，绝不猜。
/// - 只移动不删除，每一步都有操作记录可撤销。
///
/// 安全边界（与既有约束一致）：
/// - 不处理文件夹、应用包、符号链接、云端占位项。
/// - 刚下载完的文件要经过稳定性检查（由扫描器负责），不会移动正在写入的文件。
/// - 目标同名时不覆盖：自动整理会在文件名后加「 (2)」，仍然不覆盖任何已有文件。
struct AutoSorter: Sendable {
    private let thresholds: AppThresholds
    private let clock: any DateProviding

    init(thresholds: AppThresholds = .default, clock: any DateProviding = SystemDateProvider()) {
        self.thresholds = thresholds
        self.clock = clock
    }

    /// 为一批文件生成自动分类决定。
    ///
    /// - Parameters:
    ///   - files: 当前扫描到的顶层文件。
    ///   - decisions: 用户已有决策（保留／稍后／忽略）。
    ///   - preferenceRules: 用户明确偏好，优先于扩展名判断。
    ///   - autoSortEnabled: 用户是否开启了自动整理。
    ///   - delayMinutes: 等待分钟数（来自设置）。nil 时用默认值。
    ///   - backlogCutoff: 在此时间之前就已被发现的文件算「积压」（首次授权时已存在的文件），
    ///     不必再等「到达」后的延迟，只看最后修改时间。nil 表示没有积压，所有文件都要等。
    ///   - topLevelFolders: 顶层文件夹的名字。另存的网页（`页面.html` + `页面_files/`）
    ///     只搬走 html 会让页面失去图片和样式，所以有配套文件夹的网页留在原地。
    ///   - lockedIdentities: 带 UF_IMMUTABLE／SF_IMMUTABLE 的文件身份。锁定的文件改名一定失败，
    ///     不放进计划也不放进「现在就会移动」的预览；解锁之后下一次扫描自然就能移动。
    ///   - retryHoldIdentities: 本次运行里已经失败过、版本还没变的文件身份。自动整理暂时不再重试它们，
    ///     预览也不能再说「马上会移入」。
    ///   - volumeUnsupported: 这个卷不支持不覆盖的原子改名（例如 exFAT）。整批都不会移动，原因说清楚。
    func evaluate(
        files: [FileRecord],
        decisions: [UserDecision],
        preferenceRules: [PreferenceRule],
        autoSortEnabled: Bool,
        delayMinutes: Int? = nil,
        backlogCutoff: Date? = nil,
        sortedMediaStems: Set<String> = [],
        topLevelFolders: Set<String> = [],
        restoredIdentities: Set<FileIdentity> = [],
        lockedIdentities: Set<FileIdentity> = [],
        retryHoldIdentities: Set<FileIdentity> = [],
        volumeUnsupported: Bool = false,
        ignoreDelay: Bool = false
    ) -> [AutoSortDecision] {
        let delay = delayMinutes ?? thresholds.autoSortDelayMinutes
        let now = clock.now
        // 按文件身份分组一次，避免对每个文件都扫一遍全部决策。
        // 用身份而不是记录 ID：在 Finder 里改名后扫描会给文件一条新记录（新 ID），
        // 但仍是同一个文件；按 ID 分组会让「这次保留」「稍后提醒」悄悄失效，自动整理就把文件搬走了。
        // 下面仍用 `matches` 复核版本，文件内容改了照样失去保护。
        let decisionsByIdentity = Dictionary(grouping: decisions, by: \.fileVersion.identity)
        // 「始终忽略」跟着文件身份走：改名、拿回顶层、恢复后文件有了新的索引记录，仍然不动。
        let ignoredIdentities = ReviewComposer.ignoredIdentities(in: decisions)
        let noAutoSortIdentities = ReviewComposer.noAutoSortIdentities(in: decisions)
        // 顶层存在的分卷压缩包主干名：只搬走 .zip/.rar 主卷会让解压软件找不到其余分卷。
        let splitZipStems = Self.splitArchiveStems(in: files, prefix: "z")
        let splitRarStems = Self.splitArchiveStems(in: files, prefix: "r")

        return files.map { file in
            let resolved = resolveKind(file: file, preferenceRules: preferenceRules)
            let kind = resolved.kind
            let displayName = file.displayName

            guard autoSortEnabled else {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "自动整理已关闭")
                )
            }

            // 用户已表达过意图的文件不动。
            let fileDecisions = decisionsByIdentity[file.version.identity] ?? []
            let suppression: DecisionKind? = ignoredIdentities.contains(file.version.identity)
                ? .ignore
                : activeSuppression(for: file, decisions: fileDecisions)
            if let suppression {
                let text: String
                switch suppression {
                case .keep: text = String(localized: "你选择了这次保留")
                case .snooze: text = String(localized: "你选择了稍后提醒")
                case .ignore: text = String(localized: "你选择了始终忽略")
                case .noAutoSort: text = String(localized: "你恢复过或拿回过这个文件，不再自动整理")
                }
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: text
                )
            }

            // 「这次保留」「稍后提醒」承诺到期后回来由用户再次决定，而不是被自动整理悄悄搬走。
            // 「立即整理」（ignoreDelay）同样必须尊重这个保护。
            if hasExpiredKeepOrSnooze(for: file, decisions: fileDecisions) {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "提醒或保留期已到期，等你决定")
                )
            }

            guard kind.isAutoMovable else {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: .unsorted,
                    shouldMove: false,
                    // 偏好指向手动归档类别时，「认不出文件类型」是假话：说明真实原因。
                    reason: resolved.preferenceHoldReason
                        ?? String(localized: "认不出文件类型，留在原地等你判断")
                )
            }

            // 这个卷不支持不覆盖的原子改名：整批都动不了，说清楚原因，别每个文件都试一次再记一条失败。
            if volumeUnsupported {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "这个磁盘不支持安全的移动方式", comment: "Auto-sort reason: the volume does not support RENAME_EXCL, e.g. exFAT")
                )
            }

            // 防御：带目录分隔符的路径不该由这里处理。
            // 正常路径下扫描器只产出顶层文件名，因此这条不会触发；
            // 但一旦发生，按名拼接目标会得到「文档/文档/a.pdf」这种错误路径。
            // 已归档文件走 `reclassification(for:preferenceRules:)` 这条独立入口。
            if file.relativePath.contains("/") {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "已在分类目录中")
                )
            }

            // 用户在记录里恢复过或拿回过的文件：不再自动整理（不管当时自动整理开没开）。
            // 这不是「始终忽略」，用户仍可以亲手归档它。
            if noAutoSortIdentities.contains(file.version.identity)
                || restoredIdentities.contains(file.version.identity) {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "你恢复过或拿回过这个文件，不再自动整理")
                )
            }

            // 另存的网页带着一个同名的资源文件夹，只搬 html 会把页面拆坏。
            if Self.hasCompanionFolder(fileName: displayName, topLevelFolders: topLevelFolders) {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "另存的网页带有配套文件夹，一起留在原地")
                )
            }

            // 分卷压缩包（如 .zip + .z01、.rar + .r00）：单独移走主卷会让解压软件报错找不到分卷。
            if Self.isHeldSplitArchiveMainVolume(
                fileName: displayName,
                splitZipStems: splitZipStems,
                splitRarStems: splitRarStems
            ) {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "分卷压缩包，一起留在原地")
                )
            }

            // 0 字节文件在整理清单中展示供用户手动处理，但不自动移动。
            if file.version.size == 0 || file.byteCount == 0 {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "空文件，不自动整理")
                )
            }

            // 锁定的文件（Finder「已锁定」）改名一定失败。不放进计划、不放进「现在就会移动」的预览，
            // 也不每次扫描都提交一次再记一条「未知错误」。用户解锁后下一次扫描就会移动它。
            if lockedIdentities.contains(file.version.identity) {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "文件已锁定，不会自动整理", comment: "Auto-sort reason: the file has the Finder \"Locked\" flag")
                )
            }

            // 这次运行里已经失败过、版本还没变：先不再重试（用户点「现在整理」时不受此限制）。
            // 预览也要如实，不能继续说「马上会移入」。
            if !ignoreDelay, retryHoldIdentities.contains(file.version.identity) {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "刚才没能移动它，等文件变化或重新打开应用后再试", comment: "Auto-sort reason: the last attempt failed and the file has not changed")
                )
            }

            // 刚出现不久的文件先不动：可能还在下载或正在使用。
            // 用户在菜单栏点「立即整理」时传 ignoreDelay = true 跳过等待时间，仍受前面所有安全边界约束。
            let readyAt = settleTime(for: file, delayMinutes: delay, backlogCutoff: backlogCutoff)
            if !ignoreDelay, now < readyAt {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: String(localized: "刚下载不久，稍后再整理"),
                    waitUntil: readyAt
                )
            }

            return AutoSortDecision(
                fileID: file.id,
                relativePath: file.relativePath,
                displayName: displayName,
                kind: kind,
                shouldMove: true,
                // 敏感命中时用检测器给出的具体依据，而不是泛泛的"归入某类"。
                reason: resolved.sensitiveReason ?? reasonText(for: kind)
            )
        }.holdingOrphanSubtitles(sortedMediaStems: sortedMediaStems)
    }

    /// 判断已归档文件是否被放错了目录。
    ///
    /// 存在这个入口的原因：文件一旦移进分类目录，就不再出现在顶层扫描里，
    /// 主记录也会被标记为"不在原位"。于是**分类规则升级后，旧的错误分类永远无法纠正**。
    /// 实例：安全箱类别上线前，明文密码导出被归类为「文档」，之后一直卡在那里。
    ///
    /// 判定策略：
    /// - 当前所在目录已经等于正确类别 → 不动（避免每次扫描来回搬）。
    /// - 正确类别是 `.unsorted` 或不可自动移动 → 不动（认不出的不折腾）。
    /// - 只处理**高置信度**的敏感文件（私钥、证书、凭证、密码导出）。
    ///   证件／签证／财务这类靠文件名判断的，只在新文件入库时采信，
    ///   不拿来搬动用户已经归好类的文件——万一判错，用户会找不到它。
    /// - Parameter suppressedIdentities: 用户表达过意图的文件身份（始终忽略、仍有效的保留／稍后、
    ///   恢复过的、被用户自己挪过位置的、用户亲手确认过归档的）。这些文件即使命中也不再搬：用户把它从安全箱拿回「文档」，
    ///   就是在说「我知道，放这儿」。
    /// - Parameter lockedIdentities: 带锁定标志的文件身份：改名会失败，不放进计划。
    func reclassification(
        for filed: FiledFile,
        preferenceRules: [PreferenceRule],
        suppressedIdentities: Set<FileIdentity> = [],
        lockedIdentities: Set<FileIdentity> = []
    ) -> AutoSortDecision? {
        guard !suppressedIdentities.contains(filed.version.identity) else { return nil }
        guard !lockedIdentities.contains(filed.version.identity) else { return nil }
        let resolved = resolveKind(
            forFileName: filed.displayName,
            contentTypeIdentifier: nil,
            preferenceRules: preferenceRules
        )
        let targetKind = resolved.kind

        // 已经在正确目录：不用动。
        guard targetKind != filed.currentKind else { return nil }

        // 认不出的不折腾已有归类。
        guard targetKind.isAutoMovable else { return nil }

        // 只纠正高置信度的敏感文件；其余情况尊重现状，不擅自搬动。
        guard targetKind == .safeBox, resolved.sensitiveHighConfidence else { return nil }

        return AutoSortDecision(
            fileID: filed.fileID,
            relativePath: filed.relativePath,
            displayName: filed.displayName,
            kind: targetKind,
            shouldMove: true,
            reason: resolved.sensitiveReason.map {
                String(
                    localized: "\($0)，从「\(filed.currentKind.displayName)」移入「安全箱」",
                    comment: "First %@ is the sensitive-content reason sentence, second %@ is the category the file is currently in"
                )
            } ?? String(
                localized: "包含敏感内容，从「\(filed.currentKind.displayName)」移入「安全箱」",
                comment: "%@ is the category the file is currently in"
            )
        )
    }

    /// 偏好规则优先，其次看扩展名，最后看敏感特征。
    ///
    /// 顺序说明：用户明确指定的偏好规则最优先（用户说了算），
    /// 其次是扩展名，最后敏感文件名命中会把结论改判到「安全箱」。
    private func resolveKind(
        file: FileRecord,
        preferenceRules: [PreferenceRule]
    ) -> (kind: FileKind, sensitiveReason: String?, sensitiveHighConfidence: Bool, preferenceHoldReason: String?) {
        resolveKind(
            forFileName: file.displayName,
            contentTypeIdentifier: file.contentTypeIdentifier,
            preferenceRules: preferenceRules
        )
    }

    /// 按文件名与类型解析应归类别。
    ///
    /// 抽出这个重载是因为「已归档文件的重评估」手里只有文件名与类型，
    /// 没有 `FileRecord`（那些文件已脱离顶层索引）。
    private func resolveKind(
        forFileName name: String,
        contentTypeIdentifier: String?,
        preferenceRules: [PreferenceRule]
    ) -> (kind: FileKind, sensitiveReason: String?, sensitiveHighConfidence: Bool, preferenceHoldReason: String?) {
        let ext = (name as NSString).pathExtension.lowercased()
        for rule in preferenceRules where rule.isEnabled {
            switch rule.condition {
            case let .fileExtension(ruleExt):
                if !ruleExt.isEmpty, ruleExt.lowercased() == ext {
                    if let kind = FileKind.from(categoryID: rule.targetCategoryID) {
                        return (kind, nil, false, nil)
                    }
                    // 规则指向的是「票据」「研究资料」这类手动归档类别：它们不是自动整理
                    // 能去的目录。以前这里跳过这条规则，文件于是按扩展名被搬进「文档」，
                    // 与用户刚存下的偏好相反。现在尊重偏好，留在原地等手动归档。
                    if let legacy = ArchiveCategories.category(id: rule.targetCategoryID) {
                        return (.unsorted, nil, false, String(
                            localized: "按你的偏好归入「\(legacy.displayName)」，需要手动归档",
                            comment: "Auto-sort reason: a saved preference targets a manual archive category"
                        ))
                    }
                }
            case let .uniformType(identifier):
                if contentTypeIdentifier == identifier {
                    if let kind = FileKind.from(categoryID: rule.targetCategoryID) {
                        return (kind, nil, false, nil)
                    }
                    if let legacy = ArchiveCategories.category(id: rule.targetCategoryID) {
                        return (.unsorted, nil, false, String(
                            localized: "按你的偏好归入「\(legacy.displayName)」，需要手动归档",
                            comment: "Auto-sort reason: a saved preference targets a manual archive category"
                        ))
                    }
                }
            }
        }

        // Keynote 演示文稿与 SSH/TLS 私钥共用 .key 扩展名，仅凭文件名分不清：
        // 都不自动移动，留在原地等用户判断（私钥仍留在顶层，没有比以前更糟）。
        if ext == "key" {
            if let sensitive = sensitiveOverride(fileName: name), sensitive.highConfidence {
                return (.safeBox, sensitive.reason, true, nil)   // server.key、id_rsa.key 这类明确的私钥名
            }
            return (.unsorted, nil, false, nil)
        }

        let kind = FileKindClassifier.kind(forFileName: name)
        // 敏感命中优先于扩展名：私钥、护照扫描、签证材料常常就是 .pdf/.csv/无扩展名，
        // 只按扩展名会把它们送进「文档」这种谁都可能点开的目录。
        if let sensitive = sensitiveOverride(fileName: name) {
            return (.safeBox, sensitive.reason, sensitive.highConfidence, nil)
        }
        // 文件名提到密码但未满足严格的安全箱规则时（例如带服务名的 `Netflix password.txt`、`QQ密码.txt`），
        // 不把它静默归进「文档」，留在原地等用户判断。
        if kind == .documents, SensitiveContentDetector.hasBroadPasswordName(name) {
            return (.unsorted, nil, false, String(localized: "文件名提到密码，但不确定是不是密码表，留在原地等你判断"))
        }
        return (kind, nil, false, nil)
    }

    /// 敏感文件改判为「安全箱」。
    ///
    /// - Returns: 命中时返回给用户看的依据；未命中返回 nil。
    private func sensitiveOverride(fileName: String) -> (reason: String, highConfidence: Bool)? {
        // 内容级检测需要提取后的正文（`SensitiveContentDetector.detect(content:)`），
        // 而 `AutoSorter` 是纯同步、无目录访问的判定层，因此这里只用文件名 + 扩展名信号。
        let detection = SensitiveContentDetector.detect(fileName: fileName, content: nil)
        guard SensitiveContentDetector.shouldRouteToSafeBox(detection, fileName: fileName) else {
            return nil
        }
        let descriptions = detection.signals.map(\.description)
        let reason = descriptions.isEmpty
            ? String(localized: "看起来包含敏感内容")
            : String(
                localized: "\(descriptions.formatted(.list(type: .and)))，归入「安全箱」",
                comment: "%@ is a list of detected sensitive signals, e.g. \"contains an SSH private key\""
            )
        return (reason, detection.isHighConfidence)
    }

    /// `页面.html` 旁边有 `页面_files`（Chrome、Firefox、Edge 另存网页的格式）。
    static func hasCompanionFolder(fileName: String, topLevelFolders: Set<String>) -> Bool {
        guard !topLevelFolders.isEmpty else { return false }
        let name = fileName as NSString
        let ext = name.pathExtension.lowercased()
        guard ["html", "htm", "xhtml", "shtml"].contains(ext) else { return false }
        let base = name.deletingPathExtension
        return topLevelFolders.contains("\(base)_files") || topLevelFolders.contains("\(base).files")
    }

    /// 从顶层文件里收集匹配 `z\d{2,3}` 或 `r\d{2,3}` 分卷扩展名的主干名（小写）。
    private static func splitArchiveStems(in files: [FileRecord], prefix: Character) -> Set<String> {
        var stems: Set<String> = []
        for file in files where !file.relativePath.contains("/") {
            let name = file.displayName as NSString
            let ext = name.pathExtension.lowercased()
            guard ext.first == prefix,
                  (3...4).contains(ext.count),
                  ext.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber })
            else {
                continue
            }
            let stem = name.deletingPathExtension.lowercased()
            if !stem.isEmpty { stems.insert(stem) }
        }
        return stems
    }

    /// `.zip`／`.rar` 在顶层存在对应的 `.zNN`／`.rNN` 分卷时留在原地，避免拆散分卷。
    private static func isHeldSplitArchiveMainVolume(
        fileName: String,
        splitZipStems: Set<String>,
        splitRarStems: Set<String>
    ) -> Bool {
        let name = fileName as NSString
        let ext = name.pathExtension.lowercased()
        let stem = name.deletingPathExtension.lowercased()
        switch ext {
        case "zip": return splitZipStems.contains(stem)
        case "rar": return splitRarStems.contains(stem)
        default: return false
        }
    }

    /// `decisions` 应已按文件身份筛好。
    private func activeSuppression(for file: FileRecord, decisions: [UserDecision]) -> DecisionKind? {
        let now = clock.now
        for decision in decisions {
            switch decision.kind {
            case .ignore:
                if decision.fileVersion.identity == file.version.identity { return .ignore }
            case .keep, .snooze:
                // 用 matches 而不是 ==：旧状态文件的时间有 1 毫秒量级的往返误差。
                guard decision.fileVersion.matches(file.version) else { continue }
                if decision.isActive(at: now) { return decision.kind }
            case .noAutoSort:
                continue
            }
        }
        return nil
    }

    /// 同一文件版本上是否有已到期的「这次保留」或「稍后提醒」。
    /// `decisions` 应已按文件身份筛好。
    private func hasExpiredKeepOrSnooze(for file: FileRecord, decisions: [UserDecision]) -> Bool {
        let now = clock.now
        return decisions.contains { decision in
            guard decision.kind == .keep || decision.kind == .snooze else { return false }
            guard decision.fileVersion.matches(file.version) else { return false }
            return !decision.isActive(at: now)
        }
    }

    /// 文件最早可以被整理的时刻。
    ///
    /// 两个条件都要满足：
    /// 1. 距最后一次修改已经过了等待时间（文件没在被写入）；
    /// 2. 距被应用发现也过了等待时间。刚拷贝进来、移进来、从压缩包解出来的文件，
    ///    修改时间可能是几个月前，只看 mtime 会让它们一进目录就被移走，而你可能正在用。
    ///
    /// 例外是「积压」：应用首次授权时目录里就已存在的文件，只看修改时间。
    /// 否则新用户授权后要白等一个延迟才能看到整理效果。
    /// 正在被拷进来、却保留了很旧修改时间的积压文件由扫描器的稳定性观察负责（见 DirectoryScanner）。
    private func settleTime(for file: FileRecord, delayMinutes: Int, backlogCutoff: Date?) -> Date {
        let delay = TimeInterval(max(1, delayMinutes)) * 60
        var ready = file.version.modifiedAt.addingTimeInterval(delay)
        let isBacklog = backlogCutoff.map { file.firstSeenAt <= $0 } ?? false
        if !isBacklog {
            ready = max(ready, file.firstSeenAt.addingTimeInterval(delay))
        }
        return ready
    }

    private func reasonText(for kind: FileKind) -> String {
        switch kind {
        case .documents: String(localized: "文档文件，归入「文档」")
        case .apps: String(localized: "安装包或应用，归入「软件」")
        case .images: String(localized: "图片文件，归入「图片」")
        case .media: String(localized: "音视频文件，归入「音视频」")
        case .archives: String(localized: "压缩包，归入「压缩包」")
        case .safeBox: String(localized: "包含敏感内容，归入「安全箱」")
        case .unsorted: String(localized: "认不出类型")
        }
    }

    /// 字幕／歌词扩展名（与 `FileKindClassifier.media` 里的字幕列表一致）。
    static let subtitleExtensions: Set<String> = [
        "srt", "vtt", "ass", "ssa", "sub", "idx", "sup", "lrc",
    ]

    static func isSubtitle(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return subtitleExtensions.contains(ext)
    }

    /// 配对字幕与音视频的主干名：取文件名第一个「.」之前的部分（忽略大小写），
    /// 让 `movie.en.srt` 与 `movie.mkv`、`Episode 01.ass` 与 `Episode 01.rmvb` 对齐。
    static func mediaStem(forFileName name: String) -> String {
        String(name.prefix(while: { $0 != "." })).lowercased()
    }
}

private extension Array where Element == AutoSortDecision {
    /// 字幕和对应的视频／音频绑定：只有同主干名的顶层音视频在同一次评估里一起移走，
    /// 或者该主干名已经在「音视频」目录里时才移动字幕；否则留在原地等视频。
    func holdingOrphanSubtitles(sortedMediaStems: Set<String>) -> [AutoSortDecision] {
        var eligibleStems = Set(
            sortedMediaStems
                .map(AutoSorter.mediaStem(forFileName:))
                .filter { !$0.isEmpty }
        )
        for decision in self
        where decision.shouldMove && decision.kind == .media && !AutoSorter.isSubtitle(fileName: decision.displayName) {
            let stem = AutoSorter.mediaStem(forFileName: decision.displayName)
            if !stem.isEmpty {
                eligibleStems.insert(stem)
            }
        }
        return map { decision in
            guard decision.shouldMove,
                  decision.kind == .media,
                  AutoSorter.isSubtitle(fileName: decision.displayName)
            else {
                return decision
            }
            let stem = AutoSorter.mediaStem(forFileName: decision.displayName)
            if !stem.isEmpty, eligibleStems.contains(stem) {
                return decision
            }
            var held = decision
            held.shouldMove = false
            held.reason = String(localized: "等对应的视频一起整理")
            held.waitUntil = nil
            return held
        }
    }
}
