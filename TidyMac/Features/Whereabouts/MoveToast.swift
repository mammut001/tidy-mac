import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 整理搬动文件后，屏幕右上角（菜单栏下方）弹出的去向提示。
///
/// 解决的问题：自动整理在后台进行，桌面变干净了，但你不知道东西去了哪。
/// 这里用一小段动画把「从哪来 → 到哪去」演一遍：文件图标从授权目录飞进各自的文件夹，
/// 下面列出每个文件的完整去处，点一下就在 Finder 里选中它。
///
/// 不抢焦点（non-activating panel），九秒后自动收起。
///
/// 自动整理把敏感文件送进安全箱时，卡片只写「敏感文件」、不写文件名：
/// 它会盖在全屏演示或投屏的画面上，把文件名和去处暴露给旁边的人。
/// 去向提示停留时长（纯逻辑，方便测试）。
enum MoveToastTiming {
    static let defaultVisibleSeconds: TimeInterval = 9
    static let voiceOverVisibleSeconds: TimeInterval = 15

    static func visibleSeconds(voiceOver: Bool) -> TimeInterval {
        voiceOver ? voiceOverVisibleSeconds : defaultVisibleSeconds
    }
}

/// 去向提示里哪些文件名要隐去（纯逻辑，方便测试）。
enum MoveToastPrivacy {
    /// 自动整理把文件送进安全箱时，卡片会在别的应用上面自动弹出（可能正在投屏或全屏演示）：
    /// 这时不显示文件名，只说「敏感文件」。手动确认的批次不动——用户刚亲手选了这些文件。
    /// 文件图标、去处和「点一下在 Finder 中显示」都保留。
    static func hidesFileName(origin: PlanOrigin, kind: FileKind?) -> Bool {
        origin == .autoSort && kind == .safeBox
    }

    /// 隐去文件名时显示的占位文字。
    static var hiddenFileNameLabel: String { String(localized: "敏感文件", comment: "move toast: placeholder instead of a Safe Box file's name") }
}

/// 飞行动画是否直接以结束状态呈现（纯逻辑，方便测试）。
enum MoveFlightBehavior {
    static func shouldStartFinished(startsFinished: Bool, reduceMotion: Bool) -> Bool {
        startsFinished || reduceMotion
    }

    /// 动画视图的身份：换了一批文件、或用户点了「再演示一次」，都必须是新的视图。
    ///
    /// 只用 replayToken 的话，窗口开着时来了新的一批，视图身份不变、`onAppear` 不再执行，
    /// 卡片标题说 8 个文件，落地徽标却还是上一批的数字。
    static func identity(batchID: UUID, replayToken: UUID) -> String {
        "\(batchID.uuidString)-\(replayToken.uuidString)"
    }
}

@MainActor
final class MoveToastPresenter {
    static let shared = MoveToastPresenter()

    private var panel: NSPanel?
    private var dismissWork: DispatchWorkItem?
    private var isHovering = false

    func show(_ batch: MoveBatch, model: AppModel) {
        show(batch, rootURL: model.accessibleRootURL ?? model.grant.map { URL(fileURLWithPath: $0.displayPath) })
    }

    func show(_ batch: MoveBatch, rootURL: URL?) {
        let view = MoveToastView(
            batch: batch,
            rootURL: rootURL,
            onClose: { [weak self] in self?.dismiss() },
            onOpenMap: { [weak self] in
                self?.dismiss()
                NotificationCenter.default.post(name: .tidymacOpenWhereabouts, object: nil)
            },
            onHoverChanged: { [weak self] hovering in
                self?.setHovering(hovering)
            }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = [.preferredContentSize]

        isHovering = false
        let panel = self.panel ?? makePanel()
        panel.contentView = hosting
        let size = hosting.fittingSize
        panel.setFrame(Self.frame(for: size), display: true)
        self.panel = panel
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            panel.animator().alphaValue = 1
        }
        // 非激活面板不会取得焦点，VoiceOver 读不到视图上的 accessibilityLabel，这里主动播报。
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: MoveFlightView.accessibilitySummary(for: batch),
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
        scheduleDismiss()
    }

