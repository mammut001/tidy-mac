import Foundation
import SwiftUI
import Testing
@testable import TidyMac

/// 菜单栏面板的尺寸约束。
///
/// 面板是 `MenuBarExtra(.window)` 的内容：它高度随内容变化，
/// 很容易在加了「最近整理」之后悄悄超过 520 pt，把屏幕下方挤掉。
/// 用真实 SwiftUI 布局量一次，比只靠眼看过得去。
@MainActor
@Suite("菜单栏面板尺寸")
struct MenuBarPanelLayoutTests {

    /// 需求给出的上限。
    private static let maxHeight: CGFloat = 520
    private static let expectedWidth: CGFloat = 360

    private func makeModel(settings: AppSettings = .default) -> AppModel {
        AppModel(
            repository: InMemoryRepository(),
            access: UnavailableAccess(),
            thresholds: .default,
            classifier: UnavailableClassifier(),
            extractor: DocumentTextExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
    }

    /// 用真实面板测量。`MenuBarPanel` 自己固定了 360 pt 宽。
    private func measure(_ model: AppModel) -> CGSize {
        let host = NSHostingView(rootView: MenuBarPanel().environment(model))
        host.frame = CGRect(x: 0, y: 0, width: Self.expectedWidth, height: 100)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test("未授权时的面板不高于 520 pt，宽度保持 360 pt")
    func unauthorizedPanelFits() {
        let size = measure(makeModel())
        print("[面板尺寸] 未授权：\(Int(size.width)) × \(Int(size.height)) pt")
        #expect(size.width <= Self.expectedWidth + 1)
        #expect(size.height <= Self.maxHeight)
    }

    @Test("已授权且带多条记录时仍不超过高度上限")
    func authorizedPanelFitsWithRecords() async throws {
        let directory = try TestDirectory(name: "panel-\(UUID().uuidString)")
        defer { directory.cleanup() }

        // 造够 5 条以上，验证「最近整理」封顶后高度不失控。
        for name in ["报告.pdf", "签证材料.pdf", "截图.png", "录屏.mp4", "资料.zip", "安装包.dmg"] {
            try directory.writeFile(name, daysAgo: 30)
        }

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let repository = InMemoryRepository()
        let model = AppModel(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: UnavailableClassifier(),
            extractor: DocumentTextExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.authorize(url: directory.root)
        model.startScan()

        // 这个模型不会自动启动（automaticallyBootstrap: false），以前这里的
        // `while !model.isBootstrapped` 永远等不到，白白空等满 10 秒。
        await model.waitUntilIdle(timeout: 10)

        let size = measure(model)
        print("[面板尺寸] 已授权+记录：\(Int(size.width)) × \(Int(size.height)) pt，记录 \(model.records.count) 条")
        #expect(model.records.count >= 5, "需要至少 5 条记录才能验证封顶")
        #expect(size.width <= Self.expectedWidth + 1)
        #expect(size.height <= Self.maxHeight)
    }

    @Test("首次选择卡片与含立即整理按钮时的面板仍不超过高度上限")
    func choiceCardAndSortNowPanelFit() async throws {
        let directory = try TestDirectory(name: "panel-states-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...6 {
            try directory.writeFile("fresh-\(index).pdf", contents: "hello", daysAgo: 0)
        }

        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: UnavailableClassifier(),
            extractor: DocumentTextExtractor(),
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 10)

        let choiceSize = measure(model)
        print("[面板尺寸] 首次选择卡片：\(Int(choiceSize.width)) × \(Int(choiceSize.height)) pt")
        #expect(model.needsAutoSortChoice)
        #expect(choiceSize.width <= Self.expectedWidth + 1)
        #expect(choiceSize.height <= Self.maxHeight)

        await model.chooseAutoSort(true)
        await model.waitUntilIdle(timeout: 10)
        let sortNowSize = measure(model)
        print("[面板尺寸] 含立即整理按钮：\(Int(sortNowSize.width)) × \(Int(sortNowSize.height)) pt")
        #expect(model.autoSortPreview.waitingCount == 6)
        #expect(sortNowSize.width <= Self.expectedWidth + 1)
        #expect(sortNowSize.height <= Self.maxHeight)
    }
}

/// 测量用：授权一律不可用，避免测量过程碰到文件。
private struct UnavailableAccess: DirectoryAccessing {
    func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
        throw DirectoryAccessError.denied
    }
}
