import SwiftUI
import AppKit

/// 原生系统底色与自适应强调色；不强制浅色或深色外观。
enum TidyPalette {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.36, green: 0.82, blue: 0.76, alpha: 1)
        }
        return NSColor(srgbRed: 0.06, green: 0.43, blue: 0.40, alpha: 1)
    })
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let separator = Color(nsColor: .separatorColor).opacity(0.5)
}

extension View {
    func tidyAppearance() -> some View {
        tint(TidyPalette.accent)
            .accentColor(TidyPalette.accent)
            .background(TidyPalette.canvas)
    }

    func tidyCard(padding: CGFloat = 14) -> some View {
        self.padding(padding)
            .background(TidyPalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(TidyPalette.separator, lineWidth: 0.5)
            }
    }
}

struct TidyIconTile: View {
    let systemImage: String
    var color: Color = TidyPalette.accent
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct TidyBadge: View {
    let text: String
    var color: Color = TidyPalette.accent
    var maxWidth: CGFloat? = nil

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.middle)
            .fixedSize(horizontal: maxWidth == nil, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .frame(maxWidth: maxWidth)
            .background(color.opacity(0.10), in: Capsule())
            .help(text)
    }
}

struct TidyPageHeader: View {
    let title: String
    let subtitle: String
    let systemImage: String
    var badge: String? = nil
    var horizontalPadding: CGFloat = 22
    var verticalPadding: CGFloat = 18

    var body: some View {
        HStack(spacing: 12) {
            TidyIconTile(systemImage: systemImage, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 21, weight: .semibold, design: .rounded))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let badge { TidyBadge(text: badge, maxWidth: 160) }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TidySidebarRow: View {
    let title: String
    let systemImage: String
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
                    .font(.system(size: 15))
                    .foregroundStyle(TidyPalette.accent)
                    .frame(width: 18)
                Text(title)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? TidyPalette.accent : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let count {
                    Text("\(count)")
                        .font(.caption.monospacedDigit())
                        .tidyNumeric(count)
                        .foregroundStyle(isSelected ? TidyPalette.accent : .secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? TidyPalette.accent.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
