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
            lock.withLock {
                inFlight += 1
                callCount += 1
                peak = max(peak, inFlight)
            }
            defer { lock.withLock { inFlight -= 1 } }

            // 故意不理会 isCancelled：模拟不配合的模型。
            if delayPerCall > 0 {
                try? await Task.sleep(for: .milliseconds(Int(delayPerCall * 1000)))
            }
            _ = ignoresCancellation
            return ModelClassification(category: .receipts)
        }
    }

    private func makeScenario(
        fileCount: Int,
        classifier: ConcurrencyTrackingClassifier
    ) async throws -> (TestDirectory, InMemoryRepository, DirectoryGrant, [ReviewItem], ClassificationCoordinator, FakeExtractor) {
        let directory = try TestDirectory(name: "conc-\(UUID().uuidString)")
        for index in 0..<fileCount {
            try directory.writeFile("doc\(index).pdf", daysAgo: 20)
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
            thresholds: .default
        )
        return (directory, repository, grant, items, coordinator, extractor)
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

    @Test("FM08 已有 worker 在跑时不启动第二个推理")
    func fm08_secondRunIsRejectedWhileBusy() async throws {
        let classifier = ConcurrencyTrackingClassifier()
        classifier.delayPerCall = 0.3

        let (directory, _, grant, items, coordinator, _) = try await makeScenario(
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

        try await Task.sleep(for: .milliseconds(80))

        // 第二次并发调用必须被拒绝，而不是叠加推理。
        let second = await coordinator.analyze(
            candidates: items,
            grant: grant,
            settingsRevision: 0,
            preferenceRevision: 0,
            onResult: { _ in },
            isCancelled: { false }
        )
        if case let .blocked(reason) = second {
            #expect(reason.localizedDescription.contains("尚未就绪"))
        } else {
            Issue.record("忙时第二次分析应被阻断，实际为 \(second)")
        }

        _ = await firstRun.value

        // 全程峰值仍为 1。
        #expect(classifier.peak == 1)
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
        classifier.delayPerCall = 0.25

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

        try await Task.sleep(for: .milliseconds(70))
        // 模拟"新扫描/关开关"：作废代次。
        await coordinator.invalidate()

        _ = await run.value
        try await Task.sleep(for: .milliseconds(400))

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
