import SwiftUI
import AppKit

/// 菜单栏面板。宽度约 360 pt，只呈现概况与入口。
struct MenuBarPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if model.grant == nil {
                needsAuthorization
            } else if model.isScanning {
                scanningState
            } else {
                overviewSection
            }

            Divider()
            footer
        }
        .frame(width: 360)
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 8) {
            Text("Tidy Mac")
                .font(.headline)
            Spacer()
            Button {
                model.updateSettings { $0.isPaused.toggle() }
            } label: {
                Text(model.settings.isPaused ? "继续" : "暂停")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help(model.settings.isPaused ? "恢复扫描与提醒" : "暂停新的扫描与提醒")

            Button {
                openWindow(id: WindowID.settings)
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("设置")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: 未授权

    private var needsAuthorization: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("帮你处理下载后留下的文件，执行前先让你确认。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("先选择一个下载目录。Tidy Mac 只在这个目录内工作。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                chooseDirectory()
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

    // MARK: 概览

    private var overviewSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let grant = model.grant {
                HStack(spacing: 4) {
                    Image(systemName: grant.status == .active ? "folder" : "exclamationmark.triangle")
                        .foregroundStyle(grant.status == .active ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                    Text(URL(fileURLWithPath: grant.displayPath).lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if model.settings.isPaused {
                        Text("已暂停")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                }
            }

            if model.grant?.status != .active {
                permissionWarning
            }

            let overview = model.overview

            if overview.reviewable == 0 {
                Text("暂时没有需要处理的项目")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("有 \(overview.reviewable) 个下载项可以检查")
                    .font(.callout)
                    .fontWeight(.medium)

                VStack(alignment: .leading, spacing: 6) {
                    if overview.temporaryItems > 0 {
                        countRow("安装包与压缩包", overview.temporaryItems)
                    }
                    if overview.archivableItems > 0 {
                        countRow("建议归档的资料", overview.archivableItems)
                    }
                    if overview.needsDecision > 0 {
                        countRow("需要你判断", overview.needsDecision)
                    }
                }
                .font(.callout)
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
        .padding(14)
    }

    private func countRow(_ title: String, _ count: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text("\(count) 项")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var permissionWarning: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("无法访问该目录。")
                .font(.caption)
                .foregroundStyle(.orange)
            Button("重新授权") {
                chooseDirectory()
            }
            .controlSize(.small)
        }
    }

    // MARK: 底部

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(model.overview.lastActivityText.map { "最近整理：\($0)" } ?? "还没有整理记录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack {
                Button("查看记录") {
                    openWindow(id: WindowID.history)
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Spacer()

                Button {
                    if let grant = model.grant {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: grant.displayPath)])
                    }
                } label: {
                    Text("打开下载目录")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(model.grant == nil)
            }

            if model.grant != nil, !model.isScanning {
                Button {
                    model.startScan()
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderless)
                .disabled(model.settings.isPaused)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: 动作

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.message = "选择要整理的下载目录"
        panel.prompt = "授权"

        // 优先指向用户的下载目录，但不预设为已授权。
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.directoryURL = downloads

        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            await model.authorize(url: url)
            model.startScan()
        }
    }

    private func openReviewWindow() {
        openWindow(id: WindowID.review)
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum WindowID {
    static let review = "review"
    static let history = "history"
    static let settings = "settings"
}
