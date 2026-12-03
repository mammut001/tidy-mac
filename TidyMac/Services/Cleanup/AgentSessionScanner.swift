import Darwin
import Foundation

/// 一行一行读 JSONL，不把整个文件读进内存（会话文件常常几百 MB）。
/// 超过 `maxLineLength` 的行（多半是工具输出、截图）不解析，交给回调一个 nil。
enum JSONLineReader {
    static func forEachLine(_ url: URL, maxLineLength: Int = 512 * 1024, chunkSize: Int = 4 * 1024 * 1024,
                            _ body: (Data?) -> Void) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var pending = Data()
        var skipping = false
        while let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty {
            var start = chunk.startIndex
            while start < chunk.endIndex {
                guard let newline = chunk[start...].firstIndex(of: 0x0A) else {
                    if !skipping {
                        pending.append(chunk[start...])
                        if pending.count > maxLineLength { skipping = true; pending.removeAll() }
                    }
                    break
                }
                if skipping {
                    body(nil)
                    skipping = false
                } else {
                    pending.append(chunk[start..<newline])
                    if pending.count > maxLineLength { body(nil) } else if !pending.isEmpty { body(pending) }
                    pending.removeAll(keepingCapacity: true)
                }
                start = chunk.index(after: newline)
            }
        }
        if skipping { body(nil) } else if !pending.isEmpty, pending.count <= maxLineLength { body(pending) }
    }
}

/// 从会话文件里读出标题、提问、回复和用量。只读。
enum AgentSessionParser {
    // ISO8601DateFormatter 是线程安全的。
    nonisolated(unsafe) private static let isoFull: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = ISO8601DateFormatter()

