import Foundation

// MARK: - 分析状态

/// 内容分析的整体状态。与扫描状态分开，界面不能因为模型慢而卡住。
enum AnalysisState: Equatable, Sendable {
    /// 用户关闭了内容分析，或从未开启。
    case idle
    case running(done: Int, total: Int)
    /// 已请求取消，等 worker 真正退出。
    case cancelling(done: Int, total: Int)
    /// 模型不可用或批次被阻断，保留规则建议。
    case blocked(reason: AnalysisBlockReason)
}

enum AnalysisBlockReason: Equatable, Sendable {
    case modelUnavailable(SystemModelAvailability)
    case contentAnalysisDisabled
    case grantUnavailable

    var localizedDescription: String {
        switch self {
        case let .modelUnavailable(availability):
            availability.localizedDescription
        case .contentAnalysisDisabled:
            String(localized: "内容分析已关闭")
        case .grantUnavailable:
            String(localized: "目录授权不可用，需要重新授权")
        }
    }
}

/// 系统模型可用性。与 SDK 的 `Availability` 一对一映射，
/// 但不把 SDK 类型带到 UI 与业务层。
enum SystemModelAvailability: Equatable, Sendable {
    case available
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unknown(String)

    var isAvailable: Bool { self == .available }

    var localizedDescription: String {
        switch self {
        case .available:
            String(localized: "本机模型可用")
        case .deviceNotEligible:
            String(localized: "这台 Mac 暂不支持本地模型，仍可手动整理")
        case .appleIntelligenceNotEnabled:
            String(localized: "系统尚未开启 Apple Intelligence，可在系统设置中开启")
        case .modelNotReady:
            String(localized: "系统模型尚未就绪，当前仍可用规则和手动分类，稍后可重新检查")
        case let .unknown(detail):
            String(localized: "本地模型暂不可用（\(detail)）")
        }
    }
}

// MARK: - 分类结果

/// 模型输出的有限类别。映射到 `ArchiveCategories` 之前必须校验。
enum ModelDocumentCategory: String, Sendable, Codable, CaseIterable {
    case receipts
    case research
    case work
    case other
    /// 证据不足，保留人工判断。
    case needsReview

    /// 映射到应用内归档类别 ID；`needsReview` 没有对应类别。
    var archiveCategoryID: String? {
        switch self {
        case .receipts: ArchiveCategories.receipts.id
        case .research: ArchiveCategories.research.id
        case .work: ArchiveCategories.work.id
        case .other: ArchiveCategories.other.id
        case .needsReview: nil
        }
    }

    /// 界面「依据」文案。
    ///
    /// 刻意不用模型自由文本：避免把正文里的姓名、账号等写进持久化解释。
    var rationale: String {
        switch self {
        case .receipts: String(localized: "根据文字片段，可能属于票据")
        case .research: String(localized: "根据文字片段，可能属于研究资料")
        case .work: String(localized: "根据文字片段，可能属于工作文档")
        case .other: String(localized: "根据文字片段，用途明确但不属于已有类别")
        case .needsReview: String(localized: "文字片段不足以判断用途")
        }
    }
}

/// 适配器返回的分类结果（尚未经过业务校验）。
struct ModelClassification: Equatable, Sendable {
    var category: ModelDocumentCategory
}

// MARK: - 失败原因

/// 归一化后的分析失败原因。
///
/// SDK 的错误类型跨版本不一致，因此适配器统一转换成这个枚举；
/// UI 与日志只接触这里，不直接 switch SDK 错误。
enum ClassificationFailure: Error, Equatable, Sendable {
    case modelUnavailable(SystemModelAvailability)
    case guardrailViolation
    case unsupportedLanguage
    case contextWindowExceeded
    case timedOut
    case cancelled
    case extractionFailed(ExtractionFailure)
    case invalidOutput
    /// 文件名或正文命中敏感特征（私钥、凭证、证件等）：不读取或不送给模型。
    case sensitiveContent
    case unknown

    var localizedDescription: String {
        switch self {
        case let .modelUnavailable(availability): availability.localizedDescription
        case .guardrailViolation: String(localized: "系统模型拒绝了这次分析")
        case .unsupportedLanguage: String(localized: "系统模型不支持这份内容的语言")
        case .contextWindowExceeded: String(localized: "内容过长，已回退到人工判断")
        case .timedOut: String(localized: "分析等待超时，已回退到人工判断")
        case .cancelled: String(localized: "分析已取消")
        case let .extractionFailed(failure): failure.localizedDescription
        case .invalidOutput: String(localized: "分析结果无效，已回退到人工判断")
        case .sensitiveContent: String(localized: "疑似敏感文件，未交给本地模型分析")
        case .unknown: String(localized: "分析失败，已回退到人工判断")
        }
    }

