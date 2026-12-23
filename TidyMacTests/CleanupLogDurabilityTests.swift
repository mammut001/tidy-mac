import AppKit
import Darwin
import Foundation
import Testing
@testable import TidyMac

/// 把东西移走之后立刻写进清理记录；清理没结束时不让退出。
/// 做法：让 mutator 在第 n 次动手之前读一下磁盘上的记录，看前面已经动过的有没有已经写进去。
final class LogProbeMutator: FileSystemMutating, @unchecked Sendable {
    private let base: FakeTrashMutator
    private let lock = NSLock()
    private var calls = 0
    private var seen: [Int: Int] = [:]
    private let probe: @Sendable () -> Int
    /// 在第几次调用时等一下（给「清理进行中」的检查用）。
    var holdAtCall: Int?
    let entered = StopFlag()
    private let release = DispatchSemaphore(value: 0)

    init(trash: URL, probe: @escaping @Sendable () -> Int) {
        base = FakeTrashMutator(trash: trash)
        self.probe = probe
    }

    /// 第 n 次动手之前，磁盘上记录里有几条。
    func recordsBeforeCall(_ n: Int) -> Int? { lock.withLock { seen[n] } }
    func letGo() { release.signal() }

    private func beforeMove() {
        let call = lock.withLock { () -> Int in
            calls += 1
            seen[calls] = probe()
            return calls
        }
        if call == holdAtCall {
            entered.set()
            release.wait()
        }
    }

    func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func moveToTrash(_ url: URL) throws -> URL {
        beforeMove()
        return try base.moveToTrash(url)
    }
    func removePermanently(_ url: URL) throws {
        beforeMove()
        try FileManager.default.removeItem(at: url)
    }
}

