import Foundation
import Testing
@testable import TidyMac

/// 一次授权整个个人文件夹的假访问层。
struct FakeHomeAccess: DevRootAccessing {
    let home: URL

    var hasHomeAccess: Bool { true }
    func grantedRoots() -> Set<DevRoot> { Set(DevRoot.allCases) }
    func beginHome() -> (url: URL, end: @Sendable () -> Void)? { (home, {}) }
    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? {
        BookmarkDevRootAccess.location(root, inHome: home).map { ($0, {}) }
    }
}

/// 测试与快照用的概览：假的个人文件夹、固定的磁盘容量、临时的保存位置。
@MainActor
func makeTestOverview(home: URL, homeAccess: Bool, scanDownloads: @escaping @MainActor () async -> Void = {},
                      simulators: Bool = false, artifacts: Bool = false) -> CleanupOverviewModel {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("tm-overview-\(UUID().uuidString)")
    let access: any DevRootAccessing = homeAccess ? FakeHomeAccess(home: home) : FakeDevRootAccess(home: home, granted: [])
    let dev = DevCleanupModel(
        access: access,
        mutator: FakeTrashMutator(trash: temp),
        logStore: DevCleanupLog(url: temp.appendingPathComponent("log.json")),
        runningApps: { [] },
        requestAccess: { _ in false },
        requestHome: { false }
    )
    let name = "TidyMacTests.overview.\(UUID().uuidString)"
    return CleanupOverviewModel(
        dev: dev,
        simulators: simulators ? SimulatorsModel(access: access, defaults: UserDefaults(suiteName: name + ".simulators")!,
                                                 logStore: DevCleanupLog(url: temp.appendingPathComponent("simulators-log.json")),
                                                 isSimulatorAppRunning: { false }) : nil,
        artifacts: artifacts ? ProjectArtifactsModel(access: access, mutator: FakeTrashMutator(trash: temp),
                                                    logStore: DevCleanupLog(url: temp.appendingPathComponent("artifacts-log.json"))) : nil,
        scanDownloads: scanDownloads,
        store: SpaceBreakdownStore(url: temp.appendingPathComponent("space.json")),
        defaults: UserDefaults(suiteName: name)!,
        now: { Date(timeIntervalSince1970: 1_800_000_000) },
        readCapacity: { DiskCapacity(total: 994_600_000_000, available: 227_600_000_000, purgeable: 12_000_000_000) }
    )
}

final class CallCounter: @unchecked Sendable {
    var count = 0
}

