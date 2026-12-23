import AppKit
import SwiftUI

/// 清理结果、记录和空状态的显示规则：即使最后一项被清掉，结果和撤销入口也不能跟着消失。
struct CleanupListVisibility: Equatable, Sendable {
    let showEmptyState: Bool
    let showResult: Bool
    let showLog: Bool

    var usesListContainer: Bool { !showEmptyState || showResult || showLog }

    static func resolve(itemsEmpty: Bool, isScanning: Bool, hasResult: Bool, hasLog: Bool) -> CleanupListVisibility {
        CleanupListVisibility(
            showEmptyState: itemsEmpty && !isScanning,
            showResult: hasResult,
            showLog: hasLog
        )
    }
}

/// 终端命令后回到前台自动重查时，勾选怎么办：保留。
/// 已经不在列表里的 id 由各页的 selectable 过滤掉；用户在这期间新勾的（以及确认框里的数量和大小）不该被清掉。
enum RescanSelectionPolicy {
    static func selectionAfterRescan(_ selection: Set<String>, selectable: Set<String>) -> Set<String> {
        selection.intersection(selectable)
    }

    /// 重新扫描后要保留的勾选：还在列表里、文件没被改过的那些。
    /// 同一项的版本变了（文件被改过）就不再勾着：确认框里的数量和大小要对得上，移走前也会被核对掉。
    static func selectionAfterRescan<Item>(
        _ selection: Set<String>,
        previous: [Item],
        current: [Item],
        id: (Item) -> String,
        version: (Item) -> FileVersion
    ) -> Set<String> {
        var versions: [String: FileVersion] = [:]
        for item in previous { versions[id(item)] = version(item) }
        let stable = Set(current.filter { item in
            guard let old = versions[id(item)] else { return false }
            return old.matches(version(item))
        }.map(id))
        return selection.intersection(stable)
    }
}

/// 「去处理」带来的那一项：进页面时列表还没有结果就先记着，第一次结果出来后补勾一次。
/// 用户中途动过任何勾选就作废，绝不能把用户取消过的勾选又勾回来。
struct CleanupFocusPending: Equatable, Sendable {
    private(set) var itemID: String?

    /// 记下要补勾的那一项（覆盖之前没兑现的）。
    mutating func request(_ id: String) { itemID = id }

    /// 用户自己动了勾选：不再补勾。
    mutating func cancel() { itemID = nil }

    /// 结果出来了：这一项能选就返回它（只兑现一次）。
    mutating func consume(selectable: Set<String>) -> String? {
        guard let itemID else { return nil }
        self.itemID = nil
        return selectable.contains(itemID) ? itemID : nil
    }
}

/// 确认时那一页正在检查：什么都没动，要如实说出来（不能点了没反应）。
enum CleanupBusyNotice {
    static var text: String { String(localized: "正在检查，这次没有动任何东西，请稍后再试。") }
}

/// 「有几个文件夹没权限读」的说明（清理规则 3）：读不到不等于里面没有东西，
/// 空列表不能装作「这里没有构建产物／工作树」，否则用户会以为不用清理。
enum UnreadableFoldersNotice {
    /// 列表为空时该显示哪一种状态。
    enum EmptyState: Equatable {
        /// 有文件夹没权限读：说明是哪个，不能说「没有找到」。
        case unreadable(String)
        /// 真的没有东西：可以显示「没有找到…」。
        case nothingFound
    }

    static func text(_ folders: [String]) -> String? {
        guard !folders.isEmpty else { return nil }
        let paths = folders.map { "~/" + $0 }.formatted(.list(type: .and))
        return String(localized: "没有权限读取 \(paths)，结果不完整。请到「系统设置 › 隐私与安全性 › 文件与文件夹」里允许 Tidy Mac 访问。")
    }

    /// 列表为空时显示哪一种状态（两个清理页共用，免得有一页忘了）。
    static func emptyState(_ folders: [String]) -> EmptyState {
        text(folders).map(EmptyState.unreadable) ?? .nothingFound
    }
}

