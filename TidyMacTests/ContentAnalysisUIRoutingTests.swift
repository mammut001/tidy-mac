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
        let deadline = Date().addingTimeInterval(8)
        while !model.isBootstrapped, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        while !model.isScanning, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        while model.isScanning, Date() < deadline { try await Task.sleep(for: .milliseconds(30)) }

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
}
