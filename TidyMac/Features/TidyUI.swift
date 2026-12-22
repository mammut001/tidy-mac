import SwiftUI

/// 界面配色：固定的深色画布 + 每类内容一个高饱和强调色。
///
/// 不用系统灰底：系统灰在浅色和深色下都只有很淡的一层层次，卡片和背景分不开，
/// 文字也偏灰。这里统一成「近黑画布 + 渐变描边卡片 + 白字」，层次靠明确的文字
/// 层级（97% / 82% / 58% 白）和强调色，而不是靠系统材质。
enum TidyPalette {
    // MARK: 画布与卡片

    static let canvasTop = Color(red: 0.20, green: 0.21, blue: 0.25)
    static let canvasBottom = Color(red: 0.12, green: 0.13, blue: 0.16)
    static var canvas: LinearGradient {
        LinearGradient(colors: [canvasTop, canvasBottom], startPoint: .top, endPoint: .bottom)
    }
    /// 侧栏底：比画布再压暗一点，和内容区拉开。
    static let sidebar = Color.black.opacity(0.22)
    /// 卡片底：黑底上再叠一层强调色。
    static let cardFill = Color.black.opacity(0.26)
    static let separator = Color.white.opacity(0.10)

    // MARK: 文字层级

    static let textPrimary = Color.white.opacity(0.97)
    static let textSecondary = Color.white.opacity(0.82)
    static let textTertiary = Color.white.opacity(0.58)

    // MARK: 强调色

    /// 品牌色：青绿。
    static let accent = Color(red: 0.25, green: 0.78, blue: 0.72)
    static let coral = Color(red: 0.92, green: 0.52, blue: 0.40)
    static let sky = Color(red: 0.42, green: 0.68, blue: 0.98)
    static let lavender = Color(red: 0.62, green: 0.52, blue: 0.92)
    static let amber = Color(red: 0.96, green: 0.74, blue: 0.32)
    static let rose = Color(red: 0.95, green: 0.40, blue: 0.64)
    static let lime = Color(red: 0.52, green: 0.80, blue: 0.34)
    static let mint = Color(red: 0.40, green: 0.82, blue: 0.60)
    static let warning = Color(red: 0.98, green: 0.62, blue: 0.30)
    static let danger = Color(red: 0.95, green: 0.38, blue: 0.34)
}

extension View {
    /// 全应用统一外观：固定深色、青绿强调色、渐变画布。
    ///
    /// `colorScheme` 环境值和 `preferredColorScheme` 都要设：前者决定 `.primary`、材质这些
    /// 语义颜色怎么解析（离屏渲染、嵌在别的窗口里时窗口外观不归我们管），后者让窗口跟着变深色。
    func tidyAppearance() -> some View {
        tint(TidyPalette.accent)
            .accentColor(TidyPalette.accent)
            .environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark)
            .background { TidyPalette.canvas.ignoresSafeArea() }
    }

    /// 浮在画布上的卡片：黑底 + 强调色淡染 + 渐变描边 + 柔和投影。
    func tidyCard(padding: CGFloat = 14, tint: Color = TidyPalette.accent) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return self
            .padding(padding)
            .background {
                shape
                    .fill(TidyPalette.cardFill)
                    .overlay(shape.fill(tint.opacity(0.08)))
                    .overlay(alignment: .top) {
                        shape.fill(
                            LinearGradient(colors: [Color.white.opacity(0.05), .clear],
                                           startPoint: .top, endPoint: .center)
                        )
                    }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(colors: [tint.opacity(0.38), tint.opacity(0.05)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 0.75
                )
            }
            .shadow(color: Color.black.opacity(0.30), radius: 12, x: 0, y: 6)
    }

    /// 侧栏底：压暗的半透明黑，列表要自己把系统底色藏起来（`scrollContentBackground(.hidden)`）。
    func tidySidebar() -> some View {
        background(TidyPalette.sidebar)
    }
}

struct TidyIconTile: View {
    let systemImage: String
    var color: Color = TidyPalette.accent
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.42, weight: .bold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(Circle().fill(color.opacity(0.14)))
            .overlay(Circle().strokeBorder(color.opacity(0.32), lineWidth: 0.75))
            .accessibilityHidden(true)
    }
}