    static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        return isoFull.date(from: text) ?? iso.date(from: text)
    }

    /// 系统注入或命令回显（「<command-name>」「<environment_context>」之类），不算你的提问。
    static func isInjected(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
    }

    static func object(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    // MARK: Claude Code

    static func claudeCode(_ url: URL) -> AgentSessionStats {
        var stats = AgentSessionStats()
        var agentName: String?
        var usageByMessage: [String: (total: Int64, output: Int64)] = [:]
        var repliedMessages: Set<String> = []
        JSONLineReader.forEachLine(url) { line in
            guard let line, let entry = object(line) else { return }
            if stats.workingDirectory == nil, let cwd = entry["cwd"] as? String { stats.workingDirectory = cwd }
            if stats.startedAt == nil, let date = date(entry["timestamp"]) { stats.startedAt = date }
            switch entry["type"] as? String {
            case "custom-title":
                if let title = entry["customTitle"] as? String, !title.isEmpty { stats.title = title }
            case "agent-name":
                if let name = entry["agentName"] as? String, !name.isEmpty { agentName = name }
            case "summary":
                if stats.title == nil, let summary = entry["summary"] as? String, !summary.isEmpty { agentName = agentName ?? summary }
            case "user":
                guard entry["isSidechain"] as? Bool != true, entry["isMeta"] as? Bool != true,
                      let message = entry["message"] as? [String: Any] else { return }
                if let text = message["content"] as? String {
                    if !isInjected(text) { stats.addPrompt(text) }
                } else if let blocks = message["content"] as? [[String: Any]],
                          !blocks.contains(where: { $0["type"] as? String == "tool_result" }),
                          let text = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String,
                          !isInjected(text) {
                    stats.addPrompt(text)
                }
            case "assistant":
                guard entry["isSidechain"] as? Bool != true,
                      let message = entry["message"] as? [String: Any] else { return }
                let id = message["id"] as? String ?? UUID().uuidString
                if let blocks = message["content"] as? [[String: Any]],
                   blocks.contains(where: { $0["type"] as? String == "text" }) {
                    repliedMessages.insert(id)
                }
                if let usage = message["usage"] as? [String: Any] {
                    func int(_ key: String) -> Int64 { (usage[key] as? NSNumber)?.int64Value ?? 0 }
                    let output = int("output_tokens")
                    let total = int("input_tokens") + output + int("cache_creation_input_tokens") + int("cache_read_input_tokens")
                    // 同一条回复会分成好几行写，每行带同样的用量：按回复去重。
                    usageByMessage[id] = (total, output)
                }
            default:
                break
            }
        }
        if stats.title == nil { stats.title = agentName }
        stats.replies = repliedMessages.count
        stats.tokens = usageByMessage.values.reduce(0) { $0 + $1.total }
        stats.outputTokens = usageByMessage.values.reduce(0) { $0 + $1.output }
        return stats
    }

    // MARK: Codex

    static func codex(_ url: URL) -> AgentSessionStats {
        var stats = AgentSessionStats()
        JSONLineReader.forEachLine(url) { line in
            guard let line, let entry = object(line) else { return }
            let payload = entry["payload"] as? [String: Any] ?? [:]
            switch (entry["type"] as? String, payload["type"] as? String) {
            case ("session_meta", _):
                stats.workingDirectory = payload["cwd"] as? String ?? stats.workingDirectory
                stats.startedAt = date(payload["timestamp"]) ?? date(entry["timestamp"]) ?? stats.startedAt
            case ("response_item", "message"):
                let texts = (payload["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                switch payload["role"] as? String {
                case "user":
                    if let text = texts.first(where: { !isInjected($0) }) { stats.addPrompt(text) }
                case "assistant":
                    if !texts.isEmpty { stats.replies += 1 }
                default: break
                }
            case ("event_msg", "token_count"):
                // 累计用量：取最后一次。
                if let info = payload["info"] as? [String: Any],
                   let total = info["total_token_usage"] as? [String: Any] {
                    stats.tokens = (total["total_tokens"] as? NSNumber)?.int64Value ?? stats.tokens
                    stats.outputTokens = (total["output_tokens"] as? NSNumber)?.int64Value ?? stats.outputTokens
                }
            default:
                break
            }
        }
        return stats
    }
}

/// 找出 Claude Code、Codex 的会话并读出统计。只读。
struct AgentSessionScanner: Sendable {
    /// 一小时内还在写的会话当作正在进行（规则 2）。
    static let activeWindow: TimeInterval = 3_600

    var sizer: @Sendable (URL) -> Int64 = { url in
        (try? FileInspection.fileType(at: url)) == .directory
            ? DevCacheScanner.allocatedSize(url)
            : Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }

    struct Found: Sendable {
        let agent: AgentKind
        let sessionID: String
        let main: String
        let extras: [String]
    }

    // MARK: 找文件

    /// Claude Code：「.claude/projects/<项目>/<会话 ID>.jsonl」，加上同名附件文件夹和文件历史。
    func findClaudeCode(home: URL) -> [Found] {
        let projects = home.appendingPathComponent(".claude/projects", isDirectory: true)
        guard DevCacheScanner.isRealDirectoryPath(projects, under: home) else { return [] }
        var found: [Found] = []
        for project in SpaceAnalyzer.children(of: projects) {
            let folder = projects.appendingPathComponent(project, isDirectory: true)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names.sorted() where name.hasSuffix(".jsonl") {
                let id = String(name.dropLast(".jsonl".count))
                guard Self.isSessionID(id),
                      (try? FileInspection.fileType(at: folder.appendingPathComponent(name))) == .regular else { continue }
                var extras: [String] = []
                let sibling = ".claude/projects/\(project)/\(id)"
                if (try? FileInspection.fileType(at: home.appendingPathComponent(sibling))) == .directory {
                    extras.append(sibling)
                }
                let history = ".claude/file-history/\(id)"
                if (try? FileInspection.fileType(at: home.appendingPathComponent(history))) == .directory {
                    extras.append(history)
                }
                found.append(Found(agent: .claudeCode, sessionID: id,
                                   main: ".claude/projects/\(project)/\(name)", extras: extras))
            }
        }
        return found
    }

    /// Codex：「.codex/sessions」和「.codex/archived_sessions」里的「rollout-*.jsonl」。
    func findCodex(home: URL) -> [Found] {
        var found: [Found] = []
        for folder in [".codex/sessions", ".codex/archived_sessions"] {
            let base = home.appendingPathComponent(folder, isDirectory: true)
            guard DevCacheScanner.isRealDirectoryPath(base, under: home),
                  let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"),
                      (try? FileInspection.fileType(at: url)) == .regular else { continue }
                let root = home.standardizedFileURL.path + "/"
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(root) else { continue }
                found.append(Found(agent: .codex, sessionID: String(name.dropLast(".jsonl".count)),
                                   main: String(path.dropFirst(root.count)), extras: []))
            }
        }
        return found
    }

    /// 「8 位-4-4-4-12 位」的会话 ID。
    static func isSessionID(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [8, 4, 4, 4, 12] && text.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    // MARK: 正在进行的会话

    /// Claude Code 登记为运行中的会话（`.claude/sessions/<进程号>.json`，进程还在）。
    static func runningClaudeSessions(home: URL) -> Set<String> {
        let folder = home.appendingPathComponent(".claude/sessions", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var ids: Set<String> = []
        for name in names where name.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let entry = AgentSessionParser.object(data),
                  let id = entry["sessionId"] as? String else { continue }
            if let pid = (entry["pid"] as? NSNumber)?.int32Value, pid > 0 {
                // 进程不在了：登记是残留的。没权限查看（EPERM）说明进程还在。
                guard kill(pid, 0) == 0 || errno == EPERM else { continue }
            }
            ids.insert(id)
        }
        return ids
    }

    // MARK: 扫描

    func scan(home: URL, now: Date, running: Set<String>, cache: AgentSessionCache? = nil,
              isCancelled: @escaping @Sendable () -> Bool = { false }) -> AgentSessionReport {
        let found = findClaudeCode(home: home) + findCodex(home: home)
        let box = AgentSessionBox(count: found.count)
        let sizer = sizer
        let cached = cache?.load() ?? [:]
        DispatchQueue.concurrentPerform(iterations: found.count) { index in
            guard !isCancelled() else { return }
            let item = found[index]
            let mainURL = home.appendingPathComponent(item.main)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: mainURL.path),
                  let modified = attributes[.modificationDate] as? Date else { return }
            let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let stats: AgentSessionStats
            if let hit = cached[item.main], hit.fileSize == fileSize, hit.modifiedAt == modified {
                stats = hit.stats
            } else {
                stats = item.agent == .claudeCode
                    ? AgentSessionParser.claudeCode(mainURL) : AgentSessionParser.codex(mainURL)
            }
            let size = ([item.main] + item.extras).reduce(Int64(0)) { $0 + sizer(home.appendingPathComponent($1)) }
            let active = (item.agent == .claudeCode && running.contains(item.sessionID))
                || now.timeIntervalSince(modified) < Self.activeWindow
            box.set(index, AgentSession(agent: item.agent, sessionID: item.sessionID, mainPath: item.main,
                                        extraPaths: item.extras, size: size, mainFileSize: fileSize,
                                        lastActiveAt: modified, stats: stats, isActive: active))
        }
        let sessions = box.values.compactMap { $0 }.sorted { $0.size > $1.size }
        cache?.save(sessions)
        return AgentSessionReport(sessions: isCancelled() ? [] : sessions, scannedAt: now)
    }
}