@Suite("概览：空间分布与可腾出空间")
struct SpaceOverviewTests {
    private func makeDir(_ home: URL, _ path: String) throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(path, isDirectory: true),
                                                withIntermediateDirectories: true)
    }

    private func makeHome() throws -> TestDirectory {
        let home = try TestDirectory()
        for path in ["Documents", ".npm", "Library/Containers/com.example", "Library/Group Containers/x",
                     "Library/Developer/CoreSimulator", "Library/Developer/Xcode", "Library/Caches/Homebrew",
                     "Library/Application Support/Cursor", "Library/Logs"] {
            try makeDir(home.root, path)
        }
        try Data(count: 10).write(to: home.root.appendingPathComponent("loose-file.txt"))
        try FileManager.default.createSymbolicLink(at: home.root.appendingPathComponent("Linked"),
                                                   withDestinationURL: home.root.appendingPathComponent("Documents"))
        return home
    }

    @Test("拆开 Library 和其中的大文件夹；别的 App 的数据不进去量；符号链接和普通文件不算")
    func planExpandsAndSkips() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let plan = SpaceAnalyzer().plan(home: home.root)
        #expect(Set(plan.measure) == [
            ".npm", "Documents",
            "Library/Developer/CoreSimulator", "Library/Developer/Xcode",
            "Library/Caches/Homebrew", "Library/Application Support/Cursor", "Library/Logs",
        ])
        #expect(Set(plan.unmeasured) == ["Library/Containers", "Library/Group Containers"])
        // 拆开的文件夹自己不再算一份：不会重复计算。
        #expect(!plan.measure.contains("Library"))
        #expect(!plan.measure.contains("Library/Developer"))
        #expect(!plan.measure.contains("Linked"))
    }

    @Test("量出的结果从大到小，总和就是各项之和；每量完一项回调一次")
    func measureSortsAndReports() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let sizes: [String: Int64] = ["Documents": 81, "Library/Developer/CoreSimulator": 161, ".npm": 15]
        var analyzer = SpaceAnalyzer()
        let root = home.root.standardizedFileURL.path
        analyzer.sizer = { url in
            let relative = String(url.standardizedFileURL.path.dropFirst(root.count + 1))
            return sizes[relative] ?? 1
        }
        let counter = CallCounter()
        let lock = NSLock()
        let result: SpaceBreakdown = analyzer.measure(
            home: home.root, now: Date(timeIntervalSince1970: 100),
            progress: { _ in lock.withLock { counter.count += 1 } }
        )
        let measured: [Int64] = result.items.map { $0.size }
        let expectedTotal: Int64 = 161 + 81 + 15 + 4
        #expect(result.items.first?.homeRelativePath == "Library/Developer/CoreSimulator")
        #expect(measured == measured.sorted(by: >))
        #expect(result.measuredTotal == expectedTotal)
        #expect(counter.count == result.items.count)
        let top: [String] = result.largest(2, atLeast: 10).map { $0.homeRelativePath }
        #expect(top == ["Library/Developer/CoreSimulator", "Documents"])
    }

    @Test("可腾出空间：默认勾选的算放心腾出，其余算要确认，只给建议的单算，受保护的永远不算")
    func reclaimableSummary() {
        func candidate(_ id: String, size: Int64, preselected: Bool) -> DevCandidate {
            DevCandidate(targetID: "npm.cache", root: .npm, homeRelativePath: id, owner: .npm, size: size,
                         modifiedAt: .distantPast, blockedBy: nil, isPreselected: preselected)
        }
        let report = DevCleanupReport(
            candidates: [candidate("a", size: 10, preselected: true), candidate("b", size: 5, preselected: false)],
            notices: [
                DevNotice(targetID: "simulator.devices", homeRelativePath: "Library/Developer/CoreSimulator/Devices",
                          owner: .simulator, size: 100, isProtected: false, command: "x"),
                DevNotice(targetID: "xcode.archives", homeRelativePath: "Library/Developer/Xcode/Archives",
                          owner: .xcode, size: 1_000, isProtected: true, command: nil),
                DevNotice(targetID: "simulator.testDevices", homeRelativePath: "Library/Developer/XCTestDevices",
                          owner: .simulator, size: nil, isProtected: false, command: "y"),
            ],
            scannedAt: .now
        )
        let summary = report.reclaimable
        #expect(summary == ReclaimableSummary(safe: 10, review: 5, advisory: 100))
        #expect((summary + ReclaimableSummary(safe: 1, review: 2, advisory: 3)).total == 121)
    }

    @Test("定时检查：关闭时永远不到点；每天、每周按间隔")
    func scheduleIsDue() {
        let last = Date(timeIntervalSince1970: 0)
        #expect(!CleanupCheckSchedule.off.isDue(last: last, now: last.addingTimeInterval(1e9)))
        #expect(!CleanupCheckSchedule.daily.isDue(last: last, now: last.addingTimeInterval(86_399)))
        #expect(CleanupCheckSchedule.daily.isDue(last: last, now: last.addingTimeInterval(86_400)))
        #expect(!CleanupCheckSchedule.weekly.isDue(last: last, now: last.addingTimeInterval(6 * 86_400)))
        #expect(CleanupCheckSchedule.weekly.isDue(last: .distantPast, now: last))
    }

    @Test("一次授权个人文件夹：下面的位置必须是真正的文件夹，符号链接和不存在的都不算")
    func homeLocationRejectsSymlinks() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let elsewhere = try TestDirectory(); defer { elsewhere.cleanup() }
        try makeDir(home.root, "Library")
        try FileManager.default.createSymbolicLink(at: home.root.appendingPathComponent(".npm"), withDestinationURL: elsewhere.root)
        #expect(BookmarkDevRootAccess.location(.library, inHome: home.root) != nil)
        #expect(BookmarkDevRootAccess.location(.npm, inHome: home.root) == nil)
        #expect(BookmarkDevRootAccess.location(.codex, inHome: home.root) == nil)
    }
}

