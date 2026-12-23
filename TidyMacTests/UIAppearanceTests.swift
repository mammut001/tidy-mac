import AppKit
import SwiftUI
import Testing
@testable import TidyMac

@MainActor
@Suite("UI 外观与布局", .serialized)
struct UIAppearanceTests {
    private func makeModel() -> AppModel {
        AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            classifier: UnavailableClassifier(),
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
    }

    private func makeDevCleanup() -> DevCleanupModel {
        DevCleanupModel(
            access: FakeDevRootAccess(home: FileManager.default.temporaryDirectory, granted: []),
            logStore: DevCleanupLog(url: FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false },
            requestHome: { false }, revokeHome: {}
        )
    }

    /// 窗口给出 `size` 时，视图实际需要多大。
    ///
    /// 用「按建议尺寸求大小」而不是 `fittingSize`：后者是理想尺寸，
    /// 对 `ViewThatFits` 这类自适应布局永远报最宽的那种排法，看不出窄窗口下能否放得下。
    private func measure<V: View>(_ view: V, size: CGSize) -> CGSize {
        NSHostingController(rootView: view).sizeThatFits(in: size)
    }

    @Test("菜单栏在浅色和深色外观下保持 360 pt 宽、520 pt 高以内", arguments: [ColorScheme.light, .dark])
    func menuAppearanceFits(scheme: ColorScheme) {
        let size = measure(
            MenuBarPanel().environment(makeModel()).preferredColorScheme(scheme),
            size: CGSize(width: 360, height: 500)
        )
        #expect(size.width <= 361)
        #expect(size.height <= 520)
        #expect(size.height > 0)
    }

    @Test("「清理建议项」确认窗口、进行中和结果窗口放得下（l10n-snapshots.sh 会用法语、印地语等跑一遍）")
    func reclaimBatchSheetFits() async {
        let groups: [ReclaimBatchModel.Group] = ReclaimBatchModel.Source.allCases.map { source in
            .init(source: source, items: (1...3).map {
                .init(id: "\(source.rawValue)\($0)", name: "一个名字比较长的项目 › \(source.rawValue) 构建产物 \($0)",
                      path: "~/x", size: Int64($0) * 1_500_000_000)
            })
        }
        let model = ReclaimBatchModel(groups: groups, terminalOnlySize: 8_000_000_000, diskLow: true, run: { source, ids, _ in
            source == .tempFiles ? .failure : ReclaimSourceOutcome(moved: ids.count, size: 1_000_000_000, skipped: 1)
        })
        let limit = CGSize(width: 520, height: 900)
        let review = measure(ReclaimBatchSheet(batch: model), size: limit)
        #expect(review.width <= 520, "确认窗口溢出：\(review)")
        #expect(review.height <= 700, "确认窗口太高：\(review)")
        await model.start()
        let result = measure(ReclaimBatchSheet(batch: model), size: limit)
        #expect(result.width <= 520, "结果窗口溢出：\(result)")
        #expect(result.height <= 500, "结果窗口太高：\(result)")
        #expect(model.result?.failedSources == [.tempFiles])
        // 进行中的画面：正在处理哪一个、可以停止。
        let running = ReclaimBatchModel(groups: groups, run: { _, _, _ in ReclaimSourceOutcome() })
        let progress = measure(ReclaimBatchProgress(batch: running).padding(20).frame(width: 520), size: limit)
        #expect(progress.width <= 520, "进行中窗口溢出：\(progress)")
    }

    @Test("尺寸测量本身能发现撑破：窗口小到放不下时报出更大的尺寸")
    func measurementDetectsOverflow() {
        let size = measure(ReviewWindow().environment(makeModel()), size: CGSize(width: 300, height: 200))
        #expect(size.width > 300)
    }

    @Test("整理工具栏与选择命令只在「整理建议」页可用，切到清理页全部关闭")
    func reviewCommandsDisabledOnCleanupScopes() {
        #expect(ReviewCommandAvailability.isAvailable(cleanupScope: nil))
        for scope in CleanupWindow.CleanupScope.allCases {
            #expect(!ReviewCommandAvailability.isAvailable(cleanupScope: scope), "切到 \(scope) 时应禁用整理选择命令")
        }
    }

