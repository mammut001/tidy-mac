import SwiftUI
import AppKit

/// 菜单栏面板。
///
/// 设计取向：这是"常驻在菜单栏里的小尾巴"，不是工作台。
/// 用户点开只需要三件事：现在有没有在自动整理、刚整理了什么、去哪改设置。
/// 因此面板固定 360 pt 宽、总高不超过约 520 pt，明细一律放进独立窗口。
struct MenuBarPanel: View {
    @Environment(AppModel.self) private var model
    /// 开发者空间清理（菜单栏面板里合计「可以放心腾出」）。测试里可以不提供。
    @Environment(DevCleanupModel.self) private var devCleanup: DevCleanupModel?
    /// 清理概览（与概览页共用「可以放心腾出」口径）。测试里可以不提供。
    @Environment(CleanupOverviewModel.self) private var overview: CleanupOverviewModel?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var updates = UpdateController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 面板最多展示的最近整理条数。超出部分去「整理记录」看。
    private static let recentLimit = MenuBarActivity.limit

    /// 滚动区最高多少：加上头部和页脚后整个面板不超过 520 pt（见 MenuBarPanelLayoutTests）。
    private static let scrollMaxHeight: CGFloat = 400
    /// 滚动区按内容高度伸缩，内容少时不留一大片空白，内容多时到上限为止、其余滚动。
    /// 固定 350 pt 时「最近整理」标题正好被页脚切掉半行。初始值沿用旧高度，第一次布局后更新。
    @State private var scrollContentHeight: CGFloat = 350

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    updateReminder
                    problemBanner
                    Group {
                        if model.grant == nil {
                            needsAuthorization
                        } else if model.isScanning {
                            scanningState
                        } else {
                            statusRows
                        }
                    }
                    .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
                    autoSortSection
                    cleanupHint
                    recentActivitySection
                }
                .tidyAnimation(value: phase)
                .tidyAnimation(value: updates.pendingUpdateVersion)
                .tidyAnimation(value: updates.stagedUpdateVersion)
                .tidyAnimation(value: model.banner)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { scrollContentHeight = $0 }
            }
            .frame(height: min(scrollContentHeight, Self.scrollMaxHeight))
            .scrollIndicators(.automatic)
            Divider()
            footer
        }
        .frame(width: 360)
        .tidyAppearance()
        .tidyAnimation(value: model.cleanupSummary?.count)
        .task { await model.refreshCleanupSummaryIfStale() }
    }

    /// 面板主体处于哪个阶段：切换时整块滑入，而不是瞬间换掉。
    private var phase: Int {
        if model.grant == nil { return 0 }
        return model.isScanning ? 1 : 2
    }

    // MARK: 头部

    private var header: some View {
        let iconState = MenuBarIconState.from(model)
        return HStack(spacing: 8) {
            TidyIconTile(systemImage: "tray.and.arrow.down.fill", size: 32)
                // 刚搬完一批文件时托盘轻轻一跳；扫描或整理进行中时缓慢呼吸。
                .symbolEffect(.bounce, value: model.lastMoveBatch?.id)
                .symbolEffect(.pulse, isActive: model.isScanning || model.isExecuting)
            VStack(alignment: .leading, spacing: 2) {
                Text("Tidy Mac")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                Text("让下载，各归其位")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            TidyBadge(text: iconState.badgeText, color: iconState.isWarning ? .orange : TidyPalette.accent)

            // 暂停同时停止扫描、目录监视与提醒，必须走模型的 async 入口，
            // 不能只改设置字段（那样 FSEvents 仍在跑）。
            Button {
                Task { await model.setPaused(!model.settings.isPaused) }
            } label: {
                Image(systemName: model.settings.isPaused ? "play.fill" : "pause.fill")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(model.grant == nil)
            .accessibilityLabel(model.settings.isPaused ? String(localized: "恢复持续维护") : String(localized: "暂停持续维护"))
            .help(model.grant == nil ? String(localized: "先选择要整理的目录") : (model.settings.isPaused ? String(localized: "恢复扫描、监视与提醒") : String(localized: "停止扫描、监视与提醒")))

            Button {
                openSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("设置")
            .accessibilityLabel("打开设置")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    // MARK: 错误提示

    /// 扫描失败、授权失效等错误只写进 `model.banner`；整理窗口里有横幅，面板里以前没有，
    /// 用户看不到出了什么错。提示性（info）的横幅不放进面板，保持面板简洁。
    @ViewBuilder private var problemBanner: some View {
        if let banner = model.banner, banner.level != .info {
            BannerView(banner: banner) { model.banner = nil }
            Divider()
        }
    }

    // MARK: 更新提醒

    /// 定时检查发现的更新：菜单栏应用里 Sparkle 的窗口会被压在别的 app 后面，
    /// 所以先在这里显示一行，点它再把更新窗口带到前台（安装 → 重启）。
    @ViewBuilder private var updateReminder: some View {
        if let version = updates.justUpdatedVersion {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                Text("已自动更新到 \(version)")
                    .fontWeight(.semibold)
                Spacer(minLength: 6)
                Button {
                    updates.dismissJustUpdated()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(String(localized: "关闭提示"))
            }
            .font(.caption)
            .foregroundStyle(.tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(TidyPalette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            Divider()
        }
        if let version = updates.pendingUpdateVersion {
            Button {
                dismiss()
                updates.showPendingUpdate()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                    Text("Tidy Mac \(version) 可用")
                        .fontWeight(.semibold)
                    Spacer(minLength: 6)
                    Text("更新")
                }
                .font(.caption)
                .foregroundStyle(.green)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("打开更新窗口，看更新内容后再决定是否安装")
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            Divider()
                .transition(.opacity)
        }
        if let staged = updates.stagedUpdateVersion {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                Text("Tidy Mac \(staged) 已下载")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button("现在更新") {
                    dismiss()
                    updates.installStagedUpdate()
                }
                .buttonStyle(.borderless)
                .fontWeight(.semibold)
            }
            .font(.caption)
            .foregroundStyle(.tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(TidyPalette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
            Divider()
                .transition(.opacity)
        }
    }

    // MARK: 未授权

    private var needsAuthorization: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("从一个下载目录开始")
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)

            Text("授权一次个人文件夹，里面的目录以后可以直接在应用里选，清理页也共用这份授权；也可只选一个目录。手动整理先由你确认，自动整理需要另外开启。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                dismiss()
                DirectoryPicker.present(for: model)
            } label: {
                Label("选择下载目录", systemImage: "folder.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
        }
        .padding(16)
    }

    // MARK: 扫描中

    private var scanningState: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ProgressView()
                    .controlSize(.small)
                Text(model.scanProgress > 0 ? String(localized: "已发现 \(model.scanProgress) 个文件") : String(localized: "正在读取目录…"))
                    .font(.callout)
                    .tidyNumeric(model.scanProgress)
            }

            Button("取消") {
                model.cancelScan()
            }
            .controlSize(.small)
        }
        .padding(14)
    }

    // MARK: 目录与待办

    private var statusRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let grant = model.grant {
                HStack(spacing: 4) {
                    Image(systemName: grant.status == .active ? "folder" : "exclamationmark.triangle")
                        .foregroundStyle(
                            grant.status == .active
                                ? AnyShapeStyle(.secondary)
                                : AnyShapeStyle(Color.orange)
                        )
                    Text(URL(fileURLWithPath: grant.displayPath).lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            let content = MenuBarStatusContent.from(model)
            let overview = model.overview
            if let notice = content.notice {
                statusNotice(notice)
            }

            switch content.headline {
            case let .count(count):
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(count)")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .foregroundStyle(TidyPalette.textPrimary)
                        .monospacedDigit()
                        .tidyNumeric(count)
                    Text("个下载项可以检查")
                        .font(.callout)
                        .foregroundStyle(TidyPalette.textTertiary)
                }
            case .clean:
                Label("暂时没有需要处理的项目", systemImage: "checkmark.circle")
                    .symbolEffect(.bounce, value: model.records.first?.id)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(TidyPalette.accent)
                    .padding(.vertical, 6)
            case .unknown:
                // 授权失效、还没检查过时，上面的提示已经说清楚了，不再重复。
                if content.notice != .grantUnavailable, content.notice != .notScannedYet {
                    Label("无法确认有没有需要处理的项目", systemImage: "questionmark.circle")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 6)
                }
            }

            Button {
                openReviewWindow()
            } label: {
                HStack {
                    Text("查看整理建议")
                    Spacer()
                    Image(systemName: "arrow.right")
                }
                .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .disabled(model.grant == nil)

            if overview.hasAttentionItems {
                Label("有需要核对的记录", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    @ViewBuilder private func statusNotice(_ notice: MenuBarStatusContent.Notice) -> some View {
        switch notice {
        case .grantUnavailable:
            permissionWarning
        case let .storageIssue(text):
            Text(text)
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        case .scanFailed:
            recheckNotice(String(localized: "上次检查没有完成，结果可能不是最新的。"))
        case .scanCancelled:
            recheckNotice(String(localized: "上次检查被取消了，结果可能不完整。"))
        case .notScannedYet:
            notScannedNotice
        }
    }

    /// 授权时维护是暂停的：目录还没查过，空列表不代表「没问题」。
    private var notScannedNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("这次打开后还没有检查过这个目录。")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            if model.settings.isPaused {
                Button("恢复并检查") {
                    Task { await model.setPaused(false) }
                }
                .controlSize(.small)
            } else {
                Button("重新检查") {
                    model.startScan(userInitiated: true)
                }
                .controlSize(.small)
                .disabled(!model.canStartScan)
            }
        }
    }

    private func recheckNotice(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Button("重新检查") {
                model.startScan(userInitiated: true)
            }
            .controlSize(.small)
            .disabled(!model.canStartScan)
        }
    }

    private var permissionWarning: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("无法访问该目录。")
                .font(.caption)
                .foregroundStyle(.orange)
            Button("重新授权") {
                dismiss()
                DirectoryPicker.reauthorize(for: model)
            }
            .controlSize(.small)
        }
    }

    // MARK: 自动整理开关

    private var autoSortSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.needsAutoSortChoice {
                autoSortChoiceCard
            } else {
                let pendingSortCount = model.autoSortPreview.movableNowCount + model.autoSortPreview.waitingCount

                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { model.isAutoSortActive },
                        // 开启要先过确认（会预览「现在会移动什么」）；关闭立即生效。
                        // 取消确认时开关自动回到关闭：它读的是模型里的真实状态。
                        set: { value in
                            if value {
                                let currentModel = model
                                dismiss()
                                Task { await AutoSortConsent.requestEnable(for: currentModel) }
                            } else {
                                Task { await model.setAutoSortEnabled(false) }
                            }
                        }
                    )) {
                        HStack(spacing: 4) {
                            Text("自动整理")
                                .font(.callout)
                                .fontWeight(.medium)
                                // 标题不参与压缩：被挤窄时法语「Tri automatique」会被硬拆成三行。
                                .fixedSize()
                            Text(model.isAutoSortActive ? String(localized: "已开启", comment: "auto-sort status: on") : String(localized: "已关闭", comment: "auto-sort status: off"))
                                .font(.caption)
                                .foregroundStyle(model.isAutoSortActive ? .secondary : .tertiary)
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.grant == nil)

                    Spacer(minLength: 4)
                }

                Text(autoSortStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // 「立即整理」单独一行：放在开关右边会把开关标题挤到换行。
                if model.isAutoSortActive, !model.settings.isPaused, pendingSortCount > 0 {
                    Button("立即整理 \(pendingSortCount) 项") {
                        Task { await model.sortNowSkippingDelay() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(model.isScanning || model.isExecuting || model.storageIssue != nil)
                    .help("跳过等待时间，立即检查并归位符合条件的新文件")
                }
            }

            if let summary = model.lastAutoSortSummary {
                Text("上次整理：\(summary.movedCount) 个文件\(summaryDetail(summary))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    // 分类多时一行放不下（法语、日语、印地语的译文更长）：给两行，别截断。
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.isAutoSortActive, !model.settings.isPaused, let next = model.autoSortPreview.upcoming.first {
                Button {
                    openWhereaboutsWindow()
                } label: {
                    HStack(spacing: 5) {
                        Text("下一个")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Image(nsImage: FileIcon.image(forFileName: next.displayName))
                            .resizable()
                            .frame(width: 14, height: 14)
                        Text(next.displayName)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "arrow.right")
                            .font(.caption2)
                            .foregroundStyle(.tint)
                        Text(next.kind.directoryName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.tint)
                            .fixedSize()
                        Spacer(minLength: 2)
                        Text(next.eta.map { Self.dueText($0) } ?? String(localized: "马上", comment: "ETA: right away"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("接下来会被自动整理的文件和它的去处")
                // 「下一个」换人时，旧的向左让位、新的从右边推进来。
                .id(next.id)
                .transition(reduceMotion ? .opacity : .push(from: .trailing))
            }
        }
        .tidyAnimation(value: model.autoSortPreview.upcoming.first?.id)
        .tidyAnimation(value: model.isAutoSortActive)
        .tidyCard(padding: 12, tint: TidyPalette.sky)
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    /// 首次授权目录后问一次：选择之前不会移动任何文件。
    private var autoSortChoiceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("要自动整理新下载的文件吗？")
                .font(.callout)
                .fontWeight(.medium)
            Text("按类型移入「文档」「软件」「图片」等文件夹，只移动不删除。开启前会先预览会移动什么；你选择之前不会动任何文件。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("开启…") {
                    let currentModel = model
                    dismiss()
                    Task { await AutoSortConsent.requestEnable(for: currentModel) }
                }
                .buttonStyle(.borderedProminent)
                Button("只手动整理") {
                    Task { await model.chooseAutoSort(false) }
                }
            }
            .controlSize(.small)
        }
    }

    /// 回答「为什么这些文件还没动」：开没开、什么时候整理、哪些不会整理。
    private var autoSortStatusText: String {
        guard model.grant != nil else {
            return String(localized: "先选择目录，之后可随时开启自动整理。")
        }
        if model.settings.isPaused {
            return String(localized: "暂停期间不整理；继续后会自动补做。")
        }
        guard model.isAutoSortActive else {
            return String(localized: "未开启。开启后，新下载的文件过一段时间会按类型自动归位。")
        }
        let delay = AppSettings.delayText(minutes: model.settings.autoSortDelayMinutes)
        var sentences = [String(localized: "文件最后修改、且进入目录都超过 \(delay)后按类型归位，只移动不删除。")]
        let preview = model.autoSortPreview
        if preview.waitingCount > 0, let next = preview.nextEligibleAt {
            sentences.append(String(localized: "还有 \(preview.waitingCount) 个在等，最早 \(Self.dueText(next)) 到点。"))
        }
        if preview.heldBackCount > 0 {
            sentences.append(String(localized: "\(preview.heldBackCount) 个认不出类型或已保留，不会自动整理。"))
        }
        // 自动整理只处理顶层文件：顶层文件夹会一直留着，如实说出来，免得以为它坏了。
        let folders = model.topLevelFolderNames.count
        if folders > 0 {
            sentences.append(String(localized: "顶层另有 \(folders) 个文件夹，可在整理窗口手动处理。"))
        }
        return LocalizedText.sentences(sentences)
    }

    /// 「可以放心腾出」一行的悬停说明：开发缓存等可以直接删除，不能只说「移到废纸篓」。
    static var devSafeHelp: String {
        String(localized: "下载目录里重复的副本、已装好的安装包，以及可以重新生成的开发缓存、项目构建产物、模拟器测试副本和临时文件。动手前都会先确认；下载目录的文件只移到废纸篓，开发缓存等也可以选择直接删除（直接删除不能恢复）。")
    }

    /// 面板里非下载目录的「可以放心腾出」大小（有 overview 时与概览页同口径）。
    static func nonDownloadsSafeTotal(overview: CleanupOverviewModel?, devCleanup: DevCleanupModel?) -> Int64 {
        if let overview {
            return overview.reclaimableSummary(downloads: ReclaimableSummary()).safe
        }
        return devCleanup?.report.reclaimable.safe ?? 0
    }

    /// 面板「可以放心腾出」行的合计大小（与概览页 `.safe` 完全一致）。
    static func safeReclaimableTotal(
        overview: CleanupOverviewModel?,
        devCleanup: DevCleanupModel?,
        downloads: CleanupReport
    ) -> Int64 {
        if let overview {
            return overview.reclaimableSummary(downloads: downloads.reclaimable).safe
        }
        return (devCleanup?.report.reclaimable.safe ?? 0) + downloads.reclaimable.safe
    }

    /// 到点时间：今天只写时刻；不是今天要带上日期，否则 6 小时、24 小时的等待
    /// 看起来像「已经过点了」（例如现在 23:00，显示「最早 08:00 到点」）。
    static func dueText(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) {
            return String(localized: "明天 \(time)", comment: "due time tomorrow; %@ is a clock time")
        }
        let day = date.formatted(.dateTime.month().day())
        return "\(day) \(time)"
    }

    private func summaryDetail(_ summary: AppModel.AutoSortSummary) -> String {
        let detail = summary.byKind
            .sorted { $0.value > $1.value }
            .map { "\($0.key) \($0.value)" }
            .joined(separator: String(localized: "、", comment: "list separator"))
        return detail.isEmpty ? "" : String(localized: "（\(detail)）", comment: "parenthesized per-category counts after the last sort summary")
    }

    // MARK: 清理提示

    /// 有理由充分、默认会勾选的可清理文件时，显示一行入口。
    @ViewBuilder private var cleanupHint: some View {
        let nonDownloadsSafe = Self.nonDownloadsSafeTotal(overview: overview, devCleanup: devCleanup)
        if nonDownloadsSafe > 0 {
            let total = Self.safeReclaimableTotal(overview: overview, devCleanup: devCleanup, downloads: model.cleanupReport)
            Button {
                MainWindowRouter.shared.showCleanup()
                openWindow(id: WindowID.review)
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "wand.and.sparkles")
                        .foregroundStyle(.tint)
                    Text("可以放心腾出 \(FileInspection.formatBytes(total))")
                        .font(.caption)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TidyActivityButtonStyle())
            .help(Self.devSafeHelp)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
        } else if let summary = model.cleanupSummary {
            Button {
                MainWindowRouter.shared.showCleanup()
                openWindow(id: WindowID.review)
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "wand.and.sparkles")
                        .foregroundStyle(.tint)
                    Text("可清理 \(summary.count) 个文件 · \(FileInspection.formatBytes(summary.size))")
                        .font(.caption)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TidyActivityButtonStyle())
            .help("重复的副本、已装好的安装包、已解压的压缩包等，确认后移到废纸篓")
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
        }
    }

    // MARK: 最近整理

    private var recentActivitySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("最近整理")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    openWhereaboutsWindow()
                } label: {
                    Label("文件去哪了", systemImage: "map")
                }
                .buttonStyle(.borderless)
                .font(.caption2)
                .disabled(model.grant == nil)
                .help("Tidy Mac 把文件放在了哪、接下来会移动什么、以后各类文件会去哪")
            }

            if recentRows.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "clock")
                        .foregroundStyle(.tertiary)
                    Text("整理后，文件去向会出现在这里")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(recentRows) { row in
                        recentRow(row)
                            .transition(TidyMotion.row(reduceMotion: reduceMotion))
                    }
                }
                .tidyAnimation(value: recentRows.map(\.id))
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }

    /// 只取成功归档的记录：失败与跳过的条目留在「整理记录」里说明原因，
    /// 放在这里会让"最近整理"看起来像做了一堆没成的事。
    private var recentRows: [MenuBarActivityRow] {
        MenuBarActivity.recent(from: model.records, limit: Self.recentLimit)
    }

    private func recentRow(_ row: MenuBarActivityRow) -> some View {
        Button {
            revealRecent(row)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: row.systemImage)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(width: 12)

                Text(row.displayName)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)

                Spacer(minLength: 2)

                HStack(spacing: 2) {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 8, weight: .bold))
                    Text(row.destinationName)
                }
                .font(.caption2)
                .foregroundStyle(.tint)
                .fixedSize()

                Text(MenuBarActivity.compactTimeText(row.at))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TidyActivityButtonStyle())
        .help("现在在：\(model.rootDisplayName)/\(row.relativePath)（点一下在 Finder 中选中）")
    }

    private func revealRecent(_ row: MenuBarActivityRow) {
        guard let root = model.accessibleRootURL
                ?? model.grant.map({ URL(fileURLWithPath: $0.displayPath) })
        else { return }
        let target = root.appendingPathComponent(row.relativePath)
        if FileManager.default.fileExists(atPath: target.path) {
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([root])
        }
    }

    // MARK: 底部

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("查看记录") { openHistoryWindow() }
                    .buttonStyle(.borderless)
                    .font(.caption)

                Text("·")
                    .font(.caption)
                    .foregroundStyle(.tertiary)

                Button("清理…") {
                    MainWindowRouter.shared.showCleanup()
                openWindow(id: WindowID.review)
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                // 概览与开发者空间不依赖整理目录：没选目录也能打开。
                .help("找出重复的副本、已装好的安装包、已解压的压缩包和下载残余，确认后移到废纸篓")

                Spacer()

                Button {
                    if let grant = model.grant {
                        NSWorkspace.shared.activateFileViewerSelecting([
                            URL(fileURLWithPath: grant.displayPath)
                        ])
                    }
                } label: {
                    Text("打开整理目录")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(model.grant == nil)
            }

            HStack {
                Button {
                    model.startScan(userInitiated: true)
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(!model.canStartScan)

                Spacer()

                Button("使用说明") {
                    openWindow(id: WindowID.help)
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Text("·")
                    .font(.caption)
                    .foregroundStyle(.tertiary)

                Button("退出") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .help("退出 Tidy Mac (⌘Q)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: 动作

    private func openReviewWindow() {
        // 主窗口可能还停在「清理」的某一页：只说 openWindow 会让它原地不动。
        MainWindowRouter.shared.showReview()
        openWindow(id: WindowID.review)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openHistoryWindow() {
        openWindow(id: WindowID.history)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openWhereaboutsWindow() {
        openWindow(id: WindowID.whereabouts)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openSettings() {
        openWindow(id: WindowID.settings)
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum WindowID {
    static let review = "review"
    static let history = "history"
    static let settings = "settings"
    static let help = "help"
    static let whereabouts = "whereabouts"
}
