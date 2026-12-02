import Foundation
import Testing
@testable import TidyMac

/// FM12：设置与状态文案的接线验证。
///
/// 实际窗口点击已人工确认（截图与可访问性树），这里覆盖"状态如何映射到界面文案"，
/// 因为这部分在模型不可用的当前环境下仍可完整验证。
@MainActor
@Suite("M4 设置与状态文案")
struct ContentAnalysisUIRoutingTests {

    /// 关闭自动整理：本套件测的是分析状态映射，不希望文件被移走改变前提。
    private static func autoSortOff() -> AppSettings {
        var settings = AppSettings.default
        settings.autoSortEnabled = false
        return settings
    }

    private func makeModel(
        availability: SystemModelAvailability,
        settings: AppSettings = .default
    ) -> (AppModel, TestDirectory) {
        let directory = try! TestDirectory(name: "ui-\(UUID().uuidString)")
        let classifier = FakeClassifier()
        classifier.setAvailability(availability)
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: classifier,
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings)
        )
        return (model, directory)
    }

    @Test("开关关闭时状态为 disabled，文案说明使用规则判断")
    func disabledStateText() async {
        let (model, directory) = makeModel(availability: .available)
        defer { directory.cleanup() }

        #expect(model.classifierStatus == .disabled)
        #expect(!model.settings.contentAnalysisEnabled)
        // 默认零分析状态。
        #expect(model.analysisState == .idle)
    }

    @Test("开启后模型不可用：状态显示具体原因，不是泛化错误")
    func unavailableReasonIsSpecific() async {
        let (model, directory) = makeModel(availability: .modelNotReady)
        defer { directory.cleanup() }

        await model.setContentAnalysisEnabled(true)
        // 等状态落定。
        try? await Task.sleep(for: .milliseconds(250))

        guard case let .unavailable(reason) = model.classifierStatus else {
            Issue.record("应为 unavailable，实际 \(model.classifierStatus)")
            return
        }
        #expect(reason.contains("尚未就绪"))

        // 开关意图被保留：用户打开过，设置里应记住这个选择。
        #expect(model.settings.contentAnalysisEnabled)
    }

    @Test("appleIntelligenceNotEnabled 的文案指向系统设置，不替用户修改")
    func appleIntelligenceReason() async {
        let (model, directory) = makeModel(availability: .appleIntelligenceNotEnabled)
        defer { directory.cleanup() }

        await model.setContentAnalysisEnabled(true)
        try? await Task.sleep(for: .milliseconds(250))

        guard case let .unavailable(reason) = model.classifierStatus else {
            Issue.record("应为 unavailable")
            return
        }
        #expect(reason.contains("系统设置"))
    }

    @Test("deviceNotEligible 时说明仍可手动整理")
    func deviceNotEligibleReason() async {
        let (model, directory) = makeModel(availability: .deviceNotEligible)
        defer { directory.cleanup() }

        await model.setContentAnalysisEnabled(true)
        try? await Task.sleep(for: .milliseconds(250))

        guard case let .unavailable(reason) = model.classifierStatus else {
            Issue.record("应为 unavailable")
            return
        }
        #expect(reason.contains("手动整理"))
    }

    @Test("重新检查会再次询问模型可用性")
    func recheckRefreshesAvailability() async {
        let directory = try! TestDirectory(name: "recheck-\(UUID().uuidString)")
        defer { directory.cleanup() }

        let classifier = FakeClassifier()
        classifier.setAvailability(.modelNotReady)
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: classifier,
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff())
        )

        await model.setContentAnalysisEnabled(true)
        try? await Task.sleep(for: .milliseconds(200))
        if case .unavailable = model.classifierStatus {} else {
            Issue.record("初始应为 unavailable")
        }

        // 系统就绪后，用户点"重新检查"。
        classifier.setAvailability(.available)
        await model.refreshClassifierAvailability()

        #expect(model.classifierStatus == .available)
    }

    @Test("模型不可用不使归档、预览、记录入口失效")
    func basicsStayUsableWhenModelUnavailable() async throws {
        let directory = try TestDirectory(name: "usable-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("photo.png", daysAgo: 20)

        let classifier = FakeClassifier()
        classifier.setAvailability(.modelNotReady)
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: classifier,
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff())
        )

        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 8)

        await model.setContentAnalysisEnabled(true)
        try await Task.sleep(for: .milliseconds(200))

        // 规则建议仍可用，归档仍可执行。
        let item = try #require(model.reviewItems.first)
        let plan = try model.makePlan(action: .archive, selectedIDs: [item.id])
        let outcome = await model.execute(plan)
        #expect(outcome?.plan.succeededCount == 1)
        #expect(model.records.count == 1)
        #expect(model.restoreCandidates.count == 1)
    }

    /// 支持不可取消延迟与可用性延迟的测试分类器，用于精确复现旧批次与新批次交错。
    private final class StubBatchClassifier: DocumentClassifying, @unchecked Sendable {
        private let lock = NSLock()
        var nextAvailabilityDelay: TimeInterval = 0
        var delayPerCall: TimeInterval = 0.25

        func availability() async -> SystemModelAvailability {
            let delay = lock.withLock {
                let current = nextAvailabilityDelay
                nextAvailabilityDelay = 0
                return current
            }
            if delay > 0 {
                await uncancellableSleep(delay)
            }
            return .available
        }

        func classify(
            fileName: String,
            snippet: String,
            isCancelled: @Sendable () -> Bool
        ) async throws -> ModelClassification {
            let delay = lock.withLock { delayPerCall }
            if delay > 0 {
                await uncancellableSleep(delay)
            }
            return ModelClassification(category: .receipts)
        }
    }

    @Test("扫描期间开启分析启动的旧批次 T1 被扫描结束的新批次 T2 取代后，不会用 .cancelling 覆盖 T2")
    func supersededBatchDoesNotOverwriteLiveBatchState() async throws {
        let directory = try TestDirectory(name: "supersede-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("first.pdf", daysAgo: 20)

        let classifier = StubBatchClassifier()
        classifier.delayPerCall = 0.35

        var thresholds = AppThresholds.default
        thresholds.stabilityObservationInterval = .milliseconds(200)

        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: thresholds,
            classifier: classifier,
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )

        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 8)
        #expect(model.reviewItems.count == 1)

        // 新增两个文件（其中一个修改时间就是现在，让第二轮扫描持续约 200ms）。
        try directory.writeFile("second.pdf", daysAgo: 0)
        try directory.writeFile("third.pdf", daysAgo: 20)

        model.startScan()
        try await Task.sleep(for: .milliseconds(30))
        #expect(model.isScanning)

        // 扫描进行中开启本机 AI 分析：启动基于旧列表（1 个文件）的批次 T1。
        await model.setContentAnalysisEnabled(true)
        try await Task.sleep(for: .milliseconds(40))

        // 后续 T2 的单次推理调快一些，但仍保证扫描结束瞬间 T1 的 inFlight 尚未退出。
        classifier.delayPerCall = 0.15

        // 等扫描结束，触发基于新列表（3 个文件）的批次 T2。
        // 协调器里 T2 的 analyze() 会立刻调用 invalidate() 唤醒 T1，使 T1 返回 .cancelling(done: 0, total: 1)。
        await model.waitUntilIdle(timeout: 8)
        try await Task.sleep(for: .milliseconds(60))

        // 此时 T1 已返回，T2 仍在等旧 worker 退出并处理 3 个文件；状态必须是 T2 的 running(total: 3)。
        if case let .running(_, total) = model.analysisState {
            #expect(total == 3)
        } else {
            Issue.record("T2 运行期间不应被旧批次写成 cancelling，实际为 \(model.analysisState)")
        }

        // 等 T2 跑完，最终回到 idle 且 3 个文件都拿到模型建议。
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, model.analysisState != .idle {
            if case let .cancelling(_, total) = model.analysisState {
                Issue.record("旧批次不应把状态改写成 cancelling（total=\(total)）")
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }

        #expect(model.analysisState == .idle)
        #expect(model.reviewItems.count == 3)
        #expect(model.reviewItems.allSatisfy { $0.suggestion.source == .model })
    }

    @Test("取消 T1 后 3 秒内启动 T2：兜底定时器不会取消或置空正在运行的 T2")
    func cancelFallbackDoesNotCancelOrIdleSubsequentBatch() async throws {
        let directory = try TestDirectory(name: "cancel-fallback-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 20)

        let classifier = StubBatchClassifier()
        classifier.delayPerCall = 0.3

        var thresholds = AppThresholds.default
        thresholds.stabilityObservationInterval = .milliseconds(200)

        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: thresholds,
            classifier: classifier,
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )

        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 8)
        #expect(model.reviewItems.count == 1)

        // 新增文件并启动第二轮扫描（持续约 200ms）。
        try directory.writeFile("b.pdf", daysAgo: 0)
        model.startScan()
        try await Task.sleep(for: .milliseconds(30))
        #expect(model.isScanning)

        // 扫描期间开启分析启动 T1，随后立刻点取消，触发 T1 的 3 秒兜底定时器。
        await model.setContentAnalysisEnabled(true)
        try await Task.sleep(for: .milliseconds(40))
        model.cancelAnalysis()
        if case .cancelling = model.analysisState {} else {
            Issue.record("取消后应处于 cancelling，实际为 \(model.analysisState)")
        }

        // 让扫描结束时自动触发的 T2 跨过 T1 的 3 秒兜底时刻。
        classifier.delayPerCall = 3.2
        await model.waitUntilIdle(timeout: 8)
        // 等 T1 在途的 0.3s 推理退出、T2 进入第一个文件的 3.2s 推理后，把后续延迟调短。
        try await Task.sleep(for: .milliseconds(350))
        classifier.delayPerCall = 0.05

        if case let .running(_, total) = model.analysisState {
            #expect(total == 2)
        } else {
            Issue.record("T2 启动后应处于 running(total: 2)，实际为 \(model.analysisState)")
        }

        // 等到 T1 取消后的 3.15 秒（3 秒兜底定时器已触发），此时 T2 仍在进行，不能被置为 idle 或取消。
        try await Task.sleep(for: .milliseconds(2_700))
        if case let .running(_, total) = model.analysisState {
            #expect(total == 2)
        } else {
            Issue.record("T1 的 3 秒兜底不应把 T2 置为 idle 或 cancelling，实际为 \(model.analysisState)")
        }

        // 等 T2 正常结束，两个文件都应完成模型分析。
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, model.analysisState != .idle {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(model.analysisState == .idle)
        #expect(model.reviewItems.count == 2)
        #expect(model.reviewItems.allSatisfy { $0.suggestion.source == .model })
    }

    @Test("T1 还在等可用性检查时 T2 已启动：T1 返回后不会反过来取代 T2")
    func slowAvailabilityInStaleBatchDoesNotSupersedeNewerBatch() async throws {
        let directory = try TestDirectory(name: "avail-order-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("old.pdf", daysAgo: 20)

        let classifier = StubBatchClassifier()
        classifier.delayPerCall = 0.05
        var settings = Self.autoSortOff()
        settings.contentAnalysisEnabled = true

        var thresholds = AppThresholds.default
        thresholds.stabilityObservationInterval = .milliseconds(150)

        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: thresholds,
            classifier: classifier,
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )

        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 8)

        let initialDeadline = Date().addingTimeInterval(5)
        while Date() < initialDeadline, model.analysisState != .idle {
            try await Task.sleep(for: .milliseconds(20))
        }

        // 新增文件并启动第二轮扫描（持续约 150ms）。
        try directory.writeFile("new.pdf", daysAgo: 0)
        model.startScan()
        try await Task.sleep(for: .milliseconds(20))
        #expect(model.isScanning)

        // 让 T1 的 availability() 卡 350ms（晚于扫描结束启动的 T2），T2 的单次推理持续 200ms。
        classifier.nextAvailabilityDelay = 0.35
        classifier.delayPerCall = 0.2
        await model.addPreferenceRule(condition: .fileExtension("xyz"), categoryID: ArchiveCategories.work.id)

        // 等扫描结束启动 T2，再等到 T1 的 350ms availability 返回以及 T2 全部完成。
        await model.waitUntilIdle(timeout: 8)
        try await Task.sleep(for: .milliseconds(260))

        // 此时 T1 的 availability() 刚刚返回，不应反过来作废正在运行的 T2。
        if case .cancelling = model.analysisState {
            Issue.record("迟到的 T1 不应把正在运行的 T2 变成 cancelling")
        }

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, model.analysisState != .idle {
            if case .cancelling = model.analysisState {
                Issue.record("迟到的 T1 不应反过来作废 T2 并留下 cancelling 状态")
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }

        #expect(model.analysisState == .idle)
        #expect(model.reviewItems.count == 2)
        #expect(model.reviewItems.allSatisfy { $0.suggestion.source == .model })
    }
}
