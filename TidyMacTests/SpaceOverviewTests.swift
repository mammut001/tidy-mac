import Darwin
import Foundation
import AppKit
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
func makeTestOverview(home: URL, homeAccess: Bool, scanDownloads: @escaping @MainActor (TaskPriority) async -> Void = { _ in },
                      simulators: Bool = false, artifacts: Bool = false) -> CleanupOverviewModel {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("tm-overview-\(UUID().uuidString)")
    let access: any DevRootAccessing = homeAccess ? FakeHomeAccess(home: home) : FakeDevRootAccess(home: home, granted: [])
    let dev = DevCleanupModel(
        access: access,
        mutator: FakeTrashMutator(trash: temp),
        logStore: DevCleanupLog(url: temp.appendingPathComponent("log.json")),
        runningApps: { [] }, buildRunning: { false },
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
        readCapacity: { DiskCapacity(total: 994_600_000_000, available: 227_600_000_000, purgeable: 12_000_000_000) },
        isSystemBusy: { false }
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
                     "Library/Application Support/Cursor", "Library/Logs", ".Trash"] {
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
        // 规则 5：废纸篓不进去量（沙盒里列不出内容，量出来是 0），由清理记录估计。
        #expect(Set(plan.unmeasured) == ["Library/Containers", "Library/Group Containers", ".Trash"])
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
        analyzer.sizer = { url, _ in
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

    @Test("空间测量：探测目录是否没权限时关闭占位项自动下载，结束后恢复原策略")
    func measureDisablesDatalessMaterializationDuringListingProbe() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try makeDir(home.root, "Documents")
        try Data(repeating: 1, count: 4_096).write(to: home.url("Documents/a.bin"))

        final class PolicyLog: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [Int32] = []
            func append(_ value: Int32) { lock.withLock { storage.append(value) } }
            var values: [Int32] { lock.withLock { storage } }
        }
        let probePolicies = PolicyLog()
        let sizerPolicies = PolicyLog()
        var analyzer = SpaceAnalyzer()
        analyzer.maxParallel = 1
        analyzer.isPermissionDeniedListing = { url in
            probePolicies.append(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD))
            return FileInspection.isPermissionDeniedListing(at: url)
        }
        analyzer.sizer = { _, _ in
            sizerPolicies.append(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD))
            return 4_096
        }

        let breakdown = analyzer.measure(home: home.root, now: Date(timeIntervalSince1970: 100))
        #expect(breakdown.items.map(\.homeRelativePath) == ["Documents"])
        #expect(!probePolicies.values.isEmpty)
        #expect(probePolicies.values.allSatisfy { $0 == IOPOL_MATERIALIZE_DATALESS_FILES_OFF })
        #expect(!sizerPolicies.values.isEmpty)
        #expect(sizerPolicies.values.allSatisfy { $0 != IOPOL_MATERIALIZE_DATALESS_FILES_OFF })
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
                              downloads: CallCounter, homeAccess: Bool = true,
                              busy: BusyFlag = BusyFlag(),
                              paused: BusyFlag = BusyFlag(),
                              probeTrash: @escaping @Sendable (String) -> Bool? = { TrashEstimate.probeTrashPath($0) })
        -> CleanupOverviewModel {
        let access: any DevRootAccessing = homeAccess
            ? FakeHomeAccess(home: home)
            : FakeDevRootAccess(home: home, granted: [])
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store),
            logStore: DevCleanupLog(url: store.appendingPathComponent("log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false },
            requestHome: { false }
        )
        return CleanupOverviewModel(
            dev: dev,
            scanDownloads: { _ in downloads.count += 1 },
            store: SpaceBreakdownStore(url: store.appendingPathComponent("space.json")),
            defaults: defaults,
            now: { now },
            readCapacity: { DiskCapacity(total: 1_000, available: 200, purgeable: 0) },
            isSystemBusy: { busy.value },
            isPaused: { paused.value },
            probeTrash: probeTrash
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

    @Test("刚启动时即使上次检查不久也要检查一次：各页结果只在内存里，不检查概览就是 0")
    func checksOnceAfterLaunchEvenIfRecent() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let defaults = freshDefaults()
        let now = Date(timeIntervalSince1970: 2_000_000)
        defaults.set(now.addingTimeInterval(-60), forKey: CleanupOverviewModel.lastCheckKey)
        let downloads = CallCounter()
        let overview = makeOverview(home: home.root, store: store.root, defaults: defaults, now: now, downloads: downloads)
        await overview.refreshIfStale()
        await overview.waitForBreakdown()
        #expect(downloads.count == 1)
        await overview.refreshIfStale()
        #expect(downloads.count == 1, "这次启动已经检查过、又不久：不再检查")
    }

    /// 可以先只授权单个位置、之后才授权整个个人文件夹的假访问层（模拟在设置里补授权）。
    private final class LateHomeAccess: DevRootAccessing, @unchecked Sendable {
        let home: URL
        private let lock = NSLock()
        private var homeGranted = false

        init(home: URL) { self.home = home }

        func grantHome() { lock.withLock { homeGranted = true } }
        func revokeHome() { lock.withLock { homeGranted = false } }

        var hasHomeAccess: Bool { lock.withLock { homeGranted } }
        func grantedRoots() -> Set<DevRoot> {
            lock.withLock { homeGranted ? Set(DevRoot.allCases) : [.library] }
        }
        func beginHome() -> (url: URL, end: @Sendable () -> Void)? {
            lock.withLock { homeGranted } ? (home, {}) : nil
        }
        func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? {
            guard grantedRoots().contains(root) else { return nil }
            return (home.appendingPathComponent(root.homeRelativePath, isDirectory: true), {})
        }
        func invalidateCache() {}
    }

    @Test("先检查、之后才授权个人文件夹：回到概览要重新检查，不能拿没有授权的旧结果当作刚检查过")
    func grantHomeAfterCheckTriggersRecheck() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try FileManager.default.createDirectory(at: home.url("Library/Developer/Xcode/DerivedData/Old-abc"),
                                                withIntermediateDirectories: true)
        try Data(count: 100).write(to: home.url("Library/Developer/Xcode/DerivedData/Old-abc/data.bin"))
        try FileManager.default.createDirectory(at: home.url("Documents/GitHub/app/.git/worktrees"),
                                                withIntermediateDirectories: true)
        try "{}".write(to: home.url("Documents/GitHub/app/package.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: home.url("Documents/GitHub/app/node_modules"),
                                                withIntermediateDirectories: true)
        try Data(count: 100).write(to: home.url("Documents/GitHub/app/node_modules/a.bin"))
        let defaults = freshDefaults()
        let now = Date(timeIntervalSince1970: 3_000_000)
        let downloads = CallCounter()
        // 只授权了 ~/Library（升级上来的老用户）：第一次检查看不到构建产物、AI 会话、工作树和模拟器。
        let access = LateHomeAccess(home: home.root)
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.root.appendingPathComponent("log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false },
            requestHome: { access.grantHome(); return true }
        )
        let artifacts = ProjectArtifactsModel(access: access, mutator: FakeTrashMutator(trash: store.root),
                                              logStore: DevCleanupLog(url: store.root.appendingPathComponent("art.json")))
        let overview = CleanupOverviewModel(
            dev: dev,
            worktrees: WorktreesModel(access: access),
            artifacts: artifacts,
            scanDownloads: { _ in downloads.count += 1 },
            store: SpaceBreakdownStore(url: store.root.appendingPathComponent("space.json")),
            defaults: defaults,
            now: { now },
            readCapacity: { nil },
            isSystemBusy: { false }
        )
        await overview.refreshIfStale()
        await overview.waitForBreakdown()
        #expect(downloads.count == 1)
        #expect(overview.lastCheckedAt == now)
        #expect(!overview.lastCheckHadHomeAccess)
        #expect(artifacts.scannedAt == .distantPast, "没有个人文件夹授权时构建产物扫不了")

        // 在设置或选择窗口里补授权了个人文件夹（走真实入口；它只重扫开发者空间）。
        #expect(await dev.grantHome())
        #expect(dev.hasHomeAccess)
        #expect(artifacts.scannedAt == .distantPast, "授权入口只扫开发者空间，构建产物还要等概览检查")
        // 十分钟内回到概览（同一时刻）：必须重新检查，不能拿没有授权的旧结果当作刚检查过。
        await overview.refreshIfStale()
        await overview.waitForBreakdown()
        #expect(overview.lastCheckHadHomeAccess)
        #expect(artifacts.scannedAt != .distantPast, "授权之后必须真的扫一次构建产物")
        #expect(!artifacts.items.isEmpty)
        #expect(downloads.count == 2)
        // 已经是带授权的检查了：十分钟内再回来不重复检查。
        await overview.refreshIfStale()
        #expect(downloads.count == 2)
    }

    @Test("概览授权个人文件夹时并发触发 refreshIfStale：只跑一次带授权的完整检查")
    func grantHomeAndConcurrentRefreshRunSingleCheck() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let defaults = freshDefaults()
        let now = Date(timeIntervalSince1970: 3_100_000)
        let downloads = CallCounter()
        let access = LateHomeAccess(home: home.root)
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.root.appendingPathComponent("log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false },
            requestHome: { access.grantHome(); return true }
        )
        var enteredSecondScan = false
        var secondScanEntered: CheckedContinuation<Void, Never>?
        var resumeSecondScan: CheckedContinuation<Void, Never>?
        var overviewRef: CleanupOverviewModel?
        let overview = CleanupOverviewModel(
            dev: dev,
            scanDownloads: { _ in
                downloads.count += 1
                if downloads.count == 2 {
                    enteredSecondScan = true
                    secondScanEntered?.resume()
                    secondScanEntered = nil
                    await withCheckedContinuation { resumeSecondScan = $0 }
                }
            },
            store: SpaceBreakdownStore(url: store.root.appendingPathComponent("space.json")),
            defaults: defaults,
            now: { now },
            readCapacity: { nil },
            isSystemBusy: { false }
        )
        overviewRef = overview
        // 先跑一次无授权检查，使授权后 authorizationChanged 为 true。
        await overview.refreshIfStale()
        await overview.waitForBreakdown()
        #expect(downloads.count == 1)
        #expect(!overview.lastCheckHadHomeAccess)

        // 模拟视图 .task(id: dev.hasHomeAccess)：授权状态一翻转就并发触发 refreshIfStale。
        var refreshTask: Task<Void, Never>?
        dev.onHomeGranted = {
            refreshTask = Task { await overviewRef?.refreshIfStale() }
        }
        let grantTask = Task { await overview.grantHome() }
        if !enteredSecondScan {
            await withCheckedContinuation { secondScanEntered = $0 }
        }
        // 让并发的 refreshIfStale（以及旧代码里的 grantHome 后续 check）都跑到 checkGate.acquire。
        await Task.yield()
        await Task.yield()
        resumeSecondScan?.resume()
        await grantTask.value
        await refreshTask?.value
        await overview.waitForBreakdown()

        #expect(dev.hasHomeAccess)
        #expect(overview.lastCheckHadHomeAccess)
        #expect(downloads.count == 2, "授权后只应跑一次完整检查，而不是两次")
    }

    @Test("概览：移除并重新授权个人文件夹后，十分钟内回到概览会重新检查其他页")
    func revokeAndRegrantHomeRefreshesOtherPagesWithinFreshness() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try FileManager.default.createDirectory(at: home.url("Documents/GitHub/app/.git"),
                                                withIntermediateDirectories: true)
        try "{}".write(to: home.url("Documents/GitHub/app/package.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: home.url("Documents/GitHub/app/node_modules"),
                                                withIntermediateDirectories: true)
        try Data(count: 100).write(to: home.url("Documents/GitHub/app/node_modules/a.bin"))
        let defaults = freshDefaults()
        let now = Date(timeIntervalSince1970: 3_200_000)
        let downloads = CallCounter()
        let access = LateHomeAccess(home: home.root)
        access.grantHome()
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.root.appendingPathComponent("log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false },
            requestHome: { access.grantHome(); return true },
            revokeHome: { access.revokeHome() }
        )
        let worktrees = WorktreesModel(access: access)
        let artifacts = ProjectArtifactsModel(access: access, mutator: FakeTrashMutator(trash: store.root),
                                              logStore: DevCleanupLog(url: store.root.appendingPathComponent("art.json")))
        let overview = CleanupOverviewModel(
            dev: dev,
            worktrees: worktrees,
            artifacts: artifacts,
            scanDownloads: { _ in downloads.count += 1 },
            store: SpaceBreakdownStore(url: store.root.appendingPathComponent("space.json")),
            defaults: defaults,
            now: { now },
            readCapacity: { nil },
            isSystemBusy: { false }
        )
        dev.onHomeRevoked = { [weak worktrees, weak artifacts, weak overview] in
            worktrees?.clearResults()
            artifacts?.clearResults()
            overview?.homeAccessRevoked()
        }

        // 先做一次带授权的完整检查。
        await overview.refreshIfStale()
        await overview.waitForBreakdown()
        #expect(overview.lastCheckHadHomeAccess)
        #expect(overview.lastCheckedAt == now)
        #expect(artifacts.scannedAt != .distantPast)
        #expect(!artifacts.items.isEmpty)
        #expect(worktrees.scannedAt != .distantPast)
        #expect(downloads.count == 1)

        // 移除授权：清空其他页结果，概览不再算带授权检查，但不改 lastCheckedAt。
        #expect(dev.revokeHome())
        #expect(!overview.lastCheckHadHomeAccess)
        #expect(overview.lastCheckedAt == now)
        #expect(artifacts.scannedAt == .distantPast)
        #expect(worktrees.scannedAt == .distantPast)

        // 没授权、还在十分钟内：不重复检查。
        await overview.refreshIfStale()
        #expect(downloads.count == 1)

        // 从设置／开发者页重新授权（只重扫开发者空间），十分钟内回到概览必须重新检查其他页。
        #expect(await dev.grantHome())
        #expect(artifacts.scannedAt == .distantPast)
        await overview.refreshIfStale()
        await overview.waitForBreakdown()
        #expect(overview.lastCheckHadHomeAccess)
        #expect(artifacts.scannedAt != .distantPast)
        #expect(!artifacts.items.isEmpty)
        #expect(worktrees.scannedAt != .distantPast)
        #expect(downloads.count == 2)
    }

    @Test("概览：检查进行中移除个人文件夹授权，该次检查完成后不算带授权")
    func revokeDuringCheckInvalidatesAuthorizedFlag() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try FileManager.default.createDirectory(at: home.url("Documents/GitHub/app/.git"),
                                                withIntermediateDirectories: true)
        try "{}".write(to: home.url("Documents/GitHub/app/package.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: home.url("Documents/GitHub/app/node_modules"),
                                                withIntermediateDirectories: true)
        try Data(count: 100).write(to: home.url("Documents/GitHub/app/node_modules/a.bin"))
        let defaults = freshDefaults()
        let now = Date(timeIntervalSince1970: 3_300_000)
        let downloads = CallCounter()
        let access = LateHomeAccess(home: home.root)
        access.grantHome()
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.root.appendingPathComponent("log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false },
            requestHome: { access.grantHome(); return true },
            revokeHome: { access.revokeHome() }
        )
        let artifacts = ProjectArtifactsModel(access: access, mutator: FakeTrashMutator(trash: store.root),
                                              logStore: DevCleanupLog(url: store.root.appendingPathComponent("art.json")))
        var enteredDownloads: CheckedContinuation<Void, Never>?
        var resumeDownloads: CheckedContinuation<Void, Never>?
        var pausedOnce = false
        let overview = CleanupOverviewModel(
            dev: dev,
            artifacts: artifacts,
            scanDownloads: { _ in
                downloads.count += 1
                if !pausedOnce {
                    pausedOnce = true
                    enteredDownloads?.resume()
                    enteredDownloads = nil
                    await withCheckedContinuation { resumeDownloads = $0 }
                }
            },
            store: SpaceBreakdownStore(url: store.root.appendingPathComponent("space.json")),
            defaults: defaults,
            now: { now },
            readCapacity: { nil },
            isSystemBusy: { false }
        )
        dev.onHomeRevoked = { [weak artifacts, weak overview] in
            artifacts?.clearResults()
            overview?.homeAccessRevoked()
        }

        let checkTask = Task { await overview.check() }
        if !pausedOnce {
            await withCheckedContinuation { enteredDownloads = $0 }
        }
        #expect(dev.revokeHome())
        resumeDownloads?.resume()
        await checkTask.value
        await overview.waitForBreakdown()
        #expect(!overview.lastCheckHadHomeAccess, "跨过移除授权的那次检查不能算带授权")

        #expect(await dev.grantHome())
        await overview.refreshIfStale()
        await overview.waitForBreakdown()
        #expect(overview.lastCheckHadHomeAccess)
        #expect(!artifacts.items.isEmpty)
        #expect(downloads.count == 2)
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

final class BusyFlag: @unchecked Sendable {
    var value = false
}

extension CleanupOverviewModelTests {
    @Test("规则 7：定时检查到点了但电脑正忙：不检查、记下推迟，下一分钟不忙了再检查")
    func scheduledCheckWaitsWhileBusy() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let defaults = freshDefaults()
        let past = Date(timeIntervalSince1970: 1_000_000)
        defaults.set(past, forKey: CleanupOverviewModel.lastCheckKey)
        let downloads = CallCounter()
        let busy = BusyFlag()
        busy.value = true
        let overview = makeOverview(home: home.root, store: store.root, defaults: defaults,
                                    now: past.addingTimeInterval(2 * 86_400), downloads: downloads, busy: busy)
        await overview.runScheduledCheckIfDue()
        #expect(downloads.count == 0)
        #expect(overview.scheduledCheckDeferred)
        #expect(overview.lastCheckedAt == past)

        busy.value = false
        await overview.runScheduledCheckIfDue()
        await overview.waitForBreakdown()
        #expect(downloads.count == 1)
        #expect(!overview.scheduledCheckDeferred)
        #expect(overview.lastCheckedAt == past.addingTimeInterval(2 * 86_400))
    }

    @Test("暂停期间不跑定时清理检查，也不改上次检查时间；恢复后立刻补跑")
    func scheduledCheckSkipsWhilePaused() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let defaults = freshDefaults()
        let past = Date(timeIntervalSince1970: 1_000_000)
        defaults.set(past, forKey: CleanupOverviewModel.lastCheckKey)
        let downloads = CallCounter()
        let paused = BusyFlag()
        paused.value = true
        let dueNow = past.addingTimeInterval(2 * 86_400)
        let overview = makeOverview(home: home.root, store: store.root, defaults: defaults,
                                    now: dueNow, downloads: downloads, paused: paused)

        await overview.runScheduledCheckIfDue()
        #expect(downloads.count == 0)
        #expect(overview.lastCheckedAt == past)
        #expect(!overview.scheduledCheckDeferred)

        paused.value = false
        await overview.runScheduledCheckIfDue()
        await overview.waitForBreakdown()
        #expect(downloads.count == 1)
        #expect(overview.lastCheckedAt == dueNow)
    }

    @Test("规则 5：按清理记录估计还在废纸篓里的：还在的算、清空了的不算、直接删除的不算")
    func pendingTrashFromLogs() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try trash.writeFile("still-there", daysAgo: 0)
        let now = Date()
        DevCleanupLog(url: store.root.appendingPathComponent("log.json")).append([
            DevCleanupLogEntry(id: UUID(), at: now, homeRelativePath: "Library/Caches/a", size: 100,
                               trashPath: trash.url("still-there").path),
            DevCleanupLogEntry(id: UUID(), at: now, homeRelativePath: "Library/Caches/b", size: 50,
                               trashPath: trash.url("emptied").path),
            DevCleanupLogEntry(id: UUID(), at: now, homeRelativePath: "Library/Caches/c", size: 999, trashPath: ""),
        ])
        let overview = makeOverview(home: home.root, store: store.root, defaults: freshDefaults(), now: now,
                                    downloads: CallCounter())
        await overview.refreshIfStale()
        await overview.waitForBreakdown()
        #expect(overview.pendingTrash == TrashEstimate(size: 100, count: 1, isEstimate: false))

        // 沙盒里看不了废纸篓：照记录算，标成估计。
        let blind = makeOverview(home: home.root, store: store.root, defaults: freshDefaults(), now: now,
                                 downloads: CallCounter(), probeTrash: { _ in nil })
        blind.refreshPendingTrash()
        #expect(blind.pendingTrash == TrashEstimate(size: 150, count: 2, isEstimate: true))
    }

    @Test("规则 6：「去处理」记下页和那一项；只有那一页取得到，而且只取一次")
    func focusIsTakenOnceByItsPage() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let overview = makeOverview(home: home.root, store: store.root, defaults: freshDefaults(), now: .now,
                                    downloads: CallCounter())
        #expect(overview.focus == nil)
        overview.requestFocus(.buildArtifacts, itemID: "/Users/me/app/target")
        #expect(overview.takeFocus(for: .developer) == nil)
        #expect(overview.focus == CleanupFocus(scope: .buildArtifacts, itemID: "/Users/me/app/target"))
        #expect(overview.takeFocus(for: .buildArtifacts) == "/Users/me/app/target")
        #expect(overview.takeFocus(for: .buildArtifacts) == nil)
        #expect(overview.focus == nil)
    }

    @Test("规则 5：磁盘快满时概览知道（确认框据此提醒直接删除才会腾出）")
    func diskLowFlag() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let overview = makeOverview(home: home.root, store: store.root, defaults: freshDefaults(), now: .now,
                                    downloads: CallCounter())
        // 测试里的容量：共 1000、可用 200（20%，但不到 30 GB）。
        #expect(overview.isDiskLow)
    }
}

