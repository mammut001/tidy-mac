import SwiftUI
import AppKit

/// 历史记录筛选。
enum HistoryFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case autoSort
    case manual
    case trash
    case restorable

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: String(localized: "全部", comment: "history filter")
        case .autoSort: String(localized: "自动整理", comment: "history filter")
        case .manual: String(localized: "手动操作", comment: "history filter")
        case .trash: String(localized: "废纸篓", comment: "history filter")
        case .restorable: String(localized: "可恢复", comment: "history filter")
        }
    }

    static func matches(
        record: OperationRecord,
        filter: HistoryFilter,
        restorableIDs: Set<UUID>
    ) -> Bool {
        if filter == .restorable { return restorableIDs.contains(record.id) }
        return filter.includes(action: record.action, origin: record.origin)
    }

    func includes(action: OperationAction, origin: PlanOrigin) -> Bool {
        switch self {
        case .all: true
        case .autoSort: origin == .autoSort
        case .manual: origin == .manual
        case .trash: action == .trash
        case .restorable: false
        }
    }
}

/// 历史记录「在 Finder 中显示」的目标解析。
enum HistoryReveal {
    static func resolveArchiveURL(for record: OperationRecord, under root: URL) -> (url: URL, exactMatch: Bool) {
        let relative = record.currentRelativePath ?? record.originalRelativePath
        guard let target = try? PathSafety.resolve(relative: relative, under: root),
              (try? PathSafety.ensureNoSymbolicLinkInParents(of: target, under: root)) != nil
        else { return (root, false) }

        if matchesRecordedItem(at: target, record: record) {
            return (target, true)
        }
        let parent = target.deletingLastPathComponent()
        if (try? FileInspection.fileType(at: parent)) == .directory {
            return (parent, false)
        }
        return (root, false)
    }

    static func matchesRecordedItem(at url: URL, record: OperationRecord) -> Bool {
        FileIdentityCheck.issue(
            at: url,
            expected: record.versionAfter ?? record.versionBefore,
            allowDirectory: record.isDirectory
        ) == nil
    }
}

/// 历史记录：按原文件名、实际去向与时间查询，并提供恢复入口。
struct HistoryWindow: View {
    @Environment(AppModel.self) private var model
    @State private var searchText = ""
    @State private var filter: HistoryFilter = .all
    @State private var showingClearConfirmation = false
    @State private var pendingRestoreBatch: AppModel.RestoreBatchSummary?

