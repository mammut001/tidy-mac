import Darwin
import Foundation
import Testing
@testable import TidyMac

@Suite("AI 会话：读取与清理")
struct AgentSessionTests {
    private static let idA = "11111111-2222-3333-4444-555555555555"
    private static let idB = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

    @Test func trashLogKeepsMoreThanOneThousandEntries() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let log = AgentSessionLog(url: directory.root.appendingPathComponent("sessions.json"))
        let stamp = Date(timeIntervalSince1970: 100)
        let entries = (0...1_000).map { index in
            AgentSessionLogEntry(
                id: UUID(), at: stamp, agent: .codex, sessionID: String(index),
                title: nil, project: nil, prompts: 1, replies: 1, tokens: 0,
                size: 1, trashPaths: []
            )
        }

        _ = try log.append(Array(entries.dropFirst()))
        _ = try log.append([entries[0]])
        _ = try log.append([entries[0]])

        #expect(try log.load() == entries)
    }

    private func write(_ home: URL, _ path: String, _ lines: [String], daysAgo: Double = 40) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
        let stamp = Date().addingTimeInterval(-daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
        // 装着它的文件夹也是那时候改的：附件文件夹里任何一层刚改过，扫描都会当作会话还在用。
        var folder = url.deletingLastPathComponent()
        while folder.path.count > home.path.count {
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: folder.path)
            folder.deleteLastPathComponent()
        }
    }

    private static let claudeLines: [String] = [
        #"{"type":"user","cwd":"/Users/me/Projects/Dogether","timestamp":"2026-11-01T10:00:00.000Z","message":{"role":"user","content":"帮我做 App Store 上线"}}"#,
        #"{"type":"user","message":{"role":"user","content":"<command-name>/clear</command-name>"}}"#,
        #"{"type":"assistant","message":{"id":"m1","content":[{"type":"thinking","thinking":"…"}],"usage":{"input_tokens":10,"output_tokens":5,"cache_creation_input_tokens":100,"cache_read_input_tokens":1000}}}"#,
        #"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"好的"}],"usage":{"input_tokens":10,"output_tokens":5,"cache_creation_input_tokens":100,"cache_read_input_tokens":1000}}}"#,
        #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}"#,
        #"{"type":"user","isSidechain":true,"message":{"role":"user","content":"子任务的提问"}}"#,
        #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"再加上截图"}]}}"#,
        #"{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":"加好了"}],"usage":{"input_tokens":1,"output_tokens":20,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#,
        #"{"type":"custom-title","customTitle":"App Store 上线规划"}"#,
    ]

    private static let codexLines: [String] = [
        #"{"type":"session_meta","payload":{"cwd":"/Users/me/Projects/Kanjo","timestamp":"2026-10-12T01:37:52.000Z"}}"#,
        #"{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"You are Codex"}]}}"#,
        #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>…</environment_context>"}]}}"#,
        #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"修一下登录页"}]}}"#,
        #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"我看看"}]}}"#,
        #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":500,"output_tokens":50}}}}"#,
        #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"修好了"}]}}"#,
        #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":900,"output_tokens":80}}}}"#,
    ]

    // MARK: 读取

    @Test("一行一行读：跨块的行能拼起来，太长的行跳过，最后一行没有换行也能读到")
    func lineReader() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let url = dir.root.appendingPathComponent("a.jsonl")
        let long = String(repeating: "x", count: 300)
        try "short-1\n\(long)\nshort-2\nlast".write(to: url, atomically: true, encoding: .utf8)
        var seen: [String?] = []
        JSONLineReader.forEachLine(url, maxLineLength: 100, chunkSize: 7) { line in
            seen.append(line.map { String(decoding: $0, as: UTF8.self) })
        }
        #expect(seen == ["short-1", nil, "short-2", "last"])
    }

    @Test("停止读取 JSONL 后不再交付后续行")
    func stopsReadingBetweenLines() throws {
        let directory = try TestDirectory(); defer { directory.cleanup() }
        let url = directory.url("session.jsonl")
        try Data("first\nsecond\nthird".utf8).write(to: url)
        var lines: [Data] = []
        JSONLineReader.forEachLine(url, shouldStop: { !lines.isEmpty }) { line in
            if let line { lines.append(line) }
        }
        #expect(lines == [Data("first".utf8)])
    }

    @Test("Claude Code：标题、只算你真正的提问、回复按条去重、用量不重复计算")
    func claudeParser() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir.root, "s.jsonl", Self.claudeLines)
        let stats = AgentSessionParser.claudeCode(dir.root.appendingPathComponent("s.jsonl"))
        #expect(stats.title == "App Store 上线规划")
        #expect(stats.prompts == 2)
        #expect(stats.firstPrompts == ["帮我做 App Store 上线", "再加上截图"])
        #expect(stats.replies == 2)
        #expect(stats.tokens == 1_115 + 21)
        #expect(stats.outputTokens == 25)
        #expect(stats.workingDirectory == "/Users/me/Projects/Dogether")
        #expect(stats.startedAt != nil)
    }

    @Test("Codex：系统注入的不算提问，用量取最后一次累计")
    func codexParser() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir.root, "r.jsonl", Self.codexLines)
        let stats = AgentSessionParser.codex(dir.root.appendingPathComponent("r.jsonl"))
        #expect(stats.prompts == 1)
        #expect(stats.firstPrompts == ["修一下登录页"])
        #expect(stats.replies == 2)
        #expect(stats.tokens == 900)
        #expect(stats.outputTokens == 80)
        #expect(stats.workingDirectory == "/Users/me/Projects/Kanjo")
    }

    // MARK: 扫描

    private func makeHome() throws -> TestDirectory {
        let home = try TestDirectory()
        try write(home.root, ".claude/projects/-Users-me-Dogether/\(Self.idA).jsonl", Self.claudeLines)
        try write(home.root, ".claude/projects/-Users-me-Dogether/\(Self.idA)/subagents/agent-1.jsonl", ["{}"])
        try write(home.root, ".claude/projects/-Users-me-Dogether/memory/MEMORY.md", ["- 记忆"])
        try write(home.root, ".claude/projects/-Users-me-Dogether/notes.jsonl", ["{}"])
        try write(home.root, ".claude/file-history/\(Self.idA)/v1", ["x"])
        try write(home.root, ".claude/projects/-Users-me-Other/\(Self.idB).jsonl", Self.claudeLines, daysAgo: 0)
        try write(home.root, ".codex/sessions/2026/10/12/rollout-2026-10-12-x.jsonl", Self.codexLines)
        try write(home.root, ".codex/archived_sessions/rollout-2026-09-01-y.jsonl", Self.codexLines)
        try write(home.root, ".codex/config.toml", ["model = \"x\""])
        return home
    }

    @Test("只找会话文件：项目记忆、不是会话 ID 的文件、设置都不算；附件和文件历史跟着会话走")
    func scannerFindsOnlySessions() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        let byID = Dictionary(uniqueKeysWithValues: report.sessions.map { ($0.sessionID, $0) })
        #expect(Set(byID.keys) == [Self.idA, Self.idB, "rollout-2026-10-12-x", "rollout-2026-09-01-y"])
        let a = try #require(byID[Self.idA])
        #expect(a.extraPaths == [".claude/projects/-Users-me-Dogether/\(Self.idA)", ".claude/file-history/\(Self.idA)"])
        #expect(a.displayTitle == "App Store 上线规划")
        #expect(a.projectName == "Dogether")
        #expect(!a.isActive)
        #expect(!report.sessions.flatMap(\.allPaths).contains { $0.contains("memory") || $0.contains("config") })
        // 一小时内还在写：当作正在进行。
        #expect(byID[Self.idB]?.isActive == true)
    }

    @Test("Claude Code 登记为运行中的会话不能选；进程不在了的登记不算")
    func runningRegistry() throws {
        let home = try makeHome(); defer { home.cleanup() }
        try write(home.root, ".claude/sessions/\(getpid()).json", [#"{"pid":\#(getpid()),"sessionId":"\#(Self.idA)"}"#])
        try write(home.root, ".claude/sessions/999999.json", [#"{"pid":999999,"sessionId":"dead"}"#])
        let running = AgentSessionScanner.runningClaudeSessions(home: home.root)
        #expect(running == [Self.idA])
        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: running)
        #expect(report.sessions.first { $0.sessionID == Self.idA }?.isActive == true)
    }

    @Test("Grok 登记为运行中的会话不能选（文件一小时没改也一样），进程不在了的登记不算；读不出来时挡住所有 Grok 会话")
    func grokRunningRegistry() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let id = "88888888-7777-6666-5555-444444444444"
        let dead = "99999999-7777-6666-5555-444444444444"
        for session in [id, dead] {
            try write(home.root, ".grok/sessions/group/\(session)/summary.json", [#"{"generated_title":"Grok"}"#])
            try write(home.root, ".grok/sessions/group/\(session)/chat_history.jsonl", [#"{"role":"user","content":"hi"}"#])
        }
        // 两个会话的文件都是几十小时前改的：光看文件时间会当成闲置。
        let stamp = Date().addingTimeInterval(-72 * 86_400)
        for session in [id, dead] {
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: home.url(".grok/sessions/group/\(session)").path)
        }

        // 登记里：一个是活进程，一个是早就没了的进程。
        try write(home.root, ".grok/active_sessions.json", [
            #"[{"session_id":"\#(id)","pid":\#(getpid()),"pid_start":"1"},{"session_id":"\#(dead)","pid":999999,"pid_start":"1"}]"#
        ])
        #expect(AgentSessionScanner.runningGrokSessions(home: home.root) == [id])

        let scanner = AgentSessionScanner(agents: [.grok])
        let report = scanner.scan(home: home.root, now: Date(), running: [])
        let byID = Dictionary(uniqueKeysWithValues: report.sessions.map { ($0.sessionID, $0) })
        #expect(byID[id]?.isActive == true, "Grok 还开着：文件没改也不能选")
        #expect(byID[dead]?.isActive == false, "进程不在了的登记不算")

        // 动之前再查一遍：扫描之后会话又被打开了，不动。
        let idle = try #require(byID[dead])
        let reopened = AgentSessionCleanupService.trash([idle], home: home.root, running: { [] },
                                                        runningGrok: { _ in [dead] },
                                                        mutator: FakeTrashMutator(trash: trash.root))
        #expect(reopened.moved.isEmpty)
        #expect(reopened.skipped.map(\.reason) == [.active])
        #expect(home.exists(idle.mainPath))

        // 登记读不出来（nil）：所有 Grok 会话都当作活跃。
        let unknown = AgentSessionCleanupService.trash([idle], home: home.root, running: { [] },
                                                       runningGrok: { _ in nil },
                                                       mutator: FakeTrashMutator(trash: trash.root))
        #expect(unknown.moved.isEmpty)
        #expect(unknown.skipped.map(\.reason) == [.active])

        // 扫描时读不出来：同样当作活跃。
        var blocked = scanner
        blocked.runningGrok = { _ in nil }
        let blockedReport = blocked.scan(home: home.root, now: Date(), running: [])
        #expect(blockedReport.sessions.allSatisfy { $0.isActive })

        // 文件不存在：空集合，不挡住。
        try FileManager.default.removeItem(at: home.url(".grok/active_sessions.json"))
        #expect(AgentSessionScanner.runningGrokSessions(home: home.root) == [])
        // 文件坏了：nil（不知道）。
        try write(home.root, ".grok/active_sessions.json", ["{not json"])
        #expect(AgentSessionScanner.runningGrokSessions(home: home.root) == nil)
        // 坏掉的是文件而不是目录。
        try FileManager.default.removeItem(at: home.url(".grok/active_sessions.json"))
        try write(home.root, ".grok/active_sessions.json/inner", ["x"])
        #expect(AgentSessionScanner.runningGrokSessions(home: home.root) == nil)
    }

    @Test("Grok 的登记不影响 Claude 会话：一个工具读不出来不连累另一个")
    func grokRegistryDoesNotAffectClaudeSessions() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        let claude = try #require(report.sessions.first { $0.sessionID == Self.idA })
        // Grok 的登记读不出来：Claude 会话照样能清。
        let result = AgentSessionCleanupService.trash([claude], home: home.root, running: { [] },
                                                      runningGrok: { _ in nil },
                                                      mutator: FakeTrashMutator(trash: trash.root))
        #expect(result.moved.map(\.sessionID) == [Self.idA])
    }

    @Test("缓存：文件没变就用缓存的统计，变了就重新读")
    func cacheReuse() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let cache = AgentSessionCache(url: home.root.appendingPathComponent("cache.json"))
        let first = AgentSessionScanner().scan(home: home.root, now: Date(), running: [], cache: cache)
        #expect(cache.load().count == first.sessions.count)
        let second = AgentSessionScanner().scan(home: home.root, now: Date(), running: [], cache: cache)
        #expect(second.sessions.map(\.stats) == first.sessions.map(\.stats))
    }

    // MARK: 清理

    @Test("允许移走的只有会话文件和它的附件")
    func allowedPaths() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        let a = try #require(report.sessions.first { $0.sessionID == Self.idA })
        #expect(a.allPaths.allSatisfy { AgentSessionCleanupService.isAllowedPath($0, for: a) })
        #expect(!AgentSessionCleanupService.isAllowedPath(".claude/projects/-Users-me-Dogether/memory", for: a))
        #expect(!AgentSessionCleanupService.isAllowedPath(".claude/projects/-Users-me-Other/\(Self.idB).jsonl", for: a))
        #expect(!AgentSessionCleanupService.isAllowedPath(".claude/settings.json", for: a))
        #expect(!AgentSessionCleanupService.isAllowedPath(".claude/projects/../\(Self.idA).jsonl", for: a))
    }

    private struct AttachmentFailureMutator: FileSystemMutating {
        let trash: FakeTrashMutator
        let rejected: URL

        func moveToTrash(_ url: URL) throws -> URL {
            guard url.path != rejected.path else { throw POSIXError(.EIO) }
            return try trash.moveToTrash(url)
        }

        func moveWithoutOverwrite(from: URL, to: URL) throws {
            try trash.moveWithoutOverwrite(from: from, to: to)
        }

        func createDirectory(at url: URL) throws { try trash.createDirectory(at: url) }
    }

    @Test("附件移动失败时记录部分清理，大小只计实际移动的文件")
    func partialCleanupRecordsOnlyMovedFiles() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let trashRoot = trash.url(".Trash")
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        let session = try #require(report.sessions.first { $0.sessionID == Self.idA })
        let firstAttachment = try #require(session.extraPaths.first)
        let mainSize = AgentSessionScanner.allocatedSize(home.url(session.mainPath))
        let mutator = AttachmentFailureMutator(trash: FakeTrashMutator(trash: trashRoot), rejected: home.url(firstAttachment))

        let result = AgentSessionCleanupService.trash([session], home: home.root, running: [], mutator: mutator)

        let entry = try #require(result.moved.first)
        #expect(entry.wasPartial == true)
        #expect(entry.unmovedPaths == session.extraPaths)
        #expect(entry.matches(".claude/file-history"))
        #expect(!entry.matches(".codex"))
        #expect(entry.trashPaths.count == 1)
        #expect(entry.size == mainSize)
        #expect(!home.exists(session.mainPath))
        #expect(session.extraPaths.allSatisfy { home.exists($0) })

        let log = AgentSessionLog(url: trash.url("history.json"))
        _ = try log.append([entry])
        let saved = try #require(log.load().first)
        #expect(saved.unmovedPaths == session.extraPaths)
        #expect(saved.itemsToRestore.map(\.originalPath) == [session.mainPath])

        // 同名文件占着原位置时，恢复不覆盖，也不移动废纸篓里的文件。
        try "replacement".write(to: home.url(session.mainPath), atomically: true, encoding: .utf8)
        let blocked = AgentSessionCleanupService.restore(saved.itemsToRestore, home: home.root, mutator: mutator)
        #expect(blocked.restored.isEmpty)
        #expect(blocked.failures == [.targetExists])
        #expect(try String(contentsOf: home.url(session.mainPath), encoding: .utf8) == "replacement")
        #expect(FileManager.default.fileExists(atPath: try #require(saved.trashPaths.first)))

        try FileManager.default.removeItem(at: home.url(session.mainPath))
        let restored = AgentSessionCleanupService.restore(saved.itemsToRestore, home: home.root, mutator: mutator)
        #expect(restored.restored == [session.mainPath])
        #expect(restored.failures.isEmpty)
        #expect(session.extraPaths.allSatisfy { home.exists($0) })
        let repeated = AgentSessionCleanupService.restore(saved.itemsToRestore, home: home.root, mutator: mutator)
        #expect(repeated.restored == [session.mainPath])
        #expect(repeated.failures.isEmpty)
    }

    @Test("Grok 已有用量文件更新时刷新缓存，旧扫描不能清理该会话")
    func grokUsageChangesInvalidateCacheAndCleanup() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let folder = ".grok/sessions/group/example"
        try write(home.root, folder + "/summary.json", [#"{"generated_title":"Grok example"}"#])
        try write(home.root, folder + "/usage.json", [#"{"session":{"totalTokens":100}}"#])
        let date = Date().addingTimeInterval(-40 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: home.url(folder).path)
        let cache = AgentSessionCache(url: home.url("cache.json"))
        let scanner = AgentSessionScanner(agents: [.grok])
        let before = try #require(scanner.scan(home: home.root, now: Date(), running: [], cache: cache).sessions.first)
        #expect(before.stats.tokens == 100)
        #expect(!before.isActive)

        let usage = home.url(folder + "/usage.json")
        let file = try FileHandle(forWritingTo: usage)
        try file.write(contentsOf: Data(#"{"session":{"totalTokens":200}}"#.utf8))
        try file.close()
        let mutator = FakeTrashMutator(trash: trash.root)
        let result = AgentSessionCleanupService.trash([before], home: home.root, running: [], mutator: mutator)
        #expect(result.skipped.first?.reason == .changed)
        #expect(mutator.trashed.isEmpty)

        let after = try #require(scanner.scan(home: home.root, now: Date(), running: [], cache: cache).sessions.first)
        #expect(after.stats.tokens == 200)
        #expect(after.isActive)
        #expect(after.scannedVersions[folder + "/summary.json"] == before.scannedVersions[folder + "/summary.json"])
    }

    @Test("Antigravity 只改标题注解也会刷新缓存")
    func antigravityAnnotationChangesInvalidateCache() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let root = ".gemini/antigravity"
        let annotation = root + "/annotations/\(Self.idA).pbtxt"
        try write(home.root, root + "/conversations/\(Self.idA).db", ["sqlite"])
        try write(home.root, annotation, [#"title:"Before""#])
        let cache = AgentSessionCache(url: home.url("cache.json"))
        let scanner = AgentSessionScanner(agents: [.antigravity])
        let before = try #require(scanner.scan(home: home.root, now: Date(), running: [], cache: cache).sessions.first)
        #expect(before.displayTitle == "Before")

        try write(home.root, annotation, [#"title:"After""#])
        let after = try #require(scanner.scan(home: home.root, now: Date(), running: [], cache: cache).sessions.first)
        #expect(after.displayTitle == "After")
        #expect(after.scannedVersions == before.scannedVersions)
    }

    @Test("搜索范围限制批量勾选和清理确认")
    func searchLimitsCleanupSelection() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        let claude = try #require(report.sessions.first { $0.sessionID == Self.idA })
        let codex = try #require(report.sessions.first { $0.agent == .codex })
        let query = "  -Users-me-Dogether/  "

        #expect(report.filtered(for: nil, matching: query).map(\.id) == [claude.id])
        #expect(report.filtered(for: .codex, matching: query).isEmpty)
        #expect(report.filtered(for: .claudeCode, matching: "app store 上线规划").count == 2)
        #expect(report.filtered(for: .claudeCode, matching: "Dogether").count == 2)
        #expect(report.idle(for: 30 * 86_400, now: Date(), matching: query).map(\.id) == [claude.id])
        let batch = AgentSessionTrashSelection(
            report: report, selectedIDs: [claude.id, codex.id], agent: nil, matching: query
        )
        #expect(batch.ids == [claude.id])
        #expect(batch.size == claude.size)
    }

    @Test("同一会话 ID 的两个副本可分别清理，共用文件历史不随其中一个移动")
    func duplicateSessionCopiesHaveSeparateSelections() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let copiedPath = ".claude/projects/-Users-me-Other/\(Self.idA).jsonl"
        try write(home.root, copiedPath, Self.claudeLines)
        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        let copies = report.sessions.filter { $0.sessionID == Self.idA }
        #expect(copies.count == 2)
        #expect(Set(copies.map(\.id)).count == 2)
        let selected = try #require(copies.first { $0.mainPath == copiedPath })
        let other = try #require(copies.first { $0.mainPath != copiedPath })
        let shared = ".claude/file-history/\(Self.idA)"
        #expect(selected.sharedPaths == [shared])
        #expect(other.sharedPaths == [shared])

        let batch = AgentSessionTrashSelection(report: report, selectedIDs: [selected.id], agent: .claudeCode)
        let result = AgentSessionCleanupService.trash(
            copies.filter { batch.ids.contains($0.id) }, home: home.root, running: [],
            mutator: FakeTrashMutator(trash: trash.root)
        )

        #expect(result.moved.count == 1)
        #expect(!home.exists(copiedPath))
        #expect(home.exists(other.mainPath))
        #expect(home.exists(shared))
    }

    @Test("附件被同名替换时，大小与修改时间相同也不移动这一会话")
    func rejectsReplacedAttachmentWithSameMetadata() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        let session = try #require(report.sessions.first { $0.sessionID == Self.idA })
        let attachment = try #require(session.extraPaths.first)
        let originalURL = home.url(attachment)
        let original = try FileInspection.version(at: originalURL)
        let saved = home.url("original-attachment")
        try FileManager.default.moveItem(at: originalURL, to: saved)
        try FileManager.default.copyItem(at: saved, to: originalURL)
        try FileManager.default.setAttributes([.modificationDate: original.modifiedAt], ofItemAtPath: originalURL.path)
        let replacement = try FileInspection.version(at: originalURL)
        #expect(replacement.identity != original.identity)
        #expect(abs(replacement.modifiedAt.timeIntervalSince(original.modifiedAt)) < 0.001)

        let mutator = FakeTrashMutator(trash: trash.root)
        let result = AgentSessionCleanupService.trash([session], home: home.root, running: [], mutator: mutator)

        #expect(result.moved.isEmpty)
        #expect(result.skipped.first?.reason == .changed)
        #expect(mutator.trashed.isEmpty)
        #expect(home.exists(session.mainPath))
        #expect(home.exists(attachment))
    }

    @Test("移到废纸篓：会话和附件一起走、记下标题和用量；记忆不动；正在进行的、扫描后变过的不动")
    func trashFlow() throws {
        let home = try makeHome(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        let codex = try #require(report.sessions.first { $0.sessionID == "rollout-2026-10-12-x" })
        let archived = try #require(report.sessions.first { $0.sessionID == "rollout-2026-09-01-y" })
        // 扫描之后又写了一行：不能动。
        let archivedURL = home.root.appendingPathComponent(archived.mainPath)
        let handle = try FileHandle(forWritingTo: archivedURL)
        try handle.seekToEnd(); try handle.write(contentsOf: Data("{}\n".utf8)); try handle.close()

        let mutator = FakeTrashMutator(trash: trash.root)
        let result = AgentSessionCleanupService.trash(report.sessions, home: home.root, running: [], mutator: mutator)
        let movedIDs = Set(result.moved.map(\.sessionID))
        #expect(movedIDs == [Self.idA, codex.sessionID])
        #expect(Set(result.skipped.map(\.session.sessionID)) == [Self.idB, archived.sessionID])
        #expect(result.skipped.contains { $0.session.sessionID == Self.idB && $0.reason == .active })
        #expect(result.skipped.contains { $0.session.sessionID == archived.sessionID && $0.reason == .changed })

        #expect(!home.exists(".claude/projects/-Users-me-Dogether/\(Self.idA).jsonl"))
        #expect(!home.exists(".claude/projects/-Users-me-Dogether/\(Self.idA)"))
        #expect(!home.exists(".claude/file-history/\(Self.idA)"))
        #expect(home.exists(".claude/projects/-Users-me-Dogether/memory/MEMORY.md"))
        #expect(home.exists(".claude/projects/-Users-me-Dogether/notes.jsonl"))
        #expect(home.exists(".codex/config.toml"))

        let entry = try #require(result.moved.first { $0.sessionID == Self.idA })
        #expect(entry.title == "App Store 上线规划")
        #expect(entry.prompts == 2)
        #expect(entry.tokens == 1_136)
        #expect(entry.trashPaths.count == 3)
    }

    // MARK: Cursor 命令行助手

    private static let cursorMeta = #"{"schemaVersion":1,"createdAtMs":1760000000000,"updatedAtMs":1760000100000,"hasConversation":true,"cwd":"/Users/me/Projects/Dogether"}"#

    /// 写一个 Cursor 会话文件夹：meta.json + store.db（可选）+ -wal（可选）。
    private func writeCursor(_ home: URL, group: String = "0123456789abcdef0123456789abcdef", id: String = idA,
                             store: Bool = true, wal: Bool = false, daysAgo: Double = 40) throws -> String {
        let folder = ".cursor/chats/\(group)/\(id)"
        try write(home, folder + "/meta.json", [Self.cursorMeta], daysAgo: daysAgo)
        if store { try write(home, folder + "/store.db", ["SQLite format 3"], daysAgo: daysAgo) }
        if wal { try write(home, folder + "/store.db-wal", ["wal"], daysAgo: daysAgo) }
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date],
                                              ofItemAtPath: home.appendingPathComponent(folder).path)
        return folder
    }

    @Test("Cursor：一个文件夹一个会话，读 meta.json，不打开 store.db，默认一个都不勾选")
    func cursorFolderIsListedAndNotPreselected() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try writeCursor(home.root, wal: true)
        let report = AgentSessionScanner(agents: [.cursor]).scan(home: home.root, now: Date(), running: [])
        let session = try #require(report.sessions.first)

        #expect(report.sessions.count == 1)
        #expect(session.agent == .cursor)
        #expect(session.agent.displayName == "Cursor")
        #expect(session.sessionID == Self.idA)
        #expect(session.mainPath == folder)
        #expect(session.extraPaths.isEmpty)
        #expect(session.versionPath == folder + "/store.db")
        #expect(session.projectName == "Dogether")
        #expect(session.stats.workingDirectory == "/Users/me/Projects/Dogether")
        #expect(session.stats.startedAt == Date(timeIntervalSince1970: 1_760_000_000))
        #expect(!session.stats.countsKnown)
        #expect(session.size > 0)
        #expect(!session.isActive)
        // 记录在案的版本含 meta.json、store.db 和 -wal，核对时一并检查。
        #expect(session.scannedVersions[folder + "/meta.json"] != nil)
        #expect(session.scannedVersions[folder + "/store.db"] != nil)
        #expect(session.scannedVersions[folder + "/store.db-wal"] != nil)
        // 默认什么都不勾选：可选集合只是「能选」，选中集合由用户决定。
        #expect(report.selectableIDs(for: .cursor) == [session.id])
        #expect(AgentSessionTrashSelection(report: report, selectedIDs: [], agent: .cursor).ids.isEmpty)
    }

    @Test("Cursor：只有 meta.json 没有 store.db、会话 ID 不对、符号链接，都不列")
    func cursorIgnoresIncompleteFolders() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        _ = try writeCursor(home.root, id: Self.idA, store: false)
        _ = try writeCursor(home.root, id: "not-a-session-id")
        // 只有 store.db，没有 meta.json。
        try write(home.root, ".cursor/chats/0123456789abcdef0123456789abcdef/\(Self.idB)/store.db", ["SQLite format 3"])
        // 会话文件夹本身是符号链接。
        let outside = try TestDirectory(); defer { outside.cleanup() }
        try write(outside.root, "meta.json", [Self.cursorMeta])
        try write(outside.root, "store.db", ["SQLite format 3"])
        let linkParent = home.url(".cursor/chats/ffffffffffffffffffffffffffffffff")
        try FileManager.default.createDirectory(at: linkParent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: linkParent.appendingPathComponent("99999999-2222-3333-4444-555555555555"), withDestinationURL: outside.root)

        let report = AgentSessionScanner(agents: [.cursor]).scan(home: home.root, now: Date(), running: [])
        #expect(report.sessions.isEmpty)
    }

    @Test("Cursor：刚写过的会话（一小时内）不能选，也不能清理")
    func cursorFreshSessionIsActiveAndBlocked() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let folder = try writeCursor(home.root, daysAgo: 0)
        let scanner = AgentSessionScanner(agents: [.cursor])
        let report = scanner.scan(home: home.root, now: Date(), running: [])
        let session = try #require(report.sessions.first)
        #expect(session.isActive)
        #expect(report.selectableIDs(for: .cursor).isEmpty)

        let mutator = FakeTrashMutator(trash: trash.root)
        let result = AgentSessionCleanupService.trash([session], home: home.root, running: [], mutator: mutator)
        #expect(result.skipped.first?.reason == .active)
        #expect(mutator.trashed.isEmpty)
        #expect(home.exists(folder))
    }

    @Test("Cursor：旧会话只有 -wal 刚更新，也算正在使用")
    func cursorRecentWalMakesSessionActive() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try writeCursor(home.root)
        try write(home.root, folder + "/store.db-wal", ["wal"], daysAgo: 0)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)],
                                              ofItemAtPath: home.url(folder).path)
        let session = try #require(AgentSessionScanner(agents: [.cursor])
            .scan(home: home.root, now: Date(), running: []).sessions.first)
        #expect(session.isActive)
    }

    @Test("Cursor：扫描后 store.db 被改过就不移动；没改过才整个文件夹移到废纸篓并记入清理记录")
    func cursorChangedStoreIsNotMovedAndUnchangedIsTrashed() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let folder = try writeCursor(home.root)
        let scanner = AgentSessionScanner(agents: [.cursor])
        let session = try #require(scanner.scan(home: home.root, now: Date(), running: []).sessions.first)
        #expect(!session.isActive)
        #expect(AgentSessionCleanupService.isAllowedPath(folder, for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".cursor/chats", for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".cursor/chats/0123456789abcdef0123456789abcdef", for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(folder + "/store.db", for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".cursor/chats/0123456789abcdef0123456789abcdef/\(Self.idB)", for: session))

        // 在原处追加内容（大小和修改时间都变），模拟会话又被写入。
        let store = home.url(folder + "/store.db")
        let handle = try FileHandle(forWritingTo: store)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()
        let mutator = FakeTrashMutator(trash: trash.root)
        let blocked = AgentSessionCleanupService.trash([session], home: home.root, running: [], mutator: mutator)
        #expect(blocked.skipped.first?.reason == .changed)
        #expect(mutator.trashed.isEmpty)
        #expect(home.exists(folder + "/store.db"))

        // 重新扫描后没有变化：整个文件夹一起移走。
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)],
                                              ofItemAtPath: store.path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)],
                                              ofItemAtPath: home.url(folder).path)
        let fresh = try #require(scanner.scan(home: home.root, now: Date(), running: []).sessions.first)
        let moved = AgentSessionCleanupService.trash([fresh], home: home.root, running: [], mutator: mutator)
        #expect(moved.skipped.isEmpty)
        #expect(moved.moved.count == 1)
        #expect(moved.moved.first?.agent == .cursor)
        #expect(moved.moved.first?.project == "Dogether")
        #expect(moved.moved.first?.countsKnown == false)
        #expect(mutator.trashed.count == 1)
        #expect(!home.exists(folder))
    }

    @Test("Cursor：扫描后文件夹里新出现 -wal（会话又开始写）也不移动")
    func cursorNewWalAfterScanBlocksTrash() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let folder = try writeCursor(home.root)
        let session = try #require(AgentSessionScanner(agents: [.cursor])
            .scan(home: home.root, now: Date(), running: []).sessions.first)
        try "wal".write(to: home.url(folder + "/store.db-wal"), atomically: true, encoding: .utf8)
        let mutator = FakeTrashMutator(trash: trash.root)
        let result = AgentSessionCleanupService.trash([session], home: home.root, running: [], mutator: mutator)
        #expect(result.skipped.first?.reason == .changed)
        #expect(mutator.trashed.isEmpty)
    }
}

