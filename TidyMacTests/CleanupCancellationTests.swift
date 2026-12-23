import Foundation
import Testing
@testable import TidyMac

/// 一个能「卡住」的量大小函数：armed 之后，第一次被调用时置 entered，然后一直转到被取消（最多 10 秒，防测试挂死）。
/// 取消检查靠的是 sizer 收到的 isCancelled：外层任务的取消没传进来，它就转满 10 秒、`sawCancel` 不会置位。
final class SpinningSizer: @unchecked Sendable {
    let armed = StopFlag()
    let entered = StopFlag()
    let sawCancel = StopFlag()
    private let lock = NSLock()
    private var spinsLeft = 1

    func spinIfArmed(_ isCancelled: @Sendable () -> Bool) -> Bool {
        guard armed.isSet, lock.withLock({ defer { spinsLeft -= 1 }; return spinsLeft > 0 }) else { return false }
        entered.set()
        let deadline = Date().addingTimeInterval(10)
        while !isCancelled(), Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        if isCancelled() { sawCancel.set() }
        return true
    }

    /// 等 sizer 进来（最多 5 秒）。
    func waitUntilEntered() async throws {
        let deadline = Date().addingTimeInterval(5)
        while !entered.isSet, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(entered.isSet)
    }
}

/// 第一次被调用时卡住，直到 `release()`；之后不再卡。
/// 用来把扫描停在「正在跑」的状态，再让它**正常结束**（不是被取消），复现「新请求接上了旧扫描」的竞态。
final class FirstCallBlocker: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    let entered = StopFlag()
    private let lock = NSLock()
    private var used = false

    func blockIfFirst() {
        let first = lock.withLock { defer { used = true }; return !used }
        guard first else { return }
        entered.set()
        semaphore.wait()
    }

    func release() { semaphore.signal() }

    func waitUntilEntered() async throws {
        let deadline = Date().addingTimeInterval(5)
        while !entered.isSet, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(entered.isSet)
    }
}

/// 可以中途多授权一个位置的临时文件夹访问层（模拟用户点「授权系统临时文件夹」）。
final class GrantingTempAccess: TempRootAccessing, @unchecked Sendable {
    let shared: URL
    let user: URL
    private let lock = NSLock()
    private var granted: Set<TempRoot> = [.shared]

    init(shared: URL, user: URL) {
        self.shared = shared
        self.user = user
    }

    func allow(_ root: TempRoot) { lock.withLock { _ = granted.insert(root) } }
    func grantedRoots() -> Set<TempRoot> { lock.withLock { granted } }

    func begin(_ root: TempRoot) -> (url: URL, end: @Sendable () -> Void)? {
        guard lock.withLock({ granted.contains(root) }) else { return nil }
        switch root {
        case .shared: return (shared, {})
        case .user: return (user, {})
        default: return nil
        }
    }
}

/// 可以中途授权整个个人文件夹的开发者空间访问层（模拟用户点「授权个人文件夹」）。
final class GrantingDevAccess: DevRootAccessing, @unchecked Sendable {
    let home: URL
    private let lock = NSLock()
    private var granted: Set<DevRoot>

    init(home: URL, granted: Set<DevRoot>) {
        self.home = home
        self.granted = granted
    }

    func grantAll() { lock.withLock { granted = Set(DevRoot.allCases) } }
    var hasHomeAccess: Bool { lock.withLock { granted == Set(DevRoot.allCases) } }
    func grantedRoots() -> Set<DevRoot> { lock.withLock { granted } }

    func beginHome() -> (url: URL, end: @Sendable () -> Void)? {
        hasHomeAccess ? (home, {}) : nil
    }

    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? {
        guard lock.withLock({ granted.contains(root) }) else { return nil }
        return (home.appendingPathComponent(root.homeRelativePath, isDirectory: true), {})
    }
}

/// 记下后台工作里读到的任务优先级。运行时在「高优先级任务等低优先级分离任务」时会把后者提级，
/// 所以 `await Task.detached(priority: .utility) { }.value` 里读到的是 userInitiated；用 runDetached / runCancellable 才是 utility。
final class PriorityProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [UInt8] = []

    func record() { lock.withLock { seen.append(Task.currentPriority.rawValue) } }
    var count: Int { lock.withLock { seen.count } }

    /// 记到过，而且每次都不高于 `ceiling`。
    func allAtMost(_ ceiling: TaskPriority) -> Bool {
        lock.withLock { !seen.isEmpty && seen.allSatisfy { $0 <= ceiling.rawValue } }
    }
    var summary: String { lock.withLock { "\(seen)" } }
}

@MainActor
@Suite("清理扫描：取消真的传到磁盘遍历")
struct CleanupCancellationTests {
    @Test("扫描名额：两个人都要「请求之后才开始」的扫描时，后一个要等它跑完；它被取消了就自己接着扫")
    func freshWaitersShareOnlyACompletedScan() async throws {
        func settle() async { for _ in 0..<50 { await Task.yield() } }
        let gate = ScanGate()
        #expect(await gate.acquire())                      // 请求之前就在跑的那次
        var answers: [Bool] = []
        let waiters = (0..<2).map { _ in
            Task { @MainActor in answers.append(await gate.acquire(requireFresh: true)) }
        }
        await settle()
        #expect(answers.isEmpty)

        gate.finish(discarded: false)                      // 旧的跑完了，不能拿来当结果：第一个去扫
        await settle()
        #expect(answers == [true], "第二个还得等：新的那次刚开始，还没跑完")

        gate.finish(discarded: true)                       // 新的那次被取消：轮到第二个自己扫
        await settle()
        #expect(answers == [true, true])
        gate.finish(discarded: false)
        for waiter in waiters { await waiter.value }

        // 新的那次正常跑完时，几个人共用它，不重复扫。
        #expect(await gate.acquire())
        answers = []
        let sharing = (0..<3).map { _ in
            Task { @MainActor in answers.append(await gate.acquire(requireFresh: true)) }
        }
        await settle()
        gate.finish(discarded: false)
        await settle()
        #expect(answers == [true])
        gate.finish(discarded: false)
        for waiter in sharing { await waiter.value }
        #expect(answers == [true, false, false])
    }

    private func makeDirs(_ home: URL, _ paths: [String]) throws {
        for path in paths {
            let url = home.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(count: 3_000).write(to: url.appendingPathComponent("blob.bin"))
        }
    }

    @Test("runCancellable：外层任务取消后，里面的 isCancelled 变 true（裸 Task.detached 做不到）")
    func helperForwardsCancellation() async throws {
        let entered = StopFlag()
        let sawCancel = StopFlag()
        let task = Task {
            await runCancellable(priority: .utility) { isCancelled in
                entered.set()
                let deadline = Date().addingTimeInterval(10)
                while !isCancelled(), Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
                if isCancelled() { sawCancel.set() }
                return 1
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while !entered.isSet, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        _ = await task.value
        #expect(sawCancel.isSet)
    }

    @Test("SpaceAnalyzer：取消时正在量的文件夹被打断，截断的大小不当成结果")
    func analyzerDiscardsInterruptedSize() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try makeDirs(home.root, ["Alpha", "Beta"])
        let spin = SpinningSizer()
        spin.armed.set()
        var analyzer = SpaceAnalyzer()
        analyzer.sizer = { url, isCancelled in
            // Beta 卡住直到被取消，取消后返回一个截断的大小；Alpha 马上量完。
            if url.lastPathComponent == "Beta", spin.spinIfArmed(isCancelled) { return 999 }
            return 10
        }
        let task = Task { [analyzer] in
            await runCancellable(priority: .utility) { isCancelled in
                analyzer.measure(home: home.root, now: .now, isCancelled: isCancelled)
            }
        }
        try await spin.waitUntilEntered()
        task.cancel()
        let result = await task.value
        #expect(spin.sawCancel.isSet)
        #expect(!result.items.contains { $0.homeRelativePath == "Beta" }, "量到一半的 Beta 不能带着截断的大小出现")
        #expect(!result.items.contains { $0.size == 999 })
    }

    @Test("概览：取消空间分布测量后，磁盘遍历停下，界面保留上一次的结果，也不写盘")
    func overviewKeepsPreviousBreakdownOnCancel() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, ["Documents"])
        let previous = SpaceBreakdown(items: [SpaceItem(homeRelativePath: "Old", size: 77)], unmeasured: [],
                                      measuredAt: Date(timeIntervalSince1970: 1))
        let storeFile = SpaceBreakdownStore(url: store.url("space.json"))
        storeFile.save(previous)
        let spin = SpinningSizer()
        var analyzer = SpaceAnalyzer()
        analyzer.sizer = { _, isCancelled in spin.spinIfArmed(isCancelled) ? 999 : 5 }
        let access = FakeHomeAccess(home: home.root)
        let dev = DevCleanupModel(access: access, mutator: FakeTrashMutator(trash: store.root),
                                  logStore: DevCleanupLog(url: store.url("log.json")),
                                  runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, requestHome: { false })
        let name = "TidyMacTests.cancel.\(UUID().uuidString)"
        let overview = CleanupOverviewModel(
            dev: dev, scanDownloads: { _ in }, analyzer: analyzer, store: storeFile,
            defaults: UserDefaults(suiteName: name)!, now: { Date(timeIntervalSince1970: 1_800_000_000) },
            readCapacity: { nil }, isSystemBusy: { false })
        #expect(overview.breakdown == previous)

