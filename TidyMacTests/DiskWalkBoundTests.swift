import Foundation
import Testing
@testable import TidyMac

/// 所有走磁盘的扫描器，同时量的位置都不能超过 `DiskWalk.maxParallel`（机器可能已经被磁盘 I/O 拖慢，
/// 不能一次把几十个位置都打开）。每个测试放 24 项、注入会记并发数的 sizer，
/// 断言：最多同时 3 个，每一项都量到，且只量一次。
@Suite("磁盘遍历：并行上限")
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
        scanner.sizer = { url, _ in Self.measure(probe, Self.deviceNumber(url)) }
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
}
