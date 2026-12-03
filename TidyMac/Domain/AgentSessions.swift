import Foundation

// 「AI 会话」清理：Claude Code、Codex 留在本机的对话记录。
//
// 规矩（每条都有测试，见 AgentSessionTests）：
// 1. 只处理会话本身的文件：Claude Code 的「<会话>.jsonl」和同名附件文件夹、对应的文件历史；
//    Codex 的「rollout-*.jsonl」。项目记忆（memory/）、设置、技能、插件一律不碰。
// 2. 正在进行的会话不能选：Claude Code 登记为运行中的，或者一小时内还在写的。
// 3. 默认一个都不勾选：先让你看清每个会话聊了什么、聊了多少，再由你决定。
// 4. 移动前再核对：文件在扫描后变过（大小或修改时间不同）就不动。
// 5. 只移到废纸篓；移走之前把标题和用量记进清理记录。

enum AgentKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case claudeCode, codex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        }
    }

    /// 存放会话的文件夹（相对个人文件夹）。
    // l10n:data-begin
    var homeRelativeRoot: String {
        switch self {
        case .claudeCode: ".claude"
        case .codex: ".codex"
        }
    }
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
    var id: String { agent.rawValue + ":" + sessionID }
    let agent: AgentKind
    let sessionID: String
    /// 会话的主文件（相对个人文件夹），以及要一起移走的附件。
    let mainPath: String
    let extraPaths: [String]
    let size: Int64
    /// 主文件在扫描时的大小和修改时间：移动前用来核对（规则 4）。
    let mainFileSize: Int64
    let lastActiveAt: Date
    let stats: AgentSessionStats
    /// 不能选的原因（正在进行）。
    var isActive: Bool

    var allPaths: [String] { [mainPath] + extraPaths }

    /// 显示用的标题：会话的标题，没有就用第一条提问。
    var displayTitle: String? { stats.title ?? stats.firstPrompts.first }

    /// 项目名：工作目录的最后一段。
    var projectName: String? {
        stats.workingDirectory.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

struct AgentSessionReport: Sendable, Equatable {
    var sessions: [AgentSession]
    var scannedAt: Date

    static let empty = AgentSessionReport(sessions: [], scannedAt: .distantPast)

    var totalSize: Int64 { sessions.reduce(0) { $0 + $1.size } }

    func size(of agent: AgentKind) -> Int64 {
        sessions.filter { $0.agent == agent }.reduce(0) { $0 + $1.size }
    }

    func totalSize(of ids: Set<String>) -> Int64 {
        sessions.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.size }
    }

    /// 「多久没用过」的会话（不含正在进行的）。
    func idle(for interval: TimeInterval, now: Date) -> [AgentSession] {
        sessions.filter { !$0.isActive && now.timeIntervalSince($0.lastActiveAt) >= interval }
    }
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
}
