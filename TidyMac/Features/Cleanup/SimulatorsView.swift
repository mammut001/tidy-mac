import AppKit
import SwiftUI

/// 清理里的「模拟器」：每台模拟器占多少、分别是什么；可以只清缓存和日志（设备和 App 都留着）、
/// 在终端里抹掉内容或删掉整台设备，也可以在终端里检查没用的系统版本。规矩见 SimulatorCleanup.swift 开头。
struct SimulatorsView: View {
    @Environment(CleanupOverviewModel.self) private var overview
    @State private var chosen: Set<String>?
    @State private var clonesChosen: Bool?
    @State private var pending: PendingAction?
    @State private var showingFullLog = false
    /// 从概览「去处理」过来的那一项：高亮并滚到它。
    @State private var focusedID: String?
    /// 点「去处理」时这一页还没有结果：等第一次结果出来再勾一次；用户中途动过勾选就作废。
    @State private var focusPending = CleanupFocusPending()
    /// 确认时正在检查：什么都没动，要如实说出来。
    @State private var busyNotice: String?

    /// 等你确认的操作（动之前都要确认，说清楚会发生什么、能不能撤销）。
    enum PendingAction: Equatable {
        case delete(ids: [String], clones: Bool, size: Int64)
        case clearCaches(ids: [String], size: Int64)
        case resetPoster(ids: [String], size: Int64)
        case clearMobileAssets(ids: [String], size: Int64)
        case erase(ids: [String])
        case runtimes
    }

    private var model: SimulatorsModel? { overview.simulators }
    private var staging: TerminalScriptStaging { model?.terminalStaging ?? .unavailable }
    private var devices: [SimulatorDevice] { model?.devices ?? [] }
    private var clones: SimulatorTestClones { model?.testClones ?? .empty }
    private var kept: Set<String> { model?.kept ?? [] }
    private var suggestions: [String: SimulatorSuggestion] { model?.suggestions ?? [:] }
    /// 开着的、标了保留的不能勾选。
    private var selectable: Set<String> { Set(devices.filter { !$0.isBooted && !kept.contains($0.id) }.map(\.id)) }
    /// 默认零选中：规则只给建议，动什么由你勾。点「全选建议项」才按规则勾上。
    private var selection: Set<String> {
        get { (chosen ?? []).intersection(selectable) }
        nonmutating set {
            // 用户自己动了勾选：「去处理」还没兑现的补勾作废，绝不能把他取消的又勾回来。
            focusPending.cancel()
            chosen = newValue
        }
    }
    private var includeClones: Bool {
        get { !clones.anyBooted && clones.size > 0 && (clonesChosen ?? false) }
        nonmutating set {
            focusPending.cancel()
            clonesChosen = newValue
        }
    }
    private var selectedDevices: [SimulatorDevice] { devices.filter { selection.contains($0.id) } }
    /// 选中的设备里能清内容（清缓存、抹掉）的：不是残留。
    private var selectedLiveDevices: [SimulatorDevice] { selectedDevices.filter { !$0.isRemnant } }
    private var selectedSize: Int64 {
        selectedDevices.reduce(0) { $0 + $1.size } + (includeClones ? clones.size : 0)
    }
    private var selectedCount: Int { selectedDevices.count + (includeClones ? 1 : 0) }
    private var busy: Bool { (model?.isScanning ?? true) || (model?.isCleaning ?? false) }