@MainActor
@Suite("清理记录：逐项写入，清理中不退出")
struct CleanupLogDurabilityTests {
    private func codexSession(_ home: TestDirectory, _ name: String) throws {
        let path = ".codex/sessions/2026/10/12/\(name).jsonl"
        let url = home.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"你好"}]}}"#
            .appending("\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400 * 40)], ofItemAtPath: url.path)
    }

    private func folder(_ root: URL, _ path: String, daysAgo: Double) throws {
        let url = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let file = url.appendingPathComponent("sub/blob.bin")
        try Data(count: 3_000).write(to: file)
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        for item in [file, url.appendingPathComponent("sub"), url] {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: item.path)
        }
    }

    private func setTimes(_ url: URL, modified days: Double) {
        let seconds = Date().addingTimeInterval(-days * 86_400).timeIntervalSince1970
        let stamp = timespec(tv_sec: Int(seconds), tv_nsec: 0)
        var times = [stamp, stamp]
        _ = utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW)
    }

    // MARK: AI 会话

    @Test("AI 会话：第二个会话动手之前，第一个已经写进磁盘上的记录；批量结束后不重复")
    func sessionsLogEachMoveImmediately() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try codexSession(home, "rollout-a")
        try codexSession(home, "rollout-b")
        let store = AgentSessionLog(url: trash.url("log.json"))
        let mutator = LogProbeMutator(trash: trash.root) { ((try? store.load()) ?? []).count }
        let model = AgentSessionsModel(access: FakeHomeAccess(home: home.root), mutator: mutator, logStore: store, cache: nil)
        await model.scan()
        #expect(model.report.sessions.count == 2)
        let selection = AgentSessionTrashSelection(report: model.report, selectedIDs: Set(model.report.sessions.map(\.id)),
                                                   agent: .codex)
        await model.trash(selection)

        #expect(mutator.recordsBeforeCall(1) == 0)
        #expect(mutator.recordsBeforeCall(2) == 1, "第一个会话移走后，记录马上落盘，不等整批结束")
        #expect(try store.load().count == 2)
        #expect(model.log.count == 2)
        #expect(model.historyIssue == nil)
    }

    @Test("AI 会话：同一会话的每个文件移走后都写一次，同一个 id；中途失败时记录就是「部分清理」")
    func sessionEntrySnapshotsPerFile() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let id = "11111111-2222-3333-4444-555555555555"
        let base = ".claude/projects/-Users-me-Dogether"
        let line = #"{"type":"user","cwd":"/Users/me/Dogether","message":{"role":"user","content":"hi"}}"#
        for path in ["\(base)/\(id).jsonl", "\(base)/\(id)/subagents/a.jsonl", ".claude/file-history/\(id)/v1"] {
            let url = home.url(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (line + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)],
                                                  ofItemAtPath: url.path)
        }
        // 附件文件夹里任何一层刚改过都算会话还在用：文件夹的时间也改旧。
        for folder in ["\(base)/\(id)/subagents", "\(base)/\(id)", ".claude/file-history/\(id)"] {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)],
                                                  ofItemAtPath: home.url(folder).path)
        }
        let session = try #require(AgentSessionScanner().scan(home: home.root, now: Date(), running: []).sessions.first)
        #expect(session.allPaths.count == 3)

        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [AgentSessionLogEntry] = []
            func add(_ entry: AgentSessionLogEntry) { lock.withLock { items.append(entry) } }
            var all: [AgentSessionLogEntry] { lock.withLock { items } }
        }
        let collector = Collector()
        let result = AgentSessionCleanupService.trash(
            [session], home: home.root, running: [], mutator: FakeTrashMutator(trash: trash.root),
            onEntry: { collector.add($0) }
        )
        let final = try #require(result.moved.first)
        let snapshots = collector.all
        #expect(snapshots.count == 3)
        #expect(Set(snapshots.map(\.id)) == [final.id])
        #expect(snapshots.map(\.trashPaths.count) == [1, 2, 3])
        #expect(snapshots.first?.wasPartial == true)
        #expect(snapshots.first?.unmovedPaths == Array(session.allPaths.dropFirst()))
        #expect(snapshots.last == final)

        // 按 id 合并：先写中间状态、后写最终状态，磁盘上只有一条，是最终的。
        let log = AgentSessionLog(url: trash.url("log.json"))
        for snapshot in snapshots { _ = try log.append([snapshot]) }
        _ = try log.append(result.moved)
        #expect(try log.load() == [final])
    }

    // MARK: 开发者缓存

    @Test("开发者缓存：移到废纸篓按批落盘，直接删除每项立刻落盘；批量结束后不重复")
    func devCleanupLogsEachItemImmediately() async throws {
        for permanently in [false, true] {
            let home = try TestDirectory(); defer { home.cleanup() }
            let trash = try TestDirectory(); defer { trash.cleanup() }
            try folder(home.root, "Library/Developer/Xcode/DerivedData/Old-abc", daysAgo: 30)
            try folder(home.root, "Library/Developer/Xcode/DerivedData/Old-def", daysAgo: 30)
            let store = DevCleanupLog(url: trash.url("log.json"))
            let mutator = LogProbeMutator(trash: trash.root) { store.load().count }
            let model = DevCleanupModel(
                access: FakeDevRootAccess(home: home.root, granted: Set(DevRoot.allCases)),
                mutator: mutator, logStore: store, runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }
            )
            await model.scan()
            let ids = Set(model.report.candidates.filter { $0.blockedBy == nil }.map(\.id))
            #expect(ids.count == 2)
            await model.trash(ids: ids, permanently: permanently)

            #expect(mutator.recordsBeforeCall(1) == 0)
            #expect(mutator.recordsBeforeCall(2) == (permanently ? 1 : 0), "permanently=\(permanently)")
            #expect(store.load().count == 2)
            #expect(model.log.count == 2)
        }
    }

    // MARK: 项目构建产物

    @Test("项目构建产物：移到废纸篓按批落盘，直接删除每项立刻落盘；批量结束后不重复")
    func artifactsLogEachItemImmediately() async throws {
        for permanently in [false, true] {
            let home = try TestDirectory(); defer { home.cleanup() }
            let trash = try TestDirectory(); defer { trash.cleanup() }
            let repo = home.root.appendingPathComponent("Documents/GitHub/proj")
            for file in [".git/index", ".git/HEAD", ".git/logs/HEAD", "package.json", "requirements.txt",
                         "web/package.json", "web/requirements.txt", "web/.venv/pyvenv.cfg"] {
                let url = repo.appendingPathComponent(file)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "x".write(to: url, atomically: true, encoding: .utf8)
            }
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
            try folder(repo, "web/node_modules", daysAgo: 30)
            for path in ["web/.venv/pyvenv.cfg", "web/.venv", "web/node_modules"] {
                setTimes(repo.appendingPathComponent(path), modified: 30)
            }
            for name in ProjectArtifactScanner.gitActivityFiles {
                setTimes(repo.appendingPathComponent(".git").appendingPathComponent(name), modified: 40)
            }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: repo.path)) ?? []
            where !ProjectArtifactScanner.skipped.contains(name) {
                setTimes(repo.appendingPathComponent(name), modified: 40)
            }

            let store = DevCleanupLog(url: trash.url("log.json"))
            let mutator = LogProbeMutator(trash: trash.root) { store.load().count }
            let model = ProjectArtifactsModel(access: FakeHomeAccess(home: home.root), mutator: mutator, logStore: store)
            await model.scan()
            let ids = Set(model.items.filter(\.isSelectable).map(\.id))
            #expect(ids.count == 2, Comment(rawValue: "\(model.items.map(\.relativePath))"))
            await model.remove(ids: ids, permanently: permanently)

            #expect(mutator.recordsBeforeCall(1) == 0)
            #expect(mutator.recordsBeforeCall(2) == (permanently ? 1 : 0), "permanently=\(permanently)")
            #expect(store.load().count == 2)
            #expect(model.log.count == 2)
        }
    }

    // MARK: 临时文件

    @Test("临时文件：移到废纸篓按批落盘，直接删除每项立刻落盘；批量结束后不重复")
    func tempFilesLogEachItemImmediately() async throws {
        for permanently in [false, true] {
            let tmp = try TestDirectory(); defer { tmp.cleanup() }
            let trash = try TestDirectory(); defer { trash.cleanup() }
            try folder(tmp.root, "old-a.abc", daysAgo: 20)
            try folder(tmp.root, "old-b.abc", daysAgo: 20)
            let store = DevCleanupLog(url: trash.url("log.json"))
            let mutator = LogProbeMutator(trash: trash.root) { store.load().count }
            // 回拨 mtime 改不了 ctime，测「旧项」时注入很早的到达时间。
            var scanner = TempScanner()
            scanner.arrivalDate = { _ in .distantPast }
            let model = TempFilesModel(access: CleanupCancellationTests.FakeTempAccess(shared: tmp.root),
                                       requestAccess: { _ in false }, mutator: mutator,
                                       scanner: scanner, logStore: store)
            await model.scan()
            let ids = Set(model.items.filter(\.isSelectable).map(\.id))
            #expect(ids.count == 2)
            await model.trash(ids: ids, permanently: permanently)

            #expect(mutator.recordsBeforeCall(1) == 0)
            #expect(mutator.recordsBeforeCall(2) == (permanently ? 1 : 0), "permanently=\(permanently)")
            #expect(store.load().count == 2)
            #expect(model.log.count == 2)
        }
    }

    // MARK: 批量写入器

    @Test("批量写入器：移动 120 项写文件次数远小于 120，120 条都在且顺序正确")
    func batcherFlushesEvery50ItemsAndPreservesOrder() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let store = DevCleanupLog(url: dir.url("log.json"))
        let writeCount = NSLockBox(0)
        let batcher = DevCleanupLogBatcher(immediate: false, now: { 0.0 }) { entries in
            writeCount.withLock { $0 += 1 }
            return store.append(entries)
        }
        let entries = (0..<120).map { index in
            DevCleanupLogEntry(id: UUID(), at: Date(timeIntervalSince1970: Double(index)),
                               homeRelativePath: "item-\(index)", size: Int64(index), trashPath: "/trash/\(index)")
        }
        for (index, entry) in entries.enumerated() {
            batcher.append(entry)
            if index == 48 { #expect(writeCount.value == 0) }
            if index == 49 { #expect(writeCount.value == 1) }
            if index == 99 { #expect(writeCount.value == 2) }
            if index == 119 { #expect(writeCount.value == 2) }
        }
        #expect(batcher.finish())
        #expect(writeCount.value == 3)
        let loaded = store.load()
        #expect(loaded.count == 120)
        #expect(loaded.map(\.homeRelativePath) == entries.reversed().map(\.homeRelativePath))
    }

    @Test("批量写入器：可注入时钟满 1 秒或中途取消立刻刷盘")
    func batcherFlushesOnIntervalAndCancel() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let store = DevCleanupLog(url: dir.url("log.json"))
        let clock = NSLockBox<TimeInterval>(0.0)
        let writeCount = NSLockBox(0)
        let batcher = DevCleanupLogBatcher(immediate: false, now: { clock.value }) { entries in
            writeCount.withLock { $0 += 1 }
            return store.append(entries)
        }
        let make = { (i: Int) in
            DevCleanupLogEntry(id: UUID(), at: Date(timeIntervalSince1970: Double(i)),
                               homeRelativePath: "t-\(i)", size: 1, trashPath: "/trash/\(i)")
        }
        let items = (0..<4).map(make)
        batcher.append(items[0])
        clock.withLock { $0 = 0.5 }
        batcher.append(items[1])
        #expect(writeCount.value == 0)
        clock.withLock { $0 = 1.0 }
        batcher.append(items[2])
        #expect(writeCount.value == 1)
        #expect(store.load().map(\.homeRelativePath) == ["t-2", "t-1", "t-0"])

        clock.withLock { $0 = 1.1 }
        batcher.append(items[3])
        #expect(writeCount.value == 1)
        // 模拟中途取消：flushPending 必须把缓冲里的写掉。
        batcher.flushPending()
        #expect(writeCount.value == 2)
        #expect(store.load().map(\.homeRelativePath) == ["t-3", "t-2", "t-1", "t-0"])
    }

    @Test("批量写入器：直接删除每项立刻落盘")
    func batcherWritesImmediatelyWhenPermanent() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let store = DevCleanupLog(url: dir.url("log.json"))
        let writeCount = NSLockBox(0)
        let batcher = DevCleanupLogBatcher(immediate: true, now: { 0.0 }) { entries in
            writeCount.withLock { $0 += 1 }
            return store.append(entries)
        }
        let entries = (0..<5).map { index in
            DevCleanupLogEntry(id: UUID(), at: Date(timeIntervalSince1970: Double(index)),
                               homeRelativePath: "perm-\(index)", size: 1, trashPath: "")
        }
        for (index, entry) in entries.enumerated() {
            batcher.append(entry)
            #expect(writeCount.value == index + 1)
            #expect(store.load().count == index + 1)
        }
        #expect(batcher.finish())
        #expect(writeCount.value == 5)
        #expect(store.load().map(\.homeRelativePath) == entries.reversed().map(\.homeRelativePath))
    }

    @Test("批量写入器：写失败后补写成功，无丢失无重复")
    func batcherRetriesFailedWritesWithoutDuplicates() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let store = DevCleanupLog(url: dir.url("log.json"))
        let attempt = NSLockBox(0)
        let batcher = DevCleanupLogBatcher(immediate: false, now: { 0.0 }) { entries in
            let current = attempt.withLock { value -> Int in
                value += 1
                return value
            }
            // 第 1 次刷盘（前 50 条）失败；后续全部成功。
            if current == 1 { return false }
            return store.append(entries)
        }
        let entries = (0..<120).map { index in
            DevCleanupLogEntry(id: UUID(), at: Date(timeIntervalSince1970: Double(index)),
                               homeRelativePath: "retry-\(index)", size: 1, trashPath: "/trash/\(index)")
        }
        for entry in entries { batcher.append(entry) }
        #expect(batcher.finish())
        let loaded = store.load()
        #expect(loaded.count == 120)
        #expect(Set(loaded.map(\.id)).count == 120)
        #expect(Set(loaded.map(\.homeRelativePath)) == Set(entries.map(\.homeRelativePath)))

        // 直接删除模式下某项写入失败，finish 补写成功且不重复。
        let dir2 = try TestDirectory(); defer { dir2.cleanup() }
        let store2 = DevCleanupLog(url: dir2.url("log.json"))
        let permAttempt = NSLockBox(0)
        let permBatcher = DevCleanupLogBatcher(immediate: true, now: { 0.0 }) { entries in
            let current = permAttempt.withLock { value -> Int in
                value += 1
                return value
            }
            if current == 1 { return false }
            return store2.append(entries)
        }
        let e1 = DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "p1", size: 1, trashPath: "")
        let e2 = DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "p2", size: 1, trashPath: "")
        permBatcher.append(e1)
        permBatcher.append(e2)
        #expect(store2.load().map(\.id) == [e2.id])
        #expect(permBatcher.finish())
        let loaded2 = store2.load()
        #expect(loaded2.count == 2)
        #expect(Set(loaded2.map(\.id)) == [e1.id, e2.id])
    }

    @Test("记录文件：同一个 id 写两次只留一条")
    func devLogIgnoresKnownIDs() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let log = DevCleanupLog(url: dir.url("log.json"))
        let entry = DevCleanupLogEntry(id: UUID(), at: Date(), homeRelativePath: "a", size: 1, trashPath: "/x")
        log.append([entry])
        log.append([entry])
        #expect(log.load() == [entry])
    }

    // MARK: 退出

    @Test("清理在进行：退出被取消并提示；没有清理就正常退出")
    func quitGuardDecision() {
        var warned = 0
        #expect(CleanupActivity.terminateReply(isBusy: true, warn: { warned += 1 }) == .terminateCancel)
        #expect(warned == 1)
        #expect(CleanupActivity.terminateReply(isBusy: false, warn: { warned += 1 }) == .terminateNow)
        #expect(warned == 1)
    }

    @Test("清理进行中，登记过的模型让应用处于忙碌状态")
    func busyWhileCleaning() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try codexSession(home, "rollout-a")
        try codexSession(home, "rollout-b")
        let store = AgentSessionLog(url: trash.url("log.json"))
        let mutator = LogProbeMutator(trash: trash.root) { 0 }
        mutator.holdAtCall = 2
        let model = AgentSessionsModel(access: FakeHomeAccess(home: home.root), mutator: mutator, logStore: store, cache: nil)
        await model.scan()
        let selection = AgentSessionTrashSelection(report: model.report, selectedIDs: Set(model.report.sessions.map(\.id)),
                                                   agent: .codex)
        let task = Task { await model.trash(selection) }
        let deadline = Date().addingTimeInterval(10)
        while !mutator.entered.isSet && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(mutator.entered.isSet)
        #expect(model.isCleaning)
        #expect(CleanupActivity.isBusy)
        #expect(CleanupActivity.terminateReply(warn: {}) == .terminateCancel)
        mutator.letGo()
        await task.value
        #expect(!model.isCleaning)
    }

    @Test("完整清理记录弹窗：保留并可搜索全部 500 条记录，不限于前 5 条")
    func fullCleanupLogSheetShowsAll500Entries() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let entries = (0..<DevCleanupLog.limit).map { index in
            DevCleanupLogEntry(
                id: UUID(),
                at: now.addingTimeInterval(Double(-index * 60)),
                homeRelativePath: "Library/Caches/item-\(index)",
                size: Int64(index + 1) * 1_024,
                trashPath: index.isMultiple(of: 2) ? "/.Trash/item-\(index)" : ""
            )
        }
        #expect(entries.count == 500)
        let all = DevCleanupLogSheet.filter(entries, matching: "")
        #expect(all.count == 500)
        let last = DevCleanupLogSheet.filter(entries, matching: "item-499")
        #expect(last.count == 1)
        #expect(last.first?.displayPath == "~/Library/Caches/item-499")
    }
}

private final class NSLockBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { storage = initial }
    var value: T { lock.withLock { storage } }
    func withLock<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&storage) } }
}