/// 解析结果缓存：文件没变就不用重新读几百 MB。
struct AgentSessionCache: Sendable {
    struct Entry: Codable, Sendable {
        let fileSize: Int64
        let modifiedAt: Date
        let stats: AgentSessionStats
    }

    let url: URL

    static var standard: AgentSessionCache {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TidyMac", isDirectory: true)
        return AgentSessionCache(url: base.appendingPathComponent("agent-session-cache.json"))
    }

    func load() -> [String: Entry] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    func save(_ sessions: [AgentSession]) {
        var entries: [String: Entry] = [:]
        for session in sessions {
            entries[session.mainPath] = Entry(fileSize: session.mainFileSize, modifiedAt: session.lastActiveAt, stats: session.stats)
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: url, options: .atomic) }
    }
}

private final class AgentSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AgentSession?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: AgentSession) { lock.withLock { storage[index] = value } }
    var values: [AgentSession?] { lock.withLock { storage } }
}

// MARK: - 移到废纸篓

enum AgentSessionCleanupService {
    enum SkipReason: Equatable, Sendable {
        case active
        /// 扫描后文件变了，或者已经不在原处。
        case changed
        case trashFailed
    }

    struct Result: Sendable {
        var moved: [AgentSessionLogEntry] = []
        var skipped: [(session: AgentSession, reason: SkipReason)] = []
        var freedSize: Int64 { moved.reduce(0) { $0 + $1.size } }
    }

