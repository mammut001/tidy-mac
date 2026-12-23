import Foundation
import Testing
@testable import TidyMac

/// 测试用的位置授权：直接把假主目录里的文件夹当作已授权。
struct FakeDevRootAccess: DevRootAccessing {
    let home: URL
    let granted: Set<DevRoot>

    func grantedRoots() -> Set<DevRoot> { granted }

    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? {
        guard granted.contains(root) else { return nil }
        let url = home.appendingPathComponent(root.homeRelativePath, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return (url, {})
    }
}

final class RunningAppsBox: @unchecked Sendable {
    var ids: Set<String> = []
}

/// 记下删除动作是在哪个优先级的任务里执行的（真的删，但只删测试自己的临时目录）。
final class PriorityRecordingMutator: FileSystemMutating, @unchecked Sendable {
    let trash: URL
    private let base = POSIXFileSystemMutator()
    private let lock = NSLock()
    private var permanent: [TaskPriority] = []
    private var trashed: [TaskPriority] = []
    var permanentPriorities: [TaskPriority] { lock.withLock { permanent } }
    var trashPriorities: [TaskPriority] { lock.withLock { trashed } }

    init(trash: URL) { self.trash = trash }

    func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }

    func moveToTrash(_ url: URL) throws -> URL {
        lock.withLock { trashed.append(Task.currentPriority) }
        let target = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: target)
        return target
    }

    func removePermanently(_ url: URL) throws {
        lock.withLock { permanent.append(Task.currentPriority) }
        try FileManager.default.removeItem(at: url)
    }
}