@Suite("概览：只算能选的、磁盘快满、系统负载、废纸篓估计")
struct OverviewHonestyTests {
    @Test("规则 5：可用不到 10% 或不到 30 GB 算快满")
    func diskLow() {
        #expect(DiskCapacity(total: 1_000_000_000_000, available: 29_000_000_000, purgeable: 0).isLow)
        #expect(DiskCapacity(total: 1_000_000_000_000, available: 99_000_000_000, purgeable: 0).isLow)
        #expect(!DiskCapacity(total: 1_000_000_000_000, available: 278_000_000_000, purgeable: 0).isLow)
        #expect(DiskCapacity(total: 256_000_000_000, available: 25_000_000_000, purgeable: 0).isLow)
        #expect(!DiskCapacity(total: 256_000_000_000, available: 60_000_000_000, purgeable: 0).isLow)
    }

    @Test("规则 4：正在用的（App 在运行、最近构建过、开着的、锁定的、还在改的、有工作树的、太大没查完的）不算可腾出，单独记")
    func inUseIsNotReclaimable() {
        func candidate(_ id: String, size: Int64, preselected: Bool, blockedBy: String? = nil) -> DevCandidate {
            DevCandidate(targetID: "npm.cache", root: .npm, homeRelativePath: id, owner: .npm, size: size,
                         modifiedAt: .distantPast, blockedBy: blockedBy, isPreselected: preselected)
        }
        let report = DevCleanupReport(
            candidates: [candidate("a", size: 10, preselected: true), candidate("b", size: 5, preselected: false),
                         candidate("c", size: 7, preselected: true, blockedBy: "com.example.running")],
            notices: [], scannedAt: .now)
        #expect(report.reclaimable == ReclaimableSummary(safe: 10, review: 5, advisory: 0, inUse: 7))
        #expect(report.reclaimable.total == 15)
        #expect(report.size(of: .packageManagers) == 15)
        #expect(report.inUseSize(of: .packageManagers) == 7)

        func artifact(_ name: String, size: Int64, recent: Bool, preselected: Bool, building: Bool = false,
                      kind: ProjectArtifact.Kind = .rustTarget) -> ProjectArtifact {
            ProjectArtifact(project: "/p/" + name, path: "/p/\(name)/target", kind: kind, size: size,
                            lastBuilt: .now, isRecent: recent, isPreselected: preselected, isBuilding: building)
        }
        let artifacts = ReclaimableSummary.artifacts([
            artifact("busy", size: 100, recent: true, preselected: false, building: true),
            artifact("fresh-node", size: 41, recent: true, preselected: false, kind: .nodeModules),
            artifact("today", size: 7, recent: true, preselected: false),
            artifact("old", size: 30, recent: false, preselected: true),
            artifact("mid", size: 3, recent: false, preselected: false),
        ])
        // 正在编译的 Rust target、三天内构建过的其他产物选不了；今天构建过但没在编译的 Rust target 可以选，要你确认。
        #expect(artifacts == ReclaimableSummary(safe: 30, review: 10, advisory: 0, inUse: 141))

        func temp(_ path: String, size: Int64, recent: Bool = false, preselected: Bool = false,
                  worktree: Bool = false) -> TempItem {
            TempItem(root: .shared, relativePath: path, kind: .other, size: size, lastModified: .distantPast,
                     isRecent: recent, isPreselected: preselected, isGitWorktree: worktree)
        }
        let temps = ReclaimableSummary.temp([
            temp("fresh", size: 1, recent: true), temp("wt", size: 5_400, worktree: true),
            temp("old", size: 20, preselected: true), temp("mid", size: 4),
            TempItem(root: .shared, relativePath: "wide", kind: .other, size: 30_000, lastModified: .distantPast,
                     isRecent: false, isPreselected: false, isTooLargeToCheck: true),
        ])
        #expect(temps == ReclaimableSummary(safe: 20, review: 4, advisory: 0, inUse: 35_401), "没查完的算正在用")

        let simulators = ReclaimableSummary.simulators(
            devices: [SimulatorDevice(udid: "A", name: "iPhone", runtime: "iOS 27.0", lastUsedAt: .now, isBooted: true,
                                      isOrphan: false, size: 5),
                      SimulatorDevice(udid: "B", name: "iPad", runtime: "iOS 27.0", lastUsedAt: .distantPast, isBooted: false,
                                      isOrphan: false, size: 4)],
            clones: SimulatorTestClones(count: 2, size: 3, anyBooted: false))
        #expect(simulators == ReclaimableSummary(safe: 3, review: 4, advisory: 0, inUse: 5))
        let testing = ReclaimableSummary.simulators(devices: [], clones: SimulatorTestClones(count: 2, size: 3, anyBooted: true))
        #expect(testing == ReclaimableSummary(inUse: 3))

        // 锁定的、一天内改动过的选不了，算正在用；一天没改过的才算「最多能腾出」；已经不在的、空壳的不算。
        let old = Date.now.addingTimeInterval(-3 * 86_400)
        let worktrees = ReclaimableSummary.worktrees([
            Worktree(repository: "/r", path: "/r/locked", branch: "l", isLocked: true, isMissing: false, size: 2, lastModified: old),
            Worktree(repository: "/r", path: "/r/free", branch: "f", isLocked: false, isMissing: false, size: 6, lastModified: old),
            Worktree(repository: "/r", path: "/r/recent", branch: "n", isLocked: false, isMissing: false, size: 40, lastModified: .now),
            Worktree(repository: "/r", path: "/r/gone", branch: nil, isLocked: false, isMissing: true, size: 300, lastModified: old),
            Worktree(repository: "/r", path: "/r/hollow", branch: nil, isLocked: false, isMissing: false, size: 5_000,
                     lastModified: old, isHollow: true),
            Worktree(repository: "/r", path: "/tmp/outside", branch: "out", isLocked: false, isMissing: false, size: 9_000,
                     lastModified: .now, isOutsideHome: true),
        ])
        #expect(worktrees == ReclaimableSummary(review: 6, inUse: 42))
        #expect((artifacts + temps).inUse == 141 + 35_401)
    }

