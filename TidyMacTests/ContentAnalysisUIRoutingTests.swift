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
        await requireIdle(model, timeout: 8)

        await model.setContentAnalysisEnabled(true)

        // 规则建议仍可用，归档仍可执行。
        let item = try #require(model.reviewItems.first)
        let plan = try model.makePlan(action: .archive, selectedIDs: [item.id])
        let outcome = await model.execute(plan)
        #expect(outcome?.plan.succeededCount == 1)
        #expect(model.records.count == 1)
        #expect(model.restoreCandidates.count == 1)
    }

    /// 一次性同步门闩：支持安全多次调用 `release()`，用于确定性地把扫描停在运行中。
    private final class OneShotBarrier: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var released = false

        func wait(timeout: TimeInterval = 10) {
            let alreadyReleased = lock.withLock { released }
            guard !alreadyReleased else { return }
            _ = semaphore.wait(timeout: .now() + timeout)
        }

        func release() {
            let shouldSignal = lock.withLock { () -> Bool in
                guard !released else { return false }
                released = true
                return true
            }
            if shouldSignal { semaphore.signal() }
        }
    }

    /// 用显式闸门控制的测试分类器，精确复现旧批次与新批次交错，不依赖真实睡眠时间窗口。
    private final class StubBatchClassifier: DocumentClassifying, @unchecked Sendable {
        private let lock = NSLock()
        private var classifyCalls = 0
        private var classifyGate: ClassifierGate?
        private var nextAvailabilityGate: (gate: ClassifierGate, entered: StopFlag, exited: StopFlag)?

        var callCount: Int { lock.withLock { classifyCalls } }

        func setClassifyGate(_ gate: ClassifierGate?) {
            lock.withLock { classifyGate = gate }
        }

        func armNextAvailabilityGate(gate: ClassifierGate, entered: StopFlag, exited: StopFlag) {
            lock.withLock { nextAvailabilityGate = (gate, entered, exited) }
        }

        func availability() async -> SystemModelAvailability {
            let armed = lock.withLock { () -> (gate: ClassifierGate, entered: StopFlag, exited: StopFlag)? in
                let value = nextAvailabilityGate
                nextAvailabilityGate = nil
                return value
            }
            if let armed {
                armed.entered.set()
                await armed.gate.wait(forCall: 1)
                armed.exited.set()
            }
            return .available
        }

        func classify(
            fileName: String,
            snippet: String,
            isCancelled: @Sendable () -> Bool
        ) async throws -> ModelClassification {
            let (callIndex, gate) = lock.withLock { () -> (Int, ClassifierGate?) in
                classifyCalls += 1
                return (classifyCalls, classifyGate)
            }
            if let gate {
                await gate.wait(forCall: callIndex)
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
        let classifyGate = ClassifierGate()
        classifier.setClassifyGate(classifyGate)
        defer { classifyGate.releaseAll() }

        let armScanWait = StopFlag()
        let scanEntered = StopFlag()
        let scanBarrier = OneShotBarrier()
        defer { scanBarrier.release() }

        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: classifier,
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false,
            scanWait: { _ in
                if armScanWait.isSet {
                    scanEntered.set()
                    scanBarrier.wait()
                }
            }
        )

        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model, timeout: 8)
        #expect(model.reviewItems.count == 1)

        // 新增两个文件并启动第二轮扫描，停在 scanWait 闸门上。
        try directory.writeFile("second.pdf", daysAgo: 0)
        try directory.writeFile("third.pdf", daysAgo: 20)

        armScanWait.set()
        model.startScan()
        #expect(model.isScanning)
        try await awaitCondition("第二轮扫描进入等待闸门") { scanEntered.isSet }

        // 扫描进行中开启本机 AI 分析：启动基于旧列表（1 个文件）的批次 T1，等它真的进入推理。
        await model.setContentAnalysisEnabled(true)
        try await awaitCondition("T1 进入 classify 第 1 次调用") { classifier.callCount == 1 }

        // 放行扫描，触发基于新列表（3 个文件）的批次 T2。
        scanBarrier.release()
        await requireIdle(model, timeout: 8)

        // 放行 T1 的在途推理：它返回 .cancelling 后，协调器串行把 T2 放进第 2 次 classify。
        classifyGate.release(throughCall: 1)
        try await awaitCondition("T2 进入 classify 第 2 次调用") { classifier.callCount == 2 }
        for _ in 0..<5 { await Task.yield() }

        // 此时 T1 已返回，T2 仍在处理 3 个文件；状态必须是 T2 的 running(total: 3)。
        if case let .running(_, total) = model.analysisState {
            #expect(total == 3)
        } else {
            Issue.record("T2 运行期间不应被旧批次写成 cancelling，实际为 \(model.analysisState)")
        }

        // 放行 T2 剩余推理，确认不出现 .cancelling，最终回到 idle 且 3 个文件都拿到模型建议。
        classifyGate.releaseAll()
        let sawCancelling = StopFlag()
        try await awaitCondition("T2 完成并回到 idle", timeout: 8) {
            await MainActor.run {
                if case .cancelling = model.analysisState { sawCancelling.set() }
                return model.analysisState == .idle
            }
        }
        #expect(!sawCancelling.isSet, "旧批次不应把状态改写成 cancelling")
        #expect(model.analysisState == .idle)
        #expect(model.reviewItems.count == 3)
        #expect(model.reviewItems.allSatisfy { $0.suggestion.source == .model })
    }

    @Test("取消 T1 后兜底定时器触发时 T2 已在运行：不会取消或置空 T2")
    func cancelFallbackDoesNotCancelOrIdleSubsequentBatch() async throws {
        let directory = try TestDirectory(name: "cancel-fallback-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 20)

        let classifier = StubBatchClassifier()
        let classifyGate = ClassifierGate()
        classifier.setClassifyGate(classifyGate)
        defer { classifyGate.releaseAll() }

        let armScanWait = StopFlag()
        let scanEntered = StopFlag()
        let scanBarrier = OneShotBarrier()
        defer { scanBarrier.release() }

        let fallbackEntered = StopFlag()
        let fallbackGate = ClassifierGate()
        defer { fallbackGate.releaseAll() }

        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: classifier,
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff()),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false,
            cancelFallbackDelay: .milliseconds(10),
            cancelFallbackWait: { _ in
                fallbackEntered.set()
                await fallbackGate.wait(forCall: 1)
            },
            scanWait: { _ in
                if armScanWait.isSet {
                    scanEntered.set()
                    scanBarrier.wait()
                }
            }
        )

        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model, timeout: 8)
        #expect(model.reviewItems.count == 1)

        // 新增文件并启动第二轮扫描，停在 scanWait 闸门上。
        try directory.writeFile("b.pdf", daysAgo: 0)
        armScanWait.set()
        model.startScan()
        #expect(model.isScanning)
        try await awaitCondition("第二轮扫描进入等待闸门") { scanEntered.isSet }

        // 扫描期间开启分析启动 T1，等 T1 进入 classify 后取消，兜底定时器停在闸门前。
        await model.setContentAnalysisEnabled(true)
        try await awaitCondition("T1 进入 classify 第 1 次调用") { classifier.callCount == 1 }
        model.cancelAnalysis()
        if case .cancelling = model.analysisState {} else {
            Issue.record("取消后应处于 cancelling，实际为 \(model.analysisState)")
        }
        try await awaitCondition("兜底定时器进入等待闸门") { fallbackEntered.isSet }

        // 放行扫描启动 T2，然后放行 T1，等 T2 进入 classify 第 2 次调用并停在闸门前。
        scanBarrier.release()
        await requireIdle(model, timeout: 8)
        if case let .running(_, total) = model.analysisState {
            #expect(total == 2)
        } else {
            Issue.record("T2 启动后应处于 running(total: 2)，实际为 \(model.analysisState)")
        }

        classifyGate.release(throughCall: 1)
        try await awaitCondition("T2 进入 classify 第 2 次调用") { classifier.callCount == 2 }

        // 此时 T2 确定正在运行：放行 T1 的兜底定时器并等它执行完。
        fallbackGate.releaseAll()
        await model.cancelFallbackTask?.value

        if case let .running(_, total) = model.analysisState {
            #expect(total == 2)
        } else {
            Issue.record("T1 的兜底定时器不应把 T2 置为 idle 或 cancelling，实际为 \(model.analysisState)")
        }

        // 放行 T2，正常结束且两个文件都完成模型分析。
        classifyGate.releaseAll()
        try await awaitCondition("T2 完成并回到 idle", timeout: 8) { await model.analysisState == .idle }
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
        var settings = Self.autoSortOff()
        settings.contentAnalysisEnabled = true

        let armScanWait = StopFlag()
        let scanEntered = StopFlag()
        let scanBarrier = OneShotBarrier()
        defer { scanBarrier.release() }

        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: classifier,
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false,
            scanWait: { _ in
                if armScanWait.isSet {
                    scanEntered.set()
                    scanBarrier.wait()
                }
            }
        )

        await model.bootstrap()
        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model, timeout: 8)
        try await awaitCondition("初始分析回到 idle", timeout: 8) { await model.analysisState == .idle }

        // 新增文件并启动第二轮扫描，停在 scanWait 闸门上。
        try directory.writeFile("new.pdf", daysAgo: 0)
        armScanWait.set()
        model.startScan()
        #expect(model.isScanning)
        try await awaitCondition("第二轮扫描进入等待闸门") { scanEntered.isSet }

        // 让 T1 的 availability() 卡在闸门上；T2 的 classify 也卡在闸门上。
        let t1AvailGate = ClassifierGate()
        let t1AvailEntered = StopFlag()
        let t1AvailExited = StopFlag()
        defer { t1AvailGate.releaseAll() }
        classifier.armNextAvailabilityGate(gate: t1AvailGate, entered: t1AvailEntered, exited: t1AvailExited)

        let classifyGate = ClassifierGate()
        classifier.setClassifyGate(classifyGate)
        defer { classifyGate.releaseAll() }
        let callsBefore = classifier.callCount

        await model.addPreferenceRule(condition: .fileExtension("xyz"), categoryID: ArchiveCategories.work.id)
        try await awaitCondition("T1 进入 availability 闸门") { t1AvailEntered.isSet }

        // 放行扫描启动 T2，并等 T2 进入 classify 闸门。
        scanBarrier.release()
        await requireIdle(model, timeout: 8)
        try await awaitCondition("T2 进入 classify 闸门") { classifier.callCount > callsBefore }

        // T2 正在运行：放行迟到的 T1 availability() 并等它返回。
        t1AvailGate.releaseAll()
        try await awaitCondition("T1 的 availability 返回") { t1AvailExited.isSet }
        for _ in 0..<5 { await Task.yield() }

        if case let .running(_, total) = model.analysisState {
            #expect(total == 2)
        } else {
            Issue.record("迟到的 T1 不应把正在运行的 T2 变成 cancelling 或 idle，实际为 \(model.analysisState)")
        }

        // 放行 T2，确认不出现 .cancelling 并正常完成。
        classifyGate.releaseAll()
        let sawCancelling = StopFlag()
        try await awaitCondition("T2 完成并回到 idle", timeout: 8) {
            await MainActor.run {
                if case .cancelling = model.analysisState { sawCancelling.set() }
                return model.analysisState == .idle
            }
        }
        #expect(!sawCancelling.isSet, "迟到的 T1 不应反过来作废 T2 并留下 cancelling 状态")
        #expect(model.analysisState == .idle)
        #expect(model.reviewItems.count == 2)
        #expect(model.reviewItems.allSatisfy { $0.suggestion.source == .model })
    }
}
