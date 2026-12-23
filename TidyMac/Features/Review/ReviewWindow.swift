import SwiftUI
import QuickLookUI
import AppKit
import UniformTypeIdentifiers

/// 整理窗口的排序方式。
enum ReviewSortOrder: String, CaseIterable, Identifiable, Sendable {
    case grouped
    case sizeDescending
    case newestFirst
    case nameAscending

    var id: String { rawValue }

    var title: String {
        switch self {
        case .grouped: String(localized: "默认分组", comment: "sort order")
        case .sizeDescending: String(localized: "按大小从大到小", comment: "sort order")
        case .newestFirst: String(localized: "按发现时间从新到旧", comment: "sort order")
        case .nameAscending: String(localized: "按名称", comment: "sort order")
        }
    }

    static func sort(_ items: [ReviewItem], by order: ReviewSortOrder) -> [ReviewItem] {
        switch order {
        case .grouped:
            return items
        case .sizeDescending:
            return items.sorted { lhs, rhs in
                if lhs.file.byteCount != rhs.file.byteCount {
                    return lhs.file.byteCount > rhs.file.byteCount
                }
                return lhs.file.displayName.localizedStandardCompare(rhs.file.displayName) == .orderedAscending
            }
        case .newestFirst:
            return items.sorted { lhs, rhs in
                if lhs.file.firstSeenAt != rhs.file.firstSeenAt {
                    return lhs.file.firstSeenAt > rhs.file.firstSeenAt
                }
                return lhs.file.displayName.localizedStandardCompare(rhs.file.displayName) == .orderedAscending
            }
        case .nameAscending:
            return items.sorted { lhs, rhs in
                lhs.file.displayName.localizedStandardCompare(rhs.file.displayName) == .orderedAscending
            }
        }
    }

    static func sortFolders(_ folders: [TopLevelFolder], by order: ReviewSortOrder) -> [TopLevelFolder] {
        switch order {
        case .grouped, .nameAscending:
            return folders.sorted {
                $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
        case .sizeDescending:
            return folders.sorted { lhs, rhs in
                if lhs.directItemCount != rhs.directItemCount {
                    return lhs.directItemCount > rhs.directItemCount
                }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
        case .newestFirst:
            return folders.sorted { lhs, rhs in
                if lhs.version.modifiedAt != rhs.version.modifiedAt {
                    return lhs.version.modifiedAt > rhs.version.modifiedAt
                }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
        }
    }
}

/// 友好的文件类型展示文案：过滤系统生成的动态 UTI（如 `dyn.ah62d4rv4...`）。
enum FileTypeDisplay {
    static func description(for file: FileRecord) -> String {
        if let identifier = file.contentTypeIdentifier,
           let utType = UTType(identifier),
           !utType.isDynamic,
           let localized = utType.localizedDescription,
           !localized.isEmpty {
            return localized
        }
        let ext = (file.displayName as NSString).pathExtension.lowercased()
        return ext.isEmpty ? String(localized: "普通文件", comment: "file type: no extension") : String(localized: ".\(ext.uppercased()) 文件", comment: "file type: %@ is the extension, e.g. .PDF file")
    }
}

/// 整理窗口：建议分类、文件列表与预览详情。
struct ReviewWindow: View {
    @Environment(AppModel.self) private var model
    /// 部分测试渲染 `ReviewWindow` 时不注入概览模型，因此按可选读取。
    @Environment(CleanupOverviewModel.self) private var overview: CleanupOverviewModel?

    @State private var selection: Set<UUID> = []
    @State private var focusedItemID: UUID?
    @State private var selectedFolderIDs: Set<String> = []
    @State private var focusedFolderID: String?
    @State private var categoryOverrides: [UUID: String] = [:]
    @State private var filter: Filter
    @State private var sortOrder: ReviewSortOrder = .grouped
    @State private var searchText = ""
    @State private var showingArchiveConfirmation = false
    @State private var showingTrashConfirmation = false
    @State private var pendingPlan: OperationPlan?
    @State private var previewURL: URL?
    /// 不为 nil 时右侧显示「清理」的某一页，而不是整理建议。
    @State private var cleanupScope: CleanupWindow.CleanupScope?
    @State private var router = MainWindowRouter.shared

    init(initialFilter: Filter = .all, initialCleanup: CleanupWindow.CleanupScope? = nil) {
        _filter = State(initialValue: initialFilter)
        _cleanupScope = State(initialValue: initialCleanup)
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all, temporary, archivable, needsDecision, suppressed, folders
        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: String(localized: "全部", comment: "review filter")
            case .temporary: String(localized: "安装包与压缩包", comment: "review filter")
            case .archivable: String(localized: "可归档", comment: "review filter")
            case .needsDecision: String(localized: "需要判断", comment: "review filter")
            case .suppressed: String(localized: "已忽略或稍后", comment: "review filter")
            case .folders: String(localized: "文件夹", comment: "review filter: top-level folders")
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            // 236 pt 时英文「Installers & archives」「Ignored or snoozed」会被截断，留出计数列后仍要放得下完整标题。
            sidebar.frame(width: 264)
            Divider()
            if let scope = cleanupScope {
                CleanupWindow(section: Binding(get: { scope }, set: { cleanupScope = $0 }))
                    .id("cleanup")
                    .transition(.opacity)
            } else {
                detailPane
                    .searchable(text: $searchText, prompt: "搜索文件名")
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 960, minHeight: 600)
        .tidyAppearance()
        .navigationTitle(cleanupScope == nil ? String(localized: "整理建议") : String(localized: "清理"))
        .onAppear {
            if let scope = router.takeCleanupRequest() { cleanupScope = scope }
            // 菜单栏「查看整理建议」、⌘1、重新打开应用都要求回到整理建议页。
            if router.takeReviewRequest() { cleanupScope = nil }
        }
        .onChange(of: router.cleanupRequest) { _, request in
            guard request != nil, let scope = router.takeCleanupRequest() else { return }
            withAnimation(TidyMotion.gentle) { cleanupScope = scope }
        }
        .onChange(of: router.reviewRequest) { _, _ in
            guard router.takeReviewRequest() else { return }
            withAnimation(TidyMotion.gentle) { cleanupScope = nil }
        }
        .sheet(item: Binding(
            get: { overview?.reclaimBatch },
            set: { overview?.reclaimBatch = $0 }
        )) { batch in
            ReclaimBatchSheet(batch: batch)
        }
        .toolbar {
            if ReviewCommandAvailability.isAvailable(cleanupScope: cleanupScope) { toolbarContent }
        }
        .focusedSceneValue(
            \.reviewCommands,
            ReviewCommandAvailability.isAvailable(cleanupScope: cleanupScope)
                ? ReviewCommands(
                    selectAll: {
                        if filter == .folders {
                            selectAllVisibleFolders()
                        } else {
                            selectAllVisible()
                        }
                    },
                    clear: {
                        if filter == .folders {
                            selectedFolderIDs.removeAll()
                        } else {
                            selection.removeAll()
                        }
                    },
                    toggleCurrent: {
                        if filter == .folders {
                            if let folder = focusedFolder { toggleFolderSelection(folder) }
                        } else if let item = focusedItem, item.suppression == nil {
                            toggleSelection(item)
                        }
                    },
                    hasVisibleItems: filter == .folders ? !visibleFolders.isEmpty : !visibleItems.isEmpty,
                    canToggleCurrent: filter == .folders
                        ? focusedFolder != nil
                        : (focusedItem?.suppression == nil && focusedItem != nil),
                    hasSelection: filter == .folders ? !selectedFolderIDs.isEmpty : !selection.isEmpty
                )
                : nil
        )
        .confirmationDialog(
            pendingPlan?.targetCategoryID == FolderArchive.categoryID ? String(localized: "确认移入「文件夹」？") : String(localized: "确认归档所选文件？"),
            isPresented: $showingArchiveConfirmation,
            titleVisibility: .visible
        ) {
            if let plan = pendingPlan {
                Button(plan.targetCategoryID == FolderArchive.categoryID ? String(localized: "移入 \(plan.items.count) 项") : String(localized: "归档 \(plan.items.count) 项")) {
                    runPlan(plan)
                }
                Button("取消", role: .cancel) { pendingPlan = nil }
            }
        } message: {
            if let plan = pendingPlan {
                Text(Self.archiveConfirmationMessage(for: plan))
            }
        }
        .confirmationDialog(
            pendingPlan.map(Self.trashConfirmationTitle(for:)) ?? String(localized: "确认移到废纸篓？"),
            isPresented: $showingTrashConfirmation,
            titleVisibility: .visible
        ) {
            if let plan = pendingPlan {
                Button("移到废纸篓 \(plan.items.count) 项", role: .destructive) {
                    runPlan(plan)
                }
                Button("取消", role: .cancel) { pendingPlan = nil }
            }
        } message: {
            Text(Self.trashConfirmationMessage(for: pendingPlan))
        }
        .onChange(of: model.reviewItems.map { ReviewRevision(id: $0.id, version: $0.file.version, suppression: $0.suppression, kind: $0.suggestion.kind) }) { old, current in
            let oldVersions = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0.version) })
            let validIDs = Set(current.filter { oldVersions[$0.id] == $0.version && $0.suppression == nil }.map(\.id))
            selection = selection.intersection(validIDs)
            categoryOverrides = categoryOverrides.filter { validIDs.contains($0.key) }
            refreshPreview()
        }
        // 分析或规则改判会让文件离开当前分类：看不见的行绝不能还留在勾选里，
        // 否则「移到废纸篓」会把用户眼前没有的文件也一起处理掉。
        .onChange(of: visibleItemIDs) { _, _ in
            selection = ReviewSelection.retained(selection, visibleItems: visibleItems)
        }
        .onChange(of: model.topLevelFolders) { _, current in
            let validFolderIDs = Set(current.map(\.id))
            selectedFolderIDs = selectedFolderIDs.intersection(validFolderIDs)
        }
        .onChange(of: filter) { _, _ in
            selection.removeAll()
            selectedFolderIDs.removeAll()
            focusedItemID = nil
            focusedFolderID = nil
            refreshPreview()
        }
        .onChange(of: searchText) { _, _ in
            selection.removeAll()
            selectedFolderIDs.removeAll()
            focusedItemID = nil
            focusedFolderID = nil
            refreshPreview()
        }
    }

