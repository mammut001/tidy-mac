import AppKit
import SwiftUI

/// 「清理」窗口：列出可以移到废纸篓的文件，按理由分组，勾选后确认才移动。
///
/// 只移到废纸篓（可以在「整理记录」里恢复）；确认后会再核对一遍，期间被改过的文件不动。
struct CleanupWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(CleanupOverviewModel.self) private var overview: CleanupOverviewModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 用户改过的勾选；没改过时一律不勾（每次重新检查后回到不勾）。
    @State private var chosen: Set<String>?
    /// 从概览「去处理」过来的那个文件：高亮、勾上（是你点的）。
    @State private var focusedID: String?
    /// 进页面时这一页还没有结果：等第一次结果出来再勾一次；用户中途动过勾选就作废。
    @State private var focusPending = CleanupFocusPending()
    @State private var pendingCleanup: AppModel.CleanupConfirmation?
    /// 确认后到核对、移动结束前的进行中状态：覆盖核对阶段，避免重复点击。
    @State private var isCleaning = false
    /// 上一次报告的候选（重新扫描后据此判断哪些项没被改过、勾选可以保留）。
    @State private var previousCandidates: [CleanupCandidate] = []

    private var confirming: Binding<Bool> {
        Binding(get: { pendingCleanup != nil }, set: { if !$0 { pendingCleanup = nil } })
    }
    @State private var notice: String?
    @State private var localSection: CleanupScope
    /// 嵌在主窗口里时由侧边栏决定显示哪一页，不再显示顶部的分段选择。
    private let externalSection: Binding<CleanupScope>?

    private var section: CleanupScope {
        get { externalSection?.wrappedValue ?? localSection }
        nonmutating set {
            if let externalSection { externalSection.wrappedValue = newValue } else { localSection = newValue }
        }
    }

    init(initialScope: CleanupScope = .overview) {
        _localSection = State(initialValue: initialScope)
        externalSection = nil
    }

    /// 嵌在主窗口里：页由侧边栏切换。
    init(section: Binding<CleanupScope>) {
        _localSection = State(initialValue: section.wrappedValue)
        externalSection = section
    }

    static func title(for scope: CleanupScope) -> String {
        switch scope {
        case .overview: String(localized: "概览")
        case .downloads: String(localized: "下载目录")
        case .developer: String(localized: "开发者空间")
        case .aiSessions: String(localized: "AI 会话")
        case .worktrees: String(localized: "Git 工作树")
        case .simulators: String(localized: "模拟器")
        case .buildArtifacts: String(localized: "项目构建产物")
        case .tempFiles: String(localized: "临时文件")
        }
    }

    static func symbol(for scope: CleanupScope) -> String {
        switch scope {
        case .overview: "chart.pie"
        case .downloads: "arrow.down.circle"
        case .developer: "hammer"
        case .aiSessions: "bubble.left.and.text.bubble.right"
        case .worktrees: "arrow.triangle.branch"
        case .simulators: "iphone"
        case .buildArtifacts: "shippingbox"
        case .tempFiles: "clock.arrow.circlepath"
        }
    }

    /// 每一页一个强调色：侧栏、页头和卡片都靠它把「这是哪一类」一眼分出来。
    static func tint(for scope: CleanupScope) -> Color {
        switch scope {
        case .overview: TidyPalette.accent
        case .downloads: TidyPalette.sky
        case .developer: TidyPalette.coral
        case .aiSessions: TidyPalette.lavender
        case .worktrees: TidyPalette.lime
        case .simulators: TidyPalette.amber
        case .buildArtifacts: TidyPalette.rose
        case .tempFiles: TidyPalette.mint
        }
    }

    enum CleanupScope: Hashable, CaseIterable { case overview, downloads, developer, simulators, buildArtifacts, aiSessions, worktrees, tempFiles }

    private var subtitle: String { Self.subtitle(for: section) }

    static func subtitle(for scope: CleanupScope) -> String {
        switch scope {
        case .overview: String(localized: "磁盘用了多少、空间都在哪、现在能腾出多少。打开就自动检查，检查只读；建议项要你确认后才移到废纸篓。")
        case .downloads: String(localized: "找出可以移到废纸篓的文件。只移到废纸篓；废纸篓没清空、原位置没被占用时，可以在「整理记录」里恢复。")
        case .developer: String(localized: "Xcode、包管理器和 AI 工具留下的缓存。只处理目录表里写明的位置。可以移到废纸篓，也可以直接删除（直接删除不能恢复）；每次动手前都会先确认。")
        case .aiSessions: String(localized: "Claude Code、Codex、Grok、Antigravity 等 AI 助手留在本机的对话记录。看清每个会话聊了什么、聊了多少，由你决定移走哪些。")
        case .worktrees: String(localized: "AI 助手和并行开发留下的 git 工作树。只清理已经合并、没有改动的，由 git 在终端里核对。")
        case .simulators: String(localized: "Xcode 的模拟器、测试副本和系统版本。看清每台占多少、分别是什么；可以只清缓存和日志，也可以抹掉内容或整台删掉。")
        case .buildArtifacts: String(localized: "git 项目和 AI 助手工作树里的依赖和编译输出（target、node_modules、.next…）。删掉不丢代码，下次构建会重新生成。")
        case .tempFiles: String(localized: "/tmp 和系统临时文件夹里，AI 助手、构建脚本和 App 更新留下的临时文件。")
        }
    }

    private var report: CleanupReport { model.cleanupReport }

    /// 默认零选中：规则只给建议，删什么由你勾。点「全选建议项」才按规则勾上。
    private var selection: Set<String> {
        get { chosen ?? [] }
        nonmutating set {
            // 用户自己动了勾选：「去处理」还没兑现的补勾作废，绝不能把他取消的又勾回来。
            focusPending.cancel()
            chosen = newValue
        }
    }
    /// 下载目录清理页页头徽章：只统计建议项，与菜单栏面板共用 `CleanupReport.suggestedSummary`。
    static func headerBadge(for report: CleanupReport) -> String? {
        guard let summary = report.suggestedSummary else { return nil }
        return String(localized: "建议项 \(summary.count) 个 · \(FileInspection.formatBytes(summary.size))")
    }

    private var isBusyCleaning: Bool { isCleaning || model.isExecuting }

    private var selectionSummary: CleanupMoveSummary { report.moveSummary(of: selection) }
    var body: some View {
        VStack(spacing: 0) {
            TidyPageHeader(
                title: externalSection == nil ? String(localized: "清理") : Self.title(for: section),
                subtitle: subtitle,
                systemImage: externalSection == nil ? "wand.and.sparkles" : Self.symbol(for: section),
                tint: externalSection == nil ? TidyPalette.accent : Self.tint(for: section),
                badge: section == .downloads ? Self.headerBadge(for: report) : nil
            )
            if externalSection == nil {
                Picker(String(localized: "清理范围"), selection: Binding(get: { section }, set: { value in withAnimation(TidyMotion.gentle) { section = value } })) {
                    ForEach(CleanupScope.allCases, id: \.self) { scope in
                        Text(Self.title(for: scope)).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 420)
                .padding(.bottom, 10)
            }
            Divider()
            switch section {
            case .overview:
                CleanupOverviewView { scope in
                    withAnimation(TidyMotion.gentle) { section = scope }
                }
                .transition(.opacity)
            case .developer:
                DeveloperCleanupView(openScope: { scope in
                    withAnimation(TidyMotion.gentle) { section = scope }
                })
                    .transition(.opacity)
            case .aiSessions:
                AgentSessionsView()
                    .transition(.opacity)
            case .worktrees:
                WorktreesView()
                    .transition(.opacity)
            case .simulators:
                SimulatorsView()
                    .transition(.opacity)
            case .buildArtifacts:
                ProjectArtifactsView()
                    .transition(.opacity)
            case .tempFiles:
                TempFilesView()
                    .transition(.opacity)
            case .downloads:
                downloadsBody
                    .task(id: model.cleanupScopeKey) { await rescan() }
                    .transition(.opacity)
            }
        }
        .tidyAnimation(value: notice)
        .frame(minWidth: 640, minHeight: 520)
        .tidyAppearance()
        .onChange(of: report) {
            pendingCleanup = nil
            resetSelectionAfterScan()
        }
        .confirmationDialog(confirmTitle, isPresented: confirming, titleVisibility: .visible, presenting: pendingCleanup) { batch in
            Button(String(localized: "移到废纸篓"), role: .destructive) { runCleanup(batch) }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: { batch in
            Text(confirmMessage(sensitiveCount: batch.sensitiveCount, pairedCopyCount: batch.pairedCopyCount))
        }
    }

    private var downloadsBody: some View {
        VStack(spacing: 0) {
            OperationBanner()
            if let notice {
                Label(notice, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            }
            content
            Divider()
            actionBar
        }
    }

    // MARK: 内容

    @ViewBuilder private var content: some View {
        switch model.cleanupPageState {
        case .noGrant:
            ContentUnavailableView {
                Label(String(localized: "还没有选择目录"), systemImage: "folder.badge.questionmark")
            } description: {
                Text("选择一个目录后，这里会列出可以清理的文件。")
            } actions: {
                Button(String(localized: "选择目录")) { DirectoryPicker.present(for: model) }
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxHeight: .infinity)
        case .grantUnavailable:
            ContentUnavailableView {
                Label(String(localized: "目录授权已失效"), systemImage: "exclamationmark.triangle")
            } description: {
                Text("无法访问该目录，请重新授权后再整理。")
            } actions: {
                Button(String(localized: "重新授权")) { DirectoryPicker.reauthorize(for: model) }
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxHeight: .infinity)
        case .scanning:
            VStack(spacing: 10) {
                ProgressView()
                Text("正在检查…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .scanFailed:
            ContentUnavailableView {
                Label(String(localized: "没能检查目录"), systemImage: "exclamationmark.triangle")
            } description: {
                Text("读取不到这个目录，所以不知道有没有可以清理的文件。请确认目录仍然可以访问，再重新检查。")
            } actions: {
                Button(String(localized: "重新检查")) { Task { await rescan() } }
                    .disabled(model.isScanningCleanup || model.isExecuting)
            }
            .frame(maxHeight: .infinity)
        case .notScanned:
            ContentUnavailableView {
                Label(String(localized: "还没有检查这个目录"), systemImage: "magnifyingglass")
            } description: {
                Text("点「重新检查」，看看有哪些文件可以清理。")
            } actions: {
                Button(String(localized: "重新检查")) { Task { await rescan() } }
                    .disabled(model.isScanningCleanup || model.isExecuting)
            }
            .frame(maxHeight: .infinity)
        case .clean:
            ContentUnavailableView(
                String(localized: "没有需要清理的文件"),
                systemImage: "checkmark.seal",
                description: Text("没有发现重复的副本、已装好的安装包、已解压的压缩包或下载残余。")
            )
            .frame(maxHeight: .infinity)
        case .hasCandidates:
            ScrollViewReader { proxy in
            List {
                ForEach(report.groups, id: \.group) { entry in
                    Section {
                        ForEach(entry.items) { candidate in
                            row(candidate)
                                .transition(TidyMotion.row(reduceMotion: reduceMotion))
                        }
                    } header: {
                        groupHeader(entry.group, items: entry.items)
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .tidyAnimation(value: report.candidates.map(\.id))
            .onCleanupFocus(.downloads) { id in
                focusedID = id
                if report.candidates.contains(where: { $0.id == id }) {
                    chosen = [id]
                } else if report.scannedAt == .distantPast {
                    // 这一页还没有结果：等第一次结果出来再勾一次；用户中途动过勾选就作废。
                    focusPending.request(id)
                }
                scrollToCleanupFocus(id, with: proxy)
            }
            }
        }
    }

    /// 检查完保留还能选的勾选（还在列表里、文件没被改过），和别的页一致：
    /// 手动勾的、以及「去处理」带来的那一项都不白勾；已经不在列表里的由界面过滤掉。
    private func resetSelectionAfterScan() {
        defer { previousCandidates = report.candidates }
        if let id = focusPending.consume(selectable: Set(report.candidates.map(\.id))) {
            chosen = [id]
            return
        }
        guard let current = chosen else { return }
        guard !previousCandidates.isEmpty else {
            // 这一页第一次出结果：没有上一次可比，只去掉已经不在列表里的。
            chosen = RescanSelectionPolicy.selectionAfterRescan(current, selectable: Set(report.candidates.map(\.id)))
            return
        }
        chosen = RescanSelectionPolicy.selectionAfterRescan(current, previous: previousCandidates, current: report.candidates,
                                                           id: \.id, version: \.version)
    }

    private func groupHeader(_ group: CleanupCandidate.Group, items: [CleanupCandidate]) -> some View {
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        let ids = Set(items.map(\.id))
        let allSelected = ids.isSubset(of: selection)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: Self.symbol(for: group))
                    .foregroundStyle(group == .sensitive ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                Text(Self.title(for: group))
                    .font(.callout.weight(.semibold))
                Text(String(localized: "\(items.count) 个 · \(FileInspection.formatBytes(total))"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button(allSelected ? String(localized: "全不选") : String(localized: "全选")) {
                    if allSelected { selection.subtract(ids) } else { selection.formUnion(ids) }
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            Text(Self.explanation(for: group))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    private func row(_ candidate: CleanupCandidate) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { selection.contains(candidate.id) },
                set: { if $0 { selection.insert(candidate.id) } else { selection.remove(candidate.id) } }
            )) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .accessibilityLabel(String(localized: "选择 \(candidate.displayName)"))

            Image(nsImage: FileIcon.image(forFileName: candidate.displayName))
                .resizable()
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                let detail = Self.detail(for: candidate, keeperIsAlsoListed: report.keeperIsAlsoListed(candidate))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(detail)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            Text(FileInspection.formatBytes(candidate.size))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Button {
                reveal(candidate.relativePath)
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "在 Finder 中显示"))
            .accessibilityLabel(String(localized: "在 Finder 中显示 \(candidate.displayName)"))
        }
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(focusedID == candidate.id ? TidyPalette.accent.opacity(0.12) : Color.clear))
    }

    // MARK: 底部

    private var actionBar: some View {
        // 禁用条件与测试共用同一份判断，避免界面另写一遍、测试测不到真实按钮。
        let disabled = Self.actionBarButtonsDisabled(
            grantStatus: model.grant?.status,
            isScanning: model.isScanningCleanup,
            isCleaning: isCleaning,
            isExecuting: model.isExecuting,
            hasSelection: !selection.isEmpty,
            hasPreselected: !report.preselectedIDs.isEmpty,
            hasStorageIssue: model.storageIssue != nil
        )
        return HStack(spacing: 10) {
            if let issue = model.storageIssue {
                Label(issue, systemImage: "externaldrive.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            if isBusyCleaning {
                Self.cleaningProgressLabel
            } else {
                Text(selection.isEmpty
                     ? String(localized: "未选择文件")
                     : String(localized: "已选择 \(selectionSummary.movingCount) 个 · \(FileInspection.formatBytes(selectionSummary.movingSize))"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .tidyNumeric(selectionSummary.movingCount)
                if selectionSummary.pairedCopyCount > 0 {
                    Text(String(localized: "另有 \(selectionSummary.pairedCopyCount) 个副本不会移动（原件已选中）"))
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button(String(localized: "全选建议项")) { selection = report.preselectedIDs }
                .disabled(disabled.selectSuggested)
            Button(String(localized: "重新检查")) { Task { await rescan() } }
                .disabled(disabled.rescan)
            Button(String(localized: "移到废纸篓…")) {
                prepareCleanup()
            }
                .buttonStyle(.borderedProminent)
                .disabled(disabled.trash)
        }
        .controlSize(.regular)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var confirmTitle: String {
        String(localized: "把 \(pendingCleanup?.count ?? 0) 个文件（\(FileInspection.formatBytes(pendingCleanup?.size ?? 0))）移到废纸篓？")
    }

    private func confirmMessage(sensitiveCount: Int, pairedCopyCount: Int) -> String {
        var sentences = [String(localized: "移动前会再核对一遍，期间被改过的文件不会移动。文件会移到废纸篓；废纸篓没清空、原位置没被占用时，可以在「整理记录」里恢复。")]
        if pairedCopyCount > 0 {
            sentences.append(String(localized: "其中 \(pairedCopyCount) 个副本和它的原件同时被选中，只会移动原件，副本留在原处。"))
        }
        if sensitiveCount > 0 {
            sentences.append(String(localized: "其中 \(sensitiveCount) 个可能含敏感信息，请确认不再需要。"))
        }
        return LocalizedText.sentences(sentences)
    }

    // MARK: 动作

    private func rescan() async {
        notice = nil
        await model.scanForCleanup()
        // 勾选由 onChange(of: report) 按「还在列表里、没被改过」保留；这里不能再清掉，
        // 否则刚勾的（以及「去处理」带来的那一项）都会在扫描结束时消失。
    }

    /// 点「移到废纸篓…」：准备失败时说明原因，不能点了没反应。
    private func prepareCleanup() {
        do {
            notice = nil
            pendingCleanup = try model.prepareCleanup(ids: selection)
        } catch {
            notice = model.storageIssue
                ?? (model.grant?.status == .active
                    ? String(localized: "清理列表已经变化，请重新检查后再选择。")
                    : String(localized: "无法访问该目录，请重新授权后再整理。"))
        }
    }

    static var cleaningProgressLabel: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("正在核对并移动…")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// 底部栏按钮是否应禁用（拆出来方便测试）。
    static func actionBarButtonsDisabled(
        grantStatus: GrantStatus?,
        isScanning: Bool,
        isCleaning: Bool,
        isExecuting: Bool,
        hasSelection: Bool,
        hasPreselected: Bool,
        hasStorageIssue: Bool
    ) -> (selectSuggested: Bool, rescan: Bool, trash: Bool) {
        let busy = isCleaning || isExecuting
        return (
            selectSuggested: isScanning || busy || !hasPreselected,
            rescan: grantStatus != .active || isScanning || busy,
            trash: !hasSelection || isScanning || busy || hasStorageIssue
        )
    }

    /// 下载目录清理完成后的结果文案：带上大小，并写明清空废纸篓后才腾出空间。
    /// 纯计算，标成 `nonisolated` 让测试可以在非主线程调用。
    nonisolated static func trashResultText(for outcome: ExecutionOutcome) -> String? {
        guard outcome.plan.action == .trash, !outcome.abortedByLoggingFailure else { return nil }
        let succeededItems = outcome.plan.items.filter { $0.status == .succeeded }
        let succeeded = succeededItems.count
        guard succeeded > 0 else { return nil }
        let movedSize = succeededItems.reduce(Int64(0)) { $0 + $1.expectedVersion.size }
        let skipped = outcome.plan.skippedCount + outcome.plan.failedCount
        let pending = outcome.plan.pendingReconciliationCount
        var sentences = [
            String(localized: "已把 \(succeeded) 项（\(FileInspection.formatBytes(movedSize))）移到废纸篓，清空废纸篓后腾出空间。")
        ]
        if skipped > 0 {
            sentences.append(String(localized: "\(skipped) 项被跳过或失败。"))
        }
        if pending > 0 {
            sentences.append(String(localized: "\(pending) 项待核对"))
        }
        return LocalizedText.sentences(sentences)
    }

    private func runCleanup(_ confirmation: AppModel.CleanupConfirmation) {
        guard !isCleaning else { return }
        isCleaning = true
        focusedID = nil
        Task {
            defer { isCleaning = false }
            do {
                let (plan, dropped) = try await model.makeCleanupPlan(confirmation)
                // 副本和它的原件同时选中：只移动原件，副本留下，不算「发生了变化」。
                let pairedCopies = confirmation.pairedCopyIDs
                let changed = dropped.filter { !pairedCopies.contains($0.id) }
                let paired = dropped.count - changed.count
                var sentences: [String] = []
                if !changed.isEmpty {
                    sentences.append(String(localized: "有 \(changed.count) 个文件在确认后发生了变化，没有移动。"))
                }
                if paired > 0 {
                    sentences.append(String(localized: "有 \(paired) 个副本和它的原件同时被选中，只移动了原件，副本留在原处。"))
                }
                notice = sentences.isEmpty ? nil : LocalizedText.sentences(sentences)
                if let outcome = await model.execute(plan) {
                    if let resultText = Self.trashResultText(for: outcome) {
                        let hasWarning = outcome.plan.skippedCount + outcome.plan.failedCount
                            + outcome.plan.pendingReconciliationCount > 0
                        model.banner = AppModel.Banner(level: hasWarning ? .warning : .info, text: resultText)
                    }
                    overview?.refreshPendingTrash()
                }
            } catch AppModel.CleanupPlanError.nothingLeftAfterVerification {
                notice = String(localized: "选中的文件都在确认后发生了变化，没有移动任何文件。")
            } catch {
                notice = String(localized: "暂时无法清理：请确认目录仍可访问。")
            }
            await model.scanForCleanup()
            chosen = nil
        }
    }

    private func reveal(_ relativePath: String) {
        guard let root = model.accessibleRootURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(relativePath)])
    }

    // MARK: 文案

    static func title(for group: CleanupCandidate.Group) -> String {
        switch group {
        case .duplicates: String(localized: "重复的副本")
        case .installers: String(localized: "安装包")
        case .extractedArchives: String(localized: "已解压的压缩包")
        case .incompleteDownloads: String(localized: "下载残余")
        case .emptyFiles: String(localized: "空文件")
        case .largeAndOld: String(localized: "又大又久的文件")
        case .sensitive: String(localized: "可能含敏感信息")
        }
    }

    static func explanation(for group: CleanupCandidate.Group) -> String {
        switch group {
        case .duplicates: String(localized: "与另一个文件内容逐字节相同；保留原名的那份。")
        case .installers: String(localized: "对应 App 已经装好的安装包是建议项；其他的请先确认还需不需要。")
        case .extractedArchives: String(localized: "旁边的同名文件夹里已经有压缩包的全部内容。")
        case .incompleteDownloads: String(localized: "中断的下载留下的不完整文件。")
        case .emptyFiles: String(localized: "0 字节，没有任何内容。")
        case .largeAndOld: String(localized: "超过 500 MB、3 个月没有改动。只列出，不算建议项。")
        case .sensitive: String(localized: "文件名或内容像证件、私钥或财务材料（只在本机判断）。永远不会算进建议项，建议移进安全箱或确认后再删。")
        }
    }

    static func symbol(for group: CleanupCandidate.Group) -> String {
        switch group {
        case .duplicates: "doc.on.doc"
        case .installers: "shippingbox"
        case .extractedArchives: "archivebox"
        case .incompleteDownloads: "arrow.down.circle.dotted"
        case .emptyFiles: "doc"
        case .largeAndOld: "externaldrive"
        case .sensitive: "lock.shield"
        }
    }

    static func detail(for candidate: CleanupCandidate, keeperIsAlsoListed: Bool = false) -> String {
        let modified = candidate.version.modifiedAt.formatted(date: .abbreviated, time: .omitted)
        switch candidate.reason {
        case .duplicate(let keeper):
            if keeperIsAlsoListed {
                return String(localized: "与「\(keeper)」内容相同；原件也在列表里，两个同时选中只会移动原件")
            }
            return String(localized: "与「\(keeper)」内容相同")
        case .installer(let app?):
            return String(localized: "\(app) 已安装")
        case .installer(nil):
            return String(localized: "没有找到对应的已安装 App")
        case .extractedArchive(let folder):
            return String(localized: "已解压到「\(folder)」")
        case .incompleteDownload:
            return String(localized: "中断的下载，最后改动于 \(modified)")
        case .emptyFile:
            return String(localized: "0 字节")
        case .largeAndOld:
            return String(localized: "最后改动于 \(modified)")
        }
    }
}