/// 开发者空间清理的完整链路：扫描 → 勾选 → 再核对 → 移到（假的）废纸篓 → 记录。
@MainActor
@Suite("开发者空间：完整链路")
struct DevCleanupFlowTests {
    private func folder(_ home: URL, _ path: String, daysAgo: Double = 60) throws {
        let url = home.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let file = url.appendingPathComponent("data.bin")
        try Data(repeating: 7, count: 32).write(to: file)
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func makeModel(home: TestDirectory, trash: TestDirectory, running: RunningAppsBox,
                           granted: Set<DevRoot> = Set(DevRoot.allCases)) -> (DevCleanupModel, FakeTrashMutator) {
        let mutator = FakeTrashMutator(trash: trash.root)
        let model = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: granted),
            mutator: mutator,
            logStore: DevCleanupLog(url: trash.root.appendingPathComponent("log.json")),
            runningApps: { running.ids }, buildRunning: { false },
            requestAccess: { _ in false }
        )
        return (model, mutator)
    }

    @Test("直接删除：不经过废纸篓，文件夹真的没了，马上腾出空间；记录里没有废纸篓位置")
    func deletesPermanently() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try folder(home.root, "Library/Developer/Xcode/DerivedData/Old-abc", daysAgo: 30)
        try folder(home.root, ".cache/huggingface/hub")
        let (model, mutator) = makeModel(home: home, trash: trash, running: RunningAppsBox())

        await model.scan()
        await model.trash(ids: model.report.preselectedIDs, permanently: true)

        #expect(mutator.trashed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.root.appendingPathComponent("Library/Developer/Xcode/DerivedData/Old-abc").path))
        #expect(FileManager.default.fileExists(atPath: home.root.appendingPathComponent("Library/Developer/Xcode/DerivedData").path))
        #expect(FileManager.default.fileExists(atPath: home.root.appendingPathComponent(".cache/huggingface/hub").path))
        #expect(model.lastResult?.moved == 1)
        #expect(model.lastResult?.permanently == true)
        #expect(model.log.first?.trashPath == "")
    }

    @Test("直接删除按低优先级跑（不拖慢正在编译的机器）；移到废纸篓只是改名，保持用户发起的优先级")
    func deletionPriority() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try folder(home.root, "Library/Developer/Xcode/DerivedData/Old-abc", daysAgo: 30)
        try folder(home.root, "Library/Developer/Xcode/DerivedData/Old-def", daysAgo: 30)
        let mutator = PriorityRecordingMutator(trash: trash.root)
        let model = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: mutator,
            logStore: DevCleanupLog(url: trash.root.appendingPathComponent("log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false })

        await model.scan()
        let ids = model.report.preselectedIDs.sorted()
        try #require(ids.count == 2)
        await model.trash(ids: [ids[0]], permanently: true)
        #expect(mutator.permanentPriorities.count == 1)
        #expect(mutator.permanentPriorities.allSatisfy { $0 <= .utility }, "直接删除要在 .utility 或更低")
        #expect(mutator.trashPriorities.isEmpty)

        await model.trash(ids: [ids[1]], permanently: false)
        #expect(mutator.trashPriorities.count == 1)
        #expect(mutator.trashPriorities.allSatisfy { $0 == .userInitiated })
    }

    @Test("勾选的缓存移到废纸篓并记录；受保护与只给建议的位置一样不动")
    func trashesSelectedCaches() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try folder(home.root, "Library/Developer/Xcode/DerivedData/Old-abc", daysAgo: 30)
        try folder(home.root, "Library/Caches/Homebrew", daysAgo: 3)
        try folder(home.root, ".cache/huggingface/hub")
        try folder(home.root, "Library/Developer/CoreSimulator/Devices/UDID")
        let (model, mutator) = makeModel(home: home, trash: trash, running: RunningAppsBox())

        await model.scan()
        #expect(model.report.preselectedIDs == ["Library/Developer/Xcode/DerivedData/Old-abc", "Library/Caches/Homebrew"])
        await model.trash(ids: model.report.preselectedIDs)

        #expect(Set(mutator.trashed) == ["Old-abc", "Homebrew"])
        #expect(model.lastResult?.moved == 2)
        #expect(model.log.count == 2)
        #expect(FileManager.default.fileExists(atPath: home.root.appendingPathComponent(".cache/huggingface/hub").path))
        #expect(FileManager.default.fileExists(atPath: home.root.appendingPathComponent("Library/Developer/CoreSimulator/Devices/UDID").path))
        #expect(model.report.candidates.isEmpty, "清理后重新扫描，已经没有可清理的项")
    }

    @Test("一次清理上百个孤儿日志文件夹：这一批的记录都写进去，更早的记录也没被挤掉")
    func largeOrphanLogBatchKeepsEveryRecord() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let logURL = trash.root.appendingPathComponent("log.json")
        let log = DevCleanupLog(url: logURL)
        // 更早的一条记录：多 GB 的 DerivedData 还在废纸篓里。
        let earlier = DevCleanupLogEntry(id: UUID(), at: Date(timeIntervalSince1970: 1),
                                         homeRelativePath: "Library/Developer/Xcode/DerivedData/Huge-abc",
                                         size: 6_000_000_000, trashPath: "/trash/Huge-abc")
        #expect(log.append([earlier]))

        // 620 个已删除模拟器的日志文件夹（每个是一个标准 UUID 子文件夹）：超过记录的上限 500。
        let logs = home.root.appendingPathComponent("Library/Logs/CoreSimulator", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-30 * 86_400)
        var expected: Set<String> = []
        for index in 0..<620 {
            let udid = String(format: "%08X-1111-2222-3333-%012X", index + 1, index + 1)
            let folder = logs.appendingPathComponent(udid, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 4_096).write(to: folder.appendingPathComponent("system.log"))
            for item in [folder.appendingPathComponent("system.log"), folder] {
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: item.path)
            }
            expected.insert("Library/Logs/CoreSimulator/" + udid)
        }

        let mutator = FakeTrashMutator(trash: trash.root)
        let model = DevCleanupModel(
            access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
            mutator: mutator,
            logStore: log,
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }
        )
        await model.scan()
        let ids = Set(model.report.candidates.filter { $0.targetID == "simulator.orphanLogs" }.map(\.id))
        #expect(ids == expected)
        await model.trash(ids: ids)

        #expect(model.lastResult?.moved == 620)
        let saved = log.load()
        #expect(Set(saved.map(\.id)).count == saved.count, "没有重复")
        #expect(Set(saved.map(\.homeRelativePath)) == expected.union([earlier.homeRelativePath]),
                "这一批 620 条和更早的那条都在")
        // 概览按记录估计还在废纸篓里的空间：更早的那条不能掉。
        #expect(saved.contains { $0.id == earlier.id && !$0.isPermanent })
    }

    @Test("扫描后 Xcode 打开了：执行时它的缓存不动")
    func appStartedAfterScanIsRespected() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try folder(home.root, "Library/Developer/Xcode/DerivedData/Old-abc", daysAgo: 30)
        let running = RunningAppsBox()
        let (model, mutator) = makeModel(home: home, trash: trash, running: running)
        await model.scan()
        running.ids = ["com.apple.dt.Xcode"]
        await model.trash(ids: ["Library/Developer/Xcode/DerivedData/Old-abc"])
        #expect(mutator.trashed.isEmpty)
        #expect(model.lastResult?.skipped == 1)
    }

    @Test("扫描后换成了符号链接、或成了最新的设备支持文件：执行时不动")
    func changedAfterScanIsSkipped() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let elsewhere = try TestDirectory(); defer { elsewhere.cleanup() }
        let base = "Library/Developer/Xcode/iOS DeviceSupport"
        try folder(home.root, "\(base)/17.4 (21E213)", daysAgo: 90)
        try folder(home.root, "\(base)/18.1 (22B83)", daysAgo: 90)
        try folder(home.root, "Library/Caches/Yarn", daysAgo: 3)
        let (model, mutator) = makeModel(home: home, trash: trash, running: RunningAppsBox())
        await model.scan()
        let ids = model.report.preselectedIDs
        #expect(ids == ["\(base)/17.4 (21E213)", "Library/Caches/Yarn"])

        // 18.1 被删掉：17.4 变成了最新的，必须保留。
        try FileManager.default.removeItem(at: home.root.appendingPathComponent("\(base)/18.1 (22B83)"))
        // Yarn 缓存被换成指向别处的符号链接。
        let yarn = home.root.appendingPathComponent("Library/Caches/Yarn")
        try FileManager.default.removeItem(at: yarn)
        try FileManager.default.createSymbolicLink(at: yarn, withDestinationURL: elsewhere.root)

        await model.trash(ids: ids)
        #expect(mutator.trashed.isEmpty)
        #expect(model.lastResult?.skipped == 2)
        #expect(FileManager.default.fileExists(atPath: elsewhere.root.path))
    }

    @Test("没授权的位置：扫描不到，也清理不了")
    func ungrantedRootsAreUntouched() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try folder(home.root, "Library/Caches/Homebrew", daysAgo: 3)
        try folder(home.root, ".npm/_cacache", daysAgo: 3)
        let (model, _) = makeModel(home: home, trash: trash, running: RunningAppsBox(), granted: [.npm])
        await model.scan()
        #expect(model.report.candidates.map(\.homeRelativePath) == [".npm/_cacache"])
    }

    @Test("直接删除开发者缓存到一半失败：重新量一遍，按实际删掉的记，不算跳过；一点没删掉则算跳过")
    func partialPermanentDeleteReportsActualFreed() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = "Library/Developer/Xcode/DerivedData"
        let partialURL = home.root.appendingPathComponent("\(base)/Partial-abc", isDirectory: true)
        let untouchedURL = home.root.appendingPathComponent("\(base)/Untouched-abc", isDirectory: true)
        let old = Date().addingTimeInterval(-30 * 86_400)
        for (dir, files) in [(partialURL, [("keep.bin", 32_768), ("drop.bin", 65_536)]),
                             (untouchedURL, [("a.bin", 32_768)])] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (name, count) in files {
                let file = dir.appendingPathComponent(name)
                try Data(repeating: 7, count: count).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
            }
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)
        }
        let roots: [DevRoot: URL] = [.library: home.root.appendingPathComponent("Library", isDirectory: true)]
        let scanner = DevCacheScanner()
        let report = scanner.scan(.init(roots: roots, runningBundleIDs: [], now: Date(), buildRunning: { false }))
        let partial = try #require(report.candidates.first { $0.homeRelativePath.hasSuffix("Partial-abc") })
        let untouched = try #require(report.candidates.first { $0.homeRelativePath.hasSuffix("Untouched-abc") })

        let partialResult = DevCleanupService.trash(
            [partial], permanently: true, roots: roots, runningBundleIDs: [],
            mutator: DevPartialMutator(deleteChild: "drop.bin"), scanner: scanner, buildRunning: { false }
        )
        #expect(partialResult.skipped.isEmpty)
        #expect(partialResult.incomplete == 1)
        let entry = try #require(partialResult.moved.first)
        #expect(entry.isComplete == false)
        #expect(entry.trashPath.isEmpty)
        #expect(entry.size > 0 && entry.size < partial.size, "\(entry.size) vs \(partial.size)")
        #expect(partialResult.freedSize == entry.size)
        #expect(FileManager.default.fileExists(atPath: partialURL.appendingPathComponent("keep.bin").path))
        #expect(!FileManager.default.fileExists(atPath: partialURL.appendingPathComponent("drop.bin").path))

        let failedResult = DevCleanupService.trash(
            [untouched], permanently: true, roots: roots, runningBundleIDs: [],
            mutator: DevPartialMutator(deleteChild: nil), scanner: scanner, buildRunning: { false }
        )
        #expect(failedResult.moved.isEmpty)
        #expect(failedResult.incomplete == 0)
        #expect(failedResult.skipped.count == 1)
        #expect(failedResult.skipped.first?.reason == .trashFailed)
        #expect(FileManager.default.fileExists(atPath: untouchedURL.appendingPathComponent("a.bin").path))
    }

    @Test("记录文件损坏：挪到 .corrupt 备份并保留原内容，新记录正常写入；损坏备份最多保留 3 份")
    func logPreservesCorruptFileAndPrunesBackups() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let url = dir.root.appendingPathComponent("log.json")
        let log = DevCleanupLog(url: url)
        let garbage = Data("{not valid json".utf8)
        try garbage.write(to: url)
        let first = DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "a", size: 10, trashPath: "/t")
        #expect(log.append([first]) == true)
        #expect(log.load() == [first])
        let backups = try FileManager.default.contentsOfDirectory(atPath: dir.root.path)
            .filter { $0.hasPrefix("log.json.corrupt-") }
        #expect(backups.count == 1)
        let saved = try Data(contentsOf: dir.root.appendingPathComponent(try #require(backups.first)))
        #expect(saved == garbage)

        // 再连续损坏 4 次，总共 5 次：最多只留 3 份备份。
        for i in 0..<4 {
            try Data("bad-\(i)".utf8).write(to: url)
            let entry = DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "p\(i)", size: 1, trashPath: "")
            #expect(log.append([entry]) == true)
        }
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.root.path)
            .filter { $0.hasPrefix("log.json.corrupt-") }
        #expect(remaining.count == DevCleanupLog.maxCorruptBackups)
    }

    @Test("记录文件含未知新字段：已有记录正常保留，不当作损坏")
    func logRoundTripsUnknownExtraField() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let url = dir.root.appendingPathComponent("log.json")
        let oldID = UUID()
        let raw = """
        [{"id":"\(oldID.uuidString)","at":0,"homeRelativePath":"Library/Caches/Foo","size":42,"trashPath":"/trash/foo","futureField":"keep-ok"}]
        """
        try Data(raw.utf8).write(to: url)
        let log = DevCleanupLog(url: url)
        let added = DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "Library/Caches/Bar", size: 99, trashPath: "")
        #expect(log.append([added]) == true)
        let loaded = log.load()
        #expect(loaded.count == 2)
        #expect(loaded.first == added)
        let kept = try #require(loaded.last)
        #expect(kept.id == oldID && kept.homeRelativePath == "Library/Caches/Foo" && kept.size == 42 && kept.trashPath == "/trash/foo")
        let corrupts = try FileManager.default.contentsOfDirectory(atPath: dir.root.path)
            .filter { $0.hasPrefix("log.json.corrupt-") }
        #expect(corrupts.isEmpty)
    }

    @Test("记录目录不可写或原路径不可读：append 返回 false，不覆盖原内容")    func logReportsFailureWhenUnwritableOrUnreadable() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let url = dir.root.appendingPathComponent("log.json")
        let log = DevCleanupLog(url: url)
        let existing = DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "old", size: 5, trashPath: "/t")
        let added = DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "new", size: 6, trashPath: "")

        // 目录不可写（非 root 用户）。
        if geteuid() != 0 {
            #expect(log.append([existing]) == true)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.root.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.root.path) }
            #expect(log.append([added]) == false)
            #expect(log.load() == [existing])
        }

        // 路径本身是文件夹（读失败且不是不存在）：返回 false，不覆盖。
        let dir2 = try TestDirectory(); defer { dir2.cleanup() }
        let folderURL = dir2.root.appendingPathComponent("log.json", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let folderLog = DevCleanupLog(url: folderURL)
        #expect(folderLog.append([added]) == false)
        #expect((try? FileInspection.fileType(at: folderURL)) == .directory)
    }

    @Test("记录新的在前；移到废纸篓的记录不因为超过 500 条就被淘汰（可能还在废纸篓里）")
    func logKeepsNewestFirstAndCaps() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let log = DevCleanupLog(url: dir.root.appendingPathComponent("log.json"))
        let make = { (n: Int) in DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "p\(n)", size: 1, trashPath: "/t") }
        log.append((0..<(DevCleanupLog.limit + 5)).map(make))
        log.append([make(999)])
        let entries = log.load()
        // 以前这里按 500 条淘汰，会把还在废纸篓里的旧记录挤掉；现在只按硬上限淘汰。
        #expect(entries.count == DevCleanupLog.limit + 6)
        #expect(entries.first?.homeRelativePath == "p999")
        #expect(entries.last?.homeRelativePath == "p\(DevCleanupLog.limit + 4)", "同一次写入的条目按传入顺序保存")
        #expect(entries.contains { $0.homeRelativePath == "p0" }, "旧的还在")
    }

    @Test("记录上限：一次批量清理写入 600 条时，旧记录和这 600 条都还在、不重复；直接删除的记录仍按 500 条上限淘汰")
    func logKeepsBatchWithoutEvictingOlderTrashRecords() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let log = DevCleanupLog(url: dir.root.appendingPathComponent("log.json"))
        // 先有 300 条旧记录，都是移到废纸篓的（可能还在废纸篓里）。
        let old = (0..<300).map { index in
            DevCleanupLogEntry(id: UUID(), at: Date(timeIntervalSince1970: Double(index)), homeRelativePath: "old-\(index)",
                               size: 10, trashPath: "/trash/old-\(index)")
        }
        #expect(log.append(old) == true)
        // 再写入 600 条（每项先写一次，批量结束只补写失败的那些）。
        let batch = (0..<600).map { index in
            DevCleanupLogEntry(id: UUID(), at: Date(timeIntervalSince1970: 1_000 + Double(index)),
                               homeRelativePath: "batch-\(index)", size: 20, trashPath: "/trash/batch-\(index)")
        }
        for entry in batch { #expect(log.append([entry]) == true) }
        let loaded = log.load()
        #expect(loaded.count == 900)
        #expect(Set(loaded.map(\.id)).count == 900, "没有重复")
        #expect(Set(loaded.map(\.homeRelativePath)) == Set(old.map(\.homeRelativePath) + batch.map(\.homeRelativePath)),
                "旧记录和这一批都还在")

        // 直接删除的记录不可能还在废纸篓里：仍按 500 条上限淘汰最旧的。
        let permanent = (0..<(DevCleanupLog.limit + 20)).map { index in
            DevCleanupLogEntry(id: UUID(), at: Date(timeIntervalSince1970: 5_000 + Double(index)),
                               homeRelativePath: "perm-\(index)", size: 1, trashPath: "")
        }
        for entry in permanent { #expect(log.append([entry]) == true) }
        let after = log.load()
        #expect(after.filter(\.isPermanent).count == DevCleanupLog.limit)
        #expect(after.contains { $0.homeRelativePath == "perm-\(DevCleanupLog.limit + 19)" })
        #expect(after.filter { !$0.isPermanent }.count == 900, "还在废纸篓里的记录没被直接删除的挤掉")
        // 总数不超过硬上限。
        #expect(after.count <= DevCleanupLog.hardLimit)
    }

    @Test("记录上限：硬上限按最旧的淘汰，文件不会无限变大")
    func logRespectsHardLimit() {
        let entries = (0..<(DevCleanupLog.hardLimit + 500)).map { index in
            DevCleanupLogEntry(id: UUID(), at: Date(timeIntervalSince1970: Double(index)),
                               homeRelativePath: "p-\(index)", size: 1, trashPath: "/trash/p-\(index)")
        }
        let kept = DevCleanupLog.trimmed(entries)
        #expect(kept.count == DevCleanupLog.hardLimit)
        #expect(kept.first?.homeRelativePath == "p-0", "新的在前")
        #expect(kept.last?.homeRelativePath == "p-\(DevCleanupLog.hardLimit - 1)")
    }

    @Test("先列出可清理的项；只给建议、受保护的大目录随后补上大小")
    func noticesAreSizedAfterCandidates() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try folder(home.root, "Library/Caches/Homebrew", daysAgo: 3)
        try folder(home.root, "Library/Developer/CoreSimulator/Devices/UDID")
        try folder(home.root, "Library/Developer/XCTestDevices/UDID")
        try folder(home.root, ".cache/huggingface/hub")
        let (model, _) = makeModel(home: home, trash: trash, running: RunningAppsBox())

        await model.scan()
        #expect(model.report.candidates.map(\.homeRelativePath) == ["Library/Caches/Homebrew"])
        #expect(model.report.candidates.allSatisfy { $0.size > 0 }, "可清理项的大小在第一步就算好")
        await model.waitForNoticeSizes()
        #expect(model.report.notices.count == 3)
        let measured = model.report.notices.filter(\.measuresSize)
        #expect(measured.map(\.targetID) == ["huggingface.models"])
        #expect(measured.allSatisfy { ($0.size ?? 0) > 0 })
        // 模拟器设备和测试副本不算大小（DevCleanup.swift 规则 10）：交给「模拟器」页，那里本来就量。
        #expect(model.report.notices.first { $0.targetID == "simulator.devices" }?.size == nil)
        #expect(model.report.notices.first { $0.targetID == "simulator.testDevices" }?.size == nil)
        #expect(!model.isMeasuringNotices)
    }

    @Test("重新扫描时，上一轮补算的大小不会写进新结果")
    func staleMeasurementIsDiscarded() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try folder(home.root, "Library/Developer/CoreSimulator/Devices/UDID")
        let (model, _) = makeModel(home: home, trash: trash, running: RunningAppsBox())
        await model.scan()
        try FileManager.default.removeItem(at: home.root.appendingPathComponent("Library/Developer/CoreSimulator"))
        await model.scan()
        await model.waitForNoticeSizes()
        #expect(model.report.notices.isEmpty)
    }

    @Test("Electron App：勾选的缓存移走，Local Storage、IndexedDB、Cookies 原样留着")
    func electronCachesLeaveStorageAlone() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let app = "Library/Application Support/Cursor"
        for sub in ["Cache", "Code Cache", "Partitions/molten/Cache", "Local Storage", "IndexedDB", "Cookies",
                    "Partitions/molten/Local Storage", "User/workspaceStorage"] {
            try folder(home.root, "\(app)/\(sub)", daysAgo: 2)
        }
        let (model, mutator) = makeModel(home: home, trash: trash, running: RunningAppsBox())
        await model.scan()
        #expect(model.report.preselectedIDs == ["\(app)/Cache", "\(app)/Code Cache", "\(app)/Partitions/molten/Cache"])
        await model.trash(ids: model.report.preselectedIDs)
        #expect(mutator.trashed.count == 3)
        for kept in ["Local Storage", "IndexedDB", "Cookies", "Partitions/molten/Local Storage", "User/workspaceStorage"] {
            #expect(FileManager.default.fileExists(atPath: home.root.appendingPathComponent("\(app)/\(kept)").path), "\(kept)")
        }
    }

    @Test("Cursor CachedData：扫描后最新的那个没了、旧的变成了最新的：执行时不动")
    func cursorCachedDataRecheckedAtTrashTime() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let base = "Library/Application Support/Cursor/CachedData"
        try folder(home.root, "\(base)/old", daysAgo: 30)
        try folder(home.root, "\(base)/new", daysAgo: 0.1)
        let (model, mutator) = makeModel(home: home, trash: trash, running: RunningAppsBox())
        await model.scan()
        #expect(model.report.preselectedIDs == ["\(base)/old"])
        try FileManager.default.removeItem(at: home.root.appendingPathComponent("\(base)/new"))
        await model.trash(ids: ["\(base)/old"])
        #expect(mutator.trashed.isEmpty)
        #expect(model.lastResult?.skipped == 1)
        #expect(FileManager.default.fileExists(atPath: home.root.appendingPathComponent("\(base)/old").path))
    }
}