    /// 同一文件版本再试一次大概率得到同样结论的失败。
    ///
    /// 协调器按文件版本（缓存键含 `FileVersion`）在会话内记住它们，后续扫描不再重复提取或推理；
    /// 文件一变就重新分析，清除建议缓存或重启应用后也会重试。
    /// 超时也记住：否则一份总要 20 秒以上的文件每次扫描都会白跑一遍推理。
    /// 模型不可用、取消、读不到、文件变化与未知错误可能是暂时的，不记。
    var isRepeatableForSameFileVersion: Bool {
        switch self {
        case .guardrailViolation, .unsupportedLanguage, .contextWindowExceeded,
             .timedOut, .invalidOutput, .sensitiveContent:
            true
        case let .extractionFailed(failure):
            switch failure {
            case .unsupportedType, .notRegularFile, .tooLarge, .encrypted, .noText, .undecodable:
                true
            case .unreadable, .fileChanged:
                false
            }
        case .modelUnavailable, .cancelled, .unknown:
            false
        }
    }
}

enum ExtractionFailure: Equatable, Sendable {
    case unsupportedType
    case notRegularFile
    case tooLarge(limit: Int64)
    case encrypted
    case noText
    case undecodable
    case unreadable
    case fileChanged

    var localizedDescription: String {
        switch self {
        case .unsupportedType: String(localized: "暂不支持分析这类文件")
        case .notRegularFile: String(localized: "不是普通文件")
        case let .tooLarge(limit): String(localized: "文件超过分析上限（\(FileInspection.formatBytes(limit))）")
        case .encrypted: String(localized: "文件已加密，无法读取文字")
        case .noText: String(localized: "没有可提取的文字（可能是扫描件）")
        case .undecodable: String(localized: "文字编码无法识别")
        case .unreadable: String(localized: "无法读取文件")
        case .fileChanged: String(localized: "文件在分析期间发生变化")
        }
    }
}

// MARK: - 提取结果

/// 受限提取的产物。只含可安全传递的值类型，不含 URL 或 PDFDocument。
struct ExtractedContent: Equatable, Sendable {
    var text: String
    /// 是否因为字符上限被截断。界面不宣称模型看过全文。
    var wasTruncated: Bool
    /// 提取器版本，参与缓存键。
    var extractorVersion: Int
}

// MARK: - 分析请求

/// 一次分类请求。包含条件提交所需的全部校验字段。
struct ClassificationRequest: Identifiable, Sendable {
    let id: UUID
    let grantID: UUID
    let fileID: UUID
    /// 请求发出时的文件版本与路径快照。
    let relativePath: String
    let displayName: String
    let fileVersion: FileVersion
    /// 基础规则建议 ID。条件提交要求它仍是当前活动建议。
    let baseSuggestionID: UUID
    /// 分析代次。代次变化后结果一律丢弃。
    let analysisGeneration: Int
    /// 设置与偏好的修订号，用于检测撤销。
    let settingsRevision: Int
    let preferenceRevision: Int
    let promptVersion: Int

    init(
        id: UUID = UUID(),
        grantID: UUID,
        fileID: UUID,
        relativePath: String,
        displayName: String,
        fileVersion: FileVersion,
        baseSuggestionID: UUID,
        analysisGeneration: Int,
        settingsRevision: Int,
        preferenceRevision: Int,
        promptVersion: Int
    ) {
        self.id = id
        self.grantID = grantID
        self.fileID = fileID
        self.relativePath = relativePath
        self.displayName = displayName
        self.fileVersion = fileVersion
        self.baseSuggestionID = baseSuggestionID
        self.analysisGeneration = analysisGeneration
        self.settingsRevision = settingsRevision
        self.preferenceRevision = preferenceRevision
        self.promptVersion = promptVersion
    }
}

/// 单次分析的结果，包含成功或失败。
struct ClassificationOutcome: Sendable {
    var request: ClassificationRequest
    var result: Result<ModelClassification, ClassificationFailure>
}

// MARK: - 版本常量

enum ClassificationVersions {
    /// 提示词版本。修改提示词文本时必须递增，使缓存失效。
    static let prompt = 1
    /// 提取器版本。修改提取逻辑时必须递增。
    /// 2：新增 Word／RTF／OpenDocument／Pages。
    static let extractor = 2
}
