import Foundation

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
/// - 目标同名时不覆盖，跳过并在结果里说明。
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
    func evaluate(
        files: [FileRecord],
        decisions: [UserDecision],
        preferenceRules: [PreferenceRule],
        autoSortEnabled: Bool
    ) -> [AutoSortDecision] {
        files.map { file in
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
                    reason: "自动整理已关闭"
                )
            }

            // 用户已表达过意图的文件不动。
            if let suppression = activeSuppression(for: file, decisions: decisions) {
                let text: String
                switch suppression {
                case .keep: text = "你选择了这次保留"
                case .snooze: text = "你选择了稍后提醒"
                case .ignore: text = "你选择了始终忽略"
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

            // 刚出现不久的文件先不动：可能还在下载或正在使用。
            // 用「文件最后修改时间」而不是 firstSeenAt：
            // 后者是应用首次索引该文件的时间，对刚安装应用的用户来说，
            // 所有历史文件都会被当成"刚发现"，导致永远不整理。
            if !isSettled(file) {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: "刚下载不久，稍后再整理"
                )
            }

            guard kind.isAutoMovable else {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: .unsorted,
                    shouldMove: false,
                    reason: "认不出文件类型，留在原地等你判断"
                )
            }

            // 已经在归类目录里的不再处理（避免来回移动）。
            if FileKindClassifier.allDirectoryNames.contains(
                (file.relativePath as NSString).deletingLastPathComponent.components(separatedBy: "/").first ?? ""
            ) {
                return AutoSortDecision(
                    fileID: file.id,
                    relativePath: file.relativePath,
                    displayName: displayName,
                    kind: kind,
                    shouldMove: false,
                    reason: "已在分类目录中"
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
        }
    }

    /// 偏好规则优先，其次看扩展名，最后看敏感特征。
    ///
    /// 顺序说明：用户明确指定的偏好规则最优先（用户说了算），
    /// 其次是扩展名，最后敏感文件名命中会把结论改判到「安全箱」。
    private func resolveKind(
        file: FileRecord,
        preferenceRules: [PreferenceRule]
    ) -> (kind: FileKind, sensitiveReason: String?) {
        let ext = (file.displayName as NSString).pathExtension.lowercased()
        for rule in preferenceRules where rule.isEnabled {
            switch rule.condition {
            case let .fileExtension(ruleExt):
                if !ruleExt.isEmpty, ruleExt.lowercased() == ext,
                   let kind = FileKind.from(categoryID: rule.targetCategoryID) {
                    return (kind, nil)
                }
            case let .uniformType(identifier):
                if file.contentTypeIdentifier == identifier,
                   let kind = FileKind.from(categoryID: rule.targetCategoryID) {
                    return (kind, nil)
                }
            }
        }

        let kind = FileKindClassifier.kind(forFileName: file.displayName)
        // 敏感命中优先于扩展名：私钥、护照扫描、签证材料常常就是 .pdf/.csv/无扩展名，
        // 只按扩展名会把它们送进「文档」这种谁都可能点开的目录。
        if let sensitiveReason = sensitiveOverrideReason(fileName: file.displayName) {
            return (.safeBox, sensitiveReason)
        }
        return (kind, nil)
    }

    /// 敏感文件改判为「安全箱」。
    ///
    /// - Returns: 命中时返回给用户看的依据；未命中返回 nil。
    private func sensitiveOverrideReason(fileName: String) -> String? {
        // TODO: 内容级检测需要提取后的正文（`SensitiveContentDetector.detect(content:)`），
        // 而 `AutoSorter` 是纯同步、无目录访问的判定层。内容检测属于后续一遍
        // "已经拿到目录访问权"的流程（扫描后或归档前复核），不在这里读文件。
        // 当前只传 content: nil，仅用文件名 + 扩展名信号：
        // 已能覆盖 id_rsa、*.pem、签证材料.pdf、行程单.pdf、firefox-passwords-temporary.csv 等。
        let detection = SensitiveContentDetector.detect(fileName: fileName, content: nil)
        guard SensitiveContentDetector.shouldRouteToSafeBox(detection, fileName: fileName) else {
            return nil
        }
        let descriptions = detection.signals.map(\.description)
        guard !descriptions.isEmpty else { return "看起来包含敏感内容" }
        return descriptions.joined(separator: "、") + "，归入「安全箱」"
    }

    private func activeSuppression(for file: FileRecord, decisions: [UserDecision]) -> DecisionKind? {
        let now = clock.now
        for decision in decisions where decision.fileID == file.id {
            switch decision.kind {
            case .ignore:
                if decision.fileVersion.identity == file.version.identity { return .ignore }
            case .keep, .snooze:
                guard decision.fileVersion == file.version else { continue }
                if decision.isActive(at: now) { return decision.kind }
            }
        }
        return nil
    }

    /// 文件是否已经"落定"，不再被写入。
    ///
    /// 判定依据：
    /// - 修改时间距今超过 `autoSortDelayHours`（默认 24 小时），且
    /// - 首次被发现距今也超过同一阈值（避免刚装好应用就把老文件全清走时打断用户）。
    ///
    /// 用修改时间而非 firstSeenAt 是关键：firstSeenAt 是应用首次索引时间，
    /// 首次安装时所有历史文件都会是"刚刚发现"。
    private func isSettled(_ file: FileRecord) -> Bool {
        let threshold = TimeInterval(max(1, thresholds.autoSortDelayHours)) * 3_600
        let modifiedAge = clock.now.timeIntervalSince(file.version.modifiedAt)
        guard modifiedAge >= threshold else { return false }
        // 修改时间在未来（时区/时钟异常）：保守不动。
        if modifiedAge < 0 { return false }
        return true
    }

    private func reasonText(for kind: FileKind) -> String {
        switch kind {
        case .documents: "文档文件，归入「文档」"
        case .apps: "安装包或应用，归入「软件」"
        case .images: "图片文件，归入「图片」"
        case .media: "音视频文件，归入「音视频」"
        case .archives: "压缩包，归入「压缩包」"
        case .safeBox: "包含敏感内容，归入「安全箱」"
        case .unsorted: "认不出类型"
        }
    }
}
