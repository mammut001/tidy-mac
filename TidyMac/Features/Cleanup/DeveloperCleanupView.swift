import AppKit
import SwiftUI

/// 清理窗口的「开发者空间」：Xcode、包管理器和 AI 工具的缓存。
struct DeveloperCleanupView: View {
    @Environment(DevCleanupModel.self) private var dev
    /// 概览（可选：单独显示这一页时没有，例如测试里）。
    @Environment(CleanupOverviewModel.self) private var overview: CleanupOverviewModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var chosen: Set<String>?
    @State private var confirming = false
    @State private var copiedCommand: String?
    /// 等你确认要在终端里运行的那一项。
    @State private var pendingTerminal: DevNotice?
    @State private var terminalNote: String?
    /// 在终端里运行过命令：回到 Tidy Mac 时自动重新检查。
    @State private var rescanOnActivate = false
    /// 从概览「去处理」过来的那一项：高亮、勾上（是你点的）。
    @State private var focusedID: String?
    /// 点「去处理」时正在扫描：扫完再勾一次（扫完会清空勾选）。
    @State private var reapplyFocus: String?

    private var report: DevCleanupReport { dev.report }
    private var selectable: Set<String> { Set(report.candidates.filter { $0.blockedBy == nil }.map(\.id)) }
    /// 默认零选中：规则只给建议，删什么由你勾。点「全选建议项」才按规则勾上。
    private var selection: Set<String> {
        get { (chosen ?? []).intersection(selectable) }
        nonmutating set { chosen = newValue }
    }
    private var selectedSize: Int64 { report.totalSize(of: selection) }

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
                    Text("Tidy Mac 在沙盒里运行，只能读你选过的文件夹。选一次你的个人文件夹，就能看到空间都在哪、找出所有可以清理的缓存，以后不用再选。只读取和计算大小，移动任何东西前都会让你确认。")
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
        .task { if dev.report.scannedAt == .distantPast { await dev.scan() } }
        .onChange(of: report.scannedAt) { _, _ in
            chosen = reapplyFocus.map { [$0] }
            reapplyFocus = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard rescanOnActivate else { return }
            rescanOnActivate = false
            Task { await dev.scan() }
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
                Task { await dev.trash(ids: ids) }
            }
            Button(String(localized: "直接删除，马上腾出空间"), role: .destructive) {
                let ids = selection
                focusedID = nil
                Task { await dev.trash(ids: ids, permanently: true) }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
    }

    /// 确认框的说明；磁盘快满时加一句：移到废纸篓腾不出空间。
    private var confirmMessage: String {
        LocalizedText.sentences([
            String(localized: "这些都是工具会自己重建的缓存，删除前会再核对一遍。直接删除会马上腾出空间；移到废纸篓的话，要清空废纸篓后才腾出空间，清空之前可以「放回原处」。"),
            overview?.isDiskLow == true ? CleanupOverviewView.lowDiskWarning : "",
        ])
    }

