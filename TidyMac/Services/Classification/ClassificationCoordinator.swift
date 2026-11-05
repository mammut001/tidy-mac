import Foundation

/// 推理截止时间。
///
/// 与 actor 隔离状态分开保存，使模型内部的取消检查可以在非隔离上下文读取。
final class InferenceDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date?

    func set(_ date: Date?) {
        lock.withLock { value = date }
    }

    func isExpired(now: Date) -> Bool {
        guard let deadline = lock.withLock({ value }) else { return false }
        return now >= deadline
    }
}

/// 内容分析协调器。
///
/// 责任边界：
/// - 串行处理候选文件，同一时刻最多一个真实推理任务。
/// - 维护独立的分析代次；新扫描、关开关、换目录、暂停等都会作废历史结果。
/// - 协作式超时：超时后界面回退，但 worker 真正退出前不启动第二个推理。
/// - 结果必须通过条件提交才能生效，迟到结果一律丢弃。
actor ClassificationCoordinator {
    private let repository: any Repository
    private let classifier: any DocumentClassifying
    private let extractor: any ContentExtracting
    private let access: any DirectoryAccessing
    private let clock: any DateProviding
    private let thresholds: AppThresholds

    /// 当前代次。自增即作废所有在途结果。
    private var generation = 0
    /// 是否有 worker 正在跑（含"已超时但尚未退出"的状态）。
    private var isWorkerRunning = false
    /// 界面等待截止时间；超时后不再等待，但 worker 仍会跑完。
    private var deadline: Date?
    private let deadlineProbe = InferenceDeadline()
    private var currentRequestID: UUID?

    /// 会话内缓存。进程重启即失效（macOS 26 没有可靠的模型版本标识）。
    private var cache: [ClassificationValidator.CacheKey: ModelClassification] = [:]

    init(
        repository: any Repository,
        classifier: any DocumentClassifying,
        extractor: any ContentExtracting = DocumentTextExtractor(),
        access: any DirectoryAccessing,
        clock: any DateProviding = SystemDateProvider(),
        thresholds: AppThresholds = .default
    ) {
        self.repository = repository
        self.classifier = classifier
        self.extractor = extractor
        self.access = access
        self.clock = clock
        self.thresholds = thresholds
    }

    // MARK: 代次

    /// 作废当前所有在途结果。返回新的代次。
    @discardableResult
    func invalidate() -> Int {
        generation += 1
        deadline = nil
        currentRequestID = nil
        return generation
    }

    var currentGeneration: Int { generation }

    /// 模型可用性。每次调用都真实检查，不缓存"不可用"结论。
    func availability() async -> SystemModelAvailability {
        await classifier.availability()
    }

    /// 清空会话内缓存（用户清除缓存时调用）。
    func clearCache() {
        cache.removeAll()
    }

    // MARK: 主流程

    struct Progress: Sendable {
        var done: Int
        var total: Int
    }

    /// 分析一批候选文件。
    ///
    /// - Parameters:
    ///   - candidates: 待分析条目（已过滤为 `.needsReview`）。
    ///   - grant: 当前授权。
    ///   - settingsRevision: 设置修订号，用于失败时判定结果是否仍有效。
    ///   - preferenceRevision: 偏好修订号。
    ///   - onResult: 每个文件有结论时回调（MainActor）。
    ///   - isCancelled: 外部取消检查。
    func analyze(
        candidates: [ReviewItem],
        grant: DirectoryGrant,
        settingsRevision: Int,
        preferenceRevision: Int,
        onResult: @escaping @Sendable (ClassificationOutcome) async -> Void,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> AnalysisState {
        guard !candidates.isEmpty else { return .idle }

        // 已有 worker 在跑（即使界面已放弃等待）时不叠加第二个推理。
        guard !isWorkerRunning else {
            return .blocked(reason: .modelUnavailable(.modelNotReady))
        }

        let availability = await classifier.availability()
        guard availability.isAvailable else {
            return .blocked(reason: .modelUnavailable(availability))
        }

        isWorkerRunning = true
        let runGeneration = generation
        defer {
            isWorkerRunning = false
            deadline = nil
            currentRequestID = nil
        }

        let limits = ExtractionLimits.from(thresholds)
        var done = 0
        let total = candidates.count

        for item in candidates {
            if isCancelled() || runGeneration != generation {
                return .cancelling(done: done, total: total)
            }

            // 只有支持的文件才提取。
            guard extractor.supports(relativePath: item.file.relativePath) else {
                done += 1
                continue
            }

            let request = ClassificationRequest(
                grantID: grant.id,
                fileID: item.file.id,
                relativePath: item.file.relativePath,
                displayName: item.file.displayName,
                fileVersion: item.file.version,
                baseSuggestionID: item.suggestion.id,
                analysisGeneration: runGeneration,
                settingsRevision: settingsRevision,
                preferenceRevision: preferenceRevision,
                promptVersion: ClassificationVersions.prompt
            )

            // 缓存命中：仍要走条件提交，人工决策优先。
            let key = ClassificationValidator.cacheKey(for: request)
            if let cached = cache[key] {
                if let suggestion = ClassificationValidator.makeSuggestion(
                    from: cached,
                    request: request,
                    createdAt: clock.now
                ) {
                    _ = try? await repository.saveEnhancedSuggestion(
                        suggestion,
                        expectedBaseSuggestionID: request.baseSuggestionID,
                        expectedFileVersion: request.fileVersion
                    )
                }
                done += 1
                await onResult(ClassificationOutcome(request: request, result: .success(cached)))
                continue
            }

            let outcome = await analyzeOne(
                request: request,
                item: item,
                grant: grant,
                limits: limits,
                isCancelled: isCancelled
            )

            // 代次已变：丢弃结果，不写库。
            guard runGeneration == generation else {
                return .cancelling(done: done, total: total)
            }
            if isCancelled() {
                return .cancelling(done: done, total: total)
            }

            done += 1

            switch outcome.result {
            case let .success(classification):
                cache[key] = classification
                if let suggestion = ClassificationValidator.makeSuggestion(
                    from: classification,
                    request: request,
                    createdAt: clock.now
                ) {
                    // 条件提交：期间的人工决策会让这里返回 false，结果被丢弃。
                    _ = try? await repository.saveEnhancedSuggestion(
                        suggestion,
                        expectedBaseSuggestionID: request.baseSuggestionID,
                        expectedFileVersion: request.fileVersion
                    )
                }
            case let .failure(failure):
                // 模型中途失去能力：整批回退，不再继续请求。
                if case let .modelUnavailable(availability) = failure {
                    await onResult(outcome)
                    return .blocked(reason: .modelUnavailable(availability))
                }
            }

            await onResult(outcome)
        }

        return .idle
    }

    // MARK: 单文件

    private func analyzeOne(
        request: ClassificationRequest,
        item: ReviewItem,
        grant: DirectoryGrant,
        limits: ExtractionLimits,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> ClassificationOutcome {
        currentRequestID = request.id
        let start = clock.now
        let limit = thresholds.inferenceTimeoutSeconds
        deadline = start.addingTimeInterval(limit)
        deadlineProbe.set(deadline)

        // 提取：独立短访问，结束即释放。
        let extraction: Result<ExtractedContent, ClassificationFailure>
        do {
            extraction = .success(try extractSnippet(
                request: request,
                grant: grant,
                limits: limits,
                isCancelled: isCancelled
            ))
        } catch let failure as ClassificationFailure {
            extraction = .failure(failure)
        } catch {
            extraction = .failure(.extractionFailed(.unreadable))
        }

        guard case let .success(content) = extraction else {
            if case let .failure(failure) = extraction {
                return ClassificationOutcome(request: request, result: .failure(failure))
            }
            return ClassificationOutcome(request: request, result: .failure(.unknown))
        }

        do {
            let deadlineProbe = self.deadlineProbe
            let nowProvider = self.clock
            let classification = try await classifier.classify(
                fileName: request.displayName,
                snippet: content.text,
                isCancelled: {
                    isCancelled() || deadlineProbe.isExpired(now: nowProvider.now)
                }
            )
            return ClassificationOutcome(request: request, result: .success(classification))
        } catch let failure as ClassificationFailure {
            return ClassificationOutcome(request: request, result: .failure(failure))
        } catch {
            return ClassificationOutcome(request: request, result: .failure(.unknown))
        }
    }

    private func hasTimedOut() -> Bool {
        deadlineProbe.isExpired(now: clock.now)
    }

    /// 提取片段。开启独立访问，结束即释放（所有路径成对）。
    private func extractSnippet(
        request: ClassificationRequest,
        grant: DirectoryGrant,
        limits: ExtractionLimits,
        isCancelled: @Sendable () -> Bool
    ) throws -> ExtractedContent {
        // 不用 grant.displayPath 拼 URL：必须解析书签并验证根路径。
        let grantAccess = try access.beginAccess(grant: grant)
        defer { grantAccess.end() }

        let url = try PathSafety.resolve(relative: request.relativePath, under: grantAccess.rootURL)
        try PathSafety.ensureNoSymbolicLinkInParents(of: url, under: grantAccess.rootURL)

        // 读取前核对版本，避免分析已变化的文件。
        guard let current = try? FileInspection.version(at: url) else {
            throw ClassificationFailure.extractionFailed(.unreadable)
        }
        guard current == request.fileVersion else {
            throw ClassificationFailure.extractionFailed(.fileChanged)
        }

        let content = try extractor.extract(
            url: url,
            relativePath: request.relativePath,
            expectedVersion: request.fileVersion,
            limits: limits,
            isCancelled: isCancelled
        )

        // 读取后再次核对：期间文件可能被替换。
        if let after = try? FileInspection.version(at: url), after != request.fileVersion {
            throw ClassificationFailure.extractionFailed(.fileChanged)
        }
        return content
    }
}
