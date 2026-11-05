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

    static let `default` = AppThresholds(
        keepSuppressionDays: 7,
        newFileBufferDays: 7,
        snoozePresets: [1, 7, 30],
        maxTextBytes: 256 * 1024,
        maxPDFPages: 20,
        maxPDFBytes: 25 * 1024 * 1024,
        maxPromptCharacters: 2_000,
        inferenceTimeoutSeconds: 20,
        stabilityObservationInterval: .milliseconds(350)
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

/// 应用设置。存 UserDefaults；内容分析与模型默认关闭。
struct AppSettings: Sendable, Equatable, Codable {
    var contentAnalysisEnabled: Bool
    var notificationsEnabled: Bool
    var launchAtLoginEnabled: Bool
    var isPaused: Bool

    static let `default` = AppSettings(
        contentAnalysisEnabled: false,
        notificationsEnabled: false,
        launchAtLoginEnabled: false,
        isPaused: false
    )
}