    /// 概览里点了「去处理」：勾上那一项（能选的话）、滚过去。
    private func focus(_ id: String, proxy: ScrollViewProxy) {
        focusedID = id
        if selectable.contains(id) {
            chosen = [id]
            if dev.isScanning { reapplyFocus = id }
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
                    ForEach(DevRoot.allCases) { root in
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
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 列表

    private var list: some View {
        ScrollViewReader { proxy in
        List {
            if let terminalNote {
                Label(terminalNote, systemImage: "terminal")
                    .font(.callout)
                    .foregroundStyle(.tint)
                    .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            }
            if let result = dev.lastResult {
                Label(resultText(result), systemImage: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(.tint)
                    .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            }
            let groups = Dictionary(grouping: report.candidates, by: \.group).sorted { $0.key < $1.key }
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
                    ForEach(dev.log.prefix(5)) { entry in
                        CleanupLogRow(entry: entry)
                    }
                } header: {
                    Text("最近清理的缓存（移到废纸篓的，可以在废纸篓里「放回原处」；直接删除的不能恢复）")
                        .font(.callout.weight(.semibold))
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
                    Text(Self.noticeTitle(notice.targetID))
                    Spacer()
                    if let size = notice.size {
                        Text(FileInspection.formatBytes(size))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                    } else {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("计算中…")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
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
                        Button(String(localized: "在终端中运行…")) { pendingTerminal = notice }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                        Button(copiedCommand == command ? String(localized: "已复制") : String(localized: "复制")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(command, forType: .string)
                            copiedCommand = command
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
                if let app = notice.appBundleID {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) {
                        Button(String(localized: "打开 \(Self.appName(app))")) {
                            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    } else {
                        Text("没有安装 Kanjo。")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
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
            Button(String(localized: "重新检查")) { Task { await dev.scan() } }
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
            terminalNote = String(localized: "已在「终端」中运行。命令结束后回到 Tidy Mac，会自动重新检查。")
            rescanOnActivate = true
        case .copiedAndOpenedTerminal:
            terminalNote = String(localized: "没能控制「终端」：命令已复制，在打开的终端窗口里粘贴并按回车。完成后回到这里会自动重新检查。")
            rescanOnActivate = true
        case .refused:
            terminalNote = nil
        }
    }

    static func terminalExplanation(_ notice: DevNotice) -> String {
        switch notice.targetID {
        case "simulator.devices":
            String(localized: "将运行 xcrun simctl delete unavailable：只删除对应系统版本已经卸载、无法再使用的模拟器设备，能用的设备不受影响。删除后不能从废纸篓恢复。")
        case "simulator.testDevices":
            String(localized: "将运行 xcrun simctl --set testing delete all：删除 Xcode 跑测试时复制的设备副本，下次跑测试会自动重新创建。请确认现在没有正在跑的测试。删除后不能从废纸篓恢复。")
        default:
            notice.command ?? ""
        }
    }

    private func resultText(_ result: (moved: Int, freed: Int64, skipped: Int, permanently: Bool)) -> String {
        var sentences = [result.permanently
            ? String(localized: "已删除 \(result.moved) 项，腾出了 \(FileInspection.formatBytes(result.freed))。")
            : String(localized: "已把 \(result.moved) 项（\(FileInspection.formatBytes(result.freed))）移到废纸篓，清空废纸篓后腾出空间。")]
        if result.skipped > 0 {
            sentences.append(String(localized: "\(result.skipped) 项没有移动：对应的 App 正在运行，或者在确认后发生了变化。"))
        }
        return LocalizedText.sentences(sentences)
    }

    // MARK: 文案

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
        case "xcode.derivedData": String(localized: "构建缓存：\(candidate.name)")
        case let id where id.hasPrefix("xcode.deviceSupport"): String(localized: "旧的设备支持文件：\(candidate.name)")
        case "xcode.cache": String(localized: "Xcode 缓存")
        case "claude.desktopCache", "claude.desktopCodeCache", "claude.desktopGPUCache":
            String(localized: "Claude 桌面版缓存：\(candidate.name)")
        case "codex.logs": String(localized: "Codex 日志")
        case "updates.electron", "updates.shipit":
            String(localized: "已下载的 App 更新：\(appDisplayName(forUpdateFolder: candidate.name))")
        case "chrome.cache", "chrome.codeCache":
            String(localized: "Chrome 缓存：\(candidate.profileAndName)")
        case "firefox.cache": String(localized: "Firefox 缓存：\(candidate.profileAndName)")
        case "swiftpm.cache": String(localized: "Swift 包缓存")
        case "antigravity.cache": String(localized: "Antigravity 缓存")
        default: String(localized: "\(ownerName(candidate.owner)) 缓存")
        }
    }

    static func detail(for candidate: DevCandidate) -> String {
        if let blocked = candidate.blockedBy {
            return String(localized: "\(appName(blocked)) 正在运行：退出后再清理")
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
        if name.hasSuffix("-updater") { return String(name.dropLast("-updater".count)) }
        return name
    }

    static func noticeTitle(_ targetID: String) -> String {
        switch targetID {
        case "simulator.devices": String(localized: "模拟器设备")
        case "simulator.testDevices": String(localized: "测试用的设备副本")
        case "codex.sessions": String(localized: "Codex 会话记录")
        case "huggingface.models": String(localized: "Hugging Face 模型")
        case "playwright.browsers": String(localized: "Playwright 浏览器")
        case "xcode.archives": String(localized: "Xcode 归档")
        case "codex.browser": String(localized: "Codex 内置浏览器")
        default: targetID
        }
    }

    static func noticeExplanation(_ targetID: String) -> String {
        switch targetID {
        case "simulator.devices":
            String(localized: "由模拟器服务管理，直接删文件夹会让它的记录错乱。在终端运行下面的命令删掉已不可用的设备，或在 Xcode › 设置 › 组件里管理。")
        case "simulator.testDevices":
            String(localized: "跑测试时 Xcode 临时复制的模拟器，通常可以全部删除。由模拟器服务管理，请在终端运行：")
        case "codex.sessions":
            String(localized: "会话记录里有用量数据。请在 Kanjo 里清理：它会先记下用量，再移到废纸篓。")
        case "huggingface.models":
            String(localized: "下载的模型文件，删了要重新下载很久。不会清理。")
        case "playwright.browsers":
            String(localized: "Playwright 运行测试用的浏览器，删了测试就跑不起来。不会清理。")
        case "xcode.archives":
            String(localized: "App 归档，用来分析崩溃报告。不会清理。")
        case "codex.browser":
            String(localized: "Codex 桌面版要运行的浏览器，放在缓存目录里但不是缓存。不会清理。")
        default:
            ""
        }
    }
}

private extension DevCandidate {
    /// 「Caches/Google/Chrome/Default/Cache」→「Default/Cache」。
    var profileAndName: String {
        let parts = homeRelativePath.split(separator: "/")
        return parts.suffix(2).joined(separator: "/")
    }
}