    var body: some View {
        VStack(spacing: 0) {
            TidyPageHeader(
                title: String(localized: "每一次整理，都有迹可循"),
                subtitle: String(localized: "仅包含下载目录的归档与清理；满足恢复条件时，可移回原位。其他清理页面的记录在各自页面查看。"),
                systemImage: "clock.arrow.circlepath",
                tint: TidyPalette.lavender,
                badge: String(localized: "\(model.records.count) 条记录")
            )
            Divider()
            OperationBanner()

            if let batch = model.latestRestoreBatch, batch.totalCount >= 2 {
                latestBatchBar(batch)
                Divider()
            }

            if model.records.isEmpty && model.pendingOperationEntries.isEmpty {
                ContentUnavailableView(
                    "还没有整理记录",
                    systemImage: "clock",
                    description: Text(
                        model.grant == nil && model.hasRetiredGrants
                            ? String(localized: "已移除目录授权，整理记录和恢复入口已先隐藏（没有丢失）。重新选择同一个目录后会再次显示。")
                            : model.hasRecordsInOtherGrants
                                ? String(localized: "这个文件夹还没有整理记录。别的文件夹的整理记录仍然保存着：重新授权那个文件夹后就能在这里看到。")
                                : String(localized: "归档或清理下载目录文件后，可以在这里按原名查找去向。开发者缓存、构建产物、模拟器、临时文件和 AI 会话的清理记录在各自页面查看。")
                    )
                )
            } else {
                filterBar
                Divider()

                let lookup = candidateLookup
                let records = filteredRecords
                let pending = filteredPendingEntries
                if records.isEmpty && pending.isEmpty {
                    ContentUnavailableView {
                        Label("没有匹配的记录", systemImage: "magnifyingglass")
                    } description: {
                        Text("试试切换筛选条件或清除搜索关键词。")
                    } actions: {
                        Button("显示全部") {
                            filter = .all
                            searchText = ""
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // macOS List 会把同一行的「显示」和「恢复」合并成行标签。
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if !pending.isEmpty {
                                HStack {
                                    Label(String(localized: "待核对"), systemImage: "exclamationmark.triangle")
                                        .accessibilityAddTraits(.isHeader)
                                    Spacer()
                                    if model.isReconcilingHistory {
                                        ProgressView().controlSize(.small)
                                    } else if model.pendingOperationEntries.contains(where: { $0.grantID == model.grant?.id }) {
                                        Button("重新核对当前目录") {
                                            Task { await model.retryCurrentDirectoryReconciliation() }
                                        }
                                        .buttonStyle(.borderless)
                                        .disabled(!model.canReconcileCurrentDirectory)
                                    }
                                }
                                .font(.callout.weight(.semibold))
                                .padding(.vertical, 8)

                                ForEach(pending) { entry in
                                    PendingOperationRow(entry: entry)
                                    if entry.id != pending.last?.id || !records.isEmpty {
                                        Divider().padding(.leading, 46)
                                    }
                                }
                            }

                            ForEach(records) { record in
                                HistoryRow(
                                    record: record,
                                    candidate: lookup[record.id],
                                    onRestore: { candidate in
                                        Task { await model.restore(candidate) }
                                    },
                                    onReveal: { reveal(record) }
                                )
                                if record.id != records.last?.id {
                                    Divider().padding(.leading, 46)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                }
            }
        }
        .tidyAppearance()
        .navigationTitle("整理记录")
        .searchable(text: $searchText, prompt: "按原文件名或去向搜索")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("清除操作记录…", role: .destructive) {
                        showingClearConfirmation = true
                    }
                    .disabled(!Self.canClearHistory(
                        hasAnyOperationHistory: model.hasAnyOperationHistory,
                        isReconcilingHistory: model.isReconcilingHistory,
                        isExecuting: model.isExecuting
                    ))
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                        .foregroundStyle(TidyPalette.accent)
                }
                .tint(TidyPalette.accent)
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
            Text(Self.clearHistoryMessage(
                includesHiddenGrants: model.hasRetiredGrants
                    || model.hasRecordsInOtherGrants
                    || model.hasRecordsOutsideCurrentGrant
            ))
        }
        .confirmationDialog(
            "恢复这一批文件？",
            isPresented: Binding(
                get: { pendingRestoreBatch != nil },
                set: { if !$0 { pendingRestoreBatch = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRestoreBatch
        ) { batch in
            Button("恢复这一批") {
                pendingRestoreBatch = nil
                Task { await model.restoreBatch(batch.available) }
            }
            Button("取消", role: .cancel) {
                pendingRestoreBatch = nil
            }
        } message: { batch in
            Text(batchConfirmationMessage(batch))
        }
        .frame(minWidth: 720, minHeight: 480)
    }

    static func canClearHistory(
        hasAnyOperationHistory: Bool,
        isReconcilingHistory: Bool,
        isExecuting: Bool
    ) -> Bool {
        hasAnyOperationHistory && !isReconcilingHistory && !isExecuting
    }

    static func clearHistoryMessage(includesHiddenGrants: Bool) -> String {
        if includesHiddenGrants {
            return String(localized: "这会同时移除找回入口，并且会永久删除其他文件夹以及已移除授权文件夹的整理记录和恢复入口，重新选择这些文件夹后也不会再出现。你的文件不会被删除。")
        }
        return String(localized: "这会同时移除找回入口。你的文件不会被删除。")
    }

    private func latestBatchBar(_ batch: AppModel.RestoreBatchSummary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.uturn.backward.circle")
                .foregroundStyle(TidyPalette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("最近一批可放回 \(batch.available.count) 个文件")
                    .font(.callout.weight(.medium))
                if !batch.unavailable.isEmpty {
                    Text("另有 \(batch.unavailable.count) 个已不能恢复，点击后可查看原因")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("恢复这一批") {
                pendingRestoreBatch = batch
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(model.isExecuting || model.isReconcilingHistory)
            .accessibilityIdentifier("history.restoreLatestBatch")
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
    }

    private func batchConfirmationMessage(_ batch: AppModel.RestoreBatchSummary) -> String {
        if batch.unavailable.isEmpty {
            return String(localized: "会把 \(batch.available.count) 个文件放回原位置。原位置已经有同名文件时不会覆盖。")
        }
        let maxListed = 5
        let lines = batch.unavailable.prefix(maxListed).map { candidate -> String in
            let reason: String
            if case let .unavailable(text) = candidate.availability {
                reason = text
            } else {
                reason = String(localized: "无法恢复")
            }
            return String(localized: "\(candidate.displayName)（\(reason)）")
        }
        var details = lines.joined(separator: "\n")
        if batch.unavailable.count > maxListed {
            details += "\n" + String(localized: "……等 \(batch.unavailable.count) 个")
        }
        return String(localized: "会把 \(batch.available.count) 个文件放回原位置（原位置已经有同名文件时不会覆盖）。以下 \(batch.unavailable.count) 个已不能恢复：\n\(details)")
    }

    private var filterPicker: some View {
        Picker("筛选", selection: $filter) {
            ForEach(HistoryFilter.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .labelsHidden()
    }

    private var filterCount: some View {
        Text("\(filteredRecords.count + filteredPendingEntries.count) 条")
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }

    private var filterBar: some View {
        // 译文长短差别很大（法语的分段比中文宽一倍）：放得下就用分段控件加计数，
        // 放不下先省掉计数（标题徽章里已有），再不行改成下拉菜单，窗口永远不被撑宽。
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                filterPicker.pickerStyle(.segmented)
                Spacer()
                filterCount
            }
            HStack(spacing: 8) {
                filterPicker.pickerStyle(.segmented)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                filterPicker.pickerStyle(.menu).fixedSize()
                Spacer()
                filterCount
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
    }

    private var restorableIDs: Set<UUID> {
        Set(model.restoreCandidates.lazy.filter { $0.availability.isAvailable }.map(\.record.id))
    }

    private var filteredRecords: [OperationRecord] {
        let restorable = restorableIDs
        return model.records.filter { record in
            guard HistoryFilter.matches(record: record, filter: filter, restorableIDs: restorable) else {
                return false
            }
            guard !searchText.isEmpty else { return true }
            return record.originalDisplayName.localizedCaseInsensitiveContains(searchText)
                || (record.resultingRelativePath?.localizedCaseInsensitiveContains(searchText) ?? false)
                || (record.resultingTrashPath?.localizedCaseInsensitiveContains(searchText) ?? false)
        }
    }

    private var filteredPendingEntries: [PendingOperationEntry] {
        model.pendingOperationEntries.filter { entry in
            guard filter.includes(action: entry.action, origin: entry.origin) else { return false }
            guard !searchText.isEmpty else { return true }
            return entry.sourcePath.localizedCaseInsensitiveContains(searchText)
                || (entry.targetPath?.localizedCaseInsensitiveContains(searchText) ?? false)
                || (entry.directoryPath?.localizedCaseInsensitiveContains(searchText) ?? false)
        }
    }

    private var candidateLookup: [UUID: RestoreCandidate] {
        Dictionary(model.restoreCandidates.map { ($0.record.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func reveal(_ record: OperationRecord) {
        if record.action == .trash {
            revealTrashRecord(record)
            return
        }
        guard let root = model.accessibleRootURL else { return }
        let resolved = HistoryReveal.resolveArchiveURL(for: record, under: root)
        if resolved.exactMatch {
            NSWorkspace.shared.activateFileViewerSelecting([resolved.url])
        } else {
            NSWorkspace.shared.open(resolved.url)
            model.banner = AppModel.Banner(
                level: .info,
                text: String(localized: "「\(record.originalDisplayName)」已不在原记录位置，已为你打开所在目录。")
            )
        }
    }

    private func revealTrashRecord(_ record: OperationRecord) {
        guard let bookmark = record.trashBookmark else {
            model.banner = AppModel.Banner(level: .info, text: String(localized: "没有记录到废纸篓位置，请在 Finder 废纸篓中查找。"))
            return
        }
        var isStale = false
        guard let trashURL = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            model.banner = AppModel.Banner(level: .info, text: String(localized: "废纸篓中已找不到这个文件（可能已清空）。"))
            return
        }
        let started = trashURL.startAccessingSecurityScopedResource()
        defer { if started { trashURL.stopAccessingSecurityScopedResource() } }

        guard FileManager.default.fileExists(atPath: trashURL.path),
              FileIdentityCheck.isInsideTrash(trashURL)
        else {
            model.banner = AppModel.Banner(level: .info, text: String(localized: "废纸篓中已找不到这个文件（可能已清空或被移走）。"))
            return
        }
        guard HistoryReveal.matchesRecordedItem(at: trashURL, record: record) else {
            model.banner = AppModel.Banner(level: .info, text: String(localized: "废纸篓里这个位置已是另一个同名文件，原文件可能已被清空"))
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([trashURL])
    }
}

private struct PendingOperationRow: View {
    let entry: PendingOperationEntry

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            TidyIconTile(systemImage: "exclamationmark.triangle", color: TidyPalette.warning)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: (entry.sourcePath as NSString).lastPathComponent)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if entry.sourcePath.contains("/") {
                    Text(verbatim: entry.sourcePath)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let path = entry.directoryPath {
                    Text(verbatim: path)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let target = entry.targetPath {
                    Text(verbatim: "→ " + target)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let issue = entry.issue, issue != .unknown {
                    Text(issue.localizedDescription)
                        .foregroundStyle(TidyPalette.warning)
                }
            }
            Spacer(minLength: 8)
            Text(entry.action.localizedName)
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }
}

private struct HistoryRow: View {
    let record: OperationRecord
    let candidate: RestoreCandidate?
    let onRestore: (RestoreCandidate) -> Void
    let onReveal: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            TidyIconTile(systemImage: icon, color: record.action == .trash ? .orange : TidyPalette.accent, size: 34)

            VStack(alignment: .leading, spacing: 5) {
                Text(record.originalDisplayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(destinationText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)

                HStack(spacing: 8) {
                    Text(AppModel.relativeDateText(record.recordedAt))
                    if record.isDirectory {
                        Text("文件夹")
                    }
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
                    .accessibilityIdentifier("history.reveal.\(record.id)")

                if let candidate, candidate.availability.isAvailable {
                    Button("恢复") { onRestore(candidate) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .font(.caption)
                        .accessibilityLabel("恢复 \(record.originalDisplayName)")
                        .accessibilityHint("移回原位置；有同名文件时不会覆盖")
                        .accessibilityIdentifier("history.restore.\(record.id)")
                } else if let candidate, case let .unavailable(reason) = candidate.availability {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 160)
                }
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }

    private var icon: String {
        switch record.action {
        case .archive:
            if record.isDirectory { return "folder" }
            if let categoryID = record.categoryID,
               let kind = FileKind.from(categoryID: categoryID) {
                return kind.systemImage
            }
            return "archivebox"
        case .trash:
            return "trash"
        case .restore, .restoreFromTrash:
            return "arrow.uturn.backward"
        }
    }

    private var destinationText: String {
        switch record.action {
        case .archive:
            "→ \(record.resultingRelativePath ?? String(localized: "未知位置"))"
        case .trash:
            record.resultingTrashPath.map { String(localized: "→ 废纸篓：\($0)") } ?? String(localized: "→ 废纸篓（位置未记录）")
        case .restore, .restoreFromTrash:
            String(localized: "→ 已恢复到 \(record.resultingRelativePath ?? record.originalRelativePath)")
        }
    }
}