/// 清理里的「Git 工作树」：列出来由你勾选，删除交给终端里的 git（只删已进主分支、没改动的；
/// 你另外打开开关时，没进主分支但已推送到远程的也删）。
struct WorktreesView: View {
    @Environment(WorktreesModel.self) private var model
    @Environment(CleanupOverviewModel.self) private var overview
    @State private var selection: Set<String> = []
    @State private var confirming = false
    /// 没进主分支、但已推送到远程的也清理。默认关。
    @State private var includePushed = false
    /// 从概览「去处理」过来的那一个：高亮、勾上（是你点的）。
    @State private var focusedID: String?

    /// 一天内改动过的不能选：AI 助手、编辑器可能正在里面干活（清理脚本移除前还会再核对一次）。
    static let recentWindow: TimeInterval = WorktreeCleanupScript.recentWindow

    /// 能不能选：锁住的不能；一天内改动过的不能（文件夹已经不在的只剩登记，不受影响）。
    static func isSelectable(_ worktree: Worktree, now: Date = Date()) -> Bool { worktree.isSelectable(now: now) }

    static func isRecent(_ worktree: Worktree, now: Date = Date()) -> Bool { worktree.isRecent(now: now) }

    /// 「勾选一天没改过的」勾哪些：在个人文件夹外的工作树读不到最近改动（isRecent 永远是 false），
    /// 不能算「一天没改过」，留给手动勾；只剩登记的不受影响。
    static func bulkSelectableIDs(_ worktrees: [Worktree]) -> Set<String> {
        Set(worktrees.filter { !$0.isOutsideHome || $0.isMissing }.map(\.id))
    }

