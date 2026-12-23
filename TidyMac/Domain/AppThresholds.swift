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
    /// 自动整理的默认等待分钟数：文件最后修改、且进入目录都超过这个时间才会被整理，
    /// 避免移动正在使用的内容。用户可以在设置里改，这里只是默认值。
    var autoSortDelayMinutes: Int
    /// 只有最近这么多秒内改动过的文件才需要做「两次观察」的稳定性检查。
    /// 早就没有变化的文件不可能还在下载，逐个等待只会让扫描慢到数分钟。
    var stabilityQuietPeriodSeconds: Double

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
        autoSortDelayMinutes: 60,
        stabilityQuietPeriodSeconds: 30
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
        // 旧设置里没有这个字段时按「关闭」处理：自动整理会移动文件，必须由用户明确开启。
        // 之前版本把缺失解码成「开启」，等于更新时替用户打开了它。
        autoSortEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoSortEnabled) ?? false
        // 没有这个字段的设置来自默认开启自动整理的旧版本：那时的「开启」不是用户的选择，
        // 按「还没选择」处理，授权后会问一次并先预览。以前把它当成已选择，升级用户永远看不到询问。
        autoSortDecided = try container.decodeIfPresent(Bool.self, forKey: .autoSortDecided) ?? false
        // 旧设置没有「为哪个目录做的选择」：按没有选择处理，授权后会重新问一次并先预览。
        // 旧版本默认开启自动整理，那时的「开启」不一定是用户的决定。
        autoSortConsentPath = try container.decodeIfPresent(String.self, forKey: .autoSortConsentPath)
        // 兼容旧字段（小时）：旧设置里存过小时数就换算成分钟，没有则用默认值。
        if let minutes = try container.decodeIfPresent(Int.self, forKey: .autoSortDelayMinutes) {
            autoSortDelayMinutes = minutes
        } else if let legacy = try? decoder.container(keyedBy: LegacyKeys.self),
                  let hours = try legacy.decodeIfPresent(Int.self, forKey: .autoSortDelayHours) {
            autoSortDelayMinutes = hours * 60
        } else {
            autoSortDelayMinutes = AppThresholds.default.autoSortDelayMinutes
        }
        lastDigestAt = try container.decodeIfPresent(Date.self, forKey: .lastDigestAt)
        notifiedFileIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .notifiedFileIDs) ?? []
        showMoveToast = try container.decodeIfPresent(Bool.self, forKey: .showMoveToast) ?? true
        lastMoveBatch = try container.decodeIfPresent(PersistedMoveBatch.self, forKey: .lastMoveBatch)
    }

    private enum LegacyKeys: String, CodingKey {
        case autoSortDelayHours
    }
}

/// 最近一次整理（归档或移到废纸篓）对应的授权与计划 ID，供重启后「恢复这一批」精准定位。
struct PersistedMoveBatch: Sendable, Equatable, Codable {
    var grantID: UUID
    var planIDs: Set<UUID>
}

/// 应用设置。存 UserDefaults；内容分析、模型与自动整理默认关闭。
struct AppSettings: Sendable, Equatable, Codable {
    var contentAnalysisEnabled: Bool
    var notificationsEnabled: Bool
    var launchAtLoginEnabled: Bool
    var isPaused: Bool
    /// 自动整理：新下载的文件按类型自动移动到分类目录。默认关闭，需用户明确开启。
    var autoSortEnabled: Bool
    /// 用户是否已经就「自动整理」做出过明确选择（开启或明确选择只手动）。
    /// 为 false 时界面会询问一次，询问之前不会移动任何文件。
    var autoSortDecided: Bool
    /// 上面的选择是针对哪个目录做的（授权目录的路径）。
    ///
    /// 自动整理的同意只对这一个目录有效：换目录、移除后重新添加、状态丢失后重新授权，
    /// 都要重新询问并先给出预览，否则新目录里的全部积压会在没有预览的情况下被立刻搬走。
    var autoSortConsentPath: String? = nil
    /// 自动整理的等待分钟数：文件最后修改、且进入目录都超过该时间才处理。
    var autoSortDelayMinutes: Int
    /// 上次发送摘要的时间。用于每周最多一次的节流。
    var lastDigestAt: Date?
    /// 上次摘要已通知过的文件。旧建议未处理时不重复提醒。
    var notifiedFileIDs: Set<UUID>
    /// 整理搬动文件后，在屏幕右上角用动画告诉你「搬去了哪」。默认开启：这是只读提示，不动文件。
    var showMoveToast: Bool = true
    /// 最近一次整理批次对应的授权与计划 ID，重启后用于恢复完整批次。
    var lastMoveBatch: PersistedMoveBatch? = nil

    static let `default` = AppSettings(
        contentAnalysisEnabled: false,
        notificationsEnabled: false,
        launchAtLoginEnabled: false,
        isPaused: false,
        autoSortEnabled: false,
        autoSortDecided: false,
        autoSortDelayMinutes: AppThresholds.default.autoSortDelayMinutes,
        lastDigestAt: nil,
        notifiedFileIDs: []
    )

    /// 设置里可选的等待时间（分钟）。
    static let delayChoices: [Int] = [10, 30, 60, 360, 1_440]

    static func delayText(minutes: Int) -> String {
        switch minutes {
        case ..<60: String(localized: "\(minutes) 分钟")
        case 60..<1_440 where minutes % 60 == 0: String(localized: "\(minutes / 60) 小时")
        case 1_440...: minutes % 1_440 == 0 ? String(localized: "\(minutes / 1_440) 天") : String(localized: "\(minutes / 60) 小时")
        default: String(localized: "\(minutes) 分钟")
        }
    }
}