    @Test("规则 7：一分钟负载达到 CPU 个数的四分之三算忙；读不到负载不算忙")
    func systemLoad() {
        #expect(SystemLoad.isBusy(loadAverage: 9, cpuCount: 10))
        #expect(SystemLoad.isBusy(loadAverage: 7.5, cpuCount: 10))
        #expect(!SystemLoad.isBusy(loadAverage: 3, cpuCount: 10))
        #expect(!SystemLoad.isBusy(loadAverage: nil, cpuCount: 10))
        #expect(SystemLoad.isBusy(loadAverage: 1, cpuCount: 0))
        #expect(SystemLoad.oneMinuteAverage() != nil)
    }

    @Test("规则 5：废纸篓估计：在的算、不在的不算、看不了的只算 30 天内并标成估计、同一个位置只算一次、直接删除的不算")
    func trashEstimate() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func entry(_ trash: String, size: Int64, daysAgo: Double) -> DevCleanupLogEntry {
            DevCleanupLogEntry(id: UUID(), at: now.addingTimeInterval(-daysAgo * 86_400), homeRelativePath: "x",
                               size: size, trashPath: trash)
        }
        let entries = [entry("", size: 1_000, daysAgo: 1), entry("/T/a", size: 10, daysAgo: 1),
                       entry("/T/b", size: 20, daysAgo: 1), entry("/T/c", size: 40, daysAgo: 2),
                       entry("/T/d", size: 80, daysAgo: 40), entry("/T/a", size: 10, daysAgo: 1)]
        let probe: (String) -> Bool? = { path in
            switch path {
            case "/T/a": true
            case "/T/b": false
            default: nil
            }
        }
        #expect(TrashEstimate.make(entries: entries, now: now, probe: probe) == TrashEstimate(size: 50, count: 2, isEstimate: true))
        #expect(TrashEstimate.make(entries: Array(entries.prefix(3)), now: now, probe: probe)
                == TrashEstimate(size: 10, count: 1, isEstimate: false))
        #expect(TrashEstimate.make(entries: [], now: now, probe: probe) == .empty)
    }

    @Test("废纸篓同一路径重复记录时，按最新记录计算大小与 30 天窗口")
    func trashEstimateUsesNewestRecordForSharedPath() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let sharedPath = "/Users/demo/.Trash/report.pdf"
        let items = [
            TrashEstimateItem(at: now.addingTimeInterval(-40 * 86_400), size: 2_000_000, trashPath: sharedPath),
            TrashEstimateItem(at: now.addingTimeInterval(-1 * 86_400), size: 3_000_000_000, trashPath: sharedPath),
        ]
        #expect(TrashEstimate.make(items: items, now: now, probe: { _ in true })
                == TrashEstimate(size: 3_000_000_000, count: 1, isEstimate: false))
        #expect(TrashEstimate.make(items: items, now: now, probe: { _ in nil })
                == TrashEstimate(size: 3_000_000_000, count: 1, isEstimate: true))
    }

    @Test("废纸篓位置真的看一眼：在 → 在，不在 → 不在")
    func probeTrashPath() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try dir.writeFile("here")
        #expect(TrashEstimate.probeTrashPath(dir.url("here").path) == true)
        #expect(TrashEstimate.probeTrashPath(dir.url("gone").path) == false)
    }

    @Test("概览下载目录行：只有真的干净才显示没有需要清理的文件；授权失效与检查失败标橙色")
    func downloadsRowStateMapping() {
        let noGrant = CleanupOverviewView.downloadsRowDisplay(state: .noGrant, total: 0)
        #expect(noGrant.size == nil && noGrant.note == "还没有选择目录" && !noGrant.isWarning)

        let expired = CleanupOverviewView.downloadsRowDisplay(state: .grantUnavailable, total: 0)
        #expect(expired.size == nil && expired.note == "目录授权已失效" && expired.isWarning)
        #expect(expired.note != "没有需要清理的文件")

        let failed = CleanupOverviewView.downloadsRowDisplay(state: .scanFailed, total: 0)
        #expect(failed.size == nil && failed.note == "没能检查目录" && failed.isWarning)
        #expect(failed.note != "没有需要清理的文件")

        let notScanned = CleanupOverviewView.downloadsRowDisplay(state: .notScanned, total: 0)
        #expect(notScanned.size == nil && notScanned.note == "还没有检查" && !notScanned.isWarning)

        let scanning = CleanupOverviewView.downloadsRowDisplay(state: .scanning, total: 0)
        #expect(scanning.size == nil && scanning.note == "正在检查…" && !scanning.isWarning)

        let clean = CleanupOverviewView.downloadsRowDisplay(state: .clean, total: 0)
        #expect(clean.size == 0 && clean.note == "没有需要清理的文件" && !clean.isWarning)

        let found = CleanupOverviewView.downloadsRowDisplay(state: .hasCandidates, total: 4_096)
        #expect(found.size == 4_096 && found.note == nil && !found.isWarning)
    }

    @Test("规则 7：空间分布最多同时量 3 个文件夹")
    func analyzerIsBounded() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let count = 24
        for index in 0..<count {
            try FileManager.default.createDirectory(at: home.url(String(format: "folder-%02d", index)), withIntermediateDirectories: true)
        }
        let probe = ConcurrencyProbe()
        var analyzer = SpaceAnalyzer()
        analyzer.sizer = { url, _ in
            let index = Int(url.lastPathComponent.filter(\.isNumber)) ?? -1
            probe.enter()
            usleep(10_000)
            probe.leave(index)
            return 1
        }
        let result = analyzer.measure(home: home.root, now: .now)
        #expect(result.items.count == count)
        #expect(probe.peak >= 1)
        if ProcessInfo.processInfo.activeProcessorCount >= 2 {
            #expect(probe.peak >= 2, "多核机器上应真的并行到至少 2 路，实际 peak=\(probe.peak)")
        }
        #expect(probe.peak <= 3)
        #expect(probe.seen.sorted() == Array(0..<count))
        #expect(analyzer.maxParallel == 3)
    }

    @Test("没权限读的位置不量（不记 0），记进 unmeasured 并在界面上点名；系统保护的位置不算没权限")
    func unreadableRootsAreNotMeasuredAsZero() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try FileManager.default.createDirectory(at: home.url("Documents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.url("Empty"), withIntermediateDirectories: true)
        let locked = home.root.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try Data(count: 10).write(to: locked.appendingPathComponent("inner/x.bin"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        var analyzer = SpaceAnalyzer()
        analyzer.sizer = { _, _ in 5 }
        let result = analyzer.measure(home: home.root, now: Date(timeIntervalSince1970: 100))
        // 没权限读的那个没有数字（不记 0），单独记进 unmeasured。
        #expect(!result.items.contains { $0.homeRelativePath == "Locked" })
        #expect(result.unmeasured.contains("Locked"))
        #expect(result.unreadableFolders == ["Locked"])
        #expect(result.items.contains { $0.homeRelativePath == "Documents" })
        // 系统保护的位置也在 unmeasured 里，但不算「没权限」。
        #expect(!result.unreadableFolders.contains { $0.hasPrefix("Library/") })
        #expect(SpaceBreakdown.isProtectedLocation("Library/Containers"))
        #expect(!SpaceBreakdown.isProtectedLocation("Documents"))
        // 界面上点名：说清是哪个文件夹、去哪里打开权限。
        let note = try #require(CleanupOverviewView.unreadableFoldersNote(result.unmeasured))
        #expect(note.contains("Locked") && note.contains("系统设置"))
        #expect(CleanupOverviewView.unreadableFoldersNote(["Library/Containers", ".Trash"]) == nil)
    }

    @Test("Library 下的子文件夹不放进「文件与文件夹」提示里，避免让用户去无法修复的设置页")
    func librarySubfoldersAreExcludedFromUnreadableNote() throws {
        #expect(SpaceBreakdown.isProtectedLocation("Library/Mail"))
        #expect(SpaceBreakdown.isProtectedLocation("Library/Caches/com.apple.Safari"))
        #expect(CleanupOverviewView.unreadableFoldersNote(["Library/Mail", "Library/Caches/com.apple.Safari"]) == nil)

        let note = try #require(
            CleanupOverviewView.unreadableFoldersNote(["Library/Mail", "Library/Caches/com.apple.Safari", "Documents"])
        )
        #expect(note.contains("文稿"))
        #expect(!note.contains("邮件") && !note.contains("Mail"))
        #expect(!note.contains("Safari"))
    }

    @Test("规则 7：后台优先级量空间分布最多用 2 个名额，留一个给用户发起的扫描")
    @MainActor
    func backgroundBreakdownLeavesOnePermit() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let count = 24
        for index in 0..<count {
            try FileManager.default.createDirectory(at: home.url(String(format: "folder-%02d", index)),
                                                    withIntermediateDirectories: true)
        }
        let probe = ConcurrencyProbe()
        var analyzer = SpaceAnalyzer()
        analyzer.sizer = { _, _ in
            probe.enter()
            usleep(10_000)
            probe.leave(0)
            return 1
        }
        let name = "TidyMacTests.bgbreakdown.\(UUID().uuidString)"
        let overview = CleanupOverviewModel(
            dev: DevCleanupModel(
                access: FakeHomeAccess(home: home.root),
                mutator: FakeTrashMutator(trash: store.root),
                logStore: DevCleanupLog(url: store.url("log.json")),
                runningApps: { [] }, buildRunning: { false },
                requestAccess: { _ in false }, requestHome: { false }),
            scanDownloads: { _ in },
            analyzer: analyzer,
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: UserDefaults(suiteName: name)!,
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            readCapacity: { nil }, isSystemBusy: { false })

        // 定时检查用 .background：三个名额全占了，用户这时点「重新检查」只能干等一整棵树量完。
        overview.measureBreakdown(priority: .background)
        await overview.waitForBreakdown()

        #expect(overview.breakdown.items.count == count)
        #expect(probe.peak <= DiskWalk.maxParallel - 1,
                "后台量空间分布最多 \(DiskWalk.maxParallel - 1) 个名额，实际 peak=\(probe.peak)")
        if ProcessInfo.processInfo.activeProcessorCount >= 2 {
            #expect(probe.peak >= 2, "仍然并行，只是少一个，实际 peak=\(probe.peak)")
        }
    }
}

