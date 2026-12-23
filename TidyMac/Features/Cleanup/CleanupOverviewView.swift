import AppKit
import SwiftUI

/// 清理窗口的「概览」：磁盘用了多少、现在能腾出多少、空间都在哪。打开就自动检查。
struct CleanupOverviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(CleanupOverviewModel.self) private var overview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 点某一项跳到对应的页。
    var open: (CleanupWindow.CleanupScope) -> Void

    private var dev: DevCleanupModel { overview.dev }
    /// 模拟器页查过之后，模拟器的数字以那一页为准（不再按「建议」算）。
    private var simulators: SimulatorsModel? { overview.scannedSimulators }
    private var devReclaimable: ReclaimableSummary { overview.devReclaimable }
    private var downloadsReclaimable: ReclaimableSummary { model.cleanupReport.reclaimable }
    private var simulatorsSummary: ReclaimableSummary { overview.simulatorsSummary }
    private var artifactsSummary: ReclaimableSummary { overview.artifactsSummary }
    private var tempSummary: ReclaimableSummary { overview.tempSummary }
    private var worktreesSummary: ReclaimableSummary { overview.worktreesSummary }
    private var sessionsSummary: ReclaimableSummary { overview.sessionsSummary }
    private var reclaimable: ReclaimableSummary {
        overview.reclaimableSummary(downloads: downloadsReclaimable)
    }
    /// 「最大的几项」（规则 6）：只用各页已经查过的数据。
    private var largestItems: [LargestItem] {
        overview.largestItems(downloads: model.grant == nil ? nil : model.cleanupReport,
                              downloadsRoot: model.grant?.displayPath)
    }
    /// 什么都还没授权：没有数字可算，不显示「0」免得误会。
    private var nothingAuthorized: Bool { !dev.hasHomeAccess && dev.grantedRoots.isEmpty && model.grant == nil }
    private var busy: Bool { overview.isChecking || dev.isScanning || model.isScanningCleanup }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !dev.hasHomeAccess { authorizationCard }
                    diskCard
                    reclaimCard
                    if !largestItems.isEmpty { largestCard }
                    if dev.hasHomeAccess { distributionCard }
                }
                .padding(20)
                .tidyAnimation(value: dev.hasHomeAccess)
            }
            // 从最上面开始看；后台检查完、上面多出「最大的几项」时也不往下跳。
            .defaultScrollAnchor(.top, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            Divider()
            footer
        }
        // `task(id:)`：概览开着的时候在设置或选择窗口里授权了个人文件夹，也要重新检查一次，
        // 否则构建产物、AI 会话、工作树和模拟器一直缺着，底部却显示刚检查过。
        .task(id: dev.hasHomeAccess) { await overview.refreshIfStale() }
    }

    // MARK: 清理建议项

    /// 能由 Tidy Mac 自己移到废纸篓的建议项（与「可以放心腾出」同一口径）。
    private var reclaimGroups: [ReclaimBatchModel.Group] {
        overview.reclaimSuggestions(downloads: model.grant == nil ? nil : model.cleanupReport,
                                    downloadsRoot: model.grant?.displayPath)
    }

    /// 正在检查、清理或整理时不能开始，免得两边同时动文件或基于旧列表重新打开弹窗。
    static func isReclaimBusy(overview: CleanupOverviewModel, app: AppModel) -> Bool {
        overview.isChecking || overview.dev.isScanning || app.isScanningCleanup
            || overview.dev.isCleaning || overview.isReclaimRescanning || overview.reclaimBatch != nil
            || overview.artifacts?.isScanning == true || overview.artifacts?.isCleaning == true
            || overview.tempFiles?.isScanning == true || overview.tempFiles?.isCleaning == true
            || app.isExecuting || app.isScanning
    }

    private var reclaimBusy: Bool {
        Self.isReclaimBusy(overview: overview, app: model)
    }

    private var reclaimButton: some View {
        Button(String(localized: "清理建议项…")) {
            overview.reclaimBatch = ReclaimBatchModel.make(overview: overview, app: model)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(reclaimBusy)
        .help(reclaimBusy ? String(localized: "正在检查或清理，等它结束再来。") : String(localized: "把所有建议项一次移到废纸篓，先让你确认。"))
    }

    // MARK: 授权

    private var authorizationCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.open")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 6) {
                Text("授权一次，分析整个个人文件夹")
                    .font(.headline)
                Text("Tidy Mac 在沙盒里运行，只能读你选过的文件夹。授权个人文件夹后，可以看到空间都在哪、找出个人文件夹里可以清理的缓存，也能直接选择其中的整理目录；清理前都会让你确认，自动整理只在你开启过的目录里运行。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(String(localized: "授权个人文件夹…")) { Task { await overview.grantHome() } }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .tidyCard(tint: TidyPalette.coral)
    }

    // MARK: 磁盘

    private var diskCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label(String(localized: "启动磁盘"), systemImage: "internaldrive")
                    .font(.headline)
                Spacer()
                if let capacity = overview.capacity {
                    Text("共 \(FileInspection.formatBytes(capacity.total))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if let capacity = overview.capacity {
                DiskBar(capacity: capacity, reclaimable: reclaimable.safe)
                    .frame(height: 14)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { diskLegend(capacity) }
                    VStack(alignment: .leading, spacing: 4) { diskLegend(capacity) }
                }
                .font(.caption)
            } else {
                Text("读不到磁盘容量。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if overview.pendingTrash.size > 0 {
                trashRow(overview.pendingTrash)
            }
        }
        .tidyCard(tint: TidyPalette.sky)
    }

    /// 规则 5：移到废纸篓的还占着空间，清空才腾出。
    private func trashRow(_ estimate: TrashEstimate) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "trash")
                .foregroundStyle(.orange)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(estimate.isEstimate
                     ? String(localized: "已移到废纸篓、还没清空：约 \(FileInspection.formatBytes(estimate.size))（估计）")
                     : String(localized: "已移到废纸篓、还没清空：\(FileInspection.formatBytes(estimate.size))"))
                    .monospacedDigit()
                Text("移到废纸篓不会腾出任何空间，清空废纸篓后才真正腾出。这个数字来自 Tidy Mac 自己的清理记录，不含你自己扔进废纸篓的东西。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(String(localized: "打开废纸篓")) { Self.openTrash() }
                .controlSize(.small)
        }
        .padding(.top, 4)
    }

    static func openTrash() {
        let trash = BookmarkDevRootAccess.realHome.appendingPathComponent(".Trash", isDirectory: true)
        if !NSWorkspace.shared.open(trash) {
            NSWorkspace.shared.activateFileViewerSelecting([trash])
        }
    }

    // MARK: 最大的几项

    private var largestCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(String(localized: "最大的几项"), systemImage: "list.number")
                .font(.headline)
            Text("各页查到的最大的单项（AI 会话不列在这里，见下面的「AI 会话记录」）。点「去处理」会打开那一页、标出这一项，清理前那一页还会让你确认。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 2) {
                ForEach(largestItems) { largestRow($0) }
            }
        }
        .tidyCard(tint: TidyPalette.amber)
        .tidyAnimation(value: largestItems.map(\.id))
    }

    private func largestRow(_ item: LargestItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: CleanupWindow.symbol(for: item.scope))
                .foregroundStyle(.tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Self.statusTag(item.status)
                }
                Text(verbatim: item.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if item.excludedSize > 0 {
                    Text("另有 \(FileInspection.formatBytes(item.excludedSize)) 已算在「项目构建产物」里")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 8)
            Text(FileInspection.formatBytes(item.size))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
            Button(item.status == .inUse ? String(localized: "查看") : String(localized: "去处理")) {
                overview.requestFocus(item.scope, itemID: item.itemID)
                open(item.scope)
            }
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel(Self.largestRowActionLabel(for: item))
        }
        .padding(.vertical, 3)
        .transition(TidyMotion.row(reduceMotion: reduceMotion))
    }

    static func largestRowActionLabel(for item: LargestItem) -> String {
        item.status == .inUse
            ? String(localized: "查看 \(item.name)")
            : String(localized: "去处理 \(item.name)")
    }

    static func statusTitle(_ status: LargestItem.Status) -> String {
        switch status {
        case .suggested: String(localized: "建议")
        case .needsReview: String(localized: "需要你确认")
        case .inUse: String(localized: "正在使用")
        case .terminal: String(localized: "用终端处理")
        }
    }

    static func statusTag(_ status: LargestItem.Status) -> some View {
        let color: Color = switch status {
        case .suggested: TidyPalette.accent
        case .needsReview: .secondary
        case .inUse: .orange
        case .terminal: .blue
        }
        return Text(statusTitle(status))
            .font(.caption2)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize()
    }

    /// 磁盘快满时确认框里加的一句（规则 5）。清理页的确认框共用。
    static var lowDiskWarning: String {
        String(localized: "磁盘快满了：移到废纸篓不会马上腾出空间，直接删除才会。")
    }

    /// 磁盘快满、但这一批没有直接删除可选时的那一句：不能还劝人直接删除。
    static var lowDiskTrashWarning: String {
        String(localized: "磁盘快满了：移到废纸篓后，要清空废纸篓才会腾出空间。")
    }

    @ViewBuilder private func diskLegend(_ capacity: DiskCapacity) -> some View {
        legend(String(localized: "已用 \(FileInspection.formatBytes(capacity.used))"), color: DiskBar.usedColor)
        if reclaimable.safe > 0 {
            legend(String(localized: "其中可以放心腾出 \(FileInspection.formatBytes(reclaimable.safe))"), color: DiskBar.reclaimableColor)
        }
        legend(String(localized: "可用 \(FileInspection.formatBytes(capacity.available))"),
               color: DiskBar.availableColor, border: DiskBar.availableBorderColor)
        if capacity.purgeable > 1_000_000_000 {
            Text("另有 \(FileInspection.formatBytes(capacity.purgeable)) 系统需要时会自动释放")
                .foregroundStyle(.secondary)
        }
    }

    private func legend(_ text: String, color: Color, border: Color? = nil) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .overlay {
                    if let border { Circle().strokeBorder(border, lineWidth: 0.75) }
                }
                .frame(width: 8, height: 8)
            Text(text).monospacedDigit()
        }
    }

    // MARK: 可以腾出

    private var reclaimCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("可以放心腾出")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(nothingAuthorized ? "—" : FileInspection.formatBytes(reclaimable.safe))
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .tidyNumeric(reclaimable.safe)
                    if model.cleanupPageState == .grantUnavailable || model.cleanupPageState == .scanFailed {
                        Text("未计入下载目录（当前无法检查）")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                if busy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在检查…").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !reclaimGroups.isEmpty { reclaimButton }
            if reclaimable.review > 0 || reclaimable.advisory > 0 || reclaimable.inUse > 0 {
                Text(extraText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(spacing: 2) {
                ForEach(DevCandidate.Group.allCases, id: \.self) { group in
                    let size = dev.report.size(of: group)
                    let inUse = dev.report.inUseSize(of: group)
                    if size > 0 || inUse > 0 {
                        sourceRow(title: DeveloperCleanupView.title(for: group),
                                  symbol: DeveloperCleanupView.symbol(for: group),
                                  size: size, inUse: inUse, scope: .developer)
                    }
                }
                if simulators != nil, simulatorsSummary.total > 0 || simulatorsSummary.inUse > 0 {
                    sourceRow(title: String(localized: "模拟器与测试副本"), symbol: "iphone",
                              size: simulatorsSummary.total, inUse: simulatorsSummary.inUse, scope: .simulators)
                }
                if artifactsSummary.total > 0 || artifactsSummary.inUse > 0 {
                    sourceRow(title: String(localized: "项目构建产物"), symbol: "shippingbox",
                              size: artifactsSummary.total, inUse: artifactsSummary.inUse, scope: .buildArtifacts)
                }
                if devReclaimable.advisory > 0 {
                    // 模拟器设备不再按这里算（模拟器页单独列）；剩下的是 Android 模拟器、测试副本等要用官方命令处理的，都在开发者空间。
                    sourceRow(title: String(localized: "其他（按建议处理）"), symbol: "lightbulb",
                              size: devReclaimable.advisory, scope: .developer)
                }
                if sessionsSummary.total > 0 || sessionsSummary.inUse > 0 {
                    sourceRow(title: String(localized: "AI 会话记录（由你确认）"), symbol: "bubble.left.and.text.bubble.right",
                              size: sessionsSummary.total, inUse: sessionsSummary.inUse, scope: .aiSessions)
                }
                if worktreesSummary.total > 0 || worktreesSummary.inUse > 0 {
                    sourceRow(title: String(localized: "Git 工作树（不含已列在「项目构建产物」里的部分，git 核对后才清理）"), symbol: "arrow.triangle.branch",
                              size: worktreesSummary.total, inUse: worktreesSummary.inUse, scope: .worktrees)
                }
                if let tempDisplay = Self.tempFilesRowDisplay(grantedRoots: overview.tempFiles?.grantedRoots, summary: tempSummary) {
                    sourceRow(title: String(localized: "临时文件"), symbol: "clock.arrow.circlepath",
                              size: tempDisplay.size, inUse: tempDisplay.inUse, note: tempDisplay.note, scope: .tempFiles)
                }
                downloadsRow
                if !dev.hasHomeAccess && dev.grantedRoots.isEmpty {
                    Text("授权后这里会列出 Xcode、包管理器、AI 工具和其他 App 的缓存。")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                }
            }
            .tidyAnimation(value: dev.report.candidates.map(\.id))
        }
        .tidyCard(tint: TidyPalette.accent)
    }

    private var extraText: String {
        var parts: [String] = []
        if reclaimable.review > 0 {
            parts.append(String(localized: "另有 \(FileInspection.formatBytes(reclaimable.review)) 需要你确认"))
        }
        if reclaimable.advisory > 0 {
            parts.append(String(localized: "\(FileInspection.formatBytes(reclaimable.advisory)) 可以按建议用官方命令处理"))
        }
        if reclaimable.inUse > 0 {
            parts.append(String(localized: "\(FileInspection.formatBytes(reclaimable.inUse)) 正在使用，暂时不能清"))
        }
        return parts.joined(separator: String(localized: "、", comment: "list separator"))
    }

    struct TempFilesRowDisplay: Equatable, Sendable {
        let size: Int64?
        let inUse: Int64
        let note: String?
    }

    /// 纯计算（只看传进来的参数），测试在非主线程调用它也不会踩到隔离断言。
    nonisolated static func tempFilesRowDisplay(grantedRoots: Set<TempRoot>?, summary: ReclaimableSummary) -> TempFilesRowDisplay? {
        guard let grantedRoots else {
            return summary.total > 0 || summary.inUse > 0
                ? TempFilesRowDisplay(size: summary.total, inUse: summary.inUse, note: nil)
                : nil
        }
        if grantedRoots.isEmpty {
            // 临时目录未授权：明确提示未检查，避免看起来像没有可清理的临时文件。
            return TempFilesRowDisplay(size: nil, inUse: 0, note: String(localized: "还没有授权，未检查"))
        }
        let hasAllRoots = Set(TempRoot.allCases).isSubset(of: grantedRoots)
        guard summary.total > 0 || summary.inUse > 0 || !hasAllRoots else { return nil }
        return TempFilesRowDisplay(size: summary.total, inUse: summary.inUse, note: nil)
    }

    struct DownloadsRowDisplay: Equatable, Sendable {
        let size: Int64?
        let note: String?
        let isWarning: Bool
    }

    nonisolated static func downloadsRowDisplay(state: AppModel.CleanupPageState, total: Int64) -> DownloadsRowDisplay {
        switch state {
        case .noGrant:
            DownloadsRowDisplay(size: nil, note: String(localized: "还没有选择目录"), isWarning: false)
        case .grantUnavailable:
            DownloadsRowDisplay(size: nil, note: String(localized: "目录授权已失效"), isWarning: true)
        case .scanFailed:
            DownloadsRowDisplay(size: nil, note: String(localized: "没能检查目录"), isWarning: true)
        case .notScanned:
            DownloadsRowDisplay(size: nil, note: String(localized: "还没有检查"), isWarning: false)
        case .scanning:
            DownloadsRowDisplay(size: nil, note: String(localized: "正在检查…"), isWarning: false)
        case .clean:
            DownloadsRowDisplay(size: 0, note: String(localized: "没有需要清理的文件"), isWarning: false)
        case .hasCandidates:
            DownloadsRowDisplay(size: total, note: nil, isWarning: false)
        }
    }

    @ViewBuilder private var downloadsRow: some View {
        let display = Self.downloadsRowDisplay(
            state: model.cleanupPageState,
            total: downloadsReclaimable.safe + downloadsReclaimable.review
        )
        sourceRow(title: String(localized: "下载目录"), symbol: "arrow.down.circle",
                  size: display.size, note: display.note, isWarning: display.isWarning, scope: .downloads)
    }

    /// `size` 只算现在能选的；`inUse` 是正在用、暂时不能清的（规则 4），单独一行小字。
    private func sourceRow(title: String, symbol: String, size: Int64?, inUse: Int64 = 0, note: String? = nil,
                           isWarning: Bool = false, scope: CleanupWindow.CleanupScope) -> some View {
        Button { open(scope) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .foregroundStyle(.tint)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    if inUse > 0 {
                        Text("另有 \(FileInspection.formatBytes(inUse)) 正在使用，暂时不能清")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer(minLength: 8)
                if let note {
                    Text(note).font(.caption).foregroundStyle(isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                } else if size == 0, inUse > 0 {
                    Text("暂时不能清").font(.caption).foregroundStyle(.tertiary)
                } else if let size {
                    Text(FileInspection.formatBytes(size))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .transition(TidyMotion.row(reduceMotion: reduceMotion))
    }

    // MARK: 空间分布

    private var distributionCard: some View {
        let items = overview.breakdown.largest(12, atLeast: 1)
        let largest = max(items.first?.size ?? 1, 1)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(String(localized: "空间都在哪"), systemImage: "chart.bar.xaxis")
                    .font(.headline)
                Spacer()
                if overview.isMeasuring {
                    ProgressView().controlSize(.small)
                    Text("正在量…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if items.isEmpty {
                // 规则 2：一个位置都量不到时，也要说清是「还没量过」还是「没权限读」。
                if !overview.isMeasuring, let unreadable = Self.unreadableFoldersNote(overview.breakdown.unmeasured) {
                    Label(unreadable, systemImage: "lock.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(overview.isMeasuring
                         ? String(localized: "正在量个人文件夹里的各个文件夹，几百 GB 要一两分钟。")
                         : String(localized: "还没有量过。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(items) { item in
                    distributionRow(item, fraction: Double(item.size) / Double(largest))
                }
                if let unreadable = Self.unreadableFoldersNote(overview.breakdown.unmeasured) {
                    // 规则 2：没权限读的位置没有数字，不说清楚会被当成「里面没东西」。
                    Label(unreadable, systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let capacity = overview.capacity, !overview.isMeasuring {
                    let rest = capacity.used - overview.breakdown.measuredTotal
                    if rest > 0 {
                        HStack(spacing: 10) {
                            Image(systemName: "gearshape.2")
                                .foregroundStyle(.secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("系统、应用程序和其他 App 的数据")
                                Text("包括 macOS 本身、/Applications、模拟器运行时、废纸篓，以及系统保护、没有进去量的其他 App 数据。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Text(FileInspection.formatBytes(rest))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 4)
                    }
                }
            }
        }
        .tidyCard(tint: TidyPalette.lavender)
        .tidyAnimation(value: items.map(\.id))
    }

    private func distributionRow(_ item: SpaceItem, fraction: Double) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(Self.title(for: item.homeRelativePath))
                        .lineLimit(1)
                    Text(verbatim: "~/" + item.homeRelativePath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(FileInspection.formatBytes(item.size))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    Capsule()
                        .fill(TidyPalette.accent.opacity(0.55))
                        .frame(width: max(4, proxy.size.width * fraction))
                }
                .frame(height: 5)
            }
            Button {
                let url = BookmarkDevRootAccess.realHome.appendingPathComponent(item.homeRelativePath, isDirectory: true)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "在 Finder 中显示"))
            .accessibilityLabel(String(localized: "在 Finder 中显示 \(Self.title(for: item.homeRelativePath))"))
        }
        .padding(.vertical, 2)
        .transition(TidyMotion.row(reduceMotion: reduceMotion))
    }

    // MARK: 底部

    private var footer: some View {
        HStack(spacing: 10) {
            Text(lastCheckedText)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Picker(String(localized: "定时检查"), selection: Binding(
                get: { overview.schedule },
                set: { overview.schedule = $0 }
            )) {
                Text("不定时检查").tag(CleanupCheckSchedule.off)
                Text("每天检查").tag(CleanupCheckSchedule.daily)
                Text("每周检查").tag(CleanupCheckSchedule.weekly)
            }
            .labelsHidden()
            .fixedSize()
            .help(String(localized: "在后台定时检查能腾出多少空间，结果显示在菜单栏面板里。只检查，不会自动清理。"))
            Button(String(localized: "重新检查")) { Task { await overview.check(remeasure: true) } }
                .disabled(busy || overview.isMeasuring)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    nonisolated static func lastCheckedText(lastCheckedAt: Date, isChecking: Bool, scheduledCheckDeferred: Bool) -> String {
        guard lastCheckedAt > .distantPast else {
            return isChecking ? String(localized: "正在检查…") : String(localized: "还没有检查过")
        }
        let relative = lastCheckedAt.formatted(.relative(presentation: .named))
        let checked = String(localized: "上次检查：\(relative)")
        guard scheduledCheckDeferred else { return checked }
        return checked + String(localized: "、", comment: "list separator")
            + String(localized: "电脑正忙，定时检查稍后再试")
    }

    private var lastCheckedText: String {
        Self.lastCheckedText(lastCheckedAt: overview.lastCheckedAt,
                             isChecking: busy,
                             scheduledCheckDeferred: overview.scheduledCheckDeferred)
    }

    // MARK: 文案

    /// 「没权限读」那一句（规则 2）：说明是哪几个文件夹没读到、可以去哪里打开。
    /// 没有这样的文件夹时返回 nil（系统保护的位置不算：它们本来就不进去量）。
    nonisolated static func unreadableFoldersNote(_ unmeasured: [String]) -> String? {
        let folders = SpaceBreakdown.unreadableFolders(in: unmeasured)
        guard !folders.isEmpty else { return nil }
        let names = folders.map { title(for: $0) }.formatted(.list(type: .and))
        return String(localized: "没能读取 \(names)：请到「系统设置 › 隐私与安全性 › 文件与文件夹」里允许 Tidy Mac 访问，这几个文件夹的大小没有算进这里。")
    }

    /// 常见文件夹的名字；其他的显示最后一段路径。
    nonisolated static func title(for homeRelativePath: String) -> String {
        switch homeRelativePath {
        case "Documents": String(localized: "文稿")
        case "Downloads": String(localized: "下载")
        case "Desktop": String(localized: "桌面")
        case "Movies": String(localized: "影片")
        case "Music": String(localized: "音乐")
        case "Pictures": String(localized: "图片")
        case ".Trash": String(localized: "废纸篓")
        case "Library/Developer/CoreSimulator": String(localized: "模拟器设备与运行时")
        case "Library/Developer/XCTestDevices": String(localized: "测试用的设备副本")
        case "Library/Developer/Xcode": String(localized: "Xcode 数据")
        case "Library/Developer/CoreDevice": String(localized: "真机调试数据")
        case "Library/Mobile Documents": String(localized: "iCloud 云盘")
        case "Library/Mail": String(localized: "邮件")
        case "Library/Logs": String(localized: "日志")
        case ".npm": String(localized: "npm 缓存")
        case ".cache": String(localized: "命令行工具缓存")
        default: (homeRelativePath as NSString).lastPathComponent
        }
    }
}

/// 磁盘条：已用（其中能放心腾出的高亮）、可用。
struct DiskBar: View {
    /// 条形图与图例共用的颜色定义，确保两者一致。
    static let usedColor = Color.secondary.opacity(0.55)
    static let reclaimableColor = TidyPalette.accent
    static let availableColor = Color.primary.opacity(0.08)
    static let availableBorderColor = Color.primary.opacity(0.2)

    let capacity: DiskCapacity
    let reclaimable: Int64

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let total = Double(max(capacity.total, 1))
            let used = width * Double(capacity.used) / total
            let freeable = min(used, width * Double(reclaimable) / total)
            ZStack(alignment: .leading) {
                Capsule().fill(Self.availableColor)
                HStack(spacing: 0) {
                    Rectangle().fill(Self.usedColor).frame(width: max(0, used - freeable))
                    Rectangle().fill(Self.reclaimableColor).frame(width: freeable)
                }
                .clipShape(Capsule())
                Capsule().strokeBorder(Self.availableBorderColor, lineWidth: 0.75)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(String(localized: "已用 \(FileInspection.formatBytes(capacity.used))，共 \(FileInspection.formatBytes(capacity.total))"))
    }
}

// MARK: - 去处理：把概览里点的那一项交给目标页

extension View {
    /// 概览里点了「去处理」：这一页出现时（或已经在这一页时）取走一次要聚焦的项，交给 `apply`
    /// （页面勾上那一项、滚过去）。这是你自己点的，默认零选中不受影响；删除前那一页照样确认。
    func onCleanupFocus(_ scope: CleanupWindow.CleanupScope, perform apply: @escaping (String) -> Void) -> some View {
        modifier(CleanupFocusConsumer(scope: scope, apply: apply))
    }
}

private struct CleanupFocusConsumer: ViewModifier {
    /// 没有概览（单独显示一页时）就什么都不做。
    @Environment(CleanupOverviewModel.self) private var overview: CleanupOverviewModel?
    let scope: CleanupWindow.CleanupScope
    let apply: (String) -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { take() }
            .onChange(of: overview?.focus) { _, _ in take() }
    }

    private func take() {
        if let id = overview?.takeFocus(for: scope) { apply(id) }
    }
}

/// 滚到聚焦的那一项（等列表排好再滚）。
@MainActor
func scrollToCleanupFocus(_ id: String, with proxy: ScrollViewProxy) {
    Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(200))
        withAnimation(TidyMotion.gentle) { proxy.scrollTo(id, anchor: .center) }
    }
}

// MARK: - 「清理建议项」窗口

/// 确认 → 进行中 → 结果，都在同一个窗口里。
struct ReclaimBatchSheet: View {
    @Bindable var batch: ReclaimBatchModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch batch.phase {
            case .reviewing: ReclaimBatchReview(batch: batch, cancel: { dismiss() })
            case .running: ReclaimBatchProgress(batch: batch)
            case .finished: ReclaimBatchResultView(batch: batch, done: { dismiss() })
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(batch.phase == .running)
    }
}

/// 确认清单：每个来源一行，可以展开看每一项。
struct ReclaimBatchReview: View {
    @Bindable var batch: ReclaimBatchModel
    var cancel: () -> Void
    @State private var expanded: Set<ReclaimBatchModel.Source> = []

    var body: some View {
        Text("清理建议项")
            .font(.title3.weight(.semibold))
        Text("下面是各页里「建议」清理的项目，取消勾选的来源不会动。清理前每一项还会再核对一遍。")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        ScrollView {
            VStack(spacing: 4) {
                ForEach(batch.groups) { group in groupRow(group) }
            }
        }
        .frame(maxHeight: 280)
        if batch.terminalOnlySize > 0 {
            Text("另有 \(FileInspection.formatBytes(batch.terminalOnlySize)) 模拟器测试副本要用终端处理，不在这里；请到「模拟器」页。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Divider()
        HStack {
            Text("合计 \(batch.selectedCount) 项，\(FileInspection.formatBytes(batch.selectedSize))")
                .font(.headline)
                .monospacedDigit()
            Spacer()
        }
        if batch.diskLow {
            Text(CleanupOverviewView.lowDiskTrashWarning)
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("移到废纸篓后，清空废纸篓才真正腾出空间。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Spacer()
            Button(String(localized: "取消"), action: cancel)
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "移到废纸篓")) { Task { await batch.start() } }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(batch.selectedCount == 0)
        }
    }

    private func groupRow(_ group: ReclaimBatchModel.Group) -> some View {
        let isOpen = expanded.contains(group.source)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { batch.isSelected(group.source) },
                                     set: { batch.setSelected(group.source, $0) })) {
                    EmptyView()
                }
                .labelsHidden()
                .accessibilityLabel(group.source.title)
                Image(systemName: group.source.symbol).foregroundStyle(.tint).frame(width: 20)
                Text(group.source.title)
                Spacer(minLength: 8)
                Text("\(group.items.count) 项")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Text(FileInspection.formatBytes(group.size))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button {
                    if isOpen { expanded.remove(group.source) } else { expanded.insert(group.source) }
                } label: {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right").frame(width: 14)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isOpen ? String(localized: "收起") : String(localized: "展开"))
            }
            if isOpen {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(group.items) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: item.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(item.path)
                                Text(verbatim: item.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            Text(FileInspection.formatBytes(item.size))
                                .monospacedDigit()
                                .fixedSize()
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 56)
                .padding(.bottom, 4)
            }
        }
        .padding(.vertical, 3)
    }
}

/// 进行中：说明正在处理哪一个来源，可以点「停止」。
struct ReclaimBatchProgress: View {
    @Bindable var batch: ReclaimBatchModel

    var body: some View {
        Text("正在移到废纸篓…")
            .font(.title3.weight(.semibold))
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            if batch.stopRequested {
                Text("正在停止：处理完手上这一项就停")
            } else if let source = batch.currentSource {
                Text("正在处理：\(source.title)")
            }
        }
        .font(.callout)
        Text("每一项移动前都会再核对一遍。")
            .font(.caption)
            .foregroundStyle(.secondary)
        HStack {
            Spacer()
            Button(String(localized: "停止")) { batch.stop() }
                .disabled(batch.stopRequested)
        }
    }
}

/// 结果：移走多少、多大、没动的概括。
struct ReclaimBatchResultView: View {
    let batch: ReclaimBatchModel
    var done: () -> Void

    var body: some View {
        let result = batch.result ?? ReclaimBatchModel.Result()
        Text(Self.title(result))
            .font(.title3.weight(.semibold))
        Label {
            Text("已移到废纸篓 \(result.moved) 项，\(FileInspection.formatBytes(result.size))")
                .monospacedDigit()
        } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
        if result.loggingFailed {
            Text(Self.loggingFailureMessage(result))
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if result.skipped > 0 {
            Text("\(result.skipped) 项没有动：核对时发现它们变了、正在使用，或已经不在原处。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !result.failedSources.isEmpty {
            Text("没能清理：\(result.failedSources.map(\.title).formatted(.list(type: .and)))。可以到对应的页面再试。")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if result.stopped {
            Text(Self.stoppedMessage(result))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text("清空废纸篓后才真正腾出空间。")
            .font(.callout)
            .foregroundStyle(.secondary)
        HStack {
            Spacer()
            Button(String(localized: "打开废纸篓")) { CleanupOverviewView.openTrash() }
            Button(String(localized: "完成"), action: done)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
    }

    static func title(_ result: ReclaimBatchModel.Result) -> String {
        if result.loggingFailed { return String(localized: "清理已中断") }
        return result.stopped ? String(localized: "已停止") : String(localized: "清理完成")
    }

    static func loggingFailureMessage(_ result: ReclaimBatchModel.Result) -> String {
        if result.pending > 0 {
            return String(localized: "清理记录写入失败，已停止后续操作。有 \(result.notStarted) 项没有开始，另有 \(result.pending) 项待核对，请查看「整理记录」。")
        }
        return String(localized: "清理记录写入失败，已停止后续操作。有 \(result.notStarted) 项没有开始。")
    }

    static func stoppedMessage(_ result: ReclaimBatchModel.Result) -> String {
        result.hasUnstartedSources
            ? String(localized: "你点了「停止」，有 \(result.notStarted) 项没有处理（含后面没开始的来源）。")
            : String(localized: "你点了「停止」，有 \(result.notStarted) 项没有处理。")
    }
}
