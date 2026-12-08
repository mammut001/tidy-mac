import AppKit
import SwiftUI

/// 清理里的「项目构建产物」：git 项目里的 target、node_modules、.next、.build、.venv。直接删除，下次构建会重新生成。
struct ProjectArtifactsView: View {
    @Environment(CleanupOverviewModel.self) private var overview
    @State private var chosen: Set<String>?
    @State private var confirming = false

    private var model: ProjectArtifactsModel? { overview.artifacts }
    private var items: [ProjectArtifact] { model?.items ?? [] }
    private var selectable: Set<String> { Set(items.filter { !$0.isRecent }.map(\.id)) }
    /// 默认零选中：规则只给建议，删什么由你勾。点「全选建议项」才按规则勾上。
    private var selection: Set<String> {
        get { (chosen ?? []).intersection(selectable) }
        nonmutating set { chosen = newValue }
    }
    private var selectedSize: Int64 { items.filter { selection.contains($0.id) }.reduce(0) { $0 + $1.size } }
    private var busy: Bool { (model?.isScanning ?? false) || (model?.isCleaning ?? false) }

    var body: some View {
        VStack(spacing: 0) {
            if !overview.dev.hasHomeAccess {
                HomeAccessPrompt()
            } else if items.isEmpty {
                if busy || model?.scannedAt == .distantPast {
                    ScanningPlaceholder(text: String(localized: "正在项目里找构建产物…"))
                } else {
                    ContentUnavailableView(String(localized: "没有找到构建产物"), systemImage: "checkmark.seal",
                                           description: Text("会在个人文件夹的 git 项目和工作树里找 target、node_modules、.next、.build、.venv。"))
                        .frame(maxHeight: .infinity)
                }
            } else {
                List {
                    if let result = model?.lastResult {
                        Label(result.permanently
                              ? String(localized: "已删除 \(result.removed) 项，腾出了 \(FileInspection.formatBytes(result.freed))。")
                              : String(localized: "已把 \(result.removed) 项（\(FileInspection.formatBytes(result.freed))）移到废纸篓，清空废纸篓后腾出空间。"),
                              systemImage: "checkmark.circle")
                            .font(.callout).foregroundStyle(.tint)
                    }
                    Section {
                        ForEach(items) { row($0) }
                    } header: {
                        Text("都是依赖和编译输出，删掉不会丢代码，下次构建或安装依赖时会重新生成。两周没构建过的是建议项；三天内构建过的可能正在用，不能选。指向别处的链接不会列出。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let log = model?.log, !log.isEmpty {
                        Section {
                            ForEach(log.prefix(5)) { entry in
                                CleanupLogRow(entry: entry)
                            }
                        } header: {
                            Text("最近清理的构建产物（移到废纸篓的可以在废纸篓里「放回原处」；直接删除的不能恢复）")
                                .font(.callout.weight(.semibold))
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
            Divider()
            HStack(spacing: 10) {
                Text(selection.isEmpty
                     ? String(localized: "未选择")
                     : String(localized: "已选择 \(selection.count) 项 · \(FileInspection.formatBytes(selectedSize))"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(String(localized: "全选建议项")) { selection = model?.preselectedIDs ?? [] }
                    .disabled(busy || (model?.preselectedIDs ?? []).isEmpty)
                Button(String(localized: "重新检查")) { Task { await model?.scan() } }
                    .disabled(busy || !overview.dev.hasHomeAccess)
                Button(String(localized: "清理…")) { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(selection.isEmpty || busy)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .task {
            if overview.dev.hasHomeAccess, let model, model.scannedAt == .distantPast { await model.scan() }
        }
        .onChange(of: model?.scannedAt) { _, _ in chosen = nil }
        .confirmationDialog(String(localized: "清理 \(selection.count) 项构建产物（\(FileInspection.formatBytes(selectedSize))）？"),
                            isPresented: $confirming, titleVisibility: .visible) {
            Button(String(localized: "移到废纸篓")) {
                let ids = selection
                Task { await model?.remove(ids: ids) }
            }
            Button(String(localized: "直接删除，马上腾出空间"), role: .destructive) {
                let ids = selection
                Task { await model?.remove(ids: ids, permanently: true) }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text("都是依赖和编译输出，下次构建或安装依赖时会重新生成，动之前会再核对一遍：还是真的文件夹、旁边还有项目文件、三天内没有构建过。直接删除会马上腾出空间，不能恢复；移到废纸篓的话，清空废纸篓之前可以「放回原处」。")
        }
    }

    private func row(_ item: ProjectArtifact) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle(isOn: Binding(
                get: { selection.contains(item.id) },
                set: { on in
                    var next = selection
                    if on { next.insert(item.id) } else { next.remove(item.id) }
                    selection = next
                }
            )) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(item.isRecent)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: item.projectName).font(.callout.weight(.medium))
                    Text(verbatim: item.relativePath)
                        .font(.caption.monospaced())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
                Text(Self.detail(item))
                    .font(.caption)
                    .foregroundStyle(item.isRecent ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(FileInspection.formatBytes(item.size))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            } label: { Image(systemName: "magnifyingglass") }
            .buttonStyle(.borderless)
            .help(String(localized: "在 Finder 中显示"))
        }
        .padding(.vertical, 3)
        .opacity(item.isRecent ? 0.6 : 1)
    }

    static func kindName(_ kind: ProjectArtifact.Kind) -> String {
        switch kind {
        case .rustTarget: String(localized: "Rust 编译输出")
        case .nodeModules: String(localized: "Node 依赖")
        case .nextBuild: String(localized: "Next.js 构建")
        case .swiftBuild: String(localized: "SwiftPM 构建")
        case .pythonVenv: String(localized: "Python 虚拟环境")
        }
    }

    static func detail(_ item: ProjectArtifact) -> String {
        let kind = kindName(item.kind)
        if item.isRecent { return String(localized: "\(kind) · 三天内构建过，可能正在用") }
        let when = item.lastBuilt.formatted(.relative(presentation: .named))
        return String(localized: "\(kind) · 上次构建 \(when) · \(ProjectArtifact.tildePath(item.project))")
    }
}
