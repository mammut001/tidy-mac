import Foundation
import Testing
@testable import TidyMac

/// 所有走磁盘的扫描器，同时量的位置都不能超过 `DiskWalk.maxParallel`（机器可能已经被磁盘 I/O 拖慢，
/// 不能一次把几十个位置都打开）。每个测试放 24 项、注入会记并发数的 sizer，
/// 断言：最多同时 3 个，每一项都量到，且只量一次。
@Suite("磁盘遍历：并行上限", .serialized)
struct DiskWalkBoundTests {
    private static let count = 24

    private static func number(in url: URL) -> Int {
        Int(url.lastPathComponent.filter(\.isNumber)) ?? -1
    }

    /// 在 sizer 里占用一小会儿，让没有上限的实现必然同时跑很多个。
    private static func measure(_ probe: ConcurrencyProbe, _ index: Int) -> Int64 {
        probe.enter()
        usleep(10_000)
        probe.leave(index)
        return 1
    }

    private func expectBounded(_ probe: ConcurrencyProbe) {
        #expect(DiskWalk.maxParallel == 3)
        #expect(probe.peak >= 1)
        if ProcessInfo.processInfo.activeProcessorCount >= 2 {
            #expect(probe.peak >= 2, "多核机器上应真的并行到至少 2 路，实际 peak=\(probe.peak)")
        }
        #expect(probe.peak <= DiskWalk.maxParallel)
        #expect(probe.seen.sorted() == Array(0..<Self.count))
    }

    @Test("全项目的并行上限只有一处，各扫描器都引用它")
    func singleConstant() {
        #expect(DiskWalk.maxParallel == 3)
        #expect(SpaceAnalyzer().maxParallel == DiskWalk.maxParallel)
        #expect(TempScanner.maxParallel == DiskWalk.maxParallel)
        #expect(ProjectArtifactScanner.sizingWorkers == DiskWalk.maxParallel)
    }