    var body: some View {
        VStack(spacing: 0) {
            if !overview.dev.hasHomeAccess {
                HomeAccessPrompt()
            } else if let model, devices.isEmpty && clones.count == 0 && (model.isScanning || model.scannedAt == .distantPast) {
                ScanningPlaceholder(text: String(localized: "正在检查模拟器…"))
            } else if devices.isEmpty && clones.count == 0 {
                ContentUnavailableView(String(localized: "没有找到模拟器"), systemImage: "iphone",
                                       description: Text("会在 ~/Library/Developer 里找 Xcode 的模拟器和测试副本。"))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                List {
                    if let note = model?.note {
                        Label(note, systemImage: "terminal").font(.callout).foregroundStyle(.tint)
                    }
                    if model?.logSaveFailed == true {
                        Label(String(localized: "无法保存清理记录。"), systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                    if let busyNotice {
                        Label(busyNotice, systemImage: "clock")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                    if let result = model?.lastCacheResult { cacheResultLabel(result) }
                    if let result = model?.lastPosterResult { posterResultLabel(result) }
                    if let result = model?.lastMobileAssetsResult { mobileAssetsResultLabel(result) }
                    if clones.count > 0 { clonesSection }
                    Section {
                        Text("建议项只有残留和重复的设备（同型号同系统里最近用过的那台不算），多久没用只作参考。标了「保留」的不会被建议、也不能勾选。")
                            .listNote()
                        ForEach(devices) { row($0) }
                    }
                    runtimesSection
                    if let log = model?.log, !log.isEmpty {
                        Section {
                            Text("最近清掉的模拟器缓存、日志、壁纸数据和系统资源（直接删除，不能恢复；模拟器下次启动时会重建）")
                                .listNoteTitle()
                            ForEach(log.prefix(5)) { entry in
                                CleanupLogRow(entry: entry)
                            }
                            Button("全部记录…") { showingFullLog = true }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .onCleanupFocus(.simulators) { id in
                    focusedID = id
                    if id == LargestItem.testClonesID {
                        if !clones.anyBooted { includeClones = true }
                    } else if selectable.contains(id) {
                        selection = [id]
                    } else if devices.isEmpty {
                        // 这一页还没有结果：等第一次结果出来再勾一次；用户中途动过勾选就作废。
                        focusPending.request(id)
                    }
                    scrollToCleanupFocus(id, with: proxy)
                }
                }
            }
            Divider()
            bottomBar
        }
        .task(id: overview.dev.hasHomeAccess) {
            guard overview.dev.hasHomeAccess, let model else { return }
            if model.scannedAt == .distantPast {
                await model.scan()
            } else if model.rescanState.consume() {
                await model.scan(requireFresh: true)
            }
        }
        .onChange(of: model?.scannedAt) { _, _ in
            // 重查后保留还能选的勾选；「去处理」带来的那一项如果还没勾上，等第一次结果出来再勾一次。
            busyNotice = nil
            if let id = focusPending.consume(selectable: selectable) {
                chosen = [id]
            } else if let current = chosen {
                chosen = RescanSelectionPolicy.selectionAfterRescan(current, selectable: selectable)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 确认框开着时重查会让里面的数量和大小在眼皮底下变：等关掉再说（这一次机会留着）。
            guard pending == nil, model?.rescanState.consume() == true else { return }
            // 不清勾选：扫完以后已经不在列表里的 id 会被 selectable 过滤掉，用户在这期间勾的不白勾。
            // 终端里的删除是在刚才那次扫描之后发生的：必须扫一次之后才开始的结果，不能接上旧的那次。
            Task { await model?.scan(requireFresh: true) }
        }
        .sheet(isPresented: $showingFullLog) {
            DevCleanupLogSheet(
                title: String(localized: "模拟器清理记录"),
                subtitle: String(localized: "直接删除，不能恢复；模拟器下次启动时会重建。"),
                entries: model?.log ?? []
            )
        }
        .confirmationDialog(pending.map { Self.title($0) } ?? "",
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { action in
            confirmButtons(action)
        } message: { action in
            Text(Self.message(action))
        }
    }

    // MARK: 底部操作栏

    /// 按钮多、译文长时一行放不下：放不下就把按钮挪到第二行，再不行分成两行按钮，不截断文字。
    private var bottomBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                selectionSummary
                Spacer()
                generalButtons
                actionButtons
            }
            VStack(alignment: .trailing, spacing: 8) {
                HStack { selectionSummary; Spacer(); generalButtons }
                HStack(spacing: 10) { actionButtons }
            }
            VStack(alignment: .trailing, spacing: 8) {
                selectionSummary.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 10) { generalButtons }
                VStack(alignment: .trailing, spacing: 8) { actionButtons }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var selectionSummary: some View {
        Text(selectedCount == 0
             ? String(localized: "未选择")
             : String(localized: "已选择 \(selectedCount) 项 · \(FileInspection.formatBytes(selectedSize))"))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    @ViewBuilder private var generalButtons: some View {
            if busy && model != nil { ProgressView().controlSize(.small) }
            Button(String(localized: "全选建议项")) {
                selection = model?.suggestedIDs ?? []
                clonesChosen = true
            }
            .disabled(busy || !overview.dev.hasHomeAccess)
            Button(String(localized: "重新检查")) {
                guard let model else { return }
                model.rescanState = RescanOnActivateState()
                Task { await model.scan(requireFresh: true) }
            }
                .disabled(busy || !overview.dev.hasHomeAccess)
    }

    @ViewBuilder private var actionButtons: some View {
            Button(String(localized: "清掉缓存和日志…")) {
                let targets = selectedLiveDevices
                pending = .clearCaches(ids: targets.map(\.id), size: targets.reduce(0) { $0 + $1.breakdown.cachesAndLogs })
            }
            .buttonStyle(.borderedProminent)
            .disabled(selectedLiveDevices.isEmpty || busy)
            .help(String(localized: "只清选中设备里的缓存和日志，设备、装的 App 和数据都保留"))
            Button(String(localized: "抹掉内容…")) { pending = .erase(ids: selectedLiveDevices.map(\.id)) }
                .disabled(selectedLiveDevices.isEmpty || busy)
                .help(String(localized: "在终端里用 xcrun simctl erase 把选中的设备恢复成刚创建时的样子，设备保留"))
            Button(String(localized: "在终端中删除…")) {
                pending = .delete(ids: selectedDevices.map(\.id), clones: includeClones, size: selectedSize)
            }
            .disabled(selectedCount == 0 || busy)
    }

    // MARK: 各部分

    private func cacheResultLabel(_ result: (devices: Int, freed: Int64, skipped: Int, simulatorAppRunning: Bool, failed: Int)) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if result.devices == 0 && result.failed > 0 {
                // 一样都没删掉：不能打勾说「已清掉」。
                Label(String(localized: "没能清掉缓存和日志：有 \(result.failed) 台设备的文件删不掉（权限不够，或文件正在使用）。"),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                Label(String(localized: "已清掉 \(result.devices) 台模拟器的缓存和日志，腾出了 \(FileInspection.formatBytes(result.freed))。"),
                      systemImage: "checkmark.circle")
                    .foregroundStyle(.tint)
                if result.failed > 0 {
                    Text("有 \(result.failed) 台没清干净：部分文件删不掉（权限不够，或文件正在使用）。")
                        .foregroundStyle(.orange)
                }
            }
            if result.simulatorAppRunning {
                Text("有设备没清：「模拟器」App 正在运行。退出它之后再试。")
                    .foregroundStyle(.orange)
            } else if result.skipped > 0 {
                Text("有 \(result.skipped) 台没清：设备开着，或者已经不在了。")
                    .foregroundStyle(.orange)
            }
        }
        .font(.callout)
    }

    private func posterResultLabel(_ result: (devices: Int, freed: Int64, skipped: Int, simulatorAppRunning: Bool, failed: Int)) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if result.devices == 0 {
                Label(String(localized: "没有重置任何壁纸数据。"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                Label(String(localized: "已重置 \(result.devices) 台模拟器的壁纸数据，腾出了 \(FileInspection.formatBytes(result.freed))。"),
                      systemImage: "checkmark.circle")
                    .foregroundStyle(.tint)
            }
            if result.failed > 0 {
                Text("有 \(result.failed) 台没清干净：部分文件删不掉（权限不够，或文件正在使用）。")
                    .foregroundStyle(.orange)
            }
            if result.simulatorAppRunning {
                Text("有设备没重置：「模拟器」App 正在运行。退出它之后再试。")
                    .foregroundStyle(.orange)
            } else if result.skipped > 0 {
                Text("有 \(result.skipped) 台没重置：设备开着，或者已经不在了。")
                    .foregroundStyle(.orange)
            }
        }
        .font(.callout)
    }

    private func mobileAssetsResultLabel(_ result: (devices: Int, freed: Int64, skipped: Int, simulatorAppRunning: Bool, failed: Int)) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if result.devices == 0 {
                Label(String(localized: "没有清掉任何已下载的系统资源。"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                Label(String(localized: "已清掉 \(result.devices) 台模拟器的已下载系统资源，腾出了 \(FileInspection.formatBytes(result.freed))。"),
                      systemImage: "checkmark.circle")
                    .foregroundStyle(.tint)
            }
            if result.failed > 0 {
                Text("有 \(result.failed) 台没清干净：部分文件删不掉（权限不够，或文件正在使用）。")
                    .foregroundStyle(.orange)
            }
            if result.simulatorAppRunning {
                Text("有设备没清：「模拟器」App 正在运行。退出它之后再试。")
                    .foregroundStyle(.orange)
            } else if result.skipped > 0 {
                Text("有 \(result.skipped) 台没清：设备开着，或者已经不在了。")
                    .foregroundStyle(.orange)
            }
        }
        .font(.callout)
    }

    private var clonesSection: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Toggle(isOn: Binding(get: { includeClones }, set: { includeClones = $0 })) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(clones.anyBooted)
                    .accessibilityLabel(String(localized: "选择 \(String(localized: "测试用的设备副本"))"))
                VStack(alignment: .leading, spacing: 3) {
                    Text("测试用的设备副本").font(.callout.weight(.medium))
                    Text(clones.anyBooted
                         ? String(localized: "\(clones.count) 个副本 · 有测试正在跑，先不删")
                         : String(localized: "\(clones.count) 个副本 · Xcode 跑测试时自动复制，下次跑测试会重新创建"))
                        .font(.caption)
                        .foregroundStyle(clones.anyBooted ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                }
                Spacer(minLength: 8)
                Text(FileInspection.formatBytes(clones.size))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
            .id(LargestItem.testClonesID)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(focusedID == LargestItem.testClonesID ? TidyPalette.accent.opacity(0.12) : Color.clear))
        }
    }

    private var runtimesSection: some View {
        Section {
            ForEach(model?.runtimesInUse ?? []) { item in
                HStack(spacing: 8) {
                    Text(verbatim: item.runtime).font(.callout)
                    Spacer(minLength: 8)
                    Text(String(localized: "\(item.devices) 台设备在用"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .top, spacing: 10) {
                Text("系统版本本身装在 /Library/Developer/CoreSimulator，Tidy Mac 在沙盒里读不到，也量不出大小。没有设备在用的版本可以在终端里检查，逐个确认后再删；删掉的版本以后要测，得在 Xcode 里重新下载。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(String(localized: "在终端中检查没用的系统版本…")) { pending = .runtimes }
            }
            .padding(.vertical, 3)
        } header: {
            Text("模拟器系统版本").font(.callout.weight(.semibold))
        }
    }

    private func row(_ device: SimulatorDevice) -> some View {
        let isKept = kept.contains(device.id)
        let reason = suggestions[device.id]
        return HStack(alignment: .top, spacing: 10) {
            Toggle(isOn: Binding(
                get: { selection.contains(device.id) },
                set: { on in
                    var next = selection
                    if on { next.insert(device.id) } else { next.remove(device.id) }
                    selection = next
                }
            )) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(device.isBooted || isKept)
            .accessibilityLabel(String(localized: "选择 \(Self.title(device))"))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(Self.title(device))
                        .font(.callout.weight(.medium))
                    if !device.runtime.isEmpty {
                        Text(verbatim: device.runtime)
                            .font(.caption)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                    if isKept {
                        Label(String(localized: "保留"), systemImage: "pin.fill")
                            .font(.caption)
                            .foregroundStyle(.tint)
                    }
                }
                Text(Self.detail(device, kept: isKept, suggestion: reason))
                    .font(.caption)
                    .foregroundStyle(device.isBooted ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                if !device.isRemnant, device.size > 0 {
                    Text(Self.breakdownText(device.breakdown))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if device.breakdown.posterData > 0 {
                        Text(Self.posterText(device.breakdown))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if device.breakdown.mobileAssets > 0 {
                        Text(Self.mobileAssetsText(device.breakdown))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if device.breakdown.showsMediaHint {
                        Text(Self.mediaHintText(device.breakdown))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 8)
            Text(FileInspection.formatBytes(device.size))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            if !device.isRemnant { rowMenu(device, isKept: isKept) }
        }
        .padding(.vertical, 3)
        .opacity(device.isBooted ? 0.6 : 1)
        .id(device.id)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(focusedID == device.id ? TidyPalette.accent.opacity(0.12) : Color.clear))
    }

    /// 每台设备自己的操作：清缓存和日志、抹掉内容、保留。标了保留的设备也能清缓存和抹掉（设备本身留着）。
    private func rowMenu(_ device: SimulatorDevice, isKept: Bool) -> some View {
        Menu {
            Button(String(localized: "清掉缓存和日志（保留 App 和数据）")) {
                pending = .clearCaches(ids: [device.id], size: device.breakdown.cachesAndLogs)
            }
            .disabled(device.isBooted || busy || device.breakdown.cachesAndLogs == 0)
            Button(String(localized: "抹掉内容…")) { pending = .erase(ids: [device.id]) }
                .disabled(device.isBooted || busy)
            Button(String(localized: "重置壁纸数据…")) {
                pending = .resetPoster(ids: [device.id], size: device.breakdown.posterData)
            }
            .disabled(device.isBooted || busy || device.breakdown.posterData == 0)
            Button(String(localized: "清掉已下载的系统资源…")) {
                pending = .clearMobileAssets(ids: [device.id], size: device.breakdown.mobileAssets)
            }
            .disabled(device.isBooted || busy || device.breakdown.mobileAssets == 0)
            Divider()
            Button(isKept ? String(localized: "取消保留") : String(localized: "保留这台设备")) {
                model?.setKept(device.id, !isKept)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "这台设备的操作"))
    }

    // MARK: 文案

    static func title(_ device: SimulatorDevice) -> String {
        if device.isOrphan { return String(localized: "残留的模拟器文件夹") }
        if device.isDeleted { return String(localized: "已删除设备的残留") }
        return device.name
    }

    static func detail(_ device: SimulatorDevice, kept: Bool = false, suggestion: SimulatorSuggestion? = nil) -> String {
        if device.isBooted { return String(localized: "正开着，不能选") }
        if device.isOrphan { return String(localized: "模拟器服务已经不认它了，只剩文件夹") }
        if device.isDeleted { return String(localized: "\(device.name) 已经删过，模拟器服务不再认它，只剩文件夹") }
        let lastUsed = device.lastUsedAt.map { String(localized: "上次使用 \($0.formatted(.relative(presentation: .named)))") }
            ?? String(localized: "从没用过")
        if kept { return String(localized: "\(lastUsed) · 已标为保留：不会被建议，取消保留才能勾选") }
        if suggestion == .duplicate {
            return String(localized: "\(lastUsed) · 建议：同型号、同系统版本还有一台最近用过的")
        }
        return lastUsed
    }

    static func breakdownText(_ breakdown: SimulatorSizeBreakdown) -> String {
        if breakdown.mediaLibrary > 0 {
            return String(localized: "缓存和日志 \(FileInspection.formatBytes(breakdown.cachesAndLogs)) · App 数据 \(FileInspection.formatBytes(breakdown.appData)) · 照片和视频 \(FileInspection.formatBytes(breakdown.mediaLibrary)) · 系统资源 \(FileInspection.formatBytes(breakdown.system))")
        }
        return String(localized: "缓存和日志 \(FileInspection.formatBytes(breakdown.cachesAndLogs)) · App 数据 \(FileInspection.formatBytes(breakdown.appData)) · 系统资源 \(FileInspection.formatBytes(breakdown.system))")
    }

    /// 照片和视频很大时的说明：不是缓存，重建不了，只有抹掉内容能清。
    static func mediaHintText(_ breakdown: SimulatorSizeBreakdown) -> String {
        String(localized: "照片和视频 \(FileInspection.formatBytes(breakdown.mediaLibrary))：添加到这台模拟器里的照片和视频，不是缓存，删掉后重建不了；只有「抹掉内容」能清掉，设备里装的 App 和数据也会一起重置。")
    }

    /// 壁纸数据单独一行（规则 6、7b）。
    static func posterText(_ breakdown: SimulatorSizeBreakdown) -> String {
        String(localized: "壁纸数据 \(FileInspection.formatBytes(breakdown.posterData))：可以在这台设备的菜单里单独重置")
    }

    /// 已下载的系统资源单独一行（规则 6、7c）。
    static func mobileAssetsText(_ breakdown: SimulatorSizeBreakdown) -> String {
        String(localized: "已下载的系统资源 \(FileInspection.formatBytes(breakdown.mobileAssets))：可以在这台设备的菜单里单独清理")
    }

    static func title(_ action: PendingAction) -> String {
        switch action {
        case let .delete(ids, clones, size):
            let count = ids.count + (clones ? 1 : 0)
            return String(localized: "在「终端」里删除 \(count) 项，腾出 \(FileInspection.formatBytes(size))？")
        case let .clearCaches(ids, size):
            return String(localized: "清掉 \(ids.count) 台模拟器的缓存和日志，腾出约 \(FileInspection.formatBytes(size))？")
        case let .resetPoster(ids, size):
            return String(localized: "重置 \(ids.count) 台模拟器的壁纸数据，腾出约 \(FileInspection.formatBytes(size))？")
        case let .clearMobileAssets(ids, size):
            return String(localized: "清掉 \(ids.count) 台模拟器的已下载系统资源，腾出约 \(FileInspection.formatBytes(size))？")
        case let .erase(ids):
            return String(localized: "在「终端」里抹掉 \(ids.count) 台模拟器的内容？")
        case .runtimes:
            return String(localized: "在「终端」里检查没用的模拟器系统版本？")
        }
    }

    static func message(_ action: PendingAction) -> String {
        switch action {
        case .delete:
            return String(localized: "模拟器连同里面装的 App 和数据会被直接删除，不经过废纸篓，不能撤销。删除前会再核对一遍：开着的模拟器、正在跑的测试都会跳过。需要时可以在 Xcode 里重新添加同款设备。")
        case .clearCaches:
            return String(localized: "只删每台设备里 Library/Caches 和 var/db/diagnostics 里的东西，设备、装的 App 和数据都保留。直接删除，不经过废纸篓，不能撤销；模拟器下次启动时会自动重建。删之前逐台再核对：设备开着、或者「模拟器」App 正在运行，就先不删。")
        case .resetPoster:
            return String(localized: "会清空这台设备里渲染过的壁纸数据（PRBPosterExtensionDataStore）：模拟器的锁屏和主屏壁纸恢复成默认，下次开机时重新生成。直接删除，不经过废纸篓，不能撤销；App、App 数据和照片都不动。删之前再核对：设备开着、或者「模拟器」App 正在运行，就先不删。")
        case .clearMobileAssets:
            return String(localized: "这些是模拟器从 Apple 下载的系统资源（语音、词典、语言模型等）。下次设备需要时会重新下载，届时需要 Mac 联网。直接删除整个 MobileAsset 文件夹，不经过废纸篓，不能撤销；App、App 数据和照片都不动。删之前再核对：设备开着、或者「模拟器」App 正在运行，就先不删。")
        case .erase:
            return String(localized: "会在「终端」里运行 xcrun simctl erase：设备里装的 App、数据、钥匙串和设置全部清空，恢复成刚创建时的样子，不能撤销。设备本身和它的 UDID 保留，Xcode 里还能看到。运行前会再核对，开着的设备会跳过。")
        case .runtimes:
            return String(localized: "终端会列出没有任何模拟器在用的系统版本和各自的大小，逐个问你要不要删，直接回车就是不删。删掉的系统版本以后要测，得在 Xcode › 设置 › 组件 里重新下载（每个几 GB）。Tidy Mac 不会下载任何东西。")
        }
    }

    @ViewBuilder
    private func confirmButtons(_ action: PendingAction) -> some View {
        switch action {
        case let .delete(ids, clones, _):
            Button(String(localized: "在终端中运行"), role: .destructive) {
                let chosen = devices.filter { ids.contains($0.id) }
                report(TerminalLauncher.runSimulatorCleanup(chosen, includeTestClones: clones, staging: staging))
            }
        case let .clearCaches(ids, _):
            Button(String(localized: "直接删除缓存和日志"), role: .destructive) {
                let udids = Set(ids)
                Task { await runClean { await model?.clearCaches(udids: udids) } }
            }
        case let .resetPoster(ids, _):
            Button(String(localized: "直接删除壁纸数据"), role: .destructive) {
                let udids = Set(ids)
                Task { await runClean { await model?.resetPosterData(udids: udids) } }
            }
        case let .clearMobileAssets(ids, _):
            Button(String(localized: "直接删除系统资源"), role: .destructive) {
                let udids = Set(ids)
                Task { await runClean { await model?.clearMobileAssets(udids: udids) } }
            }
        case let .erase(ids):
            Button(String(localized: "在终端中抹掉"), role: .destructive) {
                report(TerminalLauncher.runSimulatorErase(devices.filter { ids.contains($0.id) }, staging: staging))
            }
        case .runtimes:
            Button(String(localized: "在终端中检查")) {
                report(TerminalLauncher.runSimulatorRuntimeCheck(staging: staging), rescan: false)
            }
        }
        Button(String(localized: "取消"), role: .cancel) {}
    }

    private func report(_ outcome: TerminalLauncher.Outcome, rescan: Bool = true) {
        switch outcome {
        case .ranInTerminal:
            model?.note = rescan
                ? String(localized: "已在「终端」中运行。回到 Tidy Mac 时会重新检查；命令还没跑完的话，等它结束后点「重新检查」。")
                : String(localized: "已在「终端」中打开。按提示逐个回答，直接回车就是不删。")
            if rescan { model?.rescanState.arm() }
        case .copiedAndOpenedTerminal:
            model?.note = rescan
                ? String(localized: "没能控制「终端」：命令已复制，在打开的终端窗口里粘贴并按回车。回到 Tidy Mac 时会重新检查；命令还没跑完的话，等它结束后点「重新检查」。")
                : String(localized: "没能控制「终端」：命令已复制，在打开的终端窗口里粘贴并按回车，再按提示逐个回答。")
            if rescan { model?.rescanState.arm() }
        case .refused:
            model?.note = nil
        }
    }

    /// 确认之后动手：正在检查时什么都不做，但要说出来（不能点了没反应），勾选保留。
    private func runClean(_ action: () async -> Bool?) async {
        if await action() == true {
            busyNotice = nil
        } else if model?.isScanning == true || model?.isCleaning == true {
            busyNotice = CleanupBusyNotice.text
        }
    }
}