/// 直接删除时删掉一个子文件后报错（或什么也不删就报错）。
private struct DevPartialMutator: FileSystemMutating {
    let deleteChild: String?
    func moveWithoutOverwrite(from: URL, to: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
    func createDirectory(at url: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
    func moveToTrash(_ url: URL) throws -> URL { throw FileSystemMutationError.trashUnavailable }
    func removePermanently(_ url: URL) throws {
        if let deleteChild {
            try FileManager.default.removeItem(at: url.appendingPathComponent(deleteChild))
        }
        throw FileSystemMutationError.operationRejected(EACCES)
    }
}

/// 开发者空间清理结果那一行：不能把「一项都没删」写成成功，也不能把失败原因都推给「App 正在运行」。
@MainActor
@Suite("开发者空间：清理结果文字")
struct DevCleanupResultTextTests {
    private func result(_ moved: Int, _ skipped: Int, permanently: Bool, incomplete: Int = 0)
        -> (moved: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int) {
        (moved, moved == 0 ? 0 : 2_048, skipped, permanently, incomplete)
    }

    @Test("全部移动了：没有「没有动」的提示，对勾；两种模式都一样")
    func allMoved() {
        for permanently in [false, true] {
            let r = result(3, 0, permanently: permanently)
            let text = DeveloperCleanupView.resultText(r)
            #expect(text.contains("3 项"), "\(text)")
            #expect(!text.contains("没有动") && !text.contains("没有移动任何") && !text.contains("没有删除任何"), "\(text)")
            #expect(DeveloperCleanupView.resultSymbol(r) == "checkmark.circle")
        }
    }

    @Test("部分没动：写出有几项没动，原因不只写「App 正在运行」，警告图标")
    func partlySkipped() {
        let trash = result(2, 1, permanently: false)
        let trashText = DeveloperCleanupView.resultText(trash)
        #expect(trashText.contains("已把 2 项") && trashText.contains("废纸篓"), "\(trashText)")
        #expect(trashText.contains("有 1 项没有动") && trashText.contains("没能移动／删除"), "\(trashText)")
        #expect(DeveloperCleanupView.resultSymbol(trash) == "exclamationmark.triangle")

        let gone = result(2, 4, permanently: true)
        let goneText = DeveloperCleanupView.resultText(gone)
        #expect(goneText.contains("已删除 2 项") && goneText.contains("有 4 项没有动"), "\(goneText)")
        #expect(DeveloperCleanupView.resultSymbol(gone) == "exclamationmark.triangle")
    }

    @Test("移到废纸篓一项都没成功：不能写「已把 0 项」，警告图标")
    func noneMovedToTrash() {
        let r = result(0, 3, permanently: false)
        let text = DeveloperCleanupView.resultText(r)
        #expect(text.contains("没有移动任何项目") && text.contains("有 3 项没有动"), "\(text)")
        #expect(!text.contains("已把") && !text.contains("废纸篓，清空"), "\(text)")
        #expect(DeveloperCleanupView.resultSymbol(r) == "exclamationmark.triangle")
    }

    @Test("直接删除一项都没成功：不能写「已删除 0 项」，警告图标")
    func noneDeleted() {
        let r = result(0, 3, permanently: true)
        let text = DeveloperCleanupView.resultText(r)
        #expect(text.contains("没有删除任何项目") && text.contains("有 3 项没有动"), "\(text)")
        #expect(!text.contains("已删除"), "\(text)")
        #expect(DeveloperCleanupView.resultSymbol(r) == "exclamationmark.triangle")
    }

    @Test("没删干净的提示保留，图标是警告")
    func incompleteStillShown() {
        let r = result(2, 0, permanently: true, incomplete: 1)
        let text = DeveloperCleanupView.resultText(r)
        #expect(text.contains("已删除 2 项") && text.contains("其中 1 项没删干净"), "\(text)")
        #expect(DeveloperCleanupView.resultSymbol(r) == "exclamationmark.triangle")
    }
}

/// 清理确认框的说明：能不能恢复、为什么没有直接删除、磁盘快满时劝什么，都必须和真正的按钮一致。
@MainActor
@Suite("开发者空间：清理确认框的说明")
struct DevConfirmMessageTests {
    private func candidate(_ targetID: String, path: String, owner: DevTarget.Owner,
                           trashOnly: Bool = false) -> DevCandidate {
        DevCandidate(targetID: targetID, root: .library, homeRelativePath: path, owner: owner, size: 1_024,
                     modifiedAt: Date(), blockedBy: nil, isPreselected: false, trashOnly: trashOnly)
    }

    private var npm: DevCandidate { candidate("npm.cache", path: ".npm/_cacache", owner: .npm) }
    private var pip: DevCandidate { candidate("pip.cache", path: "Library/Caches/pip", owner: .pip) }
    private var playwright: DevCandidate {
        candidate("playwright.browsers", path: "Library/Caches/ms-playwright/chromium-1", owner: .playwright, trashOnly: true)
    }
    private var bundleMigration: DevCandidate {
        candidate("updates.bundleMigration", path: "Library/Caches/com.example.app.BundleMigration", owner: .appUpdates)
    }
    private var agentVersions: DevCandidate {
        candidate("cursor.agentVersions", path: ".local/share/cursor-agent/versions/2026.1.1", owner: .cursor)
    }

    @Test("一般缓存：写明直接删除不能恢复")
    func permanentDeletionIsIrreversible() {
        let text = DeveloperCleanupView.confirmMessage(selected: [npm, pip])
        #expect(text.contains("不能恢复"), "\(text)")
        #expect(text.contains("废纸篓") && text.contains("放回原处"), "\(text)")
    }

    @Test("混选里有一项只能移到废纸篓：说出是哪几项、取消勾选后其余可以直接删除")
    func mixedSelectionNamesTrashOnlyItems() {
        let text = DeveloperCleanupView.confirmMessage(selected: [npm, pip, playwright])
        #expect(text.contains("其中 1 项（Playwright 浏览器：chromium-1）只能移到废纸篓"), "\(text)")
        #expect(text.contains("取消勾选它们后可以直接删除其余的"), "\(text)")
        #expect(!text.contains("选中的项目只能移到废纸篓"), "不能把整批都说成只能移到废纸篓：\(text)")
    }

    @Test("整批都只能移到废纸篓：不说「这些都会自己重建」，也不提供直接删除")
    func trashOnlySelectionStaysSafe() {
        let text = DeveloperCleanupView.confirmMessage(selected: [playwright])
        #expect(text.contains("选中的项目只能移到废纸篓"), "\(text)")
        #expect(!text.contains("直接删除会马上腾出空间"), "\(text)")
    }

    @Test("待安装的 App 更新、旧版本不是「会自己重建的缓存」：改用中性说法，并说明更新会被取消")
    func downloadedUpdatesAreNotCalledRebuiltCaches() {
        let migration = DeveloperCleanupView.confirmMessage(selected: [bundleMigration])
        #expect(!migration.contains("工具下次用到时会自己重建"), "\(migration)")
        #expect(migration.contains("待安装的更新会被取消"), "\(migration)")
        #expect(migration.contains("不能恢复"), "\(migration)")

        let versions = DeveloperCleanupView.confirmMessage(selected: [agentVersions])
        #expect(!versions.contains("工具下次用到时会自己重建"), "\(versions)")

        // 全都是真的会重建的缓存时才这么说。
        #expect(DeveloperCleanupView.confirmMessage(selected: [npm, pip]).contains("工具下次用到时会自己重建"))
    }

    @Test("磁盘快满、又没有直接删除可选：劝的是清空废纸篓，不是直接删除")
    func lowDiskAdviceMatchesAvailableButtons() {
        let trashOnly = DeveloperCleanupView.confirmMessage(selected: [npm, playwright], diskLow: true)
        #expect(trashOnly.contains("磁盘快满了：移到废纸篓后，要清空废纸篓才会腾出空间。"), "\(trashOnly)")
        #expect(!trashOnly.contains("直接删除才会"), "\(trashOnly)")

        let plain = DeveloperCleanupView.confirmMessage(selected: [npm], diskLow: true)
        #expect(plain.contains("直接删除才会"), "\(plain)")
    }

    @Test("临时文件：选了可能有 git 仓库的项时，开头不再说直接删除会马上腾出空间")
    func tempMessageDoesNotAdvertiseMissingButton() {
        let repository = TempFilesView.confirmMessage(hasRepository: true, hasModuleCache: false, diskLow: true)
        #expect(!repository.contains("直接删除会马上腾出空间"), "\(repository)")
        #expect(repository.contains("只能移到废纸篓") && repository.contains("放回原处"), "\(repository)")
        #expect(repository.contains("磁盘快满了：移到废纸篓后，要清空废纸篓才会腾出空间。"), "\(repository)")
        #expect(!repository.contains("直接删除才会"), "\(repository)")

        let plain = TempFilesView.confirmMessage(hasRepository: false, hasModuleCache: true)
        #expect(plain.contains("直接删除会马上腾出空间") && plain.contains("不能恢复"), "\(plain)")
        #expect(plain.contains("编译器模块缓存"), "\(plain)")
    }

    @Test("cursor-agent 旧版本：说明移到废纸篓可以放回，只有直接删除才不能恢复")
    func agentVersionsRowMentionsPutBack() {
        let text = DeveloperCleanupView.detail(for: agentVersions)
        #expect(text.contains("移到废纸篓可以放回"), "\(text)")
        #expect(text.contains("直接删除不能恢复"), "\(text)")
        #expect(!text.contains("删除后无法恢复"), "\(text)")
    }

    @Test("Playwright 浏览器：只说没有登记过的项目在用，留有余地")
    func playwrightRowHedges() {
        let text = DeveloperCleanupView.detail(for: playwright)
        #expect(text.contains("没有登记过的项目在用这个版本"), "\(text)")
        #expect(!text.contains("没有项目引用这个版本"), "\(text)")
    }

    @Test("旧的设备支持文件：不说成会自己重建，行里说明只有再连上该版本设备才会重新复制且崩溃日志需要它")
    func oldDeviceSupportIsNotClaimedRebuilt() {
        let platforms: [(id: String, folder: String)] = [
            ("xcode.deviceSupport.iOS", "iOS DeviceSupport"),
            ("xcode.deviceSupport.watchOS", "watchOS DeviceSupport"),
            ("xcode.deviceSupport.tvOS", "tvOS DeviceSupport"),
            ("xcode.deviceSupport.visionOS", "visionOS DeviceSupport"),
        ]
        for platform in platforms {
            #expect(DeveloperCleanupView.notRebuiltTargetIDs.contains(platform.id), "\(platform.id)")
            let path = "Library/Developer/Xcode/\(platform.folder)/iPhone18,2 26.5 (23F77)"
            let item = DevCandidate(
                targetID: platform.id,
                root: .library,
                homeRelativePath: path,
                owner: .xcode,
                size: 1_024,
                modifiedAt: Date(),
                blockedBy: nil,
                isPreselected: true
            )
            let message = DeveloperCleanupView.confirmMessage(selected: [item])
            #expect(!message.contains("工具下次用到时会自己重建"), "\(platform.id): \(message)")
            let detail = DeveloperCleanupView.detail(for: item)
            #expect(detail.contains("~/\(path)"), "\(detail)")
            #expect(detail.contains("更新的版本"), "\(detail)")
            #expect(detail.contains("运行这个系统版本的设备"), "\(detail)")
            #expect(detail.contains("崩溃日志"), "\(detail)")
            #expect(!detail.contains("已经升级") && !detail.contains("已升级"), "\(detail)")
        }

        let latestForModel = DevCandidate(
            targetID: "xcode.deviceSupport.iOS",
            root: .library,
            homeRelativePath: "Library/Developer/Xcode/iOS DeviceSupport/iPad8,1 26.5.2 (23F80)",
            owner: .xcode,
            size: 1_024,
            modifiedAt: Date(),
            blockedBy: nil,
            isPreselected: false
        )
        #expect(DeveloperCleanupView.detail(for: latestForModel).contains("这台设备最新的版本"))
    }
}

/// 从 UserDefaults 里读回上次的更新检查状态（重启后设置里不能回到「还没检查过」）。
@MainActor
@Suite("自动更新：健康状态跨启动保存")
struct UpdateHealthPersistenceTests {
    private func defaults() throws -> (UserDefaults, String) {
        let name = "TidyMacTests.updateHealth.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        return (defaults, name)
    }

    @Test("上次成功检查的时间存进 UserDefaults，重启后读回来；失败记录也留着")
    func healthSurvivesRelaunch() throws {
        let (defaults, name) = try defaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let success = Date(timeIntervalSince1970: 1_800_000_000)
        let failure = success.addingTimeInterval(600)
        var health = UpdateHealth()
        health.recordSuccess(at: success)
        UpdateController.save(health, defaults: defaults)
        #expect(UpdateController.loadHealth(defaults: defaults).lastSuccessfulCheck == success)

        health.recordFailure(message: "appcast 404", at: failure)
        UpdateController.save(health, defaults: defaults)
        let loaded = UpdateController.loadHealth(defaults: defaults)
        #expect(loaded.lastSuccessfulCheck == success)
        #expect(loaded.lastFailure?.message == "appcast 404")
        #expect(loaded.lastFailure?.date == failure)
    }

    @Test("还没成功过时不写日期；成功一次后旧的失败记录被清掉")
    func failureClearsAfterSuccess() throws {
        let (defaults, name) = try defaults()
        defer { defaults.removePersistentDomain(forName: name) }
        UpdateController.save(UpdateHealth(), defaults: defaults)
        #expect(UpdateController.loadHealth(defaults: defaults).lastSuccessfulCheck == nil)

        var failed = UpdateHealth()
        failed.recordFailure(message: "offline", at: Date(timeIntervalSince1970: 1_800_000_000))
        UpdateController.save(failed, defaults: defaults)
        failed.recordSuccess(at: Date(timeIntervalSince1970: 1_800_000_600))
        UpdateController.save(failed, defaults: defaults)
        let loaded = UpdateController.loadHealth(defaults: defaults)
        #expect(loaded.lastFailure == nil)
        #expect(loaded.lastSuccessfulCheck == Date(timeIntervalSince1970: 1_800_000_600))
    }

    @Test("设置里「已下载」那一行：关掉自动下载并安装后，不再说空闲时安装")
    func stagedUpdateTextFollowsAutoInstall() {
        let auto = UpdateFormatting.stagedUpdateDescription(version: "0.3.3", autoInstall: true)
        #expect(auto.contains("关闭窗口后会在空闲时安装"), "\(auto)")

        let manual = UpdateFormatting.stagedUpdateDescription(version: "0.3.3", autoInstall: false)
        #expect(!manual.contains("空闲"), "\(manual)")
        #expect(manual.contains("退出 Tidy Mac 时安装") && manual.contains("现在更新"), "\(manual)")
    }
}

/// 删除前重新核对文件夹修改时间与工具使用记录（如 Cargo `.global-cache`）。
@Suite("开发者空间：删除前重查年龄与活动标记")
struct DevCleanupRecheckTests {
    private func makeFile(_ url: URL, daysAgo: Double, now: Date) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64).write(to: url)
        let date = now.addingTimeInterval(-daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.deletingLastPathComponent().path)
    }

