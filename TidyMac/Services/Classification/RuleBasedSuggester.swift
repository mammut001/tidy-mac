import Foundation
import UniformTypeIdentifiers

/// 规则模式建议引擎。
///
/// 明确边界（来自产品报告第 4 节）：
/// - 安装包／压缩包只进入"待检查清单"，不判断"可删除"。
/// - 图片可以按类型建议归档。
/// - 纯文本／PDF 在没有语义证据时不声称识别出发票或论文，交给人工分类。
/// - 任何建议都不默认选中。
struct RuleBasedSuggester: Sendable {
    private let thresholds: AppThresholds
    private let clock: any DateProviding

    init(thresholds: AppThresholds = .default, clock: any DateProviding = SystemDateProvider()) {
        self.thresholds = thresholds
        self.clock = clock
    }

    /// 安装介质与压缩包扩展名。
    static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg", "iso"]
    static let archiveExtensions: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst",
        "aar", "yaa", "xip", "cpgz", "lz4", "lzma", "tbz", "tbz2", "txz", "cab", "cpio",
    ]

    struct Context: Sendable {
        var file: FileRecord
        var preferenceRules: [PreferenceRule]
    }

    /// 生成一条建议（如果该文件当前应有建议）。
    func suggestion(for context: Context) -> Suggestion? {
        let file = context.file

        // 明确偏好优先：用户自己设定过的规则。支持自动整理分类（FileKind）和手动归档分类（ArchiveCategories）。
        if let rule = matchingPreference(for: file, in: context.preferenceRules),
           (FileKind.from(categoryID: rule.targetCategoryID)?.isAutoMovable == true
            || ArchiveCategories.category(id: rule.targetCategoryID) != nil) {
            return Suggestion(
                fileID: file.id,
                fileVersion: file.version,
                kind: .archive(categoryID: rule.targetCategoryID),
                source: .rule,
                rationale: "按你的偏好：\(rule.condition.localizedDescription)",
                createdAt: clock.now
            )
        }

        let ext = (file.displayName as NSString).pathExtension.lowercased()

        if Self.installerExtensions.contains(ext) {
            return Suggestion(
                fileID: file.id,
                fileVersion: file.version,
                kind: .reviewTemporary,
                source: .rule,
                rationale: "安装介质，\(ageDescription(for: file))。是否保留由你决定",
                createdAt: clock.now
            )
        }

        if Self.archiveExtensions.contains(ext) {
            return Suggestion(
                fileID: file.id,
                fileVersion: file.version,
                kind: .reviewTemporary,
                source: .rule,
                rationale: "压缩包，\(ageDescription(for: file))。可能已经解压过",
                createdAt: clock.now
            )
        }

        if isImage(file) {
            return Suggestion(
                fileID: file.id,
                fileVersion: file.version,
                kind: .archive(categoryID: ArchiveCategories.images.id),
                source: .rule,
                rationale: "图片文件，\(ageDescription(for: file))",
                createdAt: clock.now
            )
        }

        // 其余文件：没有语义证据，交给用户判断。
        return Suggestion(
            fileID: file.id,
            fileVersion: file.version,
            kind: .needsReview,
            source: .rule,
            rationale: "\(fileTypeDescription(for: file))，用途不明确",
            createdAt: clock.now
        )
    }

    private func matchingPreference(for file: FileRecord, in rules: [PreferenceRule]) -> PreferenceRule? {
        let ext = (file.displayName as NSString).pathExtension.lowercased()
        for rule in rules where rule.isEnabled {
            switch rule.condition {
            case let .fileExtension(ruleExt):
                if !ruleExt.isEmpty, ruleExt.lowercased() == ext { return rule }
            case let .uniformType(identifier):
                if file.contentTypeIdentifier == identifier { return rule }
            }
        }
        return nil
    }

    private func isImage(_ file: FileRecord) -> Bool {
        if let identifier = file.contentTypeIdentifier,
           let type = UTType(identifier), type.conforms(to: .image) {
            return true
        }
        let ext = (file.displayName as NSString).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "bmp", "svg"].contains(ext)
    }

    private func fileTypeDescription(for file: FileRecord) -> String {
        let ext = (file.displayName as NSString).pathExtension.lowercased()
        if ext == "pdf" { return "PDF 文档" }
        if ["txt", "md", "rtf"].contains(ext) { return "文本文档" }
        if ext.isEmpty { return "无扩展名文件" }
        return ".\(ext) 文件"
    }

    /// 只显示"首次发现于"的时长，不把创建／修改时间当作下载时间。
    ///
    /// 报告要求：只有存在可靠下载来源时才显示"下载于"，第一版没有可靠来源，
    /// 因此统一用首次发现时间描述。
    func ageDescription(for file: FileRecord) -> String {
        let interval = clock.now.timeIntervalSince(file.firstSeenAt)
        let days = Int(interval / 86_400)
        if days <= 0 {
            let hours = Int(interval / 3_600)
            if hours <= 0 { return "首次发现于刚刚" }
            return "首次发现于 \(hours) 小时前"
        }
        return "首次发现于 \(days) 天前"
    }
}