        spin.armed.set()
        overview.measureBreakdown()
        try await spin.waitUntilEntered()
        overview.cancelBreakdown()
        await overview.waitForBreakdown()

        #expect(spin.sawCancel.isSet, "取消要传到正在量的文件夹，而不是等它量完")
        #expect(!overview.isMeasuring)
        #expect(overview.breakdown == previous)
        #expect(storeFile.load() == previous)
    }

    @Test("开发者空间：再扫一次会停掉上一次还在补算大小的遍历")
    func secondScanStopsPreviousNoticeSizing() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, [".cache/huggingface"])
        let spin = SpinningSizer()
        spin.armed.set()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "huggingface", spin.spinIfArmed(isCancelled) { return 999 }
            return 7
        }
        let model = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, scanner: scanner)

        await model.scan()                  // 出结果，随后在后台补算「模型文件」的大小，卡在 sizer 里
        try await spin.waitUntilEntered()
        #expect(model.isMeasuringNotices)
        await model.scan()                  // 重新检查：要停掉上一次的遍历
        await model.waitForNoticeSizes()
        // sizer 每毫秒才轮询一次取消，新扫描可能比它还快：最多等 5 秒让被取消的遍历自己看到。
        let seenBy = Date().addingTimeInterval(5)
        while !spin.sawCancel.isSet, Date() < seenBy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(spin.sawCancel.isSet)
        #expect(!model.isMeasuringNotices)
        #expect(model.report.notices.first { $0.targetID == "huggingface.models" }?.size == 7,
                "上一次被打断的大小(999)不能写进结果")
    }

    @Test("开发者空间：扫描中途取消，保留上一次的结果")
    func cancelledScanKeepsPreviousReport() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])
        let spin = SpinningSizer()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "Old-abc", spin.spinIfArmed(isCancelled) { return 999 }
            return 7
        }
        let model = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, scanner: scanner)
        await model.scan()
        let previous = model.report
        #expect(previous.candidates.count == 1)

        spin.armed.set()
        let task = Task { await model.scan() }
        try await spin.waitUntilEntered()
        task.cancel()
        await task.value

        #expect(spin.sawCancel.isSet)
        #expect(!model.isScanning)
        #expect(model.report == previous)
    }

    @Test("概览：暂停会停掉正在跑的定时检查；暂停前又来过一次定时器也不会在暂停后接着扫")
    func pauseCancelsRunningScheduledCheck() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])
        let spin = SpinningSizer()
        spin.armed.set()
        var devScanner = DevCacheScanner()
        devScanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "Old-abc", spin.spinIfArmed(isCancelled) { return 999 }
            return 7
        }
        let dev = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, scanner: devScanner)
        let downloads = CallCounter()
        let paused = BusyFlag()
        let name = "TidyMacTests.pausesched.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let past = Date(timeIntervalSince1970: 1_000_000)
        defaults.set(past, forKey: CleanupOverviewModel.lastCheckKey)
        let overview = CleanupOverviewModel(
            dev: dev,
            scanDownloads: { _ in downloads.count += 1 },
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: defaults, now: { past.addingTimeInterval(2 * 86_400) },
            readCapacity: { nil }, isSystemBusy: { false }, isPaused: { paused.value })
        let before = overview.lastCheckedAt

        let scheduled = Task { await overview.runScheduledCheckIfDue() }
        try await spin.waitUntilEntered()       // 卡在开发者空间的扫描里
        // 暂停之前定时器又滴答了一次：这次不能再排进 ScanGate，否则暂停之后它接着扫。
        let secondTick = Task { await overview.runScheduledCheckIfDue() }
        await Task.yield()
        #expect(downloads.count == 0)

        paused.value = true
        overview.cancelScheduledCheck()
        await scheduled.value
        await secondTick.value

        #expect(spin.sawCancel.isSet, "暂停要传到正在走的磁盘遍历，而不是等它扫完")
        #expect(downloads.count == 0, "暂停之后不该再开始下一个阶段")
        #expect(!overview.isChecking)
        #expect(overview.lastCheckedAt == before, "被停掉的检查不算检查过")

        // 暂停期间定时器再滴答，也不扫。
        await overview.runScheduledCheckIfDue()
        #expect(downloads.count == 0)

        // 恢复之后，下一次到点照常检查。
        paused.value = false
        await overview.runScheduledCheckIfDue()
        await overview.waitForBreakdown()
        #expect(downloads.count == 1)
        #expect(overview.lastCheckedAt == past.addingTimeInterval(2 * 86_400))
    }

    @Test("概览：检查在中途被取消后，不再开始 AI 会话扫描，也不算「检查过」")
    func cancelledOverviewCheckSkipsSessionScan() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let sessionFile = home.url(".codex/sessions/rollout-overview-cancel.jsonl")
        try FileManager.default.createDirectory(at: sessionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: sessionFile)
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])

        let spin = SpinningSizer()
        spin.armed.set()
        var devScanner = DevCacheScanner()
        devScanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "Old-abc", spin.spinIfArmed(isCancelled) { return 999 }
            return 7
        }
        let dev = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("log.json")),
            runningApps: { [] }, requestAccess: { _ in false }, scanner: devScanner)
        let sessionEntered = StopFlag()
        var sessionScanner = AgentSessionScanner()
        sessionScanner.sizer = { _, _ in sessionEntered.set(); return 1 }
        let sessions = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: store.url("sessions-log.json")), cache: nil, scanner: sessionScanner)
        let name = "TidyMacTests.cancelcheck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let overview = CleanupOverviewModel(
            dev: dev, sessions: sessions, scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: defaults, now: { Date(timeIntervalSince1970: 1_800_000_000) },
            readCapacity: { nil }, isSystemBusy: { false })
        let before = overview.lastCheckedAt

        let task = Task { await overview.check() }
        try await spin.waitUntilEntered()      // 卡在开发者空间的扫描里
        task.cancel()
        await task.value

        #expect(spin.sawCancel.isSet)
        #expect(!sessionEntered.isSet, "检查已被取消，不该再去解析 AI 会话")
        #expect(sessions.report == .empty)
        #expect(!overview.isChecking)
        #expect(overview.lastCheckedAt == before)
    }

    @Test("工作树：扫描中途取消，磁盘遍历停下，保留上一次的结果")
    func worktreesCancel() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let tree = home.root.appendingPathComponent("Documents/GitHub/app-wt/feature")
        try makeDirs(home.root, ["Documents/GitHub/app-wt/feature"])
        let admin = home.url("Documents/GitHub/app/.git/worktrees/feature")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try (tree.path + "/.git\n").write(to: admin.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/feat/x\n".write(to: admin.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let spin = SpinningSizer()
        var scanner = WorktreeScanner()
        scanner.sizer = { _, isCancelled in spin.spinIfArmed(isCancelled) ? 999 : 5 }
        let model = WorktreesModel(access: FakeHomeAccess(home: home.root), scanner: scanner)
        await model.scan()
        let previous = model.worktrees
        #expect(previous.count == 1)
        let firstScan = model.scannedAt

        spin.armed.set()
        let task = Task { await model.scan() }
        try await spin.waitUntilEntered()
        task.cancel()
        await task.value

        #expect(spin.sawCancel.isSet)
        #expect(!model.isScanning)
        #expect(model.worktrees == previous)
        #expect(model.scannedAt == firstScan)
    }

    @Test("模拟器：扫描中途取消，磁盘遍历停下，保留上一次的结果")
    func simulatorsCancel() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let udid = "00000000-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
        try makeDirs(home.root, ["Library/Developer/CoreSimulator/Devices/\(udid)/data"])
        let spin = SpinningSizer()
        var scanner = SimulatorScanner()
        scanner.deviceSizer = { _, prefixes, isCancelled in
            (spin.spinIfArmed(isCancelled) ? 999 : 5, Array(repeating: 0, count: prefixes.count))
        }
        let name = "TidyMacTests.cancelsim.\(UUID().uuidString)"
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), scanner: scanner,
                                    defaults: UserDefaults(suiteName: name)!,
                                    logStore: DevCleanupLog(url: home.url("log.json")),
                                    isSimulatorAppRunning: { false })
        await model.scan()
        let previous = model.devices
        #expect(previous.count == 1)
        let firstScan = model.scannedAt

        spin.armed.set()
        let task = Task { await model.scan() }
        try await spin.waitUntilEntered()
        task.cancel()
        await task.value

        #expect(spin.sawCancel.isSet)
        #expect(!model.isScanning)
        #expect(model.devices == previous)
        #expect(model.scannedAt == firstScan)
    }

    @Test("构建产物：扫描中途取消，磁盘遍历停下，保留上一次的结果")
    func artifactsCancel() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = home.root.appendingPathComponent("Documents/GitHub/app")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
        try "{}".write(to: repo.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try makeDirs(home.root, ["Documents/GitHub/app/node_modules"])
        let spin = SpinningSizer()
        var scanner = ProjectArtifactScanner()
        scanner.sizer = { _, isCancelled in spin.spinIfArmed(isCancelled) ? 999 : 5 }
        let model = ProjectArtifactsModel(access: FakeHomeAccess(home: home.root), scanner: scanner,
                                          mutator: FakeTrashMutator(trash: home.root),
                                          logStore: DevCleanupLog(url: home.url("log.json")))
        await model.scan()
        let previous = model.items
        #expect(previous.count == 1)
        let firstScan = model.scannedAt

        spin.armed.set()
        let task = Task { await model.scan() }
        try await spin.waitUntilEntered()
        task.cancel()
        await task.value

        #expect(spin.sawCancel.isSet)
        #expect(!model.isScanning)
        #expect(model.items == previous)
        #expect(model.scannedAt == firstScan)
    }

    // MARK: 临时文件与下载目录：取消也要传到磁盘遍历

    struct FakeTempAccess: TempRootAccessing {
        let shared: URL
        func grantedRoots() -> Set<TempRoot> { [.shared] }
        func begin(_ root: TempRoot) -> (url: URL, end: @Sendable () -> Void)? {
            root == .shared ? (shared, {}) : nil
        }
    }

    private func tempModel(_ dir: TestDirectory, scanner: TempScanner) -> TempFilesModel {
        TempFilesModel(access: FakeTempAccess(shared: dir.root), requestAccess: { _ in false },
                       mutator: FakeTrashMutator(trash: dir.root), scanner: scanner,
                       logStore: DevCleanupLog(url: dir.url("temp-log.json")))
    }

    @Test("临时文件：扫描中途取消，磁盘遍历停下，保留上一次的结果")
    func tempFilesCancel() async throws {
        let scratch = try TestDirectory(); defer { scratch.cleanup() }
        try makeDirs(scratch.root, ["old-build.abc"])
        let spin = SpinningSizer()
        var scanner = TempScanner()
        scanner.sizer = { _, isCancelled in spin.spinIfArmed(isCancelled) ? 999 : 5 }
        let model = tempModel(scratch, scanner: scanner)
        await model.scan()
        let previous = model.items
        #expect(previous.count == 1)
        let firstScan = model.scannedAt

        spin.armed.set()
        let task = Task { await model.scan() }
        try await spin.waitUntilEntered()
        task.cancel()
        await task.value

        #expect(spin.sawCancel.isSet, "取消要传到正在量的临时文件夹，而不是等它量完")
        #expect(!model.isScanning)
        #expect(model.items == previous)
        #expect(model.scannedAt == firstScan)
    }

    @Test("临时文件：切页取消了上一次扫描，紧接着打开的页面仍然能扫出结果")
    func tempFilesScanAfterCancelledScan() async throws {
        let scratch = try TestDirectory(); defer { scratch.cleanup() }
        try makeDirs(scratch.root, ["old-build.abc"])
        let spin = SpinningSizer()
        var scanner = TempScanner()
        scanner.sizer = { _, isCancelled in spin.spinIfArmed(isCancelled) ? 999 : 5 }
        let model = tempModel(scratch, scanner: scanner)

        spin.armed.set()
        let first = Task { await model.scan() }
        try await spin.waitUntilEntered()
        first.cancel()
        #expect(model.isScanning)
        await model.scan()
        await first.value

        #expect(model.scannedAt != .distantPast)
        #expect(model.items.count == 1)
        #expect(model.items.first?.size == 5, "被打断的截断大小(999)不能当结果")
    }

    @Test("临时文件扫描器：取消后，看最近改动和找工作树的遍历都立刻停下，并按「没看完」处理")
    func tempScannerHelpersStopWhenCancelled() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try makeDirs(dir.root, ["wide/a/b", "wide/c"])
        let wide = dir.url("wide")
        #expect(TempScanner.deepLastModified(wide, limit: 1_000) != nil)
        #expect(TempScanner.deepLastModified(wide, limit: 1_000, isCancelled: { true }) == nil)
        #expect(TempScanner.searchGitWorktree(wide) == .none)
        #expect(TempScanner.searchGitWorktree(wide, isCancelled: { true }) == .unknown, "没找完就当作可能有")
        // 一开始就取消：一项也不量，不返回任何东西。
        let sized = SizerCallCounter()
        var scanner = TempScanner()
        scanner.sizer = { _, _ in sized.bump(); return 5 }
        #expect(scanner.scan(roots: [.shared: dir.root], now: Date(), isCancelled: { true }).isEmpty)
        #expect(sized.count == 0)
    }

    /// 带一份授权、能让下载目录扫描「卡住」的 AppModel（扫描函数由测试注入）。
    private func downloadsModel(_ dir: TestDirectory, run: @escaping CleanupScanRun) async -> AppModel {
        var settings = AppSettings.default
        settings.autoSortEnabled = false
        let model = AppModel(
            repository: InMemoryRepository(), access: TemporaryDirectoryAccess(),
            classifier: FakeClassifier(), extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(), notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false, cleanupScan: run)
        await model.bootstrap()
        await model.authorize(url: dir.root)
        model.startScan()
        await model.waitUntilIdle()
        return model
    }

    @Test("下载目录：扫描（比对重复文件要读整个文件）中途取消，磁盘读取停下，保留上一次的报告")
    func downloadsScanCancel() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let spin = SpinningSizer()
        let first = Date(timeIntervalSince1970: 100)
        let model = await downloadsModel(dir) { _, _, _, _, isCancelled in
            spin.spinIfArmed(isCancelled)
                ? CleanupReport(candidates: [], scannedAt: Date(timeIntervalSince1970: 999))
                : CleanupReport(candidates: [], scannedAt: first)
        }
        await model.scanForCleanup()
        #expect(model.cleanupReport.scannedAt == first)

        spin.armed.set()
        let task = Task { await model.scanForCleanup() }
        try await spin.waitUntilEntered()
        task.cancel()
        await task.value

        #expect(spin.sawCancel.isSet, "取消要传到正在读文件的扫描，而不是等它读完")
        #expect(!model.isScanningCleanup)
        #expect(model.cleanupReport.scannedAt == first, "被取消的、不完整的报告不能顶掉上一次的")
        #expect(model.cleanupPageState != .scanFailed)
    }

    @Test("下载目录：切页取消了上一次扫描，紧接着打开的页面仍然能扫出结果")
    func downloadsScanAfterCancelledScan() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let spin = SpinningSizer()
        let done = Date(timeIntervalSince1970: 100)
        let model = await downloadsModel(dir) { _, _, _, _, isCancelled in
            spin.spinIfArmed(isCancelled)
                ? CleanupReport(candidates: [], scannedAt: Date(timeIntervalSince1970: 999))
                : CleanupReport(candidates: [], scannedAt: done)
        }
        #expect(model.cleanupReport.scannedAt == .distantPast)

        spin.armed.set()
        let first = Task { await model.scanForCleanup() }
        try await spin.waitUntilEntered()
        first.cancel()
        #expect(model.isScanningCleanup)
        #expect(model.isBusyForRestart, "清理检查进行中不能自动安装更新")
        await model.scanForCleanup()      // 新页面的 .task：不能因为「正在扫」就白白返回
        await first.value

        #expect(model.cleanupReport.scannedAt == done)
        #expect(!model.isScanningCleanup)
        #expect(!model.isBusyForRestart)
    }

    @Test("概览检查：取消检查会停掉下载目录的扫描，不记为检查过，下载目录保留上一次的报告")
    func overviewCancelStopsDownloadsScan() async throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let home = try TestDirectory(); defer { home.cleanup() }
        let spin = SpinningSizer()
        let first = Date(timeIntervalSince1970: 100)
        let model = await downloadsModel(dir) { _, _, _, _, isCancelled in
            spin.spinIfArmed(isCancelled)
                ? CleanupReport(candidates: [], scannedAt: Date(timeIntervalSince1970: 999))
                : CleanupReport(candidates: [], scannedAt: first)
        }
        await model.scanForCleanup()
        let overview = makeTestOverview(home: home.root, homeAccess: true,
                                        scanDownloads: { [weak model] priority in
                                            await model?.scanForCleanup(priority: priority)
                                        })
        spin.armed.set()
        let check = Task { await overview.check() }
        try await spin.waitUntilEntered()
        check.cancel()
        await check.value

        #expect(spin.sawCancel.isSet)
        #expect(model.cleanupReport.scannedAt == first)
        #expect(overview.lastCheckedAt == .distantPast, "被取消的检查不算检查过")
        #expect(!overview.isChecking)
    }

    @Test("概览检查：定时检查把 .background 传给下载目录、模拟器和构建产物，忙碌时推迟，手动检查用 .utility")
    func scheduledCheckScansDownloadsInBackground() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, ["Library/Developer/XCTestDevices/11111111-1111-1111-1111-111111111111"])

        func makeOverview(busy: Bool) -> (CleanupOverviewModel, PriorityLog, PriorityLog, PriorityLog) {
            let downloadPriorities = PriorityLog()
            let simPriorities = PriorityLog()
            let artifactPriorities = PriorityLog()
            let access = FakeHomeAccess(home: home.root)
            var simScanner = SimulatorScanner()
            simScanner.sizer = { _, _ in
                simPriorities.add(Task.currentPriority)
                return 1
            }
            let sims = SimulatorsModel(
                access: access,
                scanner: simScanner,
                defaults: UserDefaults(suiteName: "TidyMacTests.simprio.\(UUID().uuidString)")!,
                logStore: DevCleanupLog(url: store.url("sim-\(UUID().uuidString).json"))
            )
            var artifactScanner = ProjectArtifactScanner()
            artifactScanner.repositories = { _ in
                artifactPriorities.add(Task.currentPriority)
                return []
            }
            let artifacts = ProjectArtifactsModel(
                access: access,
                scanner: artifactScanner,
                logStore: DevCleanupLog(url: store.url("art-\(UUID().uuidString).json"))
            )
            let dev = DevCleanupModel(
                access: access,
                mutator: FakeTrashMutator(trash: store.root),
                logStore: DevCleanupLog(url: store.url("dev-\(UUID().uuidString).json")),
                runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, requestHome: { false }
            )
            let overview = CleanupOverviewModel(
                dev: dev,
                simulators: sims,
                artifacts: artifacts,
                scanDownloads: { priority in downloadPriorities.add(priority) },
                store: SpaceBreakdownStore(url: store.url("space-\(UUID().uuidString).json")),
                defaults: UserDefaults(suiteName: "TidyMacTests.ovprio.\(UUID().uuidString)")!,
                now: { Date(timeIntervalSince1970: 1_800_000_000) },
                readCapacity: { nil },
                isSystemBusy: { busy }
            )
            return (overview, downloadPriorities, simPriorities, artifactPriorities)
        }

        // 忙碌时推迟：三者都不应运行。
        let (deferred, deferredDL, deferredSim, deferredArt) = makeOverview(busy: true)
        await deferred.runScheduledCheckIfDue()
        #expect(deferred.scheduledCheckDeferred)
        #expect(deferredDL.values.isEmpty)
        #expect(deferredSim.values.isEmpty)
        #expect(deferredArt.values.isEmpty)

        // 不忙时定时检查：三者都必须用 .background。
        let (scheduled, schedDL, schedSim, schedArt) = makeOverview(busy: false)
        await scheduled.runScheduledCheckIfDue()
        await scheduled.waitForBreakdown()
        #expect(!scheduled.scheduledCheckDeferred)
        #expect(schedDL.values == [.background], "定时检查读文件算哈希，不能用最高的用户优先级")
        #expect(schedSim.values == [.background])
        #expect(schedArt.values == [.background])

        // 手动检查：三者都用 .utility。
        let (manual, manDL, manSim, manArt) = makeOverview(busy: false)
        await manual.check()
        await manual.waitForBreakdown()
        #expect(manDL.values == [.utility])
        #expect(manSim.values == [.utility])
        #expect(manArt.values == [.utility])
    }

    // MARK: 视图切换取消扫描后，新打开的页面不能白白返回

    private func devModel(home: TestDirectory, store: TestDirectory, scanner: DevCacheScanner) -> DevCleanupModel {
        DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, scanner: scanner)
    }

    @Test("确认时那一页正在检查：各页的删除都不动手，返回 false（界面据此说明并保留勾选）")
    func confirmDuringScanDoesNothingAndReportsIt() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])
        let spin = SpinningSizer()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "Old-abc", spin.spinIfArmed(isCancelled) { return 999 }
            return 7
        }
        let model = devModel(home: home, store: store, scanner: scanner)
        await model.scan()
        let ids = Set(model.report.candidates.map(\.id))
        #expect(!ids.isEmpty)

        spin.armed.set()
        let scanning = Task { await model.scan() }
        try await spin.waitUntilEntered()
        #expect(model.isScanning)
        // 正在检查：什么都不动，返回 false（以前是静默返回，界面还照常把勾选清掉）。
        #expect(await model.trash(ids: ids) == false)
        #expect(model.log.isEmpty)
        #expect(FileManager.default.fileExists(atPath: home.url("Library/Developer/Xcode/DerivedData/Old-abc").path))
        scanning.cancel()
        await scanning.value

        // 不在检查：照常处理，返回 true。
        #expect(await model.trash(ids: ids) == true)
        #expect(model.lastResult?.moved == 1)
    }

    @Test("开发者空间：切页取消了上一次扫描，紧接着打开的页面仍然能扫出结果")
    func scanAfterCancelledScanStillScans() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])
        let spin = SpinningSizer()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "Old-abc", spin.spinIfArmed(isCancelled) { return 999 }
            return 7
        }
        let model = devModel(home: home, store: store, scanner: scanner)
        #expect(model.report.scannedAt == .distantPast)

        spin.armed.set()
        let first = Task { await model.scan() }       // 概览的检查走到这里
        try await spin.waitUntilEntered()
        first.cancel()                                // 切到开发者空间页：概览的 task 被取消
        #expect(model.isScanning, "被取消的扫描还在收尾，这正是竞态的窗口")
        await model.scan()                            // 新页面的 .task：不能因为「正在扫」就白白返回
        await first.value

        #expect(model.report.scannedAt != .distantPast, "页面不能一直是没扫过的空白")
        #expect(model.report.candidates.count == 1)
        #expect(model.report.candidates.first?.size == 7, "被打断的截断大小(999)不能当结果")
        #expect(!model.isScanning)
    }

    @Test("工作树：切页取消了上一次扫描，紧接着打开的页面仍然能扫出结果")
    func worktreesScanAfterCancelledScan() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let tree = home.root.appendingPathComponent("Documents/GitHub/app-wt/feature")
        try makeDirs(home.root, ["Documents/GitHub/app-wt/feature"])
        let admin = home.url("Documents/GitHub/app/.git/worktrees/feature")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try (tree.path + "/.git\n").write(to: admin.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/feat/x\n".write(to: admin.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let spin = SpinningSizer()
        var scanner = WorktreeScanner()
        scanner.sizer = { _, isCancelled in spin.spinIfArmed(isCancelled) ? 999 : 5 }
        let model = WorktreesModel(access: FakeHomeAccess(home: home.root), scanner: scanner)

        spin.armed.set()
        let first = Task { await model.scan() }
        try await spin.waitUntilEntered()
        first.cancel()
        #expect(model.isScanning)
        await model.scan()
        await first.value

        #expect(model.scannedAt != .distantPast)
        #expect(model.worktrees.count == 1)
        #expect(model.worktrees.first?.size == 5)
    }

    @Test("同时两个正常的扫描请求：第二个等第一个跑完，不重复扫")
    func concurrentScansDoNotRescan() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])
        let calls = SizerCallCounter()
        var scanner = DevCacheScanner()
        scanner.sizer = { _, _ in calls.bump(); return 7 }
        let model = devModel(home: home, store: store, scanner: scanner)

        async let a: Void = model.scan()
        async let b: Void = model.scan()
        _ = await (a, b)
        let once = calls.count
        #expect(model.report.candidates.count == 1)
        await model.scan()
        #expect(calls.count == 2 * once, "只有第三次（串行）才会再扫一轮")
    }

    @Test("概览检查：切页取消了检查，回来再检查会接着做完并记为检查过")
    func checkAfterCancelledCheckCompletes() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])
        let spin = SpinningSizer()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "Old-abc", spin.spinIfArmed(isCancelled) { return 999 }
            return 7
        }
        let dev = devModel(home: home, store: store, scanner: scanner)
        let name = "TidyMacTests.cancelcheck.\(UUID().uuidString)"
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        let overview = CleanupOverviewModel(
            dev: dev, scanDownloads: { _ in }, store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: UserDefaults(suiteName: name)!, now: { stamp },
            readCapacity: { nil }, isSystemBusy: { false })
        let before = overview.lastCheckedAt

        spin.armed.set()
        let first = Task { await overview.refreshIfStale() }   // 概览页的 .task
        try await spin.waitUntilEntered()
        first.cancel()                                          // 切到别的页
        #expect(overview.isChecking)
        await overview.refreshIfStale()                         // 马上切回概览页：被取消的检查还在收尾
        await first.value
        #expect(before == .distantPast)
        await overview.waitForBreakdown()
        #expect(overview.lastCheckedAt == stamp)
        #expect(dev.report.candidates.count == 1)
        #expect(!overview.isChecking)
    }

    // MARK: 授权与终端命令之后：必须扫一次「我请求之后才开始」的扫描

    @Test("临时文件：扫描进行中授权了另一个位置，那个位置也要扫进来，不能接上旧的那次扫描")
    func tempGrantDuringScanScansTheNewRoot() async throws {
        let shared = try TestDirectory(); defer { shared.cleanup() }
        let user = try TestDirectory(); defer { user.cleanup() }
        let log = try TestDirectory(); defer { log.cleanup() }
        try makeDirs(shared.root, ["old-build.abc"])
        try makeDirs(user.root, ["new-build.def"])

        let access = GrantingTempAccess(shared: shared.root, user: user.root)
        let blocker = FirstCallBlocker()
        var scanner = TempScanner()
        scanner.sizer = { _, _ in blocker.blockIfFirst(); return 5 }
        let requested = StopFlag()
        let model = TempFilesModel(
            access: access,
            requestAccess: { root in access.allow(root); requested.set(); return true },
            mutator: FakeTrashMutator(trash: log.root), scanner: scanner,
            logStore: DevCleanupLog(url: log.url("log.json")))

        let first = Task { await model.scan() }          // 只授权了 /tmp 时开始的那次扫描
        try await blocker.waitUntilEntered()
        let granting = Task { await model.grant(.user) } // 扫描还没结束时授权系统临时文件夹
        let deadline = Date().addingTimeInterval(5)
        while !requested.isSet, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(requested.isSet)
        blocker.release()
        await granting.value
        await first.value

        #expect(model.grantedRoots == [.shared, .user])
        #expect(Set(model.items.map(\.name)) == ["old-build.abc", "new-build.def"],
                "旧扫描看不到刚授权的位置，必须再扫一次，否则那一页只有 /tmp 的内容")
    }

    @Test("开发者空间：扫描进行中授权整个个人文件夹，新能访问的缓存也要扫进来")
    func devGrantHomeDuringScanScansNewRoots() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])
        try makeDirs(home.root, [".npm/_cacache"])

        let access = GrantingDevAccess(home: home.root, granted: [.library])
        let blocker = FirstCallBlocker()
        var scanner = DevCacheScanner()
        scanner.sizer = { _, _ in blocker.blockIfFirst(); return 7 }
        let requested = StopFlag()
        let model = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false },
            requestHome: { access.grantAll(); requested.set(); return true },
            scanner: scanner)

        let first = Task { await model.scan() }             // 只授权了 Library 时开始的那次扫描
        try await blocker.waitUntilEntered()
        let granting = Task { await model.grantHome() }
        let deadline = Date().addingTimeInterval(5)
        while !requested.isSet, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(requested.isSet)
        blocker.release()
        await granting.value
        await first.value

        #expect(model.hasHomeAccess)
        #expect(Set(model.report.candidates.map(\.homeRelativePath))
                == ["Library/Developer/Xcode/DerivedData/Old-abc", ".npm/_cacache"],
                "接上授权之前开始的那次扫描，会漏掉刚能访问的 .npm")
    }

    @Test("开发者空间：扫描被取消时，保留的结果里还没算完大小的行要接着补算，不能一直停在「计算中」")
    func cancelledScanResumesNoticeSizing() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, [".cache/huggingface"])
        let noticeSpin = SpinningSizer()
        let candidateSpin = SpinningSizer()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, isCancelled in
            switch url.lastPathComponent {
            case "huggingface": return noticeSpin.spinIfArmed(isCancelled) ? 999 : 7
            case "Old-abc": return candidateSpin.spinIfArmed(isCancelled) ? 999 : 7
            default: return 7
            }
        }
        let model = devModel(home: home, store: store, scanner: scanner)

        // 第一次扫描：出结果后补算「模型文件」的大小，卡在那里（模拟切页后补算仍在后台跑）。
        noticeSpin.armed.set()
        await model.scan()
        try await noticeSpin.waitUntilEntered()
        #expect(model.isMeasuringNotices)
        #expect(model.report.notices.first { $0.targetID == "huggingface.models" }?.size == nil)

        // 第二次扫描：一开头就停掉了补算；这次自己又被取消，于是保留旧结果。
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])
        candidateSpin.armed.set()
        let second = Task { await model.scan() }
        try await candidateSpin.waitUntilEntered()
        second.cancel()
        await second.value

        await model.waitForNoticeSizes()
        #expect(model.report.notices.first { $0.targetID == "huggingface.models" }?.size == 7,
                "补算被停掉后没人接着算，那一行会一直显示「计算中」，也不进「最大的几项」")
        #expect(!model.isMeasuringNotices)
    }

    /// 可在测试里模拟移除授权或单次打开书签失败的个人文件夹访问层。
    private final class RevocableHomeAccess: DevRootAccessing, @unchecked Sendable {
        let home: URL
        private let lock = NSLock()
        private var granted = true
        private var failBeginHomeOnce = false

        init(home: URL) { self.home = home }

        var hasHomeAccess: Bool { lock.withLock { granted } }
        func revoke() { lock.withLock { granted = false } }
        func failNextBeginHome() { lock.withLock { failBeginHomeOnce = true } }
        func grantedRoots() -> Set<DevRoot> { lock.withLock { granted ? Set(DevRoot.allCases) : [] } }

        func beginHome() -> (url: URL, end: @Sendable () -> Void)? {
            lock.withLock {
                guard granted else { return nil }
                if failBeginHomeOnce {
                    failBeginHomeOnce = false
                    return nil
                }
                return (home, {})
            }
        }

        func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? {
            lock.withLock {
                guard granted else { return nil }
                return (home.appendingPathComponent(root.homeRelativePath, isDirectory: true), {})
            }
        }
    }

    @Test("移除个人文件夹授权后：回调触发，四个依赖它的模型在重扫或扫描结束时清空旧结果，但保留记录和模拟器保留列表；单次打开失败不清空")
    func revokedHomeClearsFourModelsButPreservesLogsAndTransientFailure() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }

        // 构建产物
        let repo = home.root.appendingPathComponent("Documents/GitHub/app")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
        try "{}".write(to: repo.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try makeDirs(home.root, ["Documents/GitHub/app/node_modules"])
        // 工作树
        let tree = home.root.appendingPathComponent("Documents/GitHub/app-wt/feature")
        try makeDirs(home.root, ["Documents/GitHub/app-wt/feature"])
        let admin = home.url("Documents/GitHub/app/.git/worktrees/feature")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try (tree.path + "/.git\n").write(to: admin.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/feat/x\n".write(to: admin.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        // 模拟器
        let udid = "00000000-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
        try makeDirs(home.root, ["Library/Developer/CoreSimulator/Devices/\(udid)/data"])
        // AI 会话
        let sessionFile = home.url(".codex/sessions/rollout-revoke.jsonl")
        try FileManager.default.createDirectory(at: sessionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"type\":\"message\"}\n".utf8).write(to: sessionFile)

        let access = RevocableHomeAccess(home: home.root)
        let artLog = DevCleanupLog(url: store.url("art-log.json"))
        _ = artLog.append([DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "a", size: 1, trashPath: "")])
        let simLog = DevCleanupLog(url: store.url("sim-log.json"))
        _ = simLog.append([DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "s", size: 2, trashPath: "")])
        let sessionLog = AgentSessionLog(url: store.url("sessions-log.json"))
        _ = try sessionLog.append([AgentSessionLogEntry(
            id: UUID(), at: Date(), agent: .codex, sessionID: "s1",
            title: "t", project: nil, prompts: 1, replies: 1, tokens: 10, size: 3, trashPaths: []
        )])

        let simSuite = "TidyMacTests.revokesim.\(UUID().uuidString)"
        let simDefaults = UserDefaults(suiteName: simSuite)!
        defer { simDefaults.removePersistentDomain(forName: simSuite) }

        let artifacts = ProjectArtifactsModel(access: access, mutator: FakeTrashMutator(trash: store.root), logStore: artLog)
        let worktrees = WorktreesModel(access: access)
        let simulators = SimulatorsModel(access: access, defaults: simDefaults, logStore: simLog, isSimulatorAppRunning: { false })
        simulators.setKept(udid, true)
        let sessions = AgentSessionsModel(access: access, logStore: sessionLog, cache: nil, runningSessions: { _ in [] })

        // 先各自扫出结果。
        await artifacts.scan()
        await worktrees.scan()
        await simulators.scan()
        await sessions.scan()
        #expect(!artifacts.items.isEmpty)
        #expect(!worktrees.worktrees.isEmpty)
        #expect(!simulators.devices.isEmpty)
        #expect(!sessions.report.sessions.isEmpty)

        // 授权仍在、只是单次 beginHome 失败：不能把结果清空。
        access.failNextBeginHome(); await artifacts.scan()
        access.failNextBeginHome(); await worktrees.scan()
        access.failNextBeginHome(); await simulators.scan()
        access.failNextBeginHome(); await sessions.scan()
        #expect(!artifacts.items.isEmpty)
        #expect(!worktrees.worktrees.isEmpty)
        #expect(!simulators.devices.isEmpty)
        #expect(!sessions.report.sessions.isEmpty)

        // 撤销后重新 scan：四个模型都应清空结果，并保留记录与模拟器保留列表。
        access.revoke()
        await artifacts.scan()
        await worktrees.scan()
        await simulators.scan()
        await sessions.scan()
        #expect(artifacts.items.isEmpty)
        #expect(artifacts.unreadableFolders.isEmpty)
        #expect(artifacts.scannedAt == .distantPast)
        #expect(artifacts.log.count == 1)

        #expect(worktrees.worktrees.isEmpty)
        #expect(worktrees.unreadableFolders.isEmpty)
        #expect(worktrees.scannedAt == .distantPast)

        #expect(simulators.devices.isEmpty)
        #expect(simulators.testClones == .empty)
        #expect(simulators.scannedAt == .distantPast)
        #expect(simulators.kept.contains(udid))
        #expect(simulators.log.count == 1)

        #expect(sessions.report == .empty)
        #expect(sessions.log.count == 1)

        // DevCleanupModel.revokeHome() 失败时不触发 onHomeRevoked，成功时触发。
        final class DummyBusy { var isCleaning = true }
        let devAccess = RevocableHomeAccess(home: home.root)
        let dev = DevCleanupModel(
            access: devAccess,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev-log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false }, requestHome: { false },
            revokeHome: { devAccess.revoke() }
        )
        var revokedCalls = 0
        dev.onHomeRevoked = { revokedCalls += 1 }
        let busy = DummyBusy()
        CleanupActivity.register(busy) { $0.isCleaning }
        defer { busy.isCleaning = false }
        #expect(!dev.revokeHome())
        #expect(revokedCalls == 0)
        busy.isCleaning = false
        #expect(dev.revokeHome())
        #expect(revokedCalls == 1)
    }

    @Test("扫描进行中移除个人文件夹授权：扫描结束后不会把旧结果写回去")
    func revokeDuringScanDoesNotPublishStaleResults() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }

        let repo = home.root.appendingPathComponent("Documents/GitHub/app")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
        try "{}".write(to: repo.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try makeDirs(home.root, ["Documents/GitHub/app/node_modules"])
        let tree = home.root.appendingPathComponent("Documents/GitHub/app-wt/feature")
        try makeDirs(home.root, ["Documents/GitHub/app-wt/feature"])
        let admin = home.url("Documents/GitHub/app/.git/worktrees/feature")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try (tree.path + "/.git\n").write(to: admin.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/feat/x\n".write(to: admin.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let udid = "00000000-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
        try makeDirs(home.root, ["Library/Developer/CoreSimulator/Devices/\(udid)/data"])
        let sessionFile = home.url(".codex/sessions/rollout-revoke-inflight.jsonl")
        try FileManager.default.createDirectory(at: sessionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"type\":\"message\"}\n".utf8).write(to: sessionFile)

        // 构建产物
        let artAccess = RevocableHomeAccess(home: home.root)
        let artBlocker = FirstCallBlocker()
        var artScanner = ProjectArtifactScanner()
        artScanner.sizer = { _, _ in artBlocker.blockIfFirst(); return 7 }
        let artifacts = ProjectArtifactsModel(access: artAccess, scanner: artScanner, mutator: FakeTrashMutator(trash: store.root), logStore: DevCleanupLog(url: store.url("a.json")))
        let artTask = Task { await artifacts.scan() }
        try await artBlocker.waitUntilEntered()
        artAccess.revoke()
        artBlocker.release()
        await artTask.value
        #expect(artifacts.items.isEmpty)
        #expect(artifacts.scannedAt == .distantPast)

        // 工作树
        let wtAccess = RevocableHomeAccess(home: home.root)
        let wtBlocker = FirstCallBlocker()
        var wtScanner = WorktreeScanner()
        wtScanner.sizer = { _, _ in wtBlocker.blockIfFirst(); return 7 }
        let worktrees = WorktreesModel(access: wtAccess, scanner: wtScanner)
        let wtTask = Task { await worktrees.scan() }
        try await wtBlocker.waitUntilEntered()
        wtAccess.revoke()
        wtBlocker.release()
        await wtTask.value
        #expect(worktrees.worktrees.isEmpty)
        #expect(worktrees.scannedAt == .distantPast)

        // 模拟器
        let simAccess = RevocableHomeAccess(home: home.root)
        let simBlocker = FirstCallBlocker()
        var simScanner = SimulatorScanner()
        simScanner.deviceSizer = { _, prefixes, _ in simBlocker.blockIfFirst(); return (7, Array(repeating: 0, count: prefixes.count)) }
        let simSuite = "TidyMacTests.revokesiminflight.\(UUID().uuidString)"
        let simulators = SimulatorsModel(access: simAccess, scanner: simScanner, defaults: UserDefaults(suiteName: simSuite)!, logStore: DevCleanupLog(url: store.url("s.json")), isSimulatorAppRunning: { false })
        defer { UserDefaults(suiteName: simSuite)?.removePersistentDomain(forName: simSuite) }
        let simTask = Task { await simulators.scan() }
        try await simBlocker.waitUntilEntered()
        simAccess.revoke()
        simBlocker.release()
        await simTask.value
        #expect(simulators.devices.isEmpty)
        #expect(simulators.scannedAt == .distantPast)

        // AI 会话
        let sesAccess = RevocableHomeAccess(home: home.root)
        let sesBlocker = FirstCallBlocker()
        var sesScanner = AgentSessionScanner()
        sesScanner.sizer = { _, _ in sesBlocker.blockIfFirst(); return 7 }
        let sessions = AgentSessionsModel(access: sesAccess, logStore: AgentSessionLog(url: store.url("ses.json")), cache: nil, scanner: sesScanner, runningSessions: { _ in [] })
        let sesTask = Task { await sessions.scan() }
        try await sesBlocker.waitUntilEntered()
        sesAccess.revoke()
        sesBlocker.release()
        await sesTask.value
        #expect(sessions.report == .empty)
    }

    @Test("概览：暂停会停掉定时检查发起的开发者大目录补算，但不停用户发起的补算")
    func pauseStopsScheduledNoticeMeasuringOnly() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, [".cache/huggingface"])

        let noticeSpin = SpinningSizer()
        noticeSpin.armed.set()
        var devScanner = DevCacheScanner()
        devScanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "huggingface", noticeSpin.spinIfArmed(isCancelled) { return 999 }
            return 7
        }
        let dev = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev-log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, scanner: devScanner
        )
        let paused = BusyFlag()
        let name = "TidyMacTests.pausenotice.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let past = Date(timeIntervalSince1970: 1_000_000)
        defaults.set(past, forKey: CleanupOverviewModel.lastCheckKey)
        let overview = CleanupOverviewModel(
            dev: dev, scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: defaults, now: { past.addingTimeInterval(2 * 86_400) },
            readCapacity: { nil }, isSystemBusy: { false }, isPaused: { paused.value }
        )

        // 定时检查跑完 dev.scan 后，补算在后台卡住；暂停应停掉它。
        let scheduled = Task { await overview.runScheduledCheckIfDue() }
        try await noticeSpin.waitUntilEntered()
        #expect(dev.isMeasuringNotices)
        paused.value = true
        overview.cancelScheduledCheck()
        await scheduled.value
        await dev.waitForNoticeSizes()
        await overview.waitForBreakdown()
        #expect(noticeSpin.sawCancel.isSet, "暂停必须传到定时检查发起的大目录补算")
        #expect(!dev.isMeasuringNotices)
        #expect(dev.report.notices.first { $0.targetID == "huggingface.models" }?.size == nil)

        // 用户手动发起的扫描：补算不应该被 cancelScheduledCheck() 停掉。
        let userSpin = SpinningSizer()
        userSpin.armed.set()
        var userScanner = DevCacheScanner()
        userScanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "huggingface", userSpin.spinIfArmed(isCancelled) { return 999 }
            return 7
        }
        let userDev = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("user-dev-log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, scanner: userScanner
        )
        let userOverview = CleanupOverviewModel(
            dev: userDev, scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("user-space.json")),
            defaults: defaults, now: { past.addingTimeInterval(2 * 86_400) },
            readCapacity: { nil }, isSystemBusy: { false }
        )
        await userDev.scan()
        try await userSpin.waitUntilEntered()
        userOverview.cancelScheduledCheck()
        #expect(userDev.isMeasuringNotices, "用户发起的补算不能被暂停定时检查误停")
        #expect(!userSpin.sawCancel.isSet)
        // 收尾：重扫取消 spinning。
        userDev.stopScheduledMeasuring()
        await userDev.scan() // 不再 armed（SpinningSizer 仅 spin 一次）
        await userDev.waitForNoticeSizes()
    }

    @Test("概览：暂停发生在定时检查的开发者扫描中时，不会为保留下来的未测量大目录再启动补算")
    func pauseDuringScheduledDevScanDoesNotResumeNoticeSizing() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, [".cache/huggingface"])

        let firstSpin = SpinningSizer()
        firstSpin.armed.set()
        let candidateSpin = SpinningSizer()
        let noticeCalls = SizerCallCounter()
        let watchNotices = StopFlag()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, isCancelled in
            switch url.lastPathComponent {
            case "huggingface":
                if watchNotices.isSet { noticeCalls.bump(); return 7 }
                return firstSpin.spinIfArmed(isCancelled) ? 999 : 7
            case "Old-abc":
                return candidateSpin.spinIfArmed(isCancelled) ? 999 : 7
            default:
                return 7
            }
        }
        let dev = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev-log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false },
            scanner: scanner
        )
        let paused = BusyFlag()
        let name = "TidyMacTests.pauseschedresume.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let past = Date(timeIntervalSince1970: 1_000_000)
        defaults.set(past, forKey: CleanupOverviewModel.lastCheckKey)
        let overview = CleanupOverviewModel(
            dev: dev, scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: defaults, now: { past.addingTimeInterval(2 * 86_400) },
            readCapacity: { nil }, isSystemBusy: { false }, isPaused: { paused.value }
        )

        // 第一次定时检查：补算刚卡在 huggingface，立刻暂停使 notice 保持 size == nil。
        let first = Task { await overview.runScheduledCheckIfDue() }
        try await firstSpin.waitUntilEntered()
        paused.value = true
        overview.cancelScheduledCheck()
        await first.value
        await dev.waitForNoticeSizes()
        await overview.waitForBreakdown()
        #expect(dev.report.notices.first { $0.targetID == "huggingface.models" }?.size == nil)

        // 第二次定时检查：卡在 Old-abc 的扫描里，此时暂停不应再为保留的 huggingface 启动补算。
        // 用新的 overview 避免第一次在暂停前恰好写过 lastCheckedAt 导致不到点。
        let name2 = "TidyMacTests.pauseschedresume2.\(UUID().uuidString)"
        let defaults2 = UserDefaults(suiteName: name2)!
        defer { defaults2.removePersistentDomain(forName: name2) }
        defaults2.set(past, forKey: CleanupOverviewModel.lastCheckKey)
        let overview2 = CleanupOverviewModel(
            dev: dev, scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space2.json")),
            defaults: defaults2, now: { past.addingTimeInterval(2 * 86_400) },
            readCapacity: { nil }, isSystemBusy: { false }, isPaused: { paused.value }
        )
        try makeDirs(home.root, ["Library/Developer/Xcode/DerivedData/Old-abc"])
        paused.value = false
        watchNotices.set()
        candidateSpin.armed.set()
        let second = Task { await overview2.runScheduledCheckIfDue() }
        try await candidateSpin.waitUntilEntered()
        paused.value = true
        overview2.cancelScheduledCheck()
        await second.value
        await dev.waitForNoticeSizes()
        await overview2.waitForBreakdown()

        #expect(candidateSpin.sawCancel.isSet)
        #expect(!dev.isMeasuringNotices)
        #expect(noticeCalls.count == 0, "定时检查被暂停取消后，不应再启动大目录补算")
    }

    @Test("开发者空间：暂停停掉定时补算后，打开页面调用 measureMissingNotices 会补齐大小且不重扫")
    func measureMissingNoticesResumesAfterPauseWithoutRescan() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        try makeDirs(home.root, [".cache/huggingface", "Library/Developer/Xcode/DerivedData/Old-abc"])

        let noticeSpin = SpinningSizer()
        noticeSpin.armed.set()
        let candidateCalls = SizerCallCounter()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, isCancelled in
            if url.lastPathComponent == "Old-abc" {
                candidateCalls.bump()
                return 11
            }
            if url.lastPathComponent == "huggingface" {
                return noticeSpin.spinIfArmed(isCancelled) ? 999 : 7
            }
            return 7
        }
        let dev = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev-log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false },
            scanner: scanner
        )
        let paused = BusyFlag()
        let name = "TidyMacTests.measuremissing.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let past = Date(timeIntervalSince1970: 1_000_000)
        defaults.set(past, forKey: CleanupOverviewModel.lastCheckKey)
        let overview = CleanupOverviewModel(
            dev: dev, scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: defaults, now: { past.addingTimeInterval(2 * 86_400) },
            readCapacity: { nil }, isSystemBusy: { false }, isPaused: { paused.value }
        )

        let scheduled = Task { await overview.runScheduledCheckIfDue() }
        try await noticeSpin.waitUntilEntered()
        paused.value = true
        overview.cancelScheduledCheck()
        await scheduled.value
        await dev.waitForNoticeSizes()
        await overview.waitForBreakdown()

        #expect(!dev.isMeasuringNotices)
        #expect(dev.report.notices.first { $0.targetID == "huggingface.models" }?.size == nil)
        let scansBeforeResume = candidateCalls.count

        // 打开开发者空间页时补算缺少大小的大目录：补齐大小且不重扫候选。
        dev.measureMissingNotices()
        #expect(dev.isMeasuringNotices)
        await dev.waitForNoticeSizes()
        #expect(!dev.isMeasuringNotices)
        #expect(dev.report.notices.first { $0.targetID == "huggingface.models" }?.size == 7)
        #expect(candidateCalls.count == scansBeforeResume, "补算大目录不应重新扫描候选")

        // 都算完了再调用一次：直接返回，不再启动补算。
        dev.measureMissingNotices()
        #expect(!dev.isMeasuringNotices)
    }

    @Test("开发者空间：终端提示和自动重查机会保存在模型里，移除个人文件夹授权时清空")
    func devTerminalNoteAndRescanStateClearedOnRevoke() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let access = RevocableHomeAccess(home: home.root)
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev-log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false }, requestHome: { false },
            revokeHome: { access.revoke() }
        )

        dev.terminalNote = "已在终端运行"
        dev.rescanState.arm()
        #expect(dev.rescanState.isArmed)
        let first = dev.rescanState.consume()
        let second = dev.rescanState.consume()
        let third = dev.rescanState.consume()
        #expect(first)
        #expect(second)
        #expect(!third)

        dev.rescanState.arm()
        #expect(dev.revokeHome())
        #expect(dev.terminalNote == nil)
        #expect(!dev.rescanState.isArmed)
    }

    @Test("开发者空间：第一次返回重查保留终端提示，第二次用完机会重查后收起；手动重置后重查也收起")
    func devTerminalNoteClearsAfterRescanStateDisarms() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let access = RevocableHomeAccess(home: home.root)
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev-log.json")),
            runningApps: { [] }, buildRunning: { false },
            requestAccess: { _ in false }, requestHome: { false },
            revokeHome: { access.revoke() }
        )
        dev.terminalNote = "已在终端运行"
        dev.rescanState.arm()

        let first = dev.rescanState.consume()
        #expect(first)
        #expect(dev.rescanState.isArmed)
        await dev.scan(requireFresh: true)
        #expect(dev.terminalNote == "已在终端运行")

        let second = dev.rescanState.consume()
        #expect(second)
        #expect(!dev.rescanState.isArmed)
        await dev.scan(requireFresh: true)
        #expect(dev.terminalNote == nil)

        // 手动「重新检查」先重置状态再重扫，也应收起提示。
        dev.terminalNote = "已在终端运行"
        dev.rescanState.arm()
        dev.rescanState = RescanOnActivateState()
        await dev.scan(requireFresh: true)
        #expect(dev.terminalNote == nil)
    }
}

