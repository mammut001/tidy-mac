import Foundation

// 「AI 会话」清理：Claude Code、Codex、Grok、Antigravity、WorkBuddy、CodeBuddy、Qoder、Cursor 留在本机的对话记录。
// 读法与 Kanjo 一致；用一个数据库存很多会话的（MiniMax、OpenCode、ZCode……）只列出不动。
//
// 规矩（每条都有测试，见 AgentSessionTests）：
// 1. 只处理会话本身的文件：Claude Code 的「<会话>.jsonl」和同名附件文件夹、对应的文件历史；
//    Codex 的「rollout-*.jsonl」和它压缩存档的「rollout-*.jsonl.zst」，以及对应的 visualizations、generated_images、attachments；
//    Antigravity 的「conversations/<会话>.db」(-wal/-shm) 和不含 git 工作树的「brain/<会话>」。
//    项目记忆（memory/）、知识库（knowledge/）、设置、技能、插件一律不碰。
// 2. 正在进行的会话不能选：Claude Code 登记为运行中的，或者一小时内还在写的。
// 3. 默认一个都不勾选：先让你看清每个会话聊了什么、聊了多少，再由你决定。
// 4. 移动前再核对：文件在扫描后变过（大小或修改时间不同）就不动。
// 5. 只移到废纸篓；移走之前把标题和用量记进清理记录。
// 6. 压缩存档的会话（Codex 的 .jsonl.zst）读不出内容：照样列出大小和日期，写明「已压缩，看不到内容」，
//    同样默认不勾选、只移到废纸篓。同一个会话既有 .jsonl 又有 .jsonl.zst 时只列 .jsonl。
// 7. Cursor 的会话是一个文件夹（meta.json + store.db）：只读 meta.json，store.db 是 SQLite，从不打开；
//    只有 meta.json 和 store.db 都是普通文件的文件夹才列出；meta.json、store.db 及其 -wal/-shm 的修改时间算作最近活动。

enum AgentKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case claudeCode, codex, grok, antigravity, workBuddy, codeBuddy, qoder, cursor

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .grok: "Grok"
        case .antigravity: "Antigravity"
        case .workBuddy: "WorkBuddy"
        case .codeBuddy: "CodeBuddy"
        case .qoder: "Qoder"
        case .cursor: "Cursor"
        }
    }

    /// 会话的存放方式。
    enum Layout: Sendable {
        /// 「<根>/projects/<项目>/<会话 ID>.jsonl」，同名文件夹是附件（Claude Code 一类）。
        case projectFiles(roots: [String])
        /// Codex：「rollout-*.jsonl」或压缩存档「rollout-*.jsonl.zst」，按日期分文件夹。
        case codexRollouts
        /// Grok：「.grok/sessions/<目录>/<会话 ID>/」，一个文件夹一个会话。
        case grokFolders
        /// Antigravity：「<根>/conversations/<会话 ID>.db」，一个数据库一个会话。
        case antigravityDatabases(roots: [String])
        /// Cursor 命令行助手：「.cursor/chats/<哈希>/<会话 ID>/」，一个文件夹一个会话（meta.json + store.db）。
        case cursorChats
    }

    // l10n:data-begin
    var layout: Layout {
        switch self {
        case .claudeCode: .projectFiles(roots: [".claude"])
        case .codex: .codexRollouts
        case .grok: .grokFolders
        case .antigravity: .antigravityDatabases(roots: [".gemini/antigravity", ".gemini/antigravity-cli",
                                                          ".gemini/antigravity-ide", ".gemini/gemini-cli"])
        case .workBuddy: .projectFiles(roots: [".workbuddy", ".workbuddy-ai"])
        case .codeBuddy: .projectFiles(roots: [".codebuddy"])
        case .qoder: .projectFiles(roots: [".qoder", ".qoder-cn"])
        case .cursor: .cursorChats
        }
    }
    // l10n:data-end
}

/// 用一个数据库存着很多会话的助手：没法只删其中一个会话，只列出大小，永远不动（与 Kanjo 的规则一致）。
struct AgentDatabase: Sendable, Equatable, Identifiable {
    var id: String { homeRelativePath }
    let name: String
    let homeRelativePath: String
    let size: Int64