@MainActor
@Suite("概览：最大的几项")
struct LargestItemsTests {
    @Test("规则 6：跨页按大小排，只留前几项；0 字节的不列")
    func topSortsAndLimits() {
        func item(_ id: String, _ size: Int64) -> LargestItem {
            LargestItem(scope: .developer, itemID: id, name: id, path: "~/" + id, size: size, status: .needsReview)
        }
        let top = LargestItems.top([item("a", 5), item("b", 0), item("c", 50), item("d", 7), item("e", 6)], limit: 3)
        #expect(top.map(\.itemID) == ["c", "d", "e"])
        #expect(LargestItems.limit == 6)
    }

    @Test("规则 4、6：每一项带状态：建议、需要你确认、正在使用、用终端处理；受保护的和要在别的 App 里处理的不列")
    func statusesPerSource() {
        let report = DevCleanupReport(
            candidates: [
                DevCandidate(targetID: "npm.cache", root: .npm, homeRelativePath: ".npm/_cacache", owner: .npm, size: 10,
                             modifiedAt: .distantPast, blockedBy: nil, isPreselected: true),
                DevCandidate(targetID: "uv.cache", root: .dotCache, homeRelativePath: ".cache/uv", owner: .uv, size: 9,
                             modifiedAt: .distantPast, blockedBy: nil, isPreselected: false),
                DevCandidate(targetID: "chrome.cache", root: .library, homeRelativePath: "Library/Caches/Google/Chrome/Default/Cache",
                             owner: .chrome, size: 8, modifiedAt: .distantPast, blockedBy: "com.google.Chrome", isPreselected: true),
            ],
            notices: [
                DevNotice(targetID: "simulator.devices", homeRelativePath: "Library/Developer/CoreSimulator/Devices",
                          owner: .simulator, size: 300, isProtected: false, command: "xcrun simctl delete unavailable"),
                DevNotice(targetID: "xcode.archives", homeRelativePath: "Library/Developer/Xcode/Archives",
                          owner: .xcode, size: 1_000, isProtected: true, command: nil),
                DevNotice(targetID: "codex.sessions", homeRelativePath: ".codex/sessions",
                          owner: .codex, size: 500, isProtected: false, command: nil),
            ],
            scannedAt: .now)
        let dev = Dictionary(uniqueKeysWithValues: LargestItems.dev(report, includeSimulatorNotices: true).map { ($0.itemID, $0) })
        #expect(dev[".npm/_cacache"]?.status == .suggested)
        #expect(dev[".npm/_cacache"]?.path == "~/.npm/_cacache")
        #expect(dev[".cache/uv"]?.status == .needsReview)
        #expect(dev["Library/Caches/Google/Chrome/Default/Cache"] == nil, "App 正在运行的缓存合成一行")
        #expect(dev[LargestItem.blockedAppID("com.google.Chrome")]?.status == .inUse)
        #expect(dev[LargestItem.blockedAppID("com.google.Chrome")]?.size == 8)
        #expect(dev["Library/Developer/CoreSimulator/Devices"]?.status == .terminal)
        #expect(dev["Library/Developer/Xcode/Archives"] == nil, "受保护的不列")
        #expect(dev[".codex/sessions"] == nil, "要在别的 App 里处理的不列")
        #expect(Set(dev.values.map(\.scope)) == [.developer])
        // 模拟器页查过之后，模拟器以那一页为准，不重复列。
        #expect(!LargestItems.dev(report, includeSimulatorNotices: false).contains { $0.itemID == "Library/Developer/CoreSimulator/Devices" })

        let artifacts = LargestItems.artifacts([
            ProjectArtifact(project: "/Users/x/pipi", path: "/Users/x/pipi/src-tauri/target", kind: .rustTarget,
                            size: 141, lastBuilt: .now, isRecent: true, isPreselected: false, isBuilding: true),
        ])
        #expect(artifacts.first?.status == .inUse, "正在编译")
        #expect(artifacts.first?.name == "pipi › src-tauri/target")
        #expect(artifacts.first?.scope == .buildArtifacts)
        #expect(artifacts.first?.itemID == "/Users/x/pipi/src-tauri/target")

        let simulators = LargestItems.simulators(
            [SimulatorDevice(udid: "U1", name: "iPhone 18 Pro", runtime: "iOS 27.0", lastUsedAt: .now, isBooted: true,
                             isOrphan: false, size: 5),
             SimulatorDevice(udid: "U2", name: "iPad", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: true, size: 4)],
            clones: SimulatorTestClones(count: 3, size: 9, anyBooted: false))
        #expect(simulators.map(\.status) == [.inUse, .terminal, .terminal])
        #expect(simulators.last?.itemID == LargestItem.testClonesID)
        // 标了保留的设备只按缓存和日志算，要你确认（不会整台删）。
        var keptDevice = SimulatorDevice(udid: "U3", name: "iPhone Duo", runtime: "iOS 27.1", lastUsedAt: .now, isBooted: false,
                                         isOrphan: false, size: 25)
        keptDevice.breakdown = SimulatorSizeBreakdown(cachesAndLogs: 6, appData: 2, system: 17)
        let kept = LargestItems.simulators([keptDevice], clones: .empty, kept: ["U3"])
        #expect(kept.first?.size == 6)
        #expect(kept.first?.status == .needsReview)
        #expect(ReclaimableSummary.simulators(devices: [keptDevice], clones: .empty, kept: ["U3"]) == ReclaimableSummary(review: 6))

        let longAgo = Date.now.addingTimeInterval(-3 * 86_400)
        let worktrees = LargestItems.worktrees([
            Worktree(repository: "/r/app", path: "/r/wt/a", branch: "a", isLocked: true, isMissing: false, size: 2, lastModified: longAgo),
            Worktree(repository: "/r/app", path: "/r/wt/b", branch: "b", isLocked: false, isMissing: false, size: 6, lastModified: longAgo),
            Worktree(repository: "/r/app", path: "/r/wt/new", branch: "n", isLocked: false, isMissing: false, size: 9, lastModified: .now),
            Worktree(repository: "/r/app", path: "/r/wt/gone", branch: nil, isLocked: false, isMissing: true, size: 0, lastModified: .now),
            Worktree(repository: "/r/app", path: "/r/wt/hollow", branch: nil, isLocked: false, isMissing: false, size: 500, lastModified: longAgo, isHollow: true),
            Worktree(repository: "/r/Conveyor", path: "/Users/x/.codex/worktrees/workers-cards/Conveyor", branch: "feat", isLocked: false, isMissing: false, size: 12, lastModified: longAgo),
        ])
        #expect(worktrees.map(\.status) == [.inUse, .terminal, .inUse, .terminal], "一天内改动过的选不了，算正在用；空壳不列")
        #expect(worktrees.last?.name == "Conveyor › workers-cards", "Codex 工作树用任务名区分")

        let temp = LargestItems.temp([
            TempItem(root: .shared, relativePath: "claude-501/s/123", kind: .claudeScratch, size: 6_700,
                     lastModified: .now, isRecent: false, isPreselected: false, isGitWorktree: true, isClaudeSession: true),
            TempItem(root: .shared, relativePath: "claude-501/s/456", kind: .claudeScratch, size: 70,
                     lastModified: .now, isRecent: true, isPreselected: false, isClaudeSession: true),
            TempItem(root: .shared, relativePath: "ci.abc", kind: .other, size: 7,
                     lastModified: .distantPast, isRecent: false, isPreselected: true),
            TempItem(root: .shared, relativePath: "wide", kind: .other, size: 5,
                     lastModified: .distantPast, isRecent: false, isPreselected: false, isTooLargeToCheck: true),
        ])
        #expect(temp.map(\.itemID) == ["shared:claude-501/s/456", "shared:ci.abc", "shared:wide"], "有工作树的临时目录不列")
        #expect(temp.map(\.status) == [.inUse, .suggested, .inUse], "没查完的算正在用")
        #expect(temp.first?.path == "/tmp/claude-501/s/456")
    }
}

@MainActor
@Suite("概览：工作树不重复计算构建产物")
struct WorktreeOverlapTests {
    private let old = Date.now.addingTimeInterval(-5 * 86_400)

    private func tree(_ path: String, size: Int64, modified: Date? = nil, locked: Bool = false) -> Worktree {
        Worktree(repository: "/r/app", path: path, branch: "b", isLocked: locked, isMissing: false, size: size,
                 lastModified: modified ?? old)
    }
    private func artifact(_ path: String, size: Int64, project: String) -> ProjectArtifact {
        ProjectArtifact(project: project, path: path, kind: .nodeModules, size: size, lastBuilt: old,
                        isRecent: false, isPreselected: false)
    }

    @Test("工作树里的 node_modules 已经在构建产物里列过：工作树只算剩下的，两页加起来不重复")
    func artifactsInsideWorktreeAreNotCountedTwice() {
        let worktrees = [tree("/r/wt/a", size: 1_000), tree("/r/wt/b", size: 500)]
        let artifacts = [artifact("/r/wt/a/node_modules", size: 700, project: "/r/wt/a"),
                         artifact("/r/wt/a/web/node_modules", size: 100, project: "/r/wt/a"),
                         artifact("/r/app/node_modules", size: 50, project: "/r/app")]
        let summary = ReclaimableSummary.worktrees(worktrees, artifacts: artifacts)
        #expect(summary == ReclaimableSummary(review: 200 + 500))
        let combined = summary + ReclaimableSummary.artifacts(artifacts)
        #expect(combined.total == 1_500 + 50, "a 的 1000 + b 的 500 + 仓库自己的 50，每个字节只算一次")
        // 还没查构建产物时不扣（那一页也没有数字）。
        #expect(ReclaimableSummary.worktrees(worktrees) == ReclaimableSummary(review: 1_500))
    }

    @Test("名字只是前缀相同的文件夹不算在工作树里；扣得比工作树还大时按 0 算；同一个路径只扣一次")
    func overlapEdges() {
        let worktrees = [tree("/r/wt/a", size: 100)]
        let sizes = Worktree.sizesExcludingArtifacts(worktrees, artifacts: [
            artifact("/r/wt/a-other/node_modules", size: 60, project: "/r/wt/a-other"),
            artifact("/r/wt/a/node_modules", size: 30, project: "/r/wt/a"),
            artifact("/r/wt/a/node_modules", size: 30, project: "/r/wt/a/sub"),
        ])
        #expect(sizes["/r/wt/a"] == 70)
        let over = Worktree.sizesExcludingArtifacts(worktrees, artifacts: [artifact("/r/wt/a/node_modules", size: 900, project: "/r/wt/a")])
        #expect(over["/r/wt/a"] == 0)
    }

    @Test("工作树套着工作树：构建产物扣在最里面那个名下")
    func nestedWorktrees() {
        let worktrees = [tree("/r/wt/a", size: 1_000), tree("/r/wt/a/inner", size: 400)]
        let sizes = Worktree.sizesExcludingArtifacts(worktrees, artifacts: [
            artifact("/r/wt/a/inner/node_modules", size: 300, project: "/r/wt/a/inner")])
        #expect(sizes["/r/wt/a/inner"] == 100)
        #expect(sizes["/r/wt/a"] == 1_000)
    }