    private var selectable: [Worktree] { model.worktrees.filter { Self.isSelectable($0) } }
    private var effective: [Worktree] { selectable.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            if !overview.dev.hasHomeAccess {
                HomeAccessPrompt()
            } else if model.worktrees.isEmpty && (model.isScanning || model.scannedAt == .distantPast) {
                ScanningPlaceholder(text: String(localized: "正在找仓库里登记的工作树…"))
            } else if model.worktrees.isEmpty, let unreadable = UnreadableFoldersNotice.text(model.unreadableFolders) {
                // 规则 3：有文件夹没权限读，不能说「没有找到工作树」。
                List {
                    Label(unreadable, systemImage: "lock.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    if let note = model.note {
                        Label(note, systemImage: "terminal")
                            .font(.callout)
                            .foregroundStyle(.tint)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            } else if model.worktrees.isEmpty {
                let visibility = CleanupListVisibility.resolve(
                    itemsEmpty: true, isScanning: false, hasResult: model.note != nil, hasLog: false
                )
                if visibility.showResult, let note = model.note {
                    List {
                        Label(note, systemImage: "terminal")
                            .font(.callout)
                            .foregroundStyle(.tint)
                        ContentUnavailableView(String(localized: "没有找到工作树"), systemImage: "arrow.triangle.branch",
                                               description: Text("会在个人文件夹里的 git 仓库中找登记过的工作树。"))
                            .frame(maxWidth: .infinity, minHeight: 240)
                            .listRowSeparator(.hidden)
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                } else {
                    ContentUnavailableView(String(localized: "没有找到工作树"), systemImage: "arrow.triangle.branch",
                                           description: Text("会在个人文件夹里的 git 仓库中找登记过的工作树。"))
                        .frame(maxHeight: .infinity)
                }
            } else {
                ScrollViewReader { proxy in
                List {
                    // 规则 3：部分仓库在没权限的文件夹里时，列表上面也要说明结果不完整。
                    if let unreadable = UnreadableFoldersNotice.text(model.unreadableFolders) {
                        Label(unreadable, systemImage: "lock.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .listRowSeparator(.hidden)
                    }
                    if let note = model.note {
                        Label(note, systemImage: "terminal").font(.callout).foregroundStyle(.tint)
                    }
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("删除时在「终端」里由 git 逐个核对：没有未提交的改动、已经进了主分支（包括 squash 合并），才会移除工作树并删除分支；除非勾选下面的选项，否则没合并的会跳过并说明原因。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(isOn: $includePushed) {
                                Text("没进主分支、但已推送到远程的也清理（远程分支保留）")
                                    .font(.caption)
                            }
                            .toggleStyle(.checkbox)
                        }
                        .listRowSeparator(.hidden)
                        ForEach(model.worktrees) { row($0) }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .onCleanupFocus(.worktrees) { id in
                    focusedID = id
                    if selectable.contains(where: { $0.id == id }) { selection = [id] }
                    scrollToCleanupFocus(id, with: proxy)
                }
                }
            }
            Divider()
            HStack(spacing: 10) {
                Text(Self.selectionSummary(effective, includePushed: includePushed))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "勾选一天没改过的")) {
                    // 在个人文件夹外的工作树读不到最近改动（isRecent 永远是 false），不能算「一天没改过」：留给手动勾。
                    selection.formUnion(Self.bulkSelectableIDs(selectable))
                }
                .buttonStyle(.borderless)
                .help(Self.bulkSelectHelp(includePushed: includePushed))
                Button(String(localized: "重新检查")) {
                    model.rescanState = RescanOnActivateState()
                    Task { await model.scan(requireFresh: true) }
                }
                    .disabled(model.isScanning || !overview.dev.hasHomeAccess)
                Button(String(localized: "在终端中清理…")) { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(effective.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .task(id: overview.dev.hasHomeAccess) {
            guard overview.dev.hasHomeAccess else { return }
            if model.scannedAt == .distantPast {
                await model.scan()
            } else if model.rescanState.consume() {
                await model.scan(requireFresh: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 确认框开着时重查会让里面的数量和大小在眼皮底下变：等关掉再说（这一次机会留着）。
            guard !confirming, model.rescanState.consume() else { return }
            // 不清勾选：扫完以后已经不在列表里的 id 会被 selectable 过滤掉，用户在这期间勾的不白勾。
            // 终端里的删除是在刚才那次扫描之后发生的：必须扫一次之后才开始的结果，不能接上旧的那次。
            Task { await model.scan(requireFresh: true) }
        }
        .confirmationDialog(String(localized: "在「终端」里清理 \(effective.count) 个工作树？"),
                            isPresented: $confirming, titleVisibility: .visible) {
            Button(String(localized: "在终端中运行")) { run() }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text(Self.confirmMessage(includePushed: includePushed, hasHollow: effective.contains { $0.isHollow }))
        }
    }

    private func row(_ worktree: Worktree) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle(isOn: Binding(
                get: { selection.contains(worktree.id) },
                set: { on in if on { selection.insert(worktree.id) } else { selection.remove(worktree.id) } }
            )) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!Self.isSelectable(worktree))
            .accessibilityLabel(String(localized: "选择 \(worktree.displayName)"))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: worktree.displayName).font(.callout.weight(.medium))
                    if let branch = worktree.branch {
                        Text(verbatim: branch)
                            .font(.caption.monospaced())
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    } else {
                        Text("分离头指针")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                            .help(worktree.shortHeadSHA.map { String(localized: "分离头指针：\($0)") }
                                  ?? String(localized: "分离头指针"))
                    }
                    if worktree.isPushed {
                        Label(String(localized: "已推送"), systemImage: "icloud.and.arrow.up")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help(String(localized: "本地分支和远程的同名分支一致"))
                    }
                }
                Text(Self.detail(worktree))
                    .font(.caption)
                    .foregroundStyle(worktree.isLocked || worktree.isMissing || worktree.isHollow || Self.isRecent(worktree) ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(worktree.isOutsideHome && !worktree.isMissing
                 ? String(localized: "大小未知")
                 : FileInspection.formatBytes(worktree.size))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: worktree.path)])
            } label: { Image(systemName: "folder") }
            .buttonStyle(.borderless)
            .disabled(worktree.isMissing)
            .help(String(localized: "在 Finder 中显示"))
            .accessibilityLabel(String(localized: "在 Finder 中显示 \(worktree.displayName)"))
        }
        .padding(.vertical, 3)
        .opacity(Self.isSelectable(worktree) ? 1 : 0.6)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(focusedID == worktree.id ? TidyPalette.accent.opacity(0.12) : Color.clear))
    }

    static func confirmMessage(includePushed: Bool, hasHollow: Bool) -> String {
        let base = includePushed
            ? String(localized: "git 会逐个核对：有没提交的改动、或者有还没推送的提交的，一律跳过。已进主分支的、以及提交都在远程分支上的，工作树会被移除（不经过废纸篓），本地分支也删掉；远程分支不动。")
            : String(localized: "git 会逐个核对：有没提交的改动、或者还没进主分支的，一律跳过。通过核对的工作树会被移除（不经过废纸篓），本地分支也删掉。")
        let inUse = base + "\n" + String(localized: "一天内有文件改过、或者有终端和程序正在里面运行的，也会跳过。移除后不能撤销。")
            + "\n" + String(localized: "里面有被 git 忽略、只在这里有的文件（例如 .env、本地数据库）的，也会跳过；依赖和构建产物会随工作树一起删掉。")
            + "\n" + String(localized: "删掉的分支停在哪个提交，会显示在终端里，并记在你的用户文件夹下的 .tidy-mac-worktree-removals.log；之后可以用 git branch 按这个提交重建分支（只找回已提交的内容，没提交的改动和文件夹找不回）。")
        guard hasHollow else { return inUse }
        let hollow = String(localized: "只剩空文件夹的（空壳）只会清掉失效的登记和空文件夹，不能撤销，分支保留。它的提交不在任何分支、远程或标签上，或者文件夹里还有文件时，会跳过。")
        return inUse + "\n\n" + hollow
    }

    static func bulkSelectHelp(includePushed: Bool) -> String {
        if includePushed {
            return String(localized: "只是勾上一天内没改动过的（在个人文件夹外、读不到最近改动的不勾）；清理时 git 还会逐个核对，有改动或有没推送的提交的会跳过。")
        }
        return String(localized: "只是勾上一天内没改动过的（在个人文件夹外、读不到最近改动的不勾）；清理时 git 还会逐个核对，没合并、有改动或没推送的会跳过。")
    }

    static func selectionSummary(_ effective: [Worktree], includePushed: Bool) -> String {
        guard !effective.isEmpty else { return String(localized: "未选择工作树") }
        let unknownCount = effective.filter { $0.isOutsideHome && !$0.isMissing }.count
        let knownSize = effective.filter { !$0.isOutsideHome }.reduce(Int64(0)) { $0 + $1.size }
        if unknownCount == 0 {
            if includePushed {
                return String(localized: "已选择 \(effective.count) 个 · 最多 \(FileInspection.formatBytes(knownSize))（git 核对后才清理，有改动或有没推送的提交的会跳过）")
            }
            return String(localized: "已选择 \(effective.count) 个 · 最多 \(FileInspection.formatBytes(knownSize))（git 核对后才清理，没合并或有改动的会跳过）")
        }
        if unknownCount == effective.count {
            return String(localized: "已选择 \(effective.count) 个 · 大小未知（在个人文件夹外，git 核对后才清理）")
        }
        return String(localized: "已选择 \(effective.count) 个 · 最多 \(FileInspection.formatBytes(knownSize))（另有 \(unknownCount) 个大小未知，git 核对后才清理）")
    }

    static func detail(_ worktree: Worktree, now: Date = Date()) -> String {
        if worktree.isLocked { return String(localized: "\(worktree.repositoryName) · 已锁定，不能选") }
        if worktree.isMissing { return String(localized: "\(worktree.repositoryName) · 文件夹已经不在，只剩登记") }
        if worktree.isHollow { return String(localized: "\(worktree.repositoryName) · 只剩空文件夹，登记已失效（只清掉登记和空文件夹）") }
        if worktree.isOutsideHome {
            return String(localized: "\(worktree.repositoryName) · 在个人文件夹外，无法读取大小和最近改动；终端脚本会再核对 · \(worktree.path)")
        }
        let when = worktree.lastModified.formatted(.relative(presentation: .named))
        let detached: String? = worktree.branch == nil
            ? (worktree.shortHeadSHA.map { String(localized: "分离头指针：\($0)") } ?? String(localized: "分离头指针"))
            : nil
        if isRecent(worktree, now: now) {
            if let detached {
                return String(localized: "\(worktree.repositoryName) · \(detached) · 最后改动 \(when) · 一天内改动过，可能正在使用，不能选")
            }
            return String(localized: "\(worktree.repositoryName) · 最后改动 \(when) · 一天内改动过，可能正在使用，不能选")
        }
        if let detached {
            return String(localized: "\(worktree.repositoryName) · \(detached) · 最后改动 \(when) · \(worktree.path)")
        }
        return String(localized: "\(worktree.repositoryName) · 最后改动 \(when) · \(worktree.path)")
    }

    private func run() {
        focusedID = nil
        switch TerminalLauncher.runWorktreeCleanup(effective, includePushed: includePushed,
                                                    staging: model.terminalStaging) {
        case .ranInTerminal:
            model.note = String(localized: "已在「终端」中运行。回到 Tidy Mac 时会重新检查；命令还没跑完的话，等它结束后点「重新检查」。")
            model.rescanState.arm()
        case .copiedAndOpenedTerminal:
            model.note = String(localized: "没能控制「终端」：命令已复制，在打开的终端窗口里粘贴并按回车。回到 Tidy Mac 时会重新检查；命令还没跑完的话，等它结束后点「重新检查」。")
            model.rescanState.arm()
        case .refused:
            model.note = nil
        }
    }
}

