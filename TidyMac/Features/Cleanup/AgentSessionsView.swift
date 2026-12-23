import AppKit
import SwiftUI

/// 清理里的「AI 会话」：Claude Code、Codex 的对话记录。先看清每个会话聊了什么、聊了多少，再由你决定移走哪些。
struct AgentSessionsView: View {
    @Environment(AgentSessionsModel.self) private var sessions
    @Environment(CleanupOverviewModel.self) private var overview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selection: Set<String> = []
    @State private var agentFilter: AgentKind?
    @State private var searchText = ""
    @State private var sortByRecent = false
    @State private var expanded: Set<String> = []
    @State private var pendingTrash: AgentSessionTrashSelection?
    @State private var showingHistory = false
    /// 确认时正在检查：什么都没动，要如实说出来。
    @State private var busyNotice: String?

    private var confirming: Binding<Bool> {
        Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } })
    }

    /// 「很久没用」的门槛。
    static let idleInterval: TimeInterval = 30 * 86_400

    private var report: AgentSessionReport { sessions.report }
    private var hasCompletedScan: Bool { report.scannedAt != .distantPast }
    private var searchQuery: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visible: [AgentSession] {
        let filtered = report.filtered(for: agentFilter, matching: searchQuery)
        return sortByRecent ? filtered.sorted { $0.lastActiveAt > $1.lastActiveAt } : filtered
    }
    /// 本机上真的有会话的助手。
    private var presentAgents: [AgentKind] {
        AgentKind.allCases.filter { agent in report.sessions.contains { $0.agent == agent } }
    }
    private var selectable: Set<String> { report.selectableIDs(for: agentFilter, matching: searchQuery) }
    private var effectiveSelection: Set<String> { selection.intersection(selectable) }
    private var selectedSize: Int64 { report.totalSize(of: effectiveSelection) }

    var body: some View {
        VStack(spacing: 0) {
            if !overview.dev.hasHomeAccess {
                ContentUnavailableView {
                    Label(String(localized: "授权一次，分析整个个人文件夹"), systemImage: "lock.open")
                } description: {
                    Text("Tidy Mac 在沙盒里运行，只能读你选过的文件夹。授权个人文件夹后，可以看到空间都在哪、找出个人文件夹里可以清理的缓存，也能直接选择其中的整理目录；清理前都会让你确认，自动整理只在你开启过的目录里运行。")
                } actions: {
                    Button(String(localized: "授权个人文件夹…")) {
                        Task {
                            // grantHome 之后会完整检查一遍（包括 AI 会话）；这次扫描只是补上检查被中途取消的情况，
                            // 所以不必强制重扫。
                            await overview.grantHome()
                            await sessions.scan()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxHeight: .infinity)
            } else {
                toolbar
                Divider()
                if let issue = sessions.historyIssue, sessions.lastResult != nil {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(TidyPalette.warning)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let result = sessions.lastResult {
                    let hasIssues = result.partial > 0 || result.skipped > 0
                    Label(resultText(result), systemImage: hasIssues ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.callout)
                        .foregroundStyle(hasIssues ? TidyPalette.warning : TidyPalette.accent)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
                }
                if let busyNotice {
                    Label(busyNotice, systemImage: "clock")
                        .font(.callout)
                        .foregroundStyle(TidyPalette.warning)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
                }
                if sessions.isScanning && !hasCompletedScan {
                    VStack(spacing: 10) {
                        scanProgress
                        if sessions.scanProgress == nil {
                            Text("正在读取会话记录…第一次要读几 GB，可能要一两分钟。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !hasCompletedScan {
                    ContentUnavailableView("尚未完成会话扫描", systemImage: "magnifyingglass")
                        .frame(maxHeight: .infinity)
                } else if report.sessions.isEmpty && report.databases.isEmpty {
                    ContentUnavailableView(String(localized: "没有找到 AI 会话记录"), systemImage: "bubble.left.and.bubble.right",
                                           description: Text("会在 ~/.claude、~/.codex、~/.grok、~/.gemini、~/.workbuddy、~/.codebuddy、~/.qoder、~/.cursor 里找对话记录。"))
                        .frame(maxHeight: .infinity)
                } else if visible.isEmpty && !searchQuery.isEmpty {
                    ContentUnavailableView {
                        Label("没有匹配的记录", systemImage: "magnifyingglass")
                    } actions: {
                        Button("显示全部") { searchText = "" }
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    list
                }
            }
            Divider()
            actionBar
        }
        .task(id: overview.dev.hasHomeAccess) {
            if overview.dev.hasHomeAccess, !hasCompletedScan { await sessions.scan() }
        }
        .onChange(of: agentFilter) {
            pendingTrash = nil
            selection.removeAll()
        }
        .onChange(of: searchQuery) {
            pendingTrash = nil
            selection.formIntersection(selectable)
        }
        .onChange(of: report.scannedAt) {
            pendingTrash = nil
            busyNotice = nil
            if let agentFilter, !presentAgents.contains(agentFilter) { self.agentFilter = nil }
            selection.formIntersection(selectable)
        }
        .sheet(isPresented: $showingHistory) {
            AgentSessionHistoryView(
                entries: sessions.log, issue: sessions.historyIssue, onRetry: { sessions.refreshHistory() },
                restoreNotice: sessions.restoreNotice,
                canRestore: overview.dev.hasHomeAccess && !sessions.isScanning && !sessions.isCleaning,
                onRestore: { id in Task { await sessions.restore(id) } }
            )
        }
        .confirmationDialog(
            String(localized: "把 \(pendingTrash?.ids.count ?? 0) 个会话（\(FileInspection.formatBytes(pendingTrash?.size ?? 0))）移到废纸篓？"),
            isPresented: confirming, titleVisibility: .visible, presenting: pendingTrash
        ) { batch in
            Button(String(localized: "移到废纸篓"), role: .destructive) {
                Task {
                    // 只有真的处理过的那批才从勾选里去掉；正在检查时什么都没动，勾选保留并说明原因。
                    if await sessions.trash(batch) {
                        selection.subtract(batch.ids)
                        busyNotice = nil
                    } else if sessions.isScanning || sessions.isCleaning {
                        busyNotice = CleanupBusyNotice.text
                    }
                }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: { batch in
            Text(Self.confirmationMessage(batch))
        }
    }

    // MARK: 顶部

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(presentAgents) { agent in
                            let items = report.sessions.filter { $0.agent == agent }
                            summaryChip(agent.displayName,
                                        detail: String(localized: "\(items.count) 个 · \(FileInspection.formatBytes(report.size(of: agent)))"))
                        }
                    }
                }
            }
            HStack(spacing: 10) {
                Picker(String(localized: "来源"), selection: $agentFilter) {
                    Text("全部来源").tag(AgentKind?.none)
                    ForEach(presentAgents) { Text(verbatim: $0.displayName).tag(AgentKind?.some($0)) }
                }
                .labelsHidden()
                .fixedSize()
                Picker(String(localized: "排序方式"), selection: $sortByRecent) {
                    Text("按大小").tag(false)
                    Text("按最近使用").tag(true)
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
                Button(String(localized: "勾选 30 天没用过的")) {
                    let now = Date()
                    let idle = report.idle(for: Self.idleInterval, now: now, agent: agentFilter, matching: searchQuery)
                    selection.formUnion(idle.map(\.id))
                }
                .buttonStyle(.borderless)
                .font(.callout)
            }
            TextField("搜索会话标题、项目或路径", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .disabled(report.sessions.isEmpty)
            if sessions.isScanning && hasCompletedScan {
                scanProgress
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var scanProgress: some View {
        if let progress = sessions.scanProgress {
            ProgressView(value: Double(progress.checked), total: Double(progress.total)) {
                Text("已检查 \(progress.checked) / \(progress.total) 个会话")
                    .font(.caption)
                    .monospacedDigit()
            }
            .frame(maxWidth: 280)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func summaryChip(_ title: String, detail: String) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: title).font(.callout.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(TidyPalette.accent.opacity(0.1), in: Capsule())
    }

    // MARK: 列表

    private var list: some View {
        List {
            ForEach(visible) { session in
                row(session)
            }
            if searchQuery.isEmpty && !report.databases.isEmpty {
                Section {
                    ForEach(report.databases) { database in
                        HStack(spacing: 10) {
                            Image(systemName: "lock.fill").foregroundStyle(.secondary).frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: database.name)
                                Text(verbatim: "~/" + database.homeRelativePath)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Text(FileInspection.formatBytes(database.size))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("存在数据库里的会话（只列出，不清理）")
                            .font(.callout.weight(.semibold))
                        Text("这些助手把所有会话放在一个数据库里，没法只删其中几个；整个删掉会丢掉全部记录。请在各自的 App 里删除。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .tidyAnimation(value: report.sessions.map(\.id))
    }

    private func row(_ session: AgentSession) -> some View {
        let isExpanded = expanded.contains(session.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Toggle(isOn: Binding(
                    get: { !session.isUnselectable && selection.contains(session.id) },
                    set: { on in if on { selection.insert(session.id) } else { selection.remove(session.id) } }
                )) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(session.isUnselectable)
                .accessibilityLabel(String(localized: "选择 \(session.displayTitle ?? session.sessionID)"))
                .accessibilityHint(Text(verbatim: "~/" + session.mainPath))

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: session.displayTitle ?? String(localized: "（没有提问）"))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(Self.subtitle(session))
                        .font(.caption)
                        .foregroundStyle(session.isUnselectable ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(Self.counts(session))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if let brainSize = session.brainSize {
                        Text("包含会话文件夹 \(FileInspection.formatBytes(brainSize))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if session.excludedWorktreePaths?.isEmpty == false {
                        Text("这个会话的文件夹里包含 git 工作树，未包含在清理里。")
                            .font(.caption)
                            .foregroundStyle(TidyPalette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if session.uncheckedExtraPaths?.isEmpty == false {
                        Text("这些附件文件夹没能完整检查（太大，或没能确认里面有没有 git 工作树）：不会清理，会留在原处。")
                            .font(.caption)
                            .foregroundStyle(TidyPalette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if session.agent == .codex {
                        Text("Codex 还会在历史数据库里保留一份对话副本，清理会话不会移除它。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(FileInspection.formatBytes(session.size))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button {
                        withAnimation(TidyMotion.gentle) {
                            if isExpanded { expanded.remove(session.id) } else { expanded.insert(session.id) }
                        }
                    } label: {
                        Label(isExpanded ? String(localized: "收起") : String(localized: "聊了什么"),
                              systemImage: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Self.summaryToggleLabel(title: session.displayTitle ?? session.sessionID, isExpanded: isExpanded))
                    .accessibilityValue(Self.summaryToggleValue(isExpanded: isExpanded))
                }
            }
            if isExpanded { detail(session).transition(TidyMotion.slideIn(reduceMotion: reduceMotion)) }
        }
        .padding(.vertical, 4)
        .opacity(session.isUnselectable ? 0.6 : 1)
    }

    private func detail(_ session: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "~/" + session.mainPath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if !session.extraPaths.isEmpty {
                Text("会一起移到废纸篓的附件：")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(session.extraPaths, id: \.self) { path in
                    HStack(spacing: 8) {
                        Text(verbatim: "~/" + path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if let size = session.extraSizes?[path] {
                            Text(FileInspection.formatBytes(size))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            if let excluded = session.excludedWorktreePaths, !excluded.isEmpty {
                Text("这个会话的文件夹里包含 git 工作树，未包含在清理里。")
                    .font(.caption)
                    .foregroundStyle(TidyPalette.warning)
                ForEach(excluded, id: \.self) { path in
                    Text(verbatim: "~/" + path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if let unchecked = session.uncheckedExtraPaths, !unchecked.isEmpty {
                Text("这些附件文件夹没能完整检查（太大，或没能确认里面有没有 git 工作树）：不会清理，会留在原处。")
                    .font(.caption)
                    .foregroundStyle(TidyPalette.warning)
                ForEach(unchecked, id: \.self) { path in
                    Text(verbatim: "~/" + path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if !session.sharedPaths.isEmpty {
                Text("多个会话共用的附件会留在原处。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(session.sharedPaths, id: \.self) { path in
                    Text(verbatim: "~/" + path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if session.isCompressed {
                Text("Codex 把这个会话压缩存档了（.jsonl.zst），Tidy Mac 读不出里面聊了什么。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if session.agent == .grok && !session.stats.countsKnown {
                Text("没有找到或读不了对话记录文件，看不到提问内容。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if session.stats.firstPrompts.isEmpty {
                Text("这个会话里没有你的提问。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(session.stats.firstPrompts.enumerated()), id: \.offset) { _, prompt in
                Label { Text(verbatim: prompt) } icon: { Image(systemName: "person.crop.circle") }
                    .font(.caption)
            }
            if let last = session.stats.lastPrompt, session.stats.prompts > session.stats.firstPrompts.count {
                Text("…最后一条：")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Label { Text(verbatim: last) } icon: { Image(systemName: "person.crop.circle") }
                    .font(.caption)
            }
            HStack(spacing: 12) {
                if let started = session.stats.startedAt {
                    Text("开始于 \(started.formatted(date: .abbreviated, time: .shortened))")
                }
                if let directory = session.stats.workingDirectory {
                    Text(verbatim: directory).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button(String(localized: "在 Finder 中显示")) {
                    let url = BookmarkDevRootAccess.realHome.appendingPathComponent(session.mainPath)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .buttonStyle(.borderless)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .padding(.leading, 28)
    }

    // MARK: 底部

    private var actionBar: some View {
        HStack(spacing: 10) {
            Text(effectiveSelection.isEmpty
                 ? String(localized: "未选择会话")
                 : String(localized: "已选择 \(effectiveSelection.count) 个 · \(FileInspection.formatBytes(selectedSize))"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .tidyNumeric(effectiveSelection.count)
            Spacer()
            if !effectiveSelection.isEmpty {
                Button(String(localized: "全不选")) { selection.removeAll() }
                    .buttonStyle(.borderless)
            }
            Button("清理记录") {
                sessions.refreshHistory()
                showingHistory = true
            }
            if sessions.isScanning {
                Button("取消扫描") { sessions.cancelScan() }
                    .disabled(sessions.isCancellingScan)
            } else {
                Button(hasCompletedScan ? String(localized: "重新检查") : String(localized: "扫描")) {
                    Task { await sessions.scan() }
                }
                    .disabled(sessions.isCleaning || !overview.dev.hasHomeAccess)
            }
            Button(String(localized: "移到废纸篓…")) {
                pendingTrash = AgentSessionTrashSelection(
                    report: report, selectedIDs: selection, agent: agentFilter, matching: searchQuery
                )
            }
                .buttonStyle(.borderedProminent)
                .disabled(effectiveSelection.isEmpty || sessions.isCleaning || sessions.isScanning)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: 文案

    static func summaryToggleLabel(title: String, isExpanded: Bool) -> String {
        isExpanded
            ? String(localized: "收起 \(title) 的对话摘要")
            : String(localized: "展开 \(title) 的对话摘要")
    }

    static func summaryToggleValue(isExpanded: Bool) -> String {
        isExpanded ? String(localized: "已展开") : String(localized: "已收起")
    }

    static func subtitle(_ session: AgentSession) -> String {
        if session.hasContinuingSession {
            return String(localized: "\(session.agent.displayName) · 另一个会话接着它继续，不能选")
        }
        if session.isActive {
            return String(localized: "\(session.agent.displayName) · 正在进行，不能选")
        }
        let when = session.lastActiveAt.formatted(.relative(presentation: .named))
        if let project = session.projectName {
            return String(localized: "\(session.agent.displayName) · \(project) · 最后使用 \(when)")
        }
        return String(localized: "\(session.agent.displayName) · 最后使用 \(when)")
    }

    static func confirmationMessage(_ batch: AgentSessionTrashSelection) -> String {
        var sentences = [String(localized: "标题和用量会留在清理记录里。会话文件还在废纸篓且原位置可用时，可以从清理记录恢复。")]
        if batch.brainSize > 0 {
            sentences.append(String(localized: "其中包含会话文件夹 \(FileInspection.formatBytes(batch.brainSize))。"))
        }
        if batch.includesCodex {
            sentences.append(String(localized: "Codex 还会在历史数据库里保留一份对话副本，清理会话不会移除它。"))
        }
        return LocalizedText.sentences(sentences)
    }

    static func counts(_ session: AgentSession) -> String {
        if session.isCompressed { return String(localized: "已压缩，看不到内容") }
        let stats = session.stats
        guard stats.countsKnown else {
            return session.agent == .grok
                ? String(localized: "读不出提问和回复数")
                : String(localized: "存在数据库里，读不出提问和用量")
        }
        let tokens = stats.tokens.formatted(.number.notation(.compactName))
        return String(localized: "提问 \(stats.prompts) · 回复 \(stats.replies) · \(tokens) tokens")
    }

    private func resultText(_ result: (moved: Int, freed: Int64, partial: Int, skipped: Int)) -> String {
        var sentences: [String] = []
        if result.moved > 0 {
            sentences.append(String(localized: "已把 \(result.moved) 个会话（\(FileInspection.formatBytes(result.freed))）移到废纸篓，清空废纸篓后腾出空间。"))
        }
        if result.partial > 0 {
            sentences.append(String(localized: "有 \(result.partial) 个会话只移走了部分文件，请查看清理记录。"))
        }
        if result.skipped > 0 {
            sentences.append(String(localized: "有 \(result.skipped) 个会话没有移动。"))
        }
        return LocalizedText.sentences(sentences)
    }
}

/// 保存的清理记录可直接查看，无需再次访问个人文件夹。
struct AgentSessionHistoryView: View {
    let entries: [AgentSessionLogEntry]
    var issue: String? = nil
    var onRetry: () -> Void = {}
    var restoreNotice: String? = nil
    var canRestore = false
    var onRestore: ((UUID) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("清理记录", systemImage: "clock.arrow.circlepath")
                    .font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()

            if let issue {
                HStack {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(TidyPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("重试", action: onRetry)
                }
                .padding(12)
            }

            if let restoreNotice {
                Text(restoreNotice)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }

            if entries.isEmpty {
                if issue == nil {
                    ContentUnavailableView("还没有清理记录", systemImage: "clock")
                        .frame(maxHeight: .infinity)
                } else {
                    Spacer()
                }
            } else {
                TextField("搜索清理记录", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .padding(12)
                let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                let matches = entries.filter { $0.matches(query) }
                if matches.isEmpty {
                    ContentUnavailableView {
                        Label("没有匹配的记录", systemImage: "magnifyingglass")
                    } actions: {
                        Button("显示全部") { searchText = "" }
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { entry in
                                historyRow(entry)
                                if entry.id != matches.last?.id { Divider() }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 400)
        .tidyAppearance()
    }

    private func historyRow(_ entry: AgentSessionLogEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: entry.title ?? entry.sessionID)
                    .font(.callout.weight(.medium))
                    .textSelection(.enabled)
                Text(verbatim: [entry.agent.displayName, entry.project].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
                if entry.wasPartial == true {
                    HStack(spacing: 6) {
                        Text("部分移到废纸篓")
                        Text(FileInspection.formatBytes(entry.size))
                            .monospacedDigit()
                    }
                    .foregroundStyle(TidyPalette.warning)
                }
                if let paths = entry.unmovedPaths, !paths.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("本次未移走的文件")
                            .fontWeight(.medium)
                        ForEach(paths, id: \.self) { path in
                            Text(verbatim: "~/" + path)
                                .font(.caption.monospaced())
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 3)
                }
                if entry.hasUsage {
                    let tokens = entry.tokens.formatted(.number.notation(.compactName))
                    Text("提问 \(entry.prompts) · 回复 \(entry.replies) · \(tokens) tokens")
                        .monospacedDigit()
                } else {
                    Text("未记录用量")
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 5) {
                Text(entry.at, format: .dateTime.year().month().day().hour().minute())
                    .foregroundStyle(.secondary)
                if let restored = entry.restoredPaths, !restored.isEmpty {
                    Text("已恢复 \(restored.count) 项。")
                        .foregroundStyle(.secondary)
                }
                if !entry.itemsToRestore.isEmpty, let onRestore {
                    Button("恢复") { onRestore(entry.id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canRestore)
                        .accessibilityLabel("恢复 \(entry.title ?? entry.sessionID)")
                        .accessibilityHint("移回原位置；有同名文件时不会覆盖")
                }
            }
        }
        .font(.caption)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }
}