    @Test("使用说明列出了所有 ⌘数字 菜单快捷键和清理说明")
    func helpListsAllCommandMenuNumberShortcutsAndCleanup() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("TidyMac/App/TidyMacApp.swift"), encoding: .utf8)
        let menuStart = try #require(source.range(of: #"CommandMenu("整理")"#))
        let menuEnd = try #require(source.range(of: #"CommandGroup(replacing: .help)"#, range: menuStart.upperBound..<source.endIndex))
        let menuBlock = String(source[menuStart.lowerBound..<menuEnd.lowerBound])
        let helpStart = try #require(source.range(of: "struct GettingStartedView"))
        let helpBlock = String(source[helpStart.lowerBound...])

        let regex = try NSRegularExpression(pattern: #"\.keyboardShortcut\("([0-9])",\s*modifiers:\s*\.command\)"#)
        let matches = regex.matches(in: menuBlock, range: NSRange(menuBlock.startIndex..., in: menuBlock))
        #expect(!matches.isEmpty)
        for match in matches {
            let digitRange = try #require(Range(match.range(at: 1), in: menuBlock))
            let shortcut = "⌘\(menuBlock[digitRange])"
            #expect(helpBlock.contains(shortcut), "使用说明缺少快捷键 \(shortcut)")
        }
        #expect(helpBlock.contains(#"section("清理""#))
        #expect(helpBlock.contains("废纸篓"))
        #expect(helpBlock.contains("终端"))
        #expect(helpBlock.contains("清理建议项…"))
        #expect(!helpBlock.contains("菜单「整理 › 清理…"))
        #expect(!helpBlock.contains("帮助菜单"))
        #expect(helpBlock.contains("使用说明位于菜单栏面板"))
        #expect(!helpBlock.contains("概览（只读"))
        #expect(!helpBlock.contains("本机试用构建"))
        #expect(!helpBlock.contains("测试目录"))
    }

    @Test("概览副标题说明检查只读、建议项确认后才移到废纸篓，且 DiskBar 可用色与可腾出色区分")
    func overviewSubtitleAndDiskBarColors() {
        let subtitle = CleanupWindow.subtitle(for: .overview)
        if Self.isSimplifiedChinese {
            #expect(subtitle.contains("检查只读"))
            #expect(subtitle.contains("确认"))
            #expect(subtitle.contains("废纸篓"))
            #expect(!subtitle.contains("只读不动"))
        }

        #expect(DiskBar.availableColor != DiskBar.reclaimableColor)
        #expect(DiskBar.availableColor != .green)
        let bar = DiskBar(capacity: DiskCapacity(total: 1000, available: 400, purgeable: 0), reclaimable: 200)
        let sizeLight = measure(bar.preferredColorScheme(.light), size: CGSize(width: 300, height: 14))
        let sizeDark = measure(bar.preferredColorScheme(.dark), size: CGSize(width: 300, height: 14))
        #expect(sizeLight.height > 0 && sizeDark.height > 0)
    }

    @Test("工作树和模拟器页在授权后尚未扫描完成前显示扫描占位，并随授权变化重新触发扫描")
    func worktreesAndSimulatorsWaitForInitialScanAfterGrant() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let worktrees = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Cleanup/WorktreesAndTempViews.swift"), encoding: .utf8)
        let worktreesStart = try #require(worktrees.range(of: "struct WorktreesView: View"))
        let worktreesEnd = try #require(worktrees.range(of: "struct TempFilesView: View", range: worktreesStart.upperBound..<worktrees.endIndex))
        let worktreesBlock = String(worktrees[worktreesStart.lowerBound..<worktreesEnd.lowerBound])
        #expect(worktreesBlock.contains("model.worktrees.isEmpty && (model.isScanning || model.scannedAt == .distantPast)"))
        #expect(worktreesBlock.contains(".task(id: overview.dev.hasHomeAccess)"))

        let simulators = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Cleanup/SimulatorsView.swift"), encoding: .utf8)
        #expect(simulators.contains("devices.isEmpty && clones.count == 0 && (model.isScanning || model.scannedAt == .distantPast)"))
        #expect(simulators.contains(".task(id: overview.dev.hasHomeAccess)"))
    }

    @Test("构建产物和 AI 会话页在外部授权个人文件夹后重新触发扫描")
    func artifactsAndSessionsRescanAfterExternalGrant() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let artifacts = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Cleanup/ProjectArtifactsView.swift"), encoding: .utf8)
        #expect(artifacts.contains(".task(id: overview.dev.hasHomeAccess)"))

        let sessions = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Cleanup/AgentSessionsView.swift"), encoding: .utf8)
        #expect(sessions.contains(".task(id: overview.dev.hasHomeAccess)"))
    }

    @Test("清理建议项确认页：磁盘快满时只显示橙色提示，展开项用 LazyVStack 显示路径")
    func reclaimBatchReviewShowsSingleTrashWarningAndLazyItemPaths() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Cleanup/CleanupOverviewView.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "struct ReclaimBatchReview: View"))
        let end = try #require(source.range(of: "struct ReclaimBatchProgress: View", range: start.upperBound..<source.endIndex))
        let block = String(source[start.lowerBound..<end.lowerBound])

        #expect(block.contains("if batch.diskLow {"))
        #expect(block.contains("} else {"))
        #expect(block.contains("CleanupOverviewView.lowDiskTrashWarning"))
        #expect(block.contains("移到废纸篓后，清空废纸篓才真正腾出空间。"))
        #expect(block.contains("LazyVStack("))
        #expect(block.contains(".help(item.path)"))
        #expect(block.contains("Text(verbatim: item.path)"))
        #expect(block.contains(".truncationMode(.middle)"))
        #expect(block.contains(".lineLimit(1)"))
    }

    @Test("「清理建议项」弹层挂在 ReviewWindow 根部，且未注入概览模型时仍可渲染")
    func reclaimBatchSheetOwnedByReviewWindow() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let reviewSource = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Review/ReviewWindow.swift"), encoding: .utf8)
        let overviewSource = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Cleanup/CleanupOverviewView.swift"), encoding: .utf8)

        #expect(reviewSource.contains("@Environment(CleanupOverviewModel.self) private var overview: CleanupOverviewModel?"))
        #expect(reviewSource.contains("overview?.reclaimBatch"))
        #expect(reviewSource.contains("ReclaimBatchSheet(batch: batch)"))
        #expect(!overviewSource.contains("@State private var reclaimBatch"))
        #expect(!overviewSource.contains(".sheet(item: $reclaimBatch)"))
        #expect(overviewSource.contains("overview.reclaimBatch = ReclaimBatchModel.make(overview: overview, app: model)"))

        let size = measure(ReviewWindow().environment(makeModel()), size: CGSize(width: 960, height: 600))
        #expect(size.width > 0)
        #expect(size.height > 0)
    }

    @Test("菜单栏面板的「查看记录」按钮不因当前目录无记录而禁用，避免挡住待核对记录入口")
    func menuBarHistoryButtonRemainsEnabled() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let panel = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/MenuBar/MenuBarPanel.swift"), encoding: .utf8)
        let start = try #require(panel.range(of: #"Button("查看记录")"#))
        let end = try #require(panel.range(of: #"Text("·")"#, range: start.upperBound..<panel.endIndex))
        let buttonBlock = String(panel[start.lowerBound..<end.lowerBound])
        #expect(!buttonBlock.contains(".disabled(model.records.isEmpty)"))
    }

    @Test("概览「最大的几项」说明文字明确指出不含 AI 会话并引导查看「AI 会话记录」")
    func largestItemsCaptionMentionsAISessionsOmission() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Cleanup/CleanupOverviewView.swift"), encoding: .utf8)
        #expect(source.contains("AI 会话不列在这里"))
        #expect(source.contains("AI 会话记录"))
    }

    @Test("清理窗口在最小尺寸内可以布局")
    func cleanupFits() {
        let overview = makeTestOverview(home: FileManager.default.temporaryDirectory, homeAccess: false)
        for scope in [CleanupWindow.CleanupScope.overview, .downloads, .developer] {
            let size = measure(CleanupWindow(initialScope: scope).environment(makeModel())
                .environment(overview).environment(overview.dev), size: CGSize(width: 640, height: 520))
            #expect(size.width <= 640)
            #expect(size.height <= 520)
        }
    }

    @Test("主窗口里的清理三页在最小尺寸内可以布局")
    func mainWindowCleanupFits() {
        let overview = makeTestOverview(home: FileManager.default.temporaryDirectory, homeAccess: false)
        let sessions = AgentSessionsModel(access: FakeDevRootAccess(home: FileManager.default.temporaryDirectory, granted: []),
                                          logStore: AgentSessionLog(url: FileManager.default.temporaryDirectory
                                              .appendingPathComponent("tm-\(UUID()).json")), cache: nil)
        for scope in CleanupWindow.CleanupScope.allCases {
            let size = measure(ReviewWindow(initialCleanup: scope).environment(makeModel())
                .environment(overview).environment(overview.dev).environment(sessions)
                .environment(WorktreesModel(access: overview.dev.rootAccess)).environment(TempFilesModel()),
                size: CGSize(width: 960, height: 600))
            #expect(size.width <= 960)
            #expect(size.height <= 600)
        }
    }

    @Test("开发者空间在最小尺寸内可以布局")
    func developerCleanupFits() {
        let dev = DevCleanupModel(
            access: FakeDevRootAccess(home: FileManager.default.temporaryDirectory, granted: []),
            logStore: DevCleanupLog(url: FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }
        )
        let size = measure(DeveloperCleanupView().environment(dev), size: CGSize(width: 640, height: 420))
        #expect(size.width <= 640)
        #expect(size.height <= 420)
    }

    @Test("整理窗口在最小尺寸内可以布局")
    func reviewFits() {
        let size = measure(ReviewWindow().environment(makeModel()), size: CGSize(width: 960, height: 600))
        #expect(size.width <= 960)
        #expect(size.height <= 600)
    }

    @Test("目录选择窗口在两种状态下都能在宽度内完整布局")
    func organizeFolderPickerFits() throws {
        let home = try TestDirectory(name: "ui-picker-\(UUID().uuidString)")
        defer { home.cleanup() }
        for folder in ["Downloads", "Desktop", "Documents", "Projects"] {
            try FileManager.default.createDirectory(
                at: home.root.appendingPathComponent(folder, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let width = OrganizeFolderPickerView.preferredWidth

        let needsHomePicker = OrganizeFolderPickerModel(
            homeAccess: NeverHomeDevRootAccess(),
            currentGrantPath: nil,
            requestHome: { false },
            authorizeFolder: { _ in false },
            isBusy: { false },
            consentText: { _ in "Tidy Mac 只读取顶层文件；移动任何文件前都会先问你。" }
        )
        let needsHomeSize = measure(
            OrganizeFolderPickerView(picker: needsHomePicker),
            size: CGSize(width: width, height: 280)
        )
        #expect(needsHomeSize.width <= width, "未授权状态底部按钮或内容溢出：\(needsHomeSize)")

        let choosingPicker = OrganizeFolderPickerModel(
            homeAccess: FakeHomeAccess(home: home.root),
            currentGrantPath: home.root.resolvingSymlinksInPath().appendingPathComponent("Downloads").path,
            requestHome: { false },
            authorizeFolder: { _ in true },
            isBusy: { false },
            consentText: { _ in "Tidy Mac 只读取顶层文件；移动任何文件前都会先问你。" }
        )
        let choosingSize = measure(
            OrganizeFolderPickerView(picker: choosingPicker),
            size: CGSize(width: width, height: 520)
        )
        #expect(choosingSize.width <= width, "选目录状态底部按钮或内容溢出：\(choosingSize)")
    }

    @Test("设置三个页面均可在最小尺寸内布局", arguments: SettingsWindow.Tab.allCases)
    func settingsFits(tab: SettingsWindow.Tab) {
        let size = measure(
            SettingsWindow(initialTab: tab).environment(makeModel()).environment(makeDevCleanup()),
            size: CGSize(width: 760, height: 600)
        )
        #expect(size.width <= 760)
        #expect(size.height <= 600)
    }

    @Test("记录与去向窗口空状态保持可用布局")
    func auxiliaryWindowsFit() {
        let model = makeModel()
        let history = measure(HistoryWindow().environment(model), size: CGSize(width: 720, height: 480))
        let whereabouts = measure(WhereaboutsWindow().environment(model), size: CGSize(width: 620, height: 560))
        #expect(history.width <= 720)
        #expect(history.height <= 480)
        #expect(whereabouts.width <= 620)
        #expect(whereabouts.height <= 560)
    }

    @Test("超长文件名与菜单栏记录不使面板越界")
    func longNamesFit() async throws {
        let directory = try TestDirectory(name: "ui-long-names-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("这是一份名称很长用于检查界面布局与截断方式的研究报告-2026-最终确认版.pdf")
        try directory.writeFile("application-installer-with-a-long-name-and-version-number-2026.dmg")
        let model = makeModel()
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 10)
        #expect(model.records.isEmpty, "仅授权和扫描，不应移动样本")
        let size = measure(MenuBarPanel().environment(model), size: CGSize(width: 360, height: 500))
        #expect(size.width <= 361)
        #expect(size.height <= 520)
    }

    @Test("清理各页行内复选框与 Finder 图标按钮都有无障碍标签，且不用放大镜图标")
    func cleanupControlsHaveAccessibilityLabels() throws {
        let dir = LocalizationHarnessTests.repoRoot.appendingPathComponent("TidyMac/Features/Cleanup")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(!files.isEmpty)

        var problems: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for i in lines.indices {
                let line = lines[i]
                // 复选框：.toggleStyle(.checkbox) + .labelsHidden()
                if line.contains(".labelsHidden()") {
                    let before = lines[max(0, i - 3)...i].joined(separator: "\n")
                    if before.contains(".toggleStyle(.checkbox)") {
                        let window = lines[i...min(lines.count - 1, i + 6)].joined(separator: "\n")
                        if !window.contains(".accessibilityLabel(") {
                            problems.append("\(file.lastPathComponent):\(i + 1) 复选框缺 accessibilityLabel")
                        }
                    }
                }
                // 纯图标「在 Finder 中显示」按钮不能再用放大镜，且必须带 accessibilityLabel
                if line.contains(#"Image(systemName: "magnifyingglass")"#) {
                    problems.append("\(file.lastPathComponent):\(i + 1) 仍在使用 magnifyingglass 图标")
                }
                if line.contains(#"Image(systemName: "folder")"#) {
                    let window = lines[i...min(lines.count - 1, i + 6)].joined(separator: "\n")
                    if window.contains(#"在 Finder 中显示"#), !window.contains(".accessibilityLabel(") {
                        problems.append("\(file.lastPathComponent):\(i + 1) Finder 按钮缺 accessibilityLabel")
                    }
                }
            }
        }
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
    }

    /// 界面语言是否为简体中文：`l10n-snapshots.sh` 会用 en/fr/ja/ko/hi 跑本套件，
    /// 直接比较中文原文的断言只在简体中文下执行，避免误报淹没真正的布局问题。
    private static var isSimplifiedChinese: Bool {
        Bundle.main.preferredLocalizations.first?.hasPrefix("zh") ?? true
    }

    @Test("概览、AI 会话和开发者空间的行内重复按钮无障碍标签带项目名或 App 名")
    func repeatedRowButtonsIncludeItemContext() {
        let inUseItem = LargestItem(scope: .developer, itemID: "a", name: "Xcode 缓存", path: "~/x", size: 100, status: .inUse)
        let actionItem = LargestItem(scope: .buildArtifacts, itemID: "b", name: "demo › target", path: "~/demo", size: 200, status: .suggested)
        if Self.isSimplifiedChinese {
            #expect(CleanupOverviewView.largestRowActionLabel(for: inUseItem) == "查看 Xcode 缓存")
            #expect(CleanupOverviewView.largestRowActionLabel(for: actionItem) == "去处理 demo › target")

            #expect(AgentSessionsView.summaryToggleLabel(title: "重构登录", isExpanded: false) == "展开 重构登录 的对话摘要")
            #expect(AgentSessionsView.summaryToggleLabel(title: "重构登录", isExpanded: true) == "收起 重构登录 的对话摘要")
            #expect(AgentSessionsView.summaryToggleValue(isExpanded: true) == "已展开")
            #expect(AgentSessionsView.summaryToggleValue(isExpanded: false) == "已收起")

            #expect(DeveloperCleanupView.blockedAppRecheckLabel(appName: "Chrome") == "退出 Chrome 后重新检查")
        } else {
            #expect(CleanupOverviewView.largestRowActionLabel(for: inUseItem).contains("Xcode 缓存"))
            #expect(CleanupOverviewView.largestRowActionLabel(for: actionItem).contains("demo › target"))
            #expect(AgentSessionsView.summaryToggleLabel(title: "重构登录", isExpanded: false).contains("重构登录"))
            #expect(AgentSessionsView.summaryToggleLabel(title: "重构登录", isExpanded: true).contains("重构登录"))
            #expect(!AgentSessionsView.summaryToggleValue(isExpanded: true).isEmpty)
            #expect(!AgentSessionsView.summaryToggleValue(isExpanded: false).isEmpty)
            #expect(DeveloperCleanupView.blockedAppRecheckLabel(appName: "Chrome").contains("Chrome"))
        }
    }

    @Test("显式要求时导出隔离样本的界面预览")
    func exportPreviews() async throws {
        guard let path = ProcessInfo.processInfo.environment["TIDYMAC_UI_PREVIEW_DIR"] else { return }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let directory = try TestDirectory(name: "ui-preview-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let sampleRoot = directory.root.appendingPathComponent("示例下载", isDirectory: true)
        try FileManager.default.createDirectory(at: sampleRoot, withIntermediateDirectories: true)
        for name in ["项目方案.pdf", "会议记录.md", "界面稿.png", "压缩资料.zip", "AppInstaller.dmg", "旅途清单.txt"] {
            try directory.writeFile("示例下载/\(name)")
        }
        let model = makeModel()
        await model.authorize(url: sampleRoot)
        model.startScan()
        await model.waitUntilIdle(timeout: 10)

        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            try export(ReviewWindow().environment(model), size: CGSize(width: 1000, height: 680), scheme: scheme, to: output.appendingPathComponent("review-\(suffix).png"))
            try export(SettingsWindow().environment(model).environment(makeDevCleanup()), size: CGSize(width: 800, height: 660), scheme: scheme, to: output.appendingPathComponent("settings-\(suffix).png"))
        }

        // 仅在本测试创建的临时目录中归位样本，用于展示记录与去向。
        await model.setAutoSortDelay(minutes: 0)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle(timeout: 10)
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            try export(MenuBarPanel().environment(model), size: CGSize(width: 360, height: 480), scheme: scheme, to: output.appendingPathComponent("menu-\(suffix).png"))
            try export(HistoryWindow().environment(model), size: CGSize(width: 760, height: 560), scheme: scheme, to: output.appendingPathComponent("history-\(suffix).png"))
            try export(WhereaboutsWindow().environment(model), size: CGSize(width: 660, height: 760), scheme: scheme, to: output.appendingPathComponent("whereabouts-\(suffix).png"))
        }
    }

    private func export<V: View>(_ view: V, size: CGSize, scheme: ColorScheme, to url: URL) throws {
        let root = view.preferredColorScheme(scheme).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: url)
    }

    @Test("归档与废纸篓确认文案：0、1、5、500 项都给出汇总，最多列 5 条路径并写明恢复条件")
    func archiveAndTrashConfirmationCopy() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let grantID = UUID()
        func makePlan(count: Int, isDirectory: Bool = false) -> OperationPlan {
            let items = (0..<count).map { index in
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "file-\(index).pdf",
                    targetRelativePath: "文档/file-\(index).pdf",
                    expectedVersion: FileVersion(
                        identity: FileIdentity(deviceID: 1, fileID: UInt64(index + 1)),
                        size: 1_024,
                        modifiedAt: now,
                        statusChangedAt: now
                    ),
                    isDirectory: isDirectory
                )
            }
            return OperationPlan(
                grantID: grantID,
                action: .archive,
                targetCategoryID: isDirectory ? FolderArchive.categoryID : FileKind.documents.categoryID,
                items: items,
                createdAt: now
            )
        }

        let zero = ReviewWindow.archiveConfirmationMessage(for: makePlan(count: 0))
        if Self.isSimplifiedChinese {
            #expect(zero.contains("共 0 项"))
            #expect(!zero.contains("另有"))
            #expect(zero.contains("整理记录"))
            #expect(ReviewWindow.trashConfirmationTitle(for: makePlan(count: 0)) == "确认移到废纸篓？")
        }

        let one = ReviewWindow.archiveConfirmationMessage(for: makePlan(count: 1))
        #expect(one.contains("文档/file-0.pdf"))
        #expect(ReviewWindow.trashConfirmationTitle(for: makePlan(count: 1)).contains(FileInspection.formatBytes(1_024)))
        if Self.isSimplifiedChinese {
            #expect(one.contains("共 1 项"))
            #expect(!one.contains("另有"))
            #expect(ReviewWindow.trashConfirmationTitle(for: makePlan(count: 1)).contains("1 项"))
        }

        let five = ReviewWindow.archiveConfirmationMessage(for: makePlan(count: 5))
        #expect(five.contains("文档/file-4.pdf"))
        if Self.isSimplifiedChinese {
            #expect(!five.contains("另有"))
        }

        let many = ReviewWindow.archiveConfirmationMessage(for: makePlan(count: 500))
        #expect(many.contains("文档/file-4.pdf"))
        #expect(!many.contains("文档/file-5.pdf"))
        if Self.isSimplifiedChinese {
            #expect(many.contains("共 500 项"))
            #expect(many.contains("…另有 495 项"))
            #expect(many.contains("整理记录"))
        }

        let folders = ReviewWindow.trashConfirmationTitle(for: makePlan(count: 3, isDirectory: true))
        let trashMsg = ReviewWindow.trashConfirmationMessage(for: makePlan(count: 2))
        if Self.isSimplifiedChinese {
            #expect(folders == "把 3 项移到废纸篓？")
            #expect(trashMsg.contains("放回原处"))
            #expect(trashMsg.contains("清空后无法找回"))
        }
    }

    @Test("废纸篓确认框列出前 5 个文件名：数量对不上时用户也能看出要删的是什么")
    func trashConfirmationListsFileNames() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func plan(_ count: Int) -> OperationPlan {
            let items = (0..<count).map { index in
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "旧文件-\(index).dmg",
                    targetRelativePath: nil,
                    expectedVersion: FileVersion(
                        identity: FileIdentity(deviceID: 1, fileID: UInt64(index + 1)),
                        size: 2_048,
                        modifiedAt: now,
                        statusChangedAt: now
                    )
                )
            }
            return OperationPlan(grantID: UUID(), action: .trash, targetCategoryID: nil, items: items, createdAt: now)
        }

        let two = ReviewWindow.trashConfirmationMessage(for: plan(2))
        #expect(two.contains("旧文件-0.dmg"))
        #expect(two.contains("旧文件-1.dmg"))
        if Self.isSimplifiedChinese {
            #expect(!two.contains("另有"))
            #expect(two.contains("放回原处"))
        }

        let many = ReviewWindow.trashConfirmationMessage(for: plan(9))
        #expect(many.contains("旧文件-4.dmg"))
        #expect(!many.contains("旧文件-5.dmg"))
        if Self.isSimplifiedChinese {
            #expect(many.contains("…另有 4 项"))
            // 没有计划时只说结果，不列空名单。
            #expect(!ReviewWindow.trashConfirmationMessage(for: nil).contains("另有"))
        }
    }

    @Test("详情标签与下次整理时间列：法语和印地语长文本可单行展开，不被 60/78 pt 截断")
    func longFrHiLabelColumnsExpandWithoutWrapping() {
        let longLabels = ["Date de modification", "Première détection", "Éléments directs", "सीधे आइटम"]
        for label in longLabels {
            let size = measure(
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                    ReviewWindow.detailLabelRow(label, "2026-12-22")
                },
                size: CGSize(width: 400, height: 120)
            )
            // 单行 caption 高度约 14 pt；被 60 pt 强制换行时会明显高于 24 pt。
            #expect(size.height <= 24, "标签「\(label)」被压成多行：\(size)")
        }

        let longETAs = ["अगली छँटाई", "Tomorrow 8:00 AM", "Demain 08:00"]
        for eta in longETAs {
            let size = measure(WhereaboutsWindow.etaLabel(eta), size: CGSize(width: 400, height: 80))
            #expect(size.height <= 20, "ETA「\(eta)」被压成多行：\(size)")
            #expect(size.width >= 78, "短的也占满这一列：\(size)")
        }
        let wide = measure(WhereaboutsWindow.etaLabel("Tomorrow 8:00 AM"), size: CGSize(width: 400, height: 80))
        #expect(wide.width > 78, "长的按内容展开，不锁死在 78 pt：\(wide)")
    }

    @Test("清理下载目录和文件去向的未授权状态都提供「选择目录」按钮")
    func noGrantViewsOfferChooseDirectoryButton() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let cleanup = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Cleanup/CleanupWindow.swift"), encoding: .utf8)
        let noGrantStart = try #require(cleanup.range(of: "case .noGrant:"))
        let noGrantEnd = try #require(cleanup.range(of: "case .grantUnavailable:", range: noGrantStart.upperBound..<cleanup.endIndex))
        let noGrantBlock = String(cleanup[noGrantStart.lowerBound..<noGrantEnd.lowerBound])
        #expect(noGrantBlock.contains(#"String(localized: "选择目录")"#))
        #expect(noGrantBlock.contains("DirectoryPicker.present(for: model)"))

        let whereabouts = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Whereabouts/WhereaboutsWindow.swift"), encoding: .utf8)
        let wbStart = try #require(whereabouts.range(of: "if model.grant == nil {"))
        let wbEnd = try #require(whereabouts.range(of: "} else {", range: wbStart.upperBound..<whereabouts.endIndex))
        let wbBlock = String(whereabouts[wbStart.lowerBound..<wbEnd.lowerBound])
        #expect(wbBlock.contains(#"String(localized: "选择目录")"#))
        #expect(wbBlock.contains("DirectoryPicker.present(for: model)"))
    }

    @Test("新增状态文案在法语和印地语长文本下不撑破布局")
    func newCopyFitsInFrenchAndHindi() {
        let progressSamples = ["正在核对并移动…", "Vérification et déplacement…", "जाँच कर ले जाया जा रहा है…"]
        for sample in progressSamples {
            let size = measure(
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(sample).font(.callout).lineLimit(1)
                },
                size: CGSize(width: 280, height: 40)
            )
            #expect(size.width <= 280, "进度文案在窄栏里溢出：\(sample) \(size)")
            #expect(size.height <= 28, "进度文案意外换行：\(sample) \(size)")
        }

        let noteSamples = ["还没有授权，未检查", "Non autorisé, non vérifié", "अनुमति नहीं दी गई, जाँच नहीं हुई"]
        for sample in noteSamples {
            let size = measure(
                HStack(spacing: 10) {
                    Text("Fichiers temporaires")
                    Spacer(minLength: 8)
                    Text(sample).font(.caption).foregroundStyle(.tertiary)
                    Image(systemName: "chevron.right").font(.caption2)
                },
                size: CGSize(width: 560, height: 60)
            )
            #expect(size.width <= 560, "临时文件未授权提示在最小窗口宽度下溢出：\(sample) \(size)")
        }
    }

    @Test("菜单栏面板注入 overview 后仍在 360×520 pt 以内")
    func menuBarWithOverviewFits() async throws {
        let home = try TestDirectory(name: "ui-menu-overview-\(UUID().uuidString)")
        defer { home.cleanup() }
        let overview = makeTestOverview(home: home.root, homeAccess: true, artifacts: true)
        let size = measure(
            MenuBarPanel().environment(makeModel()).environment(overview.dev).environment(overview),
            size: CGSize(width: 360, height: 500)
        )
        #expect(size.width <= 361)
        #expect(size.height <= 520)
    }
}

