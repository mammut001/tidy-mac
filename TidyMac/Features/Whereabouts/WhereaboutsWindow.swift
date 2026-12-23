import SwiftUI
import AppKit

/// 「文件去哪了」窗口：一页回答三件事。
///
/// - **刚刚**：最近一次整理把什么搬去了哪（可以重播动画）。
/// - **现在**：Tidy Mac 放进每个文件夹的文件，像一张目录地图，点一下在 Finder 里选中。
/// - **以后**：接下来会被整理的文件、几点走、去哪；以及新下载的各类文件会被放到哪的规则表。
struct WhereaboutsWindow: View {
    @Environment(AppModel.self) private var model
    @State private var replayToken = UUID()
    /// 每个文件夹当前展开到第几行。几千个文件的文件夹一次全建出来会卡住窗口，按页展开。
    @State private var expansionLimits: [String: Int] = [:]
    @State private var missingNotice: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                TidyPageHeader(
                    title: String(localized: "文件去哪了"),
                    subtitle: String(localized: "刚刚的移动、现在的位置、接下来的去向。"),
                    systemImage: "map",
                    tint: TidyPalette.sky,
                    badge: model.grant == nil ? nil : model.rootDisplayName,
                    horizontalPadding: 0,
                    verticalPadding: 4
                )
                if model.grant == nil {
                    ContentUnavailableView {
                        Label(String(localized: "还没有选择目录"), systemImage: "folder.badge.questionmark")
                    } description: {
                        Text("选择一个目录后，这里会告诉你每个文件被放到了哪。")
                    } actions: {
                        Button(String(localized: "选择目录")) { DirectoryPicker.present(for: model) }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                } else {
                    if let missingNotice {
                        Label(missingNotice, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
                    }
                    // 三段按「刚刚 → 现在 → 接下来 → 以后」的时间顺序依次展开。
                    recentSection.tidyEntrance(index: 0)
                    mapSection.tidyEntrance(index: 1)
                    upcomingSection.tidyEntrance(index: 2)
                    rulesSection.tidyEntrance(index: 3)
                }
            }
            .tidyAnimation(value: missingNotice)
            .tidyAnimation(value: model.lastMoveBatch?.id)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 620, minHeight: 560)
        .tidyAppearance()
    }

    private var rootURL: URL? {
        model.accessibleRootURL ?? model.grant.map { URL(fileURLWithPath: $0.displayPath) }
    }

    // MARK: 刚刚

    /// 纯计算，标成 `nonisolated` 让测试可以在非主线程调用。
    nonisolated static func isTrashBatch(_ batch: MoveBatch) -> Bool {
        batch.moves.first?.action == .trash
    }

    @ViewBuilder private var recentSection: some View {
        if let batch = model.lastMoveBatch {
            SectionCard(
                title: String(localized: "刚刚", comment: "section title: the most recent move batch"),
                subtitle: "\(batch.title) · \(batch.at.formatted(date: .omitted, time: .shortened))",
                systemImage: "clock.arrow.circlepath",
                tint: TidyPalette.amber
            ) {
                MoveFlightView(batch: batch)
                    // 换了一批文件要当成新视图：否则上一批的落地计数和动画状态会留着，
                    // 标题说 8 个文件、徽标还是上一批的 1。
                    .id(MoveFlightBehavior.identity(batchID: batch.id, replayToken: replayToken))
                    .frame(height: 100)
                HStack {
                    Button {
                        replayToken = UUID()
                    } label: {
                        Label("再演示一次", systemImage: "play.circle")
                            .symbolEffect(.bounce, value: replayToken)
                    }
                    Spacer()
                    if Self.isTrashBatch(batch) {
                        Button(String(localized: "打开废纸篓")) { CleanupOverviewView.openTrash() }
                    } else {
                        Button("在 Finder 中显示这些文件") { reveal(batch.moves.compactMap(\.toRelativePath)) }
                    }
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: 现在

    private var mapSection: some View {
        let folders = model.destinationFolders
        // 每个文件行的悬停说明都要用到根目录名：只取一次，别让每一行都去查 FileManager。
        let rootName = model.rootDisplayName
        return SectionCard(
            title: String(localized: "现在在哪"),
            subtitle: folders.isEmpty
                ? String(localized: "Tidy Mac 还没有移动过文件。")
                : String(localized: "Tidy Mac 放进这些文件夹、还没被放回原位的文件。点文件名在 Finder 中选中。"),
            systemImage: "map"
        ) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    if let rootURL { NSWorkspace.shared.open(rootURL) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "tray.and.arrow.down.fill")
                            .foregroundStyle(.tint)
                        Text(rootName)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                        Text(model.grant?.displayPath ?? "")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .buttonStyle(.plain)
                .help("在 Finder 中打开")

                ForEach(Array(folders.enumerated()), id: \.element.id) { index, folder in
                    folderBranch(folder, index: index, isLast: index == folders.count - 1, rootName: rootName)
                        .transition(TidyMotion.row(reduceMotion: reduceMotion))
                }
            }
            .tidyAnimation(value: folders.map(\.id))
        }
    }

    private func folderBranch(_ folder: DestinationFolder, index: Int, isLast: Bool, rootName: String) -> some View {
        let limit = expansionLimits[folder.id] ?? WhereaboutsExpansion.collapsedCount
        let visible = Array(folder.files.prefix(limit))
        return HStack(alignment: .top, spacing: 0) {
            TreeConnector(isLast: isLast, index: index)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.tint)
                        .overlay(
                            Image(systemName: folder.systemImage)
                                .font(.system(size: 7, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(y: 1)
                        )
                    Text(folder.relativePath)
                        .font(.callout.weight(.medium))
                    Text("\(folder.files.count) 个")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .tidyNumeric(folder.files.count)
                    Spacer()
                    Button("打开") { open(folder.relativePath) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                // 文件多的文件夹按页展开：几千行一次性建出来会把窗口卡住。
                ForEach(visible) { file in
                    Button {
                        reveal([file.currentRelativePath])
                    } label: {
                        HStack(spacing: 6) {
                            Image(nsImage: FileIcon.image(forFileName: file.displayName))
                                .resizable()
                                .frame(width: 16, height: 16)
                            Text(file.displayName)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if file.origin == .autoSort {
                                Text("自动")
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                                    .background(.quaternary, in: Capsule())
                            }
                            Spacer(minLength: 4)
                            Text(MenuBarActivity.compactTimeText(file.at))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("原来在 \(rootName)/\(file.originalRelativePath)，现在在 \(rootName)/\(file.currentRelativePath)")
                    .transition(TidyMotion.row(reduceMotion: reduceMotion))
                }
                if folder.files.count > WhereaboutsExpansion.collapsedCount {
                    if WhereaboutsExpansion.hasMore(current: limit, folderFileCount: folder.files.count) {
                        Button(String(localized: "还有 \(folder.files.count - limit) 个…")) {
                            withAnimation(TidyMotion.animation(reduceMotion: reduceMotion)) {
                                expansionLimits[folder.id] = WhereaboutsExpansion.nextLimit(current: limit, folderFileCount: folder.files.count)
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    } else {
                        Button(String(localized: "收起", comment: "button: collapse list")) {
                            withAnimation(TidyMotion.animation(reduceMotion: reduceMotion)) {
                                expansionLimits[folder.id] = WhereaboutsExpansion.collapsedCount
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
            }
            .padding(.vertical, 6)
            .padding(.leading, 4)
        }
    }

    // MARK: 接下来

    private var upcomingSection: some View {
        let upcoming = model.autoSortPreview.upcoming
        let subtitle: String
        if !model.isAutoSortActive {
            subtitle = String(localized: "自动整理没有开启：不会自动移动任何文件。开启后，下面这些会按规则归位。")
        } else if model.settings.isPaused {
            subtitle = String(localized: "已暂停：继续后才会整理。")
        } else if upcoming.isEmpty {
            subtitle = String(localized: "现在没有在等的文件。新下载的文件会在等待时间过后按下面的规则归位。")
        } else {
            subtitle = String(localized: "这些文件等够 \(AppSettings.delayText(minutes: model.settings.autoSortDelayMinutes))后会被移走。")
        }
        return SectionCard(title: String(localized: "接下来", comment: "section title: upcoming auto-sort"), subtitle: subtitle, systemImage: "hourglass", tint: TidyPalette.coral) {
            // 一项被整理走时，它从列表里淡出，后面的往上补位。
            ForEach(upcoming.prefix(12)) { item in
                HStack(spacing: 8) {
                    Image(nsImage: FileIcon.image(forFileName: item.displayName))
                        .resizable()
                        .frame(width: 18, height: 18)
                    Text(item.displayName)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    Spacer(minLength: 6)
                    Breadcrumb(parts: [model.rootDisplayName, item.kind.directoryName])
                        .frame(maxWidth: 200, alignment: .trailing)
                    Self.etaLabel(item.eta.map { MenuBarPanel.dueText($0) } ?? String(localized: "下次整理", comment: "ETA placeholder: at the next sort run"))
                }
                .transition(TidyMotion.row(reduceMotion: reduceMotion))
            }
            if upcoming.count > 12 {
                Text("还有 \(upcoming.count - 12) 个…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .tidyAnimation(value: upcoming.prefix(12).map(\.id))
    }

    static func etaLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 78, alignment: .trailing)
    }

    // MARK: 以后

    private var rulesSection: some View {
        SectionCard(
            title: String(localized: "以后会去哪"),
            subtitle: String(localized: "新下载到「\(model.rootDisplayName)」顶层的文件，自动整理时按这张表从上往下找第一条符合的。只移动，不删除；重名时加「 (2)」，不覆盖。"),
            systemImage: "signpost.right.and.left",
            tint: TidyPalette.lavender
        ) {
            ForEach(Whereabouts.routes(preferenceRules: model.preferenceRules)) { route in
                HStack(spacing: 8) {
                    Image(systemName: route.systemImage)
                        .frame(width: 18)
                        .foregroundStyle(route.folder == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(route.matches)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        if route.source == .preference {
                            Text("你的偏好")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(minWidth: 240, alignment: .leading)
                    .layoutPriority(1)
                    Spacer(minLength: 8)
                    if let folder = route.folder {
                        Breadcrumb(parts: [model.rootDisplayName, folder])
                            .frame(maxWidth: 220, alignment: .trailing)
                    } else {
                        Text("留在原地，等你决定")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
            Text("手动整理时你确认的去处优先；在「设置 › 偏好规则」里可以加「某种扩展名 → 某个文件夹」。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
    }

    // MARK: Finder

    private func reveal(_ relativePaths: [String]) {
        guard let rootURL else { return }
        let urls = relativePaths
            .map { rootURL.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if urls.isEmpty {
            missingNotice = String(localized: "文件已经不在 Tidy Mac 放的位置了，可能被你移走、改名或删除了。已打开\(model.rootDisplayName)。")
            NSWorkspace.shared.activateFileViewerSelecting([rootURL])
        } else {
            missingNotice = nil
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    private func open(_ relativeFolder: String) {
        guard let rootURL else { return }
        let url = rootURL.appendingPathComponent(relativeFolder, isDirectory: true)
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: url.path) ? url : rootURL)
    }
}

/// 「现在在哪」里每个文件夹展开多少行。
///
/// 以前点「还有 N 个…」会把整批文件一次性建出来：几千行加上每行的格式化与
/// 目录名查询都在主线程，窗口会明显卡住。现在按页展开，每页固定一小段。
enum WhereaboutsExpansion {
    /// 收起时显示几行。
    static let collapsedCount = 3
    /// 点一次「还有 N 个…」多显示几行。
    static let pageSize = 200

    /// 再点一次「还有 N 个…」之后应该显示到第几行（不超过文件总数）。
    static func nextLimit(current: Int, folderFileCount: Int) -> Int {
        min(max(current, collapsedCount) + pageSize, max(folderFileCount, collapsedCount))
    }

    /// 是否还有没显示的文件。
    static func hasMore(current: Int, folderFileCount: Int) -> Bool {
        current < folderFileCount
    }
}

/// 带标题的分组卡片。
private struct SectionCard<Content: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    var tint: Color = TidyPalette.sky
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                TidyIconTile(systemImage: systemImage, color: tint, size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(TidyPalette.textPrimary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(TidyPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tidyCard(padding: 18, tint: tint)
    }
}

/// 目录树的连接线：「├─」或「└─」。
///
/// 第一次出现时按分支顺序依次「画」出来：先竖线、再拐向文件夹，读起来像目录在长出枝杈。
private struct TreeConnector: View {
    let isLast: Bool
    var index: Int = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = TidyMotion.skipsEntrance

    var body: some View {
        TreeConnectorShape(isLast: isLast)
            .trim(from: 0, to: drawn || reduceMotion ? 1 : 0)
            .stroke(.tertiary, style: StrokeStyle(lineWidth: 1, lineCap: .round))
            .onAppear {
                guard !drawn else { return }
                let delay = 0.12 + Double(min(index, 10)) * 0.07
                withAnimation(.easeOut(duration: 0.35).delay(delay)) { drawn = true }
            }
    }
}

private struct TreeConnectorShape: Shape {
    let isLast: Bool

    func path(in rect: CGRect) -> Path {
        let x: CGFloat = 8
        let elbow: CGFloat = 15
        var path = Path()
        // 一笔画完：沿竖线下到拐点、拐向右边；非末尾分支再从拐点继续往下接下一枝。
        path.move(to: CGPoint(x: x, y: 0))
        path.addLine(to: CGPoint(x: x, y: elbow))
        path.addLine(to: CGPoint(x: rect.width, y: elbow))
        if !isLast {
            path.move(to: CGPoint(x: x, y: elbow))
            path.addLine(to: CGPoint(x: x, y: rect.height))
        }
        return path
    }
}
