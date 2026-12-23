import AppKit
import SwiftUI

/// 清理里的「项目构建产物」：git 项目里的 target、node_modules、.next、.build、.venv 和 Xcode 构建数据。
/// 下次构建会重新生成。Rust 的 target 还可以只「精简」：删掉三天里没有任何构建用到的部分，保留最近用过的构建。
struct ProjectArtifactsView: View {
    @Environment(CleanupOverviewModel.self) private var overview
    @State private var chosen: Set<String>?
    @State private var confirming = false
    /// 从概览「去处理」过来的那一项：高亮并滚到它。
    @State private var focusedID: String?
    /// 点「去处理」时这一页还没有结果：等第一次结果出来再勾一次；用户中途动过勾选就作废。
    @State private var focusPending = CleanupFocusPending()
    /// 确认时正在检查：什么都没动，要如实说出来。
    @State private var busyNotice: String?
    @State private var trimming: ProjectArtifact?
    @State private var showingFullLog = false

    private var model: ProjectArtifactsModel? { overview.artifacts }
    private var items: [ProjectArtifact] { model?.items ?? [] }
    private var selectable: Set<String> { Set(items.filter(\.isSelectable).map(\.id)) }
    /// 默认零选中：规则只给建议，删什么由你勾。点「全选建议项」才按规则勾上。
    private var selection: Set<String> {
        get { (chosen ?? []).intersection(selectable) }
        nonmutating set {
            // 用户自己动了勾选：「去处理」还没兑现的补勾作废，绝不能把他取消的又勾回来。
            focusPending.cancel()
            chosen = newValue
        }
    }
    private var selectedItems: [ProjectArtifact] { items.filter { selection.contains($0.id) } }
    private var selectedSize: Int64 { selectedItems.reduce(0) { $0 + $1.size } }
    private var busy: Bool { (model?.isScanning ?? false) || (model?.isCleaning ?? false) }

