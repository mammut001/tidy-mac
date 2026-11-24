import Foundation

/// 当前分析代次的锁保护副本。
///
/// 协作式取消检查（PDF 逐页循环、模型适配器）在非隔离上下文执行，读不到 actor 状态；
/// 另存一份，作废后在途的提取与推理能在下一个检查点自行停下。
final class GenerationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var current: Int { lock.withLock { value } }

    func set(_ newValue: Int) {
        lock.withLock { value = newValue }
    }
}

/// 一次性结果槽：谁先到用谁，后到的被忽略。只允许一个等待者。
///
/// 用它而不是 `withTaskGroup` 让 sleep 与推理赛跑：任务组退出前必须等所有子任务结束，
/// 模型不配合取消时，界面仍会被拖到模型返回为止。
final class FirstArrival<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived: Value?
    private var waiter: CheckedContinuation<Value, Never>?

    func offer(_ value: Value) {
        let resumable: CheckedContinuation<Value, Never>? = lock.withLock {
            guard arrived == nil else { return nil }
            arrived = value
            let pending = waiter
            waiter = nil
            return pending
        }
        resumable?.resume(returning: value)
    }

    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let ready: Value? = lock.withLock {
                if let arrived { return arrived }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// 等一次推理时先到的事件。
private enum InferenceArrival: Sendable {
    case finished(Result<ModelClassification, ClassificationFailure>)
    /// 到了截止时间，界面不再等。
    case deadline
    /// 代次作废或任务被取消。
    case abandoned
}

/// 内容分析协调器。
///
/// 责任边界：
/// - 串行处理候选文件，同一时刻最多一个真实推理任务。
/// - 维护独立的分析代次；新扫描、关开关、换目录、暂停等都会作废历史结果。
///   新的一批总是取代旧批次，并排队等旧 worker 真正退出，而不是被当成"模型未就绪"丢掉。
/// - 协作式超时：到截止时间立即报超时并请求取消，界面回退；
///   但 worker 真正退出前不启动第二个推理。
/// - 结果必须通过条件提交才能生效，迟到结果一律丢弃。
/// - 命中敏感特征的文件不读取、不送给模型（见 `SensitiveContentDetector`）。
actor ClassificationCoordinator {
    private let repository: any Repository
    private let classifier: any DocumentClassifying
    private let extractor: any ContentExtracting
    private let access: any DirectoryAccessing
    private let clock: any DateProviding
    private let thresholds: AppThresholds

    /// 当前代次。自增即作废所有在途结果。
    private var generation = 0
    private let generationProbe = GenerationProbe()
    /// 是否有批次在跑。
    private var isBatchRunning = false
    /// 在途的真实推理。界面放弃等待（超时、作废、取消）后它可能仍在跑；
    /// 它真正退出之前不发起下一次推理。
    private var inFlight: (token: UUID, task: Task<Void, Never>)?
    /// 当前批次正在等的推理结果槽。作废时立即唤醒，不等模型返回。
    private var currentWait: FirstArrival<InferenceArrival>?
    /// 等 worker 状态变化（推理退出、批次结束、代次变化）的调用方。
    private var workerWaiters: [CheckedContinuation<Void, Never>] = []
    private var currentRequestID: UUID?

    /// 会话内缓存。进程重启即失效（macOS 26 没有可靠的模型版本标识）。
    private var cache: [ClassificationValidator.CacheKey: ModelClassification] = [:]
    /// 同一文件版本必然重复的失败（见 `ClassificationFailure.isRepeatableForSameFileVersion`）。
    /// 键含文件版本：文件变化后自动重新分析。
    private var failureCache: [ClassificationValidator.CacheKey: ClassificationFailure] = [:]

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
    ///
    /// 立即放弃等待在途推理并请求取消；推理真正退出之前仍占着 worker。
    @discardableResult
    func invalidate() -> Int {
        generation += 1
        generationProbe.set(generation)
        currentRequestID = nil
        currentWait?.offer(.abandoned)
        inFlight?.task.cancel()
        wakeWorkerWaiters()
        return generation
    }

    var currentGeneration: Int { generation }

    /// 模型可用性。每次调用都真实检查，不缓存"不可用"结论。
    func availability() async -> SystemModelAvailability {
        await classifier.availability()
    }

    /// 清空会话内缓存（用户清除缓存时调用）。记住的失败一并清除，下次会重新分析。
    func clearCache() {
        cache.removeAll()
        failureCache.removeAll()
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
        let total = candidates.count

        // 新的一批取代旧批次：旧批次按过期的列表排队（扫描刚结束、偏好刚改、刚开启分析），
        // 它的结果本来也会被条件提交拒绝。
        let runGeneration = invalidate()

        // 旧 worker（含界面已放弃等待、尚未退出的推理）真正退出前不叠加第二个推理。
        // 在这里排队等它，而不是把"忙"报成"模型未就绪"并丢掉这一批。
        while isBatchRunning || inFlight != nil {
            await waitForWorkerChange()
            guard runGeneration == generation else {
                return .cancelling(done: 0, total: total)
            }
        }

        // 先占住 worker 再 await，避免两次调用在检查与占用之间同时通过。
        isBatchRunning = true
        defer {
            isBatchRunning = false
            currentRequestID = nil
            wakeWorkerWaiters()
        }

        let availability = await classifier.availability()
        guard availability.isAvailable else {
            return .blocked(reason: .modelUnavailable(availability))
        }

        let limits = ExtractionLimits.from(thresholds)
        var done = 0

        for item in candidates {
            if isCancelled() || runGeneration != generation {
                return .cancelling(done: done, total: total)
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

            // 文件名已命中敏感特征（私钥、密码导出、证件等）或包含私钥词组：不读取正文，更不送给模型。
            if SensitiveContentDetector.shouldBlockModelSubmission(fileName: item.file.displayName) {
                done += 1
                await onResult(ClassificationOutcome(request: request, result: .failure(.sensitiveContent)))
                continue
            }

            // 只有支持的文件才提取。
            guard extractor.supports(relativePath: item.file.relativePath) else {
                done += 1
                continue
            }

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

            // 同一文件版本上次已确定失败：直接给出原因，不再提取、不再推理。
            if let failure = failureCache[key] {
                done += 1
                await onResult(ClassificationOutcome(request: request, result: .failure(failure)))
                continue
            }

            let outcome = await analyzeOne(
                request: request,
                grant: grant,
                limits: limits,
                runGeneration: runGeneration,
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
                if failure.isRepeatableForSameFileVersion {
                    failureCache[key] = failure
                }
            }

            await onResult(outcome)
        }

        return .idle
    }

    // MARK: 单文件

    private func analyzeOne(
        request: ClassificationRequest,
        grant: DirectoryGrant,
        limits: ExtractionLimits,
        runGeneration: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> ClassificationOutcome {
        // 上一次推理（界面已放弃等待的）真正退出前不发起下一次：其余文件先等着，不叠加后台推理。
        while inFlight != nil {
            await waitForWorkerChange()
            if runGeneration != generation || isCancelled() {
                return ClassificationOutcome(request: request, result: .failure(.cancelled))
            }
        }

        currentRequestID = request.id
        // 截止时间从本文件开始算（不含等上一次推理退出的时间），提取与推理共用。
        let deadline = clock.now.addingTimeInterval(thresholds.inferenceTimeoutSeconds)
        let nowProvider = self.clock
        let probe = generationProbe
        // 外部取消、代次变化、到截止时间都并入协作式检查：PDF 逐页循环与模型适配器都能尽早停下。
        let shouldStop: @Sendable () -> Bool = {
            isCancelled() || probe.current != runGeneration || nowProvider.now >= deadline
        }

        // 提取：独立短访问，结束即释放。
        let content: ExtractedContent
        do {
            content = try extractSnippet(
                request: request,
                grant: grant,
                limits: limits,
                isCancelled: shouldStop
            )
        } catch let failure as ClassificationFailure {
            let reason = timeoutAware(failure, deadline: deadline, runGeneration: runGeneration, isCancelled: isCancelled)
            return ClassificationOutcome(request: request, result: .failure(reason))
        } catch {
            return ClassificationOutcome(request: request, result: .failure(.extractionFailed(.unreadable)))
        }

        // 正文命中私钥、凭证等强特征：读到内存的片段到此为止，不放进推理上下文。
        if SensitiveContentDetector.detect(fileName: request.displayName, content: content.text).isSensitive {
            return ClassificationOutcome(request: request, result: .failure(.sensitiveContent))
        }

        // 提取已用完等待预算：不再发起推理。
        if clock.now >= deadline {
            return ClassificationOutcome(request: request, result: .failure(.timedOut))
        }

        let arrival = await infer(
            fileName: request.displayName,
            snippet: content.text,
            deadline: deadline,
            shouldStop: shouldStop
        )

        switch arrival {
        case let .finished(.success(classification)):
            // 结果到了但已过截止时间：迟到结果不落库（模型不理会取消检查时也成立）。
            if clock.now >= deadline {
                return ClassificationOutcome(request: request, result: .failure(.timedOut))
            }
            return ClassificationOutcome(request: request, result: .success(classification))
        case let .finished(.failure(failure)):
            let reason = timeoutAware(failure, deadline: deadline, runGeneration: runGeneration, isCancelled: isCancelled)
            return ClassificationOutcome(request: request, result: .failure(reason))
        case .deadline:
            return ClassificationOutcome(request: request, result: .failure(.timedOut))
        case .abandoned:
            return ClassificationOutcome(request: request, result: .failure(.cancelled))
        }
    }

    /// 发起一次推理并等待：结果、截止时间、作废或任务取消，先到先用。
    ///
    /// 推理在独立任务里跑，等待方到点就能离开；推理任务真正结束才释放 worker 占用。
    private func infer(
        fileName: String,
        snippet: String,
        deadline: Date,
        shouldStop: @escaping @Sendable () -> Bool
    ) async -> InferenceArrival {
        let arrival = FirstArrival<InferenceArrival>()
        let token = UUID()
        let classifier = self.classifier

        let task = Task.detached {
            let result: Result<ModelClassification, ClassificationFailure>
            do {
                result = .success(try await classifier.classify(
                    fileName: fileName,
                    snippet: snippet,
                    isCancelled: shouldStop
                ))
            } catch let failure as ClassificationFailure {
                result = .failure(failure)
            } catch is CancellationError {
                result = .failure(.cancelled)
            } catch {
                result = .failure(.unknown)
            }
            arrival.offer(.finished(result))
            await self.inferenceDidExit(token)
        }
        inFlight = (token, task)
        currentWait = arrival

        let remaining = max(0, deadline.timeIntervalSince(clock.now))
        let timer = Task.detached {
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            arrival.offer(.deadline)
        }

        // 外层任务被取消（AppModel 作废分析）时同样立即放弃等待。
        let first = await withTaskCancellationHandler {
            await arrival.wait()
        } onCancel: {
            arrival.offer(.abandoned)
        }
        timer.cancel()
        if currentWait === arrival {
            currentWait = nil
        }
        if case .finished = first {
            return first
        }
        // 界面不再等：请求取消。推理真正退出前 worker 仍被占用。
        task.cancel()
        return first
    }

    private func inferenceDidExit(_ token: UUID) {
        if inFlight?.token == token {
            inFlight = nil
        }
        wakeWorkerWaiters()
    }

    private func waitForWorkerChange() async {
        await withCheckedContinuation { continuation in
            workerWaiters.append(continuation)
        }
    }

    private func wakeWorkerWaiters() {
        let waiters = workerWaiters
        workerWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// 协作式检查抛出的 `.cancelled` 若其实是到了截止时间（没有人取消、代次也没变），改报超时，
    /// 不让界面显示"分析已取消"。
    private func timeoutAware(
        _ failure: ClassificationFailure,
        deadline: Date,
        runGeneration: Int,
        isCancelled: () -> Bool
    ) -> ClassificationFailure {
        guard failure == .cancelled,
              clock.now >= deadline,
              runGeneration == generation,
              !isCancelled()
        else { return failure }
        return .timedOut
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
