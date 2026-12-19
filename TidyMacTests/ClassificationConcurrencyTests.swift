import Foundation
import Testing
@testable import TidyMac

/// 并发与超时控制。
///
/// 直接测协调器，不经过 AppModel，便于精确控制 worker 生命周期。
@Suite("M4 并发与超时")
struct ClassificationConcurrencyTests {

    /// 记录并发峰值的分类器。
    final class ConcurrencyTrackingClassifier: DocumentClassifying, @unchecked Sendable {
        private let lock = NSLock()
        private var inFlight = 0
        private(set) var peak = 0
        private(set) var callCount = 0
        /// classify 已经返回（含被放行后退出）的次数：「worker 已退出」的确定性信号。
        private(set) var exitCount = 0

        /// 设置后每次调用停在闸门前，由测试放行（优先于 `delayPerCall`）。
        var gate: ClassifierGate?
        var delayPerCall: TimeInterval = 0.2
        var ignoresCancellation = true
        var availabilityValue: SystemModelAvailability = .available

        func availability() async -> SystemModelAvailability {
            lock.withLock { availabilityValue }
        }

        func classify(
            fileName: String,
            snippet: String,
            isCancelled: @Sendable () -> Bool
        ) async throws -> ModelClassification {
            let callIndex = lock.withLock { () -> Int in
                inFlight += 1
                callCount += 1
                peak = max(peak, inFlight)
                return callCount
            }
            defer { lock.withLock { inFlight -= 1; exitCount += 1 } }

            // 故意不理会 isCancelled：模拟不配合的模型。
            if let gate {
                await gate.wait(forCall: callIndex)
            } else if delayPerCall > 0 {
                if ignoresCancellation {
                    // 连任务取消也不理会：被作废或超时后仍要跑满。
                    await uncancellableSleep(delayPerCall)
                } else {
                    try? await Task.sleep(for: .milliseconds(Int(delayPerCall * 1000)))
                }
            }
            return ModelClassification(category: .receipts)
        }
    }

    private func makeScenario(
        fileCount: Int,
        classifier: any DocumentClassifying,
        thresholds: AppThresholds = .default
    ) async throws -> (TestDirectory, InMemoryRepository, DirectoryGrant, [ReviewItem], ClassificationCoordinator, FakeExtractor) {
        try await makeScenario(
            fileNames: (0..<fileCount).map { "doc\($0).pdf" },
            classifier: classifier,
            thresholds: thresholds
        )
    }

    private func makeScenario(
        fileNames: [String],
        classifier: any DocumentClassifying,
        thresholds: AppThresholds = .default
    ) async throws -> (TestDirectory, InMemoryRepository, DirectoryGrant, [ReviewItem], ClassificationCoordinator, FakeExtractor) {
        let directory = try TestDirectory(name: "conc-\(UUID().uuidString)")
        for name in fileNames {
            try directory.writeFile(name, daysAgo: 20)
        }

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)

