import SwiftUI
import AppKit

/// 菜单栏面板。
///
/// 设计取向：这是"常驻在菜单栏里的小尾巴"，不是工作台。
/// 用户点开只需要三件事：现在有没有在自动整理、刚整理了什么、去哪改设置。
/// 因此面板固定 360 pt 宽、总高不超过约 520 pt，明细一律放进独立窗口。
struct MenuBarPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    /// 面板最多展示的最近整理条数。超出部分去「整理记录」看。
    private static let recentLimit = MenuBarActivity.limit

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if model.grant == nil {
                needsAuthorization
            } else if model.isScanning {
                scanningState
            } else {
                statusRows
            }

            Divider()
            autoSortSection

            Divider()
            recentActivitySection

            Divider()
            footer
        }
        .frame(width: 360)
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.full")
                .foregroundStyle(.secondary)
            Text("Tidy Mac")
                .font(.headline)
            if model.settings.isPaused {
                Text("已暂停")
                    .font(.caption2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            Spacer()

            // 暂停同时停止扫描、目录监视与提醒，必须走模型的 async 入口，
            // 不能只改设置字段（那样 FSEvents 仍在跑）。
            Button {
                Task { await model.setPaused(!model.settings.isPaused) }
            } label: {
                Text(model.settings.isPaused ? "继续" : "暂停")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help(model.settings.isPaused ? "恢复扫描、监视与提醒" : "停止扫描、监视与提醒")

            Button {
                openSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("设置")
            .accessibilityLabel("打开设置")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: 未授权

    private var needsAuthorization: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("先选一个目录，之后下载的东西会自动归位。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("只检查顶层文件；移动前会先判断类型，认不出的留在原地。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                DirectoryPicker.present(for: model)
            } label: {
                Label("选择下载目录", systemImage: "folder.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
        }
        .padding(14)
    }

    // MARK: 扫描中

    private var scanningState: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ProgressView()
                    .controlSize(.small)
                Text(model.scanProgress > 0 ? "已发现 \(model.scanProgress) 个文件" : "正在读取目录…")
                    .font(.callout)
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

            if model.grant?.status != .active {
                permissionWarning
            }

            let overview = model.overview
            if overview.reviewable > 0 {
                Text("有 \(overview.reviewable) 个下载项可以检查")
                    .font(.callout)
                    .fontWeight(.medium)
            } else {
                Text("暂时没有需要处理的项目")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Button {
                openReviewWindow()
            } label: {
                Text("查看整理建议")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .disabled(model.grant == nil)

            if overview.hasAttentionItems {
                Label("有需要核对的记录", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var permissionWarning: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("无法访问该目录。")
                .font(.caption)
                .foregroundStyle(.orange)
            Button("重新授权") {
                DirectoryPicker.present(for: model)
            }
            .controlSize(.small)
        }
    }

    // MARK: 自动整理开关

    private var autoSortSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { model.settings.autoSortEnabled },
                // 走 async 入口：开启后立即补做一次整理，不需要等下一次扫描。
                set: { value in Task { await model.setAutoSortEnabled(value) } }
            )) {
                HStack(spacing: 4) {
                    Text("自动整理")
                        .font(.callout)
                        .fontWeight(.medium)
                    Text(model.settings.autoSortEnabled ? "已开启" : "已关闭")
                        .font(.caption)
                        .foregroundStyle(model.settings.autoSortEnabled ? .secondary : .tertiary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Text(
                model.settings.isPaused
                    ? "暂停期间不整理；继续后会自动补做。"
                    : "新下载的文件过 \(model.settings.autoSortDelayHours) 小时后按类型归位，只移动不删除。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if let summary = model.lastAutoSortSummary {
                Text("上次整理：\(summary.movedCount) 个文件\(summaryDetail(summary))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func summaryDetail(_ summary: AppModel.AutoSortSummary) -> String {
        let detail = summary.byKind
            .sorted { $0.value > $1.value }
            .map { "\($0.key) \($0.value)" }
            .joined(separator: "、")
        return detail.isEmpty ? "" : "（\(detail)）"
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
                if !recentRows.isEmpty {
                    Button("全部记录") { openHistoryWindow() }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                }
            }

            if recentRows.isEmpty {
                Text("还没有自动整理记录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
            } else {
                VStack(spacing: 4) {
                    ForEach(recentRows) { row in
                        recentRow(row)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// 只取成功归档的记录：失败与跳过的条目留在「整理记录」里说明原因，
    /// 放在这里会让"最近整理"看起来像做了一堆没成的事。
    private var recentRows: [MenuBarActivityRow] {
        MenuBarActivity.recent(from: model.records, limit: Self.recentLimit)
    }

    private func recentRow(_ row: MenuBarActivityRow) -> some View {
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

            Text(row.destinationName)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize()

            Text(MenuBarActivity.compactTimeText(row.at))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                .fixedSize()
        }
        .help(row.relativePath)
    }

    // MARK: 底部

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("查看记录") { openHistoryWindow() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(model.records.isEmpty)

                Spacer()

                Button {
                    if let grant = model.grant {
                        NSWorkspace.shared.activateFileViewerSelecting([
                            URL(fileURLWithPath: grant.displayPath)
                        ])
                    }
                } label: {
                    Text("打开下载目录")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(model.grant == nil)
            }

            HStack {
                Button {
                    model.startScan()
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(model.grant == nil || model.isScanning || model.settings.isPaused)

                Spacer()

                Button("使用说明") {
                    openWindow(id: WindowID.help)
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: 动作

    private func openReviewWindow() {
        openWindow(id: WindowID.review)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openHistoryWindow() {
        openWindow(id: WindowID.history)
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
}