    @Test("一天内改动过的工作树算正在用，不算可腾出；扣掉构建产物后一点不剩的不进「最大的几项」")
    func recentWorktreeAndLargestItems() {
        let worktrees = [tree("/r/wt/new", size: 800, modified: .now), tree("/r/wt/old", size: 600),
                         tree("/r/wt/only-deps", size: 300)]
        let artifacts = [artifact("/r/wt/new/node_modules", size: 500, project: "/r/wt/new"),
                         artifact("/r/wt/only-deps/node_modules", size: 300, project: "/r/wt/only-deps")]
        let summary = ReclaimableSummary.worktrees(worktrees, artifacts: artifacts)
        #expect(summary == ReclaimableSummary(review: 600, inUse: 300))
        let items = LargestItems.worktrees(worktrees, artifacts: artifacts)
        #expect(items.map(\.itemID) == ["/r/wt/new", "/r/wt/old"])
        #expect(items.map(\.size) == [300, 600])
        #expect(items.map(\.status) == [.inUse, .terminal])
        #expect(items.map(\.excludedSize) == [500, 0], "扣掉的构建产物大小要记下来供界面说明")
    }

    @Test("概览说明工作树扣掉了已列在「项目构建产物」里的部分，不再标成「最多」")
    func overviewExplainsExcludedWorktreeArtifactSize() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("TidyMac/Features/Cleanup/CleanupOverviewView.swift"), encoding: .utf8)
        #expect(!source.contains("Git 工作树（最多，git 核对后才清理）"))
        #expect(source.contains("Git 工作树（不含已列在「项目构建产物」里的部分，git 核对后才清理）"))
        #expect(source.contains("item.excludedSize > 0"))
        #expect(source.contains("已算在「项目构建产物」里"))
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

    @Test("点「查看整理建议」或 ⌘1：主窗口从清理页切回整理建议，取走一次后清空")
    func reviewRequestSwitchesBackFromCleanup() {
        let router = MainWindowRouter()
        #expect(!router.takeReviewRequest())

        // 主窗口停在「清理 › 开发者空间」，此时点「查看整理建议」。
        router.showCleanup(.developer)
        router.showReview()
        #expect(router.takeReviewRequest())
        #expect(!router.takeReviewRequest(), "取走一次后清空")
        // 切回整理建议时，待处理的清理请求必须一并作废，否则窗口又会跳回清理页。
        #expect(router.takeCleanupRequest() == nil)

        // 再请求一次也能生效：窗口本来就开着、又回到清理页时同样要能切回。
        router.showCleanup(.downloads)
        router.showReview()
        #expect(router.takeReviewRequest())
    }

    @Test("后来点「清理」会取消还没处理的整理建议请求：最后点的那个说了算")
    func cleanupRequestWinsOverPendingReviewRequest() {
        let router = MainWindowRouter()
        router.showReview()
        router.showCleanup(.overview)
        #expect(!router.takeReviewRequest())
        #expect(router.takeCleanupRequest() == .overview)
    }

    @Test("重新打开应用只发置前通知，不切走当前页面")
    func reopenPostsReopenNotificationInsteadOfSwitchingToReview() {
        let center = NotificationCenter.default
        var reopenCount = 0
        var openReviewCount = 0
        let reopenToken = center.addObserver(forName: .tidymacReopenMainWindow, object: nil, queue: nil) { _ in
            reopenCount += 1
        }
        let reviewToken = center.addObserver(forName: .tidymacOpenReviewWindow, object: nil, queue: nil) { _ in
            openReviewCount += 1
        }
        defer {
            center.removeObserver(reopenToken)
            center.removeObserver(reviewToken)
        }

        let handled = AppDelegate().applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true)
        #expect(handled)
        #expect(reopenCount == 1)
        #expect(openReviewCount == 0)
    }

    @Test("点击摘要通知会记下整理建议请求并通知打开主窗口；其他通知或划掉不触发")
    @MainActor
    func digestNotificationClickRoutesToReview() {
        let router = MainWindowRouter()
        let center = NotificationCenter()
        var openReviewCount = 0
        let token = center.addObserver(forName: .tidymacOpenReviewWindow, object: nil, queue: nil) { _ in
            openReviewCount += 1
        }
        defer { center.removeObserver(token) }

        #expect(!AppDelegate.handleNotificationClick(
            identifier: "other.notification.1",
            router: router,
            notificationCenter: center
        ))
        #expect(!AppDelegate.handleNotificationClick(
            identifier: "tidymac.digest.123",
            actionIdentifier: "com.apple.UNNotificationDismissActionIdentifier",
            router: router,
            notificationCenter: center
        ))
        #expect(openReviewCount == 0)
        #expect(!router.takeReviewRequest())

        #expect(AppDelegate.handleNotificationClick(
            identifier: "tidymac.digest.123",
            router: router,
            notificationCenter: center
        ))
        #expect(openReviewCount == 1)
        #expect(router.takeReviewRequest())
    }
}

@MainActor
@Suite("概览与菜单栏：废纸篓来源、合计口径与未授权临时文件")
struct OverviewConsistencyTests {
    @Test("待清空废纸篓计入下载目录文件记录，跳过文件夹、已恢复、失败与外接盘废纸篓")
    func pendingTrashIncludesDownloadsRecordsWithFilters() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let homeTrash = URL(fileURLWithPath: "/Users/demo/.Trash", isDirectory: true)
        func record(
            id: UUID = UUID(),
            action: OperationAction = .trash,
            status: ItemStatus = .succeeded,
            trashPath: String? = "/Users/demo/.Trash/file.dmg",
            size: Int64 = 1_000,
            isDirectory: Bool = false,
            restores: UUID? = nil
        ) -> OperationRecord {
            let version = FileVersion(
                identity: FileIdentity(deviceID: 1, fileID: 1),
                size: size, modifiedAt: now, statusChangedAt: now
            )
            return OperationRecord(
                id: id, planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: UUID(),
                action: action, originalRelativePath: "a", originalDisplayName: "a",
                resultingRelativePath: nil, resultingTrashPath: trashPath,
                versionBefore: version, versionAfter: nil, categoryID: nil,
                status: status, issue: nil, recordedAt: now,
                restoresRecordID: restores, origin: .manual, isDirectory: isDirectory
            )
        }

        let restoredID = UUID()
        let records = [
            record(trashPath: "/Users/demo/.Trash/keep.dmg", size: 500),
            record(id: restoredID, trashPath: "/Users/demo/.Trash/restored.dmg", size: 200),
            record(action: .restoreFromTrash, trashPath: nil, size: 200, restores: restoredID),
            record(trashPath: "/Users/demo/.Trash/folder", size: 99, isDirectory: true),
            record(status: .failed, trashPath: "/Users/demo/.Trash/failed.dmg", size: 300),
            record(action: .archive, trashPath: "/Users/demo/.Trash/archived.dmg", size: 400),
            record(trashPath: "/Volumes/External/.Trashes/501/ext.dmg", size: 800),
            record(trashPath: "/Users/demo/.Trash-other/sibling.dmg", size: 700),
        ]

        let items = TrashEstimate.items(from: records, homeTrash: homeTrash)
        #expect(items.count == 1)
        #expect(items[0].trashPath == "/Users/demo/.Trash/keep.dmg")
        #expect(items[0].size == 500)
        #expect(!items[0].isEstimate)
    }

    @Test("待清空废纸篓计入 AI 会话记录：多文件不重复累计，含文件夹或无明细标为估计")
    func pendingTrashIncludesAgentSessionLogsWithoutDoubleCounting() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        func version(_ size: Int64) -> FileVersion {
            FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: size, modifiedAt: now, statusChangedAt: now)
        }

        let fileOnly = AgentSessionLogEntry(
            id: UUID(), at: now, agent: .claudeCode, sessionID: "s1",
            title: "文件型会话", project: nil, prompts: 1, replies: 1, tokens: 100,
            size: 300,
            trashPaths: ["/T/s1-a.jsonl", "/T/s1-b.jsonl"],
            trashedItems: [
                AgentSessionTrashedItem(originalPath: ".claude/a.jsonl", trashPath: "/T/s1-a.jsonl",
                                        version: version(120), isDirectory: false, bookmark: Data([1])),
                AgentSessionTrashedItem(originalPath: ".claude/b.jsonl", trashPath: "/T/s1-b.jsonl",
                                        version: version(180), isDirectory: false, bookmark: Data([2])),
            ]
        )
        let withFolder = AgentSessionLogEntry(
            id: UUID(), at: now, agent: .grok, sessionID: "s2",
            title: "含文件夹会话", project: nil, prompts: 1, replies: 1, tokens: 100,
            size: 900,
            trashPaths: ["/T/s2-dir", "/T/s2-extra"],
            trashedItems: [
                AgentSessionTrashedItem(originalPath: ".grok/s2", trashPath: "/T/s2-dir",
                                        version: version(64), isDirectory: true, bookmark: Data([3])),
                AgentSessionTrashedItem(originalPath: ".grok/s2.log", trashPath: "/T/s2-extra",
                                        version: version(50), isDirectory: false, bookmark: Data([4])),
            ]
        )
        let legacy = AgentSessionLogEntry(
            id: UUID(), at: now, agent: .codex, sessionID: "s3",
            title: "旧记录", project: nil, prompts: 1, replies: 1, tokens: 100,
            size: 450,
            trashPaths: ["/T/s3-1", "/T/s3-2"]
        )
        let allRestored = AgentSessionLogEntry(
            id: UUID(), at: now, agent: .claudeCode, sessionID: "s4",
            title: "已恢复", project: nil, prompts: 1, replies: 1, tokens: 100,
            size: 200,
            trashPaths: ["/T/s4.jsonl"],
            trashedItems: [
                AgentSessionTrashedItem(originalPath: ".claude/s4.jsonl", trashPath: "/T/s4.jsonl",
                                        version: version(200), isDirectory: false, bookmark: Data([5])),
            ],
            restoredPaths: [".claude/s4.jsonl"]
        )

        let estimate = TrashEstimate.make(
            items: TrashEstimate.items(from: [fileOnly, withFolder, legacy, allRestored]),
            now: now,
            probe: { _ in true }
        )
        // fileOnly: 120 + 180 (2项)；withFolder: 900 (1项，估计)；legacy: 450 (1项，估计)；allRestored: 0
        #expect(estimate == TrashEstimate(size: 1_650, count: 4, isEstimate: true))

        // 仅含文件时不是估计。
        let exact = TrashEstimate.make(items: TrashEstimate.items(from: [fileOnly]), now: now, probe: { _ in true })
        #expect(exact == TrashEstimate(size: 300, count: 2, isEstimate: false))
    }

    @Test("概览 refreshPendingTrash 同时汇总开发者日志、下载记录和 AI 会话日志")
    func refreshPendingTrashCombinesAllSources() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try trash.writeFile("dev.cache", daysAgo: 0)
        try trash.writeFile("dl.dmg", daysAgo: 0)
        try trash.writeFile("session.jsonl", daysAgo: 0)
        let now = Date()

        DevCleanupLog(url: store.url("dev.json")).append([
            DevCleanupLogEntry(id: UUID(), at: now, homeRelativePath: "Library/Caches/dev", size: 100,
                               trashPath: trash.url("dev.cache").path),
        ])
        let version = FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: 250, modifiedAt: now, statusChangedAt: now)
        let dlRecord = OperationRecord(
            id: UUID(), planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: UUID(),
            action: .trash, originalRelativePath: "dl.dmg", originalDisplayName: "dl.dmg",
            resultingRelativePath: nil, resultingTrashPath: trash.url("dl.dmg").path,
            versionBefore: version, versionAfter: nil, categoryID: nil,
            status: .succeeded, issue: nil, recordedAt: now, origin: .manual, isDirectory: false
        )
        let sessionLog = AgentSessionLog(url: store.url("sessions.json"))
        try sessionLog.append([
            AgentSessionLogEntry(
                id: UUID(), at: now, agent: .claudeCode, sessionID: "s1",
                title: "会话", project: nil, prompts: 1, replies: 1, tokens: 10,
                size: 400, trashPaths: [trash.url("session.jsonl").path],
                trashedItems: [
                    AgentSessionTrashedItem(
                        originalPath: ".claude/s1.jsonl",
                        trashPath: trash.url("session.jsonl").path,
                        version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: 2), size: 400,
                                             modifiedAt: now, statusChangedAt: now),
                        isDirectory: false, bookmark: Data([1])
                    ),
                ]
            ),
        ])

        let access = FakeHomeAccess(home: home.root)
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: trash.root),
            logStore: DevCleanupLog(url: store.url("dev.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false }, requestHome: { false }
        )
        let sessions = AgentSessionsModel(access: access, logStore: sessionLog, cache: nil)
        let defaults = UserDefaults(suiteName: "TidyMacTests.pending.\(UUID().uuidString)")!
        let overview = CleanupOverviewModel(
            dev: dev,
            sessions: sessions,
            scanDownloads: { _ in },
            downloadRecords: { [dlRecord] },
            homeTrash: trash.root,
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: defaults,
            now: { now },
            readCapacity: { nil },
            isSystemBusy: { false }
        )

        overview.refreshPendingTrash()
        #expect(overview.pendingTrash == TrashEstimate(size: 750, count: 3, isEstimate: false))
    }

    @Test("菜单栏「可以放心腾出」与概览使用同一口径，包含构建产物、测试副本和临时文件")
    func menuBarReclaimableMatchesOverview() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let now = Date()

        // 构造一个真正闲置 20 天的项目（所有文件和文件夹的修改时间都设在 20 天前），
        // 里面的 node_modules 会满足 isPreselected == true，算进 .safe；开发者缓存为 0。
        let project = home.url("Documents/GitHub/app")
        let dotGit = project.appendingPathComponent(".git", isDirectory: true)
        let nodeModules = project.appendingPathComponent("node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: dotGit, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)
        let packageJSON = project.appendingPathComponent("package.json")
        let packageLock = project.appendingPathComponent("package-lock.json")
        try "{}".write(to: packageJSON, atomically: true, encoding: .utf8)
        try "{}".write(to: packageLock, atomically: true, encoding: .utf8)
        let blob = nodeModules.appendingPathComponent("bundle.js")
        try Data(repeating: 1, count: 4_096).write(to: blob)
        let old = now.addingTimeInterval(-20 * 86_400)
        // 先设文件、再设文件夹，避免写文件或改子项时把父文件夹修改时间又刷回「现在」。
        for url in [blob, packageJSON, packageLock, nodeModules, dotGit, project] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }

        let access = FakeHomeAccess(home: home.root)
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false }, requestHome: { false }
        )
        let artifacts = ProjectArtifactsModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("art.json"))
        )
        let overview = CleanupOverviewModel(
            dev: dev,
            artifacts: artifacts,
            scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: UserDefaults(suiteName: "TidyMacTests.menubar.\(UUID().uuidString)")!,
            now: { now },
            readCapacity: { nil },
            isSystemBusy: { false }
        )
        await artifacts.scan()
        let artifactSafe = overview.artifactsSummary.safe
        #expect(dev.report.reclaimable.safe == 0)
        #expect(artifactSafe > 0)

        let downloads = CleanupReport(candidates: [], scannedAt: now)
        #expect(MenuBarPanel.nonDownloadsSafeTotal(overview: overview, devCleanup: dev) == artifactSafe)
        #expect(MenuBarPanel.safeReclaimableTotal(overview: overview, devCleanup: dev, downloads: downloads)
                == overview.reclaimableSummary(downloads: downloads.reclaimable).safe)
        #expect(MenuBarPanel.devSafeHelp.contains("项目构建产物"))
        #expect(MenuBarPanel.devSafeHelp.contains("模拟器测试副本"))
        #expect(MenuBarPanel.devSafeHelp.contains("临时文件"))
        #expect(MenuBarPanel.devSafeHelp.contains("直接删除"))
        #expect(MenuBarPanel.devSafeHelp.contains("不能恢复"))
    }

    @Test("概览临时文件行：未授权时显示「还没有授权，未检查」，部分授权时保留大小")
    func tempFilesRowDisplayHandlesUnauthorizedAndPartialGrants() {
        #expect(CleanupOverviewView.tempFilesRowDisplay(grantedRoots: nil, summary: ReclaimableSummary()) == nil)

        let ungranted = CleanupOverviewView.tempFilesRowDisplay(grantedRoots: [], summary: ReclaimableSummary())
        #expect(ungranted == CleanupOverviewView.TempFilesRowDisplay(size: nil, inUse: 0, note: "还没有授权，未检查"))

        let partialEmpty = CleanupOverviewView.tempFilesRowDisplay(grantedRoots: [.shared], summary: ReclaimableSummary())
        #expect(partialEmpty == CleanupOverviewView.TempFilesRowDisplay(size: 0, inUse: 0, note: nil))

        let partialWithData = CleanupOverviewView.tempFilesRowDisplay(
            grantedRoots: [.shared],
            summary: ReclaimableSummary(safe: 2_048)
        )
        #expect(partialWithData == CleanupOverviewView.TempFilesRowDisplay(size: 2_048, inUse: 0, note: nil))

        let allGrantedEmpty = CleanupOverviewView.tempFilesRowDisplay(
            grantedRoots: Set(TempRoot.allCases),
            summary: ReclaimableSummary()
        )
        #expect(allGrantedEmpty == nil)

        let allGrantedWithData = CleanupOverviewView.tempFilesRowDisplay(
            grantedRoots: Set(TempRoot.allCases),
            summary: ReclaimableSummary(safe: 100, inUse: 50)
        )
        #expect(allGrantedWithData == CleanupOverviewView.TempFilesRowDisplay(size: 100, inUse: 50, note: nil))
    }
}