    /// 挂在 Tidy Mac 的菜单栏图标正下方（像从图标里掉出来的），找不到图标时放在屏幕右上角。
    /// 不放在最右上角的固定位置：那里是系统通知横幅的位置，会被盖住。
    static func frame(for size: NSSize) -> NSRect {
        let statusWindow = NSApp.windows.first { window in
            String(describing: type(of: window)).contains("StatusBarWindow") && window.isVisible
        }
        let screen = statusWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1_440, height: 900)
        var x = visible.maxX - size.width - 12
        if let icon = statusWindow?.frame {
            x = icon.midX - size.width / 2
        }
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        return NSRect(x: x, y: visible.maxY - size.height - 6, width: size.width, height: size.height)
    }

    func dismiss() {
        dismissWork?.cancel()
        dismissWork = nil
        isHovering = false
        panel?.orderOut(nil)
    }

    private func setHovering(_ hovering: Bool) {
        isHovering = hovering
        if hovering {
            dismissWork?.cancel()
            dismissWork = nil
        } else if panel?.isVisible == true {
            scheduleDismiss()
        }
    }

    private func scheduleDismiss() {
        dismissWork?.cancel()
        dismissWork = nil
        guard !isHovering else { return }
        let work = DispatchWorkItem { [weak self] in self?.dismiss() }
        dismissWork = work
        let delay = MoveToastTiming.visibleSeconds(voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 200),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: true
        )
        panel.isFloatingPanel = true
        // 比普通窗口高、比系统通知横幅低一点：贴着菜单栏图标出现。
        panel.level = .popUpMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        // 提示条固定深色：毛玻璃和文字都跟着面板外观走，不会出现白字配浅底。
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        return panel
    }
}

extension Notification.Name {
    static let tidymacOpenWhereabouts = Notification.Name("TidyMac.openWhereabouts")
}

// MARK: - 视图

struct MoveToastView: View {
    let batch: MoveBatch
    let rootURL: URL?
    var onClose: () -> Void = {}
    var onOpenMap: () -> Void = {}
    /// 鼠标悬停时暂停自动收起，避免「点一下在 Finder 中显示」时卡片突然消失。
    var onHoverChanged: (Bool) -> Void = { _ in }
    /// 截图／预览用：直接画动画结束后的样子。
    var startsFinished = false

