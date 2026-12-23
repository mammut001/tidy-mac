import Darwin
import Foundation

/// 一行一行读 JSONL，不把整个文件读进内存（会话文件常常几百 MB）。
/// 超过 `maxLineLength` 的行（多半是工具输出、截图）不解析，交给回调一个 nil。
enum JSONLineReader {
    static func forEachLine(_ url: URL, maxLineLength: Int = 512 * 1024, chunkSize: Int = 4 * 1024 * 1024,
                            shouldStop: () -> Bool = { false }, _ body: (Data?) -> Void) {
        enum ChunkStatus {
            case next
            case eof
            case stopped
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var pending = Data()
        var skipping = false
        loop: while !shouldStop() {
            // 每读完一块并处理完里面的行就回收自动释放对象，避免单个几百 MB 的会话占满内存。
            let status: ChunkStatus = autoreleasepool {
                guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    return .eof
                }
                var start = chunk.startIndex
                while start < chunk.endIndex {
                    guard !shouldStop() else { return .stopped }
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
                return .next
            }
            switch status {
            case .next: continue
            case .eof: break loop
            case .stopped: return
            }
        }
        guard !shouldStop() else { return }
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

    /// ISO 8601 文本，或者毫秒时间戳（数字或数字字符串）。
    static func date(_ value: Any?) -> Date? {
        if let number = value as? NSNumber { return Date(timeIntervalSince1970: number.doubleValue / 1_000) }
        guard let text = value as? String else { return nil }
        if let millis = Double(text), millis > 1e11 { return Date(timeIntervalSince1970: millis / 1_000) }
        return isoFull.date(from: text) ?? iso.date(from: text)
    }

    /// 从一条用户消息的若干文本块里取出真正的提问，跳过系统注入内容。
    /// 按顺序检查每个文本块：
    /// 1. 含 `<user_query>…</user_query>` 时取最后一个非空内容（兼容 `<\/user_query>` 闭合写法）。
    /// 2. 否则去掉开头的 `<system-reminder>…</system-reminder>` 块（兼容 `<\` 和 `<\/` 写法）。
    /// 3. 剩余为空、以 `<` 开头、或以 `# AGENTS.md instructions` 开头则跳过。
    /// 4. 以 `# Files mentioned by the user` 或 `# Files pasted` 开头时取请求标题后的正文；没有标题就保留原文。
    static func userPrompt(from texts: [String]) -> String? {
        for raw in texts {
            if let prompt = extractUserPrompt(from: raw) { return prompt }
        }
        return nil
    }

    private static func extractUserPrompt(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let query = lastUserQuery(in: trimmed) { return query }
        if trimmed.contains("<user_query>")
            && (trimmed.contains("</user_query>") || trimmed.contains("<\\/user_query>")) {
            return nil
        }
        var rest = stripLeadingSystemReminders(from: trimmed)
        guard !rest.isEmpty,
              !rest.hasPrefix("<"),
              !rest.hasPrefix("# AGENTS.md instructions") else {
            return nil
        }
        if rest.hasPrefix("# Files mentioned by the user") || rest.hasPrefix("# Files pasted") {
            rest = extractFilesRequestBody(from: rest)
        }
        return rest.isEmpty ? nil : rest
    }

    private static func lastUserQuery(in text: String) -> String? {
        let openTag = "<user_query>"
        let closeTags = ["</user_query>", "<\\/user_query>"]
        var searchStart = text.startIndex
        var last: String?
        while let open = text.range(of: openTag, range: searchStart..<text.endIndex) {
            let contentStart = open.upperBound
            let closeRange = closeTags.compactMap {
                text.range(of: $0, range: contentStart..<text.endIndex)
            }.min { $0.lowerBound < $1.lowerBound }
            guard let close = closeRange else { break }
            let inner = text[contentStart..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty { last = inner }
            searchStart = close.upperBound
        }
        return last
    }

    private static func stripLeadingSystemReminders(from text: String) -> String {
        let openTags = ["<system-reminder>", "<\\system-reminder>"]
        let closeTags = ["</system-reminder>", "<\\/system-reminder>"]
        var rest = text
        while true {
            guard let open = openTags.first(where: { rest.hasPrefix($0) }) else { break }
            let searchStart = rest.index(rest.startIndex, offsetBy: open.count)
            guard let close = closeTags.compactMap({
                rest.range(of: $0, range: searchStart..<rest.endIndex)
            }).min(by: { $0.lowerBound < $1.lowerBound }) else {
                // 没有闭合标签就停下，交给后续 `<` 前缀规则跳过。
                break
            }
            rest = rest[close.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return rest
    }

    private static func extractFilesRequestBody(from text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        if let index = lines.lastIndex(where: {
            let lower = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower.hasPrefix("## my request") || lower.hasPrefix("## user request")
        }) {
            let body = lines.dropFirst(index + 1).joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { return body }
            let heading = lines[index]
            if let colon = heading.firstIndex(of: ":") {
                let inline = heading[heading.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !inline.isEmpty { return inline }
            }
        }
        return text
    }

    static func object(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    // MARK: Claude Code 一类（Claude Code、Qoder、WorkBuddy、CodeBuddy）

    static func claudeCode(_ url: URL, isCancelled: () -> Bool = { false }) -> AgentSessionStats {
        var stats = AgentSessionStats()
        var agentName: String?
        var usageByMessage: [String: (total: Int64, output: Int64)] = [:]
        var repliedMessages: Set<String> = []
        JSONLineReader.forEachLine(url, shouldStop: isCancelled) { line in
            guard let line, let entry = object(line) else { return }
            if stats.workingDirectory == nil, let cwd = entry["cwd"] as? String { stats.workingDirectory = cwd }
            if stats.startedAt == nil, let date = date(entry["timestamp"]) { stats.startedAt = date }
            switch entry["type"] as? String {
            case "custom-title":
                if let title = entry["customTitle"] as? String, !title.isEmpty { stats.title = title }
            case "ai-title":
                if stats.title == nil, let title = entry["aiTitle"] as? String, !title.isEmpty { agentName = title }
            case "message":
                // WorkBuddy、CodeBuddy：Responses 风格，一行一条消息。
                let texts = (entry["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                switch entry["role"] as? String {
                case "user":
                    if let text = userPrompt(from: texts) { stats.addPrompt(text) }
                case "assistant":
                    if !texts.isEmpty { repliedMessages.insert(entry["id"] as? String ?? UUID().uuidString) }
                default: break
                }
                if let provider = entry["providerData"] as? [String: Any], let usage = provider["usage"] as? [String: Any] {
                    func int(_ keys: String...) -> Int64 { keys.lazy.compactMap { (usage[$0] as? NSNumber)?.int64Value }.first ?? 0 }
                    let output = int("output_tokens", "completion_tokens", "outputTokens")
                    let total = int("input_tokens", "prompt_tokens", "inputTokens") + output
                    usageByMessage[entry["id"] as? String ?? UUID().uuidString] = (total, output)
                }
            case "agent-name":
                if let name = entry["agentName"] as? String, !name.isEmpty { agentName = name }
            case "summary":
                if stats.title == nil, let summary = entry["summary"] as? String, !summary.isEmpty { agentName = agentName ?? summary }
            case "user":
                guard entry["isSidechain"] as? Bool != true, entry["isMeta"] as? Bool != true,
                      let message = entry["message"] as? [String: Any] else { return }
                if let text = message["content"] as? String {
                    if let prompt = userPrompt(from: [text]) { stats.addPrompt(prompt) }
                } else if let blocks = message["content"] as? [[String: Any]],
                          !blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
                    let texts = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
                    if let prompt = userPrompt(from: texts) { stats.addPrompt(prompt) }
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

    // MARK: Grok

    static let grokUsageFileName = "usage.json"
    static let grokHistoryFileName = "chat_history.jsonl"

    private static func jsonObject(at url: URL) -> [String: Any]? {
        guard (try? FileInspection.fileType(at: url)) == .regular,
              let data = try? Data(contentsOf: url) else { return nil }
        return object(data)
    }

    /// Grok 的会话文件夹：「summary.json」有标题和工作目录，「usage.json」有用量，
    /// 提问和回复逐行记在「chat_history.jsonl」里（读不到就标记 countsKnown = false，不估算）。
    static func grok(_ folder: URL, isCancelled: () -> Bool = { false }) -> AgentSessionStats {
        var stats = AgentSessionStats()
        if let summary = jsonObject(at: folder.appendingPathComponent("summary.json")) {
            let info = summary["info"] as? [String: Any] ?? [:]
            stats.title = (summary["generated_title"] as? String) ?? (summary["session_summary"] as? String)
            stats.workingDirectory = (info["cwd"] as? String) ?? (summary["git_root_dir"] as? String)
            stats.startedAt = date(summary["created_at"])
        }
        if let usage = jsonObject(at: folder.appendingPathComponent(grokUsageFileName)),
           let session = usage["session"] as? [String: Any] {
            stats.tokens = (session["totalTokens"] as? NSNumber)?.int64Value ?? 0
            stats.outputTokens = (session["outputTokens"] as? NSNumber)?.int64Value ?? 0
        }
        let history = folder.appendingPathComponent(grokHistoryFileName)
        guard (try? FileInspection.fileType(at: history)) == .regular,
              let handle = try? FileHandle(forReadingFrom: history) else {
            stats.countsKnown = false
            return stats
        }
        try? handle.close()
        // 读到末尾才能拿到准确的提问和回复数；兼容新的 `type` 字段和旧的 `role` 字段。
        JSONLineReader.forEachLine(history, shouldStop: isCancelled) { line in
            guard let line, let entry = object(line) else { return }
            let kind = (entry["type"] as? String) ?? (entry["role"] as? String)
            switch kind {
            case "user":
                if let reason = entry["synthetic_reason"] {
                    if let text = reason as? String {
                        if !text.isEmpty { return }
                    } else if !(reason is NSNull) {
                        return
                    }
                }
                let texts: [String]
                if let text = entry["content"] as? String {
                    texts = [text]
                } else if let blocks = entry["content"] as? [[String: Any]] {
                    texts = blocks.compactMap { $0["text"] as? String }
                } else {
                    texts = []
                }
                if let prompt = userPrompt(from: texts) {
                    stats.addPrompt(prompt)
                }
            case "assistant":
                let hasText: Bool
                if let text = entry["content"] as? String {
                    hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } else if let blocks = entry["content"] as? [[String: Any]] {
                    hasText = blocks.contains {
                        guard let text = $0["text"] as? String else { return false }
                        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                } else {
                    hasText = false
                }
                if hasText { stats.replies += 1 }
            default:
                break
            }
        }
        return stats
    }

    // MARK: Cursor

    static let cursorMetaFileName = "meta.json"
    static let cursorDatabaseFileName = "store.db"
    private static let cursorMetaMaxBytes: Int64 = 1_048_576

    /// Cursor 命令行助手的会话文件夹：只读「meta.json」（工作目录、开始时间）。
    /// 「store.db」是 SQLite 数据库，从不打开，所以读不出提问和用量（countsKnown = false）。
    static func cursor(_ folder: URL) -> AgentSessionStats {
        var stats = AgentSessionStats()
        stats.countsKnown = false
        let meta = folder.appendingPathComponent(cursorMetaFileName)
        guard (try? FileInspection.fileType(at: meta)) == .regular,
              let size = (try? meta.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              Int64(size) <= cursorMetaMaxBytes,
              let object = jsonObject(at: meta) else { return stats }
        stats.workingDirectory = object["cwd"] as? String
        if let created = object["createdAtMs"] as? NSNumber { stats.startedAt = date(created) }
        return stats
    }

    // MARK: Antigravity

    /// Antigravity 的会话存在数据库里，只读标题（「annotations/<ID>.pbtxt」里的 title:"…"）。
    static func antigravity(annotation: URL?) -> AgentSessionStats {
        var stats = AgentSessionStats()
        stats.countsKnown = false
        if let annotation, (try? FileInspection.fileType(at: annotation)) == .regular,
           let text = try? String(contentsOf: annotation, encoding: .utf8),
           let range = text.range(of: #"title:"((?:[^"\\]|\\.)*)""#, options: .regularExpression) {
            let raw = String(text[range]).dropFirst("title:\"".count).dropLast()
            stats.title = raw.replacingOccurrences(of: "\\\"", with: "\"")
        }
        return stats
    }

    // MARK: Codex

    /// 压缩存档的 Codex 会话（规则 6）：系统没有 zstd 解压，读不出内容；开始时间从文件名里读
    /// （「rollout-2026-06-30T02-56-16-<ID>.jsonl.zst」，本地时间）。
    static func codexCompressed(fileName: String) -> AgentSessionStats {
        var stats = AgentSessionStats()
        stats.countsKnown = false
        let stamp = fileName.dropFirst("rollout-".count).prefix(19)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        stats.startedAt = formatter.date(from: String(stamp))
        return stats
    }

    /// 只读 Codex 明文 rollout 的第一行，取出它继续自哪个会话／分段（`payload.history_base.thread_id`）。
    /// `.jsonl.zst` 压缩存档读不了，返回 nil。
    static func codexHistoryBaseID(at url: URL) -> String? {
        guard (try? FileInspection.fileType(at: url)) == .regular else { return nil }
        var result: String?
        var seen = false
        JSONLineReader.forEachLine(url, maxLineLength: 4 * 1024 * 1024, chunkSize: 64 * 1024, shouldStop: { seen }) { line in
            seen = true
            guard let line,
                  let entry = object(line),
                  entry["type"] as? String == "session_meta",
                  let payload = entry["payload"] as? [String: Any],
                  let base = payload["history_base"] as? [String: Any],
                  let threadID = base["thread_id"] as? String,
                  !threadID.isEmpty else { return }
            result = threadID
        }
        return result
    }

    static func codex(_ url: URL, isCancelled: () -> Bool = { false }) -> AgentSessionStats {
        var stats = AgentSessionStats()
        JSONLineReader.forEachLine(url, shouldStop: isCancelled) { line in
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
                    if let text = userPrompt(from: texts) { stats.addPrompt(text) }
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

    static func parse(item: AgentSessionScanner.Found, home: URL, annotationURL: URL?,
                      isCancelled: () -> Bool = { false }) -> AgentSessionStats {
        let versionURL = home.appendingPathComponent(item.version)
        switch item.agent {
        case .codex where item.main.hasSuffix(".zst"):
            return codexCompressed(fileName: versionURL.lastPathComponent)
        case .codex:
            return codex(versionURL, isCancelled: isCancelled)
        case .grok:
            return grok(home.appendingPathComponent(item.main, isDirectory: true), isCancelled: isCancelled)
        case .cursor:
            return cursor(home.appendingPathComponent(item.main, isDirectory: true))
        case .antigravity:
            return antigravity(annotation: annotationURL)
        default:
            return claudeCode(versionURL, isCancelled: isCancelled)
        }
    }
}

/// 找出各个 AI 助手的会话并读出统计。只读。
struct AgentSessionScanner: Sendable {
    /// 一小时内还在写的会话当作正在进行（规则 2）。
    static let activeWindow: TimeInterval = 3_600

    var agents: [AgentKind] = AgentKind.allCases

    var sizer: @Sendable (URL, @Sendable () -> Bool) -> Int64 = Self.allocatedSize

    var parser: @Sendable (Found, URL, URL?, @Sendable () -> Bool) -> AgentSessionStats = { item, home, annotationURL, isCancelled in
        AgentSessionParser.parse(item: item, home: home, annotationURL: annotationURL, isCancelled: isCancelled)
    }

    /// 每新解析完这么多条会话就合并保存一次缓存，避免中途退出或取消时白读。
    var checkpointInterval: Int = 50
    /// 附件文件夹里找最新改动最多看这么多项；看不完就当作没查完（不随会话移走，也不挡住会话本身）。测试里调小。
    var deepLimit: Int = TempScanner.deepScanLimit
    /// Grok 自己登记的运行中会话（`.grok/active_sessions.json`）；读不出来返回 `nil`（当作全部活跃）。测试里可以换掉。
    var runningGrok: @Sendable (URL) -> Set<String>? = { AgentSessionScanner.runningGrokSessions(home: $0) }

    static func allocatedSize(_ url: URL, isCancelled: @Sendable () -> Bool = { false }) -> Int64 {
        guard !isCancelled() else { return 0 }
        return (try? FileInspection.fileType(at: url)) == .directory
            ? DevCacheScanner.allocatedSize(url, isCancelled: isCancelled)
            : Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }

    struct Found: Sendable {
        let agent: AgentKind
        let sessionID: String
        let main: String
        let extras: [String]
        /// 核对用的文件。
        let version: String
        /// Antigravity：标题所在的文件。
        var annotation: String? = nil
        /// 含 git 工作树或仓库而未纳入清理的附件目录。
        var excludedWorktreePaths: [String]? = nil
        /// 搜索超限、未能确认是否含 git 工作树而未纳入清理的附件目录。
        var uncheckedExtraPaths: [String]? = nil
    }

    func find(_ agent: AgentKind, home: URL, isCancelled: @Sendable () -> Bool = { false }) -> [Found] {
        switch agent.layout {
        case let .projectFiles(roots): roots.flatMap { findProjectFiles(agent, root: $0, home: home) }
        case .codexRollouts: findCodex(home: home)
        case .grokFolders: findGrok(home: home)
        case let .antigravityDatabases(roots): roots.flatMap { findAntigravity(root: $0, home: home, isCancelled: isCancelled) }
        case .cursorChats: findCursor(home: home)
        }
    }

    private func isDirectory(_ home: URL, _ path: String) -> Bool {
        (try? FileInspection.fileType(at: home.appendingPathComponent(path))) == .directory
    }

    /// 「<根>/projects/<项目>/<会话 ID>.jsonl」加上同名附件文件夹；Claude Code 还有文件历史。
    func findProjectFiles(_ agent: AgentKind, root: String, home: URL) -> [Found] {
        let projects = home.appendingPathComponent(root + "/projects", isDirectory: true)
        guard DevCacheScanner.isRealDirectoryPath(projects, under: home) else { return [] }
        var found: [Found] = []
        for project in SpaceAnalyzer.children(of: projects) where project != "memory" {
            let folder = projects.appendingPathComponent(project, isDirectory: true)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names.sorted() where name.hasSuffix(".jsonl") {
                let id = String(name.dropLast(".jsonl".count))
                guard Self.isSessionID(id),
                      (try? FileInspection.fileType(at: folder.appendingPathComponent(name))) == .regular else { continue }
                let main = "\(root)/projects/\(project)/\(name)"
                var extras: [String] = []
                let sibling = "\(root)/projects/\(project)/\(id)"
                if isDirectory(home, sibling) { extras.append(sibling) }
                let history = "\(root)/file-history/\(id)"
                if isDirectory(home, history) { extras.append(history) }
                found.append(Found(agent: agent, sessionID: id, main: main, extras: extras, version: main))
            }
        }
        return found
    }

    /// Codex 会话文件的两种后缀：明文，和压缩存档（规则 6）。
    static let codexSuffixes = [".jsonl", ".jsonl.zst"]

    /// 「rollout-….jsonl」「rollout-….jsonl.zst」→ 会话 ID（去掉后缀）。别的名字返回 nil。
    static func codexSessionID(fileName name: String) -> String? {
        guard name.hasPrefix("rollout-"),
              let suffix = codexSuffixes.first(where: { name.hasSuffix($0) && name.count > $0.count + "rollout-".count })
        else { return nil }
        return String(name.dropLast(suffix.count))
    }

    /// 固定位数的 ASCII 数字（用于校验 visualizations/<yyyy>/<mm>/<dd>/）。
    static func isDigits(_ text: String, count: Int) -> Bool {
        text.count == count && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Codex 会话 ID 是 `rollout-<日期>-<UUID>`，取出末尾 36 位线程 UUID。
    static func codexThreadUUID(from sessionID: String) -> String? {
        guard sessionID.count >= 36 else { return nil }
        let tail = String(sessionID.suffix(36))
        guard isSessionID(tail) else { return nil }
        if sessionID.count > 36 {
            let separator = sessionID.index(sessionID.endIndex, offsetBy: -37)
            guard sessionID[separator] == "-" else { return nil }
        }
        return tail
    }

    /// 取出 Codex rollout 会话 ID 末尾的 36 位 UUID，前面可以是 `-` 或 `_`（分段文件名用 `_<分段 UUID>`）。
    static func codexRolloutUUID(from sessionID: String) -> String? {
        guard sessionID.count >= 36 else { return nil }
        let tail = String(sessionID.suffix(36))
        guard isSessionID(tail) else { return nil }
        if sessionID.count > 36 {
            let separator = sessionID.index(sessionID.endIndex, offsetBy: -37)
            guard sessionID[separator] == "-" || sessionID[separator] == "_" else { return nil }
        }
        return tail
    }

    /// 扫描 `.codex/sessions` 和 `.codex/archived_sessions` 下所有明文 `.jsonl` rollout，
    /// 返回 `相对路径 -> history_base.thread_id（小写）`。
    /// 只读第一行；不跟随符号链接；`.jsonl.zst` 读不了，不在此列。
    static func codexHistoryBases(home: URL) -> [String: String] {
        var cache: [String: String] = [:]
        return codexHistoryBases(home: home, cache: &cache)
    }

    /// 带一批内缓存的版本：按相对路径缓存已读过的结果（`""` 表示已读过且没有 `history_base`），
    /// 每次调用只重新列文件名，新出现的才打开读，已经消失的从结果和缓存里去掉。
    static func codexHistoryBases(
        home: URL,
        cache: inout [String: String],
        readBaseID: (URL) -> String? = { AgentSessionParser.codexHistoryBaseID(at: $0) }
    ) -> [String: String] {
        var result: [String: String] = [:]
        var nextCache: [String: String] = [:]
        let root = home.standardizedFileURL.path + "/"
        for folder in [".codex/sessions", ".codex/archived_sessions"] {
            let base = home.appendingPathComponent(folder, isDirectory: true)
            guard DevCacheScanner.isRealDirectoryPath(base, under: home),
                  let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"),
                      codexSessionID(fileName: name) != nil,
                      DevCacheScanner.isRealDirectoryPath(url.deletingLastPathComponent(), under: home),
                      (try? FileInspection.fileType(at: url)) == .regular else { continue }
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(root) else { continue }
                let relative = String(path.dropFirst(root.count))
                let cached: String
                if let existing = cache[relative] {
                    cached = existing
                } else {
                    cached = readBaseID(url)?.lowercased() ?? ""
                    cache[relative] = cached
                }
                nextCache[relative] = cached
                if !cached.isEmpty {
                    result[relative] = cached
                }
            }
        }
        cache = nextCache
        return result
    }

    /// 把明文 Codex rollout 的 `history_base` 引用关系沿链传播：
    /// 所有被直接或间接引用的父会话都标记为不能单独删，并继承子会话最新的活动时间与活跃状态。
    /// （`.jsonl.zst` 子会话读不了，不在保护范围内。）
    static func propagateCodexDependents(in sessions: inout [AgentSession], basesByPath: [String: String]) {
        var indicesByUUID: [String: [Int]] = [:]
        for (index, session) in sessions.enumerated() where session.agent == .codex {
            if let uuid = codexRolloutUUID(from: session.sessionID)?.lowercased() {
                indicesByUUID[uuid, default: []].append(index)
            }
        }
        guard !indicesByUUID.isEmpty else { return }
        let snapshots = sessions.map { (lastActiveAt: $0.lastActiveAt, isActive: $0.isActive) }
        for startIndex in sessions.indices where sessions[startIndex].agent == .codex {
            let source = snapshots[startIndex]
            var visited: Set<Int> = [startIndex]
            var queue: [Int] = [startIndex]
            var cursor = 0
            while cursor < queue.count {
                let current = queue[cursor]
                cursor += 1
                guard let baseUUID = basesByPath[sessions[current].mainPath],
                      let baseIndices = indicesByUUID[baseUUID] else { continue }
                for baseIndex in baseIndices where visited.insert(baseIndex).inserted {
                    sessions[baseIndex].hasDependentSession = true
                    if source.lastActiveAt > sessions[baseIndex].lastActiveAt {
                        sessions[baseIndex].lastActiveAt = source.lastActiveAt
                    }
                    if source.isActive {
                        sessions[baseIndex].isActive = true
                    }
                    queue.append(baseIndex)
                }
            }
        }
    }

    /// 一次性列出 Codex 按线程 UUID 存放的真实附件目录：
    /// `visualizations/<yyyy>/<mm>/<dd>/<uuid>`、`generated_images/<uuid>`、`attachments/<uuid>`。
    private func codexArtifactPaths(home: URL) -> [String: [String]] {
        var map: [String: [String]] = [:]
        let visualizations = home.appendingPathComponent(".codex/visualizations", isDirectory: true)
        if DevCacheScanner.isRealDirectoryPath(visualizations, under: home) {
            for year in SpaceAnalyzer.children(of: visualizations) where Self.isDigits(year, count: 4) {
                let yearURL = visualizations.appendingPathComponent(year, isDirectory: true)
                guard DevCacheScanner.isRealDirectoryPath(yearURL, under: home) else { continue }
                for month in SpaceAnalyzer.children(of: yearURL) where Self.isDigits(month, count: 2) {
                    let monthURL = yearURL.appendingPathComponent(month, isDirectory: true)
                    guard DevCacheScanner.isRealDirectoryPath(monthURL, under: home) else { continue }
                    for day in SpaceAnalyzer.children(of: monthURL) where Self.isDigits(day, count: 2) {
                        let dayURL = monthURL.appendingPathComponent(day, isDirectory: true)
                        guard DevCacheScanner.isRealDirectoryPath(dayURL, under: home) else { continue }
                        for uuid in SpaceAnalyzer.children(of: dayURL) where Self.isSessionID(uuid) {
                            let target = dayURL.appendingPathComponent(uuid, isDirectory: true)
                            guard DevCacheScanner.isRealDirectoryPath(target, under: home) else { continue }
                            map[uuid, default: []].append(".codex/visualizations/\(year)/\(month)/\(day)/\(uuid)")
                        }
                    }
                }
            }
        }
        for folder in ["generated_images", "attachments"] {
            let base = home.appendingPathComponent(".codex/" + folder, isDirectory: true)
            guard DevCacheScanner.isRealDirectoryPath(base, under: home) else { continue }
            for uuid in SpaceAnalyzer.children(of: base) where Self.isSessionID(uuid) {
                let target = base.appendingPathComponent(uuid, isDirectory: true)
                guard DevCacheScanner.isRealDirectoryPath(target, under: home) else { continue }
                map[uuid, default: []].append(".codex/\(folder)/\(uuid)")
            }
        }
        return map
    }

    /// Codex：「.codex/sessions」和「.codex/archived_sessions」里的「rollout-*.jsonl」和「rollout-*.jsonl.zst」。
    func findCodex(home: URL) -> [Found] {
        var found: [Found] = []
        for folder in [".codex/sessions", ".codex/archived_sessions"] {
            let base = home.appendingPathComponent(folder, isDirectory: true)
            guard DevCacheScanner.isRealDirectoryPath(base, under: home),
                  let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                guard let id = Self.codexSessionID(fileName: name),
                      (try? FileInspection.fileType(at: url)) == .regular else { continue }
                let root = home.standardizedFileURL.path + "/"
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(root) else { continue }
                let relative = String(path.dropFirst(root.count))
                found.append(Found(agent: .codex, sessionID: id, main: relative, extras: [], version: relative))
            }
        }
        // 规则 6：同一个会话两种都有时只列明文的（ID 不能重复）。
        let plain = Set(found.filter { !$0.main.hasSuffix(".zst") }.map(\.sessionID))
        let unique = found.filter { !$0.main.hasSuffix(".zst") || !plain.contains($0.sessionID) }
        guard !unique.isEmpty else { return [] }
        let artifacts = codexArtifactPaths(home: home)
        return unique.map { item in
            guard let uuid = Self.codexThreadUUID(from: item.sessionID),
                  let extras = artifacts[uuid], !extras.isEmpty else { return item }
            return Found(agent: item.agent, sessionID: item.sessionID, main: item.main, extras: extras, version: item.version)
        }
    }

    /// Grok：「.grok/sessions/<目录>/<会话 ID>/」，有 summary.json 的才算。
    func findGrok(home: URL) -> [Found] {
        let base = home.appendingPathComponent(".grok/sessions", isDirectory: true)
        guard DevCacheScanner.isRealDirectoryPath(base, under: home) else { return [] }
        var found: [Found] = []
        for group in SpaceAnalyzer.children(of: base) {
            for id in SpaceAnalyzer.children(of: base.appendingPathComponent(group, isDirectory: true)) {
                let folder = ".grok/sessions/\(group)/\(id)"
                let summary = folder + "/summary.json"
                guard (try? FileInspection.fileType(at: home.appendingPathComponent(summary))) == .regular else { continue }
                found.append(Found(agent: .grok, sessionID: id, main: folder, extras: [], version: summary))
            }
        }
        return found
    }

    /// Cursor 命令行助手：「.cursor/chats/<哈希>/<会话 ID>/」，每一层都必须是真正的文件夹（不是符号链接），
    /// 会话 ID 格式正确，且「meta.json」「store.db」都是普通文件才算（只有 meta.json 的不列）。整个文件夹一起移走。
    func findCursor(home: URL) -> [Found] {
        let base = home.appendingPathComponent(".cursor/chats", isDirectory: true)
        guard DevCacheScanner.isRealDirectoryPath(base, under: home) else { return [] }
        var found: [Found] = []
        for group in SpaceAnalyzer.children(of: base) {
            let groupURL = base.appendingPathComponent(group, isDirectory: true)
            guard DevCacheScanner.isRealDirectoryPath(groupURL, under: home) else { continue }
            for id in SpaceAnalyzer.children(of: groupURL) where Self.isSessionID(id) {
                let folderURL = groupURL.appendingPathComponent(id, isDirectory: true)
                guard DevCacheScanner.isRealDirectoryPath(folderURL, under: home) else { continue }
                let folder = ".cursor/chats/\(group)/\(id)"
                let database = folder + "/" + AgentSessionParser.cursorDatabaseFileName
                let meta = folder + "/" + AgentSessionParser.cursorMetaFileName
                guard (try? FileInspection.fileType(at: home.appendingPathComponent(meta))) == .regular,
                      (try? FileInspection.fileType(at: home.appendingPathComponent(database))) == .regular
                else { continue }
                found.append(Found(agent: .cursor, sessionID: id, main: folder, extras: [], version: database))
            }
        }
        return found
    }

    /// Antigravity 的会话文件夹比临时文件嵌得深，往下多找几层。
    static func searchBrain(_ url: URL, isCancelled: @Sendable () -> Bool = { false }) -> TempScanner.WorktreeSearch {
        TempScanner.searchGitWorktree(url, depth: 12, isCancelled: isCancelled)
    }

    /// Antigravity：「<根>/conversations/<会话 ID>.db」和它的 -wal、-shm，以及不含 git 工作树/仓库的「<根>/brain/<会话 ID>」。
    /// 共享的「knowledge」「memory」等目录一律不碰。
    func findAntigravity(root: String, home: URL, isCancelled: @Sendable () -> Bool = { false }) -> [Found] {
        let base = home.appendingPathComponent(root + "/conversations", isDirectory: true)
        guard DevCacheScanner.isRealDirectoryPath(base, under: home) else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        var found: [Found] = []
        for name in names.sorted() where name.hasSuffix(".db") {
            guard !isCancelled() else { return [] }
            let id = String(name.dropLast(".db".count))
            let main = "\(root)/conversations/\(name)"
            guard Self.isSessionID(id),
                  (try? FileInspection.fileType(at: home.appendingPathComponent(main))) == .regular else { continue }
            var extras = ["-wal", "-shm"].map { main + $0 }
                .filter { (try? FileInspection.fileType(at: home.appendingPathComponent($0))) == .regular }
            var excludedWorktreePaths: [String]? = nil
            var uncheckedExtraPaths: [String]? = nil
            let brain = "\(root)/brain/\(id)"
            let brainURL = home.appendingPathComponent(brain, isDirectory: true)
            if DevCacheScanner.isRealDirectoryPath(brainURL, under: home) {
                switch Self.searchBrain(brainURL, isCancelled: isCancelled) {
                case .none:
                    extras.append(brain)
                case .found, .repository:
                    excludedWorktreePaths = [brain]
                case .unknown, .deeper:
                    uncheckedExtraPaths = [brain]
                }
            }
            found.append(Found(agent: .antigravity, sessionID: id, main: main, extras: extras, version: main,
                               annotation: "\(root)/annotations/\(id).pbtxt",
                               excludedWorktreePaths: excludedWorktreePaths,
                               uncheckedExtraPaths: uncheckedExtraPaths))
        }
        return found
    }

    /// 「8 位-4-4-4-12 位」的会话 ID。
    static func isSessionID(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [8, 4, 4, 4, 12] && text.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    // MARK: 正在进行的会话

    /// 损坏的会话登记文件在这么近的时间内改过，就当作可能正在写（不知道谁在运行）。更旧的忽略。
    static let corruptSessionWindow: TimeInterval = 86_400

    /// Claude Code 登记为运行中的会话（`.claude/sessions/<进程号>.json`，进程还在）。
    /// 文件夹不存在返回空集合；存在但读不了，或有最近一天内改过的 JSON 解析失败，返回 `nil`（不知道，所有 Claude 会话都当作活跃）。
    static func runningClaudeSessions(home: URL, now: Date = Date()) -> Set<String>? {
        let folder = home.appendingPathComponent(".claude/sessions", isDirectory: true)
        let type: FileType
        do {
            type = try FileInspection.fileType(at: folder)
        } catch let error as POSIXError where error.code == .ENOENT || error.code == .ENOTDIR {
            return []
        } catch {
            return nil
        }
        guard type == .directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        var ids: Set<String> = []
        for name in names where name.hasSuffix(".json") {
            let file = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: file),
                  let entry = AgentSessionParser.object(data),
                  let id = entry["sessionId"] as? String else {
                // 解析失败或缺少 sessionId：最近一天内改过（或读不到修改时间）当作不知道，更旧的忽略。
                guard let modified = try? FileInspection.version(at: file).modifiedAt else { return nil }
                if now.timeIntervalSince(modified) < corruptSessionWindow { return nil }
                continue
            }
            if let pid = (entry["pid"] as? NSNumber)?.int32Value, pid > 0 {
                // 进程不在了：登记是残留的。没权限查看（EPERM）说明进程还在。
                guard kill(pid, 0) == 0 || errno == EPERM else { continue }
            }
            ids.insert(id)
        }
        return ids
    }

    /// Grok 登记为运行中的会话（`.grok/active_sessions.json`：顶层数组，每项有 `session_id`、`pid`、`pid_start`）。
    /// 文件不存在返回空集合；存在但读不了、解析不了，返回 `nil`（不知道，所有 Grok 会话都当作活跃）。
    ///
    /// 只看进程还在不在：进程号被复用只会多保护一个会话，不会误删。`pid_start` 不参与判断。
    static func runningGrokSessions(home: URL) -> Set<String>? {
        let file = home.appendingPathComponent(".grok/active_sessions.json")
        let type: FileType
        do {
            type = try FileInspection.fileType(at: file)
        } catch let error as POSIXError where error.code == .ENOENT || error.code == .ENOTDIR {
            return []
        } catch {
            return nil
        }
        guard type == .regular,
              let data = try? Data(contentsOf: file),
              let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        var ids: Set<String> = []
        for entry in entries {
            guard let id = entry["session_id"] as? String, !id.isEmpty else { continue }
            if let pid = (entry["pid"] as? NSNumber)?.int32Value, pid > 0 {
                // 进程不在了：登记是残留的。没权限查看（EPERM）说明进程还在。
                guard kill(pid, 0) == 0 || errno == EPERM else { continue }
            }
            ids.insert(id)
        }
        return ids
    }

    /// 只核对实际目录下的普通文件或文件夹，避免跟随中途出现的符号链接。
    static func version(of path: String, under home: URL) -> FileVersion? {
        guard let url = try? PathSafety.resolve(relative: path, under: home),
              DevCacheScanner.isRealDirectoryPath(url.deletingLastPathComponent(), under: home),
              let type = try? FileInspection.fileType(at: url),
              type == .regular || type == .directory
        else { return nil }
        return try? FileInspection.version(at: url)
    }

    /// 展开 `AgentDatabase.known` 里的路径：支持文件名里的单个「*」（例如 `.codex/thread_history_*.sqlite`），
    /// 只匹配真实目录下的普通文件，不跟随符号链接。
    private func matchingDatabases(entry: (name: String, path: String), home: URL,
                                   isCancelled: @Sendable () -> Bool) -> [AgentDatabase] {
        guard entry.path.contains("*") else {
            guard let url = try? PathSafety.resolve(relative: entry.path, under: home),
                  DevCacheScanner.isRealDirectoryPath(url.deletingLastPathComponent(), under: home),
                  (try? FileInspection.fileType(at: url)) == .regular else { return [] }
            return [AgentDatabase(name: entry.name, homeRelativePath: entry.path,
                                  size: databaseSize(url, isCancelled: isCancelled))]
        }
        let parentRelative = (entry.path as NSString).deletingLastPathComponent
        let pattern = (entry.path as NSString).lastPathComponent
        let parts = pattern.split(separator: "*", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let parent = try? PathSafety.resolve(relative: parentRelative, under: home),
              DevCacheScanner.isRealDirectoryPath(parent, under: home) else { return [] }
        let prefix = String(parts[0])
        let suffix = String(parts[1])
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        return names.sorted().compactMap { name in
            guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count >= prefix.count + suffix.count else { return nil }
            let url = parent.appendingPathComponent(name)
            guard (try? FileInspection.fileType(at: url)) == .regular else { return nil }
            let relative = parentRelative.isEmpty ? name : "\(parentRelative)/\(name)"
            return AgentDatabase(name: entry.name, homeRelativePath: relative,
                                 size: databaseSize(url, isCancelled: isCancelled))
        }
    }

    private func databaseSize(_ url: URL, isCancelled: @Sendable () -> Bool) -> Int64 {
        ["", "-wal", "-shm"].reduce(Int64(0)) { total, suffix in
            let sidecar = URL(fileURLWithPath: url.path + suffix)
            guard (try? FileInspection.fileType(at: sidecar)) == .regular else { return total }
            return total + sizer(sidecar, isCancelled)
        }
    }

    // MARK: 扫描

    func scan(home: URL, now: Date, running: Set<String>?, cache: AgentSessionCache? = nil,
              isCancelled: @escaping @Sendable () -> Bool = { false },
              onProgress: (@Sendable (AgentSessionScanProgress) -> Void)? = nil) -> AgentSessionReport {
        let found = agents.flatMap { isCancelled() ? [] : find($0, home: home, isCancelled: isCancelled) }
        guard !isCancelled() else { return .empty }
        let attachmentReferences = found.flatMap(\.extras).reduce(into: [String: Int]()) { counts, path in
            counts[path, default: 0] += 1
        }
        let sharedPaths = Set(attachmentReferences.lazy.filter { $0.value > 1 }.map(\.key))
        let total = found.count
        let box = AgentSessionBox(count: total)
        let progressStep = max(1, total / 100)
        if total > 0 { onProgress?(AgentSessionScanProgress(checked: 0, total: total)) }
        let sizer = sizer
        let parser = parser
        let checkpointInterval = checkpointInterval
        let deepLimit = deepLimit
        let cached = cache?.load() ?? [:]
        // Grok 自己登记的运行中会话：整次扫描只读一次（读不出来当作全部活跃，只影响 Grok）。
        let grokRunning = runningGrok(home)
        BoundedParallel.forEach(count: total, maxConcurrent: DiskWalk.maxParallel, isCancelled: isCancelled) { index in
            guard !isCancelled() else { return }
            defer {
                if let onProgress, !isCancelled() {
                    let checked = box.finishOne()
                    if checked == total || checked.isMultiple(of: progressStep) {
                        onProgress(AgentSessionScanProgress(checked: checked, total: total))
                    }
                }
            }
            let item = found[index]
            // 会话 ID 相同的副本可能共用文件历史或附件。只有一个会话引用时才把它加入可移动项。
            let extras = item.extras.filter { !sharedPaths.contains($0) }
            let shared = item.extras.filter { sharedPaths.contains($0) }
            let versionURL = home.appendingPathComponent(item.version)
            var versions: [String: FileVersion] = [:]
            for path in Set([item.main, item.version] + extras) {
                guard let version = Self.version(of: path, under: home) else { return }
                versions[path] = version
            }
            guard let mainVersion = versions[item.version],
                  (try? FileInspection.fileType(at: versionURL)) == .regular else { return }
            var statisticsVersions = [item.version: mainVersion]
            if item.agent == .grok {
                for name in [AgentSessionParser.grokUsageFileName, AgentSessionParser.grokHistoryFileName] {
                    let path = item.main + "/" + name
                    let version = Self.version(of: path, under: home)
                    statisticsVersions[path] = version
                    versions[path] = version
                }
            }
            if item.agent == .cursor {
                // 「meta.json」必须在；-wal/-shm 有就一起核对，并算进最近活动。
                let metaPath = item.main + "/" + AgentSessionParser.cursorMetaFileName
                guard let metaVersion = Self.version(of: metaPath, under: home),
                      (try? FileInspection.fileType(at: home.appendingPathComponent(metaPath))) == .regular
                else { return }
                statisticsVersions[metaPath] = metaVersion
                versions[metaPath] = metaVersion
                for suffix in ["-wal", "-shm"] {
                    let path = item.version + suffix
                    guard (try? FileInspection.fileType(at: home.appendingPathComponent(path))) == .regular else { continue }
                    versions[path] = Self.version(of: path, under: home)
                }
            }
            let annotationURL = item.annotation.flatMap { path -> URL? in
                guard let version = Self.version(of: path, under: home) else { return nil }
                statisticsVersions[path] = version
                return home.appendingPathComponent(path)
            }
            let activityPaths: [String] = switch item.agent {
            case .antigravity, .codex: [item.main] + extras
            case .grok, .cursor: Array(versions.keys)
            default: [item.main]
            }
            var lastActive = activityPaths.compactMap { versions[$0]?.modifiedAt }.max() ?? mainVersion.modifiedAt
            let stats: AgentSessionStats
            let isCacheHit: Bool
            if let hit = cached[item.main],
               hit.parserVersion == AgentSessionCache.Entry.currentParserVersion,
               hit.versions == statisticsVersions {
                stats = hit.stats
                isCacheHit = true
            } else {
                stats = parser(item, home, annotationURL, isCancelled)
                isCacheHit = false
            }
            guard !isCancelled() else { return }
            // 即使命中缓存，也要读明文 Codex rollout 的第一行，保护被它接着继续的父会话。
            if item.agent == .codex, !item.main.hasSuffix(".zst"),
               let baseID = AgentSessionParser.codexHistoryBaseID(at: versionURL) {
                box.recordCodexHistoryBase(mainPath: item.main, baseID: baseID.lowercased())
            }
            if !isCacheHit {
                let parsedCount = box.recordParsed(mainPath: item.main, versions: statisticsVersions, stats: stats)
                if checkpointInterval > 0, parsedCount.isMultiple(of: checkpointInterval) {
                    box.flushParsed(to: cache)
                }
            }
            let mainSize = sizer(home.appendingPathComponent(item.main), isCancelled)
            var extraSizes: [String: Int64] = [:]
            var extraDeepModifiedAt: [String: Date] = [:]
            // 附件文件夹太大、没能全部检查的：不随会话移走（留下），如实告诉用户，会话本身照样可以选。
            var uncheckedDeepExtras: [String] = []
            var movableExtras: [String] = []
            for extra in extras {
                guard !isCancelled() else { return }
                let extraURL = home.appendingPathComponent(extra)
                guard (try? FileInspection.fileType(at: extraURL)) == .directory else {
                    extraSizes[extra] = sizer(extraURL, isCancelled)
                    movableExtras.append(extra)
                    continue
                }
                // 附件文件夹只看自己的 stat 看不到更深处的改动：扫描时记下整棵树的最近改动时间。
                guard let deep = TempScanner.deepLastModified(extraURL, limit: deepLimit, isCancelled: isCancelled) else {
                    // 被取消时整个结果都会丢掉；没查完（文件太多）就把它留在原处。
                    guard !isCancelled() else { return }
                    uncheckedDeepExtras.append(extra)
                    continue
                }
                extraSizes[extra] = sizer(extraURL, isCancelled)
                guard !isCancelled() else { return }
                extraDeepModifiedAt[extra] = deep
                movableExtras.append(extra)
                if deep > lastActive { lastActive = deep }
            }
            guard !isCancelled() else { return }
            let size = mainSize + extraSizes.values.reduce(0, +)
            let claudeRunning = item.agent == .claudeCode && (running?.contains(item.sessionID) ?? true)
            // Grok 自己记着哪些会话还开着：文件一小时没改也可能还在等输入或批准。
            let grokActive = item.agent == .grok && (grokRunning?.contains(item.sessionID) ?? true)
            // 规则 2：只有还在写、或者深处刚改过的会话才当作正在进行；附件文件夹没查完不算（只把那部分留下）。
            let active = claudeRunning || grokActive || now.timeIntervalSince(lastActive) < Self.activeWindow
            box.set(index, AgentSession(agent: item.agent, sessionID: item.sessionID, mainPath: item.main,
                                        extraPaths: movableExtras, sharedPaths: shared, size: size, versionPath: item.version,
                                        scannedVersions: versions, statisticsVersions: statisticsVersions,
                                        lastActiveAt: lastActive, stats: stats,
                                        excludedWorktreePaths: item.excludedWorktreePaths,
                                        uncheckedExtraPaths: (item.uncheckedExtraPaths ?? []) + uncheckedDeepExtras,
                                        extraSizes: extraSizes.isEmpty ? nil : extraSizes,
                                        extraDeepModifiedAt: extraDeepModifiedAt.isEmpty ? nil : extraDeepModifiedAt,
                                        isActive: active))
        }
        guard !isCancelled() else {
            box.flushParsed(to: cache)
            return .empty
        }
        var sessions = box.values.compactMap { $0 }
        let codexBases = box.codexHistoryBases
        if !codexBases.isEmpty {
            Self.propagateCodexDependents(in: &sessions, basesByPath: codexBases)
        }
        sessions.sort { $0.size > $1.size }
        let databases = AgentDatabase.known.flatMap { matchingDatabases(entry: $0, home: home, isCancelled: isCancelled) }
        guard !isCancelled() else {
            box.flushParsed(to: cache)
            return .empty
        }
        cache?.save(sessions)
        return AgentSessionReport(sessions: sessions, databases: databases, scannedAt: now)
    }
}

/// 解析结果缓存：文件没变就不用重新读几百 MB。
struct AgentSessionCache: Sendable {
    struct Entry: Codable, Sendable {
        /// 解析规则版本：修改提问／回复提取逻辑后递增，旧缓存条目会失效重读。
        static let currentParserVersion = 2
        // 旧缓存没有记录所有统计来源或解析规则版本，下一次扫描重新读取。
        let versions: [String: FileVersion]?
        let stats: AgentSessionStats
        let parserVersion: Int?

        init(versions: [String: FileVersion]?, stats: AgentSessionStats, parserVersion: Int? = Entry.currentParserVersion) {
            self.versions = versions
            self.stats = stats
            self.parserVersion = parserVersion
        }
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

    /// 完整扫描完成后全量替换缓存（清掉已删除的会话）。
    func save(_ sessions: [AgentSession]) {
        var entries: [String: Entry] = [:]
        for session in sessions {
            entries[session.mainPath] = Entry(versions: session.statisticsVersions, stats: session.stats)
        }
        write(entries)
    }

    /// 扫描中断或阶段性保存时，只把新解析完成的条目合并进现有缓存，保留没扫到的旧条目。
    func merge(_ newEntries: [String: Entry]) {
        guard !newEntries.isEmpty else { return }
        var entries = load()
        for (path, entry) in newEntries { entries[path] = entry }
        write(entries)
    }

    private func write(_ entries: [String: Entry]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        if let data = try? encoder.encode(entries) { try? data.write(to: url, options: .atomic) }
    }
}

private final class AgentSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    /// 锁顺序固定为 flushLock -> lock，保证阶段性合并写入单调不倒退。
    private let flushLock = NSLock()
    private var storage: [AgentSession?]
    private var parsed: [String: AgentSessionCache.Entry] = [:]
    private var historyBases: [String: String] = [:]
    private var parsedCount = 0
    private var flushedCount = 0
    private var finished = 0

    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: AgentSession) { lock.withLock { storage[index] = value } }
    func recordCodexHistoryBase(mainPath: String, baseID: String) {
        lock.withLock { historyBases[mainPath] = baseID }
    }
    var codexHistoryBases: [String: String] { lock.withLock { historyBases } }
    func recordParsed(mainPath: String, versions: [String: FileVersion], stats: AgentSessionStats) -> Int {
        lock.withLock {
            parsed[mainPath] = AgentSessionCache.Entry(versions: versions, stats: stats)
            parsedCount += 1
            return parsedCount
        }
    }
    func flushParsed(to cache: AgentSessionCache?) {
        guard let cache else { return }
        flushLock.withLock {
            let snapshot: [String: AgentSessionCache.Entry]? = lock.withLock {
                guard parsedCount > flushedCount else { return nil }
                flushedCount = parsedCount
                return parsed
            }
            if let snapshot { cache.merge(snapshot) }
        }
    }
    func finishOne() -> Int {
        lock.withLock {
            finished += 1
            return finished
        }
    }

    var values: [AgentSession?] { lock.withLock { storage } }
}

// MARK: - 移到废纸篓

enum AgentSessionCleanupService {
    enum SkipReason: Equatable, Sendable {
        case active
        /// 扫描后文件变了，或者已经不在原处。
        case changed
        /// 还有别的明文 Codex 会话接着它继续，不能删。
        case hasDependent
        case trashFailed
    }

    struct Result: Sendable {
        var moved: [AgentSessionLogEntry] = []
        var skipped: [(session: AgentSession, reason: SkipReason)] = []
    }

    /// 允许移走的路径：只能是会话文件本身和它的附件（规则 1）。
    static func isAllowedPath(_ path: String, for session: AgentSession) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.contains(".."), !parts.contains("."), !parts.contains(""), !parts.contains("memory") else {
            return false
        }
        let id = session.sessionID
        switch session.agent.layout {
        case let .projectFiles(roots):
            return roots.contains { root in
                let rootParts = root.split(separator: "/").map(String.init)
                guard parts.starts(with: rootParts) else { return false }
                let rest = Array(parts.dropFirst(rootParts.count))
                if rest.count == 3, rest[0] == "projects" { return rest[2] == id + ".jsonl" || rest[2] == id }
                return rest == ["file-history", id]
            }
        case .codexRollouts:
            if (path.hasPrefix(".codex/sessions/") || path.hasPrefix(".codex/archived_sessions/"))
                && AgentSessionScanner.codexSuffixes.contains(where: { parts.last == id + $0 }) {
                return true
            }
            guard let uuid = AgentSessionScanner.codexThreadUUID(from: id) else { return false }
            if parts.count == 6, parts[0] == ".codex", parts[1] == "visualizations",
               AgentSessionScanner.isDigits(parts[2], count: 4),
               AgentSessionScanner.isDigits(parts[3], count: 2),
               AgentSessionScanner.isDigits(parts[4], count: 2),
               parts[5] == uuid {
                return true
            }
            return parts.count == 3 && parts[0] == ".codex"
                && (parts[1] == "generated_images" || parts[1] == "attachments")
                && parts[2] == uuid
        case .grokFolders:
            return parts.count == 4 && parts[0] == ".grok" && parts[1] == "sessions" && parts[3] == id
        case .cursorChats:
            return parts.count == 4 && parts[0] == ".cursor" && parts[1] == "chats" && parts[3] == id
        case let .antigravityDatabases(roots):
            let mainParts = session.mainPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard let root = roots.first(where: { root in
                let rootParts = root.split(separator: "/").map(String.init)
                return mainParts.starts(with: rootParts)
            }) else { return false }
            let rootParts = root.split(separator: "/").map(String.init)
            guard parts.starts(with: rootParts) else { return false }
            let rest = Array(parts.dropFirst(rootParts.count))
            if rest.count == 2, rest[0] == "conversations" {
                return [id + ".db", id + ".db-wal", id + ".db-shm"].contains(rest[1])
            }
            return rest.count == 2 && rest[0] == "brain" && rest[1] == id
                && AgentSessionScanner.isSessionID(id)
        }
    }

    /// 把要清理的 Codex 会话按「子会话在先、父会话在后」排序，避免同一批里先删了父会话再挡住自己。
    static func orderCodexChildrenFirst(_ sessions: [AgentSession], basesByPath: [String: String]) -> [AgentSession] {
        var indicesByUUID: [String: [Int]] = [:]
        for (index, session) in sessions.enumerated() where session.agent == .codex {
            if let uuid = AgentSessionScanner.codexRolloutUUID(from: session.sessionID)?.lowercased() {
                indicesByUUID[uuid, default: []].append(index)
            }
        }
        guard !indicesByUUID.isEmpty else { return sessions }
        var childrenByIndex: [Int: [Int]] = [:]
        for (childIndex, session) in sessions.enumerated() where session.agent == .codex {
            guard let baseUUID = basesByPath[session.mainPath],
                  let baseIndices = indicesByUUID[baseUUID] else { continue }
            for baseIndex in baseIndices where baseIndex != childIndex {
                childrenByIndex[baseIndex, default: []].append(childIndex)
            }
        }
        var visited: Set<Int> = []
        var ordered: [AgentSession] = []
        func visit(_ index: Int) {
            guard visited.insert(index).inserted else { return }
            for child in childrenByIndex[index] ?? [] {
                visit(child)
            }
            ordered.append(sessions[index])
        }
        for index in sessions.indices {
            visit(index)
        }
        return ordered
    }

    private static func hasRemainingCodexDependent(
        session: AgentSession,
        home: URL,
        cache: inout [String: String],
        readBaseID: (URL) -> String?
    ) -> Bool {
        guard let uuid = AgentSessionScanner.codexRolloutUUID(from: session.sessionID)?.lowercased() else { return false }
        let bases = AgentSessionScanner.codexHistoryBases(home: home, cache: &cache, readBaseID: readBaseID)
        return bases.contains { path, baseID in
            path != session.mainPath && baseID == uuid
        }
    }

    /// 移动前逐项核对，然后移到废纸篓。调用方负责保持个人文件夹的访问权。
    /// `running` 接收闭包，每一个 Claude 会话移动前现查；返回 `nil` 表示读不出来，当作全部活跃。
    /// `runningGrok` 同理，只对 Grok 会话生效（两个工具各自读自己的登记，一个读不出来不连累另一个）。
    ///
    /// `onEntry` 在每个文件移到废纸篓之后立刻调用，带着这个会话到目前为止的记录（同一个会话的 id 不变，后来的覆盖先前的）：
    /// 批量清理要几分钟，中途退出或崩溃时，已经移走的东西也有「放回原处」的记录。
    static func trash(_ sessions: [AgentSession], home: URL, running: @Sendable () -> Set<String>?,
                      runningGrok: @Sendable (URL) -> Set<String>? = { AgentSessionScanner.runningGrokSessions(home: $0) },
                      readCodexHistoryBase: (URL) -> String? = { AgentSessionParser.codexHistoryBaseID(at: $0) },
                      mutator: any FileSystemMutating,
                      now: Date = Date(), onEntry: (@Sendable (AgentSessionLogEntry) -> Void)? = nil) -> Result {
        // 一批内按相对路径缓存 Codex rollout 第一行的 history_base 结果（含「无引用」）：
        // 每次移动前只重新列文件名，新出现的才打开读，已经消失的不算。
        var codexHistoryBaseCache: [String: String] = [:]
        let orderedSessions: [AgentSession]
        if sessions.contains(where: { $0.agent == .codex }) {
            let bases = AgentSessionScanner.codexHistoryBases(
                home: home, cache: &codexHistoryBaseCache, readBaseID: readCodexHistoryBase
            )
            orderedSessions = orderCodexChildrenFirst(sessions, basesByPath: bases)
        } else {
            orderedSessions = sessions
        }
        var result = Result()
        for session in orderedSessions {
            guard session.allPaths.allSatisfy({ isAllowedPath($0, for: session) }),
                  session.scannedVersions.keys.allSatisfy({ stillMatches($0, session: session, home: home) }),
                  !hasChangedDatabaseSidecar(session: session, home: home),
                  !hasChangedExtraDirectory(session: session, home: home)
            else { result.skipped.append((session, .changed)); continue }
            let isClaudeActive = session.agent == .claudeCode && (running()?.contains(session.sessionID) ?? true)
            let isGrokActive = session.agent == .grok && (runningGrok(home)?.contains(session.sessionID) ?? true)
            if isClaudeActive || isGrokActive || now.timeIntervalSince(session.lastActiveAt) < AgentSessionScanner.activeWindow {
                result.skipped.append((session, .active)); continue
            }
            // 移动 Codex 会话前重列剩下明文 rollout（只对新出现的读第一行）：只要还有别的会话接着它继续，就不动。
            // （.jsonl.zst 子会话读不了，保护范围只覆盖明文 .jsonl 子会话。）
            if session.agent == .codex,
               hasRemainingCodexDependent(session: session, home: home,
                                          cache: &codexHistoryBaseCache,
                                          readBaseID: readCodexHistoryBase) {
                result.skipped.append((session, .hasDependent)); continue
            }

            // 检查之后那个会话文件夹里可能又建了 git 工作树：整个会话都不动，请重新检查。
            if session.agent == .antigravity, session.extraPaths.contains(where: { path in
                path.hasSuffix("/brain/" + session.sessionID) // l10n:data
                    && AgentSessionScanner.searchBrain(home.appendingPathComponent(path, isDirectory: true)) != .none
            }) {
                result.skipped.append((session, .changed)); continue
            }

            var trashed: [String] = []
            var trashedItems: [AgentSessionTrashedItem] = []
            var movedSize: Int64 = 0
            var stopReason: SkipReason = .trashFailed
            let entryID = UUID()
            func makeEntry() -> AgentSessionLogEntry {
                // 没查完、没纳入清理的附件文件夹也记进「未移走」，记录里如实说明它留下了。
                let unmovedPaths = Array(session.allPaths.dropFirst(trashed.count)) + (session.uncheckedExtraPaths ?? [])
                return AgentSessionLogEntry(
                    id: entryID, at: now, agent: session.agent, sessionID: session.sessionID,
                    title: session.displayTitle, project: session.projectName,
                    prompts: session.stats.prompts, replies: session.stats.replies, tokens: session.stats.tokens,
                    size: movedSize, trashPaths: trashed, countsKnown: session.stats.countsKnown,
                    wasPartial: !unmovedPaths.isEmpty,
                    unmovedPaths: unmovedPaths.isEmpty ? nil : unmovedPaths,
                    trashedItems: trashedItems)
            }
            for path in session.allPaths {
                let url = home.appendingPathComponent(path)
                guard let version = session.scannedVersions[path],
                      stillMatches(path, session: session, home: home) else {
                    stopReason = .changed; break
                }
                let isDirectory = (try? FileInspection.fileType(at: url)) == .directory
                let size = AgentSessionScanner.allocatedSize(url)
                guard stillMatches(path, session: session, home: home),
                      path != session.mainPath || (stillMatches(session.versionPath, session: session, home: home)
                                                   && !hasChangedDatabaseSidecar(session: session, home: home)),
                      !(isDirectory && path != session.mainPath
                        && hasChangedExtraDirectory(path: path, session: session, home: home))
                else {
                    stopReason = .changed; break
                }
                if path == session.mainPath, session.agent == .claudeCode,
                   running()?.contains(session.sessionID) ?? true {
                    stopReason = .active; break
                }
                // Grok 也一样：移动主文件夹前现查它自己的登记（中途又打开的会话不动）。
                if path == session.mainPath, session.agent == .grok,
                   runningGrok(home)?.contains(session.sessionID) ?? true {
                    stopReason = .active; break
                }
                do {
                    let destination = try mutator.moveToTrash(url)
                    trashed.append(destination.path)
                    let bookmark = try? destination.bookmarkData(
                        options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
                    )
                    trashedItems.append(AgentSessionTrashedItem(
                        originalPath: path, trashPath: destination.standardizedFileURL.path,
                        version: version, isDirectory: isDirectory, bookmark: bookmark
                    ))
                    movedSize += size
                    onEntry?(makeEntry())
                } catch {
                    stopReason = .trashFailed
                    break
                }
            }
            guard !trashed.isEmpty else {
                result.skipped.append((session, stopReason))
                continue
            }
            result.moved.append(makeEntry())
        }
        return result
    }

    /// 兼容旧调用方的便利重载：传入固定集合。
    static func trash(_ sessions: [AgentSession], home: URL, running: Set<String>, mutator: any FileSystemMutating,
                      now: Date = Date(), onEntry: (@Sendable (AgentSessionLogEntry) -> Void)? = nil) -> Result {
        trash(sessions, home: home, running: { running }, mutator: mutator, now: now, onEntry: onEntry)
    }

    /// 检查 `.db` 主文件旁边有没有扫描后新出现或变了的 `-wal`、`-shm`。
    private static func hasChangedDatabaseSidecar(session: AgentSession, home: URL) -> Bool {
        let databases = Set([session.mainPath, session.versionPath]).filter { $0.hasSuffix(".db") }
        for dbPath in databases {
            for suffix in ["-wal", "-shm"] {
                let sidecar = dbPath + suffix
                guard let url = try? PathSafety.resolve(relative: sidecar, under: home),
                      DevCacheScanner.isRealDirectoryPath(url.deletingLastPathComponent(), under: home) else {
                    return true
                }
                if (try? FileInspection.fileType(at: url)) != nil {
                    // 扫描时没记下，或者记下的版本变了，都当作会话刚被重新打开过。
                    guard session.scannedVersions[sidecar] != nil,
                          stillMatches(sidecar, session: session, home: home) else { return true }
                }
            }
        }
        return false
    }

    /// 附件文件夹里更深处的文件在扫描后有没有改过，或者没查完。
    private static func hasChangedExtraDirectory(session: AgentSession, home: URL) -> Bool {
        session.extraPaths.contains { hasChangedExtraDirectory(path: $0, session: session, home: home) }
    }

    private static func hasChangedExtraDirectory(path: String, session: AgentSession, home: URL) -> Bool {
        guard let url = try? PathSafety.resolve(relative: path, under: home),
              DevCacheScanner.isRealDirectoryPath(url.deletingLastPathComponent(), under: home),
              let type = try? FileInspection.fileType(at: url) else { return true }
        guard type == .directory else { return false }
        guard let expected = session.extraDeepModifiedAt?[path],
              let current = TempScanner.deepLastModified(url) else { return true }
        return current > expected
    }

    private static func stillMatches(_ path: String, session: AgentSession, home: URL) -> Bool {
        guard let expected = session.scannedVersions[path],
              let current = AgentSessionScanner.version(of: path, under: home) else { return false }
        return expected == current
    }

    static func restore(_ items: [AgentSessionTrashedItem], home: URL, mutator: any FileSystemMutating)
        -> (restored: [String], failures: [OperationIssue]) {
        var restored: [String] = []
        var failures: [OperationIssue] = []
        for item in items {
            if let issue = restoreItem(item, home: home, mutator: mutator) {
                failures.append(issue)
            } else {
                restored.append(item.originalPath)
            }
        }
        return (restored, failures)
    }

    private static func restoreItem(_ item: AgentSessionTrashedItem, home: URL, mutator: any FileSystemMutating)
        -> OperationIssue? {
        guard let target = try? PathSafety.resolve(relative: item.originalPath, under: home),
              (try? PathSafety.ensureNoSymbolicLinkInParents(of: target, under: home)) != nil
        else { return .targetDirectoryUnavailable }
        // 上次已移回、但清理记录没来得及保存时，按文件身份确认成功。
        if FileIdentityCheck.issue(at: target, expected: item.version, allowDirectory: item.isDirectory) == nil {
            return nil
        }
        if (try? FileInspection.fileType(at: target)) != nil { return .targetExists }

        var stale = false
        guard let bookmark = item.bookmark,
              let source = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                    relativeTo: nil, bookmarkDataIsStale: &stale),
              source.standardizedFileURL.path == item.trashPath,
              FileIdentityCheck.isInsideTrash(source)
        else { return .sourceMissing }
        let started = source.startAccessingSecurityScopedResource()
        defer { if started { source.stopAccessingSecurityScopedResource() } }
        if let issue = FileIdentityCheck.issue(at: source, expected: item.version, allowDirectory: item.isDirectory) {
            return issue
        }
        do {
            try mutator.moveWithoutOverwrite(from: source, to: target)
            return nil
        } catch FileSystemMutationError.targetExists {
            return .targetExists
        } catch {
            return .permissionDenied
        }
    }
}

/// 移到废纸篓的会话记录。
struct AgentSessionLog: Sendable {
    let url: URL

    static var standard: AgentSessionLog {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TidyMac", isDirectory: true)
        return AgentSessionLog(url: base.appendingPathComponent("agent-session-log.json"))
    }

    func load() throws -> [AgentSessionLogEntry] {
        do {
            return try JSONDecoder().decode([AgentSessionLogEntry].self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    /// 清理在后台线程里逐项写记录，界面线程也会读写同一个文件：读改写要互斥。
    private static let fileLock = NSLock()

    /// 按条目 id 合并（同一个 id 以新的为准），所以同一条记录可以反复写入而不会重复。
    func append(_ new: [AgentSessionLogEntry]) throws -> [AgentSessionLogEntry] {
        try Self.fileLock.withLock {
            let previous = try load()
            guard !new.isEmpty else { return previous }
            let entries = Self.merging(new, into: previous)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: url, options: .atomic)
            return entries
        }
    }

    static func merging(_ updates: [AgentSessionLogEntry], into previous: [AgentSessionLogEntry]) -> [AgentSessionLogEntry] {
        let previousIDs = Set(previous.map(\.id))
        let replacements = Dictionary(updates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return updates.filter { !previousIDs.contains($0.id) } + previous.map { replacements[$0.id] ?? $0 }
    }
}