struct TidyBadge: View {
    let text: String
    var color: Color = TidyPalette.accent
    var maxWidth: CGFloat? = nil

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.middle)
            .fixedSize(horizontal: maxWidth == nil, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .frame(maxWidth: maxWidth)
            .background(color.opacity(0.16), in: Capsule())
            .overlay(Capsule().strokeBorder(color.opacity(0.28), lineWidth: 0.5))
            .help(text)
    }
}

struct TidyPageHeader: View {
    let title: String
    let subtitle: String
    let systemImage: String
    var tint: Color = TidyPalette.accent
    var badge: String? = nil
    var horizontalPadding: CGFloat = 22
    var verticalPadding: CGFloat = 18

    var body: some View {
        HStack(spacing: 12) {
            TidyIconTile(systemImage: systemImage, color: tint, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(TidyPalette.textPrimary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(TidyPalette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let badge { TidyBadge(text: badge, color: tint, maxWidth: 160) }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TidySidebarRow: View {
    let title: String
    let systemImage: String
    var tint: Color = TidyPalette.accent
    var count: Int? = nil
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // 切换分区时选中底色淡入淡出、右侧内容跟着过渡（内容侧用 `.id` + transition 接住这次动画）。
        Button {
            withAnimation(TidyMotion.animation(reduceMotion: reduceMotion)) { action() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(tint)
                    .frame(width: 18)
                Text(title)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? TidyPalette.textPrimary : TidyPalette.textSecondary)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                if let count {
                    Text("\(count)")
                        .font(.caption.monospacedDigit())
                        .fixedSize()
                        .tidyNumeric(count)
                        .foregroundStyle(isSelected ? tint : TidyPalette.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            // 上下各 10 pt 时「整理建议」6 项加「清理」8 页在默认窗口高度放不下，底下几页要滚动才看得到。
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(tint.opacity(0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(tint.opacity(0.35), lineWidth: 0.75)
                        )
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 侧栏列表默认给每行上下留白，行距比行本身还高；去掉后 14 行才放得进默认窗口高度。
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(title)
    }
}

/// 悬停只改变背景；保留原生按钮焦点、键盘与无障碍行为。
struct TidyActivityButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        ActivityBody(configuration: configuration, reduceMotion: reduceMotion)
    }

    private struct ActivityBody: View {
        let configuration: Configuration
        let reduceMotion: Bool
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    TidyPalette.accent.opacity(configuration.isPressed ? 0.14 : isHovered ? 0.07 : 0),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
        }
    }
}

// MARK: - 动效

/// 全应用统一的动效节奏。
///
/// 原则：动画只用来说明「什么变了、东西去了哪」，不做装饰；
/// 打开「减少动态效果」时一律退化成短暂的淡入淡出，不做位移、缩放和弹跳。
enum TidyMotion {
    /// 状态切换、列表增删：快而不弹。
    static let snappy = Animation.spring(response: 0.34, dampingFraction: 0.86)
    /// 数字变化、轻微强调。
    static let gentle = Animation.easeInOut(duration: 0.22)
    /// 减少动态效果时的替代：只做透明度变化。
    static let reduced = Animation.easeOut(duration: 0.12)

    static func animation(_ base: Animation = snappy, reduceMotion: Bool) -> Animation {
        reduceMotion ? reduced : base
    }

    /// 内容从上方滑入（新状态、新提醒）；减少动态效果时只淡入。
    static func slideIn(reduceMotion: Bool, edge: Edge = .top) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }

    /// 列表里的一行出现／消失：插入时从上方轻推进来，移除时缩小淡出。
    static func row(reduceMotion: Bool) -> AnyTransition {
        reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .push(from: .top).combined(with: .opacity),
                removal: .scale(scale: 0.96, anchor: .leading).combined(with: .opacity)
            )
    }

    /// 测试与离屏渲染时直接给出最终状态，避免快照拍到半透明的中间帧。
    static var skipsEntrance: Bool { RuntimeEnvironment.isIsolated }
}

extension View {
    /// 跟随 `value` 变化的动画，自动遵守「减少动态效果」。
    func tidyAnimation<V: Equatable>(_ base: Animation = TidyMotion.snappy, value: V) -> some View {
        modifier(TidyAnimationModifier(base: base, value: value))
    }

    /// 首次出现时按序淡入上浮：第 `index` 个延后一点，形成从上到下依次展开的节奏。
    func tidyEntrance(index: Int = 0) -> some View {
        modifier(TidyEntranceModifier(index: index))
    }

    /// 数字变化时逐位滚动，而不是整块闪变。
    func tidyNumeric<V: Equatable>(_ value: V) -> some View {
        contentTransition(.numericText()).tidyAnimation(TidyMotion.gentle, value: value)
    }
}

private struct TidyAnimationModifier<V: Equatable>: ViewModifier {
    let base: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(TidyMotion.animation(base, reduceMotion: reduceMotion), value: value)
    }
}

private struct TidyEntranceModifier: ViewModifier {
    let index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = TidyMotion.skipsEntrance

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 8)
            .onAppear {
                guard !shown else { return }
                let delay = Double(min(index, 10)) * 0.04
                withAnimation(TidyMotion.animation(reduceMotion: reduceMotion).delay(delay)) {
                    shown = true
                }
            }
    }
}

// MARK: - 清理记录

/// 清理记录里的一行：动了哪个东西、多大、什么时候、去了哪里。
/// 直接删除的（没有废纸篓位置）单独标出来，免得以为还能找回来。
struct CleanupLogRow: View {
    let entry: DevCleanupLogEntry

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: entry.displayPath)
                .font(.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(entry.isTrim
                 ? String(localized: "精简", comment: "Cleanup log row: only the stale parts of this Rust build folder were deleted permanently; the folder itself is kept")
                 : entry.isPermanent
                 ? String(localized: "直接删除", comment: "Cleanup log row: this item was deleted permanently and cannot be recovered")
                 : String(localized: "废纸篓", comment: "Cleanup log row: this item is in the Trash and can be put back"))
                .font(.caption)
                .foregroundStyle(entry.isPermanent ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            Text(FileInspection.formatBytes(entry.size))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(entry.at.formatted(date: .abbreviated, time: .shortened))
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }
}

/// 清理记录的完整查看面板：列出该页面保存的全部记录（最多 500 条），支持按路径搜索。
struct DevCleanupLogSheet: View {
    let title: String
    let subtitle: String
    let entries: [DevCleanupLogEntry]
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    static func filter(_ entries: [DevCleanupLogEntry], matching query: String) -> [DevCleanupLogEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        return entries.filter {
            $0.displayPath.localizedCaseInsensitiveContains(trimmed)
                || $0.homeRelativePath.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        let matches = Self.filter(entries, matching: searchText)
        VStack(spacing: 0) {
            HStack {
                Label(title, systemImage: "clock.arrow.circlepath")
                    .font(.headline)
                Spacer()
                Text("\(matches.count) 条")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()

            if entries.isEmpty {
                ContentUnavailableView("还没有清理记录", systemImage: "clock")
                    .frame(maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    TextField("搜索清理记录", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                }
                .padding(12)

                if matches.isEmpty {
                    ContentUnavailableView {
                        Label("没有匹配的记录", systemImage: "magnifyingglass")
                    } actions: {
                        Button("显示全部") { searchText = "" }
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { entry in
                                CleanupLogRow(entry: entry)
                                    .padding(.vertical, 6)
                                if entry.id != matches.last?.id { Divider() }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 400)
        .tidyAppearance()
    }
}

// MARK: 列表里的说明

/// macOS 的列表分组标题只显示一行，长说明会被截成「…」。说明放进分组里当第一行，才能完整换行。
extension View {
    /// 分组开头的说明文字（小字、次要颜色、可以换行）。
    func listNote() -> some View {
        self.font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowSeparator(.hidden)
    }

    /// 分组开头的小标题（可以换行）。
    func listNoteTitle() -> some View {
        self.font(.callout.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowSeparator(.hidden)
            .padding(.top, 6)
    }
}