    private static let listLimit = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: batch.origin == .autoSort ? "sparkles" : "checkmark.circle.fill")
                    .foregroundStyle(.tint)
                Text(batch.title)
                    .font(.callout.weight(.semibold))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            MoveFlightView(batch: batch, startsFinished: startsFinished)
                .frame(height: 92)

            VStack(alignment: .leading, spacing: 5) {
                ForEach(batch.moves.prefix(Self.listLimit)) { move in
                    MoveRow(move: move, origin: batch.origin, rootName: batch.rootName) { reveal([move]) }
                }
                if batch.moves.count > Self.listLimit {
                    Text("还有 \(batch.moves.count - Self.listLimit) 个…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Button("在 Finder 中显示") { reveal(batch.moves) }
                Spacer()
                Button("所有文件去哪了 →", action: onOpenMap)
                    .buttonStyle(.borderless)
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 360)
        // 提示条浮在桌面上：和窗口一样用青绿强调色，深浅跟着面板外观。
        .tint(TidyPalette.accent)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 0.5)
        )
        .onHover(perform: onHoverChanged)
    }

    enum RevealTarget: Equatable {
        case files([URL])
        case trash
        case root(URL)
    }

    /// 纯计算（文件在不在由注入的 `exists` 回答），标成 `nonisolated` 让测试可以在非主线程调用。
    nonisolated static func revealTarget(
        moves: [MoveEvent],
        rootURL: URL,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> RevealTarget {
        let urls = moves.compactMap { move -> URL? in
            guard let path = move.toRelativePath else { return nil }
            let url = rootURL.appendingPathComponent(path)
            return exists(url.path) ? url : nil
        }
        if urls.isEmpty {
            // 移到废纸篓的文件不在授权目录里：打开真实的 ~/.Trash，避免沙盒解析到容器内。
            return moves.contains(where: { $0.action == .trash }) ? .trash : .root(rootURL)
        }
        return .files(urls)
    }

    private func reveal(_ moves: [MoveEvent]) {
        guard let rootURL else { return }
        switch Self.revealTarget(moves: moves, rootURL: rootURL) {
        case .files(let urls):
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        case .trash:
            CleanupOverviewView.openTrash()
        case .root(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

/// 一行：文件图标 + 名字，下一行是完整去处「下载 › 文档 › 名字」。
private struct MoveRow: View {
    let move: MoveEvent
    let origin: PlanOrigin
    let rootName: String
    let onReveal: () -> Void

    /// 自动整理把敏感文件送进安全箱时，不显示文件名。
    private var hidesFileName: Bool {
        MoveToastPrivacy.hidesFileName(origin: origin, kind: move.kind)
    }

    var body: some View {
        Button(action: onReveal) {
            HStack(spacing: 8) {
                Image(nsImage: FileIcon.image(forFileName: move.displayName))
                    .resizable()
                    .frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(hidesFileName ? MoveToastPrivacy.hiddenFileNameLabel : move.displayName)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Breadcrumb(parts: Array(move.breadcrumb(rootName: rootName).dropLast()))
                }
                Spacer(minLength: 0)
                Image(systemName: "magnifyingglass")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("在 Finder 中显示")
    }
}

/// 「下载 › 文档」这样的路径。
struct Breadcrumb: View {
    let parts: [String]

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.turn.down.right")
                .font(.caption2)
                .foregroundStyle(.tint)
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                // 目录名太长时先截前面的（根目录），最后一级（目标文件夹）始终完整显示。
                Text(part)
                    .font(.caption2.weight(index == parts.count - 1 ? .semibold : .regular))
                    .foregroundStyle(index == parts.count - 1 ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(index == parts.count - 1 ? 2 : 0)
            }
        }
    }
}

// MARK: - 动画：文件从源目录飞进各自的文件夹

struct MoveFlightView: View {
    let batch: MoveBatch
    var startsFinished = false

    /// 最多画几个去处（其余合并成「其他」不画）、几个飞行的文件。
    private static let destinationLimit = 3
    private static let flyerLimit = 6

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var launched = false
    @State private var landedCounts: [String: Int] = [:]

    private var shouldStartFinished: Bool {
        MoveFlightBehavior.shouldStartFinished(startsFinished: startsFinished, reduceMotion: reduceMotion)
    }

    private var destinations: [(label: String, symbol: String, count: Int)] {
        Array(batch.destinations.prefix(Self.destinationLimit))
    }

    private var flyers: [MoveEvent] {
        let labels = Set(destinations.map(\.label))
        return Array(batch.moves.filter { labels.contains($0.destinationLabel(rootName: batch.rootName)) }.prefix(Self.flyerLimit))
    }

    var body: some View {
        GeometryReader { geo in
            let source = CGPoint(x: 34, y: geo.size.height / 2)
            let targets = targetPoints(in: geo.size)
            ZStack {
                // 虚线轨迹
                ForEach(Array(destinations.enumerated()), id: \.offset) { index, _ in
                    Path { path in
                        path.move(to: source)
                        path.addQuadCurve(to: targets[index], control: control(from: source, to: targets[index]))
                    }
                    .stroke(.tint.opacity(0.35), style: StrokeStyle(lineWidth: 1.2, dash: [3, 4]))
                }

                // 源目录
                FolderBadge(symbol: "tray.and.arrow.down", title: batch.rootName, count: nil, highlighted: false)
                    .position(source)

                // 目标文件夹
                ForEach(Array(destinations.enumerated()), id: \.offset) { index, destination in
                    FolderBadge(
                        symbol: destination.symbol,
                        title: destination.label,
                        count: landedCounts[destination.label].map { min($0, destination.count) },
                        highlighted: (landedCounts[destination.label] ?? 0) > 0,
                        finalCount: destination.count
                    )
                    .position(targets[index])
                }

                // 飞行的文件
                ForEach(Array(flyers.enumerated()), id: \.element.id) { index, move in
                    let label = move.destinationLabel(rootName: batch.rootName)
                    let targetIndex = destinations.firstIndex { $0.label == label } ?? 0
                    Image(nsImage: FileIcon.image(forFileName: move.displayName))
                        .resizable()
                        .frame(width: 24, height: 24)
                        .modifier(FlightEffect(
                            progress: launched ? 1 : 0,
                            from: source,
                            to: targets[targetIndex],
                            control: control(from: source, to: targets[targetIndex])
                        ))
                        .animation(
                            shouldStartFinished ? nil : .easeInOut(duration: 0.75).delay(0.25 + Double(index) * 0.28),
                            value: launched
                        )
                }
            }
        }
        .onAppear(perform: start)
        .onChange(of: reduceMotion) { _, enabled in
            if enabled {
                launched = true
                landedCounts = Dictionary(uniqueKeysWithValues: destinations.map { ($0.label, $0.count) })
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    static func accessibilitySummary(for batch: MoveBatch) -> String {
        let parts = batch.destinations
            .map { String(localized: "\($0.count) 个到\($0.label)", comment: "one destination in the move summary: count, folder") }
            .joined(separator: String(localized: "，", comment: "list separator in move summary"))
        return String(localized: "从\(batch.rootName)移出：\(parts)", comment: "move summary: source folder, list of destinations")
    }

    private var accessibilitySummary: String {
        Self.accessibilitySummary(for: batch)
    }

    private func start() {
        if shouldStartFinished {
            launched = true
            landedCounts = Dictionary(uniqueKeysWithValues: destinations.map { ($0.label, $0.count) })
            return
        }
        launched = true
        // 每个文件落地时，对应文件夹的计数 +1 并跳一下。
        for (index, move) in flyers.enumerated() {
            let label = move.destinationLabel(rootName: batch.rootName)
            let landing = 0.25 + Double(index) * 0.28 + 0.75
            DispatchQueue.main.asyncAfter(deadline: .now() + landing) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.5)) {
                    landedCounts[label, default: 0] += 1
                }
            }
        }
        // 没画出飞行动画的文件（超出上限）最后一次性补上计数。
        let finalLanding = 0.25 + Double(max(flyers.count - 1, 0)) * 0.28 + 0.9
        DispatchQueue.main.asyncAfter(deadline: .now() + finalLanding) {
            withAnimation(.easeOut(duration: 0.2)) {
                landedCounts = Dictionary(uniqueKeysWithValues: destinations.map { ($0.label, $0.count) })
            }
        }
    }

    private func targetPoints(in size: CGSize) -> [CGPoint] {
        let count = max(destinations.count, 1)
        let x = size.width - 46
        if count == 1 { return [CGPoint(x: x, y: size.height / 2)] }
        let step = (size.height - 16) / CGFloat(count - 1)
        return (0..<count).map { CGPoint(x: x - CGFloat($0 % 2) * 64, y: 8 + CGFloat($0) * step) }
    }

    private func control(from: CGPoint, to: CGPoint) -> CGPoint {
        CGPoint(x: (from.x + to.x) / 2, y: min(from.y, to.y) - 34)
    }
}

/// 沿二次贝塞尔曲线移动，起飞时略放大、落地时缩小淡出（像被文件夹吸进去）。
private struct FlightEffect: ViewModifier, @MainActor Animatable {
    var progress: Double
    let from: CGPoint
    let to: CGPoint
    let control: CGPoint

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let t = CGFloat(progress)
        let u = 1 - t
        let point = CGPoint(
            x: u * u * from.x + 2 * u * t * control.x + t * t * to.x,
            y: u * u * from.y + 2 * u * t * control.y + t * t * to.y
        )
        let scale = progress < 0.15 ? 0.7 + progress * 3 : 1.15 - progress * 0.75
        return content
            .scaleEffect(max(scale, 0.3))
            .opacity(progress >= 0.98 ? 0 : (progress <= 0.001 ? 0 : 1))
            .position(point)
    }
}

/// 文件夹图标 + 名字 + 已落地的数量。
private struct FolderBadge: View {
    let symbol: String
    let title: String
    let count: Int?
    let highlighted: Bool
    var finalCount: Int? = nil

    var body: some View {
        VStack(spacing: 3) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(highlighted ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary.opacity(0.55)))
                    .overlay(
                        Image(systemName: symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .offset(y: 3)
                    )
                    .scaleEffect(highlighted ? 1.0 : 0.94)
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor, in: Capsule())
                        .offset(x: 10, y: -4)
                        .transition(.scale.combined(with: .opacity))
                        .id(count)
                }
            }
            Text(title)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .frame(maxWidth: 76)
        }
    }
}

/// 按文件名取 Finder 里的类型图标（不读文件本身，文件已经不在原处也能用）。
enum FileIcon {
    @MainActor
    static func image(forFileName name: String) -> NSImage {
        let ext = (name as NSString).pathExtension
        let type = UTType(filenameExtension: ext) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }
}

#if DEV_TOOLS
extension MoveToastPresenter {
    /// `--toast-demo`：用一批假数据演示去向提示（不碰任何文件），用于检查动画与位置。
    func showDemo() {
        // l10n:data-begin
        func move(_ name: String, _ kind: FileKind) -> MoveEvent {
            MoveEvent(id: UUID(), displayName: name, fromRelativePath: name,
                      toRelativePath: "\(kind.directoryName)/\(name)", action: .archive, kind: kind)
        }
        let batch = MoveBatch(origin: .autoSort, rootName: "下载", moves: [
            move("2026 年度报告.pdf", .documents),
            move("Kanjo-0.3.1-macos.dmg", .apps),
            move("截屏 2026-12-01 21.14.png", .images),
            move("合同扫描件.docx", .documents),
            move("lecture-week12.mp4", .media),
        ])
        // l10n:data-end
        show(batch, rootURL: nil)
    }
}
#endif