    // MARK: 侧边栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                TidyIconTile(systemImage: "tray.and.arrow.down.fill", size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Tidy Mac")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                    Text("下载整理助手")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            // 上下留白压到 12 pt：头部和页脚各占 70 多 pt 时，底下那页清理入口要滚动才看得到。
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            List {
                Section("整理建议") {
                    ForEach(Filter.allCases) { value in
                        TidySidebarRow(
                            title: value.title,
                            systemImage: icon(for: value),
                            tint: tint(for: value),
                            count: count(for: value),
                            isSelected: cleanupScope == nil && filter == value
                        ) {
                            filter = value
                            cleanupScope = nil
                        }
                    }
                }
                Section("清理") {
                    ForEach(CleanupWindow.CleanupScope.allCases, id: \.self) { scope in
                        TidySidebarRow(
                            title: CleanupWindow.title(for: scope),
                            systemImage: CleanupWindow.symbol(for: scope),
                            tint: CleanupWindow.tint(for: scope),
                            isSelected: cleanupScope == scope
                        ) {
                            cleanupScope = scope
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            VStack(alignment: .leading, spacing: 7) {
                Label(model.grant == nil ? String(localized: "尚未选择目录") : model.rootDisplayName, systemImage: "folder")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(TidyPalette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Label("文件与分类在本机处理", systemImage: "lock.shield")
                    .font(.caption2)
                    .foregroundStyle(TidyPalette.textTertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .tidySidebar()
    }

    private func icon(for filter: Filter) -> String {
        switch filter {
        case .all: "tray.full"
        case .temporary: "shippingbox"
        case .archivable: "archivebox"
        case .needsDecision: "questionmark.circle"
        case .suppressed: "moon.zzz"
        case .folders: "folder"
        }
    }

    /// 每个分类一个强调色：和「清理」各页一样，靠颜色把分类一眼分开。
    private func tint(for filter: Filter) -> Color {
        switch filter {
        case .all: TidyPalette.accent
        case .temporary: TidyPalette.amber
        case .archivable: TidyPalette.sky
        case .needsDecision: TidyPalette.coral
        case .suppressed: TidyPalette.lavender
        case .folders: TidyPalette.mint
        }
    }

    // MARK: 详情

    private var detailPane: some View {
        VStack(spacing: 0) {
            TidyPageHeader(
                title: filter.title,
                subtitle: model.grant == nil ? String(localized: "先选择一个目录，整理之前由你确认。") : String(localized: "\(model.rootDisplayName) · 勾选后选择去向，确认后再移动。"),
                systemImage: icon(for: filter),
                tint: tint(for: filter),
                badge: filter == .folders ? String(localized: "\(visibleFolders.count) 个文件夹") : String(localized: "\(visibleItems.count) 项 · \(FileInspection.formatBytes(totalVisibleBytes))", comment: "item count · total size")
            )
            Divider()
            if let issue = model.storageIssue {
                Label(issue, systemImage: "externaldrive.badge.exclamationmark")
                    .font(.callout).foregroundStyle(.red).padding(12)
            }
            OperationBanner()

            // 授权失效时列表里还是旧文件，不能让它看起来一切照常：重新授权就在列表上方。
            // 列表为空时下面的空状态已经说了同一件事，不重复。
            if model.grant != nil, !isGrantActive, !(model.reviewItems.isEmpty && model.topLevelFolders.isEmpty) {
                reauthorizeBar
            }

            analysisStatusBar
            dueItemsBar

            if model.settings.isPaused {
                HStack {
                    Label("持续维护已暂停，现有文件仍可手动整理", systemImage: "pause.circle")
                    Spacer()
                    Button("恢复") { Task { await model.setPaused(false) } }
                }
                .font(.caption)
                .padding(10)
                .background(Color.secondary.opacity(0.08))
            }

            if model.isScanning {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在扫描，已发现 \(model.scanProgress) 个文件")
                    Spacer()
                    Button("取消扫描") { model.cancelScan() }
                }
                .font(.caption).padding(10)
            }

            if model.grant == nil || (model.reviewItems.isEmpty && model.topLevelFolders.isEmpty) {
                emptyState
            } else if filter == .folders {
                Text("勾选文件夹 → 可手动移入「文件夹」或移到废纸篓；文件夹不会被自动整理。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                HStack(spacing: 0) {
                    if visibleFolders.isEmpty {
                        ContentUnavailableView {
                            Label("当前条件下没有文件夹", systemImage: "folder")
                        } description: {
                            Text(searchText.isEmpty ? String(localized: "当前目录顶层没有可手动整理的文件夹。") : String(localized: "试试清除搜索条件。"))
                        } actions: {
                            if !searchText.isEmpty {
                                Button("清除搜索") { searchText = "" }
                            }
                        }
                        .frame(minWidth: 320)
                    } else {
                        folderList.frame(minWidth: 320)
                    }
                    Divider()
                    folderPreviewPane.frame(width: 310)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.reviewItems.isEmpty, case let state = ReviewEmptyState.from(model), state != .clean {
                // 授权失效、扫描失败或被取消时，空列表不代表「处理完了」。
                unconfirmedState(state)
            } else if model.reviewItems.isEmpty {
                ContentUnavailableView {
                    Label("顶层文件已处理完", systemImage: "checkmark.circle")
                } description: {
                    Text("顶层另有 \(model.topLevelFolders.count) 个文件夹，可在「文件夹」分类中手动整理。")
                } actions: {
                    Button("查看文件夹") { filter = .folders }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("勾选文件 → 选择归档类别 → 确认归档；不确定的文件可以保留。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                HStack(spacing: 0) {
                    if visibleItems.isEmpty {
                        ContentUnavailableView {
                            Label("当前条件下没有文件", systemImage: "line.3.horizontal.decrease.circle")
                        } description: {
                            Text("试试清除搜索或切换分类。已保留的文件可在“已忽略或稍后”中查看。")
                        } actions: {
                            Button("显示全部文件") { searchText = ""; filter = .all }
                        }
                        .frame(minWidth: 320)
                    } else {
                        itemList.frame(minWidth: 320)
                    }
                    Divider()
                    previewPane.frame(width: 310)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            actionBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 内容分析状态条。不阻塞列表，不抢焦点，也不改变勾选。
    @ViewBuilder
    private var analysisStatusBar: some View {
        switch model.analysisState {
        case .idle:
            EmptyView()
        case let .running(done, total):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("本地 AI 正在分析 \(done)/\(total)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { model.cancelAnalysis() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.06))
        case let .cancelling(done, total):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在停止分析 \(done)/\(total)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.08))
        case let .blocked(reason):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(reason.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("重新检查") {
                    Task { await model.retryContentAnalysis() }
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.06))
        }
    }

    /// 到期事项提示。
    ///
    /// 到期只意味着"该重新看一次"，不自动执行旧建议，也不自动勾选。
    @ViewBuilder
    private var dueItemsBar: some View {
        if !model.dueItems.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                Text("\(model.dueItems.count) 项提醒或保留期已到期，已重新进入列表")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("刷新") {
                    Task { await model.checkDuePrompts() }
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.06))
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        let state = ReviewEmptyState.from(model)
        // 正在扫描时先说「正在检查」；授权失效时扫描不可能成功，直接说明。
        if state == .grantUnavailable || (!model.isScanning && state != .clean && state != .noGrant) {
            unconfirmedState(state)
        } else {
            plainEmptyState
        }
    }

    /// 无法确认有没有需要处理的项目：不显示绿色对勾，并给出下一步。
    private func unconfirmedState(_ state: ReviewEmptyState) -> some View {
        ContentUnavailableView {
            switch state {
            case .grantUnavailable:
                Label("目录授权已失效", systemImage: "exclamationmark.triangle")
            default:
                Label("无法确认有没有需要处理的项目", systemImage: "questionmark.circle")
            }
        } description: {
            switch state {
            case .grantUnavailable:
                Text("无法访问该目录，请重新授权后再整理。")
            case .unconfirmed(.scanFailed):
                Text("上次检查没有完成，结果可能不是最新的。")
            case .unconfirmed(.scanCancelled):
                Text("上次检查被取消了，结果可能不完整。")
            case .unconfirmed(.notScannedYet):
                Text(model.settings.isPaused ? String(localized: "持续维护已暂停，这次打开后还没有检查过这个目录。恢复后会重新扫描。") : String(localized: "这次打开后还没有检查过这个目录。"))
            default:
                EmptyView()
            }
        } actions: {
            if state == .grantUnavailable {
                Button("重新授权") { DirectoryPicker.reauthorize(for: model) }
                    .buttonStyle(.borderedProminent)
            } else if state == .unconfirmed(.notScannedYet), model.settings.isPaused {
                // 暂停时「重新检查」按不动：这里必须给出恢复入口，否则用户没有下一步。
                Button("恢复并检查") { Task { await model.setPaused(false) } }
                    .buttonStyle(.borderedProminent)
            } else if state.showsRecheckButton {
                Button("重新检查") { model.startScan(userInitiated: true) }
                    .disabled(!model.canStartScan)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 授权还在但已失效（外接盘拔掉、权限被收回）：列表里的旧文件不能当成正常可操作项。
    private var reauthorizeBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text("无法访问该目录，请重新授权后再整理。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("重新授权") { DirectoryPicker.reauthorize(for: model) }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
    }

    private var plainEmptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: model.grant == nil ? "folder.badge.questionmark" : "checkmark.circle")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text(model.grant == nil ? String(localized: "先选择一个整理目录") : model.isScanning ? String(localized: "正在检查目录") : String(localized: "暂时没有需要处理的项目"))
                .font(.title3)
            if model.grant == nil {
                Text("授权一次个人文件夹，直接在应用里选目录；也可以只选一个目录。只检查顶层文件，手动整理前会先问你，自动整理需要另外开启。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
                Button {
                    chooseDirectory()
                } label: {
                    Label("选择目录", systemImage: "folder.badge.plus")
                }
                .controlSize(.large)
                .padding(.top, 4)
            } else if !model.isScanning {
                Text(model.settings.isPaused ? String(localized: "持续维护已暂停，可以恢复后重新扫描。") : String(localized: "应用运行时会检查新文件，也可按 ⌘R 手动扫描。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chooseDirectory() {
        DirectoryPicker.present(for: model)
    }

    private var itemList: some View {
        List(selection: $focusedItemID) {
            if sortOrder == .grouped {
                ForEach(groupedItems, id: \.title) { group in
                    Section {
                        ForEach(group.items) { item in
                            reviewRow(for: item)
                        }
                    } header: {
                        Text("\(group.title) · \(group.items.count) 项")
                    }
                }
            } else {
                Section {
                    ForEach(sortedItems) { item in
                        reviewRow(for: item)
                    }
                } header: {
                    Text("\(sortOrder.title) · \(sortedItems.count) 项 · 共 \(FileInspection.formatBytes(totalVisibleBytes))")
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        // 处理掉的文件从列表里滑走、剩下的补位，而不是整张表瞬间重排。
        .tidyAnimation(value: visibleItems.map(\.id))
        .onChange(of: focusedItemID) { _, _ in refreshPreview() }
    }

    private func reviewRow(for item: ReviewItem) -> some View {
        ReviewRow(
            item: item,
            categoryOverride: categoryOverrides[item.id],
            autoSortStatus: model.isAutoSortActive ? model.autoSortPreview.fileStatus[item.file.id] : nil,
            isSelected: selection.contains(item.id),
            isFocused: focusedItemID == item.id,
            onToggleSelection: { toggleSelection(item) },
            onFocus: {
                focusedItemID = item.id
                refreshPreview()
            }
        )
        .tag(item.id)
    }

    // MARK: 预览

    private var previewPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let item = focusedItem {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 12) {
                            Image(nsImage: FileIcon.image(forFileName: item.file.displayName))
                                .resizable()
                                .scaledToFit()
                                .frame(width: 46, height: 46)
                                .accessibilityHidden(true)
                            Text(item.file.displayName)
                                .font(.headline)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        metadataGrid(for: item)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .tidyCard(padding: 12)

                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            Text("依据")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(item.suggestion.rationale)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                            provenanceBadge(for: item.suggestion)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .tidyCard(padding: 12)

                        Divider()

                        categoryPicker(for: item)

                        if item.suppression != nil || item.isNoAutoSort || item.hasExpiredKeepOrSnooze {
                            suppressionNotice(for: item)
                        }

                        if let issue = model.analysisIssues[item.file.id] {
                            HStack(spacing: 6) {
                                Image(systemName: "info.circle")
                                    .font(.caption2)
                                Text(issue.localizedDescription)
                                    .font(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .foregroundStyle(.secondary)
                        }

                        quickLookSection(for: item)
                    }
                    .padding(16)
                }
            } else {
                ContentUnavailableView(
                    "选择一个文件",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("查看建议、大小和去向。")
                )
            }
        }
        // 预览跟着当前文件走：排序、筛选或分析改判让焦点换人时，预览必须一起换，
        // 否则详情说的是 B、预览里还是 A 的内容。
        .onChange(of: focusedItem?.id, initial: true) { _, _ in refreshPreview() }
    }

    static let maxListedPathsInConfirmation = 5

    /// 归档确认框说明：限制预览路径数量并给出汇总、重名策略与恢复说明。
    static func archiveConfirmationMessage(for plan: OperationPlan) -> String {
        let count = plan.items.count
        let isFolders = plan.targetCategoryID == FolderArchive.categoryID
            || (count > 0 && plan.items.allSatisfy(\.isDirectory))
        let hasOnlyFiles = count > 0 && plan.items.allSatisfy { !$0.isDirectory }
        var lines: [String] = []
        if hasOnlyFiles {
            let totalSize = plan.items.reduce(Int64(0)) { $0 + max(0, $1.expectedVersion.size) }
            lines.append(String(localized: "共 \(count) 项（\(FileInspection.formatBytes(totalSize))）："))
        } else {
            lines.append(String(localized: "共 \(count) 项："))
        }
        let targets = plan.items.compactMap(\.targetRelativePath)
        let preview = targets.prefix(maxListedPathsInConfirmation)
        lines.append(contentsOf: preview)
        let remaining = targets.count - preview.count
        if remaining > 0 {
            lines.append(String(localized: "…另有 \(remaining) 项"))
        }
        lines.append(isFolders
            ? String(localized: "重名文件夹会被跳过，不会覆盖。")
            : String(localized: "重名文件会被跳过，不会覆盖。"))
        lines.append(String(localized: "每一步都记在「整理记录」里；满足恢复条件时可以移回原位。"))
        return lines.joined(separator: "\n")
    }

    static func trashConfirmationTitle(for plan: OperationPlan) -> String {
        let count = plan.items.count
        guard count > 0 else { return String(localized: "确认移到废纸篓？") }
        let hasOnlyFiles = plan.items.allSatisfy { !$0.isDirectory }
        if hasOnlyFiles {
            let totalSize = plan.items.reduce(Int64(0)) { $0 + max(0, $1.expectedVersion.size) }
            return String(localized: "把 \(count) 项（\(FileInspection.formatBytes(totalSize))）移到废纸篓？")
        }
        return String(localized: "把 \(count) 项移到废纸篓？")
    }

    static func trashConfirmationMessage(for plan: OperationPlan?) -> String {
        var lines: [String] = []
        // 只给数量和总大小时，用户没法核对到底哪些文件要进废纸篓。
        if let plan, !plan.items.isEmpty {
            let names = plan.items.prefix(maxListedPathsInConfirmation).map(\.sourceRelativePath)
            lines.append(contentsOf: names)
            let remaining = plan.items.count - names.count
            if remaining > 0 {
                lines.append(String(localized: "…另有 \(remaining) 项"))
            }
        }
        lines.append(String(localized: "文件会进入系统废纸篓，可以在废纸篓里「放回原处」，清空后无法找回。之后能否在应用内恢复取决于系统返回的访问权限。"))
        return lines.joined(separator: "\n")
    }

    private func metadataGrid(for item: ReviewItem) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
            // 只有存在可靠来源时才写"下载于"；第一版一律使用首次发现时间。
            detailRow(String(localized: "首次发现", comment: "detail label: first seen date"), AppModel.relativeDateText(item.file.firstSeenAt))
            detailRow(String(localized: "大小", comment: "detail label: file size"), FileInspection.formatBytes(item.file.byteCount))
            detailRow(String(localized: "类型", comment: "detail label: file type"), FileTypeDisplay.description(for: item.file))
            // 开着自动整理时，直接说清楚这个文件什么时候会被整理、或为什么不会。
            if let line = autoSortStatusLine(for: item) {
                detailRow(String(localized: "自动整理", comment: "detail label: auto-sort status"), line)
            }
        }
    }

    private func autoSortStatusLine(for item: ReviewItem) -> String? {
        guard model.isAutoSortActive,
              let status = model.autoSortPreview.fileStatus[item.file.id] else { return nil }
        switch status {
        case let .movesNow(kind):
            return String(localized: "马上会移入「\(kind.displayName)」")
        case let .waiting(until):
            let time = Calendar.current.isDateInToday(until)
                ? until.formatted(date: .omitted, time: .shortened)
                : until.formatted(date: .abbreviated, time: .shortened)
            return String(localized: "将在 \(time) 自动整理")
        case let .heldBack(reason):
            return String(localized: "不会自动整理：\(reason)", comment: "%@ is the reason")
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        Self.detailLabelRow(title, value)
    }

    static func detailLabelRow(_ title: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 60, alignment: .leading)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
        }
    }

    private func provenanceBadge(for suggestion: Suggestion) -> some View {
        HStack(spacing: 4) {
            Image(systemName: suggestion.source == .model ? "sparkles" : "text.badge.checkmark")
                .font(.caption2)
            Text(suggestion.source == .model ? String(localized: "由本地模型推测") : String(localized: "来自规则判断"))
                .font(.caption2)
        }
        .foregroundStyle(.secondary)
    }

    private func categoryPicker(for item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("归档到")
                .font(.caption)
                .foregroundStyle(.secondary)

            if item.suggestion.kind == .needsReview && categoryOverrides[item.id] == nil && !item.canArchive {
                Text("这个文件的用途不明确。选择一个类别后才会参与归档。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker("归档类别", selection: Binding(
                get: { categoryOverrides[item.id] ?? item.suggestion.kind.categoryID ?? "" },
                set: { categoryOverrides[item.id] = $0.isEmpty ? nil : $0 }
            )) {
                // 有建议类别时「不归档」会立刻弹回建议值（getter 回落到建议），
                // 不勾选这一行本来就不会归档，所以只在没有建议类别时才提供。
                if item.suggestion.kind.categoryID == nil {
                    Text("不归档").tag("")
                }
                Section("自动整理分类") {
                    ForEach(FileKind.allCases.filter(\.isAutoMovable), id: \.self) { kind in
                        Text(kind.displayName).tag(kind.categoryID)
                    }
                }
                Section("手动归档分类") {
                    ForEach(ArchiveCategories.legacyNonAutoCategories) { category in
                        Text(category.displayName).tag(category.id)
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .disabled(item.suppression != nil)

            let ext = (item.file.displayName as NSString).pathExtension.lowercased()
            let effectiveID = categoryOverrides[item.id] ?? item.suggestion.kind.categoryID
            if !ext.isEmpty,
               let effectiveID,
               ArchiveCategories.isValidTargetCategory(effectiveID),
               item.suppression == nil,
               !hasEnabledExtensionRule(ext: ext, categoryID: effectiveID) {
                Button("记住：.\(ext) 总是归入「\(ArchiveCategories.displayName(for: effectiveID))」") {
                    Task {
                        await model.addPreferenceRule(
                            condition: .fileExtension(ext),
                            categoryID: effectiveID
                        )
                    }
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .help(Self.preferenceRuleHelp(forCategoryID: effectiveID))
            }
        }
    }

    /// 「记住：.扩展名 总是归入…」按钮的说明。
    ///
    /// 与 `addPreferenceRule` 的提示用同一套判断：只有自动整理类别、而且不是「安全箱」时，
    /// 偏好才真的会让文件绕开「安全箱」判断、直接放进那个类别；指向手动归档类别时自动整理会留在原地等你归档，
    /// 选「安全箱」时文件本来就去「安全箱」。这两种情况都不能说「不再进入「安全箱」」「会放到你指定的类别」。
    static func preferenceRuleHelp(forCategoryID categoryID: String) -> String {
        if let kind = FileKind.from(categoryID: categoryID), kind.isAutoMovable, kind != .safeBox {
            return String(localized: "保存为偏好规则，之后相同扩展名也会按此分类。偏好优先于「安全箱」判断：符合偏好的文件即使看起来像证件、私钥或密码导出，也会放到你指定的类别，不再进入「安全箱」。")
        }
        return String(localized: "保存为偏好规则，之后相同扩展名也会按此分类。")
    }

    private func hasEnabledExtensionRule(ext: String, categoryID: String) -> Bool {
        model.preferenceRules.contains { rule in
            guard rule.isEnabled, rule.targetCategoryID == categoryID else { return false }
            if case let .fileExtension(ruleExt) = rule.condition {
                return ruleExt.lowercased() == ext.lowercased()
            }
            return false
        }
    }

    private func suppressionNotice(for item: ReviewItem) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "moon.zzz")
            switch item.suppression {
            case .keep: Text("这次保留，7 天内不再提示")
            case .snooze: Text("已稍后提醒，到期后会重新出现")
            case .ignore: Text("始终忽略这个文件")
            case .noAutoSort: Text("不自动整理（你恢复过或拿回过它）")
            case .none:
                if item.isNoAutoSort {
                    Text("不自动整理（你恢复过或拿回过它）")
                } else if item.hasExpiredKeepOrSnooze {
                    Text("提醒或保留期已到期，等你决定")
                }
            }
            Spacer(minLength: 8)
            // 说明里承诺过「可在已忽略里撤销」，以前却没有任何入口。
            if let suppression = item.suppression, suppression != .noAutoSort {
                Button(suppression == .ignore ? String(localized: "撤销忽略") : String(localized: "撤销", comment: "button: undo keep/snooze decision")) {
                    Task { await model.clearDecision(for: item) }
                }
                .buttonStyle(.borderless)
                .help("撤销后这个文件重新出现在建议里；开着自动整理时会按规则处理它。")
            } else if item.isNoAutoSort || item.suppression == .noAutoSort || item.hasExpiredKeepOrSnooze {
                Button("允许自动整理") {
                    Task { await model.allowAutoSort(for: item) }
                }
                .buttonStyle(.borderless)
                .help("允许后，开着自动整理时会按规则处理这个文件。")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func quickLookSection(for item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("预览")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    openInFinder(item)
                } label: {
                    Label("在 Finder 中显示", systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }

            if let url = Self.resolvedPreviewURL(for: item, root: model.accessibleRootURL, cached: previewURL) {
                QuickLookPreview(url: url)
                    .frame(height: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(.quaternary)
                    }
            } else {
                Text("无法预览这个文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 操作栏

    @ViewBuilder private var decisionButtons: some View {
        Button("这次保留") { apply(.keep) }
            .disabled(selection.isEmpty)
        Menu("稍后提醒") {
            ForEach(model.thresholds.snoozePresets, id: \.self) { days in
                Button("\(days) 天后") {
                    apply(.snooze, snoozeDays: days)
                }
            }
        }
        .fixedSize()
        .disabled(selection.isEmpty)
        .help("到期后重新检查，不执行当前建议")
        Button("始终忽略") { apply(.ignore) }
            .disabled(selection.isEmpty)
    }

    @ViewBuilder private var moveButtons: some View {
        Button("移到废纸篓…", role: .destructive) { prepareTrashPlan() }
            .disabled(selection.isEmpty || !ReviewFileActions.isEnabled(grant: model.grant, storageIssue: model.storageIssue))
        Button("归档所选 \(selection.count) 项") { prepareArchivePlan() }
            .buttonStyle(.borderedProminent)
            .disabled(!canArchiveNow)
    }

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.isExecuting {
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    if model.executionProgress.total > 0 {
                        Text("正在处理 \(model.executionProgress.done)/\(model.executionProgress.total)")
                            .font(.caption)
                    }
                    Button("停止后续项") { model.stopExecution() }
                        .controlSize(.small)
                }
            } else if filter == .folders {
                HStack {
                    Text(selectedFolderIDs.isEmpty ? String(localized: "未选择文件夹") : String(localized: "已选择 \(selectedFolderIDs.count) 个文件夹"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                HStack(spacing: 8) {
                    Spacer(minLength: 8)
                    Button("移到废纸篓…", role: .destructive) { prepareFolderTrashPlan() }
                        .disabled(selectedFolderIDs.isEmpty || !ReviewFileActions.isEnabled(grant: model.grant, storageIssue: model.storageIssue))
                    Button("移入「文件夹」 \(selectedFolderIDs.count) 项") { prepareFolderArchivePlan() }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedFolderIDs.isEmpty || !ReviewFileActions.isEnabled(grant: model.grant, storageIssue: model.storageIssue))
                }
                .controlSize(.small)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectionSummaryText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if uncategorizedSelectedCount > 0 {
                            Text("其中 \(uncategorizedSelectedCount) 项还没选归档类别，请用「归档类别」菜单选择")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    Menu("归档类别") {
                        Section("自动整理分类") {
                            ForEach(FileKind.allCases.filter(\.isAutoMovable), id: \.self) { kind in
                                Button(kind.displayName) {
                                    for item in selectedItems where item.suppression == nil {
                                        categoryOverrides[item.id] = kind.categoryID
                                    }
                                }
                            }
                        }
                        Section("手动归档分类") {
                            ForEach(ArchiveCategories.legacyNonAutoCategories) { category in
                                Button(category.displayName) {
                                    for item in selectedItems where item.suppression == nil {
                                        categoryOverrides[item.id] = category.id
                                    }
                                }
                            }
                        }
                    }
                    .disabled(selection.isEmpty || model.storageIssue != nil)
                    .help("为勾选的文件统一选择归档类别")
                    .accessibilityLabel("为所选 \(selection.count) 项设置归档类别")
                }
                // 译文长的语言放不进一行时分成两行：决定类按钮在上，移动类按钮在下，窗口不被撑宽。
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        decisionButtons
                        Spacer(minLength: 8)
                        moveButtons
                    }
                    VStack(alignment: .trailing, spacing: 8) {
                        HStack(spacing: 8) {
                            decisionButtons
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 8) {
                            Spacer(minLength: 0)
                            moveButtons
                        }
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.bar)
    }

    // MARK: 工具栏

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                model.startScan(userInitiated: true)
            } label: {
                Label("扫描", systemImage: "arrow.clockwise")
                    .foregroundStyle(TidyPalette.accent)
            }
            .tint(TidyPalette.accent)
            .disabled(!model.canStartScan)
        }

        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("排序方式", selection: $sortOrder) {
                    ForEach(ReviewSortOrder.allCases) { order in
                        Text(order.title).tag(order)
                    }
                }
            } label: {
                Label("排序", systemImage: "arrow.up.arrow.down")
                    .foregroundStyle(TidyPalette.accent)
            }
            .tint(TidyPalette.accent)
            .help("调整列表排序方式")
        }

        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("全选可见项") {
                    if filter == .folders {
                        selectAllVisibleFolders()
                    } else {
                        selectAllVisible()
                    }
                }
                Button("清除选择") {
                    if filter == .folders {
                        selectedFolderIDs.removeAll()
                    } else {
                        selection.removeAll()
                    }
                }
            } label: {
                Label("选择", systemImage: "checklist")
                    .foregroundStyle(TidyPalette.accent)
            }
            .tint(TidyPalette.accent)
            .disabled(filter == .folders ? visibleFolders.isEmpty : visibleItems.isEmpty)
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                chooseDirectory()
            } label: {
                Label("选择目录", systemImage: "folder.badge.plus")
                    .foregroundStyle(TidyPalette.accent)
            }
            .tint(TidyPalette.accent)
            .disabled(model.isScanning || model.isExecuting)
            .help("选择或更换整理目录（⌘O）")
        }
    }

    // MARK: 数据

    private var isGrantActive: Bool {
        model.grant?.status == .active
    }

    /// 当前列表里看得见的条目 ID；勾选只能留在这个集合里。
    private var visibleItemIDs: [UUID] {
        visibleItems.map(\.id)
    }

    private var visibleItems: [ReviewItem] {
        model.reviewItems.filter { item in
            let matchesFilter: Bool
            switch filter {
            case .all: matchesFilter = item.suppression == nil
            case .temporary: matchesFilter = item.suppression == nil && item.suggestion.kind == .reviewTemporary
            case .archivable: matchesFilter = item.suppression == nil && item.suggestion.kind.categoryID != nil
            case .needsDecision: matchesFilter = item.suppression == nil && item.suggestion.kind == .needsReview
            case .suppressed: matchesFilter = item.suppression != nil
            case .folders: matchesFilter = false
            }
            guard matchesFilter else { return false }
            guard !searchText.isEmpty else { return true }
            return item.file.displayName.localizedCaseInsensitiveContains(searchText)
        }
    }

    private struct Group {
        var title: String
        var items: [ReviewItem]
    }

    private var groupedItems: [Group] {
        let order: [SuggestionKind.SortKey] = [.needsReview, .reviewTemporary, .archive]
        var result: [Group] = []
        for key in order {
            let items = visibleItems.filter { SuggestionKind.sortKey(for: $0.suggestion.kind) == key }
            if !items.isEmpty {
                result.append(Group(title: key.title, items: items))
            }
        }
        return result
    }

    private func count(for filter: Filter) -> Int {
        if filter == .folders {
            return model.topLevelFolders.count
        }
        return model.reviewItems.filter { item in
            switch filter {
            case .all: item.suppression == nil
            case .temporary: item.suppression == nil && item.suggestion.kind == .reviewTemporary
            case .archivable: item.suppression == nil && item.suggestion.kind.categoryID != nil
            case .needsDecision: item.suppression == nil && item.suggestion.kind == .needsReview
            case .suppressed: item.suppression != nil
            case .folders: false
            }
        }.count
    }

    private var sortedItems: [ReviewItem] {
        ReviewSortOrder.sort(visibleItems, by: sortOrder)
    }

    private var totalVisibleBytes: Int64 {
        visibleItems.reduce(0) { $0 + $1.file.byteCount }
    }

    private var selectionSummaryText: String {
        guard !selection.isEmpty else { return String(localized: "未选择文件") }
        let totalBytes = selectedItems.reduce(Int64(0)) { $0 + $1.file.byteCount }
        return String(localized: "已选择 \(selection.count) 项（共 \(FileInspection.formatBytes(totalBytes))）", comment: "selected count (total size)")
    }

    private var visibleFolders: [TopLevelFolder] {
        let filtered = model.topLevelFolders.filter { folder in
            guard !searchText.isEmpty else { return true }
            return folder.displayName.localizedCaseInsensitiveContains(searchText)
        }
        return ReviewSortOrder.sortFolders(filtered, by: sortOrder)
    }

    private var focusedFolder: TopLevelFolder? {
        guard let focusedFolderID else { return visibleFolders.first }
        return visibleFolders.first { $0.id == focusedFolderID } ?? visibleFolders.first
    }

    private var folderList: some View {
        List(selection: $focusedFolderID) {
            Section("顶层文件夹 · \(visibleFolders.count) 项") {
                ForEach(visibleFolders) { folder in
                    FolderRow(
                        folder: folder,
                        isSelected: selectedFolderIDs.contains(folder.id),
                        onToggleSelection: { toggleFolderSelection(folder) },
                        onFocus: { focusedFolderID = folder.id }
                    )
                    .tag(folder.id)
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }

    private var folderPreviewPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let folder = focusedFolder {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(Color.accentColor)
                            Text(folder.displayName)
                                .font(.headline)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                            detailRow(String(localized: "直接子项", comment: "detail label: direct children count"), String(localized: "\(folder.directItemCount) 项"))
                            detailRow(String(localized: "修改时间", comment: "detail label: modification date"), AppModel.relativeDateText(folder.version.modifiedAt))
                            detailRow(String(localized: "自动整理", comment: "detail label: auto-sort status"), String(localized: "不自动移动文件夹，可手动移入「文件夹」或移到废纸篓"))
                        }

                        if folder.isCompanionWebFolder {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                                Text("这是另存网页的配套文件夹。移动它可能导致对应的 HTML 页面缺少图片或样式。")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(8)
                            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            Text("内容预览")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if folder.sampleChildren.isEmpty {
                                Text("空文件夹（或仅含隐藏项）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(folder.sampleChildren, id: \.self) { child in
                                    Text("• \(child)")
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                if folder.directItemCount > folder.sampleChildren.count {
                                    Text("… 另有 \(folder.directItemCount - folder.sampleChildren.count) 项")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }

                        Divider()

                        Button {
                            openFolderInFinder(folder)
                        } label: {
                            Label("在 Finder 中显示", systemImage: "folder")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(16)
                }
                .background(.background)
            } else {
                ContentUnavailableView(
                    "选择一个文件夹",
                    systemImage: "folder",
                    description: Text("查看内容预览并手动选择处理方式。")
                )
            }
        }
    }

    private var focusedItem: ReviewItem? {
        let ordered = sortedItems
        guard let focusedItemID else { return ordered.first }
        return ordered.first { $0.id == focusedItemID } ?? ordered.first
    }

    private var canArchiveNow: Bool {
        ReviewFileActions.isEnabled(grant: model.grant, storageIssue: model.storageIssue)
            && !model.isExecuting
            && !selection.isEmpty
            && canArchiveSelection
    }

    private var uncategorizedSelectedCount: Int {
        ReviewComposer.uncategorizedCount(selected: selectedItems, overrides: categoryOverrides)
    }

    private var canArchiveSelection: Bool {
        uncategorizedSelectedCount == 0
    }

    private var selectedItems: [ReviewItem] {
        model.reviewItems.filter { selection.contains($0.id) }
    }

    // MARK: 动作

    private func toggleSelection(_ item: ReviewItem) {
        if selection.contains(item.id) {
            selection.remove(item.id)
        } else {
            selection.insert(item.id)
        }
        focusedItemID = item.id
        refreshPreview()
    }

    private func selectAllVisible() {
        for item in visibleItems where item.suppression == nil {
            selection.insert(item.id)
        }
    }

    private func toggleFolderSelection(_ folder: TopLevelFolder) {
        if selectedFolderIDs.contains(folder.id) {
            selectedFolderIDs.remove(folder.id)
        } else {
            selectedFolderIDs.insert(folder.id)
        }
        focusedFolderID = folder.id
    }

    private func selectAllVisibleFolders() {
        for folder in visibleFolders {
            selectedFolderIDs.insert(folder.id)
        }
    }

    private func prepareFolderArchivePlan() {
        do {
            pendingPlan = try model.makeFolderPlan(action: .archive, folderIDs: selectedFolderIDs)
            showingArchiveConfirmation = true
        } catch AppModel.PlanError.unavailableSelection {
            selectedFolderIDs.removeAll()
            model.banner = AppModel.Banner(level: .warning, text: String(localized: "文件夹列表已变化，请重新选择。"))
        } catch AppModel.PlanError.storageUnavailable {
            model.banner = AppModel.Banner(level: .error, text: model.storageIssue ?? String(localized: "记录暂不可用，无法整理。"))
        } catch {
            model.banner = AppModel.Banner(level: .warning, text: String(localized: "没有可移动的选中文件夹。"))
        }
    }

    private func prepareFolderTrashPlan() {
        do {
            pendingPlan = try model.makeFolderPlan(action: .trash, folderIDs: selectedFolderIDs)
            showingTrashConfirmation = true
        } catch AppModel.PlanError.unavailableSelection {
            selectedFolderIDs.removeAll()
            model.banner = AppModel.Banner(level: .warning, text: String(localized: "文件夹列表已变化，请重新选择。"))
        } catch AppModel.PlanError.storageUnavailable {
            model.banner = AppModel.Banner(level: .error, text: model.storageIssue ?? String(localized: "记录暂不可用，无法清理。"))
        } catch {
            model.banner = AppModel.Banner(level: .warning, text: String(localized: "没有可清理的选中文件夹。"))
        }
    }

    private func openFolderInFinder(_ folder: TopLevelFolder) {
        guard let root = model.accessibleRootURL else { return }
        let url = root.appendingPathComponent(folder.relativePath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func apply(_ kind: DecisionKind, snoozeDays: Int? = nil) {
        let targets = selectedItems.filter { $0.suppression == nil }
        guard !targets.isEmpty else { return }
        Task {
            // 一次提交整批：逐条保存会把整份状态重写上千次，列表也要重建上千次。
            await model.applyDecision(kind, to: targets, snoozeDays: snoozeDays)
            selection.removeAll()
        }
    }

    private func prepareArchivePlan() {
        selection = visibleSelection
        do {
            let plan = try model.makePlan(
                action: .archive,
                selectedIDs: selection,
                categoryOverrides: categoryOverrides
            )
            pendingPlan = plan
            showingArchiveConfirmation = true
        } catch AppModel.PlanError.missingCategory {
            model.banner = AppModel.Banner(level: .warning, text: String(localized: "请先用底部「归档类别」为所选文件选择去向。"))
        } catch AppModel.PlanError.unavailableSelection {
            selection.removeAll()
            model.banner = AppModel.Banner(level: .warning, text: String(localized: "文件状态已变化，请重新选择。"))
        } catch AppModel.PlanError.storageUnavailable {
            model.banner = AppModel.Banner(level: .error, text: model.storageIssue ?? String(localized: "记录暂不可用，无法归档。"))
        } catch {
            model.banner = AppModel.Banner(level: .warning, text: String(localized: "没有可归档的选中项。"))
        }
    }

    private func prepareTrashPlan() {
        selection = visibleSelection
        do {
            let plan = try model.makePlan(
                action: .trash,
                selectedIDs: selection
            )
            pendingPlan = plan
            showingTrashConfirmation = true
        } catch {
            model.banner = AppModel.Banner(level: .warning, text: String(localized: "没有可清理的选中项。"))
        }
    }

    /// 只保留此刻看得见、未被抑制的勾选。列表外（分析改判、换分类、搜索）的条目绝不能一起处理。
    private var visibleSelection: Set<UUID> {
        ReviewSelection.retained(selection, visibleItems: visibleItems)
    }

    private func runPlan(_ plan: OperationPlan) {
        pendingPlan = nil
        Task {
            guard await model.execute(plan) != nil else { return }
            selection.removeAll()
            selectedFolderIDs.removeAll()
            refreshPreview()
        }
    }

    private func refreshPreview() {
        guard let root = model.accessibleRootURL, let item = focusedItem else {
            previewURL = nil
            return
        }
        let url = root.appendingPathComponent(item.file.relativePath)
        previewURL = FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 预览必须画的是详情里那个文件。
    ///
    /// `previewURL` 是异步刷新的状态；焦点换人的第一帧它可能还是上一个文件的地址，
    /// 这里先核对地址，对不上就按当前文件重新算，绝不拿 A 的预览配 B 的说明。
    /// 纯计算（只查一次磁盘），标成 `nonisolated` 让测试可以在非主线程调用。
    nonisolated static func resolvedPreviewURL(for item: ReviewItem, root: URL?, cached: URL?) -> URL? {
        guard let root else { return nil }
        let expected = root.appendingPathComponent(item.file.relativePath)
        if let cached, cached.standardizedFileURL == expected.standardizedFileURL { return cached }
        return FileManager.default.fileExists(atPath: expected.path) ? expected : nil
    }

    private func openInFinder(_ item: ReviewItem) {
        guard let root = model.accessibleRootURL else { return }
        let url = root.appendingPathComponent(item.file.relativePath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

// MARK: - 分组键

extension SuggestionKind {
    enum SortKey: Int, CaseIterable {
        case needsReview, reviewTemporary, archive

        var title: String {
            switch self {
            case .needsReview: String(localized: "需要你判断", comment: "list section")
            case .reviewTemporary: String(localized: "安装包与压缩包", comment: "list section")
            case .archive: String(localized: "建议归档的资料", comment: "list section")
            }
        }
    }

    static func sortKey(for kind: SuggestionKind) -> SortKey {
        switch kind {
        case .needsReview: .needsReview
        case .reviewTemporary: .reviewTemporary
        case .archive: .archive
        }
    }
}

// MARK: - 行视图

private struct ReviewRow: View {
    let item: ReviewItem
    let categoryOverride: String?
    let autoSortStatus: AutoSortPreview.FileStatus?
    let isSelected: Bool
    let isFocused: Bool
    let onToggleSelection: () -> Void
    let onFocus: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("选择 \(item.file.displayName)", isOn: Binding(
                get: { isSelected }, set: { _ in onToggleSelection() }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .accessibilityIdentifier("review.selection.\(item.file.displayName)")
            .disabled(item.suppression != nil)
            .help(isSelected ? String(localized: "取消选择") : String(localized: "选择这个文件"))

            Image(nsImage: FileIcon.image(forFileName: item.file.displayName))
                .resizable()
                .scaledToFit()
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text(item.file.displayName)
                    .font(.callout.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(actionText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if item.suppression != nil || item.isNoAutoSort || item.hasExpiredKeepOrSnooze {
                    Text(suppressionText)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else if let autoSortNote {
                    Text(autoSortNote)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 4)

            Text(FileInspection.formatBytes(item.file.byteCount))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .padding(.vertical, 8)
        .listRowBackground(isSelected ? TidyPalette.accent.opacity(0.07) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            onFocus()
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "查看详情") { onFocus() }
    }

    private var autoSortNote: String? {
        guard let autoSortStatus else { return nil }
        switch autoSortStatus {
        case let .movesNow(kind):
            return String(localized: "待自动归入「\(kind.displayName)」")
        case let .waiting(until):
            let time = Calendar.current.isDateInToday(until)
                ? until.formatted(date: .omitted, time: .shortened)
                : until.formatted(date: .abbreviated, time: .shortened)
            return String(localized: "将在 \(time) 自动整理")
        case .heldBack:
            return String(localized: "不会自动整理")
        }
    }

    private var actionText: String {
        if let override = categoryOverride {
            let name = ArchiveCategories.displayName(for: override)
            return String(localized: "归档到「\(name)」（已修改）")
        }
        switch item.suggestion.kind {
        case let .archive(categoryID):
            let name = ArchiveCategories.displayName(for: categoryID)
            return String(localized: "归档到「\(name)」")
        case .reviewTemporary:
            return String(localized: "检查是否保留安装包或压缩包")
        case .needsReview:
            return String(localized: "需要你判断用途")
        }
    }

    private var suppressionText: String {
        switch item.suppression {
        case .keep: String(localized: "7 天内不再提示")
        case .snooze: String(localized: "稍后提醒", comment: "suppression state")
        case .ignore: String(localized: "已忽略", comment: "suppression state")
        case .noAutoSort: String(localized: "不自动整理（你恢复过或拿回过它）")
        case .none:
            if item.isNoAutoSort {
                String(localized: "不自动整理（你恢复过或拿回过它）")
            } else if item.hasExpiredKeepOrSnooze {
                String(localized: "提醒或保留期已到期，等你决定")
            } else {
                ""
            }
        }
    }
}

private struct FolderRow: View {
    let folder: TopLevelFolder
    let isSelected: Bool
    let onToggleSelection: () -> Void
    let onFocus: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("选择 \(folder.displayName)", isOn: Binding(
                get: { isSelected }, set: { _ in onToggleSelection() }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .accessibilityIdentifier("review.folderSelection.\(folder.displayName)")

            TidyIconTile(systemImage: "folder.fill", size: 30)

            VStack(alignment: .leading, spacing: 3) {
                Text(folder.displayName)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    Text("包含 \(folder.directItemCount) 项")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if folder.isCompanionWebFolder {
                        Text("网页配套文件夹")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }

            Spacer(minLength: 4)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            onFocus()
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "查看详情") { onFocus() }
    }
}

// MARK: - 结果

struct OperationBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            if let banner = model.banner {
                BannerView(banner: banner) { model.banner = nil }
            }
        }
        .tidyAnimation(value: model.banner)
    }
}

struct BannerView: View {
    let banner: AppModel.Banner
    let onDismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .symbolEffect(.bounce, value: banner.id)
            Text(banner.text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(tint.opacity(0.08))
        .transition(TidyMotion.slideIn(reduceMotion: reduceMotion))
    }

    private var icon: String {
        switch banner.level {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        }
    }

    private var tint: Color {
        switch banner.level {
        case .info: .accentColor
        case .warning: .orange
        case .error: .red
        }
    }
}

private struct ReviewRevision: Equatable {
    let id: UUID
    let version: FileVersion
    let suppression: DecisionKind?
    /// 建议的类别也参与比较：本地 AI 或规则改判时文件版本不变，只有它会变。
    let kind: SuggestionKind
}

/// 勾选与可见列表的关系。
///
/// 删除或归档的必须正好是用户此刻看得见、勾上的那些：分析改判、切换分类、
/// 搜索都会让行从列表里消失，看不见的行不能继续留在勾选里。
enum ReviewSelection {
    /// 只保留当前可见且未被抑制的勾选。
    static func retained(_ selection: Set<UUID>, visibleItems: [ReviewItem]) -> Set<UUID> {
        let visible = Set(visibleItems.lazy.filter { $0.suppression == nil }.map(\.id))
        return selection.intersection(visible)
    }
}

/// 归档／废纸篓按钮什么时候能按。
///
/// 授权还在但已失效（外接盘拔掉、权限被收回）时按下去只会换来一句「文件状态已变化」，
/// 所以在界面这一层就不让按，并说明要去重新授权。
enum ReviewFileActions {
    static func isEnabled(grant: DirectoryGrant?, storageIssue: String?) -> Bool {
        grant?.status == .active && storageIssue == nil
    }
}

/// 整理工具栏与快捷键命令只在「整理建议」页面可用；切到任意「清理」页面时隐藏／禁用，
/// 避免在看不到的列表上悄悄修改勾选状态。
enum ReviewCommandAvailability {
    static func isAvailable(cleanupScope: CleanupWindow.CleanupScope?) -> Bool {
        cleanupScope == nil
    }
}

/// 标准菜单使用当前整理窗口的动作；不依赖工具栏 Menu 是否已被打开。
struct ReviewCommands {
    let selectAll: () -> Void
    let clear: () -> Void
    let toggleCurrent: () -> Void
    let hasVisibleItems: Bool
    let canToggleCurrent: Bool
    let hasSelection: Bool
}

private struct ReviewCommandsKey: FocusedValueKey {
    typealias Value = ReviewCommands
}

extension FocusedValues {
    var reviewCommands: ReviewCommands? {
        get { self[ReviewCommandsKey.self] }
        set { self[ReviewCommandsKey.self] = newValue }
    }
}