    // l10n:data-begin
    static let known: [(name: String, path: String)] = [
        ("MiniMax", ".minimax/sqlite.db"),
        ("OpenCode", ".local/share/opencode/opencode.db"),
        ("ZCode", ".zcode/cli/db/db.sqlite"),
        ("Qoder IDE", "Library/Application Support/Qoder/SharedClientCache/cache/db/local.db"),
        ("QoderWork", "Library/Application Support/QoderWork/data/agents.db"),
        ("Devin", ".local/share/devin/cli/sessions.db"),
        ("Hermes", ".hermes/state.db"),
        ("MiMo Code", "Library/Application Support/mimocode/data/mimocode.db"),
        ("Copilot CLI", ".copilot/session-store.db"),
        ("Codex", ".codex/thread_history_*.sqlite"),
    ]
    // l10n:data-end
}

/// 从会话文件里读出的统计。
struct AgentSessionStats: Codable, Sendable, Equatable {
    var title: String?
    /// 前几条提问（截短），让你一眼看出聊的是什么。
    var firstPrompts: [String] = []
    var lastPrompt: String?
    var workingDirectory: String?
    var startedAt: Date?
    /// 你发出的提问数（不含工具返回、系统注入的内容）。
    var prompts: Int = 0
    /// 助手的回复数。
    var replies: Int = 0
    /// 一共用了多少 token（输入 + 输出 + 缓存）。
    var tokens: Int64 = 0
    var outputTokens: Int64 = 0
    /// 读得出提问、回复数（Antigravity 的数据库读不出，只有标题）。
    var countsKnown = true

    static let promptPreviewCount = 3
    static let promptPreviewLength = 160

    mutating func addPrompt(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        prompts += 1
        let short = trimmed.count > Self.promptPreviewLength
            ? String(trimmed.prefix(Self.promptPreviewLength)) + "…" : trimmed
        if firstPrompts.count < Self.promptPreviewCount { firstPrompts.append(short) }
        lastPrompt = short
    }
}

/// 扫描出的一个会话。
struct AgentSession: Identifiable, Sendable, Equatable, Codable {
    var id: String { agent.rawValue + ":" + mainPath }
    let agent: AgentKind
    let sessionID: String
    /// 会话的主文件或文件夹（相对个人文件夹），以及要一起移走的附件。
    let mainPath: String
    let extraPaths: [String]
    let sharedPaths: [String]
    let size: Int64
    /// 用来核对「扫描后有没有变过」的文件（规则 4）：文件型会话就是主文件，文件夹型是里面的摘要文件。
    let versionPath: String
    /// 主文件、核对文件和附件在扫描时的身份及版本。
    let scannedVersions: [String: FileVersion]
    let statisticsVersions: [String: FileVersion]
    var lastActiveAt: Date
    let stats: AgentSessionStats
    /// 扫描后被跳过、不纳入清理的会话附件目录（例如含 git 工作树的 brain 目录）。
    var excludedWorktreePaths: [String]? = nil
    /// 未能确认是否含 git 工作树（搜索超限）而未纳入清理的附件目录。
    var uncheckedExtraPaths: [String]? = nil
    /// 每个附件目录或文件的占用大小（相对个人文件夹路径 → 字节数）。
    var extraSizes: [String: Int64]? = nil
    /// 附件文件夹里深处的最近改动时间（相对个人文件夹路径 → 时间），扫描与移走前复核用。
    var extraDeepModifiedAt: [String: Date]? = nil
    /// 不能选的原因（正在进行）。
    var isActive: Bool
    /// 还有别的会话（Codex）接着它继续，不能单独删。
    var hasDependentSession: Bool? = nil

    /// 还有别的会话接着它继续。
    var hasContinuingSession: Bool { hasDependentSession == true }
    /// 不能选：正在进行，或者还有别的会话接着它继续。
    var isUnselectable: Bool { isActive || hasContinuingSession }

    var allPaths: [String] { [mainPath] + extraPaths }

    /// Antigravity 随会话一起移走的 `brain/<id>` 文件夹大小。
    var brainSize: Int64? {
        guard agent == .antigravity else { return nil }
        let suffix = "/brain/" + sessionID // l10n:data
        return extraSizes?.first { $0.key.hasSuffix(suffix) }?.value
    }

    /// 压缩存档的会话（规则 6）：读不出提问和用量。
    var isCompressed: Bool { mainPath.hasSuffix(".zst") }

    /// 显示用的标题：会话的标题，没有就用第一条提问。
    var displayTitle: String? { stats.title ?? stats.firstPrompts.first }

