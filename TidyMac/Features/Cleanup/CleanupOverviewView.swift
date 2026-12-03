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
    private var simulators: SimulatorsModel? {
        overview.simulators.flatMap { $0.scannedAt == .distantPast ? nil : $0 }
    }
    private var devReclaimable: ReclaimableSummary {
        var summary = dev.report.reclaimable
        if simulators != nil {
            summary.advisory -= dev.report.notices.filter { $0.owner == .simulator && !$0.isProtected }
                .reduce(0) { $0 + ($1.size ?? 0) }
        }
        return summary
    }
    private var downloadsReclaimable: ReclaimableSummary { model.cleanupReport.reclaimable }
    private var reclaimable: ReclaimableSummary {
        // AI 会话一律要你自己确认，算进「需要你确认」。
        let temp = overview.tempFiles
        let tempSafe = temp.map { model in model.items.filter(\.isPreselected).reduce(Int64(0)) { $0 + $1.size } } ?? 0
        // 测试副本下次跑测试会重新创建：放心删；两周没用的模拟器要你看一眼。
        let clones = simulators.map { $0.testClones.anyBooted ? 0 : $0.testClones.size } ?? 0
        let staleDevices = simulators.map { $0.preselectedSize() } ?? 0
        // 项目构建产物：两周没构建过的放心删，其余要你看一眼。
        let artifacts = overview.artifacts
        let artifactsSafe = artifacts?.preselectedSize ?? 0
        return devReclaimable + downloadsReclaimable + ReclaimableSummary(
            safe: tempSafe + clones + artifactsSafe,
            review: staleDevices - clones + (artifacts?.totalSize ?? 0) - artifactsSafe,
            advisory: 0
        ) + ReclaimableSummary(
            safe: 0,
            review: (overview.sessions?.report.totalSize ?? 0) + (overview.worktrees?.totalSize ?? 0)
                + (temp?.totalSize ?? 0) - tempSafe
        )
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
                    if dev.hasHomeAccess { distributionCard }
                }
                .padding(20)
                .tidyAnimation(value: dev.hasHomeAccess)
            }
            Divider()
            footer
        }
        .task { await overview.refreshIfStale() }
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
                Text("Tidy Mac 在沙盒里运行，只能读你选过的文件夹。选一次你的个人文件夹，就能看到空间都在哪、找出所有可以清理的缓存，以后不用再选。只读取和计算大小，移动任何东西前都会让你确认。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(String(localized: "授权个人文件夹…")) { Task { await overview.grantHome() } }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .tidyCard()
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
        }
        .tidyCard()
    }

    @ViewBuilder private func diskLegend(_ capacity: DiskCapacity) -> some View {
        legend(String(localized: "已用 \(FileInspection.formatBytes(capacity.used))"), color: .secondary)
        if reclaimable.safe > 0 {
            legend(String(localized: "其中可以放心腾出 \(FileInspection.formatBytes(reclaimable.safe))"), color: TidyPalette.accent)
        }
        legend(String(localized: "可用 \(FileInspection.formatBytes(capacity.available))"), color: .green)
        if capacity.purgeable > 1_000_000_000 {
            Text("另有 \(FileInspection.formatBytes(capacity.purgeable)) 系统需要时会自动释放")
                .foregroundStyle(.secondary)
        }
    }

    private func legend(_ text: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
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
                }
                Spacer()
                if busy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在检查…").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if reclaimable.review > 0 || reclaimable.advisory > 0 {
                Text(extraText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(spacing: 2) {
                ForEach(DevCandidate.Group.allCases, id: \.self) { group in
                    let size = dev.report.size(of: group)
                    if size > 0 {
                        sourceRow(title: DeveloperCleanupView.title(for: group),
                                  symbol: DeveloperCleanupView.symbol(for: group),
                                  size: size, scope: .developer)
                    }
                }
                if let simulators, simulators.totalSize > 0 {
                    sourceRow(title: String(localized: "模拟器与测试副本"), symbol: "iphone",
                              size: simulators.totalSize, scope: .simulators)
                }
                if let artifacts = overview.artifacts, artifacts.totalSize > 0 {
                    sourceRow(title: String(localized: "项目构建产物"), symbol: "shippingbox",
                              size: artifacts.totalSize, scope: .buildArtifacts)
                }
                if devReclaimable.advisory > 0 {
                    sourceRow(title: simulators == nil
                                  ? String(localized: "模拟器与测试设备（按建议处理）")
                                  : String(localized: "其他（按建议处理）"),
                              symbol: simulators == nil ? "iphone" : "lightbulb",
                              size: devReclaimable.advisory, scope: simulators == nil ? .simulators : .developer)
                }
                if let sessions = overview.sessions, sessions.report.totalSize > 0 {
                    sourceRow(title: String(localized: "AI 会话记录（由你确认）"), symbol: "bubble.left.and.text.bubble.right",
                              size: sessions.report.totalSize, scope: .aiSessions)
                }
                if let worktrees = overview.worktrees, worktrees.totalSize > 0 {
                    sourceRow(title: String(localized: "Git 工作树（已合并的才清理）"), symbol: "arrow.triangle.branch",
                              size: worktrees.totalSize, scope: .worktrees)
                }
                if let temp = overview.tempFiles, temp.totalSize > 0 {
                    sourceRow(title: String(localized: "临时文件"), symbol: "clock.arrow.circlepath",
                              size: temp.totalSize, scope: .tempFiles)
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
        .tidyCard()
    }

    private var extraText: String {
        var parts: [String] = []
        if reclaimable.review > 0 {
            parts.append(String(localized: "另有 \(FileInspection.formatBytes(reclaimable.review)) 需要你确认"))
        }
        if reclaimable.advisory > 0 {
            parts.append(String(localized: "\(FileInspection.formatBytes(reclaimable.advisory)) 可以按建议用官方命令处理"))
        }
        return parts.joined(separator: String(localized: "、", comment: "list separator"))
    }

    @ViewBuilder private var downloadsRow: some View {
        if model.grant == nil {
            sourceRow(title: String(localized: "下载目录"), symbol: "arrow.down.circle", size: nil,
                      note: String(localized: "还没有选择目录"), scope: .downloads)
        } else {
            let total = downloadsReclaimable.safe + downloadsReclaimable.review
            sourceRow(title: String(localized: "下载目录"), symbol: "arrow.down.circle",
                      size: total, note: total == 0 ? String(localized: "没有需要清理的文件") : nil, scope: .downloads)
        }
    }

    private func sourceRow(title: String, symbol: String, size: Int64?, note: String? = nil,
                           scope: CleanupWindow.CleanupScope) -> some View {
        Button { open(scope) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .foregroundStyle(.tint)
                    .frame(width: 20)
                Text(title)
                Spacer(minLength: 8)
                if let note {
                    Text(note).font(.caption).foregroundStyle(.tertiary)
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
                Text(overview.isMeasuring
                     ? String(localized: "正在量个人文件夹里的各个文件夹，几百 GB 要一两分钟。")
                     : String(localized: "还没有量过。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(items) { item in
                    distributionRow(item, fraction: Double(item.size) / Double(largest))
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
                                Text("包括 macOS 本身、/Applications、模拟器运行时，以及系统保护、没有进去量的其他 App 数据。")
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
        .tidyCard()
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
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "在 Finder 中显示"))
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

    private var lastCheckedText: String {
        guard overview.lastCheckedAt > .distantPast else { return String(localized: "还没有检查过") }
        let relative = overview.lastCheckedAt.formatted(.relative(presentation: .named))
        return String(localized: "上次检查：\(relative)")
    }

    // MARK: 文案

    /// 常见文件夹的名字；其他的显示最后一段路径。
    static func title(for homeRelativePath: String) -> String {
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
    let capacity: DiskCapacity
    let reclaimable: Int64

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let total = Double(max(capacity.total, 1))
            let used = width * Double(capacity.used) / total
            let freeable = min(used, width * Double(reclaimable) / total)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.green.opacity(0.35))
                HStack(spacing: 0) {
                    Rectangle().fill(Color.secondary.opacity(0.55)).frame(width: max(0, used - freeable))
                    Rectangle().fill(TidyPalette.accent).frame(width: freeable)
                }
                .clipShape(Capsule())
            }
        }
        .accessibilityElement()
        .accessibilityLabel(String(localized: "已用 \(FileInspection.formatBytes(capacity.used))，共 \(FileInspection.formatBytes(capacity.total))"))
    }
}