extension AgentSessionTests {
    /// 压缩存档的 Codex 会话（规则 6）：列出、读不出内容、只能移到废纸篓、默认不勾选。
    @Test("Codex 的 .jsonl.zst：照样列出（读不出内容，写明已压缩），允许移到废纸篓；别的 .zst 不算")
    func codexCompressedSessions() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let name = "rollout-2026-06-30T02-56-16-019f1750-7277-7f50-8187-804ff9c04f25"
        let zst = ".codex/sessions/2026/06/30/\(name).jsonl.zst"
        let archived = ".codex/archived_sessions/rollout-2026-07-03T22-22-57-019f2aef.jsonl.zst"
        for path in [zst, archived, ".codex/sessions/other.zst", ".codex/archived_sessions/rollout-.jsonl.zst"] {
            let url = home.root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0x28, 0xB5, 0x2F, 0xFD, 1, 2, 3]).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: url.path)
        }
        // 同一个会话两种都有：只列明文的。
        let both = "rollout-2026-08-01T00-00-00-dup"
        let url = home.root.appendingPathComponent(".codex/sessions/\(both).jsonl")
        try Self.codexLines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: url.path)
        try Data([1]).write(to: home.root.appendingPathComponent(".codex/sessions/\(both).jsonl.zst"))

        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        #expect(Set(report.sessions.map(\.sessionID)) == [name, "rollout-2026-07-03T22-22-57-019f2aef", both])
        #expect(Set(report.sessions.map(\.id)).count == report.sessions.count, "ID 不能重复")
        let session = try #require(report.sessions.first { $0.sessionID == name })
        #expect(session.isCompressed)
        #expect(!session.stats.countsKnown)
        #expect(session.size > 0)
        #expect(!session.isActive)
        let started = try #require(session.stats.startedAt)
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: started)
        #expect([parts.year, parts.month, parts.day, parts.hour, parts.minute] == [2026, 6, 30, 2, 56])
        #expect(AgentSessionsView.counts(session) == String(localized: "已压缩，看不到内容"))
        #expect(report.sessions.first { $0.sessionID == both }?.isCompressed == false)

        // 允许的路径：只有这个会话自己的 .jsonl／.jsonl.zst。
        #expect(AgentSessionCleanupService.isAllowedPath(zst, for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".codex/sessions/other.zst", for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".codex/config.toml", for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".codex/sessions/2026/06/30/\(name).zst", for: session))

        // 只移到废纸篓（FileSystemMutating.moveToTrash），记录里有废纸篓位置。
        let mutator = FakeTrashMutator(trash: trash.root)
        let result = AgentSessionCleanupService.trash([session], home: home.root, running: [], mutator: mutator)
        #expect(result.moved.map(\.sessionID) == [name])
        #expect(result.moved.first?.trashPaths.count == 1)
        #expect(!home.exists(zst))
        #expect(home.exists(archived))
    }

    private final class ParseRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        private var sized = 0
        func record(_ path: String) { lock.withLock { storage.append(path) } }
        func bumpSized() -> Int {
            lock.withLock {
                sized += 1
                return sized
            }
        }
        var paths: Set<String> { lock.withLock { Set(storage) } }
        func reset() { lock.withLock { storage.removeAll(); sized = 0 } }
    }

    @Test("扫描中途取消：已解析完成的条目会合并进缓存，保留旧条目，下次只解析剩余会话")
    func cancellingScanSavesParsedCacheAndReusesOnNextScan() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let total = 8
        var allPaths: Set<String> = []
        for index in 0..<total {
            let relative = String(format: ".codex/sessions/2026/12/13/rollout-2026-12-13T10-00-%02d-01a272b5-4fec-7322-bf7c-87690cb8fe0%d.jsonl", index, index)
            try write(home.root, relative, Self.codexLines)
            allPaths.insert(relative)
        }
        let cache = AgentSessionCache(url: home.url("cache.json"))
        // 预先写入一条这次扫描不会碰到的旧缓存，验证取消时不会丢失未扫描的旧条目。
        let untouched = ".codex/sessions/untouched.jsonl"
        var untouchedStats = AgentSessionStats()
        untouchedStats.title = "旧缓存"
        let untouchedEntry = AgentSessionCache.Entry(versions: [:], stats: untouchedStats)
        cache.merge([untouched: untouchedEntry])

        let recorder = ParseRecorder()
        let stop = StopFlag()
        var scanner = AgentSessionScanner(agents: [.codex])
        scanner.checkpointInterval = 0 // 仅测取消时的合并落盘路径
        scanner.parser = { item, _, _, _ in
            recorder.record(item.main)
            var stats = AgentSessionStats()
            stats.title = item.sessionID
            return stats
        }
        scanner.sizer = { _, _ in
            if recorder.bumpSized() == 2 { stop.set() }
            return 10
        }

        let cancelledReport = scanner.scan(home: home.root, now: Date(), running: [], cache: cache, isCancelled: { stop.isSet })
        #expect(cancelledReport == .empty)
        let savedAfterCancel = cache.load()
        #expect(savedAfterCancel[untouched]?.stats.title == "旧缓存")
        let cachedNew = Set(savedAfterCancel.keys).subtracting([untouched])
        #expect(cachedNew.count >= 2)
        #expect(cachedNew.count < total)

        // 第二次不取消地扫同一缓存：只解析上次没完成的部分，完整扫描结束后会清掉已不存在的旧条目。
        recorder.reset()
        scanner.sizer = { _, _ in 10 }
        let completed = scanner.scan(home: home.root, now: Date(), running: [], cache: cache)
        #expect(completed.sessions.count == total)
        #expect(recorder.paths.isDisjoint(with: cachedNew))
        #expect(recorder.paths == allPaths.subtracting(cachedNew))
        #expect(cache.load()[untouched] == nil)
        #expect(Set(cache.load().keys) == allPaths)
    }

    private func ageDirectory(_ home: URL, _ relative: String, daysAgo: Double = 40) throws {
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        let root = home.appendingPathComponent(relative)
        for case let item as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: item.path)
        }
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: root.path)
    }

    @Test("附件文件夹太大没查完：会话本身照样可以选，没查完的文件夹留在原处、如实说明；真的刚改过的照旧算正在进行")
    func oversizedExtraDirectoryStaysSelectable() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let root = ".gemini/antigravity"
        let db = "\(root)/conversations/\(Self.idA).db"
        let brain = "\(root)/brain/\(Self.idA)"
        try write(home.root, db, ["sqlite"])
        // 附件文件夹里放很多文件，超过测试里调小的上限。
        for index in 0..<40 {
            try write(home.root, "\(brain)/scratch/f\(index).bin", ["x"])
        }
        try ageDirectory(home.root, brain)

        var scanner = AgentSessionScanner(agents: [.antigravity])
        scanner.deepLimit = 5
        let report = scanner.scan(home: home.root, now: Date(), running: [])
        let session = try #require(report.sessions.first { $0.sessionID == Self.idA })
        #expect(!session.isActive, "没查完不等于正在进行")
        #expect(report.selectableIDs(for: .antigravity) == [session.id])
        #expect(session.extraPaths.isEmpty, "没查完的附件不随会话移走")
        #expect(session.uncheckedExtraPaths == [brain])
        #expect(session.brainSize == nil)
        #expect(AgentSessionsView.subtitle(session).contains("最后使用"), "不能再说「正在进行，不能选」")
        #expect(AgentSessionsView.subtitle(session).contains("正在进行") == false)

        // 移走会话：附件文件夹留在原处，记录里说明没移走。
        let moved = AgentSessionCleanupService.trash([session], home: home.root, running: [],
                                                     mutator: FakeTrashMutator(trash: trash.root))
        let entry = try #require(moved.moved.first)
        #expect(!home.exists(db))
        #expect(home.exists(brain))
        #expect(entry.unmovedPaths == [brain])
    }

    @Test("Codex 会话附件（visualizations、generated_images、attachments）：计入大小、一并移到废纸篓和恢复；其他 UUID 或 .. 被拒")
    func codexArtifactsIncludedTrashedAndRestored() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let trashRoot = trash.url(".Trash")
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        let uuid = "01a272b5-4fec-7322-bf7c-87690cb8fec6"
        let id = "rollout-2026-12-13T10-20-30-\(uuid)"
        let main = ".codex/sessions/2026/12/13/\(id).jsonl"
        let vis = ".codex/visualizations/2026/12/14/\(uuid)"
        let img = ".codex/generated_images/\(uuid)"
        let att = ".codex/attachments/\(uuid)"
        let otherVis = ".codex/visualizations/2026/12/14/\(Self.idB)"

        try write(home.root, main, Self.codexLines)
        try write(home.root, vis + "/preview.mp4", [String(repeating: "v", count: 8_192)])
        try write(home.root, img + "/cover.png", [String(repeating: "i", count: 4_096)])
        try write(home.root, att + "/note.txt", [String(repeating: "a", count: 2_048)])
        try write(home.root, otherVis + "/orphan.mp4", ["other"])
        for dir in [vis, img, att, otherVis] { try ageDirectory(home.root, dir) }

        let report = AgentSessionScanner(agents: [.codex]).scan(home: home.root, now: Date(), running: [])
        let session = try #require(report.sessions.first { $0.sessionID == id })
        #expect(Set(session.extraPaths) == [vis, img, att])
        let expectedSize = [main, vis, img, att].reduce(Int64(0)) { $0 + AgentSessionScanner.allocatedSize(home.url($1)) }
        #expect(session.size == expectedSize)
        #expect(session.size > AgentSessionScanner.allocatedSize(home.url(main)))
        #expect(!session.isActive)

        #expect(AgentSessionCleanupService.isAllowedPath(vis, for: session))
        #expect(AgentSessionCleanupService.isAllowedPath(img, for: session))
        #expect(AgentSessionCleanupService.isAllowedPath(att, for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(otherVis, for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".codex/generated_images/\(Self.idB)", for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".codex/attachments/\(Self.idB)", for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".codex/visualizations/2026/12/../\(uuid)", for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(vis + "/preview.mp4", for: session))
        #expect(!AgentSessionCleanupService.isAllowedPath(".codex/visualizations/abcd/12/14/\(uuid)", for: session))

        let mutator = FakeTrashMutator(trash: trashRoot)
        let trashed = AgentSessionCleanupService.trash([session], home: home.root, running: [], mutator: mutator)
        let entry = try #require(trashed.moved.first)
        #expect(entry.wasPartial == false)
        #expect(entry.trashPaths.count == 4)
        for path in [main, vis, img, att] { #expect(!home.exists(path)) }
        #expect(home.exists(otherVis))

        let restored = AgentSessionCleanupService.restore(entry.itemsToRestore, home: home.root, mutator: mutator)
        #expect(restored.failures.isEmpty)
        #expect(Set(restored.restored) == [main, vis, img, att])
        for path in [main, vis, img, att] { #expect(home.exists(path)) }
    }

    @MainActor
    @Test("Antigravity brain 目录：无 git 工作树时一并移到废纸篓和恢复；含 .git 文件时排除；其他会话 ID 一律拒绝")
    func antigravityBrainExtraAndWorktreeExclusion() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let trashRoot = trash.url(".Trash")
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        let root = ".gemini/antigravity"
        let dbA = "\(root)/conversations/\(Self.idA).db"
        let brainA = "\(root)/brain/\(Self.idA)"
        let dbB = "\(root)/conversations/\(Self.idB).db"
        let brainB = "\(root)/brain/\(Self.idB)"
        let knowledge = "\(root)/knowledge/note.md"

        try write(home.root, dbA, ["sqlite"])
        try write(home.root, brainA + "/scratch/report.md", [String(repeating: "r", count: 8_192)])
        try write(home.root, dbB, ["sqlite"])
        try write(home.root, brainB + "/scratch/wt/.git", ["gitdir: /somewhere/.git/worktrees/wt"])
        try write(home.root, knowledge, ["shared knowledge"])
        try ageDirectory(home.root, brainA)
        try ageDirectory(home.root, brainB)

        let report = AgentSessionScanner(agents: [.antigravity]).scan(home: home.root, now: Date(), running: [])
        let sessionA = try #require(report.sessions.first { $0.sessionID == Self.idA })
        let sessionB = try #require(report.sessions.first { $0.sessionID == Self.idB })

        #expect(sessionA.extraPaths == [brainA])
        #expect(sessionA.excludedWorktreePaths == nil)
        let expectedBrainA = AgentSessionScanner.allocatedSize(home.url(brainA))
        #expect(sessionA.brainSize == expectedBrainA)
        #expect(sessionA.size == AgentSessionScanner.allocatedSize(home.url(dbA)) + expectedBrainA)

        let confirmA = AgentSessionsView.confirmationMessage(
            AgentSessionTrashSelection(report: report, selectedIDs: [sessionA.id], agent: .antigravity)
        )
        #expect(confirmA.contains(FileInspection.formatBytes(expectedBrainA)))

        #expect(sessionB.extraPaths.isEmpty)
        #expect(sessionB.excludedWorktreePaths == [brainB])
        #expect(sessionB.brainSize == nil)

        #expect(AgentSessionCleanupService.isAllowedPath(brainA, for: sessionA))
        #expect(!AgentSessionCleanupService.isAllowedPath(brainB, for: sessionA))
        #expect(!AgentSessionCleanupService.isAllowedPath(brainA, for: sessionB))
        #expect(!AgentSessionCleanupService.isAllowedPath(".gemini/antigravity-cli/brain/\(Self.idA)", for: sessionA))
        #expect(!AgentSessionCleanupService.isAllowedPath(brainA + "/scratch/report.md", for: sessionA))
        #expect(!AgentSessionCleanupService.isAllowedPath(knowledge, for: sessionA))
        #expect(!AgentSessionCleanupService.isAllowedPath("\(root)/brain/../knowledge", for: sessionA))

        let mutator = FakeTrashMutator(trash: trashRoot)
        // 检查之后才在里面建了工作树：整个会话都不动。
        let late = brainA + "/scratch/late/.git"
        // 不用 write：它会连 brain 文件夹本身的时间一起改，那就不是「只有深处变了」。
        try FileManager.default.createDirectory(at: home.url(late).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("gitdir: /somewhere/.git/worktrees/late\n".utf8).write(to: home.url(late))
        let refused = AgentSessionCleanupService.trash([sessionA], home: home.root, running: [], mutator: mutator)
        #expect(refused.moved.isEmpty && refused.skipped.count == 1)
        #expect(home.exists(dbA) && home.exists(late))
        try FileManager.default.removeItem(at: home.url(brainA + "/scratch/late"))
        try ageDirectory(home.root, brainA + "/scratch", daysAgo: 41)

        let movedA = AgentSessionCleanupService.trash([sessionA], home: home.root, running: [], mutator: mutator)
        let entryA = try #require(movedA.moved.first)
        #expect(entryA.trashPaths.count == 2)
        #expect(!home.exists(dbA))
        #expect(!home.exists(brainA))
        #expect(home.exists(knowledge))

        let restoredA = AgentSessionCleanupService.restore(entryA.itemsToRestore, home: home.root, mutator: mutator)
        #expect(restoredA.failures.isEmpty)
        #expect(home.exists(dbA))
        #expect(home.exists(brainA))

        let movedB = AgentSessionCleanupService.trash([sessionB], home: home.root, running: [], mutator: mutator)
        #expect(movedB.moved.count == 1)
        #expect(!home.exists(dbB))
        #expect(home.exists(brainB + "/scratch/wt/.git"))
    }

    @Test("Antigravity 重新打开后新写 -wal（主 .db 不变）：移走前按 changed 跳过")
    func antigravityNewWalBlocksTrash() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let db = ".gemini/antigravity/conversations/\(Self.idA).db"
        try write(home.root, db, ["sqlite-content"])
        let report = AgentSessionScanner(agents: [.antigravity]).scan(home: home.root, now: Date(), running: [])
        let session = try #require(report.sessions.first { $0.sessionID == Self.idA })

        // 主 .db 的大小、修改时间、inode 都不变，只在旁边新出现 -wal。
        let wal = db + "-wal"
        try write(home.root, wal, ["fresh-wal"], daysAgo: 0)
        let result = AgentSessionCleanupService.trash([session], home: home.root, running: [],
                                                      mutator: FakeTrashMutator(trash: trash.root))
        #expect(result.moved.isEmpty)
        #expect(result.skipped.map(\.reason) == [.changed])
        #expect(home.exists(db))
        #expect(home.exists(wal))

        // -wal 消失后换成新出现的 -shm，同样按 changed 跳过。
        try FileManager.default.removeItem(at: home.url(wal))
        let shm = db + "-shm"
        try write(home.root, shm, ["fresh-shm"], daysAgo: 0)
        let shmResult = AgentSessionCleanupService.trash([session], home: home.root, running: [],
                                                         mutator: FakeTrashMutator(trash: trash.root))
        #expect(shmResult.moved.isEmpty)
        #expect(shmResult.skipped.map(\.reason) == [.changed])
        #expect(home.exists(db))
        #expect(home.exists(shm))
    }

    @Test("AI 会话附件深处文件改动：扫描时算活跃，扫描后改动则移走前按 changed 跳过")
    func extraDirectoryDeepModificationChecked() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let root = ".gemini/antigravity"
        let db = "\(root)/conversations/\(Self.idA).db"
        let brain = "\(root)/brain/\(Self.idA)"
        let deepFile = "\(brain)/scratch/sub/note.txt"
        try write(home.root, db, ["sqlite"])
        try write(home.root, deepFile, ["old"])
        // 外层 brain 文件夹设成 40 天前，只有深处文件是新的：扫描应算活跃。
        try ageDirectory(home.root, brain)
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: home.url(deepFile).path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-40 * 86_400)],
                                              ofItemAtPath: home.url(brain).path)
        let activeReport = AgentSessionScanner(agents: [.antigravity]).scan(home: home.root, now: now, running: [])
        #expect(activeReport.sessions.first { $0.sessionID == Self.idA }?.isActive == true)

        // 全部改旧后再扫：不活跃，可以选。
        try ageDirectory(home.root, brain)
        let idleReport = AgentSessionScanner(agents: [.antigravity]).scan(home: home.root, now: now, running: [])
        let session = try #require(idleReport.sessions.first { $0.sessionID == Self.idA })
        #expect(!session.isActive)

        // 扫描之后只改深处文件，外层 brain 文件夹修改时间仍保持 40 天前：移走前按 changed 跳过。
        try "updated".write(to: home.url(deepFile), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: home.url(deepFile).path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-40 * 86_400)],
                                              ofItemAtPath: home.url(brain).path)
        let refused = AgentSessionCleanupService.trash([session], home: home.root, running: [],
                                                       mutator: FakeTrashMutator(trash: trash.root), now: now)
        #expect(refused.moved.isEmpty)
        #expect(refused.skipped.map(\.reason) == [.changed])
        #expect(home.exists(db))
        #expect(home.exists(deepFile))
    }

    @Test("Claude 会话登记：目录不存在为空，读不了或近期坏 JSON 返回未知并挡住所有 Claude 会话，旧坏 JSON 忽略")
    func runningClaudeSessionsUnknownGuardsAll() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(home.root, ".claude/projects/-Users-me-App/\(Self.idA).jsonl", Self.claudeLines)
        let now = Date()

        // 目录不存在 -> 空集合。
        #expect(AgentSessionScanner.runningClaudeSessions(home: home.root, now: now) == [])

        // 只有超过一天前的坏 JSON -> 忽略。
        try write(home.root, ".claude/sessions/111.json", ["{half-written"], daysAgo: 2)
        #expect(AgentSessionScanner.runningClaudeSessions(home: home.root, now: now) == [])

        // 有最近一天内改过的坏 JSON -> 返回 nil，扫描时所有 Claude 会话算活跃，移走前按 active 跳过。
        try write(home.root, ".claude/sessions/222.json", ["{half-written"], daysAgo: 0)
        #expect(AgentSessionScanner.runningClaudeSessions(home: home.root, now: now) == nil)
        let blockedReport = AgentSessionScanner(agents: [.claudeCode]).scan(home: home.root, now: now, running: nil)
        #expect(blockedReport.sessions.first { $0.sessionID == Self.idA }?.isActive == true)

        let idleReport = AgentSessionScanner(agents: [.claudeCode]).scan(home: home.root, now: now, running: [])
        let session = try #require(idleReport.sessions.first { $0.sessionID == Self.idA })
        let refused = AgentSessionCleanupService.trash([session], home: home.root, running: { nil },
                                                       mutator: FakeTrashMutator(trash: trash.root), now: now)
        #expect(refused.moved.isEmpty)
        #expect(refused.skipped.map(\.reason) == [.active])
        #expect(home.exists(session.mainPath))

        // .claude/sessions 存在但不是可读目录（例如成了普通文件）-> 返回 nil。
        let brokenHome = try TestDirectory(); defer { brokenHome.cleanup() }
        try write(brokenHome.root, ".claude/sessions", ["not a dir"], daysAgo: 10)
        #expect(AgentSessionScanner.runningClaudeSessions(home: brokenHome.root, now: now) == nil)
    }

    @Test("批量移走 Claude 会话：每项移走前现查运行中会话，中途打开的会话跳过")
    func trashRechecksRunningSessionsPerItem() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try write(home.root, ".claude/projects/-Users-me-App/\(Self.idA).jsonl", Self.claudeLines)
        try write(home.root, ".claude/projects/-Users-me-App/\(Self.idB).jsonl", Self.claudeLines)
        let now = Date()
        let report = AgentSessionScanner(agents: [.claudeCode]).scan(home: home.root, now: now, running: [])
        let first = try #require(report.sessions.first { $0.sessionID == Self.idA })
        let second = try #require(report.sessions.first { $0.sessionID == Self.idB })

        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var active = false
            func activate() { lock.withLock { active = true } }
            var isActive: Bool { lock.withLock { active } }
        }
        struct TriggerMutator: FileSystemMutating {
            let base: FakeTrashMutator
            let trigger: @Sendable () -> Void
            func moveToTrash(_ url: URL) throws -> URL {
                let moved = try base.moveToTrash(url)
                trigger()
                return moved
            }
            func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
            func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
        }

        let flag = Flag()
        let result = AgentSessionCleanupService.trash(
            [first, second], home: home.root,
            running: { flag.isActive ? [Self.idB] : [] },
            mutator: TriggerMutator(base: FakeTrashMutator(trash: trash.root), trigger: { flag.activate() }),
            now: now
        )
        #expect(result.moved.map(\.sessionID) == [Self.idA])
        #expect(result.skipped.map { ($0.session.sessionID, $0.reason) }.first?.0 == Self.idB)
        #expect(result.skipped.first?.reason == .active)
        #expect(!home.exists(first.mainPath))
        #expect(home.exists(second.mainPath))
    }

    @MainActor
    @Test("Codex thread_history 数据库：只列出大小，不进入任何会话可移走路径，确认文案提醒")
    func codexThreadHistoryDatabaseIsListedOnly() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let rollout = ".codex/sessions/2026/12/13/rollout-2026-12-13T10-20-30-\(Self.idA).jsonl"
        let db = ".codex/thread_history_1.sqlite"
        let wal = ".codex/thread_history_1.sqlite-wal"
        let shm = ".codex/thread_history_1.sqlite-shm"
        try write(home.root, rollout, Self.codexLines)
        try write(home.root, db, [String(repeating: "d", count: 8_192)])
        try write(home.root, wal, [String(repeating: "w", count: 2_048)])
        try write(home.root, shm, [String(repeating: "s", count: 1_024)])
        // 符号链接不应被列出。
        try FileManager.default.createSymbolicLink(at: home.url(".codex/thread_history_2.sqlite"), withDestinationURL: home.url(db))

        let report = AgentSessionScanner(agents: [.codex]).scan(home: home.root, now: Date(), running: [])
        #expect(report.databases.map(\.name) == ["Codex"])
        #expect(report.databases.map(\.homeRelativePath) == [db])
        let expectedSize = [db, wal, shm].reduce(Int64(0)) { $0 + AgentSessionScanner.allocatedSize(home.url($1)) }
        #expect(report.databases.first?.size == expectedSize)
        #expect(!report.sessions.flatMap(\.allPaths).contains { $0.contains("thread_history_") })
        let session = try #require(report.sessions.first)
        #expect(!AgentSessionCleanupService.isAllowedPath(db, for: session))
        let message = AgentSessionsView.confirmationMessage(
            AgentSessionTrashSelection(report: report, selectedIDs: [session.id], agent: .codex)
        )
        #expect(message.contains("Codex 还会在历史数据库里保留一份对话副本，清理会话不会移除它。"))
    }

    @Test("JSONLineReader：读取数百 MB 稀疏文件时内存占用不会随文件大小暴涨")
    func jsonLineReaderKeepsMemoryBounded() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let url = dir.url("large-session.jsonl")
        try makeSparseFile(at: url, size: 256 * 1024 * 1024)

        let growth = try autoreleasepool { () -> Int64 in
            let before = try #require(currentPhysFootprintBytes())
            JSONLineReader.forEachLine(url, chunkSize: 4 * 1024 * 1024) { _ in }
            let after = try #require(currentPhysFootprintBytes())
            return after - before
        }
        #expect(growth < 64 * 1024 * 1024, "读取 256 MB 稀疏 JSONL 后内存增长了 \(growth) 字节")
    }

    @Test("JSONLineReader：块内触发停止时立即结束，不再投递末尾未换行的内容")
    func jsonLineReaderStopsMidChunkWithoutTrailingLine() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let url = dir.url("stop-mid-chunk.jsonl")
        try Data("first\nsecond".utf8).write(to: url)

        var lines: [String] = []
        var stopOnce = false
        JSONLineReader.forEachLine(url, shouldStop: {
            if stopOnce {
                stopOnce = false
                return true
            }
            return false
        }) { data in
            if let data, let text = String(data: data, encoding: .utf8) {
                lines.append(text)
                stopOnce = true
            }
        }
        #expect(lines == ["first"])
    }

    @Test("Codex 首行读取：超过 64 KB 的 session_meta 行仍能拼起来解析出 history_base，且不会读到第二行")
    func codexHistoryBaseReadsFirstLineLongerThanChunk() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let padding = String(repeating: "a", count: 80 * 1024)

        let withBase = dir.url("with-base.jsonl")
        let firstLineWithBase = #"{"type":"session_meta","payload":{"cwd":"/Users/me/App","base_instructions":{"text":"\#(padding)"},"history_base":{"thread_id":"019d0000-0000-7000-8000-000000000099"}}}"#
        let secondLine = #"{"type":"session_meta","payload":{"history_base":{"thread_id":"019d0000-0000-7000-8000-0000000000ff"}}}"#
        try Data((firstLineWithBase + "\n" + secondLine + "\n").utf8).write(to: withBase)
        #expect(AgentSessionParser.codexHistoryBaseID(at: withBase) == "019d0000-0000-7000-8000-000000000099")

        let withoutBase = dir.url("without-base.jsonl")
        let firstLineWithoutBase = #"{"type":"session_meta","payload":{"cwd":"/Users/me/App","base_instructions":{"text":"\#(padding)"}}}"#
        try Data((firstLineWithoutBase + "\n" + secondLine + "\n").utf8).write(to: withoutBase)
        #expect(AgentSessionParser.codexHistoryBaseID(at: withoutBase) == nil)
    }

    @MainActor
    @Test("Codex 被其他明文会话继续（含分段 _UUID 和多层链）：缓存命中也保护、传递活跃状态、不可选、删除前复核且子先父后")
    func codexContinuedSessionChainProtectsBases() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let trashRoot = trash.url(".Trash")
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        let baseUUID = "11111111-1111-1111-1111-111111111111"
        let segUUID = "22222222-2222-2222-2222-222222222222"
        let childUUID = "33333333-3333-3333-3333-333333333333"
        let lateChildUUID = "44444444-4444-4444-4444-444444444444"

        let baseID = "rollout-2026-09-01T00-00-00-\(baseUUID)"
        let middleID = "rollout-2026-09-10T00-00-00-\(baseUUID)_\(segUUID)"
        let childID = "rollout-2026-12-01T00-00-00-\(childUUID)"
        #expect(AgentSessionScanner.codexThreadUUID(from: middleID) == nil)
        #expect(AgentSessionScanner.codexRolloutUUID(from: middleID) == segUUID)
        #expect(AgentSessionScanner.codexRolloutUUID(from: baseID) == baseUUID)

        let basePath = ".codex/sessions/2026/09/01/\(baseID).jsonl"
        let middlePath = ".codex/sessions/2026/09/10/\(middleID).jsonl"
        let childPath = ".codex/sessions/2026/12/01/\(childID).jsonl"

        try write(home.root, basePath, [
            #"{"type":"session_meta","payload":{"cwd":"/Users/me/App","timestamp":"2026-09-01T00:00:00.000Z"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"初始问题"}]}}"#,
        ], daysAgo: 60)
        try write(home.root, middlePath, [
            #"{"type":"session_meta","payload":{"cwd":"/Users/me/App","timestamp":"2026-09-10T00:00:00.000Z","history_base":{"thread_id":"\#(baseUUID)"}}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"分段继续"}]}}"#,
        ], daysAgo: 45)
        try write(home.root, childPath, [
            #"{"type":"session_meta","payload":{"cwd":"/Users/me/App","timestamp":"2026-12-01T00:00:00.000Z","history_base":{"thread_id":"\#(segUUID)"}}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"最新分叉"}]}}"#,
        ], daysAgo: 0)

        let now = Date()
        let cache = AgentSessionCache(url: home.url("cache.json"))
        let scanner = AgentSessionScanner(agents: [.codex])

        // 第一次扫描写入缓存，第二次命中缓存仍要识别 history_base 并沿链传播活跃状态。
        _ = scanner.scan(home: home.root, now: now, running: [], cache: cache)
        let activeReport = scanner.scan(home: home.root, now: now, running: [], cache: cache)
        let activeByID = Dictionary(uniqueKeysWithValues: activeReport.sessions.map { ($0.sessionID, $0) })
        let activeBase = try #require(activeByID[baseID])
        let activeMiddle = try #require(activeByID[middleID])
        let activeChild = try #require(activeByID[childID])

        #expect(activeChild.isActive)
        #expect(!activeChild.hasContinuingSession)
        #expect(activeMiddle.hasContinuingSession)
        #expect(activeMiddle.isActive)
        #expect(activeMiddle.lastActiveAt == activeChild.lastActiveAt)
        #expect(activeBase.hasContinuingSession)
        #expect(activeBase.isActive)
        #expect(activeBase.lastActiveAt == activeChild.lastActiveAt)
        #expect(activeReport.selectableIDs(for: .codex).isEmpty)
        #expect(AgentSessionsView.subtitle(activeBase).contains("另一个会话接着它继续，不能选"))
        #expect(AgentSessionsView.subtitle(activeMiddle).contains("另一个会话接着它继续，不能选"))
        #expect(ReclaimableSummary.sessions(activeReport.sessions).review == 0)
        #expect(ReclaimableSummary.sessions(activeReport.sessions).inUse == activeReport.totalSize)

        // 把子会话也改成闲置（40 天前）：只有叶子子会话能选，两个父会话仍不可选。
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-40 * 86_400)],
                                              ofItemAtPath: home.url(childPath).path)
        let idleReport = scanner.scan(home: home.root, now: now, running: [], cache: cache)
        let idleByID = Dictionary(uniqueKeysWithValues: idleReport.sessions.map { ($0.sessionID, $0) })
        let idleBase = try #require(idleByID[baseID])
        let idleMiddle = try #require(idleByID[middleID])
        let idleChild = try #require(idleByID[childID])

        #expect(!idleBase.isActive && idleBase.hasContinuingSession)
        #expect(!idleMiddle.isActive && idleMiddle.hasContinuingSession)
        #expect(!idleChild.isActive && !idleChild.hasContinuingSession)
        #expect(idleReport.selectableIDs(for: .codex) == [idleChild.id])
        #expect(idleReport.idle(for: 30 * 86_400, now: now).map(\.id) == [idleChild.id])
        #expect(AgentSessionsView.subtitle(idleBase).contains("另一个会话接着它继续，不能选"))
        #expect(ReclaimableSummary.sessions(idleReport.sessions).review == idleChild.size)
        #expect(ReclaimableSummary.sessions(idleReport.sessions).inUse == idleBase.size + idleMiddle.size)

        // 单独删父会话会被 trash() 复核拦下。
        let mutator = FakeTrashMutator(trash: trashRoot)
        let blockedBase = AgentSessionCleanupService.trash([idleBase], home: home.root, running: [], mutator: mutator, now: now)
        #expect(blockedBase.moved.isEmpty)
        #expect(blockedBase.skipped.map(\.reason) == [.hasDependent])
        #expect(home.exists(basePath))

        // 扫描之后新出现一个继续自 child 的明文会话：trash([idleChild]) 必须跳过。
        let latePath = ".codex/sessions/2026/12/02/rollout-2026-12-02T00-00-00-\(lateChildUUID).jsonl"
        try write(home.root, latePath, [
            #"{"type":"session_meta","payload":{"cwd":"/Users/me/App","history_base":{"thread_id":"\#(childUUID)"}}}"#,
        ], daysAgo: 40)
        let blockedByNewChild = AgentSessionCleanupService.trash([idleChild], home: home.root, running: [], mutator: mutator, now: now)
        #expect(blockedByNewChild.moved.isEmpty)
        #expect(blockedByNewChild.skipped.map(\.reason) == [.hasDependent])
        #expect(home.exists(childPath))

        // 移走新增子会话后，一次性传入 [base, middle, child] 会按「子在先、父在后」顺序全部移走。
        try FileManager.default.removeItem(at: home.url(latePath))
        let movedAll = AgentSessionCleanupService.trash([idleBase, idleMiddle, idleChild],
                                                        home: home.root, running: [], mutator: mutator, now: now)
        #expect(movedAll.skipped.isEmpty)
        #expect(movedAll.moved.map(\.sessionID) == [childID, middleID, baseID])
    }

    @Test("批量清理 Codex 时缓存 history_base：同一文件只读一次，中途新出现的子会话仍挡住父会话")
    func codexTrashCachesHistoryBasesAndCatchesMidBatchChild() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let trashRoot = trash.url(".Trash")
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)

        let firstUUID = "aaaa1111-1111-1111-1111-111111111111"
        let parentUUID = "bbbb2222-2222-2222-2222-222222222222"
        let otherUUID = "cccc3333-3333-3333-3333-333333333333"
        let lateChildUUID = "dddd4444-4444-4444-4444-444444444444"

        let firstID = "rollout-2026-09-01T00-00-00-\(firstUUID)"
        let parentID = "rollout-2026-09-02T00-00-00-\(parentUUID)"
        let otherID = "rollout-2026-09-03T00-00-00-\(otherUUID)"
        let lateChildID = "rollout-2026-12-02T00-00-00-\(lateChildUUID)"

        let firstPath = ".codex/sessions/2026/09/01/\(firstID).jsonl"
        let parentPath = ".codex/sessions/2026/09/02/\(parentID).jsonl"
        let otherPath = ".codex/sessions/2026/09/03/\(otherID).jsonl"
        let lateChildPath = ".codex/sessions/2026/12/02/\(lateChildID).jsonl"

        for path in [firstPath, parentPath, otherPath] {
            try write(home.root, path, [
                #"{"type":"session_meta","payload":{"cwd":"/Users/me/App","timestamp":"2026-09-01T00:00:00.000Z"}}"#,
                #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"闲置会话"}]}}"#,
            ], daysAgo: 40)
        }

        let now = Date()
        let report = AgentSessionScanner(agents: [.codex]).scan(home: home.root, now: now, running: [])
        let byID = Dictionary(uniqueKeysWithValues: report.sessions.map { ($0.sessionID, $0) })
        let first = try #require(byID[firstID])
        let parent = try #require(byID[parentID])
        let other = try #require(byID[otherID])

        let lateChildURL = home.url(lateChildPath)
        try FileManager.default.createDirectory(at: lateChildURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)

        var readCounts: [String: Int] = [:]
        let mutator = FakeTrashMutator(trash: trashRoot)
        let result = AgentSessionCleanupService.trash(
            [first, parent, other],
            home: home.root,
            running: { [] },
            readCodexHistoryBase: { url in
                readCounts[url.lastPathComponent, default: 0] += 1
                return AgentSessionParser.codexHistoryBaseID(at: url)
            },
            mutator: mutator,
            now: now,
            onEntry: { entry in
                guard entry.sessionID == firstID else { return }
                let content = #"{"type":"session_meta","payload":{"cwd":"/Users/me/App","history_base":{"thread_id":"\#(parentUUID)"}}}"# + "\n"
                try? Data(content.utf8).write(to: lateChildURL)
            }
        )

        #expect(result.moved.map(\.sessionID) == [firstID, otherID])
        #expect(result.skipped.map(\.session.sessionID) == [parentID])
        #expect(result.skipped.map(\.reason) == [.hasDependent])
        #expect(!home.exists(firstPath))
        #expect(!home.exists(otherPath))
        #expect(home.exists(parentPath))
        #expect(home.exists(lateChildPath))
        #expect(readCounts["\(firstID).jsonl"] == 1)
        #expect(readCounts["\(parentID).jsonl"] == 1)
        #expect(readCounts["\(otherID).jsonl"] == 1)
        #expect(readCounts["\(lateChildID).jsonl"] == 1)
    }

    @Test("用户提问提取：处理 user_query、system-reminder、AGENTS.md、Files 标题和后续文本块，保留普通 # 提问")
    func userPromptFilteringAndExtraction() throws {
        // 直接测试共享 helper 的各种规则。
        #expect(AgentSessionParser.userPrompt(from: [
            "<system-reminder>x</system-reminder><user_query>第一句</user_query><user_query>最后一句</user_query>"
        ]) == "最后一句")
        #expect(AgentSessionParser.userPrompt(from: [
            "<\\system-reminder>注入<\\/system-reminder>\n真正的提问"
        ]) == "真正的提问")
        #expect(AgentSessionParser.userPrompt(from: [
            "<system-reminder>一</system-reminder>\n<system-reminder>二</system-reminder>\n正文"
        ]) == "正文")
        #expect(AgentSessionParser.userPrompt(from: [
            "<user_query>   </user_query>"
        ]) == nil)
        #expect(AgentSessionParser.userPrompt(from: [
            "# AGENTS.md instructions for /Users/me/repo\n\n<INSTRUCTIONS>rules</INSTRUCTIONS>"
        ]) == nil)
        #expect(AgentSessionParser.userPrompt(from: [
            "# Files mentioned by the user:\n\n## a.swift: /repo/a.swift\n\n## My request for Codex:\n修一下列表"
        ]) == "修一下列表")
        #expect(AgentSessionParser.userPrompt(from: [
            "# Files pasted by the user:\n\n```md\n## My request:\n假标题\n```\n\n## My request:\n解释这段"
        ]) == "解释这段")
        let filesNoHeading = "# Files mentioned by the user:\n直接帮我看下 foo.swift"
        #expect(AgentSessionParser.userPrompt(from: [filesNoHeading]) == filesNoHeading)
        #expect(AgentSessionParser.userPrompt(from: ["# 任务\n修 3 个问题"]) == "# 任务\n修 3 个问题")
        #expect(AgentSessionParser.userPrompt(from: ["#126 这个 PR 看看"]) == "#126 这个 PR 看看")
        #expect(AgentSessionParser.userPrompt(from: [
            "<environment_context>ctx</environment_context>",
            "第二个块里的提问"
        ]) == "第二个块里的提问")

        let dir = try TestDirectory(); defer { dir.cleanup() }

        // WorkBuddy：system-reminder + user_query 包裹的提问不能再被丢掉。
        try write(dir.root, "workbuddy.jsonl", [
            #"{"type":"message","role":"user","id":"u1","content":[{"type":"input_text","text":"<system-reminder>sys</system-reminder>\n<user_query>WorkBuddy 真实提问</user_query>"}]}"#,
            #"{"type":"message","role":"assistant","id":"a1","content":[{"type":"output_text","text":"好的"}]}"#,
        ])
        let wbStats = AgentSessionParser.claudeCode(dir.url("workbuddy.jsonl"))
        #expect(wbStats.prompts == 1)
        #expect(wbStats.firstPrompts == ["WorkBuddy 真实提问"])
        #expect(wbStats.replies == 1)

        // Claude Code：第一个文本块是注入标签、第二个文本块是真实提问。
        try write(dir.root, "claude.jsonl", [
            #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>note</system-reminder>"},{"type":"text","text":"Claude 第二块提问"}]}}"#,
        ])
        let claudeStats = AgentSessionParser.claudeCode(dir.url("claude.jsonl"))
        #expect(claudeStats.prompts == 1)
        #expect(claudeStats.firstPrompts == ["Claude 第二块提问"])

        // Codex：跳过 AGENTS.md 注入，从 Files mentioned 里提取请求正文。
        try write(dir.root, "codex.jsonl", [
            #"{"type":"session_meta","payload":{"cwd":"/Users/me/Repo","timestamp":"2026-10-12T01:37:52.000Z"}}"#,
            ##"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /Users/me/Repo\n<INSTRUCTIONS>x</INSTRUCTIONS>"}]}}"##,
            ##"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# Files mentioned by the user:\n\n## a.swift\n\n## My request for Codex:\n修好筛选"}]}}"##,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"已修好"}]}}"#,
        ])
        let codexStats = AgentSessionParser.codex(dir.url("codex.jsonl"))
        #expect(codexStats.prompts == 1)
        #expect(codexStats.firstPrompts == ["修好筛选"])
        #expect(codexStats.replies == 1)
    }

    @Test("会话缓存缺少 parserVersion 时会失效并重新解析")
    func cacheInvalidatesWhenParserVersionDiffers() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let main = ".codex/sessions/2026/10/12/rollout-2026-10-12-\(Self.idA).jsonl"
        try write(home.root, main, Self.codexLines)
        let version = try FileInspection.version(at: home.url(main))

        // 写入没有 parserVersion 字段的旧缓存（版本元数据匹配，但统计是旧的错误值）。
        let cacheURL = home.url("cache.json")
        let encoder = JSONEncoder()
        let encodedVersion = String(decoding: try encoder.encode(version), as: UTF8.self)
        let legacyJSON = """
        {"\(main)":{"versions":{"\(main)":\(encodedVersion)},"stats":{"prompts":99,"replies":88,"tokens":0,"outputTokens":0,"countsKnown":true,"firstPrompts":["旧标题"],"title":"旧标题"}}}
        """
        try Data(legacyJSON.utf8).write(to: cacheURL)

        let cache = AgentSessionCache(url: cacheURL)
        let report = AgentSessionScanner(agents: [.codex]).scan(home: home.root, now: Date(), running: [], cache: cache)
        let session = try #require(report.sessions.first)
        #expect(session.stats.prompts == 1)
        #expect(session.stats.replies == 2)
        #expect(session.stats.firstPrompts == ["修一下登录页"])
        #expect(cache.load()[main]?.parserVersion == AgentSessionCache.Entry.currentParserVersion)
    }

    @Test("Grok 按 type 字段读到 chat_history.jsonl 末尾（超过 400 行），跳过 user_info 和 synthetic_reason，不拿 num_chat_messages 估算")
    func grokParsesTypeEntriesBeyond400LinesAndSkipsSyntheticAndUserInfo() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = ".grok/sessions/group/type-shape"
        try write(home.root, folder + "/summary.json", [
            #"{"generated_title":"生成标题","num_chat_messages":52,"info":{"cwd":"/Users/me/Repo"}}"#
        ])
        try write(home.root, folder + "/usage.json", [
            #"{"session":{"totalTokens":1234,"outputTokens":234}}"#
        ])
        var lines: [String] = [
            #"{"type":"user","content":"<user_info>os: macOS</user_info>"}"#,
            #"{"type":"user","synthetic_reason":"compact","content":"<user_query>合成消息</user_query>"}"#,
            #"{"type":"user","content":"<user_query>第一个问题</user_query>"}"#,
            #"{"type":"assistant","content":"好的，我来处理"}"#,
            #"{"type":"assistant","content":""}"#,
            #"{"type":"reasoning","content":"思考中"}"#,
        ]
        for i in 0..<450 {
            lines.append(#"{"type":"tool_result","content":"result \#(i)"}"#)
        }
        lines.append(#"{"type":"user","content":"<user_query>第 450 行后的问题</user_query>"}"#)
        lines.append(#"{"type":"assistant","content":[{"type":"text","text":"处理完了"}]}"#)
        try write(home.root, folder + "/chat_history.jsonl", lines)

        let stats = AgentSessionParser.grok(home.url(folder))
        #expect(stats.countsKnown)
        #expect(stats.title == "生成标题")
        #expect(stats.prompts == 2)
        #expect(stats.replies == 2)
        #expect(stats.firstPrompts == ["第一个问题", "第 450 行后的问题"])
        #expect(stats.lastPrompt == "第 450 行后的问题")
        #expect(stats.tokens == 1234)
        #expect(stats.outputTokens == 234)
    }

    @MainActor
    @Test("Grok 缺少 chat_history.jsonl 时 countsKnown 为 false，不估算也不说存在数据库里")
    func grokMissingHistorySetsCountsKnownFalseWithNeutralText() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = ".grok/sessions/group/no-history"
        try write(home.root, folder + "/summary.json", [
            #"{"generated_title":"缺失历史","num_chat_messages":20}"#
        ])
        let report = AgentSessionScanner(agents: [.grok]).scan(home: home.root, now: Date(), running: [])
        let session = try #require(report.sessions.first)
        #expect(!session.stats.countsKnown)
        #expect(session.stats.prompts == 0)
        #expect(session.stats.replies == 0)
        #expect(session.stats.firstPrompts.isEmpty)
        let countsText = AgentSessionsView.counts(session)
        #expect(countsText == String(localized: "读不出提问和回复数"))
        #expect(!countsText.contains("数据库"))
    }
}