    /// 项目名：工作目录的最后一段。
    var projectName: String? {
        stats.workingDirectory.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }
    }

    func matchesSearch(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return mainPath.localizedCaseInsensitiveContains(query)
            || displayTitle?.localizedCaseInsensitiveContains(query) == true
            || projectName?.localizedCaseInsensitiveContains(query) == true
            || agent.displayName.localizedCaseInsensitiveContains(query)
    }
}

struct AgentSessionScanProgress: Equatable, Sendable {
    let checked: Int
    let total: Int
}

struct AgentSessionReport: Sendable, Equatable {
    var sessions: [AgentSession]
    /// 只列出、不清理的会话数据库。
    var databases: [AgentDatabase] = []
    var scannedAt: Date

    static let empty = AgentSessionReport(sessions: [], scannedAt: .distantPast)

    var totalSize: Int64 { sessions.reduce(0) { $0 + $1.size } }

    func size(of agent: AgentKind) -> Int64 {
        sessions.filter { $0.agent == agent }.reduce(0) { $0 + $1.size }
    }

    func filtered(for agent: AgentKind?, matching query: String) -> [AgentSession] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard agent != nil || !search.isEmpty else { return sessions }
        return sessions.filter { (agent == nil || $0.agent == agent) && $0.matchesSearch(search) }
    }

    func selectableIDs(for agent: AgentKind?, matching query: String = "") -> Set<String> {
        Set(filtered(for: agent, matching: query).lazy.filter { !$0.isUnselectable }.map(\.id))
    }

    func totalSize(of ids: Set<String>) -> Int64 {
        sessions.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.size }
    }

    /// 「多久没用过」的会话（不含正在进行或被别的会话接着继续的）。
    func idle(for interval: TimeInterval, now: Date, agent: AgentKind? = nil, matching query: String = "") -> [AgentSession] {
        filtered(for: agent, matching: query)
            .filter { !$0.isUnselectable && now.timeIntervalSince($0.lastActiveAt) >= interval }
    }
}

/// 确认弹窗显示的批次，绑定到生成时的扫描结果。
struct AgentSessionTrashSelection: Sendable {
    let ids: Set<String>
    let size: Int64
    let scannedAt: Date
    let brainSize: Int64
    let includesCodex: Bool

    init(report: AgentSessionReport, selectedIDs: Set<String>, agent: AgentKind?, matching query: String = "") {
        let picked = selectedIDs.intersection(report.selectableIDs(for: agent, matching: query))
        let chosen = report.sessions.filter { picked.contains($0.id) }
        ids = picked
        size = chosen.reduce(0) { $0 + $1.size }
        brainSize = chosen.reduce(0) { $0 + ($1.brainSize ?? 0) }
        includesCodex = chosen.contains { $0.agent == .codex }
        scannedAt = report.scannedAt
    }
}

struct AgentSessionTrashedItem: Codable, Equatable, Sendable {
    let originalPath: String
    let trashPath: String
    let version: FileVersion
    let isDirectory: Bool
    let bookmark: Data?
}

/// 移到废纸篓的会话记录：标题和用量留下来，会话文件没了也知道当时聊了什么、用了多少。
struct AgentSessionLogEntry: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let at: Date
    let agent: AgentKind
    let sessionID: String
    let title: String?
    let project: String?
    let prompts: Int
    let replies: Int
    let tokens: Int64
    let size: Int64
    let trashPaths: [String]
    /// 旧记录没有保存这一字段。全零的旧记录无法区分无用量与未能读取。
    var countsKnown: Bool? = nil
    var wasPartial: Bool? = nil
    /// 相对个人文件夹的路径，记录当时未移动的文件，不代表目前仍存在。
    var unmovedPaths: [String]? = nil
    var trashedItems: [AgentSessionTrashedItem]? = nil
    var restoredPaths: [String]? = nil

    var itemsToRestore: [AgentSessionTrashedItem] {
        let restored = Set(restoredPaths ?? [])
        return (trashedItems ?? []).filter { $0.bookmark != nil && !restored.contains($0.originalPath) }
    }

    var hasUsage: Bool {
        countsKnown ?? (prompts > 0 || replies > 0 || tokens > 0)
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let fields = [title, project, agent.displayName, sessionID].compactMap { $0 }
        let paths = (unmovedPaths ?? []) + (trashedItems ?? []).map(\.originalPath)
        return (fields + paths).contains { $0.localizedCaseInsensitiveContains(query) }
    }
}