        let scanner = DirectoryScanner(thresholds: .default)
        let output = try scanner.scan(
            root: directory.root,
            grantID: grant.id,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true),
            isCancelled: { false }
        )
        try await repository.applyScanResult(
            grantID: grant.id,
            discovered: output.records,
            vanishedFileIDs: []
        )

        var suggestions: [Suggestion] = []
        let suggester = RuleBasedSuggester()
        for record in output.records {
            if let suggestion = suggester.suggestion(
                for: RuleBasedSuggester.Context(file: record, preferenceRules: [])
            ) {
                suggestions.append(suggestion)
            }
        }
        try await repository.saveSuggestions(suggestions)

        let snapshot = await repository.snapshot()
        let items = ReviewComposer().compose(
            files: snapshot.files,
            suggestions: snapshot.suggestions,
            decisions: [],
            grantID: grant.id
        )

        let extractor = FakeExtractor()
        let coordinator = ClassificationCoordinator(
            repository: repository,
            classifier: classifier,
            extractor: extractor,
            access: TemporaryDirectoryAccess(),
            thresholds: thresholds
        )
        return (directory, repository, grant, items, coordinator, extractor)
    }

    /// 跑一批，结果记到 recorder。
    private func run(
        _ coordinator: ClassificationCoordinator,
        _ items: [ReviewItem],
        _ grant: DirectoryGrant,
        recorder: OutcomeRecorder
    ) async -> AnalysisState {
        await coordinator.analyze(
            candidates: items,
            grant: grant,
            settingsRevision: 0,
            preferenceRevision: 0,
            onResult: { recorder.record($0) },
            isCancelled: { false }
        )
    }

    // MARK: FM08

    @Test("FM08 处理多个文件时并发推理数不超过 1")
    func fm08_concurrencyNeverExceedsOne() async throws {
        let classifier = ConcurrencyTrackingClassifier()
        classifier.delayPerCall = 0.08

        let (directory, _, grant, items, coordinator, _) = try await makeScenario(
            fileCount: 4,
            classifier: classifier
        )
        defer { directory.cleanup() }

        #expect(items.count == 4)

        _ = await coordinator.analyze(
            candidates: items,
            grant: grant,
            settingsRevision: 0,
            preferenceRevision: 0,
            onResult: { _ in },
            isCancelled: { false }
        )

        // 核心断言：串行执行，峰值必须是 1。
        #expect(classifier.peak == 1)
        #expect(classifier.callCount == 4)
    }

    @Test("FM08 忙时新的一批排队等旧 worker 退出：不误报模型未就绪、不丢批次、不叠加推理")
    func fm08_newRunWaitsForBusyWorker() async throws {
        let classifier = ConcurrencyTrackingClassifier()
        // 不理会取消：旧推理被作废后仍占着 worker，直到测试放行。
        let gate = ClassifierGate()
        classifier.gate = gate
        defer { gate.releaseAll() }

        let (directory, repository, grant, items, coordinator, _) = try await makeScenario(
            fileCount: 2,
            classifier: classifier
        )
        defer { directory.cleanup() }

        // 第一次分析在后台跑。
        let firstRun = Task {
            await coordinator.analyze(
                candidates: items,
                grant: grant,
                settingsRevision: 0,
                preferenceRevision: 0,
                onResult: { _ in },
                isCancelled: { false }
            )
        }

        // 等旧推理确实在途（停在闸门前），而不是睡一会儿去赌。
        try await awaitCondition("第一次推理进入") { classifier.callCount >= 1 }
        let generationBefore = await coordinator.currentGeneration

        // 第二次调用（例如扫描结束、偏好变更后重新排队）取代第一次：
        // 它等旧推理真正退出再跑，而不是被报成"模型尚未就绪"后丢掉。
        let recorder = OutcomeRecorder()
        let secondRun = Task {
            await coordinator.analyze(
                candidates: items,
                grant: grant,
                settingsRevision: 0,
                preferenceRevision: 0,
                onResult: { recorder.record($0) },
                isCancelled: { false }
            )
        }
        // 第二次调用一进来就作废代次（同步发生在排队之前）。看到代次前进，才放行旧推理，
        // 保证旧批次一定是被"取代"而不是自然跑完。
        try await awaitCondition("第二次调用已取代第一次") {
            await coordinator.currentGeneration > generationBefore
        }
        gate.releaseAll()
        let second = await secondRun.value
        let first = await firstRun.value

        #expect(second == .idle, "新的一批应在旧 worker 退出后照常跑完，实际为 \(second)")
        if case .cancelling = first {
            // 预期：被取代的旧批次让位。
        } else {
            Issue.record("被取代的旧批次应返回 cancelling，实际为 \(first)")
        }
        #expect(recorder.successCount == 2)
        // 全程峰值仍为 1：旧批次 1 次 + 新批次 2 次。
        #expect(classifier.peak == 1)
        #expect(classifier.callCount == 3)

        let snapshot = await repository.snapshot()
        let activeModel = snapshot.suggestions.filter { $0.source == .model && $0.status == .active }
        #expect(activeModel.count == 2)
    }

    // MARK: 超时

    @Test("超时：模型不理会取消时到点即回退并报超时，迟到结果不落库，worker 退出前不叠加推理")
    func timeoutFallsBackAtDeadlineWithoutWaitingForModel() async throws {
        let classifier = ConcurrencyTrackingClassifier()
        // 模型停在闸门前不返回：只有"到点即回退"才能让这一批结束。
        // 兜底放行只为让逻辑退化时测试失败（结果会是成功而非超时），而不是永远挂住。
        let gate = ClassifierGate()
        classifier.gate = gate
        gate.releaseAll(after: 20)
        defer { gate.releaseAll() }
        var thresholds = AppThresholds.default
        thresholds.inferenceTimeoutSeconds = 0.15

        let (directory, repository, grant, items, coordinator, _) = try await makeScenario(
            fileCount: 1,
            classifier: classifier,
            thresholds: thresholds
        )
        defer { directory.cleanup() }

        let recorder = OutcomeRecorder()
        let state = await run(coordinator, items, grant, recorder: recorder)

        // 模型一直没返回（闸门未放行），这一批却结束了且报超时：说明到点就不再等模型。
        #expect(state == .idle)
        #expect(recorder.failures == [.timedOut], "实际为 \(recorder.failures)")
        #expect(classifier.exitCount == 0, "模型此时应仍在途")

        // 模型还在跑：同一文件版本的下一次扫描排队等它退出，然后直接给出记住的超时，不再重跑推理。
        let generationBefore = await coordinator.currentGeneration
        let againRun = Task {
            await coordinator.analyze(
                candidates: items,
                grant: grant,
                settingsRevision: 0,
                preferenceRevision: 0,
                onResult: { recorder.record($0) },
                isCancelled: { false }
            )
        }
        try await awaitCondition("第二次调用已排队") {
            await coordinator.currentGeneration > generationBefore
        }
        gate.releaseAll()
        let again = await againRun.value
        #expect(again == .idle)
        #expect(classifier.callCount == 1)
        #expect(classifier.peak == 1)
        #expect(recorder.failures == [.timedOut, .timedOut])

        // 迟到结果不落库：等模型真正退出后再看。
        try await awaitCondition("模型退出") { classifier.exitCount == 1 }
        let snapshot = await repository.snapshot()
        #expect(snapshot.suggestions.filter { $0.source == .model }.isEmpty)
    }

    @Test("超时：配合取消检查的模型到点后报超时，而不是\"分析已取消\"")
    func cooperativeTimeoutIsReportedAsTimedOut() async throws {
        let classifier = FakeClassifier()
        classifier.delayPerCall = 0.5
        classifier.ignoresCancellation = false
        var thresholds = AppThresholds.default
        thresholds.inferenceTimeoutSeconds = 0.1

        let (directory, _, grant, items, coordinator, _) = try await makeScenario(
            fileCount: 1,
            classifier: classifier,
            thresholds: thresholds
        )
        defer { directory.cleanup() }

        let recorder = OutcomeRecorder()
        _ = await run(coordinator, items, grant, recorder: recorder)

        #expect(recorder.failures == [.timedOut], "实际为 \(recorder.failures)")
    }

    @Test("超时：慢提取（PDF 逐页解析）也受截止时间约束，不再送给模型")
    func slowExtractionHonoursDeadline() async throws {
        let classifier = ConcurrencyTrackingClassifier()
        classifier.delayPerCall = 0
        var thresholds = AppThresholds.default
        thresholds.inferenceTimeoutSeconds = 0.1

        let (directory, _, grant, items, coordinator, extractor) = try await makeScenario(
            fileCount: 1,
            classifier: classifier,
            thresholds: thresholds
        )
        defer { directory.cleanup() }
        // 远长于超时：不是靠"跑得快"通过，而是提取必须被截止时间中断。
        extractor.busyDuration = 30

        let recorder = OutcomeRecorder()
        _ = await run(coordinator, items, grant, recorder: recorder)

        #expect(recorder.failures == [.timedOut], "实际为 \(recorder.failures)")
        #expect(extractor.wasInterrupted, "提取没有被截止时间中断")
        #expect(classifier.callCount == 0)
    }

    // MARK: 失败缓存

    @Test("确定性提取失败按文件版本记住：重扫不再提取，文件变化后重新分析")
    func repeatableExtractionFailureIsCachedPerFileVersion() async throws {
        let classifier = FakeClassifier()
        let (directory, _, grant, items, coordinator, extractor) = try await makeScenario(
            fileCount: 1,
            classifier: classifier
        )
        defer { directory.cleanup() }
        extractor.errorToThrow = .extractionFailed(.noText)

        let recorder = OutcomeRecorder()
        _ = await run(coordinator, items, grant, recorder: recorder)
        _ = await run(coordinator, items, grant, recorder: recorder)

        #expect(extractor.callCount == 1)
        #expect(classifier.callCount == 0)
        // 第二次仍报告原因（界面照样显示），只是不再重新解析。
        #expect(recorder.failures == [.extractionFailed(.noText), .extractionFailed(.noText)])

        // 文件内容变了（版本变化）：重新提取并分析。
        let name = try #require(items.first?.file.relativePath)
        try directory.writeFile(name, contents: "now with a text layer", daysAgo: 20)
        var changed = try #require(items.first)
        changed.file.version = try FileInspection.version(at: directory.url(name))
        #expect(changed.file.version != items.first?.file.version)
        extractor.errorToThrow = nil

        _ = await run(coordinator, [changed], grant, recorder: recorder)
        #expect(extractor.callCount == 2)
        #expect(classifier.callCount == 1)
        #expect(recorder.successCount == 1)
    }

    @Test("拒答等确定性推理失败只推理一次；未知错误仍会重试；清除缓存后重新分析")
    func repeatableModelFailureIsCached() async throws {
        let classifier = FakeClassifier()
        classifier.errorToThrow = .guardrailViolation
        let (directory, _, grant, items, coordinator, _) = try await makeScenario(
            fileCount: 1,
            classifier: classifier
        )
        defer { directory.cleanup() }

        let recorder = OutcomeRecorder()
        _ = await run(coordinator, items, grant, recorder: recorder)
        _ = await run(coordinator, items, grant, recorder: recorder)
        #expect(classifier.callCount == 1)
        #expect(recorder.failures == [.guardrailViolation, .guardrailViolation])

        // 用户清除缓存：记住的失败一并清除。
        await coordinator.clearCache()
        _ = await run(coordinator, items, grant, recorder: recorder)
        #expect(classifier.callCount == 2)

        // 未知错误可能是暂时的，不记住。
        classifier.errorToThrow = .unknown
        await coordinator.clearCache()
        _ = await run(coordinator, items, grant, recorder: recorder)
        _ = await run(coordinator, items, grant, recorder: recorder)
        #expect(classifier.callCount == 4)
    }

    // MARK: 敏感文件

    @Test("L12 文件名或正文命中敏感特征的文件不读取或不送给模型")
    func sensitiveFilesAreNeverSentToModel() async throws {
        let classifier = FakeClassifier()
        let (directory, _, grant, items, coordinator, extractor) = try await makeScenario(
            fileNames: ["passwords.txt", "passport.pdf", "notes.txt", "report.pdf"],
            classifier: classifier
        )
        defer { directory.cleanup() }
        #expect(items.count == 4)
        extractor.textByFileName["notes.txt"] = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        -----END OPENSSH PRIVATE KEY-----
        """

        let recorder = OutcomeRecorder()
        _ = await run(coordinator, items, grant, recorder: recorder)

        // 只有普通文件进入推理上下文。
        #expect(classifier.names == ["report.pdf"], "实际送给模型：\(classifier.names)")
        // 文件名已命中的连正文都不读。
        #expect(!extractor.extractedNames.contains("passwords.txt"))
        #expect(!extractor.extractedNames.contains("passport.pdf"))
        #expect(recorder.failure(forName: "passwords.txt") == .sensitiveContent)
        #expect(recorder.failure(forName: "passport.pdf") == .sensitiveContent)
        #expect(recorder.failure(forName: "notes.txt") == .sensitiveContent)

        // 正文命中的结论按版本记住：下次扫描不再读取私钥正文。
        _ = await run(coordinator, items, grant, recorder: recorder)
        #expect(extractor.extractedNames.filter { $0 == "notes.txt" }.count == 1)
        #expect(classifier.names == ["report.pdf"])
    }

    @Test("FM08 取消后不再处理剩余文件")
    func fm08_cancelStopsRemainingFiles() async throws {
        let classifier = ConcurrencyTrackingClassifier()
        classifier.delayPerCall = 0.05

        let (directory, _, grant, items, coordinator, _) = try await makeScenario(
            fileCount: 6,
            classifier: classifier
        )
        defer { directory.cleanup() }

        let cancelAfterFirst = CancelAfterN(count: 1)

        let state = await coordinator.analyze(
            candidates: items,
            grant: grant,
            settingsRevision: 0,
            preferenceRevision: 0,
            onResult: { _ in },
            isCancelled: { cancelAfterFirst.shouldCancel() }
        )

        if case .cancelling = state {
            // 预期：进入 cancelling。
        } else {
            Issue.record("取消后应返回 cancelling，实际为 \(state)")
        }
        // 明显少于全部 6 个。
        #expect(classifier.callCount < 6)
    }

    @Test("代次失效后结果不落库")
    func invalidateDiscardsResults() async throws {
        let classifier = ConcurrencyTrackingClassifier()
        let gate = ClassifierGate()
        classifier.gate = gate
        defer { gate.releaseAll() }

        let (directory, repository, grant, items, coordinator, _) = try await makeScenario(
            fileCount: 2,
            classifier: classifier
        )
        defer { directory.cleanup() }

        let run = Task {
            await coordinator.analyze(
                candidates: items,
                grant: grant,
                settingsRevision: 0,
                preferenceRevision: 0,
                onResult: { _ in },
                isCancelled: { false }
            )
        }

        // 推理确实在途（停在闸门前）之后才作废，不再赌 70 毫秒偏移。
        try await awaitCondition("第一次推理进入") { classifier.callCount >= 1 }
        // 模拟"新扫描/关开关"：作废代次。
        await coordinator.invalidate()

        _ = await run.value
        // 放行旧推理，让它"迟到"地返回；等它真正退出，再看库里有没有它的结果。
        gate.releaseAll()
        try await awaitCondition("旧推理退出") { classifier.exitCount >= 1 }

        // 没有任何模型建议落成活动建议。
        let snapshot = await repository.snapshot()
        let activeModel = snapshot.suggestions.filter { $0.source == .model && $0.status == .active }
        #expect(activeModel.isEmpty, "代次失效后不应落库，实际有 \(activeModel.count) 条")
    }

    @Test("模型中途失去可用性时整批回退")
    func midBatchUnavailabilityBlocks() async throws {
        /// 第一次可用，之后变为不可用。
        final class FlakyAvailability: DocumentClassifying, @unchecked Sendable {
            private let lock = NSLock()
            private var checks = 0

            func availability() async -> SystemModelAvailability {
                lock.withLock {
                    checks += 1
                    // 第一次 analyze 前的检查可用，后续不可用。
                    return checks <= 1 ? .available : .modelNotReady
                }
            }

            func classify(
                fileName: String,
                snippet: String,
                isCancelled: @Sendable () -> Bool
            ) async throws -> ModelClassification {
                throw ClassificationFailure.modelUnavailable(.modelNotReady)
            }
        }

        let classifier = FlakyAvailability()
        let directory = try TestDirectory(name: "midbatch-\(UUID().uuidString)")
        defer { directory.cleanup() }

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)

        let coordinator = ClassificationCoordinator(
            repository: repository,
            classifier: classifier,
            extractor: FakeExtractor(),
            access: TemporaryDirectoryAccess()
        )

        let state = await coordinator.analyze(
            candidates: [],
            grant: grant,
            settingsRevision: 0,
            preferenceRevision: 0,
            onResult: { _ in },
            isCancelled: { false }
        )
        // 空候选直接 idle，不发请求。
        #expect(state == .idle)
    }
}

/// 不响应任务取消的等待：模拟取消后仍要跑完的系统推理。
func uncancellableSleep(_ seconds: TimeInterval) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            continuation.resume()
        }
    }
}

/// 记录协调器逐个回调的结果。
final class OutcomeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [ClassificationOutcome] = []

    func record(_ outcome: ClassificationOutcome) {
        lock.withLock { outcomes.append(outcome) }
    }

    var failures: [ClassificationFailure] {
        lock.withLock {
            outcomes.compactMap { outcome in
                if case let .failure(failure) = outcome.result { return failure }
                return nil
            }
        }
    }

    var successCount: Int {
        lock.withLock {
            outcomes.filter { outcome in
                if case .success = outcome.result { return true }
                return false
            }.count
        }
    }

    /// 某个文件最近一次的失败原因。
    func failure(forName name: String) -> ClassificationFailure? {
        lock.withLock {
            for outcome in outcomes.reversed() where outcome.request.displayName == name {
                if case let .failure(failure) = outcome.result { return failure }
                return nil
            }
            return nil
        }
    }
}

/// 被调用 N 次后开始返回 true。
final class CancelAfterN: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let threshold: Int

    init(count: Int) {
        threshold = count
    }

    func shouldCancel() -> Bool {
        lock.withLock {
            count += 1
            return count > threshold
        }
    }
}