    @Test("建议项在扫描后文件夹被改过时跳过为 recentlyUsed；未改过照常删除；手动选的较新项不拦")
    func rechecksFolderAgeOnlyForPreselected() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = home.url("Library/Caches/npm/_npx/old")
        try makeFile(cache.appendingPathComponent("pkg.bin"), daysAgo: 30, now: now)
        let target = DevTarget(id: "test.age", root: .library, path: "Caches/npm/_npx",
                               layout: .eachChild, owner: .npm,
                               handling: .cleanable(preselect: true, minimumAge: 86_400))
        let preselected = DevCacheScanner().scan(.init(roots: [.library: home.url("Library")],
                                                       runningBundleIDs: [], now: now, catalog: [target]))
            .candidates.first!
        #expect(preselected.isPreselected)

        // 扫描后文件夹被更新。
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)],
                                              ofItemAtPath: cache.appendingPathComponent("pkg.bin").path)
        let mutator = FakeTrashMutator(trash: trash.root)
        let skipped = DevCleanupService.trash([preselected], roots: [.library: home.url("Library")],
                                              runningBundleIDs: [], mutator: mutator, now: now, catalog: [target])
        #expect(skipped.moved.isEmpty)
        #expect(skipped.skipped.map(\.reason) == [.recentlyUsed])

        // 用户手动勾选（非建议项）仍可删除。
        let manual = DevCandidate(targetID: preselected.targetID, root: preselected.root,
                                  homeRelativePath: preselected.homeRelativePath, owner: preselected.owner,
                                  size: preselected.size, modifiedAt: preselected.modifiedAt,
                                  blockedBy: nil, isPreselected: false)
        let removedManual = DevCleanupService.trash([manual], roots: [.library: home.url("Library")],
                                                    runningBundleIDs: [], mutator: mutator, now: now, catalog: [target])
        #expect(removedManual.moved.count == 1)
    }

    @Test("Cargo 缓存：扫描后活动标记更新或消失时跳过为 recentlyUsed；未变照常删除")
    func rechecksCargoActivityMarkersBeforeDelete() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cargoRoot = home.url(".cargo")
        let src = cargoRoot.appendingPathComponent("registry/src")
        try makeFile(src.appendingPathComponent("crate.rs"), daysAgo: 30, now: now)
        let marker = cargoRoot.appendingPathComponent(".global-cache")
        try Data("ok".utf8).write(to: marker)
        let oldDate = now.addingTimeInterval(-10 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: marker.path)

        let target = DevTarget(id: "cargo.registrySrc", root: .cargo, path: "registry/src",
                               layout: .directory, owner: .cargo,
                               handling: .cleanable(preselect: true, minimumAge: 86_400),
                               activityMarkers: DevTarget.cargoActivityMarkers)
        let candidate = DevCacheScanner().scan(.init(roots: [.cargo: cargoRoot],
                                                     runningBundleIDs: [], now: now, catalog: [target]))
            .candidates.first!
        #expect(candidate.isPreselected)

        // 扫描后 `cargo build` 更新了 `.global-cache`。
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: marker.path)
        let mutator = FakeTrashMutator(trash: trash.root)
        let touched = DevCleanupService.trash([candidate], roots: [.cargo: cargoRoot],
                                              runningBundleIDs: [], mutator: mutator, now: now, catalog: [target])
        #expect(touched.moved.isEmpty)
        #expect(touched.skipped.map(\.reason) == [.recentlyUsed])

        // 标记文件不见了也保守跳过。
        try FileManager.default.removeItem(at: marker)
        let missing = DevCleanupService.trash([candidate], roots: [.cargo: cargoRoot],
                                              runningBundleIDs: [], mutator: mutator, now: now, catalog: [target])
        #expect(missing.moved.isEmpty)
        #expect(missing.skipped.map(\.reason) == [.recentlyUsed])

        // 恢复旧标记后可以正常删除。
        try Data("ok".utf8).write(to: marker)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: marker.path)
        let ok = DevCleanupService.trash([candidate], roots: [.cargo: cargoRoot],
                                         runningBundleIDs: [], mutator: mutator, now: now, catalog: [target])
        #expect(ok.moved.count == 1)
    }

    @Test("开发者缓存清理：每项移动前现查运行中 App，中途打开的 App 跳过")
    func trashRechecksRunningAppsPerItem() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let base = "Library/Caches/FakeApp"
        let firstURL = home.root.appendingPathComponent("\(base)/first", isDirectory: true)
        let secondURL = home.root.appendingPathComponent("\(base)/second", isDirectory: true)
        let old = Date().addingTimeInterval(-20 * 86_400)
        for dir in [firstURL, secondURL] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("cache.bin")
            try Data(repeating: 1, count: 8_192).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)
        }
        let target = DevTarget(id: "fake.app", root: .library, path: "Caches/FakeApp",
                               layout: .eachChild, owner: .npm,
                               handling: .cleanable(preselect: true, minimumAge: 0),
                               runningAppBundleIDs: ["com.example.FakeApp"])
        let roots: [DevRoot: URL] = [.library: home.root.appendingPathComponent("Library", isDirectory: true)]
        let report = DevCacheScanner().scan(.init(roots: roots, runningBundleIDs: [], now: Date(), catalog: [target]))
        let first = try #require(report.candidates.first { $0.homeRelativePath.hasSuffix("/first") })
        let second = try #require(report.candidates.first { $0.homeRelativePath.hasSuffix("/second") })

        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var opened = false
            func open() { lock.withLock { opened = true } }
            var isOpen: Bool { lock.withLock { opened } }
        }
        struct OpenAfterFirstMutator: FileSystemMutating {
            let base: FakeTrashMutator
            let onMove: @Sendable () -> Void
            func moveToTrash(_ url: URL) throws -> URL {
                let moved = try base.moveToTrash(url)
                onMove()
                return moved
            }
            func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
            func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
        }

        let flag = Flag()
        let result = DevCleanupService.trash(
            [first, second], roots: roots,
            runningBundleIDs: { flag.isOpen ? ["com.example.FakeApp"] : [] },
            mutator: OpenAfterFirstMutator(base: FakeTrashMutator(trash: trash.root), onMove: { flag.open() }),
            catalog: [target]
        )
        #expect(result.moved.map(\.homeRelativePath) == [first.homeRelativePath])
        #expect(result.skipped.count == 1)
        #expect(result.skipped.first?.reason == .appRunning("com.example.FakeApp"))
        #expect(FileManager.default.fileExists(atPath: secondURL.path))
    }

    @Test("直接删除部分失败且扫描后文件夹变大过：按删除前刚量的大小计算腾出并标没删干净")
    func partialPermanentDeleteAfterGrowthReportsActualFreed() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = "Library/Developer/Xcode/DerivedData"
        let dir = home.root.appendingPathComponent("\(base)/Grow-abc", isDirectory: true)
        let old = Date().addingTimeInterval(-30 * 86_400)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, count) in [("keep.bin", 32_768), ("drop.bin", 65_536)] {
            let file = dir.appendingPathComponent(name)
            try Data(repeating: 3, count: count).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        }
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)
        let roots: [DevRoot: URL] = [.library: home.root.appendingPathComponent("Library", isDirectory: true)]
        let scanner = DevCacheScanner()
        let report = scanner.scan(.init(roots: roots, runningBundleIDs: [], now: Date(), buildRunning: { false }))
        let candidate = try #require(report.candidates.first { $0.homeRelativePath.hasSuffix("Grow-abc") })

        // 扫描之后文件夹变大过（加上旧时间戳的大文件，避免被「最近用过」拦住）。
        let extra = dir.appendingPathComponent("grown.bin")
        try Data(repeating: 9, count: 262_144).write(to: extra)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: extra.path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)

        let result = DevCleanupService.trash(
            [candidate], permanently: true, roots: roots, runningBundleIDs: [],
            mutator: DevPartialMutator(deleteChild: "drop.bin"), scanner: scanner, buildRunning: { false }
        )
        #expect(result.skipped.isEmpty)
        let entry = try #require(result.moved.first)
        #expect(entry.isComplete == false)
        #expect(entry.size >= 65_536 && entry.size < 131_072, "\(entry.size)")
    }

    // MARK: 个人文件夹授权失效后要能重新授权

    @Test("个人文件夹的书签解析不了：不再算已授权，清理页的授权入口才会出现")
    func unreadableHomeBookmarkIsNotGranted() throws {
        let home = try TestDirectory(name: "home-bad-\(UUID().uuidString)")
        defer { home.cleanup() }
        let suite = "TidyMacTests.home.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // 书签数据还在，但已经解析不了（迁移到新 Mac、偏好被改坏）。
        defaults.set(Data("not a bookmark".utf8), forKey: BookmarkDevRootAccess.homeDefaultsKey)

        let access = BookmarkDevRootAccess(defaults: defaults, home: home.root.resolvingSymlinksInPath())

        #expect(!access.hasHomeAccess)
        #expect(access.grantedRoots().isEmpty)
        #expect(access.beginHome() == nil)
    }

    @Test("个人文件夹的书签指向别的文件夹（迁移后的旧路径）：同样不算已授权")
    func homeBookmarkPointingElsewhereIsNotGranted() throws {
        let home = try TestDirectory(name: "home-moved-\(UUID().uuidString)")
        let other = try TestDirectory(name: "home-elsewhere-\(UUID().uuidString)")
        defer { home.cleanup(); other.cleanup() }
        let suite = "TidyMacTests.home.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // 书签本身完全有效，只是指向的不是现在的个人文件夹。
        let data = try other.root.resolvingSymlinksInPath().bookmarkData(
            options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
        )
        defaults.set(data, forKey: BookmarkDevRootAccess.homeDefaultsKey)

        let access = BookmarkDevRootAccess(defaults: defaults, home: home.root.resolvingSymlinksInPath())

        #expect(!access.hasHomeAccess)
        #expect(access.grantedRoots().isEmpty)
    }

    @Test("个人文件夹的书签有效：算已授权；清掉缓存后重新验证，移除书签就变成未授权")
    func validHomeBookmarkIsGrantedAndCacheCanBeCleared() throws {
        let home = try TestDirectory(name: "home-ok-\(UUID().uuidString)")
        defer { home.cleanup() }
        let suite = "TidyMacTests.home.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // 书签解析出来的路径是解析过符号链接的（/var → /private/var），这里用同一形式。
        let resolved = home.root.resolvingSymlinksInPath()
        let data = try resolved.bookmarkData(options: [.withSecurityScope],
                                             includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(data, forKey: BookmarkDevRootAccess.homeDefaultsKey)
        let access = BookmarkDevRootAccess(defaults: defaults, home: resolved)

        #expect(access.hasHomeAccess)
        #expect(access.grantedRoots() == Set(DevRoot.allCases))

        // 书签被移除后，只有清掉缓存才会重新验证——这正是 refreshGrants() 做的事。
        defaults.removeObject(forKey: BookmarkDevRootAccess.homeDefaultsKey)
        #expect(access.hasHomeAccess)
        access.invalidateCache()
        #expect(!access.hasHomeAccess)
        #expect(access.grantedRoots().isEmpty)
    }

    @Test("授权面板里选了别的文件夹：与取消区分开，不能都当成「没授权」悄悄返回")
    func choosingTheWrongFolderIsReportedSeparately() throws {
        let expected = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        // 取消：安静返回。
        #expect(BookmarkDevRootAccess.folderChoice(chosen: nil, expected: expected) == .cancelled)
        // 选错：明确是另一回事，要提示用户。
        #expect(BookmarkDevRootAccess.folderChoice(
            chosen: URL(fileURLWithPath: "/Users/example/Documents", isDirectory: true),
            expected: expected
        ) == .wrongFolder)
        // 选对（结尾斜杠算同一个）：接受，返回标准化后的 URL。
        guard case let .accepted(url) = BookmarkDevRootAccess.folderChoice(
            chosen: URL(fileURLWithPath: "/Users/example/", isDirectory: true),
            expected: expected
        ) else {
            Issue.record("选了同一个文件夹应当被接受")
            return
        }
        #expect(url.path == expected.path)
    }

    @MainActor
    @Test("移除个人文件夹授权：连同逐个位置的旧书签一起删掉，清理进行中不允许")
    func revokeHomeClearsBookmarkAndCache() async throws {
        let home = try TestDirectory(name: "home-revoke-\(UUID().uuidString)")
        defer { home.cleanup() }
        let suite = "TidyMacTests.home.revoke.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let resolved = home.root.resolvingSymlinksInPath()
        let libraryURL = resolved.appendingPathComponent(DevRoot.library.homeRelativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)
        let data = try resolved.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let libraryData = try libraryURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(data, forKey: BookmarkDevRootAccess.homeDefaultsKey)
        defaults.set([DevRoot.library.rawValue: libraryData], forKey: BookmarkDevRootAccess.defaultsKey)

        let access = BookmarkDevRootAccess(defaults: defaults, home: resolved)
        let model = DevCleanupModel(
            access: access,
            logStore: DevCleanupLog(url: home.url("log.json")),
            runningApps: { [] },
            buildRunning: { false },
            requestAccess: { _ in false },
            requestHome: { false },
            revokeHome: { BookmarkDevRootAccess.revokeHome(defaults: defaults) }
        )

        #expect(model.hasHomeAccess)
        #expect(model.grantedRoots == Set(DevRoot.allCases))
        #expect(access.begin(.library) != nil)
        #expect(model.revokeHome())
        #expect(!model.hasHomeAccess)
        #expect(model.grantedRoots.isEmpty)
        #expect(access.begin(.library) == nil)
        #expect(defaults.data(forKey: BookmarkDevRootAccess.homeDefaultsKey) == nil)
        #expect(defaults.dictionary(forKey: BookmarkDevRootAccess.defaultsKey) == nil)
    }

    @MainActor
    @Test("其他清理正在进行时，不允许移除个人文件夹授权")
    func revokeHomeBlockedWhenAnyCleanupIsBusy() async throws {
        final class DummyCleanup {
            var isCleaning = true
        }
        let home = try TestDirectory(name: "home-revoke-busy-\(UUID().uuidString)")
        defer { home.cleanup() }
        let suite = "TidyMacTests.home.revoke.busy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let resolved = home.root.resolvingSymlinksInPath()
        let data = try resolved.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(data, forKey: BookmarkDevRootAccess.homeDefaultsKey)

        let access = BookmarkDevRootAccess(defaults: defaults, home: resolved)
        let model = DevCleanupModel(
            access: access,
            logStore: DevCleanupLog(url: home.url("log.json")),
            runningApps: { [] },
            buildRunning: { false },
            requestAccess: { _ in false },
            requestHome: { false },
            revokeHome: { BookmarkDevRootAccess.revokeHome(defaults: defaults) }
        )
        let otherCleanup = DummyCleanup()
        CleanupActivity.register(otherCleanup) { $0.isCleaning }
        defer { otherCleanup.isCleaning = false }

        #expect(CleanupActivity.isBusy)
        #expect(!model.revokeHome())
        #expect(model.hasHomeAccess)
        #expect(defaults.data(forKey: BookmarkDevRootAccess.homeDefaultsKey) != nil)

        otherCleanup.isCleaning = false
        #expect(model.revokeHome())
        #expect(!model.hasHomeAccess)
    }
}