@MainActor
@Suite("概览：一次清掉所有建议项")
struct ReclaimBatchTests {
    private func candidate(_ id: String, size: Int64, preselected: Bool, blocked: String? = nil) -> DevCandidate {
        DevCandidate(targetID: "npm.cache", root: .npm, homeRelativePath: id, owner: .npm, size: size,
                     modifiedAt: .distantPast, blockedBy: blocked, isPreselected: preselected)
    }

    private func temp(_ path: String, size: Int64, preselected: Bool, worktree: Bool = false, recent: Bool = false) -> TempItem {
        TempItem(root: .shared, relativePath: path, kind: .other, size: size, lastModified: .distantPast,
                 isRecent: recent, isPreselected: preselected, isGitWorktree: worktree)
    }

    private func item(_ id: String, size: Int64) -> ReclaimBatchModel.Item {
        .init(id: id, name: id, path: id, size: size)
    }

    /// 记录每个来源被问到时拿到的清单，并按 `outcomes` 返回结果。
    @MainActor
    final class Recorder {
        var calls: [(source: ReclaimBatchModel.Source, ids: Set<String>)] = []
        var outcomes: [ReclaimBatchModel.Source: ReclaimSourceOutcome] = [:]
        var onCall: ((ReclaimBatchModel.Source) -> Void)?
        var runner: ReclaimBatchModel.Runner {
            { [self] source, ids, _ in
                calls.append((source, ids))
                onCall?(source)
                return outcomes[source] ?? ReclaimSourceOutcome(moved: ids.count)
            }
        }
    }

    private func groups() -> [ReclaimBatchModel.Group] {
        [.init(source: .developer, items: [item("d1", size: 100), item("d2", size: 50)]),
         .init(source: .buildArtifacts, items: [item("b1", size: 70)]),
         .init(source: .tempFiles, items: [item("t1", size: 30)]),
         .init(source: .downloads, items: [item("x1", size: 20)])]
    }

    @Test("清单只含建议项：没勾选、被挡住、工作树、太新的都不在里面，模拟器和 AI 会话从不出现")
    func suggestionsOnlyIncludePreselected() {
        let report = DevCleanupReport(
            candidates: [candidate("a", size: 10, preselected: true), candidate("b", size: 5, preselected: false),
                         candidate("c", size: 7, preselected: true, blocked: "Xcode 正在运行")],
            notices: [], scannedAt: .now)
        let groups = ReclaimSuggestions.groups(
            dev: report, artifacts: [],
            temp: [temp("old", size: 20, preselected: true), temp("mid", size: 4, preselected: false),
                   temp("wt", size: 9, preselected: true, worktree: true), temp("new", size: 3, preselected: true, recent: true)],
            downloads: nil, downloadsRoot: nil)
        #expect(groups.map(\.source) == [.developer, .tempFiles])
        #expect(groups[0].items.count == 1)
        #expect(groups[0].size == 10)
        #expect(groups[1].items.map(\.size) == [20])
        #expect(!groups.map(\.source).contains { $0.rawValue.contains("simulator") || $0.rawValue.contains("session") })
    }

    @Test("打开时每个来源都是勾上的，合计按勾选的来源算")
    func startsSelectedAndTotalsFollowSelection() {
        let model = ReclaimBatchModel(groups: groups(), run: Recorder().runner)
        #expect(model.selectedCount == 5)
        #expect(model.selectedSize == 270)
        model.setSelected(.developer, false)
        #expect(model.selectedCount == 3)
        #expect(model.selectedSize == 120)
    }

    @Test("取消勾选的来源不动")
    func uncheckedSourceIsUntouched() async {
        let recorder = Recorder()
        let model = ReclaimBatchModel(groups: groups(), run: recorder.runner)
        model.setSelected(.buildArtifacts, false)
        model.setSelected(.downloads, false)
        await model.start()
        #expect(recorder.calls.map(\.source) == [.developer, .tempFiles])
        #expect(model.result?.bySource[.buildArtifacts] == nil)
        #expect(model.phase == .finished)
    }

    @Test("某个来源失败时其他来源照常，结果里记下失败的来源")
    func failureDoesNotBlockOthers() async {
        let recorder = Recorder()
        recorder.outcomes[.buildArtifacts] = .failure
        recorder.outcomes[.developer] = ReclaimSourceOutcome(moved: 1, size: 100, skipped: 1)
        let model = ReclaimBatchModel(groups: groups(), run: recorder.runner)
        await model.start()
        #expect(recorder.calls.map(\.source) == [.developer, .buildArtifacts, .tempFiles, .downloads])
        #expect(model.result?.failedSources == [.buildArtifacts])
        #expect(model.result?.skipped == 1)
    }

    @Test("停止后不再开始后面的来源，已经做完的照常算进结果")
    func stopPreventsLaterSources() async {
        let recorder = Recorder()
        recorder.outcomes[.developer] = ReclaimSourceOutcome(moved: 2, size: 150)
        let model = ReclaimBatchModel(groups: groups(), run: recorder.runner)
        recorder.onCall = { source in if source == .developer { model.stop() } }
        await model.start()
        #expect(recorder.calls.map(\.source) == [.developer])
        #expect(model.result?.stopped == true)
        #expect(model.result?.hasUnstartedSources == true)
        #expect(model.result?.notStarted == 3)
        #expect(model.result?.moved == 2)
        #expect(model.phase == .finished)
    }

    @Test("最后一个来源全部处理完后才点停止：不算已停止，也不提示有来源未开始")
    func stopAfterLastSourceFinishedIsNotStopped() async {
        let recorder = Recorder()
        recorder.outcomes[.downloads] = ReclaimSourceOutcome(moved: 1, size: 20, skipped: 0, notStarted: 0)
        let single: [ReclaimBatchModel.Group] = [.init(source: .downloads, items: [item("x1", size: 20)])]
        let model = ReclaimBatchModel(groups: single, run: recorder.runner)
        recorder.onCall = { _ in model.stop() }
        await model.start()
        #expect(model.result?.stopped == false)
        #expect(model.result?.hasUnstartedSources == false)
        #expect(model.result?.notStarted == 0)
        #expect(model.result?.moved == 1)
    }

    @Test("停止时结果文案准确写出未处理项数，且只在真有未开始来源时提到后面的来源")
    func stoppedMessageReflectsActualState() {
        let currentOnly = ReclaimBatchModel.Result(moved: 100, size: 1000, skipped: 0, notStarted: 700,
                                                   stopped: true, hasUnstartedSources: false)
        let text1 = ReclaimBatchResultView.stoppedMessage(currentOnly)
        #expect(text1.contains("700"))
        #expect(!text1.contains("后面没开始的来源"))

        let withLater = ReclaimBatchModel.Result(moved: 2, size: 150, skipped: 0, notStarted: 3,
                                                 stopped: true, hasUnstartedSources: true)
        let text2 = ReclaimBatchResultView.stoppedMessage(withLater)
        #expect(text2.contains("3"))
        #expect(text2.contains("后面没开始的来源"))
    }

    @Test("批量清理运行时登记到 CleanupActivity，结束前视为正在清理")
    func reclaimBatchRegistersCleanupActivity() async {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let model = ReclaimBatchModel(groups: [.init(source: .developer, items: [item("d1", size: 10)])],
                                      run: { _, _, _ in
            entered.continuation.yield()
            for await _ in release.stream { break }
            return ReclaimSourceOutcome(moved: 1, size: 10)
        })
        let task = Task { await model.start() }
        for await _ in entered.stream { break }
        #expect(model.phase == .running)
        #expect(CleanupActivity.isBusy)
        release.continuation.yield()
        release.continuation.finish()
        await task.value
        #expect(model.phase == .finished)
    }

