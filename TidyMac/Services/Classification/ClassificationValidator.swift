import Foundation

/// 分类结果校验。纯逻辑，不接触文件系统与 SDK，便于穷举测试。
enum ClassificationValidator {

    /// 结果是否可被接受为建议。
    ///
    /// 模型可能给出非法或失效类别，必须逐项检查：
    /// - 类别 ID 必须存在于当前允许集合。
    /// - 只接受归档类别或"需要判断"，永不接受清理类动作。
    static func makeSuggestion(
        from classification: ModelClassification,
        request: ClassificationRequest,
        createdAt: Date
    ) -> Suggestion? {
        switch classification.category {
        case .needsReview:
            // 模型说证据不足：保持需要人工判断，但来源标为模型，
            // 让界面能区分"规则也没判断出来"和"模型分析后仍不确定"。
            return Suggestion(
                fileID: request.fileID,
                fileVersion: request.fileVersion,
                kind: .needsReview,
                source: .model,
                rationale: ModelDocumentCategory.needsReview.rationale,
                createdAt: createdAt
            )
        default:
            guard let categoryID = classification.category.archiveCategoryID,
                  ArchiveCategories.validIDs.contains(categoryID),
                  ArchiveCategories.category(id: categoryID) != nil
            else {
                // 类别无效：不产生建议，调用方回退基础模式。
                return nil
            }
            return Suggestion(
                fileID: request.fileID,
                fileVersion: request.fileVersion,
                kind: .archive(categoryID: categoryID),
                source: .model,
                rationale: classification.category.rationale,
                createdAt: createdAt
            )
        }
    }

    /// 该文件是否应进入分析队列。
    ///
    /// 候选必须全部满足：
    /// - 建议类型为 `.needsReview`（图片、安装包、压缩包以及已匹配偏好的不送模型）
    /// - 文件仍在源位置且未归档
    /// - 没有生效的 keep / snooze / ignore
    static func isCandidate(
        item: ReviewItem,
        isBeyondBuffer: Bool
    ) -> Bool {
        guard item.suggestion.kind == .needsReview else { return false }
        guard item.suppression == nil else { return false }
        guard item.file.isPresentAtSource, !item.file.isArchived else { return false }
        return true
    }

    /// 缓存键。
    ///
    /// 包含文件版本、提取器与提示词版本、类别配置摘要、系统版本与适配器版本。
    /// 无法可靠区分模型版本时保守失效（只做会话内缓存），
    /// 因此这里不含模型版本字段，由协调器在进程重启时清空。
    struct CacheKey: Hashable, Sendable {
        var grantID: UUID
        var fileID: UUID
        var fileVersion: FileVersion
        var extractorVersion: Int
        var promptVersion: Int
        var categoryConfigurationDigest: String
        var systemVersion: String
    }

    static func cacheKey(
        for request: ClassificationRequest,
        systemVersion: String = ProcessInfo.processInfo.operatingSystemVersionString
    ) -> CacheKey {
        CacheKey(
            grantID: request.grantID,
            fileID: request.fileID,
            fileVersion: request.fileVersion,
            extractorVersion: ClassificationVersions.extractor,
            promptVersion: ClassificationVersions.prompt,
            categoryConfigurationDigest: categoryDigest(),
            systemVersion: systemVersion
        )
    }

    /// 类别配置摘要。类别集合变化时缓存失效。
    static func categoryDigest() -> String {
        let signature = ArchiveCategories.all
            .map { "\($0.id)=\($0.directoryName)" }   // 用固定的目录名：界面语言变化不应让缓存失效
            .sorted()
            .joined(separator: "|")
        // 轻量摘要即可：不用于安全用途，只用于缓存失效。
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in signature.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16)
    }
}
