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

    var body: some View {
        Button(action: action) {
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