@MainActor
@Suite("AI 会话：界面状态")
struct AgentSessionsModelTests {
    @Test("取消会话扫描后保留上次完整结果与解析缓存")
    func cancellingScanKeepsLastReportAndCache() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = home.url(".codex/sessions/rollout-cancel-test.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        try Data("{}\n".utf8).write(to: home.url(".codex/sessions/rollout-fast-test.jsonl"))
        let spin = SpinningSizer()
        var scanner = AgentSessionScanner()
        scanner.sizer = { url, isCancelled in
            if url.lastPathComponent == file.lastPathComponent {
                _ = spin.spinIfArmed(isCancelled)
            }
            return 1
        }
        let cache = AgentSessionCache(url: home.url("cache.json"))
        let model = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: home.url("log.json")), cache: cache, scanner: scanner
        )
        await model.scan()
        let previousReport = model.report
        let savedCache = try Data(contentsOf: cache.url)
        #expect(previousReport.sessions.count == 2)
        spin.armed.set()

        let rescan = Task { await model.scan() }
        try await spin.waitUntilEntered()
        let deadline = Date().addingTimeInterval(5)
        let expectedProgress = AgentSessionScanProgress(checked: 1, total: 2)
        while model.scanProgress != expectedProgress && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.scanProgress == expectedProgress)
        model.cancelScan()
        await rescan.value
        #expect(spin.sawCancel.isSet)

        #expect(!model.isScanning)
        #expect(model.scanProgress == nil)
        #expect(!model.isCancellingScan)
        #expect(model.report == previousReport)
        #expect(try Data(contentsOf: cache.url) == savedCache)
    }

    @Test("会话扫描：定时检查传 .background，从 userInitiated 的主线程任务发起也不被提级")
    func scanKeepsRequestedPriority() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = home.url(".codex/sessions/rollout-prio-test.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        let probe = PriorityProbe()
        let model = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: home.url("log.json")), cache: AgentSessionCache(url: home.url("cache.json")),
            runningSessions: { _ in probe.record(); return [] }
        )
        await Task(priority: .userInitiated) { @MainActor in
            await model.scan(priority: .background)
        }.value
        #expect(model.report.sessions.count == 1)
        #expect(probe.allAtMost(.background), "\(probe.summary)")
    }

    @Test("会话扫描：切页取消了上一次扫描，紧接着打开的页面仍然能扫出结果")
    func scanAfterCancelledScanStillScans() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = home.url(".codex/sessions/rollout-gate-test.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        let spin = SpinningSizer()
        var scanner = AgentSessionScanner()
        scanner.sizer = { _, isCancelled in spin.spinIfArmed(isCancelled) ? 999 : 5 }
        let cache = AgentSessionCache(url: home.url("cache.json"))
        let model = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: home.url("log.json")), cache: cache, scanner: scanner
        )
        #expect(model.report.scannedAt == .distantPast)

        spin.armed.set()
        let first = Task { await model.scan() }       // 概览的检查或上一页的 .task
        try await spin.waitUntilEntered()
        first.cancel()                                // 切页：外层任务被取消
        #expect(model.isScanning, "被取消的扫描还在收尾，这正是竞态的窗口")
        await model.scan()                            // 新页面的 .task：不能因为「正在扫」就白白返回
        await first.value

        #expect(model.report.scannedAt != .distantPast, "页面不能一直是没扫过的空白")
        #expect(model.report.sessions.count == 1)
        #expect(model.report.sessions.first?.size == 5, "被打断的截断大小(999)不能当结果")
        #expect(!model.isScanning)
        #expect(FileManager.default.fileExists(atPath: cache.url.path), "补扫完整跑完，缓存也存了")
    }

    @Test("会话扫描：被取消的扫描结果不发布；已经读完的统计留在缓存里，下次不用重读")
    func cancelledScanPublishesNothing() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = home.url(".codex/sessions/rollout-gate-test.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        let spin = SpinningSizer()
        var scanner = AgentSessionScanner()
        scanner.sizer = { _, isCancelled in spin.spinIfArmed(isCancelled) ? 999 : 5 }
        let cache = AgentSessionCache(url: home.url("cache.json"))
        let model = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: home.url("log.json")), cache: cache, scanner: scanner
        )
        spin.armed.set()
        let first = Task { await model.scan() }
        try await spin.waitUntilEntered()
        first.cancel()
        await first.value

        #expect(spin.sawCancel.isSet, "外层取消传进了遍历")
        #expect(model.report.scannedAt == .distantPast)
        #expect(!model.isScanning)
        #expect(Set(cache.load().keys) == [".codex/sessions/rollout-gate-test.jsonl"], "缓存里只有统计，没有被打断的截断大小")
    }

    @Test("会话扫描：同时两个正常的扫描请求，第二个等第一个跑完，不重复扫")
    func concurrentScansDoNotRescan() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = home.url(".codex/sessions/rollout-gate-test.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        let calls = SizerCallCounter()
        var scanner = AgentSessionScanner()
        scanner.sizer = { _, _ in calls.bump(); return 5 }
        let model = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: home.url("log.json")), cache: AgentSessionCache(url: home.url("cache.json")),
            scanner: scanner
        )
        async let a: Void = model.scan()
        async let b: Void = model.scan()
        _ = await (a, b)
        let once = calls.count
        #expect(model.report.sessions.count == 1)
        await model.scan()
        #expect(calls.count == 2 * once, "只有第三次（串行）才会再扫一轮")
    }

    @Test("外层任务被取消（页面切走）时，会话解析真的停下，保留上次结果与缓存；任务一开始就是取消的则不开始解析")
    func cancellingCallingTaskStopsScanAndKeepsReport() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = home.url(".codex/sessions/rollout-task-cancel-test.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        try Data("{}\n".utf8).write(to: home.url(".codex/sessions/rollout-fast-test.jsonl"))
        let spin = SpinningSizer()
        var scanner = AgentSessionScanner()
        scanner.sizer = { url, isCancelled in
            if url.lastPathComponent == file.lastPathComponent, spin.spinIfArmed(isCancelled) { return 999 }
            return 1
        }
        let cache = AgentSessionCache(url: home.url("cache.json"))
        let model = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: home.url("log.json")), cache: cache, scanner: scanner
        )
        await model.scan()
        let previousReport = model.report
        let savedCache = try Data(contentsOf: cache.url)
        #expect(previousReport.sessions.count == 2)

        spin.armed.set()
        let rescan = Task { await model.scan() }
        try await spin.waitUntilEntered()
        rescan.cancel()                       // 不走 model.cancelScan()，只取消调用它的任务
        await rescan.value

        #expect(spin.sawCancel.isSet, "外层任务的取消要传到会话解析里")
        #expect(!model.isScanning)
        #expect(model.scanProgress == nil)
        #expect(model.report == previousReport)
        #expect(try Data(contentsOf: cache.url) == savedCache)

        // 调用任务一开始就是取消的：连解析都不该开始。
        let fresh = StopFlag()
        var scanner2 = AgentSessionScanner()
        scanner2.sizer = { _, _ in fresh.set(); return 1 }
        let model2 = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: home.url("log2.json")), cache: nil, scanner: scanner2
        )
        let pre = Task { () -> Void in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
            await model2.scan()
        }
        pre.cancel()
        await pre.value
        #expect(!fresh.isSet)
        #expect(!model2.isScanning)
        #expect(model2.report == .empty)
    }

    @Test("被取消的会话扫描还在收尾时，新页面再调 scan：等它收尾后自己重扫，不会留下空页面")
    func rescanDuringCancelledScanWindDownPublishes() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = home.url(".codex/sessions/rollout-wind-down-test.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        try Data("{}\n".utf8).write(to: home.url(".codex/sessions/rollout-wind-down-other.jsonl"))
        let spin = SpinningSizer()
        spin.armed.set()                      // 只卡第一次
        var scanner = AgentSessionScanner()
        scanner.sizer = { url, isCancelled in
            if url.lastPathComponent == file.lastPathComponent, spin.spinIfArmed(isCancelled) { return 999 }
            return 1
        }
        let model = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: home.url("log.json")), cache: nil, scanner: scanner
        )
        let first = Task { await model.scan() }
        try await spin.waitUntilEntered()
        #expect(model.isScanning)
        first.cancel()                        // 页面切走：解析还在收尾，isScanning 仍是 true
        let second = Task { await model.scan() }   // 马上又切回来
        await first.value
        await second.value

        #expect(spin.sawCancel.isSet)
        #expect(!model.isScanning)
        #expect(model.report.scannedAt != .distantPast, "被取消的那次丢掉了结果，第二次必须自己重扫并发布")
        #expect(model.report.sessions.count == 2)
    }

    @Test("用户按「取消」按钮停掉的扫描：排队的请求不会替他重扫")
    func cancelButtonScanDoesNotTriggerQueuedRescan() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let file = home.url(".codex/sessions/rollout-button-cancel.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: file)
        let spin = SpinningSizer()
        spin.armed.set()
        var scanner = AgentSessionScanner()
        scanner.sizer = { _, isCancelled in spin.spinIfArmed(isCancelled) ? 999 : 1 }
        let model = AgentSessionsModel(
            access: FakeHomeAccess(home: home.root),
            logStore: AgentSessionLog(url: home.url("log.json")), cache: nil, scanner: scanner
        )
        let first = Task { await model.scan() }
        try await spin.waitUntilEntered()
        model.cancelScan()
        await first.value
        #expect(!model.isScanning)
        #expect(model.report == .empty)
    }

    @Test("扫描、移走、记录、重新扫描；没授权个人文件夹时什么都不做")
    func modelFlow() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let path = ".codex/sessions/2026/10/12/rollout-x.jsonl"
        let url = home.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"你好"}]}}"#
            .appending("\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400 * 40)], ofItemAtPath: url.path)

        let logStore = AgentSessionLog(url: trash.root.appendingPathComponent("log.json"))
        let trashRoot = trash.url(".Trash")
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        let model = AgentSessionsModel(access: FakeHomeAccess(home: home.root), mutator: FakeTrashMutator(trash: trashRoot),
                                       logStore: logStore, cache: nil)
        await model.scan()
        #expect(model.report.sessions.count == 1)
        let session = try #require(model.report.sessions.first)
        #expect(model.report.idle(for: 30 * 86_400, now: Date()).map(\.id) == [session.id])
        let selectedIDs: Set<String> = [session.id, "claudeCode:hidden"]
        let otherSource = AgentSessionTrashSelection(report: model.report, selectedIDs: selectedIDs, agent: .claudeCode)
        #expect(otherSource.ids.isEmpty)
        await model.trash(otherSource)
        #expect(home.exists(path))

        var oldReport = model.report
        oldReport.scannedAt = .distantPast
        let expired = AgentSessionTrashSelection(report: oldReport, selectedIDs: selectedIDs, agent: .codex)
        #expect(expired.ids == [session.id])
        await model.trash(expired)
        #expect(home.exists(path))

        let confirmed = AgentSessionTrashSelection(report: model.report, selectedIDs: selectedIDs, agent: .codex)
        #expect(confirmed.ids == [session.id])
        #expect(confirmed.size == session.size)
        let invalidHistory = Data("invalid history".utf8)
        try invalidHistory.write(to: logStore.url)
        await model.trash(confirmed)
        #expect(model.lastResult?.moved == 1)
        #expect(model.historyIssue != nil)
        #expect(try Data(contentsOf: logStore.url) == invalidHistory)
        #expect(model.log.first?.prompts == 1)
        let entry = try #require(model.log.first)
        #expect(entry.countsKnown == true)
        #expect(entry.matches("你好"))
        #expect(entry.matches("CODEX"))
        #expect(!entry.matches("Claude"))

        #expect(model.report.sessions.isEmpty)

        try FileManager.default.removeItem(at: logStore.url)
        model.refreshHistory()
        #expect(model.historyIssue == nil)
        #expect(try logStore.load() == [entry])

        await model.restore(entry.id)
        #expect(home.exists(path))
        #expect(model.report.sessions.count == 1)
        let saved = try #require(logStore.load().first)
        #expect(saved.restoredPaths == [path])
        #expect(saved.itemsToRestore.isEmpty)
        #expect(model.log == [saved])

        let locked = AgentSessionsModel(access: FakeDevRootAccess(home: home.root, granted: []),
                                        logStore: AgentSessionLog(url: trash.root.appendingPathComponent("log2.json")), cache: nil)
        await locked.scan()
        #expect(locked.report.scannedAt == .distantPast)
    }
}