    @Test("开发者缓存扫描：同时量的不超过上限")
    func devCacheScan() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let caches = home.root.appendingPathComponent("Library/Caches", isDirectory: true)
        for index in 0..<Self.count {
            let folder = caches.appendingPathComponent(String(format: "c%02d", index), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 10).write(to: folder.appendingPathComponent("data.bin"))
        }
        let target = DevTarget(id: "bound.test", root: .library, path: "Caches", layout: .eachChild, owner: .yarn,
                               handling: .cleanable(preselect: false, minimumAge: 0))
        let probe = ConcurrencyProbe()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, _ in Self.measure(probe, Self.number(in: url)) }
        let report = scanner.scan(.init(roots: [.library: home.root.appendingPathComponent("Library", isDirectory: true)],
                                        runningBundleIDs: [], now: Date(), catalog: [target]))
        expectBounded(probe)
        #expect(report.candidates.count == Self.count)
    }

    @Test("补算建议位置的大小：同时量的不超过上限")
    func measureNoticesBounded() {
        let library = URL(fileURLWithPath: "/nonexistent-tidymac-test/Library", isDirectory: true)
        let notices = (0..<Self.count).map { index in
            DevNotice(targetID: "bound.notice", homeRelativePath: String(format: "Library/Caches/n%02d", index),
                      owner: .yarn, size: nil, isProtected: false, command: nil)
        }
        let probe = ConcurrencyProbe()
        var scanner = DevCacheScanner()
        scanner.sizer = { url, _ in Self.measure(probe, Self.number(in: url)) }
        let sizes = scanner.measureNotices(notices, home: [.library: library])
        expectBounded(probe)
        #expect(sizes.count == Self.count)
    }

    @Test("Git 工作树扫描：同时量的不超过上限")
    func worktreeScan() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let admin = home.root.appendingPathComponent("Documents/GitHub/app/.git/worktrees", isDirectory: true)
        for index in 0..<Self.count {
            let name = String(format: "wt%02d", index)
            let path = home.root.appendingPathComponent("Documents/GitHub/app-wt/" + name, isDirectory: true)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            let folder = admin.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try (path.path + "/.git\n").write(to: folder.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
            try "ref: refs/heads/\(name)\n".write(to: folder.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        }
        let probe = ConcurrencyProbe()
        var scanner = WorktreeScanner()
        scanner.sizer = { url, _ in Self.measure(probe, Self.number(in: url)) }
        let found = scanner.scan(home: home.root)
        expectBounded(probe)
        #expect(found.count == Self.count)
    }

    private func makeDeviceFolders(_ home: TestDirectory, base: String) throws {
        for index in 0..<Self.count {
            let udid = String(format: "%08X-AAAA-BBBB-CCCC-DDDDDDDDDDDD", index)
            try FileManager.default.createDirectory(
                at: home.root.appendingPathComponent(base + "/" + udid, isDirectory: true), withIntermediateDirectories: true)
        }
    }

    private static func deviceNumber(_ url: URL) -> Int {
        Int(url.lastPathComponent.prefix(8), radix: 16) ?? -1
    }

    @Test("模拟器设备扫描：同时量的不超过上限")
    func simulatorScan() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try makeDeviceFolders(home, base: SimulatorScanner.devicesPath)
        let probe = ConcurrencyProbe()
        var scanner = SimulatorScanner()
        scanner.deviceSizer = { url, prefixes, _ in
            (Self.measure(probe, Self.deviceNumber(url)), Array(repeating: 0, count: prefixes.count))
        }
        _ = scanner.scan(home: home.root)
        expectBounded(probe)
    }

    @Test("模拟器测试副本扫描：同时量的不超过上限")
    func simulatorTestClones() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try makeDeviceFolders(home, base: SimulatorScanner.testClonesPath)
        let probe = ConcurrencyProbe()
        var scanner = SimulatorScanner()
        scanner.sizer = { url, _ in Self.measure(probe, Self.deviceNumber(url)) }
        _ = scanner.testClones(home: home.root)
        expectBounded(probe)
    }

    @Test("AI 会话扫描：同时处理的不超过上限")
    func agentSessionScan() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let sessions = home.root.appendingPathComponent(".codex/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        for index in 0..<Self.count {
            try Data("{}\n".utf8).write(to: sessions.appendingPathComponent(String(format: "rollout-%02d.jsonl", index)))
        }
        let probe = ConcurrencyProbe()
        var scanner = AgentSessionScanner()
        scanner.sizer = { url, _ in Self.measure(probe, Self.number(in: url)) }
        let report = scanner.scan(home: home.root, now: Date(), running: [])
        expectBounded(probe)
        #expect(report.sessions.count == Self.count)
    }

    @Test("项目构建产物扫描：同时量的不超过上限")
    func projectArtifactScan() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        var repos: [URL] = []
        for index in 0..<Self.count {
            let repo = home.root.appendingPathComponent(String(format: "proj%02d", index), isDirectory: true)
            let modules = repo.appendingPathComponent("node_modules", isDirectory: true)
            try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: repo.appendingPathComponent("package.json"))
            repos.append(repo)
        }
        let repoList = repos
        let probe = ConcurrencyProbe()
        var scanner = ProjectArtifactScanner()
        scanner.repositories = { _ in repoList }
        scanner.sizer = { url, _ in Self.measure(probe, Self.number(in: url.deletingLastPathComponent())) }
        let found = scanner.scan(home: home.root, now: Date())
        expectBounded(probe)
        #expect(found.count == Self.count)
    }

    @Test("临时文件扫描：同时量的不超过上限")
    func tempScan() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        for index in 0..<Self.count {
            let folder = tmp.root.appendingPathComponent(String(format: "item%02d", index), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 10).write(to: folder.appendingPathComponent("blob.bin"))
        }
        let probe = ConcurrencyProbe()
        var scanner = TempScanner()
        scanner.sizer = { url, _ in Self.measure(probe, Self.number(in: url)) }
        let found = scanner.scan(roots: [.user: tmp.root], now: Date())
        expectBounded(probe)
        #expect(found.count == Self.count)
    }

    // MARK: 同一个文件夹一次检查只读一遍

    /// 记下每个被量的路径的并发安全清单。
    final class PathLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func add(_ url: URL) { lock.withLock { storage.append(url.standardizedFileURL.path) } }
        func add(_ text: String) { lock.withLock { storage.append(text) } }
        var paths: [String] { lock.withLock { storage } }
    }

    @Test("模拟器设备：整台和六块在同一次遍历里量，不再各读一遍")
    func simulatorDeviceIsWalkedOnce() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try makeDeviceFolders(home, base: SimulatorScanner.devicesPath)
        let walked = PathLog()
        let requested = PathLog()
        var scanner = SimulatorScanner()
        scanner.sizer = { url, _ in walked.add(url); return 1 }
        scanner.deviceSizer = { url, prefixes, _ in
            walked.add(url)
            requested.add(prefixes.joined(separator: "|"))
            return (100, [10, 5, 18, 28, 22, 7])
        }
        _ = scanner.scan(home: home.root)
        #expect(walked.paths.count == Self.count, "每台设备只量一次：\(walked.paths.count)")
        #expect(Set(walked.paths).count == Self.count)
        #expect(requested.paths.allSatisfy { $0 == SimulatorScanner.breakdownPaths.joined(separator: "|") })
        let measured = scanner.measure(home.root)
        #expect(measured.total == 100)
        #expect(measured.breakdown == SimulatorSizeBreakdown(cachesAndLogs: 15, appData: 18, mediaLibrary: 28, system: 10, posterData: 22, mobileAssets: 7))
    }

    @Test("概览检查：模拟器设备和测试副本只由「模拟器」页量，开发者空间不再量一遍")
    @MainActor
    func overviewCheckWalksSimulatorTreesOnce() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let udids = ["00000000-AAAA-BBBB-CCCC-DDDDDDDDDDDD", "11111111-AAAA-BBBB-CCCC-DDDDDDDDDDDD"]
        for udid in udids {
            for base in [SimulatorScanner.devicesPath, SimulatorScanner.testClonesPath] {
                let folder = home.root.appendingPathComponent(base + "/" + udid + "/data/Media", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(count: 100).write(to: folder.appendingPathComponent("blob"))
            }
            let info: [String: Any] = ["name": "iPhone", "runtime": "com.apple.CoreSimulator.SimRuntime.iOS-27-0",
                                       "deviceType": "iPhone", "UDID": udid, "state": 1]
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: home.root.appendingPathComponent(SimulatorScanner.devicesPath + "/" + udid + "/device.plist"))
        }
        let devSized = PathLog(), simulatorSized = PathLog(), deviceSized = PathLog()
        var devScanner = DevCacheScanner()
        devScanner.sizer = { url, isCancelled in devSized.add(url); return DevCacheScanner.allocatedSize(url, isCancelled: isCancelled) }
        var simulatorScanner = SimulatorScanner()
        simulatorScanner.sizer = { url, isCancelled in
            simulatorSized.add(url); return DevCacheScanner.allocatedSize(url, isCancelled: isCancelled)
        }
        simulatorScanner.deviceSizer = { url, prefixes, isCancelled in
            deviceSized.add(url); return DevCacheScanner.allocatedSizes(url, prefixes: prefixes, isCancelled: isCancelled)
        }
        let access = FakeHomeAccess(home: home.root)
        let dev = DevCleanupModel(access: access, mutator: FakeTrashMutator(trash: store.root),
                                  logStore: DevCleanupLog(url: store.url("log.json")),
                                  runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, scanner: devScanner)
        let name = "TidyMacTests.walkonce.\(UUID().uuidString)"
        let simulators = SimulatorsModel(access: access, scanner: simulatorScanner,
                                         defaults: UserDefaults(suiteName: name + ".simulators")!,
                                         logStore: DevCleanupLog(url: store.url("simulators-log.json")),
                                         isSimulatorAppRunning: { false })
        let overview = CleanupOverviewModel(
            dev: dev, simulators: simulators, scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space.json")), defaults: UserDefaults(suiteName: name)!,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }, readCapacity: { nil }, isSystemBusy: { false })

        await overview.check()
        await dev.waitForNoticeSizes()
        await overview.waitForBreakdown()

        func isSimulatorTree(_ path: String) -> Bool {
            path.contains("/Library/Developer/CoreSimulator") || path.contains("/Library/Developer/XCTestDevices")
        }
        #expect(!devSized.paths.contains(where: isSimulatorTree), "开发者空间不能再量模拟器文件夹：\(devSized.paths)")
        #expect(deviceSized.paths.count == udids.count, "每台设备整台只走一遍")
        #expect(Set(deviceSized.paths).count == udids.count)
        #expect(simulatorSized.paths.count == udids.count, "每个测试副本只量一次")
        #expect(Set(simulatorSized.paths).count == udids.count)
        #expect(simulators.devices.count == udids.count)
        #expect(simulators.devices.allSatisfy { $0.breakdown.mediaLibrary >= 100 })
        #expect(simulators.testClones.count == udids.count && simulators.testClones.size >= 200)
    }

    // MARK: 全进程共用的并行上限

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
    }

    private final class ThreeWayBarrier: @unchecked Sendable {
        private let condition = NSCondition()
        private let target: Int
        private var arrived = 0
        private(set) var reached = false

        init(target: Int) { self.target = target }

        func wait(timeout: TimeInterval) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            arrived += 1
            if arrived >= target {
                reached = true
                condition.broadcast()
                return true
            }
            let deadline = Date(timeIntervalSinceNow: timeout)
            while !reached {
                if !condition.wait(until: deadline) { return false }
            }
            return true
        }
    }

    @Test("多个扫描器同时跑：全进程加起来不超过上限，且每项都只量一次")
    func multipleScannersShareMachineWideBound() throws {
        let simHome = try TestDirectory(); defer { simHome.cleanup() }
        let spaceHome = try TestDirectory(); defer { spaceHome.cleanup() }
        try makeDeviceFolders(simHome, base: SimulatorScanner.devicesPath)
        for index in 0..<Self.count {
            try FileManager.default.createDirectory(
                at: spaceHome.root.appendingPathComponent(String(format: "s%02d", index), isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let library = URL(fileURLWithPath: "/nonexistent-tidymac-test/Library", isDirectory: true)
        let notices = (0..<Self.count).map { index in
            DevNotice(targetID: "bound.notice", homeRelativePath: String(format: "Library/Caches/n%02d", index),
                      owner: .yarn, size: nil, isProtected: false, command: nil)
        }
        let probe = ConcurrencyProbe()
        var devScanner = DevCacheScanner()
        devScanner.sizer = { url, _ in Self.measure(probe, Self.number(in: url)) }
        var simScanner = SimulatorScanner()
        simScanner.deviceSizer = { url, prefixes, _ in
            (Self.measure(probe, Self.count + Self.deviceNumber(url)), Array(repeating: 0, count: prefixes.count))
        }
        var analyzer = SpaceAnalyzer()
        analyzer.sizer = { url, _ in Self.measure(probe, Self.count * 2 + Self.number(in: url)) }

        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .utility)
        let devCopy = devScanner
        let simCopy = simScanner
        let analyzerCopy = analyzer
        let simRoot = simHome.root
        let spaceRoot = spaceHome.root
        queue.async(group: group) { _ = devCopy.measureNotices(notices, home: [.library: library]) }
        queue.async(group: group) { _ = simCopy.scan(home: simRoot) }
        queue.async(group: group) { _ = analyzerCopy.measure(home: spaceRoot, now: Date()) }
        #expect(group.wait(timeout: .now() + 15) == .success)

        #expect(probe.peak >= 1)
        #expect(probe.peak <= DiskWalk.maxParallel)
        #expect(probe.seen.sorted() == Array(0..<(Self.count * 3)))
    }

    @Test("并行遍历被取消时不占名额：取消的调用尽快返回，后续调用能拿满全部名额")
    func cancellationReleasesPermits() {
        let limit = DiskWalk.maxParallel
        let entered = AtomicCounter()
        let allHeld = DispatchSemaphore(value: 0)
        let releaseBlocker = DispatchSemaphore(value: 0)
        let blockerGroup = DispatchGroup()

        DispatchQueue.global(qos: .utility).async(group: blockerGroup) {
            BoundedParallel.forEach(count: limit, maxConcurrent: limit) { _ in
                if entered.next() == limit { allHeld.signal() }
                _ = releaseBlocker.wait(timeout: .now() + 10)
            }
        }
        #expect(allHeld.wait(timeout: .now() + 5) == .success)

        // 所有名额都被占着时，发起一次可取消的调用，在等待名额时取消它。
        let cancelFlag = CancelFlag()
        let cancelChecks = AtomicCounter()
        let polled = DispatchSemaphore(value: 0)
        let cancelledBodyRan = StopFlag()
        let cancelledDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            BoundedParallel.forEach(
                count: limit,
                maxConcurrent: limit,
                isCancelled: {
                    if cancelChecks.next() == 2 { polled.signal() }
                    return cancelFlag.isSet
                }
            ) { _ in
                cancelledBodyRan.set()
            }
            cancelledDone.signal()
        }
        #expect(polled.wait(timeout: .now() + 5) == .success)
        cancelFlag.set()
        #expect(cancelledDone.wait(timeout: .now() + 5) == .success)
        #expect(!cancelledBodyRan.isSet)

        for _ in 0..<limit { releaseBlocker.signal() }
        #expect(blockerGroup.wait(timeout: .now() + 5) == .success)

        // 之后的新调用必须能同时拿到全部 `limit` 个名额。
        let barrier = ThreeWayBarrier(target: limit)
        BoundedParallel.forEach(count: limit, maxConcurrent: limit) { _ in
            _ = barrier.wait(timeout: 3)
        }
        #expect(barrier.reached)
    }

    @Test("BoundedParallel：每项结束后释放自动释放对象，单线程连续读取不会累积内存")
    func boundedParallelDrainsAutoreleasePoolPerItem() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let url = dir.url("chunk.bin")
        let chunkSize = 8 * 1024 * 1024
        try makeSparseFile(at: url, size: Int64(chunkSize))

        final class FootprintPair: @unchecked Sendable {
            private let lock = NSLock()
            var before: Int64?
            var after: Int64?
            func setBefore(_ value: Int64?) { lock.withLock { before = value } }
            func setAfter(_ value: Int64?) { lock.withLock { after = value } }
        }
        let pair = FootprintPair()
        let iterations = 40
        BoundedParallel.forEach(count: iterations, maxConcurrent: 1) { index in
            if index == 0 {
                pair.setBefore(currentPhysFootprintBytes())
            }
            if let handle = try? FileHandle(forReadingFrom: url) {
                defer { try? handle.close() }
                _ = try? handle.read(upToCount: chunkSize)
            }
            if index == iterations - 1 {
                pair.setAfter(currentPhysFootprintBytes())
            }
        }
        let before = try #require(pair.before)
        let after = try #require(pair.after)
        let growth = after - before
        #expect(growth < 64 * 1024 * 1024, "单线程循环读取 \(iterations) 次后内存增长了 \(growth) 字节")
    }
}