/// 整理窗口里几个「看不见的东西不能动手」的纯判断。
@Suite("整理窗口：勾选与可操作状态")
struct ReviewSelectionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ name: String, kind: SuggestionKind = .needsReview, suppression: DecisionKind? = nil) -> ReviewItem {
        let version = FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: UInt64(abs(name.hashValue))),
            size: 1_024,
            modifiedAt: now,
            statusChangedAt: now
        )
        let file = FileRecord(
            id: UUID(),
            grantID: UUID(),
            relativePath: name,
            displayName: name,
            version: version,
            contentTypeIdentifier: nil,
            byteCount: 1_024,
            firstSeenAt: now,
            lastSeenAt: now,
            archivedRelativePath: nil,
            isPresentAtSource: true
        )
        return ReviewItem(
            file: file,
            suggestion: Suggestion(
                fileID: file.id,
                fileVersion: version,
                kind: kind,
                source: .rule,
                rationale: "测试",
                createdAt: now
            ),
            isSelected: false,
            overriddenCategoryID: nil,
            suppression: suppression
        )
    }

    @Test("分析改判让文件离开当前分类：勾选里只留下还看得见的那些")
    func selectionKeepsOnlyVisibleItems() {
        let staysVisible = item("keep.pdf")
        let reclassified = item("archive.pdf")
        let suppressed = item("snoozed.pdf", suppression: .snooze)
        let selection: Set<UUID> = [staysVisible.id, reclassified.id, suppressed.id]

        // 分析结束后 archive.pdf 变成归档建议，不再属于「需要判断」。
        let visible = [staysVisible]
        #expect(ReviewSelection.retained(selection, visibleItems: visible) == [staysVisible.id])

        // 行还在列表里就保持勾选，不因为一次刷新把用户的勾选清掉。
        #expect(ReviewSelection.retained(selection, visibleItems: [staysVisible, reclassified]) == [staysVisible.id, reclassified.id])

        // 被抑制的条目哪怕出现在列表里也不算可操作勾选。
        #expect(ReviewSelection.retained([suppressed.id], visibleItems: [suppressed]).isEmpty)

        // 什么都看不见时全部清掉：删除、归档绝不能碰用户眼前没有的文件。
        #expect(ReviewSelection.retained(selection, visibleItems: []).isEmpty)
    }

    @Test("授权失效或记录不可用时，归档与废纸篓按钮不可按")
    func fileActionsRequireAnActiveGrant() {
        let active = DirectoryGrant(bookmark: Data(), displayPath: "/tmp/Downloads", createdAt: now, status: .active)
        let stale = DirectoryGrant(bookmark: Data(), displayPath: "/tmp/Downloads", createdAt: now, status: .stale)
        let denied = DirectoryGrant(bookmark: Data(), displayPath: "/tmp/Downloads", createdAt: now, status: .denied)

        #expect(ReviewFileActions.isEnabled(grant: active, storageIssue: nil))
        #expect(!ReviewFileActions.isEnabled(grant: stale, storageIssue: nil))
        #expect(!ReviewFileActions.isEnabled(grant: denied, storageIssue: nil))
        #expect(!ReviewFileActions.isEnabled(grant: nil, storageIssue: nil))
        #expect(!ReviewFileActions.isEnabled(grant: active, storageIssue: "无法保存整理记录"))
    }

    @Test("预览地址跟着当前文件：缓存还是上一个文件时按当前文件重算")
    func previewFollowsTheFocusedItem() throws {
        let directory = try TestDirectory(name: "preview-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf")
        try directory.writeFile("b.pdf")

        let a = item("a.pdf")
        let b = item("b.pdf")
        let urlA = directory.url("a.pdf")
        let urlB = directory.url("b.pdf")

        // 焦点已换到 b，但状态里还是 a 的地址：必须给出 b。
        #expect(ReviewWindow.resolvedPreviewURL(for: b, root: directory.root, cached: urlA)?.standardizedFileURL == urlB.standardizedFileURL)
        // 地址本来就对：直接用缓存，不额外查磁盘。
        #expect(ReviewWindow.resolvedPreviewURL(for: a, root: directory.root, cached: urlA) == urlA)
        // 文件已经不在了：不给地址，界面显示「无法预览」。
        try FileManager.default.removeItem(at: urlB)
        #expect(ReviewWindow.resolvedPreviewURL(for: b, root: directory.root, cached: nil) == nil)
        // 没有可访问的根目录：同样不给。
        #expect(ReviewWindow.resolvedPreviewURL(for: a, root: nil, cached: urlA) == nil)
    }

    @Test("偏好规则的扩展名输入：去掉 *.，拒绝多段、通配、逗号与空白")
    func preferenceRuleExtensionInputIsValidated() {
        #expect(PreferenceRuleInput.normalized("  *.PDF ") == "pdf")
        #expect(PreferenceRuleInput.normalized("...pdf...") == "pdf")
        #expect(PreferenceRuleInput.normalized("aar") == "aar")

        #expect(PreferenceRuleInput.extensionIssue("pdf") == nil)
        // 匹配只看最后一段：这些存下去永远不会命中，必须当场拒绝。
        #expect(PreferenceRuleInput.extensionIssue("tar.gz") != nil)
        #expect(PreferenceRuleInput.extensionIssue("pdf,docx") != nil)
        #expect(PreferenceRuleInput.extensionIssue("pdf docx") != nil)
        #expect(PreferenceRuleInput.extensionIssue("a/b") != nil)
        #expect(PreferenceRuleInput.extensionIssue("p*df") != nil)
        #expect(PreferenceRuleInput.extensionIssue("") == nil)
    }

    @Test("展开大文件夹按页增加行数，不会一次建出全部")
    func expansionPagesThroughLargeFolders() {
        #expect(WhereaboutsExpansion.collapsedCount == 3)
        #expect(WhereaboutsExpansion.nextLimit(current: 3, folderFileCount: 5_000) == 203)
        #expect(WhereaboutsExpansion.nextLimit(current: 203, folderFileCount: 5_000) == 403)
        // 不超过文件总数。
        #expect(WhereaboutsExpansion.nextLimit(current: 3, folderFileCount: 50) == 50)
        #expect(WhereaboutsExpansion.hasMore(current: 3, folderFileCount: 50))
        #expect(!WhereaboutsExpansion.hasMore(current: 50, folderFileCount: 50))
    }

    @Test("换了一批文件时动画视图的身份也换，不会沿用上一批的落地计数")
    func moveFlightIdentityChangesWithBatch() {
        let batchA = UUID()
        let batchB = UUID()
        let replay = UUID()

        let first = MoveFlightBehavior.identity(batchID: batchA, replayToken: replay)
        #expect(MoveFlightBehavior.identity(batchID: batchA, replayToken: replay) == first)
        #expect(MoveFlightBehavior.identity(batchID: batchB, replayToken: replay) != first, "新的一批必须重新播放")
        #expect(MoveFlightBehavior.identity(batchID: batchA, replayToken: UUID()) != first, "「再演示一次」也要重新播放")
    }
}