final class PriorityLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TaskPriority] = []
    func add(_ priority: TaskPriority) { lock.withLock { storage.append(priority) } }
    var values: [TaskPriority] { lock.withLock { storage } }
}

final class SizerCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}

@Suite("后台优先级：不被主线程的等待提级")
struct DetachedPriorityGuardTests {
    @Test("runDetached 里读到的是 utility，裸 await Task.detached{}.value 会被提成 userInitiated")
    func helperKeepsPriority() async {
        let probe = PriorityProbe()
        await Task(priority: .userInitiated) { @MainActor in
            await runDetached(priority: .utility) { probe.record() }
        }.value
        #expect(probe.allAtMost(.utility), "\(probe.summary)")
    }

    @Test("runCancellable 里读到的也是 utility（它不能 await 分离任务本身），取消照样传进去")
    func runCancellableKeepsPriorityAndCancellation() async throws {
        let probe = PriorityProbe()
        await Task(priority: .userInitiated) { @MainActor in
            await runCancellable(priority: .utility) { _ in probe.record() }
        }.value
        #expect(probe.allAtMost(.utility), "\(probe.summary)")

        let entered = StopFlag()
        let sawCancel = StopFlag()
        let task = Task {
            await runCancellable(priority: .utility) { isCancelled in
                entered.set()
                let deadline = Date().addingTimeInterval(10)
                while !isCancelled(), Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
                if isCancelled() { sawCancel.set() }
                return Task.isCancelled
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while !entered.isSet, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        let innerSawTaskCancel = await task.value
        #expect(sawCancel.isSet)
        #expect(innerSawTaskCancel, "分离任务本身也被取消")

        // 还没开始就已经取消：body 一开始就看到取消。
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await runCancellable(priority: .utility) { isCancelled in isCancelled() }
        }
        #expect(await early.value)
    }

    @Test("源码守卫：TidyMac/App 里不能再出现 await Task.detached(priority: 低于 userInitiated)")
    func noEscalatingDetachedAwaitInApp() throws {
        let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TidyMac/App", isDirectory: true)
        let files = try #require(FileManager.default.enumerator(at: appDir, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(files.count > 5, "没找到源码目录：\(appDir.path)")
        let pattern = try NSRegularExpression(pattern: #"await\s+Task\.detached\(priority:\s*+(?!\.userInitiated)"#)
        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            if pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                offenders.append(file.lastPathComponent)
            }
        }
        #expect(offenders.isEmpty, "改用 runDetached / runCancellable：\(offenders)")
    }
}