@MainActor
@Suite("概览：自动检查与定时检查")
struct CleanupOverviewModelTests {
    private func makeOverview(home: URL, store: URL, defaults: UserDefaults, now: Date,
                              downloads: CallCounter, homeAccess: Bool = true) -> CleanupOverviewModel {
        let access: any DevRootAccessing = homeAccess
            ? FakeHomeAccess(home: home)
            : FakeDevRootAccess(home: home, granted: [])
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store),
            logStore: DevCleanupLog(url: store.appendingPathComponent("log.json")),
            runningApps: { [] },
            requestAccess: { _ in false },
            requestHome: { false }
        )
        return CleanupOverviewModel(
            dev: dev,
            scanDownloads: { downloads.count += 1 },
            store: SpaceBreakdownStore(url: store.appendingPathComponent("space.json")),
            defaults: defaults,
            now: { now },
            readCapacity: { DiskCapacity(total: 1_000, available: 200, purgeable: 0) }
        )
    }

    private func freshDefaults() -> UserDefaults {
        let name = "TidyMacTests.overview.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("打开概览就检查：扫描两页、记下时间、量空间分布并保存；十分钟内再打开不重复检查")
    func refreshesOnOpenAndSaves() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try FileManager.default.createDirectory(at: home.url("Documents"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4_096).write(to: home.url("Documents/a.bin"))
        let defaults = freshDefaults()
        let now = Date(timeIntervalSince1970: 1_000_000)
        let downloads = CallCounter()
        let overview = makeOverview(home: home.root, store: store.root, defaults: defaults, now: now, downloads: downloads)

        await overview.refreshIfStale()
        await overview.waitForBreakdown()
        #expect(downloads.count == 1)
        #expect(overview.lastCheckedAt == now)
        #expect(overview.capacity?.used == 800)
        #expect(overview.breakdown.items.map(\.homeRelativePath).contains("Documents"))
        #expect(SpaceBreakdownStore(url: store.root.appendingPathComponent("space.json")).load() == overview.breakdown)

        await overview.refreshIfStale()
        #expect(downloads.count == 1)
    }

    @Test("定时检查：到点才检查；关掉后不检查；没授权不检查")
    func scheduledCheck() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let defaults = freshDefaults()
        let past = Date(timeIntervalSince1970: 1_000_000)
        defaults.set(past, forKey: CleanupOverviewModel.lastCheckKey)
        let downloads = CallCounter()

        let soon = makeOverview(home: home.root, store: store.root, defaults: defaults,
                                now: past.addingTimeInterval(3_600), downloads: downloads)
        #expect(soon.schedule == .daily)
        await soon.runScheduledCheckIfDue()
        #expect(downloads.count == 0)

        let later = makeOverview(home: home.root, store: store.root, defaults: defaults,
                                 now: past.addingTimeInterval(2 * 86_400), downloads: downloads)
        later.schedule = .off
        await later.runScheduledCheckIfDue()
        #expect(downloads.count == 0)
        later.schedule = .daily
        await later.runScheduledCheckIfDue()
        await later.waitForBreakdown()
        #expect(downloads.count == 1)
        #expect(defaults.string(forKey: CleanupOverviewModel.scheduleKey) == "daily")

        let otherStore = try TestDirectory(); defer { otherStore.cleanup() }
        let unauthorized = makeOverview(home: home.root, store: otherStore.root, defaults: freshDefaults(),
                                        now: past, downloads: downloads, homeAccess: false)
        await unauthorized.runScheduledCheckIfDue()
        #expect(downloads.count == 1)
        #expect(unauthorized.breakdown == .empty)
    }

    @Test("授权个人文件夹被取消：什么都不检查")
    func cancelledGrantDoesNothing() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let downloads = CallCounter()
        let overview = makeOverview(home: home.root, store: store.root, defaults: freshDefaults(),
                                    now: .now, downloads: downloads, homeAccess: false)
        await overview.grantHome()
        #expect(downloads.count == 0)
        #expect(!overview.dev.hasHomeAccess)
    }
}

@MainActor
@Suite("主窗口：清理入口")
struct MainWindowRouterTests {
    @Test("菜单栏点「清理」：请求记下来，主窗口取走一次后清空")
    func requestIsTakenOnce() {
        let router = MainWindowRouter()
        #expect(router.takeCleanupRequest() == nil)
        router.showCleanup(.developer)
        #expect(router.takeCleanupRequest() == .developer)
        #expect(router.takeCleanupRequest() == nil)
        router.showCleanup()
        #expect(router.cleanupRequest == .overview)
    }
}