    @Test("概览底部文字：第一次检查进行中显示「正在检查…」，没在检查才显示「还没有检查过」")
    func lastCheckedTextShowsCheckingOnFirstScan() {
        #expect(CleanupOverviewView.lastCheckedText(lastCheckedAt: .distantPast, isChecking: true,
                                                    scheduledCheckDeferred: false) == "正在检查…")
        #expect(CleanupOverviewView.lastCheckedText(lastCheckedAt: .distantPast, isChecking: false,
                                                    scheduledCheckDeferred: false) == "还没有检查过")
    }

    @Test("三个清理模型的 rescan: false 在移动后不立刻触发重扫")
    func cleanWithRescanFalseSkipsTrailingScan() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let fm = FileManager.default

        // 1. DevCleanupModel
        let derived = home.url("Library/Developer/Xcode/DerivedData/Old-abc")
        try fm.createDirectory(at: derived, withIntermediateDirectories: true)
        try Data(count: 100).write(to: derived.appendingPathComponent("a"))
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-30 * 86_400)], ofItemAtPath: derived.path)
        let devScans = CallCounter()
        var devScanner = DevCacheScanner()
        devScanner.sizer = { _, _ in
            devScans.count += 1
            return 100
        }
        let dev = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev-log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, scanner: devScanner
        )
        await dev.scan()
        let devScansBefore = devScans.count
        #expect(await dev.trash(ids: Set(dev.report.candidates.map(\.id)), rescan: false))
        #expect(devScans.count == devScansBefore)

        // 2. ProjectArtifactsModel
        let repo = home.url("Documents/GitHub/app")
        try fm.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
        try "x".write(to: repo.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        let nm = repo.appendingPathComponent("node_modules")
        try fm.createDirectory(at: nm, withIntermediateDirectories: true)
        try Data(count: 100).write(to: nm.appendingPathComponent("a"))
        let oldDate = Date().addingTimeInterval(-40 * 86_400)
        for p in [nm.appendingPathComponent("a"), nm, repo.appendingPathComponent("package.json"),
                  repo.appendingPathComponent(".git"), repo] {
            try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: p.path)
        }
        let artScans = CallCounter()
        var artScanner = ProjectArtifactScanner()
        artScanner.repositories = { _ in
            artScans.count += 1
            return [repo]
        }
        artScanner.cargoLocks = { _ in nil }
        artScanner.buildRunning = { false }
        artScanner.runningProcessUsage = { [] }
        let artifacts = ProjectArtifactsModel(
            access: FakeHomeAccess(home: home.root), scanner: artScanner,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("art-log.json"))
        )
        await artifacts.scan()
        let artScansBefore = artScans.count
        #expect(await artifacts.remove(ids: Set(artifacts.items.map(\.id)), rescan: false))
        #expect(artScans.count == artScansBefore)

        // 3. TempFilesModel
        let tempRoot = try TestDirectory(); defer { tempRoot.cleanup() }
        let oldTemp = tempRoot.url("stale.tmp")
        try Data(count: 100).write(to: oldTemp)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldTemp.path)
        let tempScans = CallCounter()
        var tempScanner = TempScanner()
        tempScanner.sizer = { _, _ in
            tempScans.count += 1
            return 100
        }
        tempScanner.compilerRunning = { false }
        tempScanner.runningProcessUsage = { [] }
        // 回拨 mtime 改不了 ctime，测「旧项」时注入很早的到达时间。
        tempScanner.arrivalDate = { _ in .distantPast }
        let tempModel = TempFilesModel(
            access: CleanupCancellationTests.FakeTempAccess(shared: tempRoot.root),
            homeAccess: nil, requestAccess: { _ in false },
            mutator: FakeTrashMutator(trash: store.root),
            scanner: tempScanner,
            logStore: DevCleanupLog(url: store.url("temp-log.json"))
        )
        await tempModel.scan()
        let tempScansBefore = tempScans.count
        #expect(await tempModel.trash(ids: Set(tempModel.items.map { $0.id }), rescan: false))
        #expect(tempScans.count == tempScansBefore)
    }

    @Test("后台重扫按顺序跑完后才解除 isReclaimRescanning，期间按钮保持禁用")
    func backgroundRescanKeepsReclaimBusyUntilDone() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let gateEntered = AsyncStream<Void>.makeStream()
        let gateRelease = AsyncStream<Void>.makeStream()
        let overview = makeTestOverview(home: home.root, homeAccess: true)
        let app = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: UnavailableClassifier(), settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(), loginItems: NoopLoginItems(),
            notifications: SilentNotifications(), automaticallyBootstrap: false
        )
        var order: [String] = []
        overview.startReclaimRescan(sources: [.developer, .downloads]) {
            order.append("downloads")
            gateEntered.continuation.yield()
            for await _ in gateRelease.stream { break }
        }
        #expect(overview.isReclaimRescanning == true)
        #expect(CleanupOverviewView.isReclaimBusy(overview: overview, app: app) == true)
        for await _ in gateEntered.stream { break }
        #expect(order == ["downloads"])
        #expect(overview.isReclaimRescanning == true)
        #expect(CleanupOverviewView.isReclaimBusy(overview: overview, app: app) == true)
        gateRelease.continuation.yield()
        gateRelease.continuation.finish()
        await overview.waitForReclaimRescan()
        #expect(overview.isReclaimRescanning == false)
        #expect(CleanupOverviewView.isReclaimBusy(overview: overview, app: app) == false)
    }

    @Test("下载目录候选比对：只保留与确认时完全一致的项，同 ID 但内容或理由变了也算跳过")
    func matchingDownloadsRequiresExactEquality() {
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let v1 = FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: 100, modifiedAt: t1, statusChangedAt: t1)
        let v2 = FileVersion(identity: FileIdentity(deviceID: 1, fileID: 2), size: 200, modifiedAt: t2, statusChangedAt: t2)
        let same = CleanupCandidate(fileID: UUID(), relativePath: "a.dmg", version: v1,
                                    reason: .installer(installedApp: "A"), isSensitive: false, isPreselected: true)
        let changed = CleanupCandidate(fileID: UUID(), relativePath: "b.dmg", version: v1,
                                       reason: .installer(installedApp: "B"), isSensitive: false, isPreselected: true)
        let changedNow = CleanupCandidate(fileID: changed.fileID, relativePath: "b.dmg", version: v2,
                                          reason: .installer(installedApp: "B"), isSensitive: false, isPreselected: true)
        let reasonChanged = CleanupCandidate(fileID: UUID(), relativePath: "c.zip", version: v1,
                                             reason: .extractedArchive(folder: "c"), isSensitive: false, isPreselected: true)
        let reasonChangedNow = CleanupCandidate(fileID: reasonChanged.fileID, relativePath: "c.zip", version: v1,
                                                reason: .largeAndOld, isSensitive: false, isPreselected: false)
        let removed = CleanupCandidate(fileID: UUID(), relativePath: "d.part", version: v1,
                                       reason: .incompleteDownload, isSensitive: false, isPreselected: true)

        let result = ReclaimBatchModel.matchingDownloads(
            confirmed: [same, changed, reasonChanged, removed],
            current: [same, changedNow, reasonChangedNow]
        )
        #expect(result.ids == ["a.dmg"])
        #expect(result.skipped == 3)
    }

    @Test("下载目录后台刷新删掉一项后，其余确认过的项照常移到废纸篓；全部消失时算跳过不算失败；完成后后台重扫")
    func downloadsBatchHandlesRefreshAndRescansAfterward() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let home = try TestDirectory(); defer { home.cleanup() }
        let fm = FileManager.default
        let oldDate = Date().addingTimeInterval(-30 * 86_400)
        for name in ["keep.part", "gone.part"] {
            let url = dir.url(name)
            try Data(name.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
        let scanCount = CallCounter()
        let dropGone = CallCounter()
        let releaseRescan = DispatchSemaphore(value: 0)
        let scanEntered = AsyncStream<Void>.makeStream()
        let blockRescan = CallCounter()
        let runScan: CleanupScanRun = { root, grantID, snapshot, now, _ in
            scanCount.count += 1
            if blockRescan.count > 0 {
                scanEntered.continuation.yield()
                _ = releaseRescan.wait(timeout: .now() + 10)
            }
            let report = CleanupService.scan(root: root, grantID: grantID, snapshot: snapshot, now: now,
                                             installedAppNames: [], hashCache: nil, isCancelled: { false })
            if dropGone.count > 0 {
                return CleanupReport(candidates: report.candidates.filter { $0.relativePath != "gone.part" },
                                     scannedAt: report.scannedAt)
            }
            return report
        }
        var settings = AppSettings.default
        settings.autoSortEnabled = false
        let app = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false, mutator: FakeTrashMutator(trash: trash.root),
            cleanupScan: runScan, isSystemBusy: { false }
        )
        await app.bootstrap()
        await app.authorize(url: dir.root)
        app.startScan()
        await app.waitUntilIdle()
        await app.scanForCleanup()
        #expect(app.cleanupReport.candidates.count == 2)

        let overview = makeTestOverview(home: home.root, homeAccess: true)
        let batch = ReclaimBatchModel.make(overview: overview, app: app)

        // 模拟后台刷新后少了一个已删文件（gone.part），并让结束后的重扫先卡在 gate 上。
        dropGone.count = 1
        await app.scanForCleanup()
        #expect(app.cleanupReport.candidates.map(\.relativePath) == ["keep.part"])
        blockRescan.count = 1

        await batch.start()
        // 结果立即出来，不等后台重扫。
        #expect(batch.phase == .finished)
        #expect(batch.result?.moved == 1)
        #expect(batch.result?.skipped == 1)
        #expect(batch.result?.failedSources.isEmpty == true)
        #expect(overview.isReclaimRescanning == true)
        #expect(!fm.fileExists(atPath: dir.url("keep.part").path))

        // 后台确实发起了下载目录重扫，放行后报告更新。
        for await _ in scanEntered.stream { break }
        releaseRescan.signal()
        await overview.waitForReclaimRescan()
        #expect(overview.isReclaimRescanning == false)
        #expect(app.cleanupReport.candidates.isEmpty)

        // 如果确认过的项在刷新后全部消失：返回跳过而不是失败。
        let staleCandidate = CleanupCandidate(
            fileID: UUID(), relativePath: "missing.part",
            version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: 99),
                                 size: 10, modifiedAt: oldDate, statusChangedAt: oldDate),
            reason: .incompleteDownload, isSensitive: false, isPreselected: true
        )
        let allGone = await ReclaimBatchModel.runDownloads(confirmed: [staleCandidate], app: app, stop: StopFlag())
        #expect(allGone.failed == false)
        #expect(allGone.moved == 0)
        #expect(allGone.skipped == 1)
    }

    @Test("下载目录核对时遇到停止标记：未处理的项计入 notStarted，不算 skipped")
    func downloadsUserStoppedCountedAsNotStarted() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let oldDate = Date().addingTimeInterval(-30 * 86_400)
        for name in ["a.part", "b.part", "c.part"] {
            let url = dir.url(name)
            try Data(name.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
        var settings = AppSettings.default
        settings.autoSortEnabled = false
        let app = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false, mutator: FakeTrashMutator(trash: trash.root),
            isSystemBusy: { false }
        )
        await app.bootstrap()
        await app.authorize(url: dir.root)
        app.startScan()
        await app.waitUntilIdle()
        await app.scanForCleanup()
        #expect(app.cleanupReport.candidates.count == 3)

        let stop = StopFlag()
        stop.set()
        let outcome = await ReclaimBatchModel.runDownloads(confirmed: app.cleanupReport.candidates, app: app, stop: stop)
        #expect(outcome.moved == 0)
        #expect(outcome.skipped == 0)
        #expect(outcome.notStarted == 3)
        #expect(outcome.failed == false)
    }

    @Test("确认后新出现的项不被清掉：交给清理函数的就是打开窗口时的那份清单")
    func laterItemsAreNotAdded() async {
        let recorder = Recorder()
        let model = ReclaimBatchModel(groups: groups(), run: recorder.runner)
        // 确认之后又扫出新的建议项：窗口里的清单不变。
        let later = ReclaimSuggestions.groups(
            dev: DevCleanupReport(candidates: [candidate("new", size: 999, preselected: true)], notices: [], scannedAt: .now),
            artifacts: [], temp: [], downloads: nil, downloadsRoot: nil)
        #expect(!later.isEmpty)
        await model.start()
        #expect(recorder.calls.first { $0.source == .developer }?.ids == ["d1", "d2"])
        #expect(!recorder.calls.contains { $0.ids.contains(later[0].items[0].id) })
    }

    @Test("结果数字：移走几项、多大、几项没动，按各来源相加；结束时通知概览刷新")
    func resultTotalsAndDidFinish() async {
        let recorder = Recorder()
        recorder.outcomes = [.developer: .init(moved: 2, size: 150, skipped: 0),
                             .buildArtifacts: .init(moved: 1, size: 60, skipped: 1),
                             .tempFiles: .init(moved: 0, size: 0, skipped: 1),
                             .downloads: .init(moved: 1, size: 20, skipped: 0)]
        var finished = 0
        let model = ReclaimBatchModel(groups: groups(), run: recorder.runner, didFinish: { finished += 1 })
        await model.start()
        #expect(model.result?.moved == 4)
        #expect(model.result?.size == 230)
        #expect(model.result?.skipped == 2)
        #expect(model.result?.failedSources.isEmpty == true)
        #expect(finished == 1)
        // 已经结束，再点一次不会重复执行。
        await model.start()
        #expect(recorder.calls.count == 4)
    }

    @Test("确认后重新扫描：降级为非建议项的缓存不动、消失的项计入跳过，全部失去建议时也不报失败")
    func runnerFiltersOutNoLongerSuggestedAndRemovedItems() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let fm = FileManager.default
        let oldDate = Date().addingTimeInterval(-30 * 86_400)

        let homebrewDir = home.url("Library/Caches/Homebrew")
        let homebrewFile = homebrewDir.appendingPathComponent("old.tar")
        let npmDir = home.url(".npm/_cacache")
        let npmFile = npmDir.appendingPathComponent("old.bin")
        let derived = home.url("Library/Developer/Xcode/DerivedData/Keep-abc")
        let derivedFile = derived.appendingPathComponent("a")

        for (dir, file) in [(homebrewDir, homebrewFile), (npmDir, npmFile), (derived, derivedFile)] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(count: 100).write(to: file)
            try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: file.path)
            try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: dir.path)
        }

        let dev = DevCleanupModel(
            access: FakeHomeAccess(home: home.root),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev-log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false }, requestHome: { false }
        )
        let overview = CleanupOverviewModel(
            dev: dev,
            scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: UserDefaults(suiteName: "TidyMacTests.reclaimFilter.\(UUID().uuidString)")!,
            readCapacity: { DiskCapacity(total: 100_000_000_000, available: 50_000_000_000, purgeable: 0) },
            isSystemBusy: { false }
        )
        let app = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: UnavailableClassifier(), settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(), loginItems: NoopLoginItems(),
            notifications: SilentNotifications(), automaticallyBootstrap: false
        )

        await dev.scan()
        let initialIDs = Set(dev.report.candidates.filter { $0.isPreselected && $0.blockedBy == nil }.map(\.id))
        #expect(initialIDs.count == 3)

        let batch = ReclaimBatchModel.make(overview: overview, app: app)

        // 模拟打开弹窗后：homebrew 缓存刚被使用降级为非建议项，npm 缓存消失，DerivedData 仍为建议项。
        let now = Date()
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: homebrewFile.path)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: homebrewDir.path)
        try fm.removeItem(at: npmDir)
        await dev.scan()

        let demoted = try #require(dev.report.candidates.first { $0.targetID == "homebrew.cache" })
        #expect(demoted.isPreselected == false)
        #expect(demoted.blockedBy == nil)
        #expect(!dev.report.candidates.contains { $0.targetID == "npm.cache" })

        await batch.start()
        #expect(batch.result?.moved == 1)
        #expect(batch.result?.skipped == 2)
        #expect(batch.result?.failedSources.isEmpty == true)
        #expect(fm.fileExists(atPath: homebrewFile.path))
        #expect(!fm.fileExists(atPath: derived.path))

        // 全部项在确认后都失去建议或消失：返回跳过而不是失败。
        let dropAllDir = home.url("Library/Developer/Xcode/DerivedData/DropAll-xyz")
        let dropAllFile = dropAllDir.appendingPathComponent("a")
        try fm.createDirectory(at: dropAllDir, withIntermediateDirectories: true)
        try Data(count: 100).write(to: dropAllFile)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: dropAllFile.path)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: dropAllDir.path)
        await dev.scan()

        let batchAllGone = ReclaimBatchModel.make(overview: overview, app: app)
        try fm.removeItem(at: dropAllDir)
        await dev.scan()
        await batchAllGone.start()
        #expect(batchAllGone.result?.moved == 0)
        #expect(batchAllGone.result?.skipped == 1)
        #expect(batchAllGone.result?.failedSources.isEmpty == true)
    }

    @Test("清理建议项弹窗打开时按钮保持禁用，状态归概览模型持有")
    func reclaimBatchOnOverviewDisablesButton() {
        let home = FileManager.default.temporaryDirectory
        let overview = makeTestOverview(home: home, homeAccess: true)
        let app = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: UnavailableClassifier(), settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(), loginItems: NoopLoginItems(),
            notifications: SilentNotifications(), automaticallyBootstrap: false
        )
        #expect(!CleanupOverviewView.isReclaimBusy(overview: overview, app: app))
        overview.reclaimBatch = ReclaimBatchModel(groups: groups(), run: Recorder().runner)
        #expect(CleanupOverviewView.isReclaimBusy(overview: overview, app: app))
        overview.reclaimBatch = nil
        #expect(!CleanupOverviewView.isReclaimBusy(overview: overview, app: app))
    }

    @Test("下载目录唯一建议项在确认后被外部删掉：算跳过，不算失败")
    func downloadsAllVanishedWithoutRescanCountsAsSkipped() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let fm = FileManager.default
        let oldDate = Date().addingTimeInterval(-30 * 86_400)
        let onlyFile = dir.url("only.part")
        try Data("part".utf8).write(to: onlyFile)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: onlyFile.path)

        var settings = AppSettings.default
        settings.autoSortEnabled = false
        let app = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false, mutator: FakeTrashMutator(trash: trash.root),
            isSystemBusy: { false }
        )
        await app.bootstrap()
        await app.authorize(url: dir.root)
        app.startScan()
        await app.waitUntilIdle()
        await app.scanForCleanup()
        #expect(app.cleanupReport.candidates.count == 1)

        // 不重扫，直接模拟用户在 Finder 里删掉了唯一建议项。
        try fm.removeItem(at: onlyFile)
        let outcome = await ReclaimBatchModel.runDownloads(confirmed: app.cleanupReport.candidates, app: app, stop: StopFlag())
        #expect(outcome.failed == false)
        #expect(outcome.moved == 0)
        #expect(outcome.skipped == 1)
        #expect(outcome.notStarted == 0)
    }

    @Test("下载目录执行时记录写入失败：标记中断、未开始项计入 notStarted、待核对项不算已移走")
    func downloadsLoggingFailureReportsPendingAndNotStarted() async throws {
        final class FailAppendRepository: Repository, @unchecked Sendable {
            private let base = InMemoryRepository()
            private let lock = NSLock()
            private var _failAppend = false
            var failAppend: Bool {
                get { lock.withLock { _failAppend } }
                set { lock.withLock { _failAppend = newValue } }
            }
            func snapshot() async -> RepositorySnapshot { await base.snapshot() }
            func upsertGrant(_ grant: DirectoryGrant) async throws { try await base.upsertGrant(grant) }
            func removeGrant(id: UUID) async throws { try await base.removeGrant(id: id) }
            func applyScanResult(grantID: UUID, discovered: [FileRecord], vanishedFileIDs: [UUID]) async throws {
                try await base.applyScanResult(grantID: grantID, discovered: discovered, vanishedFileIDs: vanishedFileIDs)
            }
            func saveSuggestions(_ suggestions: [Suggestion]) async throws { try await base.saveSuggestions(suggestions) }
            func updateSuggestionStatus(ids: [UUID], status: SuggestionStatus) async throws {
                try await base.updateSuggestionStatus(ids: ids, status: status)
            }
            func saveEnhancedSuggestion(_ suggestion: Suggestion, expectedBaseSuggestionID: UUID, expectedFileVersion: FileVersion) async throws -> Bool {
                try await base.saveEnhancedSuggestion(suggestion, expectedBaseSuggestionID: expectedBaseSuggestionID, expectedFileVersion: expectedFileVersion)
            }
            func saveDecision(_ decision: UserDecision) async throws { try await base.saveDecision(decision) }
            func saveDecisions(_ decisions: [UserDecision]) async throws { try await base.saveDecisions(decisions) }
            func removeDecisions(forFileID fileID: UUID) async throws { try await base.removeDecisions(forFileID: fileID) }
            func removeDecision(id: UUID) async throws { try await base.removeDecision(id: id) }
            func removeIgnoreDecisions(fileID: UUID, identity: FileIdentity) async throws {
                try await base.removeIgnoreDecisions(fileID: fileID, identity: identity)
            }
            func removeDecisions(kind: DecisionKind, fileID: UUID, identity: FileIdentity) async throws {
                try await base.removeDecisions(kind: kind, fileID: fileID, identity: identity)
            }
            func savePlan(_ plan: OperationPlan) async throws { try await base.savePlan(plan) }
            func updatePlan(_ plan: OperationPlan) async throws { try await base.updatePlan(plan) }
            func appendRecord(_ record: OperationRecord) async throws { try await base.appendRecord(record) }
            func appendRecordAndUpdatePlan(_ record: OperationRecord, plan: OperationPlan) async throws {
                if failAppend { throw PersistenceError.writeFailed }
                try await base.appendRecordAndUpdatePlan(record, plan: plan)
            }
            func updateRecord(_ record: OperationRecord) async throws { try await base.updateRecord(record) }
            func savePreferenceRule(_ rule: PreferenceRule) async throws { try await base.savePreferenceRule(rule) }
            func deletePreferenceRule(id: UUID) async throws { try await base.deletePreferenceRule(id: id) }
            func remapDeviceID(grantID: UUID, from oldDeviceID: UInt64, to newDeviceID: UInt64) async throws -> Bool {
                try await base.remapDeviceID(grantID: grantID, from: oldDeviceID, to: newDeviceID)
            }
            func clearOperationHistory() async throws { try await base.clearOperationHistory() }
            func clearSuggestionCache() async throws { try await base.clearSuggestionCache() }
            func resetAll() async throws { try await base.resetAll() }
        }

        let dir = try TestDirectory(); defer { dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let home = try TestDirectory(); defer { home.cleanup() }
        let fm = FileManager.default
        let oldDate = Date().addingTimeInterval(-30 * 86_400)
        for name in ["a.part", "b.part"] {
            let url = dir.url(name)
            try Data(name.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }

        let repo = FailAppendRepository()
        var settings = AppSettings.default
        settings.autoSortEnabled = false
        let app = AppModel(
            repository: repo, access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false, mutator: FakeTrashMutator(trash: trash.root),
            isSystemBusy: { false }
        )
        await app.bootstrap()
        await app.authorize(url: dir.root)
        app.startScan()
        await app.waitUntilIdle()
        await app.scanForCleanup()
        #expect(app.cleanupReport.candidates.count == 2)

        repo.failAppend = true
        let overview = makeTestOverview(home: home.root, homeAccess: false)
        let batch = ReclaimBatchModel.make(overview: overview, app: app)
        await batch.start()

        let result = try #require(batch.result)
        #expect(result.loggingFailed == true)
        #expect(result.moved == 0)
        #expect(result.pending == 1)
        #expect(result.notStarted == 1)
        #expect(result.skipped == 0)
        #expect(result.stopped == false)
        #expect(ReclaimBatchResultView.title(result) == "清理已中断")
        let withPending = ReclaimBatchResultView.loggingFailureMessage(result)
        #expect(withPending.contains("1"))
        #expect(withPending.contains("待核对"))
        #expect(withPending.contains("整理记录"))

        let noPending = ReclaimBatchModel.Result(moved: 0, size: 0, skipped: 0, notStarted: 2, pending: 0, loggingFailed: true)
        let noPendingMessage = ReclaimBatchResultView.loggingFailureMessage(noPending)
        #expect(noPendingMessage.contains("2"))
        #expect(!noPendingMessage.contains("待核对"))
        #expect(ReclaimBatchResultView.title(ReclaimBatchModel.Result(stopped: true)) == "已停止")
        #expect(ReclaimBatchResultView.title(ReclaimBatchModel.Result()) == "清理完成")
    }
}
