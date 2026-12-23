import AppKit
import SwiftUI

/// 清理窗口的「开发者空间」：Xcode、包管理器和 AI 工具的缓存。
struct DeveloperCleanupView: View {
    @Environment(DevCleanupModel.self) private var dev
    /// 概览（可选：单独显示这一页时没有，例如测试里）。
    @Environment(CleanupOverviewModel.self) private var overview: CleanupOverviewModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 切到清理窗口的另一页（单独显示这一页时没有，例如测试里：不显示跳转按钮）。
    var openScope: ((CleanupWindow.CleanupScope) -> Void)? = nil
    @State private var chosen: Set<String>?
    @State private var confirming = false
    @State private var copiedCommand: String?
    /// 等你确认要在终端里运行的那一项。
    @State private var pendingTerminal: DevNotice?
    @State private var showingFullLog = false
    /// 从概览「去处理」过来的那一项：高亮、勾上（是你点的）。
    @State private var focusedID: String?
    /// 点「去处理」时这一页还没有结果：等第一次结果出来再勾一次；用户中途动过勾选就作废。
    @State private var focusPending = CleanupFocusPending()
    /// 确认时正在检查：什么都没动，要如实说出来。
    @State private var busyNotice: String?

    private var report: DevCleanupReport { dev.report }
    private var selectable: Set<String> { Set(report.candidates.filter { $0.blockedBy == nil }.map(\.id)) }
    /// 默认零选中：规则只给建议，删什么由你勾。点「全选建议项」才按规则勾上。
    private var selection: Set<String> {
        get { (chosen ?? []).intersection(selectable) }
        nonmutating set {
            // 用户自己动了勾选：「去处理」还没兑现的补勾作废，绝不能把他取消的又勾回来。
            focusPending.cancel()
            chosen = newValue
        }
    }
    private var selectedSize: Int64 { report.totalSize(of: selection) }
    private var selectionHasTrashOnly: Bool {
        report.candidates.contains { selection.contains($0.id) && $0.trashOnly }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !dev.hasHomeAccess && !dev.grantedRoots.isEmpty {
                locationsBar
                Divider()
            }
            if dev.grantedRoots.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "授权一次，分析整个个人文件夹"), systemImage: "lock.open")
                } description: {
                    Text("Tidy Mac 在沙盒里运行，只能读你选过的文件夹。授权个人文件夹后，可以看到空间都在哪、找出个人文件夹里可以清理的缓存，也能直接选择其中的整理目录；清理前都会让你确认，自动整理只在你开启过的目录里运行。")
                } actions: {
                    Button(String(localized: "授权个人文件夹…")) { Task { await dev.grantHome() } }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxHeight: .infinity)
            } else if dev.isScanning && report.candidates.isEmpty && report.notices.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在计算各个缓存的大小…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
            Divider()
            actionBar
        }
        .task {
            if dev.report.scannedAt == .distantPast {
                await dev.scan()
            } else if dev.rescanState.consume() {
                await dev.scan(requireFresh: true)
            } else {
                dev.measureMissingNotices()
            }
        }
        .onChange(of: report.scannedAt) { _, _ in
            // 重查不清空勾选：还在列表里、现在还能选的留着；已经不在列表里的由 selectable 过滤掉。
            // 「去处理」带来的那一项如果还没勾上（进页面时列表还没有结果），等第一次结果出来再勾一次。
            busyNotice = nil
            if let id = focusPending.consume(selectable: selectable) {
                chosen = [id]
            } else if let current = chosen {
                chosen = RescanSelectionPolicy.selectionAfterRescan(current, selectable: selectable)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 确认框开着时重查会让里面的数量和大小在眼皮底下变：等关掉再说（这一次机会留着）。
            guard !confirming, dev.rescanState.consume() else { return }
            // 终端里的删除是在刚才那次扫描之后发生的：必须扫一次之后才开始的结果，不能接上旧的那次。
            Task { await dev.scan(requireFresh: true) }
        }
        .sheet(isPresented: $showingFullLog) {
            DevCleanupLogSheet(
                title: String(localized: "开发者缓存清理记录"),
                subtitle: String(localized: "移到废纸篓的，可以在废纸篓里「放回原处」；直接删除的不能恢复。"),
                entries: dev.log
            )
        }
        .confirmationDialog(
            String(localized: "在「终端」中运行这条命令？"),
            isPresented: Binding(get: { pendingTerminal != nil }, set: { if !$0 { pendingTerminal = nil } }),
            titleVisibility: .visible,
            presenting: pendingTerminal
        ) { notice in
            Button(String(localized: "在终端中运行")) { runInTerminal(notice) }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: { notice in
            Text(Self.terminalExplanation(notice))
        }
        .confirmationDialog(
            String(localized: "清理 \(selection.count) 项缓存（\(FileInspection.formatBytes(selectedSize))）？"),
            isPresented: $confirming, titleVisibility: .visible
        ) {
            Button(String(localized: "移到废纸篓")) {
                let ids = selection
                focusedID = nil
                Task { await runTrash(ids: ids) }
            }
            if !selectionHasTrashOnly {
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
        if await dev.trash(ids: ids, permanently: permanently) {
            busyNotice = nil
        } else if dev.isScanning || dev.isCleaning {
            busyNotice = CleanupBusyNotice.text
        }
    }

    /// 确认框的说明：会再核对什么、能不能恢复；有只能移到废纸篓的项、磁盘快满时各加一句。
    private var confirmMessage: String {
        Self.confirmMessage(selected: report.candidates.filter { selection.contains($0.id) },
                            diskLow: overview?.isDiskLow == true)
    }

    static func confirmMessage(selected: [DevCandidate], diskLow: Bool = false) -> String {
        let trashOnly = selected.filter(\.trashOnly)
        let mixed = !trashOnly.isEmpty && trashOnly.count < selected.count
        // 只要有只能移到废纸篓的项，这一批就不提供直接删除（见确认框的按钮）。
        let canDeleteDirectly = trashOnly.isEmpty
        var sentences: [String] = []
        // 混选：说清楚是哪几项让「直接删除」这次不可用，不然看起来整批都只能进废纸篓。
        if mixed {
            let names = trashOnly.map { title(for: $0) }.formatted(.list(type: .and))
            sentences.append(String(localized: "其中 \(trashOnly.count) 项（\(names)）只能移到废纸篓，所以这次不提供直接删除；取消勾选它们后可以直接删除其余的。"))
        }
        // 「工具会自己重建」只对真的会重建的缓存说：下载的更新包、旧版本、日志要重新下载或者根本不会回来。
        if !selected.isEmpty, selected.allSatisfy({ !Self.notRebuiltTargetIDs.contains($0.targetID) }) {
            sentences.append(String(localized: "这些都是缓存，工具下次用到时会自己重建，删除前会再核对一遍。"))
        } else {
            sentences.append(String(localized: "删除前会再核对一遍。"))
        }
        if selected.contains(where: { $0.targetID == "updates.bundleMigration" }) {
            sentences.append(String(localized: "选中的里面有还没安装的 App 更新：删掉后待安装的更新会被取消，需要重新下载。"))
        }
        if canDeleteDirectly {
            sentences.append(String(localized: "直接删除会马上腾出空间，不能恢复；移到废纸篓的话，要清空废纸篓后才腾出空间，清空之前可以「放回原处」。"))
        } else if mixed {
            sentences.append(String(localized: "清空废纸篓之前可以「放回原处」，清空后才会腾出空间。"))
        } else {
            sentences.append(String(localized: "选中的项目只能移到废纸篓，不提供直接删除；清空废纸篓之前可以「放回原处」，清空后才会腾出空间。"))
        }
        if diskLow {
            // 没有直接删除可选时，不能还劝人直接删除腾空间。
            sentences.append(canDeleteDirectly ? CleanupOverviewView.lowDiskWarning : CleanupOverviewView.lowDiskTrashWarning)
        }
        return LocalizedText.sentences(sentences)
    }

    /// 概览里点了「去处理」：勾上那一项（能选的话）、滚过去。
    private func focus(_ id: String, proxy: ScrollViewProxy) {
        focusedID = id
        if selectable.contains(id) {
            chosen = [id]
        } else if report.scannedAt == .distantPast {
            // 这一页还没有结果：等第一次结果出来再勾一次；用户中途动过勾选就作废。
            focusPending.request(id)
        }
        scrollToCleanupFocus(id, with: proxy)
    }

    private func focusBackground(_ id: String) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(focusedID == id ? TidyPalette.accent.opacity(0.12) : Color.clear)
    }

    // MARK: 位置

    private var locationsBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("已授权的位置")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "改成一次授权整个个人文件夹…")) { Task { await dev.grantHome() } }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(DevRoot.individuallyGrantable) { root in
                        let granted = dev.grantedRoots.contains(root)
                        Button {
                            if !granted { Task { await dev.grant(root) } }
                        } label: {
                            Label(root.displayPath, systemImage: granted ? "checkmark.circle.fill" : "plus.circle")
                                .font(.caption.monospaced())
                        }
                        .buttonStyle(.bordered)
                        .tint(granted ? TidyPalette.accent : .secondary)
                        .help(granted ? String(localized: "已授权") : String(localized: "点一下授权这个位置"))
                    }
                }
            }
            Text("Cargo、Gradle、Android 模拟器、NuGet、Dart pub 的缓存要授权整个个人文件夹后才能检查。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 列表

    private var list: some View {
        ScrollViewReader { proxy in
        List {
            if let terminalNote = dev.terminalNote {
                Label(terminalNote, systemImage: "terminal")
                    .font(.callout)
                    .foregroundStyle(.tint)
                    .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            }
            if dev.logSaveFailed {
                Label(String(localized: "无法保存清理记录。"), systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            }
            if let busyNotice {
                Label(busyNotice, systemImage: "clock")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            }
            if let result = dev.lastResult {
                let warning = Self.resultSymbol(result) != "checkmark.circle"
                Label(Self.resultText(result), systemImage: Self.resultSymbol(result))
                    .font(.callout)
                    .foregroundStyle(warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                    .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            }
            // 对应 App 正在运行的项不能选：每个 App 只给一条「退出后重新检查」，不一行一行地列（规则 4）。
            let blockedApps = report.blockedApps
            if !blockedApps.isEmpty {
                Section {
                    ForEach(blockedApps) { blockedAppRow($0) }
                } header: {
                    Text("正在运行的 App：它们的缓存现在不能清理")
                        .font(.callout.weight(.semibold))
                }
            }
            // 最近用过的（规则 13）照常列在各组里，只是灰着不能选，并写明原因。
            let groups = Dictionary(grouping: report.candidates.filter { $0.blockedBy == nil || $0.isInUseBlock }, by: \.group)
                .sorted { $0.key < $1.key }
            ForEach(groups, id: \.key) { group, items in
                Section {
                    ForEach(items.sorted { $0.size > $1.size }) { row($0) }
                } header: {
                    groupHeader(group, items: items)
                }
            }
            if !report.notices.isEmpty {
                Section {
                    ForEach(report.notices.sorted { ($0.size ?? -1) > ($1.size ?? -1) }) { notice($0) }
                } header: {
                    Text("只给建议、或不会清理的位置")
                        .font(.callout.weight(.semibold))
                }
            }
            if !dev.log.isEmpty {
                Section {
                    Text("最近清理的缓存（移到废纸篓的，可以在废纸篓里「放回原处」；直接删除的不能恢复）")
                        .listNoteTitle()
                    ForEach(dev.log.prefix(5)) { entry in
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
        .tidyAnimation(value: report.candidates.map(\.id))
        .tidyAnimation(value: report.notices.map(\.size))
        .tidyAnimation(value: dev.lastResult?.moved)
        .onCleanupFocus(.developer) { focus($0, proxy: proxy) }
        }
    }

    private func blockedAppRow(_ app: DevCleanupReport.BlockedApp) -> some View {
        let name = Self.appName(app.bundleID)
        return HStack(spacing: 10) {
            Image(systemName: "pause.circle")
                .foregroundStyle(.orange)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "\(name) 正在运行"))
                Text(String(localized: "退出 \(name) 后重新检查：它的 \(app.count) 项缓存就能清理。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(FileInspection.formatBytes(app.size))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            Button(String(localized: "重新检查")) {
                dev.rescanState = RescanOnActivateState()
                Task { await dev.scan(requireFresh: true) }
            }
                .controlSize(.small)
                .disabled(dev.isScanning || dev.isCleaning)
                .accessibilityLabel(Self.blockedAppRecheckLabel(appName: name))
        }
        .padding(.vertical, 2)
        .id(LargestItem.blockedAppID(app.bundleID))
        .background(focusBackground(LargestItem.blockedAppID(app.bundleID)))
    }

    static func blockedAppRecheckLabel(appName: String) -> String {
        String(localized: "退出 \(appName) 后重新检查")
    }

    private func groupHeader(_ group: DevCandidate.Group, items: [DevCandidate]) -> some View {
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        let ids = Set(items.filter { $0.blockedBy == nil }.map(\.id))
        let allSelected = !ids.isEmpty && ids.isSubset(of: selection)
        return HStack(spacing: 6) {
            Image(systemName: Self.symbol(for: group)).foregroundStyle(.tint)
            Text(Self.title(for: group)).font(.callout.weight(.semibold))
            Text(String(localized: "\(items.count) 个 · \(FileInspection.formatBytes(total))"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if !ids.isEmpty {
                Button(allSelected ? String(localized: "全不选") : String(localized: "全选")) {
                    var current = selection
                    if allSelected { current.subtract(ids) } else { current.formUnion(ids) }
                    selection = current
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        }
        .padding(.vertical, 4)
    }

    private func row(_ candidate: DevCandidate) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { selection.contains(candidate.id) },
                set: { on in
                    var current = selection
                    if on { current.insert(candidate.id) } else { current.remove(candidate.id) }
                    selection = current
                }
            )) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(candidate.blockedBy != nil)
            .accessibilityLabel(String(localized: "选择 \(Self.title(for: candidate))"))

            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title(for: candidate))
                    .lineLimit(1)
                Text(Self.detail(for: candidate))
                    .font(.caption)
                    .foregroundStyle(candidate.blockedBy == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            Text(FileInspection.formatBytes(candidate.size))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .opacity(candidate.blockedBy == nil ? 1 : 0.6)
        .background(focusBackground(candidate.id))
    }

    private func notice(_ notice: DevNotice) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: notice.isProtected ? "lock.fill" : "lightbulb")
                .foregroundStyle(notice.isProtected ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(Self.noticeTitle(notice))
                    Spacer()
                    if !notice.measuresSize {
                        // 规则 10：不显示大小，免得看起来能腾出这么多。
                        EmptyView()
                    } else if let size = notice.size {
                        Text(FileInspection.formatBytes(size))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                    } else if dev.isMeasuringNotices || dev.isScanning {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("计算中…")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    } else {
                        Text(verbatim: "—")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                Text(Self.noticeExplanation(notice.targetID))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let command = notice.command {
                    HStack(spacing: 6) {
                        Text(verbatim: command)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                        // 只有目录表写死的命令能在终端里运行；按项生成的（Android 模拟器）只给你复制。
                        if TerminalLauncher.isAllowed(command) {
                            Button(String(localized: "在终端中运行…")) { pendingTerminal = notice }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                        }
                        Button(copiedCommand == command ? String(localized: "已复制") : String(localized: "复制")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(command, forType: .string)
                            copiedCommand = command
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
                // 这一项在本 App 的另一页处理：给一个按钮直接过去，不指给别的 App。
                if let scope = Self.noticeRoute(notice.targetID), let openScope {
                    Button(String(localized: "前往「AI 会话」")) { openScope(scope) }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(.vertical, 3)
        .background(focusBackground(notice.id))
    }

    // MARK: 底部

    private var actionBar: some View {
        HStack(spacing: 10) {
            Text(selection.isEmpty
                 ? String(localized: "未选择缓存")
                 : String(localized: "已选择 \(selection.count) 项 · \(FileInspection.formatBytes(selectedSize))"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .tidyNumeric(selection.count)
            Spacer()
            if dev.isScanning || dev.isCleaning { ProgressView().controlSize(.small) }
            Button(String(localized: "全选建议项")) { selection = report.preselectedIDs }
                .disabled(dev.isScanning || dev.isCleaning || report.preselectedIDs.isEmpty)
            Button(String(localized: "重新检查")) {
                dev.rescanState = RescanOnActivateState()
                Task { await dev.scan(requireFresh: true) }
            }
                .disabled(dev.isScanning || dev.isCleaning || dev.grantedRoots.isEmpty)
            Button(String(localized: "清理…")) {
                overview?.refreshCapacity()
                confirming = true
            }
                .buttonStyle(.borderedProminent)
                .disabled(selection.isEmpty || dev.isCleaning || dev.isScanning)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func runInTerminal(_ notice: DevNotice) {
        guard let command = notice.command else { return }
        switch TerminalLauncher.run(command) {
        case .ranInTerminal:
            dev.terminalNote = String(localized: "已在「终端」中运行。回到 Tidy Mac 时会重新检查；命令还没跑完的话，等它结束后点「重新检查」。")
            dev.rescanState.arm()
        case .copiedAndOpenedTerminal:
            dev.terminalNote = String(localized: "没能控制「终端」：命令已复制，在打开的终端窗口里粘贴并按回车。回到 Tidy Mac 时会重新检查；命令还没跑完的话，等它结束后点「重新检查」。")
            dev.rescanState.arm()
        case .refused:
            dev.terminalNote = nil
        }
    }

    static func terminalExplanation(_ notice: DevNotice) -> String {
        switch notice.targetID {
        case "go.buildCache":
            String(localized: "这个目录里有非空的 fuzz 语料库，或无法确认里面的 fuzz 目录，不会整项清理以免丢掉不会重新生成的测试输入。请在终端运行 go clean -cache，它只清构建缓存、保留 fuzz 语料库。")
        case "simulator.devices":
            String(localized: "将运行 xcrun simctl delete unavailable：只删除对应系统版本已经卸载、无法再使用的模拟器设备，能用的设备不受影响。删除后不能从废纸篓恢复。")
        case "simulator.testDevices":
            String(localized: "将运行 xcrun simctl --set testing delete all：删除 Xcode 跑测试时复制的设备副本，下次跑测试会自动重新创建。请确认现在没有正在跑的测试。删除后不能从废纸篓恢复。")
        case "pnpm.store":
            String(localized: "将运行 pnpm store prune：只移除没有任何项目引用的包，不会影响正在使用的项目。删除后不能从废纸篓恢复。")
        default:
            notice.command ?? ""
        }
    }

    /// 清理结果那一行。没动的项目要说出来：全部没动时写明「没有移动／删除任何项目」，不能只报 0 项；
    /// 没动的原因不止「App 在运行」（还有移到废纸篓失败、没授权、最近用过），所以只写中性的几种可能。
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
            sentences.append(String(localized: "有 \(result.skipped) 项没有动：在确认后发生了变化、对应 App 还在运行，或没能移动／删除。"))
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

    // MARK: 文案

    /// 删掉后不会自己回来的项：下载好的更新包、旧版本、日志、要重新下载的浏览器和镜像、旧的设备支持文件（要重新连上运行该系统版本的设备才会再复制）。
    /// 确认框不能把它们说成「工具会自己重建的缓存」。
    static let notRebuiltTargetIDs: Set<String> = [
        "updates.bundleMigration", "updates.electron", "updates.shipit", "updates.googleUpdater", "updates.traeCN",
        "lark.update", "simulator.orphanLogs", "cursor.agentVersions", "claude.code", "claude.codeVM",
        "gradle.daemonLogs", "codex.logs", "playwright.browsers", "claude.coworkVM",
        "xcode.deviceSupport.iOS", "xcode.deviceSupport.watchOS", "xcode.deviceSupport.tvOS", "xcode.deviceSupport.visionOS",
    ]

    static func title(for group: DevCandidate.Group) -> String {
        switch group {
        case .xcode: String(localized: "Xcode")
        case .packageManagers: String(localized: "包管理器")
        case .aiTools: String(localized: "AI 工具")
        case .otherApps: String(localized: "其他 App")
        }
    }

    static func symbol(for group: DevCandidate.Group) -> String {
        switch group {
        case .xcode: "hammer"
        case .packageManagers: "shippingbox"
        case .aiTools: "sparkles"
        case .otherApps: "app.badge"
        }
    }

    static func title(for candidate: DevCandidate) -> String {
        switch candidate.targetID {
        case "xcode.derivedData" where candidate.isSharedCache: String(localized: "共享编译缓存：\(candidate.name)")
        case "xcode.derivedData": String(localized: "构建缓存：\(candidate.name)")
        case let id where id.hasPrefix("xcode.deviceSupport"): String(localized: "设备支持文件：\(candidate.name)")
        case "xcode.cache": String(localized: "Xcode 缓存")
        case "claude.electronCache", "antigravity.electronCache", "cursor.electronCache", "manus.electronCache",
             "grok.electronCache", "codex.electronCache.default", "codex.electronCache.browserApp":
            String(localized: "\(ownerName(candidate.owner)) 缓存：\(candidate.electronCacheName)")
        case "claude.iosSim.builds": String(localized: "Claude iOS 模拟器的构建输出：\(String(candidate.name.prefix(8)))")
        case "claude.iosSim.cache": String(localized: "Claude iOS 模拟器的共享编译缓存")
        case "claude.coworkVM": String(localized: "Claude Cowork 虚拟机镜像：\(candidate.name)")
        case "claude.code": String(localized: "Claude Code 旧版本：\(candidate.name)")
        case "claude.codeVM": String(localized: "Claude Code VM 旧版本：\(candidate.name)")
        case "cursor.cachedData": String(localized: "Cursor 旧版本的代码缓存：\(String(candidate.name.prefix(8)))")
        case "cursor.agentVersions": String(localized: "cursor-agent 旧版本：\(candidate.name)")
        case "playwright.browsers": String(localized: "Playwright 浏览器：\(candidate.name)")
        case "antigravity.appCache": String(localized: "Antigravity 缓存（下载与更新）")
        case "antigravity.scratchDerivedData": String(localized: "Antigravity 临时构建数据：\(candidate.name)")
        case "npm.npx": String(localized: "npx 下载的包：\(candidate.label ?? candidate.name)")
        case "pnpm.cache": String(localized: "pnpm 缓存：\(candidate.name)")
        case "python.bytecode": String(localized: "Python 字节码缓存")
        case "cargo.registrySrc": String(localized: "Cargo 解压的依赖源码")
        case "cargo.registryCache": String(localized: "Cargo 下载的依赖压缩包")
        case "cargo.gitCheckouts": String(localized: "Cargo 的 git 依赖副本")
        case "gradle.versionCaches": String(localized: "Gradle \(candidate.name) 缓存")
        case "gradle.modules": String(localized: "Gradle 下载的依赖")
        case "gradle.daemonLogs": String(localized: "Gradle 守护进程日志：\(candidate.name)")
        case "nuget.packages": String(localized: "NuGet 全局包缓存")
        case "nuget.httpCache": String(localized: "NuGet HTTP 缓存")
        case "dart.pubCache": String(localized: "Dart pub 包缓存")
        case "lark.update": String(localized: "Lark 下载好的更新：\(candidate.name)")
        case "codex.logs": String(localized: "Codex 日志")
        case "updates.bundleMigration":
            String(localized: "待安装的 App 更新：\(appDisplayName(forUpdateFolder: candidate.name))")
        case "updates.googleUpdater": String(localized: "Google 更新程序缓存")
        case "updates.electron", "updates.shipit", "updates.traeCN":
            String(localized: "已下载的 App 更新：\(appDisplayName(forUpdateFolder: candidate.name))")
        case "appleML.e5bundlecache":
            String(localized: "编译模型缓存：\(candidate.parentDirectoryName)")
        case "chrome.cache", "chrome.codeCache":
            String(localized: "Chrome 缓存：\(candidate.profileAndName)")
        case "androidStudio.index":
            String(localized: "Android Studio 索引：\(candidate.parentDirectoryName)")
        case "firefox.cache": String(localized: "Firefox 缓存：\(candidate.profileAndName)")
        case "swiftpm.cache": String(localized: "Swift 包缓存")
        case "simulator.orphanLogs": String(localized: "已删除模拟器的日志：\(String(candidate.name.prefix(8)))")
        case "android.avdSnapshots":
            String(localized: "Android 模拟器快照：\(candidate.avdName)")
        default: String(localized: "\(ownerName(candidate.owner)) 缓存")
        }
    }

    /// 纯计算，标成 `nonisolated` 让测试可以在非主线程调用。
    nonisolated static func detail(for candidate: DevCandidate) -> String {
        if candidate.isPlaywrightInUse {
            if let project = candidate.label, !project.isEmpty {
                return String(localized: "仍被项目 \(project) 使用：保留")
            }
            return String(localized: "无法确认是否仍被项目使用（链接不可读或超出授权范围）：暂不清理")
        }
        if candidate.isRecentlyUsed {
            if candidate.targetID == "antigravity.scratchDerivedData" {
                return String(localized: "所属对话一小时内还在活动：稍后再清理")
            }
            return String(localized: "最近三天内用过：过几天再清理")
        }
        if candidate.isBuildRunning {
            return String(localized: "正在构建（有编译器或 xcodebuild 在运行）：构建结束后再清理")
        }
        if candidate.isRecentlyActive {
            return String(localized: "里面最近有改动，当作正在用：过几天再清理")
        }
        if candidate.deepCheckIncomplete {
            return String(localized: "文件太多，没能全部检查：确认最近不用再清理")
        }
        if candidate.isProcessRunning {
            return String(localized: "对应的程序可能正在运行（或无法检查运行状态）：退出后再清理")
        }
        if candidate.isAVDInUse {
            return String(localized: "这个 Android 模拟器可能正在运行（或无法确认锁状态）：关闭模拟器后再清理")
        }
        if let blocked = candidate.blockedBy {
            return String(localized: "\(appName(blocked)) 正在运行：退出后再清理")
        }
        if candidate.targetID == "simulator.orphanLogs" {
            return String(localized: "~/\(candidate.homeRelativePath) · 已不存在的模拟器的日志。移到废纸篓可以放回；直接删除不能撤销，但不会丢其他东西，只少了旧日志")
        }
        if candidate.targetID == "android.avdSnapshots" {
            return String(localized: "~/\(candidate.homeRelativePath) · 快速启动快照。移到废纸篓可以放回；直接删除不能撤销，但下次关闭模拟器会自动重新生成（下次启动会冷启动，慢一两分钟）。在 Android Studio 里用「Cold Boot Now」也有同样效果")
        }
        if candidate.targetID == "nuget.packages" || candidate.targetID == "nuget.httpCache" {
            return String(localized: "~/\(candidate.homeRelativePath) · 等效命令：dotnet nuget locals all --clear。移到废纸篓可以放回；直接删除不能恢复，下次 restore 时会重新下载（需要联网）")
        }
        if candidate.targetID == "dart.pubCache" {
            return String(localized: "~/\(candidate.homeRelativePath) · 等效命令：dart pub cache clean。移到废纸篓可以放回；直接删除不能恢复，下次 pub get 时会重新下载（需要联网）")
        }
        if candidate.targetID == "appleML.e5bundlecache" {
            return String(localized: "~/\(candidate.homeRelativePath) · 编译后的模型缓存，下次使用时会自动重新生成。移到废纸篓可以放回；直接删除不能恢复，但不会丢东西")
        }
        if candidate.targetID == "updates.bundleMigration" {
            return String(localized: "~/\(candidate.homeRelativePath) · 未完成的更新包，移到废纸篓可以放回；直接删除不能恢复，待安装的更新会被取消并需要重新下载")
        }
        if candidate.targetID == "updates.googleUpdater" {
            return String(localized: "~/\(candidate.homeRelativePath) · Google 更新包缓存，移到废纸篓可以放回；直接删除不能恢复，下次更新会重新下载")
        }
        if candidate.targetID == "androidStudio.index" {
            return String(localized: "~/\(candidate.homeRelativePath) · 下次打开 Android Studio 时会重新建立索引。")
        }
        if candidate.isSharedCache {
            // 所有项目共用：下次任何构建都会重新生成。废纸篓里的可以放回；直接删除不能恢复，但不会丢东西。
            return String(localized: "~/\(candidate.homeRelativePath) · 共享编译缓存，下次构建会重新生成（第一次构建会慢一些）。移到废纸篓可以放回；直接删除不能恢复，但不会丢东西")
        }
        if candidate.targetID == "claude.coworkVM" {
            return String(localized: "~/\(candidate.homeRelativePath) · Claude Cowork 虚拟机系统镜像，只移到废纸篓；下次使用 Cowork 时会重新下载约 1.4 GB，也可在 Finder 中「放回原处」")
        }
        if candidate.targetID == "claude.code" || candidate.targetID == "claude.codeVM" {
            return String(localized: "~/\(candidate.homeRelativePath) · 旧版本缓存，删了下次需要时会重新下载")
        }
        if candidate.targetID == "cursor.agentVersions" {
            return String(localized: "~/\(candidate.homeRelativePath) · 未被 cursor-agent 链接指向的旧版本或半成品下载；移到废纸篓可以放回，直接删除不能恢复，可用 cursor-agent update 重新下载")
        }
        if candidate.targetID == "playwright.browsers" {
            return String(localized: "~/\(candidate.homeRelativePath) · 没有登记过的项目在用这个版本，只移到废纸篓；需要时可运行 npx playwright install 重新下载")
        }
        if candidate.targetID == "antigravity.scratchDerivedData" {
            return String(localized: "~/\(candidate.homeRelativePath) · Antigravity 对话 scratch 里的 Xcode 构建数据，只移到废纸篓；下次构建会重新生成")
        }
        if candidate.targetID.hasPrefix("claude.iosSim") {
            // 构建输出：下次构建会重新生成。废纸篓里的可以放回；直接删除不能恢复，但什么都不会丢。
            return candidate.isOrphan
                ? String(localized: "~/\(candidate.homeRelativePath) · 源项目已经不存在。构建输出，移到废纸篓可以放回；直接删除不能恢复，但不会丢东西")
                : String(localized: "~/\(candidate.homeRelativePath) · 构建输出，下次 iOS 模拟器构建会重新生成（第一次会慢一些）。移到废纸篓可以放回；直接删除不能恢复，但不会丢东西")
        }
        if candidate.targetID == "xcode.derivedData", candidate.isOrphan {
            // 规则 15：源项目已经不在（DerivedData 的 info.plist 里记的路径不在了），这份数据不会再被用到。
            return String(localized: "~/\(candidate.homeRelativePath) · 源项目已经不存在，这份构建缓存不会再被用到。移到废纸篓可以放回；直接删除不能恢复，但不会丢东西")
        }
        // 规则 9：这台设备最新的设备支持文件不算建议项；修改时间是复制符号的时间，不代表最近有没有用。
        if candidate.targetID.hasPrefix("xcode.deviceSupport") {
            if candidate.isPreselected {
                return String(localized: "~/\(candidate.homeRelativePath) · 这个型号已有更新的版本。删掉后，只有再连上运行这个系统版本的设备才会重新复制；还要分析该版本的崩溃日志就保留")
            }
            return String(localized: "这台设备最新的版本：删了下次连上调试时 Xcode 会重新复制几 GB")
        }
        let modified = candidate.modifiedAt.formatted(date: .abbreviated, time: .omitted)
        return String(localized: "~/\(candidate.homeRelativePath) · 最后改动于 \(modified)")
    }

    static func ownerName(_ owner: DevTarget.Owner) -> String {
        switch owner {
        case .xcode: "Xcode"
        case .npm: "npm"
        case .yarn: "Yarn"
        case .pnpm: "pnpm"
        case .pip: "pip"
        case .homebrew: "Homebrew"
        case .cocoapods: "CocoaPods"
        case .go: "Go"
        case .uv: "uv"
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .simulator: String(localized: "模拟器")
        case .appUpdates: String(localized: "App 更新")
        case .chrome: "Chrome"
        case .firefox: "Firefox"
        case .swiftpm: "SwiftPM"
        case .huggingface: "Hugging Face"
        case .playwright: "Playwright"
        case .cursor: "Cursor"
        case .manus: "Manus"
        case .grok: "Grok Bot"
        case .lark: "Lark"
        case .python: "Python"
        case .cargo: "Cargo"
        case .gradle: "Gradle"
        case .android: "Android"
        case .nuget: "NuGet"
        case .dart: "Dart"
        case .appleML: "CoreML"
        case .androidStudio: "Android Studio"
        }
    }

    /// bundle ID → 已安装 App 的显示名；找不到时显示 ID 本身。
    static func appName(_ bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    /// 「com.anthropic.claudefordesktop.ShipIt」→「Claude」；「manus-updater」→「manus」。
    static func appDisplayName(forUpdateFolder name: String) -> String {
        if name.hasSuffix(".ShipIt") { return appName(String(name.dropLast(".ShipIt".count))) }
        if name.hasSuffix(".BundleMigration") { return appName(String(name.dropLast(".BundleMigration".count))) }
        if name.hasSuffix("-updater") { return String(name.dropLast("-updater".count)) }
        return name
    }

    static func noticeTitle(_ notice: DevNotice) -> String {
        switch notice.targetID {
        case "go.buildCache": String(localized: "Go 构建缓存（可能含 fuzz 语料）")
        case "android.avd": String(localized: "Android 模拟器：\(notice.name.replacingOccurrences(of: ".avd", with: ""))")
        case "pnpm.store": String(localized: "pnpm 全局存储：\(notice.name)")
        case "simulator.devices": String(localized: "模拟器设备")
        case "simulator.testDevices": String(localized: "测试用的设备副本")
        case "codex.sessions": String(localized: "Codex 会话记录")
        case "huggingface.models": String(localized: "Hugging Face 模型")
        case "xcode.archives": String(localized: "Xcode 归档")
        default: notice.targetID
        }
    }

    /// 只给建议的项里，由本 App 另一页处理的：Codex 会话记录在「AI 会话」页列出、确认后移到废纸篓。
    static func noticeRoute(_ targetID: String) -> CleanupWindow.CleanupScope? {
        targetID == "codex.sessions" ? .aiSessions : nil
    }

    static func noticeExplanation(_ targetID: String) -> String {
        switch targetID {
        case "go.buildCache":
            String(localized: "这个目录里有非空的 fuzz 语料库，或无法确认里面的 fuzz 目录，不会整项清理以免丢掉不会重新生成的测试输入。请在终端运行 go clean -cache，它只清构建缓存、保留 fuzz 语料库。")
        case "simulator.devices":
            String(localized: "每台模拟器占多少、多久没用，请到「模拟器」页查看和删除。下面的命令只删除系统版本已经卸载、无法再用的设备，通常腾不出多少空间。")
        case "android.avd":
            String(localized: "模拟器里装着 App 和数据，删了就没了。不用的话，在 Android Studio 的 Device Manager 里删除，或在终端运行下面的命令（需要 Android SDK 的命令行工具）：")
        case "pnpm.store":
            String(localized: "无法安全确认是否有项目通过符号链接在使用这个全局存储，只提供建议。请在终端运行 pnpm store prune，只移除未被引用的包。")
        case "simulator.testDevices":
            String(localized: "跑测试时 Xcode 临时复制的模拟器，通常可以全部删除。由模拟器服务管理，请在终端运行：")
        case "codex.sessions":
            String(localized: "会话记录在「AI 会话」页处理：在那里看清每个会话，确认后移到废纸篓（可以从废纸篓放回），并记下用量。")
        case "huggingface.models":
            String(localized: "下载的模型文件，删了要重新下载很久。不会清理。")
        case "xcode.archives":
            String(localized: "App 归档，用来分析崩溃报告。不会清理。")
        default:
            ""
        }
    }
}

private extension DevCandidate {
    /// 「…/Antigravity/Partitions/hub-browser-55d7c036/Code Cache」→「hub-browser-55d7c036/Code Cache」；
    /// 「…/Claude/Cache」→「Cache」；「…/Claude/Service Worker/CacheStorage」→「Service Worker」。
    var electronCacheName: String {
        let parts = homeRelativePath.split(separator: "/").map(String.init)
        // Codex 的缓存在 Caches/Codex/<配置文件夹>/…：保留配置文件夹，不然 Default 和 codex-browser-app 里的 Cache 分不清。
        if let codex = parts.firstIndex(of: "Codex"), codex > 0, parts[codex - 1] == "Caches", codex + 1 < parts.count {
            return parts[(codex + 1)...].joined(separator: "/")
        }
        var tail = parts
        if tail.last == "CacheStorage", tail.dropLast().last == "Service Worker" { tail.removeLast() }
        if let index = tail.lastIndex(of: "Partitions"), index + 1 < tail.count {
            return tail[(index + 1)...].joined(separator: "/")
        }
        return tail.last ?? name
    }

    /// 「Caches/Google/Chrome/Default/Cache」→「Default/Cache」。
    var profileAndName: String {
        let parts = homeRelativePath.split(separator: "/")
        return parts.suffix(2).joined(separator: "/")
    }

    /// 「.android/avd/Pixel_9.avd/snapshots/default_boot」→「Pixel_9」。
    var avdName: String {
        let folder = URL(fileURLWithPath: "/" + homeRelativePath).deletingLastPathComponent().deletingLastPathComponent()
        return folder.deletingPathExtension().lastPathComponent
    }

    /// 「Library/Caches/probe/com.apple.e5rt.e5bundlecache」→「probe」。
    var parentDirectoryName: String {
        ((homeRelativePath as NSString).deletingLastPathComponent as NSString).lastPathComponent
    }
}
