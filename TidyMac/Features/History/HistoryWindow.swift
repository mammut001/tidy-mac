import SwiftUI
import AppKit

/// 历史记录：按原文件名、实际去向与时间查询，并提供恢复入口。
struct HistoryWindow: View {
    @Environment(AppModel.self) private var model
    @State private var searchText = ""
    @State private var showingClearConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            if let banner = model.banner {
                BannerView(banner: banner) { model.banner = nil }
            }

            if model.records.isEmpty {
                ContentUnavailableView(
                    "还没有整理记录",
                    systemImage: "clock",
                    description: Text("归档或清理文件后，可以在这里按原名查找去向。")
                )
            } else {
                // 候选按记录 ID 建一次索引。以前每一行都对全部候选做线性查找，历史记录上千条时是 O(n²)。
                let lookup = candidateLookup
                List {
                    ForEach(filteredRecords) { record in
                        HistoryRow(
                            record: record,
                            candidate: lookup[record.id],
                            onRestore: { candidate in
                                Task { await model.restore(candidate) }
                            },
                            onReveal: { reveal(record) }
                        )
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("整理记录")
        .searchable(text: $searchText, prompt: "按原文件名或去向搜索")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("清除操作记录…", role: .destructive) {
                        showingClearConfirmation = true
                    }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog(
            "清除全部操作记录？",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除记录", role: .destructive) {
                Task { await model.clearOperationHistory() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会同时移除找回入口。你的文件不会被删除。")
        }
        .frame(minWidth: 640, minHeight: 420)
    }

    private var filteredRecords: [OperationRecord] {
        guard !searchText.isEmpty else { return model.records }
        return model.records.filter {
            $0.originalDisplayName.localizedCaseInsensitiveContains(searchText)
                || ($0.resultingRelativePath?.localizedCaseInsensitiveContains(searchText) ?? false)
                || ($0.resultingTrashPath?.localizedCaseInsensitiveContains(searchText) ?? false)
        }
    }

    private var candidateLookup: [UUID: RestoreCandidate] {
        Dictionary(model.restoreCandidates.map { ($0.record.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func reveal(_ record: OperationRecord) {
        guard let root = model.accessibleRootURL else { return }
        let relative = record.currentRelativePath ?? record.originalRelativePath
        let url = root.appendingPathComponent(relative)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([root])
        }
    }
}

private struct HistoryRow: View {
    let record: OperationRecord
    let candidate: RestoreCandidate?
    let onRestore: (RestoreCandidate) -> Void
    let onReveal: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                Text(record.originalDisplayName)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(destinationText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)

                HStack(spacing: 8) {
                    Text(AppModel.relativeDateText(record.recordedAt))
                    // 区分「你点了确认」与「按你的长期设置自动执行」。
                    if record.origin == .autoSort {
                        Text("自动整理")
                    }
                    if let issue = record.issue {
                        Text(issue.localizedDescription)
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 4) {
                Button("显示") { onReveal() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .accessibilityLabel("在 Finder 中显示 \(record.originalDisplayName)")

                if let candidate, candidate.availability.isAvailable {
                    Button("恢复") { onRestore(candidate) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .accessibilityLabel("恢复 \(record.originalDisplayName)")
                        .accessibilityHint("移回原位置；有同名文件时不会覆盖")
                } else if let candidate, case let .unavailable(reason) = candidate.availability {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 160)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var icon: String {
        switch record.action {
        case .archive: "archivebox"
        case .trash: "trash"
        case .restore, .restoreFromTrash: "arrow.uturn.backward"
        }
    }

    private var destinationText: String {
        switch record.action {
        case .archive:
            "→ \(record.resultingRelativePath ?? "未知位置")"
        case .trash:
            record.resultingTrashPath.map { "→ 废纸篓：\($0)" } ?? "→ 废纸篓（位置未记录）"
        case .restore, .restoreFromTrash:
            "→ 已恢复到 \(record.resultingRelativePath ?? record.originalRelativePath)"
        }
    }
}