/// 清理里的「临时文件」：/tmp 与系统临时文件夹里你自己的、最近没动过的东西（规矩见 TempCleanup.swift）。
struct TempFilesView: View {
    /// 清理结果那一行。没动的项目要说出来：全部没动时写明「没有移动／删除任何项目」，不能只报 0 项。
    static func resultText(_ result: (moved: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int)) -> String {
        var sentences: [String]
        if result.moved == 0 {
            sentences = [result.permanently
                ? String(localized: "没有删除任何项目。")
                : String(localized: "没有移动任何项目。")]
        } else {
            sentences = [result.permanently
                ? String(localized: "已删除 \(result.moved) 项，腾出了 \(FileInspection.formatBytes(result.freed))。")
                : String(localized: "已把 \(result.moved) 项（\(FileInspection.formatBytes(result.freed))）移到废纸篓，清空废纸篓后腾出空间。")]
        }
        if result.skipped > 0 {
            sentences.append(String(localized: "有 \(result.skipped) 项没有动：在确认后发生了变化、还在使用，或没能移动／删除。"))
        }
        if result.incomplete > 0 {
            sentences.append(String(localized: "其中 \(result.incomplete) 项没删干净，按实际删掉的算。"))
        }
        return LocalizedText.sentences(sentences)
    }