    /// 允许移走的路径：只能是会话文件本身和它的附件（规则 1）。
    static func isAllowedPath(_ path: String, for session: AgentSession) -> Bool {
        guard !path.contains(".."), !path.split(separator: "/").contains("memory") else { return false }
        switch session.agent {
        case .claudeCode:
            let parts = path.split(separator: "/").map(String.init)
            if parts.count == 4, parts[0] == ".claude", parts[1] == "projects" {
                return parts[3] == session.sessionID + ".jsonl" || parts[3] == session.sessionID
            }
            return parts == [".claude", "file-history", session.sessionID]
        case .codex:
            return (path.hasPrefix(".codex/sessions/") || path.hasPrefix(".codex/archived_sessions/"))
                && path.hasSuffix("/" + session.sessionID + ".jsonl")
        }
    }

    /// 移动前逐项核对，然后移到废纸篓。调用方负责保持个人文件夹的访问权。
    static func trash(_ sessions: [AgentSession], home: URL, running: Set<String>, mutator: any FileSystemMutating,
                      now: Date = Date()) -> Result {
        var result = Result()
        for session in sessions {
            let mainURL = home.appendingPathComponent(session.mainPath)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: mainURL.path),
                  let modified = attributes[.modificationDate] as? Date,
                  (attributes[.size] as? NSNumber)?.int64Value == session.mainFileSize,
                  modified == session.lastActiveAt,
                  (try? FileInspection.fileType(at: mainURL)) == .regular,
                  session.allPaths.allSatisfy({ isAllowedPath($0, for: session) })
            else { result.skipped.append((session, .changed)); continue }
            if (session.agent == .claudeCode && running.contains(session.sessionID))
                || now.timeIntervalSince(modified) < AgentSessionScanner.activeWindow {
                result.skipped.append((session, .active)); continue
            }
            var trashed: [String] = []
            var failed = false
            for path in session.allPaths {
                let url = home.appendingPathComponent(path)
                guard DevCacheScanner.isRealDirectoryPath(url.deletingLastPathComponent(), under: home) else { failed = true; break }
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                do { trashed.append(try mutator.moveToTrash(url).path) } catch { failed = true; break }
            }
            if failed && trashed.isEmpty {
                result.skipped.append((session, .trashFailed)); continue
            }
            result.moved.append(AgentSessionLogEntry(
                id: UUID(), at: now, agent: session.agent, sessionID: session.sessionID,
                title: session.displayTitle, project: session.projectName,
                prompts: session.stats.prompts, replies: session.stats.replies, tokens: session.stats.tokens,
                size: session.size, trashPaths: trashed))
        }
        return result
    }
}

/// 移到废纸篓的会话记录，最多留 1000 条。
struct AgentSessionLog: Sendable {
    let url: URL
    static let limit = 1_000

    static var standard: AgentSessionLog {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TidyMac", isDirectory: true)
        return AgentSessionLog(url: base.appendingPathComponent("agent-session-log.json"))
    }

    func load() -> [AgentSessionLogEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([AgentSessionLogEntry].self, from: data)) ?? []
    }

    func append(_ new: [AgentSessionLogEntry]) {
        guard !new.isEmpty else { return }
        let entries = Array((new + load()).prefix(Self.limit))
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: url, options: .atomic) }
    }
}
