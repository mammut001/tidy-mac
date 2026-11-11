import Foundation

/// 集中配置的时间与资源阈值。
///
/// 这些是讨论用的设计起点，不是已验证的最佳值。集中在一处便于试用后调整。
struct AppThresholds: Sendable, Equatable {
    /// "这次保留"抑制建议的天数。
    var keepSuppressionDays: Int
    /// 自动维护对新文件的缓冲天数，从 firstSeenAt 起算。
    var newFileBufferDays: Int
    /// "稍后提醒"可选预设（天）。
    var snoozePresets: [Int]
    /// 单份文本最多读取字节数。
    var maxTextBytes: Int
    /// PDF 最多解析页数。
    var maxPDFPages: Int
    /// 单个 PDF 文件大小上限。
    var maxPDFBytes: Int
    /// 传给模型的字符数上限。
    var maxPromptCharacters: Int
    /// 单次推理等待上限（秒），超时回退基础模式。
    var inferenceTimeoutSeconds: Double
    /// 判定"下载中"时要求大小在两次观察之间保持不变。
    var stabilityObservationInterval: Duration
    /// 自动整理只处理修改时间超过该小时数的文件，避免移动正在使用的内容。
    var autoSortDelayHours: Int

    static let `default` = AppThresholds(
        keepSuppressionDays: 7,
        newFileBufferDays: 7,
        snoozePresets: [1, 7, 30],
        maxTextBytes: 256 * 1024,
        maxPDFPages: 20,
        maxPDFBytes: 25 * 1024 * 1024,
        maxPromptCharacters: 2_000,
        inferenceTimeoutSeconds: 20,
        stabilityObservationInterval: .milliseconds(350),
        autoSortDelayHours: 24
    )

    var keepSuppressionInterval: TimeInterval {
        TimeInterval(keepSuppressionDays) * 86_400
    }

    var newFileBufferInterval: TimeInterval {
        TimeInterval(newFileBufferDays) * 86_400
    }

    func snoozeInterval(days: Int) -> TimeInterval {
        TimeInterval(days) * 86_400
    }
}

extension AppSettings {
    /// 兼容旧版本存储：新增字段缺失时取默认值，不因解码失败丢掉用户已有设置。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        contentAnalysisEnabled = try container.decodeIfPresent(Bool.self, forKey: .contentAnalysisEnabled) ?? false
        notificationsEnabled = try container.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? false
        launchAtLoginEnabled = try container.decodeIfPresent(Bool.self, forKey: .launchAtLoginEnabled) ?? false
        isPaused = try container.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
        autoSortEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoSortEnabled) ?? true
        autoSortDelayHours = try container.decodeIfPresent(Int.self, forKey: .autoSortDelayHours) ?? 24
        lastDigestAt = try container.decodeIfPresent(Date.self, forKey: .lastDigestAt)
        notifiedFileIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .notifiedFileIDs) ?? []
    }
}

/// 应用设置。存 UserDefaults；内容分析与模型默认关闭。
struct AppSettings: Sendable, Equatable, Codable {
    var contentAnalysisEnabled: Bool
    var notificationsEnabled: Bool
    var launchAtLoginEnabled: Bool
    var isPaused: Bool
    /// 自动整理：新下载的文件按类型自动移动到分类目录。
    var autoSortEnabled: Bool
    /// 自动整理只处理「首次发现」超过该小时数的文件，避免干扰正在使用的内容。
    var autoSortDelayHours: Int
    /// 上次发送摘要的时间。用于每周最多一次的节流。
    var lastDigestAt: Date?
    /// 上次摘要已通知过的文件。旧建议未处理时不重复提醒。
    var notifiedFileIDs: Set<UUID>

    static let `default` = AppSettings(
        contentAnalysisEnabled: false,
        notificationsEnabled: false,
        launchAtLoginEnabled: false,
        isPaused: false,
        autoSortEnabled: true,
        autoSortDelayHours: 24,
        lastDigestAt: nil,
        notifiedFileIDs: []
    )
}