    var body: some View {
        VStack(spacing: 0) {
            if !overview.dev.hasHomeAccess {
                HomeAccessPrompt()
            } else {
                let isInitialScan = items.isEmpty && (busy || model?.scannedAt == .distantPast)
                let visibility = CleanupListVisibility.resolve(
                    itemsEmpty: items.isEmpty,
                    isScanning: isInitialScan,
                    hasResult: model?.lastResult != nil || model?.lastTrim != nil,
                    hasLog: !(model?.log.isEmpty ?? true)
                )
                if isInitialScan {
                    ScanningPlaceholder(text: String(localized: "正在项目里找构建产物…"))
                } else if !visibility.usesListContainer {
                    // 规则 3：有文件夹没权限读时，空列表不能装作「没有找到构建产物」。
                    switch UnreadableFoldersNotice.emptyState(model?.unreadableFolders ?? []) {
                    case let .unreadable(text):
                        ContentUnavailableView {
                            Label(String(localized: "有文件夹没能读取"), systemImage: "lock.fill")
                        } description: {
                            Text(text)
                        }
                        .frame(maxHeight: .infinity)
                    case .nothingFound:
                        ContentUnavailableView(String(localized: "没有找到构建产物"), systemImage: "checkmark.seal",
                                               description: Text("会在个人文件夹的 git 项目和工作树里找 target、node_modules、.next、.build、.venv 和 Xcode 构建数据。"))
                            .frame(maxHeight: .infinity)
                    }
                } else {
                    ScrollViewReader { proxy in
                    List {
                        // 规则 3：部分项目在没权限的文件夹里时，列表上面也要说明结果不完整。
                        if let unreadable = UnreadableFoldersNotice.text(model?.unreadableFolders ?? []) {
                            Label(unreadable, systemImage: "lock.fill")
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .listRowSeparator(.hidden)
                        }
                        if let result = model?.lastResult {
                            Label(Self.resultText(result, skipReasons: model?.lastSkipReasons ?? [:]),
                                  systemImage: Self.resultSymbol(result))
                                .font(.callout).foregroundStyle(.tint)
                        }
                        if model?.logSaveFailed == true {
                            Label(String(localized: "无法保存清理记录。"), systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.orange)
                        }
                        if let busyNotice {
                            Label(busyNotice, systemImage: "clock")
                                .font(.callout)
                                .foregroundStyle(.orange)
                        }
                        if let trim = model?.lastTrim {
                            Label(Self.trimText(trim.path, trim.outcome), systemImage: Self.trimSymbol(trim.outcome))
                                .font(.callout).foregroundStyle(.tint)
                        }
                        if visibility.showEmptyState {
                            switch UnreadableFoldersNotice.emptyState(model?.unreadableFolders ?? []) {
                            case let .unreadable(text):
                                // 规则 3：有文件夹没权限读，不能显示「没有找到构建产物」。
                                ContentUnavailableView {
                                    Label(String(localized: "有文件夹没能读取"), systemImage: "lock.fill")
                                } description: {
                                    Text(text)
                                }
                                .frame(maxWidth: .infinity, minHeight: 200)
                                .listRowSeparator(.hidden)
                            case .nothingFound:
                                ContentUnavailableView(String(localized: "没有找到构建产物"), systemImage: "checkmark.seal",
                                                       description: Text("会在个人文件夹的 git 项目和工作树里找 target、node_modules、.next、.build、.venv 和 Xcode 构建数据。"))
                                    .frame(maxWidth: .infinity, minHeight: 200)
                                    .listRowSeparator(.hidden)
                            }
                        } else {
                            Section {
                                Text("都是依赖和编译输出，删掉不会丢代码，下次构建或安装依赖时一般会重新生成（Python 虚拟环境要靠 requirements.txt、pyproject.toml 或锁文件才装得回来）。两周没构建过、项目三天内也没有改动的是建议项；没有依赖清单的虚拟环境不算建议项。三天内构建过的可能正在用，不能选。Rust 的 target 例外：只要 cargo 没在编译就能选，也可以只「精简」，保留当前构建。指向别处的链接不会列出。")
                                    .listNote()
                                ForEach(items) { row($0) }
                            }
                        }
                        if visibility.showLog, let log = model?.log, !log.isEmpty {
                            Section {
                                Text("最近清理的构建产物（移到废纸篓的可以在废纸篓里「放回原处」；直接删除和精简的不能恢复）")
                                    .listNoteTitle()
                                ForEach(log.prefix(5)) { entry in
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
                    .onCleanupFocus(.buildArtifacts) { id in
                        focusedID = id
                        // 能精简的 Rust target 不替你勾「整个删」：高亮出来，用那一行的「精简」。
                        if let item = items.first(where: { $0.id == id }), item.isSelectable, !item.canTrim {
                            selection = [id]
                        } else if items.isEmpty {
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
                if busy { ProgressView().controlSize(.small) }
                Button(String(localized: "全选建议项")) { selection = model?.preselectedIDs ?? [] }
                    .disabled(busy || (model?.preselectedIDs ?? []).isEmpty)
                Button(String(localized: "重新检查")) { Task { await model?.scan() } }
                    .disabled(busy || !overview.dev.hasHomeAccess)
                Button(String(localized: "清理…")) { overview.refreshCapacity(); confirming = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(selection.isEmpty || busy)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .task(id: overview.dev.hasHomeAccess) {
            if overview.dev.hasHomeAccess, let model, model.scannedAt == .distantPast { await model.scan() }
        }
        .onChange(of: model?.scannedAt) { _, _ in
            // 重查后保留还能选的勾选（和开发者空间、临时文件页一致）；「去处理」带来的那一项如果还没勾上，
            // 等第一次结果出来再勾一次（能精简的 Rust target 不勾「整个删」）。
            busyNotice = nil
            if let id = focusPending.consume(selectable: selectable) {
                if let item = items.first(where: { $0.id == id }), !item.canTrim {
                    chosen = [id]
                }
            } else if let current = chosen {
                chosen = RescanSelectionPolicy.selectionAfterRescan(current, selectable: selectable)
            }
        }
        .sheet(isPresented: $showingFullLog) {
            DevCleanupLogSheet(
                title: String(localized: "构建产物清理记录"),
                subtitle: String(localized: "移到废纸篓的可以在废纸篓里「放回原处」；直接删除和精简的不能恢复。"),
                entries: model?.log ?? []
            )
        }
        .confirmationDialog(String(localized: "清理 \(selection.count) 项构建产物（\(FileInspection.formatBytes(selectedSize))）？"),
                            isPresented: $confirming, titleVisibility: .visible) {
            Button(String(localized: "移到废纸篓")) {
                let ids = selection
                Task { await runRemove(ids: ids) }
            }
            Button(String(localized: "直接删除，马上腾出空间"), role: .destructive) {
                let ids = selection
                Task { await runRemove(ids: ids, permanently: true) }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text(verbatim: Self.removeMessage(selectedItems, diskLow: overview.isDiskLow))
        }
        .confirmationDialog(trimming.map { String(localized: "精简 \($0.projectName) 的 \($0.relativePath)？") } ?? "",
                            isPresented: Binding(get: { trimming != nil }, set: { if !$0 { trimming = nil } }),
                            titleVisibility: .visible, presenting: trimming) { item in
            Button(String(localized: "精简，直接删除约 \(FileInspection.formatBytes(item.trimmableSize))"), role: .destructive) {
                let id = item.id
                Task { await runTrim(id: id) }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: { item in
            Text("只删三天里没有任何构建用到的编译中间文件，大约 \(FileInspection.formatBytes(item.trimmableSize))。三天里用过的构建，连同 cargo 记下的它依赖的每一个 crate，都保留，下次编译照常增量进行。三天没用过的构建配置（比如很久没跑的 cargo test、别的 feature 组合）会被删掉，下次用它时要重新编译；有些 crate 的增量缓存也会删掉，它们下次改动后编译慢一些。这些是编译器输出，几十万个文件移到废纸篓腾不出空间，所以直接删除，不能恢复。精简期间会占住 cargo 的锁，这时启动的 cargo 会等它做完。")
        }
    }

    /// 确认之后动手：正在检查时什么都不做，但要说出来（不能点了没反应），勾选保留。
    private func runRemove(ids: Set<String>, permanently: Bool = false) async {
        guard let model else { return }
        if await model.remove(ids: ids, permanently: permanently) {
            busyNotice = nil
        } else if model.isScanning || model.isCleaning {
            busyNotice = CleanupBusyNotice.text
        }
    }

    private func runTrim(id: String) async {
        guard let model else { return }
        if await model.trim(id: id) {
            busyNotice = nil
        } else if model.isScanning || model.isCleaning {
            busyNotice = CleanupBusyNotice.text
        }
    }

    private func row(_ item: ProjectArtifact) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle(isOn: Binding(
                get: { selection.contains(item.id) },
                set: { on in
                    var next = selection
                    if on { next.insert(item.id) } else { next.remove(item.id) }
                    selection = next
                }
            )) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!item.isSelectable)
            .accessibilityLabel(String(localized: "选择 \(item.projectName + " " + item.relativePath)"))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: item.projectName).font(.callout.weight(.medium))
                    Text(verbatim: item.relativePath)
                        .font(.caption.monospaced())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
                Text(Self.detail(item))
                    .font(.caption)
                    .foregroundStyle(Self.isWarning(item) ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(item.containsGitClone ? 3 : 2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                if item.kind == .rustTarget, item.trimmableSize > 0 {
                    Button(String(localized: "精简（保留当前构建）· 可腾出 \(FileInspection.formatBytes(item.trimmableSize))")) {
                        trimming = item
                    }
                    .controlSize(.small)
                    .disabled(busy || !item.canTrim)
                    .help(String(localized: "只删三天里没有任何构建用到的编译中间文件；三天里用过的构建和它依赖的 crate 都保留"))
                }
            }
            Spacer(minLength: 8)
            Text(FileInspection.formatBytes(item.size))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            } label: { Image(systemName: "folder") }
            .buttonStyle(.borderless)
            .help(String(localized: "在 Finder 中显示"))
            .accessibilityLabel(String(localized: "在 Finder 中显示 \(item.projectName + " " + item.relativePath)"))
        }
        .padding(.vertical, 3)
        .opacity(item.isSelectable ? 1 : 0.6)
        .id(item.id)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(focusedID == item.id ? TidyPalette.accent.opacity(0.12) : Color.clear))
    }

    static func kindName(_ kind: ProjectArtifact.Kind) -> String {
        switch kind {
        case .rustTarget: String(localized: "Rust 编译输出")
        case .nodeModules: String(localized: "Node 依赖")
        case .nextBuild: String(localized: "Next.js 构建")
        case .swiftBuild: String(localized: "SwiftPM 构建")
        case .pythonVenv: String(localized: "Python 虚拟环境")
        case .xcodeDerivedData: String(localized: "Xcode 构建数据")
        }
    }

    /// 橙色：不能选的，以及两周内构建过、整个删掉要全量重编的 Rust target。
    static func isWarning(_ item: ProjectArtifact) -> Bool {
        !item.isSelectable || (item.kind == .rustTarget && !item.isPreselected)
            || item.isProjectActive || item.lacksDependencyManifest || item.containsGitClone
    }

    static func detail(_ item: ProjectArtifact) -> String {
        let kind = kindName(item.kind)
        if item.isBuilding { return String(localized: "\(kind) · 正在编译，编完才能删或精简") }
        if !item.isSelectable { return String(localized: "\(kind) · 三天内构建过，可能正在用") }
        let when = item.lastBuilt.formatted(.relative(presentation: .named))
        let base: String
        if item.isProjectActive, item.lacksDependencyManifest {
            base = String(localized: "\(kind) · 上次构建 \(when) · 这个项目三天内有改动，可能正在用；旁边也没有依赖清单，删掉可能装不回来")
        } else if item.isProjectActive {
            base = String(localized: "\(kind) · 上次构建 \(when) · 这个项目三天内有改动，可能正在用")
        } else if item.lacksDependencyManifest {
            base = String(localized: "\(kind) · 上次构建 \(when) · 旁边没有 requirements.txt、pyproject.toml 或锁文件，删掉可能装不回来")
        } else if item.kind == .rustTarget, !item.isPreselected {
            base = String(localized: "\(kind) · 上次构建 \(when) · 整个删掉下次要全量重编，磁盘读写很重，别和别的编译同时进行")
        } else {
            base = String(localized: "\(kind) · 上次构建 \(when) · \(ProjectArtifact.tildePath(item.project))")
        }
        if item.containsGitClone {
            return "\(base) · \(String(localized: "里面有 git 仓库，可能有没推送的改动，只能移到废纸篓。"))"
        }
        return base
    }

    static func resultText(
        _ result: (removed: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int),
        skipReasons: [ProjectArtifactSkipReason: Int] = [:]
    ) -> String {
        var sentences: [String]
        if result.removed == 0 {
            sentences = [result.permanently
                ? String(localized: "没有删除任何项目。")
                : String(localized: "没有移动任何项目。")]
        } else {
            sentences = [result.permanently
                ? String(localized: "已删除 \(result.removed) 项，腾出了 \(FileInspection.formatBytes(result.freed))。")
                : String(localized: "已把 \(result.removed) 项（\(FileInspection.formatBytes(result.freed))）移到废纸篓，清空废纸篓后腾出空间。")]
        }
        if result.skipped > 0 {
            let buildSkipped = skipReasons[.buildRunning] ?? 0
            let processSkipped = skipReasons[.processRunning] ?? 0
            let cloneSkipped = skipReasons[.containsGitClone] ?? 0
            let otherSkipped = max(0, result.skipped - buildSkipped - processSkipped - cloneSkipped)
            if buildSkipped > 0 {
                sentences.append(String(localized: "有 \(buildSkipped) 项没有动：有编译器或构建工具正在运行。"))
            }
            if processSkipped > 0 {
                sentences.append(String(localized: "有 \(processSkipped) 项没有动：有正在运行的程序在用这个文件夹或它所在的项目。"))
            }
            if cloneSkipped > 0 {
                sentences.append(String(localized: "有 \(cloneSkipped) 项没有动：虚拟环境里有 git 仓库，只能移到废纸篓，不能直接删除。"))
            }
            if otherSkipped > 0 {
                sentences.append(String(localized: "有 \(otherSkipped) 项没有动：在确认后发生了变化、还在使用，或没能移动／删除。"))
            }
        }
        if result.incomplete > 0 {
            sentences.append(String(localized: "其中 \(result.incomplete) 项没删干净，按实际删掉的算。"))
        }
        return LocalizedText.sentences(sentences)
    }

    /// 一项都没动、有的没动或没删干净：警告图标，不显示成功的对勾。
    static func resultSymbol(_ result: (removed: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int)) -> String {
        result.removed == 0 || result.skipped > 0 || result.incomplete > 0 ? "exclamationmark.triangle" : "checkmark.circle"
    }

    static func trimText(_ path: String, _ outcome: ProjectArtifactTrimOutcome) -> String {
        let name = ProjectArtifact.tildePath(path)
        switch outcome {
        case let .trimmed(freed, true):
            return String(localized: "已精简 \(name)，腾出了 \(FileInspection.formatBytes(freed))，当前构建还在。")
        case let .trimmed(freed, false):
            return String(localized: "精简 \(name) 时有一部分没删掉，实际腾出了 \(FileInspection.formatBytes(freed))。")
        case .building:
            return String(localized: "没有精简 \(name)：cargo 正在编译，编完再试。")
        case .unavailable:
            return String(localized: "没有精简 \(name)：文件夹已经变了，重新检查一下。")
        }
    }

    static func trimSymbol(_ outcome: ProjectArtifactTrimOutcome) -> String {
        if case .trimmed(_, true) = outcome { return "checkmark.circle" }
        return "exclamationmark.triangle"
    }

    /// 删除确认里的说明：会再核对什么、能不能恢复；选了 Rust target 或 Xcode 构建数据时多说一句代价。
    static func removeMessage(_ selected: [ProjectArtifact], diskLow: Bool = false) -> String {
        var parts = diskLow ? [CleanupOverviewView.lowDiskWarning] : []
        parts += [String(localized: "都是依赖和编译输出，下次构建或安装依赖时会重新生成。动之前会再核对一遍：还是真的文件夹、还认得出是构建产物；Rust 的 target 不能正在编译，其他的三天内没有构建过、扫描之后项目也没有新的改动。直接删除会马上腾出空间，不能恢复；移到废纸篓的话，清空废纸篓之前可以「放回原处」，但清空之前腾不出空间。")]
        if selected.contains(where: { $0.kind == .rustTarget }) {
            parts.append(String(localized: "选中的 Rust target 整个删掉后，下次 cargo build 要全量重编，磁盘读写很重，别和别的编译同时进行；想保留当前构建，用那一行的「精简」。"))
        }
        if selected.contains(where: \.isProjectActive) {
            parts.append(String(localized: "选中的有些项目三天内有改动，可能正在用：正在跑的开发服务器或 Python 进程会找不到依赖。确定它们没在用再删。"))
        }
        if selected.contains(where: \.lacksDependencyManifest) {
            parts.append(String(localized: "选中的 Python 虚拟环境旁边没有 requirements.txt、pyproject.toml 或锁文件，删掉后可能装不回原来的包。"))
        }
        if selected.contains(where: \.containsGitClone) {
            parts.append(String(localized: "选中的 Python 虚拟环境里含有 git 仓库，可能有没推送的改动，只能移到废纸篓，不会直接删除。"))
        }
        if selected.contains(where: { $0.kind == .xcodeDerivedData }) {
            parts.append(String(localized: "Xcode 构建数据里编好的 App 也会一起删，下次 xcodebuild 会重新编。"))
        }
        if selected.contains(where: { $0.kind == .pythonVenv || $0.kind == .nodeModules }) {
            parts.append(String(localized: "选中的 Python 虚拟环境或 Node 依赖如果有正在运行的服务用着它，请先停掉再删。"))
        }
        return parts.joined(separator: "\n\n")
    }
}
