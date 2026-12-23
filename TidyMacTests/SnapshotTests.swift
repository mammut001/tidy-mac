import AppKit
import Foundation
import SwiftUI
import Testing
@testable import TidyMac

/// 把界面渲染成 PNG，供人工查看版式。
///
/// 只在设置了环境变量 `TIDYMAC_SNAPSHOT_DIR` 时输出（xcodebuild 用 `TEST_RUNNER_` 前缀传入）；
/// 平时这些测试什么也不做，不影响速度。它不是像素比对，只是「亲眼看一下」的工具。
@MainActor
@Suite("界面快照（需设置 TIDYMAC_SNAPSHOT_DIR 才输出）")
struct SnapshotTests {
    private var outputDirectory: URL? {
        ProcessInfo.processInfo.environment["TIDYMAC_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func render<Content: View>(_ view: Content, name: String, width: CGFloat, height: CGFloat? = nil, dark: Bool = false) {
        guard let directory = outputDirectory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let wrapped = view
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
        let hosting = NSHostingView(rootView: wrapped)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height ?? 10)
        let fitted = height ?? max(hosting.fittingSize.height, 40)
        let size = NSSize(width: width, height: fitted)

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: directory.appendingPathComponent("\(name).png"))
        }
    }

    private func makeModel(_ settings: AppSettings) -> AppModel {
        AppModel(
            repository: InMemoryRepository(),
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
    }

    private func makeDevCleanup() -> DevCleanupModel {
        DevCleanupModel(
            access: FakeDevRootAccess(home: FileManager.default.temporaryDirectory, granted: []),
            logStore: DevCleanupLog(url: FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false },
            requestHome: { false }, revokeHome: {}
        )
    }

    private func populatedDirectory() throws -> TestDirectory {
        let directory = try TestDirectory(name: "snapshot-\(UUID().uuidString)")
        for name in ["Project_presentation_final_version.pptx", "Project_presentation_final_version 1.pptx",
                     "obs-studio-33.0.2-macos-apple.dmg", "batch3-all-files.zip", "lecture-recording.mp4",
                     "photo.png", "invoice_oct.pdf"] {
            try directory.writeFile(name, daysAgo: 30)
        }
        // 刚下载的：还要等。认不出类型的：不会动。
        try directory.writeFile("report-draft.pdf", daysAgo: 0)
        try directory.writeFile("notes.xyz123", daysAgo: 30)
        // 顶层文件夹与配套网页文件夹
        try FileManager.default.createDirectory(at: directory.url("SYS5170_peer_reviews"), withIntermediateDirectories: true)
        try directory.writeFile("SYS5170_peer_reviews/group1.docx", daysAgo: 2)
        try directory.writeFile("saved.html", contents: "<html>", daysAgo: 5)
        try FileManager.default.createDirectory(at: directory.url("saved_files"), withIntermediateDirectories: true)
        try directory.writeFile("saved_files/style.css", daysAgo: 5)
        return directory
    }

    @Test("菜单栏面板：未授权")
    func panelWithoutGrant() {
        let model = makeModel(.default)
        render(MenuBarPanel().environment(model), name: "panel-1-no-grant", width: 360)
    }

    @Test("菜单栏面板：授权后、还没选择是否自动整理")
    func panelAwaitingChoice() async throws {
        let directory = try populatedDirectory()
        defer { directory.cleanup() }
        let model = makeModel(.default)
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle()
        render(MenuBarPanel().environment(model), name: "panel-2-choice-card", width: 360)
        render(MenuBarPanel().environment(model), name: "panel-2-choice-card-dark", width: 360, dark: true)
    }

    @Test("菜单栏面板、设置、整理窗口：自动整理已开启")
    func enabledState() async throws {
        let directory = try populatedDirectory()
        defer { directory.cleanup() }
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = makeModel(settings)
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle()
        await model.addPreferenceRule(condition: .fileExtension("aar"), categoryID: FileKind.archives.categoryID)
        model.banner = nil
        render(MenuBarPanel().environment(model), name: "panel-3-enabled", width: 360)
        render(MenuBarPanel().environment(model), name: "panel-3-enabled-dark", width: 360, dark: true)
        let dev = makeDevCleanup()
        render(SettingsWindow().environment(model).environment(dev), name: "settings-general", width: 580, height: 600)
        render(SettingsWindow(initialTab: .preferences).environment(model).environment(dev), name: "settings-preferences", width: 580, height: 600)
        render(ReviewWindow().environment(model), name: "review-window", width: 1_000, height: 640)
        render(ReviewWindow(initialFilter: .folders).environment(model), name: "review-window-folders", width: 1_000, height: 640)
        render(HistoryWindow().environment(model), name: "history-window", width: 720, height: 420)

        // 文件去向：先「立即整理」一次，让地图、提示与「接下来」都有内容。
        await model.sortNowSkippingDelay()
        await model.waitUntilIdle(timeout: 10)
        try directory.writeFile("new-download.pdf", daysAgo: 0)
        model.startScan()
        await model.waitUntilIdle(timeout: 10)
        await model.refreshAutoSortPreview()
        model.banner = nil
        if let batch = model.lastMoveBatch {
            render(MoveToastView(batch: batch, rootURL: directory.root, startsFinished: true), name: "move-toast", width: 360)
            render(MoveToastView(batch: batch, rootURL: directory.root, startsFinished: true), name: "move-toast-dark", width: 360, dark: true)
        }
        render(WhereaboutsWindow().environment(model), name: "whereabouts-window", width: 620, height: 1_250)
        render(MenuBarPanel().environment(model), name: "panel-4-after-sort", width: 360)
    }

    @Test("菜单栏面板：已暂停")
    func pausedState() async throws {
        let directory = try populatedDirectory()
        defer { directory.cleanup() }
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = makeModel(settings)
        await model.authorize(url: directory.root)
        await model.setPaused(true)
        render(MenuBarPanel().environment(model), name: "panel-4-paused", width: 360)
    }

    @Test("执行结果提示条")
    func operationBanner() {
        let banner = AppModel.Banner(level: .info, text: "已归档 2 项。")
        render(BannerView(banner: banner) {}, name: "operation-banner", width: 520)
        render(BannerView(banner: banner) {}, name: "operation-banner-dark", width: 520, dark: true)
    }

    @Test("清理窗口：各类候选与敏感分组")
    func cleanupWindow() async throws {
        let directory = try TestDirectory(name: "snapshot-cleanup-\(UUID().uuidString)")
        defer { directory.cleanup() }
        func put(_ name: String, _ bytes: [UInt8], daysAgo: Double = 30) throws {
            let url = directory.root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(bytes).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)], ofItemAtPath: url.path)
        }
        try put("季度报告.pdf", Array(repeating: 1, count: 2_400_000))
        try put("季度报告 (1).pdf", Array(repeating: 1, count: 2_400_000))
        try put("Xcode-Helper-2.1.dmg", Array(repeating: 2, count: 48_000_000))
        try put("Safari-Ext.pkg", Array(repeating: 3, count: 5_000_000))
        try put("设计稿.zip", TestZip.make([("设计稿/a.png", Array(repeating: 4, count: 1_000))]))
        try put("设计稿/a.png", Array(repeating: 4, count: 1_000))
        try put("movie.mp4.crdownload", Array(repeating: 5, count: 900_000), daysAgo: 6)
        try put("空白.txt", [], daysAgo: 3)
        try put("护照扫描.pdf", Array(repeating: 6, count: 300_000))
        try put("护照扫描 (1).pdf", Array(repeating: 6, count: 300_000))

        let model = makeModel(.default)
        await model.authorize(url: directory.root)
        await model.scanForCleanup()
        let overview = makeTestOverview(home: directory.root, homeAccess: false)
        render(CleanupWindow(initialScope: .downloads).environment(model).environment(overview).environment(overview.dev),
               name: "cleanup-window", width: 760, height: 820)
        render(CleanupWindow(initialScope: .downloads).environment(model).environment(overview).environment(overview.dev),
               name: "cleanup-window-dark", width: 760, height: 820, dark: true)
    }

    @Test("清理窗口：概览")
    func cleanupOverview() async throws {
        let home = try TestDirectory(name: "snapshot-overview-\(UUID().uuidString)")
        defer { home.cleanup() }
        func folder(_ path: String, daysAgo: Double, bytes: Int) throws {
            let url = home.root.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let file = url.appendingPathComponent("data.bin")
            try Data(repeating: 1, count: bytes).write(to: file)
            let date = Date().addingTimeInterval(-daysAgo * 86_400)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        try folder("Library/Developer/Xcode/DerivedData/TidyMac-abcdef", daysAgo: 12, bytes: 3_000_000)
        try folder("Library/Developer/Xcode/iOS DeviceSupport/iPhone15,2 17.4 (21E213)", daysAgo: 200, bytes: 9_000_000)
        try folder("Library/Developer/Xcode/iOS DeviceSupport/iPhone16,1 18.1 (22B83)", daysAgo: 10, bytes: 9_000_000)
        try folder("Library/Caches/Homebrew", daysAgo: 4, bytes: 2_000_000)
        try folder(".cache/uv", daysAgo: 4, bytes: 5_000_000)
        try folder("Library/Developer/CoreSimulator/Devices/UDID", daysAgo: 2, bytes: 8_000_000)
        try folder("Documents/项目", daysAgo: 2, bytes: 6_000_000)
        let model = makeModel(.default)
        let overview = makeTestOverview(home: home.root, homeAccess: true)
        await overview.check(remeasure: true)
        await overview.dev.waitForNoticeSizes()
        await overview.waitForBreakdown()
        // 快照里的文件都很小：把门槛之下的也显示出来要换个口径，这里只检查有内容。
        #expect(!overview.breakdown.items.isEmpty)
        render(CleanupWindow().environment(model).environment(overview).environment(overview.dev),
               name: "cleanup-overview", width: 760, height: 900)
        render(CleanupWindow().environment(model).environment(overview).environment(overview.dev),
               name: "cleanup-overview-dark", width: 760, height: 900, dark: true)
        render(ReviewWindow(initialCleanup: .overview).environment(model).environment(overview).environment(overview.dev),
               name: "main-window-cleanup", width: 1_100, height: 900)
        let unauthorized = makeTestOverview(home: home.root, homeAccess: false)
        render(CleanupWindow().environment(model).environment(unauthorized).environment(unauthorized.dev),
               name: "cleanup-overview-unauthorized", width: 760, height: 700)
    }

    @Test("清理建议项：确认窗口和结果窗口")
    func reclaimBatchSheets() async {
        let groups: [ReclaimBatchModel.Group] = [
            .init(source: .developer, items: [.init(id: "a", name: "Xcode 派生数据", path: "~/Library/Developer/Xcode/DerivedData", size: 12_000_000_000),
                                              .init(id: "b", name: "npm 缓存", path: "~/.npm", size: 2_000_000_000)]),
            .init(source: .buildArtifacts, items: [.init(id: "c", name: "demo › target", path: "~/demo/target", size: 5_000_000_000)]),
            .init(source: .tempFiles, items: [.init(id: "d", name: "gaokao-mobile-ci.jyV1TU", path: "/tmp/x", size: 300_000_000)]),
            .init(source: .downloads, items: [.init(id: "e", name: "Xcode.xip", path: "~/Downloads/Xcode.xip", size: 3_000_000_000)]),
        ]
        let model = ReclaimBatchModel(groups: groups, terminalOnlySize: 8_000_000_000, diskLow: true,
                                      run: { _, ids, _ in ReclaimSourceOutcome(moved: ids.count, size: 1_000_000_000, skipped: 1) })
        render(ReclaimBatchSheet(batch: model), name: "reclaim-batch-review", width: 520)
        await model.start()
        render(ReclaimBatchSheet(batch: model), name: "reclaim-batch-result", width: 520)
    }

    @Test("清理窗口：开发者空间")
    func developerCleanup() async throws {
        let home = try TestDirectory(name: "snapshot-dev-\(UUID().uuidString)")
        defer { home.cleanup() }
        func folder(_ path: String, daysAgo: Double, bytes: Int) throws {
            let url = home.root.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let file = url.appendingPathComponent("data.bin")
            try Data(repeating: 1, count: bytes).write(to: file)
            let date = Date().addingTimeInterval(-daysAgo * 86_400)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        try folder("Library/Developer/Xcode/DerivedData/TidyMac-abcdef", daysAgo: 12, bytes: 3_000_000)
        try folder("Library/Developer/Xcode/DerivedData/Kanjo-ghijkl", daysAgo: 1, bytes: 1_200_000)
        try folder("Library/Developer/Xcode/iOS DeviceSupport/iPhone15,2 17.4 (21E213)", daysAgo: 200, bytes: 9_000_000)
        try folder("Library/Developer/Xcode/iOS DeviceSupport/iPhone16,1 18.1 (22B83)", daysAgo: 10, bytes: 9_000_000)
        try folder("Library/Caches/Homebrew", daysAgo: 4, bytes: 2_000_000)
        try folder("Library/Caches/Yarn", daysAgo: 4, bytes: 1_000_000)
        try folder(".cache/uv", daysAgo: 4, bytes: 5_000_000)
        try folder("Library/Application Support/Claude/Cache", daysAgo: 2, bytes: 1_500_000)
        try folder("Library/Application Support/Claude/Code Cache", daysAgo: 2, bytes: 500_000)
        try folder("Library/Application Support/Antigravity/Partitions/hub-browser-55d7c036/Cache", daysAgo: 2, bytes: 2_500_000)
        try folder("Library/Application Support/Cursor/CachedData/0c32194e3fb5ffaced9fb36430b860ec301e1fc0", daysAgo: 40, bytes: 800_000)
        try folder("Library/Application Support/Cursor/CachedData/f0df777c412b670d09e3eaf214967d779e67c080", daysAgo: 0.1, bytes: 800_000)
        try folder(".npm/_npx/04c93779852ad6b7", daysAgo: 20, bytes: 1_300_000)
        try folder(".android/avd/Medium_Phone.avd", daysAgo: 30, bytes: 4_000_000)
        try folder("Library/Developer/CoreSimulator/Devices/UDID", daysAgo: 2, bytes: 8_000_000)
        try folder("Library/Developer/XCTestDevices/UDID", daysAgo: 2, bytes: 6_000_000)
        try folder(".cache/huggingface/hub", daysAgo: 2, bytes: 7_000_000)
        let trash = try TestDirectory(name: "snapshot-dev-trash-\(UUID().uuidString)")
        defer { trash.cleanup() }
        let dev = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: [.library, .dotCache, .npm, .android]),
            mutator: FakeTrashMutator(trash: trash.root),
            logStore: DevCleanupLog(url: trash.root.appendingPathComponent("log.json")),
            runningApps: { ["com.anthropic.claudefordesktop"] }, buildRunning: { false },
            requestAccess: { _ in false }
        )
        await dev.scan()
        await dev.waitForNoticeSizes()
        render(DeveloperCleanupView().environment(dev), name: "cleanup-developer", width: 760, height: 1_100)
        render(DeveloperCleanupView().environment(dev), name: "cleanup-developer-dark", width: 760, height: 1_100, dark: true)
    }

    @Test("清理：AI 会话")
    func agentSessions() async throws {
        let home = try TestDirectory(name: "snapshot-sessions-\(UUID().uuidString)")
        defer { home.cleanup() }
        func session(_ path: String, title: String, prompts: [String], tokens: Int, daysAgo: Double, padding: Int) throws {
            var lines = [#"{"type":"user","cwd":"/Users/me/Projects/Dogether","timestamp":"2026-11-01T10:00:00.000Z","message":{"role":"user","content":"\#(prompts[0])"}}"#]
            for prompt in prompts.dropFirst() {
                lines.append(#"{"type":"user","message":{"role":"user","content":"\#(prompt)"}}"#)
            }
            lines.append(#"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"好"}],"usage":{"input_tokens":\#(tokens),"output_tokens":10}}}"#)
            lines.append(#"{"type":"custom-title","customTitle":"\#(title)"}"#)
            lines.append(#"{"pad":""# + String(repeating: "x", count: padding) + #""}"#)
            let url = home.root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)], ofItemAtPath: url.path)
        }
        try session(".claude/projects/-Users-me-Dogether/11111111-2222-3333-4444-555555555555.jsonl",
                    title: "App Store 上线规划", prompts: ["帮我把 App 提交到 App Store", "截图尺寸不对", "再看看审核被拒的原因"],
                    tokens: 2_400_000, daysAgo: 45, padding: 400_000)
        try session(".claude/projects/-Users-me-TidyMac/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl",
                    title: "清理功能：开发者空间", prompts: ["开始做第二阶段开发工具缓存清理"], tokens: 900_000, daysAgo: 0, padding: 200_000)
        try session(".codex/sessions/2026/10/12/rollout-2026-10-12T01-37-52-x.jsonl",
                    title: "修一下登录页", prompts: ["修一下登录页"], tokens: 120_000, daysAgo: 12, padding: 100_000)
        let model = makeModel(.default)
        let overview = makeTestOverview(home: home.root, homeAccess: true)
        let sessions = AgentSessionsModel(access: FakeHomeAccess(home: home.root),
                                          logStore: AgentSessionLog(url: home.root.appendingPathComponent("log.json")), cache: nil)
        await sessions.scan()
        #expect(sessions.report.sessions.count == 3)
        render(ReviewWindow(initialCleanup: .aiSessions).environment(model).environment(overview)
                .environment(overview.dev).environment(sessions),
               name: "cleanup-ai-sessions", width: 1_100, height: 760)
    }

    @Test("清理：AI 会话记录")
    func agentSessionHistory() {
        let entries = [
            AgentSessionLogEntry(
                id: UUID(), at: Date(timeIntervalSince1970: 1_798_000_000), agent: .codex,
                sessionID: "rollout-1", title: "App Store 上线规划", project: "TidyMac",
                prompts: 61, replies: 54, tokens: 1_500_000, size: 21_000, trashPaths: [],
                countsKnown: true
            ),
            AgentSessionLogEntry(
                id: UUID(), at: Date(timeIntervalSince1970: 1_797_000_000), agent: .claudeCode,
                sessionID: "archive-2", title: nil, project: nil,
                prompts: 0, replies: 0, tokens: 0, size: 32_000, trashPaths: [], wasPartial: true,
                unmovedPaths: [".claude/file-history/archive-2", ".claude/projects/-Users-me-TidyMac/archive-2"]
            )
        ]
        render(AgentSessionHistoryView(entries: entries), name: "cleanup-ai-session-history", width: 600, height: 430)
        render(AgentSessionHistoryView(entries: entries, issue: "部分清理记录尚未保存。请在退出应用前重试。"),
               name: "cleanup-ai-session-history-unsaved", width: 600, height: 430)
    }

    @Test("清理：模拟器、项目构建产物")
    func cleanupSimulatorsAndArtifacts() async throws {
        let home = try TestDirectory(name: "snapshot-sim-\(UUID().uuidString)")
        defer { home.cleanup() }
        let now = Date()
        func device(_ base: String, _ index: Int, name: String, state: Int = 1, daysAgo: Double?, bytes: Int) throws {
            let udid = String(format: "%08X-AAAA-BBBB-CCCC-DDDDDDDDDDDD", index)
            let folder = home.root.appendingPathComponent(base + "/" + udid)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("data"), withIntermediateDirectories: true)
            try Data(count: bytes).write(to: folder.appendingPathComponent("data/blob"))
            var info: [String: Any] = ["name": name, "runtime": "com.apple.CoreSimulator.SimRuntime.iOS-27-0", "state": state]
            if let daysAgo { info["lastUsedAt"] = now.addingTimeInterval(-daysAgo * 86_400) }
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: folder.appendingPathComponent("device.plist"))
        }
        try device(SimulatorScanner.devicesPath, 1, name: "iPhone 18 Pro", daysAgo: 2, bytes: 900_000)
        try device(SimulatorScanner.devicesPath, 2, name: "iPhone Air", daysAgo: 42, bytes: 600_000)
        try device(SimulatorScanner.devicesPath, 3, name: "iPhone 17 Pro", state: 3, daysAgo: 0, bytes: 500_000)
        try device(SimulatorScanner.devicesPath, 4, name: "Dogether Demo A", daysAgo: 20, bytes: 400_000)
        try device(SimulatorScanner.devicesPath, 5, name: "iPad mini (A17 Pro)", daysAgo: nil, bytes: 20_000)
        for index in 10..<14 { try device(SimulatorScanner.testClonesPath, index, name: "Clone", daysAgo: 1, bytes: 300_000) }

        func artifact(_ project: String, _ relative: String, marker: String, daysAgo: Double, bytes: Int) throws {
            let root = home.root.appendingPathComponent("Documents/GitHub/" + project)
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try "x".write(to: url.deletingLastPathComponent().appendingPathComponent(marker), atomically: true, encoding: .utf8)
            try Data(count: bytes).write(to: url.appendingPathComponent("blob"))
            let date = now.addingTimeInterval(-daysAgo * 86_400)
            for path in [url.appendingPathComponent("blob").path, url.path] {
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
            }
        }
        try artifact("pipi-shrimp-agent", "src-tauri/target", marker: "Cargo.toml", daysAgo: 1, bytes: 1_200_000)
        try artifact("reussir-en-francais", ".next", marker: "package.json", daysAgo: 25, bytes: 700_000)
        try artifact("tcf-canada", "node_modules", marker: "package.json", daysAgo: 40, bytes: 500_000)
        try artifact("tokei", "Tokei/.build", marker: "Package.swift", daysAgo: 6, bytes: 300_000)

        let model = makeModel(.default)
        let overview = makeTestOverview(home: home.root, homeAccess: true, simulators: true, artifacts: true)
        await overview.simulators?.scan()
        await overview.artifacts?.scan()
        #expect(overview.simulators?.devices.count == 5)
        #expect(overview.artifacts?.items.count == 4)
        render(ReviewWindow(initialCleanup: .simulators).environment(model).environment(overview).environment(overview.dev),
               name: "cleanup-simulators", width: 1_100, height: 720)
        render(ReviewWindow(initialCleanup: .buildArtifacts).environment(model).environment(overview).environment(overview.dev),
               name: "cleanup-build-artifacts", width: 1_100, height: 720)
        render(CleanupWindow(initialScope: .overview).environment(model).environment(overview).environment(overview.dev),
               name: "cleanup-overview-with-simulators", width: 760, height: 1_000)
    }

    @Test("使用说明")
    func gettingStarted() {
        render(GettingStartedView(), name: "help", width: 580, height: 1_200)
    }

    @Test("应用内目录选择窗口：未授权与已授权两种状态")
    func organizeFolderPicker() throws {
        let home = try TestDirectory(name: "snapshot-picker-\(UUID().uuidString)")
        defer { home.cleanup() }
        for folder in ["Downloads", "Desktop", "Documents", "Projects", "Pictures", "Movies"] {
            try FileManager.default.createDirectory(
                at: home.root.appendingPathComponent(folder, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let needsHomePicker = OrganizeFolderPickerModel(
            homeAccess: NeverHomeDevRootAccess(),
            currentGrantPath: nil,
            requestHome: { false },
            authorizeFolder: { _ in false },
            isBusy: { false },
            consentText: { _ in "Tidy Mac 只读取顶层文件；移动任何文件前都会先问你。" }
        )
        render(OrganizeFolderPickerView(picker: needsHomePicker), name: "organize-picker-needs-home", width: OrganizeFolderPickerView.preferredWidth)

        let choosingPicker = OrganizeFolderPickerModel(
            homeAccess: FakeHomeAccess(home: home.root),
            currentGrantPath: home.root.resolvingSymlinksInPath().appendingPathComponent("Downloads").path,
            requestHome: { false },
            authorizeFolder: { _ in true },
            isBusy: { false },
            consentText: { _ in "Tidy Mac 只读取顶层文件；移动任何文件前都会先问你。" }
        )
        render(OrganizeFolderPickerView(picker: choosingPicker), name: "organize-picker-choosing", width: OrganizeFolderPickerView.preferredWidth)
    }

    @Test("清理与文件去向的新状态快照：未授权选择按钮、概览未授权临时文件")
    func newCleanupStateSnapshots() throws {
        let home = try TestDirectory(name: "snapshot-new-states-\(UUID().uuidString)")
        defer { home.cleanup() }
        let store = try TestDirectory(name: "snapshot-new-states-store-\(UUID().uuidString)")
        defer { store.cleanup() }
        let model = makeModel(.default)
        let dev = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: []),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false }, requestHome: { false }
        )
        let tempFiles = TempFilesModel(
            access: GrantingTempAccessEmpty(),
            requestAccess: { _ in false },
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("temp.json"))
        )
        let overview = CleanupOverviewModel(
            dev: dev,
            tempFiles: tempFiles,
            scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: UserDefaults(suiteName: "TidyMacTests.snap.\(UUID().uuidString)")!,
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            readCapacity: { DiskCapacity(total: 994_600_000_000, available: 227_600_000_000, purgeable: 0) },
            isSystemBusy: { false }
        )
        render(CleanupWindow(initialScope: .downloads).environment(model).environment(overview).environment(dev),
               name: "cleanup-downloads-no-grant", width: 700, height: 540)
        render(WhereaboutsWindow().environment(model),
               name: "whereabouts-no-grant", width: 640, height: 560)
        render(CleanupWindow(initialScope: .overview).environment(model).environment(overview).environment(dev),
               name: "cleanup-overview-temp-unauthorized", width: 760, height: 740)
        render(MenuBarPanel().environment(model).environment(dev).environment(overview),
               name: "panel-with-overview", width: 360)
    }
}

private struct GrantingTempAccessEmpty: TempRootAccessing {
    func grantedRoots() -> Set<TempRoot> { [] }
    func begin(_ root: TempRoot) -> (url: URL, end: @Sendable () -> Void)? { nil }
}