    /// 一项都没动、有的没动或没删干净：用警告图标，不显示成功的对勾。
    static func resultSymbol(_ result: (moved: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int)) -> String {
        result.moved == 0 || result.skipped > 0 || result.incomplete > 0 ? "exclamationmark.triangle" : "checkmark.circle"
    }

    @Environment(TempFilesModel.self) private var model
    @Environment(CleanupOverviewModel.self) private var overview
    @State private var chosen: Set<String>?
    @State private var confirming = false
    /// 从概览「去处理」过来的那一项：高亮、勾上（是你点的）。
    @State private var focusedID: String?
    /// 点「去处理」时这一页还没有结果：等第一次结果出来再勾一次；用户中途动过勾选就作废。
    @State private var focusPending = CleanupFocusPending()
    /// 确认时正在检查：什么都没动，要如实说出来。
    @State private var busyNotice: String?
    @State private var showingFullLog = false

    private var selectable: Set<String> { model.selectableIDs }
    /// 默认零选中：规则只给建议，删什么由你勾。点「全选建议项」才按规则勾上。
    private var selection: Set<String> {
        get { (chosen ?? []).intersection(selectable) }
        nonmutating set {
            // 用户自己动了勾选：「去处理」还没兑现的补勾作废，绝不能把他取消的又勾回来。
            focusPending.cancel()
            chosen = newValue
        }
    }
    private var selectedSize: Int64 { model.items.filter { selection.contains($0.id) }.reduce(0) { $0 + $1.size } }
    /// 选中的里面有普通 git 仓库：没推送的提交会跟着走，只能移到废纸篓。
    private var selectionHasModuleCache: Bool { model.items.contains { selection.contains($0.id) && $0.kind == .compilerModuleCache } }
    private var selectionHasRepository: Bool { model.items.contains { selection.contains($0.id) && $0.hasGitRepository } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("已授权的位置").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(TempRoot.allCases) { root in
                    let granted = model.grantedRoots.contains(root)
                    Button {
                        if !granted { Task { await model.grant(root) } }
                    } label: {
                        Label(root.displayPath, systemImage: granted ? "checkmark.circle.fill" : "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .tint(granted ? TidyPalette.accent : .secondary)
                }
                Spacer()
                if model.isScanning { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            Divider()
            if model.grantedRoots.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "授权临时文件夹"), systemImage: "lock.open")
                } description: {
                    Text("/tmp 和系统临时文件夹不在个人文件夹里，要各授权一次。AI 助手的临时目录、构建脚本和 App 更新的残留常常堆在这里。")
                } actions: {
                    Button(String(localized: "授权 /tmp…")) { Task { await model.grant(.shared) } }
                        .buttonStyle(.borderedProminent)
                    Button(String(localized: "授权系统临时文件夹…")) { Task { await model.grant(.user) } }
                    Button(String(localized: "授权系统缓存文件夹…")) { Task { await model.grant(.userCache) } }
                }
                .frame(maxHeight: .infinity)
            } else {
                let visibility = CleanupListVisibility.resolve(
                    itemsEmpty: model.items.isEmpty,
                    isScanning: model.isScanning,
                    hasResult: model.lastResult != nil,
                    hasLog: !model.log.isEmpty
                )
                if model.items.isEmpty && model.isScanning {
                    ScanningPlaceholder(text: String(localized: "正在检查临时文件…"))
                } else if !visibility.usesListContainer {
                    ContentUnavailableView(String(localized: "没有可以清理的临时文件"), systemImage: "checkmark.seal")
                        .frame(maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                    List {
                        if model.logSaveFailed {
                            Label(String(localized: "无法保存清理记录。"), systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        if let busyNotice {
                            Label(busyNotice, systemImage: "clock")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        if visibility.showResult, let result = model.lastResult {
                            Label(Self.resultText(result), systemImage: Self.resultSymbol(result))
                                .font(.callout).foregroundStyle(.tint)
                        }
                        if visibility.showEmptyState {
                            ContentUnavailableView(String(localized: "没有可以清理的临时文件"), systemImage: "checkmark.seal")
                                .frame(maxWidth: .infinity, minHeight: 200)
                                .listRowSeparator(.hidden)
                        } else {
                            ForEach(model.items) { row($0) }
                        }
                        if visibility.showLog {
                            Section {
                                Text("最近清理的临时文件（移到废纸篓的可以在废纸篓里「放回原处」；直接删除的不能恢复）")
                                    .listNoteTitle()
                                ForEach(model.log.prefix(5)) { entry in
                                    CleanupLogRow(entry: entry)
                                }
                                Button("全部记录…") { showingFullLog = true }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                            }
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .onCleanupFocus(.tempFiles) { id in
                        focusedID = id
                        if selectable.contains(id) {
                            chosen = [id]
                        } else if model.scannedAt == .distantPast {
                            // 这一页还没有结果：等第一次结果出来再勾一次；用户中途动过勾选就作废。
                            focusPending.request(id)
                        }
                        scrollToCleanupFocus(id, with: proxy)
                    }
                    }
                }
            }
            Divider()
            HStack(spacing: 10) {
                Text(selection.isEmpty
                     ? String(localized: "未选择")
                     : String(localized: "已选择 \(selection.count) 项 · \(FileInspection.formatBytes(selectedSize))"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "全选建议项")) { selection = model.preselectedIDs }
                    .disabled(model.isScanning || model.isCleaning || model.preselectedIDs.isEmpty)
                Button(String(localized: "重新检查")) { Task { await model.scan() } }
                    .disabled(model.isScanning || model.isCleaning || model.grantedRoots.isEmpty)
                Button(String(localized: "清理…")) {
                    overview.refreshCapacity()
                    confirming = true
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(selection.isEmpty || model.isScanning || model.isCleaning)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .task { if !model.grantedRoots.isEmpty, model.scannedAt == .distantPast { await model.scan() } }
        .onChange(of: model.scannedAt) { _, _ in
            // 重查不清空勾选：还在列表里、现在还能选的留着；已经不在列表里的由 selectable 过滤掉。
            // 「去处理」带来的那一项如果还没勾上（进页面时列表还没有结果），等第一次结果出来再勾一次。
            busyNotice = nil
            if let id = focusPending.consume(selectable: selectable) {
                chosen = [id]
            } else if let current = chosen {
                chosen = RescanSelectionPolicy.selectionAfterRescan(current, selectable: selectable)
            }
        }
        .sheet(isPresented: $showingFullLog) {
            DevCleanupLogSheet(
                title: String(localized: "临时文件清理记录"),
                subtitle: String(localized: "移到废纸篓的，可以在废纸篓里「放回原处」；直接删除的不能恢复。"),
                entries: model.log
            )
        }
        .confirmationDialog(String(localized: "清理 \(selection.count) 项临时文件（\(FileInspection.formatBytes(selectedSize))）？"),
                            isPresented: $confirming, titleVisibility: .visible) {
            Button(String(localized: "移到废纸篓")) {
                let ids = selection
                focusedID = nil
                Task { await runTrash(ids: ids) }
            }
            if !selectionHasRepository {
                Button(String(localized: "直接删除，马上腾出空间"), role: .destructive) {
                    let ids = selection
                    focusedID = nil
                    Task { await runTrash(ids: ids, permanently: true) }
                }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
    }

    /// 确认之后动手：正在检查时什么都不做，但要说出来（不能点了没反应），勾选保留。
    private func runTrash(ids: Set<String>, permanently: Bool = false) async {
        if await model.trash(ids: ids, permanently: permanently) {
            busyNotice = nil
        } else if model.isScanning || model.isCleaning {
            busyNotice = CleanupBusyNotice.text
        }
    }

    /// 确认框的说明；磁盘快满时加一句：移到废纸篓腾不出空间。
    private var confirmMessage: String {
        Self.confirmMessage(hasRepository: selectionHasRepository, hasModuleCache: selectionHasModuleCache,
                            diskLow: overview.isDiskLow)
    }

    static func confirmMessage(hasRepository: Bool, hasModuleCache: Bool, diskLow: Bool = false) -> String {
        // 选了可能有 git 仓库的项就不提供直接删除（见确认框的按钮）。
        let canDeleteDirectly = !hasRepository
        var sentences: [String] = []
        if canDeleteDirectly {
            sentences.append(String(localized: "都是最近没动过的临时文件（Claude Code 会话目录一天、其他三天），动之前会再核对一遍。直接删除会马上腾出空间，不能恢复；移到废纸篓的话，要清空废纸篓后才腾出空间，清空之前可以「放回原处」。"))
        } else {
            // 不提供直接删除时，开头不能还说「直接删除会马上腾出空间」。
            sentences.append(String(localized: "都是最近没动过的临时文件（Claude Code 会话目录一天、其他三天），动之前会再核对一遍。"))
        }
        if hasRepository {
            sentences.append(String(localized: "选中的可能含有 git 仓库，没推送的提交和暂存只在这台电脑上，所以只能移到废纸篓，不提供直接删除；放回原处后才能找回。"))
        }
        if hasModuleCache {
            sentences.append(String(localized: "选中的里面有编译器模块缓存：删掉不影响任何文件，下次编译会自动重建，只是第一次编译会慢一些。"))
        }
        if diskLow {
            // 没有直接删除可选时，不能还劝人直接删除腾空间。
            sentences.append(canDeleteDirectly ? CleanupOverviewView.lowDiskWarning : CleanupOverviewView.lowDiskTrashWarning)
        }
        return LocalizedText.sentences(sentences)
    }

    private func row(_ item: TempItem) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { selection.contains(item.id) },
                set: { on in
                    var current = selection
                    if on { current.insert(item.id) } else { current.remove(item.id) }
                    selection = current
                }
            )) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!item.isSelectable)
            .accessibilityLabel(String(localized: "选择 \(item.name)"))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name).lineLimit(1).truncationMode(.middle)
                Text(Self.detail(item, hasHomeAccess: model.hasHomeAccess))
                    .font(.caption)
                    .foregroundStyle(item.isSelectable ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(FileInspection.formatBytes(item.size))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .opacity(item.isSelectable ? 1 : 0.6)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(focusedID == item.id ? TidyPalette.accent.opacity(0.12) : Color.clear))
    }

    static func detail(_ item: TempItem, hasHomeAccess: Bool = false) -> String {
        let kind: String = switch item.kind {
        case .claudeScratch: item.isClaudeSession
            ? String(localized: "Claude Code 会话临时目录")
            : String(localized: "Claude Code 临时目录")
        case .appUpdate: String(localized: "App 更新残留")
        case .buildCache: String(localized: "构建缓存")
        case .compilerModuleCache: String(localized: "编译器模块缓存（clang／swiftc）")
        case .other: item.root.displayPath
        }
        // 没授权个人文件夹时，判断不出 `.git` 指向的源仓库还在不在（沙盒里列不出来）：
        // 这时不能说「去 Git 工作树里清理」，那一页只列个人文件夹里的仓库，清不掉这一项。
        if item.isGitWorktree, !hasHomeAccess {
            return String(localized: "\(kind) · 是 git 工作树；没能确认源仓库是否还在，不能选。授权个人文件夹后才能清理")
        }
        if item.isGitWorktree { return String(localized: "\(kind) · 是 git 工作树，请在「Git 工作树」里清理") }
        if item.isTooLargeToCheck { return String(localized: "\(kind) · 东西太多，查不完是否还在用、有没有 git 工作树，不能选") }
        if item.hasGitRepository, !item.isRecent {
            return String(localized: "\(kind) · 可能含有 git 仓库，没推送的提交只在本地，只能移到废纸篓")
        }
        if item.isCompilerRunning { return String(localized: "\(kind) · 编译器正在运行，不能选") }
        if item.isRecent, item.isClaudeSession { return String(localized: "\(kind) · 一天内还在用，不能选") }
        if item.isRecent { return String(localized: "\(kind) · 三天内还在用，不能选") }
        let when = item.lastModified.formatted(.relative(presentation: .named))
        return String(localized: "\(kind) · 最后改动 \(when)")
    }
}

/// 还没授权个人文件夹时的提示（AI 会话、工作树共用）。
struct HomeAccessPrompt: View {
    @Environment(CleanupOverviewModel.self) private var overview

    var body: some View {
        ContentUnavailableView {
            Label(String(localized: "授权一次，分析整个个人文件夹"), systemImage: "lock.open")
        } description: {
            Text("Tidy Mac 在沙盒里运行，只能读你选过的文件夹。授权个人文件夹后，可以看到空间都在哪、找出个人文件夹里可以清理的缓存，也能直接选择其中的整理目录；清理前都会让你确认，自动整理只在你开启过的目录里运行。")
        } actions: {
            Button(String(localized: "授权个人文件夹…")) { Task { await overview.grantHome() } }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxHeight: .infinity)
    }
}

struct ScanningPlaceholder: View {
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
