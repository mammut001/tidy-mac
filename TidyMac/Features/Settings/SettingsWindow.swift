import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SettingsWindow: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general, preferences, privacy
        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: String(localized: "通用", comment: "settings tab title")
            case .preferences: String(localized: "偏好规则", comment: "settings tab title")
            case .privacy: String(localized: "数据与隐私", comment: "settings tab title")
            }
        }

        var systemImage: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .preferences: "line.3.horizontal.decrease.circle"
            case .privacy: "lock.shield"
            }
        }

        var subtitle: String {
            switch self {
            case .general: String(localized: "选择整理目录，按你的节奏运行。")
            case .preferences: String(localized: "让相同类型的文件，每次都去对的地方。")
            case .privacy: String(localized: "文件与分类留在本机，你始终拥有控制权。")
            }
        }

        var tint: Color {
            switch self {
            case .general: TidyPalette.accent
            case .preferences: TidyPalette.sky
            case .privacy: TidyPalette.lavender
            }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(DevCleanupModel.self) private var devCleanup
    @State private var selectedTab: Tab
    @State private var newExtension = ""
    @State private var newCategoryID = FileKind.documents.categoryID
    @State private var showingClearCacheConfirmation = false
    @State private var showingRemoveGrantConfirmation = false
    @State private var showingRevokeHomeConfirmation = false

    init(initialTab: Tab = .general) {
        _selectedTab = State(initialValue: initialTab)
    }

    /// 等待时间的可选项；如果当前值（例如旧设置里的 12 小时）不在预设里，也要显示出来。
    private var delayChoices: [Int] {
        let current = model.settings.autoSortDelayMinutes
        let choices = AppSettings.delayChoices
        return choices.contains(current) ? choices : (choices + [current]).sorted()
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    TidyIconTile(systemImage: "tray.and.arrow.down.fill", size: 32)
                    Text("Tidy Mac")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                }
                .padding(18)
                List {
                    ForEach(Tab.allCases) { tab in
                        TidySidebarRow(title: tab.title, systemImage: tab.systemImage, tint: tab.tint, isSelected: selectedTab == tab) {
                            selectedTab = tab
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                Label("本机文件整理", systemImage: "lock.shield")
                    .font(.caption2)
                    .foregroundStyle(TidyPalette.textTertiary)
                    .padding(18)
            }
            .frame(width: 180)
            .tidySidebar()
            Divider()
            VStack(spacing: 0) {
                TidyPageHeader(title: selectedTab.title, subtitle: selectedTab.subtitle, systemImage: selectedTab.systemImage, tint: selectedTab.tint)
                Divider()
                Group {
                    switch selectedTab {
                    case .general: generalTab
                    case .preferences: preferencesTab
                    case .privacy: privacyTab
                    }
                }
                .id(selectedTab)
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 0) {
                    if let banner = model.banner {
                        Divider()
                        BannerView(banner: banner) { model.banner = nil }
                    }
                }
                .tidyAnimation(value: model.banner)
            }
        }
        .frame(minWidth: 760, idealWidth: 760, minHeight: 600, idealHeight: 600)
        .tidyAppearance()
        .task {
            model.refreshLoginItemStatus()
            await model.refreshClassifierAvailability()
            await model.refreshNotificationPermission()
        }
    }

    // MARK: 通用

    private var generalTab: some View {
        Form {
            Section("自动整理") {
                Toggle("新下载的文件自动分类", isOn: Binding(
                    get: { model.isAutoSortActive },
                    set: { value in
                        if value {
                            // 开启前先给你看「现在会移动什么」，同意后才真正开启；
                            // 取消时开关会自动回到关闭（它读的是模型里的真实状态）。
                            Task { await AutoSortConsent.requestEnable(for: model) }
                        } else {
                            Task { await model.setAutoSortEnabled(false) }
                        }
                    }
                ))

                Text("按文件类型移入「文档」「软件」「图片」「音视频」「压缩包」文件夹，疑似私钥、密码导出、证件、签证和出入境材料（含行程单、录取通知、在职证明）、银行与税务记录、医疗记录移入「安全箱」。只移动不删除，认不出的留在原地等你判断；重名时在文件名后加「 (2)」，不会覆盖。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("「安全箱」只是把它们单独放进一个文件夹，方便找到、避免混在普通文档里；并没有加密，也没有额外的访问限制。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("等待时间", selection: Binding(
                    get: { model.settings.autoSortDelayMinutes },
                    set: { value in Task { await model.setAutoSortDelay(minutes: value) } }
                )) {
                    ForEach(delayChoices, id: \.self) { minutes in
                        Text(AppSettings.delayText(minutes: minutes)).tag(minutes)
                    }
                }
                Text("文件最后修改、且进入目录都超过这个时间才会被整理，避免移动你正在使用的内容。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.isAutoSortActive {
                    let preview = model.autoSortPreview
                    if preview.waitingCount > 0, let next = preview.nextEligibleAt {
                        Text("还有 \(preview.waitingCount) 个文件在等，最早 \(MenuBarPanel.dueText(next)) 到点。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if preview.heldBackCount > 0 {
                        Text("\(preview.heldBackCount) 个文件认不出类型或已被你保留，不会自动整理。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let summary = model.lastAutoSortSummary {
                    let detail = summary.byKind
                        .sorted { $0.value > $1.value }
                        .map { "\($0.key) \($0.value)" }
                        .joined(separator: String(localized: "、", comment: "list separator"))
                    Text("上次整理：\(summary.movedCount) 个文件（\(detail)）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("目录") {
                if let grant = model.grant {
                    LabeledContent("当前目录") {
                        Text(grant.displayPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Text("分类文件夹沿用此目录原有的命名。更改界面语言时，现有文件夹和归档位置保持不变。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if grant.status != .active {
                        Label("授权已失效，需要重新选择目录", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .font(.caption)
                    }
                    HStack(spacing: 12) {
                        Button("更换整理目录…") { DirectoryPicker.present(for: model) }
                            .disabled(model.isScanning || model.isExecuting)
                        Button("在 Finder 中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([
                                URL(fileURLWithPath: grant.displayPath)
                            ])
                        }
                    }
                    Button("移除这个目录的授权…", role: .destructive) {
                        showingRemoveGrantConfirmation = true
                    }
                    .disabled(model.isExecuting)
                } else {
                    Text("尚未授权任何目录")
                        .foregroundStyle(.secondary)
                    Button("选择整理目录…") { DirectoryPicker.present(for: model) }
                }

                if devCleanup.hasHomeAccess {
                    LabeledContent("个人文件夹") {
                        Text("已授权")
                            .foregroundStyle(.secondary)
                    }
                    Text("已授权个人文件夹，整理选目录和空间清理共用这一份授权。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("移除个人文件夹授权…", role: .destructive) {
                        showingRevokeHomeConfirmation = true
                    }
                    .disabled(devCleanup.isCleaning)
                } else {
                    LabeledContent("个人文件夹") {
                        Button("授权个人文件夹…") {
                            Task { await devCleanup.grantHome() }
                        }
                    }
                    Text("授权一次个人文件夹，里面的目录以后可以直接在应用里选，清理页也共用这份授权。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            InterfaceLanguageSection()

            Section("运行") {
                Toggle("暂停新的扫描与提醒", isOn: Binding(
                    get: { model.settings.isPaused },
                    set: { value in Task { await model.setPaused(value) } }
                ))
                Text("暂停后不扫描、不监视目录变化、不提醒。已有建议和记录保持不变。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("登录时启动", isOn: Binding(
                    get: { model.settings.launchAtLoginEnabled },
                    set: { value in Task { await model.setLaunchAtLogin(value) } }
                ))
                Text("登录后在菜单栏常驻，按「自动整理」的设置处理新下载。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("整理后用动画显示文件去向", isOn: Binding(
                    get: { model.settings.showMoveToast },
                    set: { value in model.updateSettings { $0.showMoveToast = value } }
                ))
                Text("每次整理搬动了文件，在屏幕右上角演示它们从哪来、去了哪个文件夹，点一下就在 Finder 中选中。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("每周摘要提醒", isOn: Binding(
                    get: { model.settings.notificationsEnabled },
                    set: { value in Task { await model.setNotificationsEnabled(value) } }
                ))
                Text("最多每周一次，只在出现新的可操作建议时提醒。通知不含文件名。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.settings.notificationsEnabled && model.notificationsDeniedBySystem {
                    Label {
                        Text("系统未允许通知，可在系统设置中开启")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    Button("打开系统设置…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
            }

            Section("时间设置") {
                LabeledContent("这次保留", value: String(localized: "\(model.thresholds.keepSuppressionDays) 天", comment: "number of days"))
                LabeledContent("稍后提醒预设", value: model.thresholds.snoozePresets.map { String(localized: "\($0) 天", comment: "number of days") }.joined(separator: String(localized: "、", comment: "list separator")))
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            String(localized: "移除「\(model.rootDisplayName)」的授权？"),
            isPresented: $showingRemoveGrantConfirmation,
            titleVisibility: .visible
        ) {
            Button("移除授权", role: .destructive) {
                Task { await model.removeGrant() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            if devCleanup.hasHomeAccess {
                Text("扫描、监视和自动整理都会停止（下次授权时会重新询问）；如果正在执行整理，会先停下。你的文件不会被移动或删除。整理记录和恢复入口会先隐藏，但不会丢失；重新选择同一个目录后会再次显示。这个目录如果在个人文件夹里，应用仍然能访问；可以在下面移除个人文件夹的授权。")
            } else {
                Text("扫描、监视和自动整理都会停止（下次授权时会重新询问）；如果正在执行整理，会先停下。你的文件不会被移动或删除。整理记录和恢复入口会先隐藏，但不会丢失；重新选择同一个目录后会再次显示。")
            }
        }
        .confirmationDialog(
            "移除个人文件夹的授权？",
            isPresented: $showingRevokeHomeConfirmation,
            titleVisibility: .visible
        ) {
            Button("移除授权", role: .destructive) {
                if !devCleanup.revokeHome() {
                    model.banner = AppModel.Banner(
                        level: .warning,
                        text: String(localized: "正在进行清理，请完成后再移除个人文件夹授权。")
                    )
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清理页会停止读取个人文件夹，单独选过的整理目录不受影响，你的文件不会被移动或删除。")
        }
    }

    // MARK: 偏好

    private var preferencesTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 以前写「不会自动移动文件」，但开着自动整理时，指向「文档」「图片」等类别的偏好
            // 确实决定了自动整理的去向（用户说了算，优先于扩展名）。如实说明。
            Text("偏好决定整理建议的类别；开着自动整理时，指向「文档」「软件」「图片」「音视频」「压缩包」的偏好也决定自动整理把文件放到哪里。偏好优先于「安全箱」判断：符合偏好的文件即使看起来像证件、私钥或密码导出，也会放到你指定的类别，不再进入「安全箱」。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 8)

            List {
                if model.preferenceRules.isEmpty {
                    ContentUnavailableView(
                        "还没有偏好规则",
                        systemImage: "line.3.horizontal.decrease.circle",
                        description: Text("在下方添加扩展名和去向，例如 pdf → 文档。")
                    )
                    .frame(maxWidth: .infinity)
                } else {
                    ForEach(model.preferenceRules) { rule in
                        PreferenceRuleRow(
                            rule: rule,
                            onToggle: { enabled in
                                Task { await model.setPreferenceRuleEnabled(id: rule.id, enabled: enabled) }
                            },
                            onDelete: {
                                Task { await model.deletePreferenceRule(id: rule.id) }
                            }
                        )
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)

            Divider()

            HStack(spacing: 8) {
                TextField("扩展名，例如 pdf", text: $newExtension)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 130)
                    .onSubmit { submitNewRule() }

                Picker("归档到", selection: $newCategoryID) {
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
                .accessibilityLabel("新偏好规则的归档类别")
                .frame(width: 120)

                Button("添加规则") { submitNewRule() }
                    .buttonStyle(.borderedProminent)
                    .disabled(normalizedExtensionInput.isEmpty || extensionInputIssue != nil)
            }
            .padding(16)
            .background(.bar)

            // 匹配只看扩展名最后一段：「*.pdf」「tar.gz」这样存下去永远不会命中，得当场说清楚。
            if let issue = extensionInputIssue, !newExtension.isEmpty {
                Text(issue)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
    }

    /// 规范化后的扩展名：去掉首尾空白与点，也去掉开头的 `*`（用户习惯写「*.pdf」）。
    private var normalizedExtensionInput: String {
        PreferenceRuleInput.normalized(newExtension)
    }

    /// 输入不能当成单个扩展名时给出说明；可以添加时为 nil。
    private var extensionInputIssue: String? {
        guard !newExtension.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return PreferenceRuleInput.extensionIssue(normalizedExtensionInput)
    }

    private func submitNewRule() {
        let ext = normalizedExtensionInput
        guard !ext.isEmpty, PreferenceRuleInput.extensionIssue(ext) == nil else { return }
        Task {
            await model.addPreferenceRule(
                condition: .fileExtension(ext),
                categoryID: newCategoryID
            )
            newExtension = ""
        }
    }

    // MARK: 隐私

    private var privacyTab: some View {
        Form {
            Section("本地内容分析") {
                Toggle("用本机 AI 分析文档内容，提供归档建议", isOn: Binding(
                    get: { model.settings.contentAnalysisEnabled },
                    set: { value in
                        Task { await model.setContentAnalysisEnabled(value) }
                    }
                ))

                Text("仅在已授权的目录内按需读取 txt、md、文字型 PDF、Word（doc／docx）、RTF、OpenDocument（odt）和 Pages 文稿的文字。内容不上传，也不联网。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // 模型状态：不可用时说明原因，但基础整理仍然可用。
                switch model.classifierStatus {
                case .disabled:
                    Label("内容分析已关闭，当前使用规则判断", systemImage: "circle.dashed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case let .unavailable(reason):
                    VStack(alignment: .leading, spacing: 6) {
                        Label(reason, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Button("重新检查") {
                            Task { await model.retryContentAnalysis() }
                        }
                        .controlSize(.small)
                    }
                case .available:
                    Label("本地模型可用", systemImage: "checkmark.seal")
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                if case let .running(done, total) = model.analysisState {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在分析 \(done)/\(total)")
                            .font(.caption)
                        Button("取消") { model.cancelAnalysis() }
                            .controlSize(.small)
                    }
                }
                if case let .blocked(reason) = model.analysisState {
                    Text(reason.localizedDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("本机数据") {
                Text("文件索引、建议和操作记录都保存在这台 Mac 上，不上传任何内容。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button("清除建议缓存…") {
                    showingClearCacheConfirmation = true
                }
                Text("只清除建议缓存，保留你的保留／忽略选择、操作记录和找回入口。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            UpdateSettingsSection()

            Section("关于") {
                LabeledContent("版本", value: UpdateController.shared.formattedCurrentVersion)
                LabeledContent("最低系统", value: "macOS 26.0")
                Text("本地 AI、通知和登录项的可用性取决于系统状态。未就绪时仍可手动归档。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "清除建议缓存？",
            isPresented: $showingClearCacheConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除建议缓存", role: .destructive) {
                Task { await model.clearSuggestionCache() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会重新扫描后才能再次看到建议。你的文件不会被改动，保留／忽略的选择也会保留。")
        }
    }
}

private struct PreferenceRuleRow: View {
    let rule: PreferenceRule
    let onToggle: (Bool) -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack {
            Toggle("", isOn: Binding(
                get: { rule.isEnabled },
                set: { onToggle($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .accessibilityLabel("启用偏好：\(rule.condition.localizedDescription)")

            VStack(alignment: .leading, spacing: 2) {
                Text(rule.condition.localizedDescription)
                    .font(.callout)
                Text(targetDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                onDelete()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("删除偏好：\(rule.condition.localizedDescription)")
        }
        .padding(.vertical, 8)
    }

    private var targetDescription: String {
        let name = ArchiveCategories.displayName(for: rule.targetCategoryID)
        if FileKind.from(categoryID: rule.targetCategoryID)?.isAutoMovable == true {
            return String(localized: "归档到「\(name)」（同时用于自动整理）")
        }
        return String(localized: "归档到「\(name)」")
    }
}

/// 偏好规则的扩展名输入规则。
///
/// 匹配只看 `NSString.pathExtension`（最后一段），所以「*.pdf」「tar.gz」「pdf, docx」
/// 存下去永远不会命中。宁可当场拒绝并说明，也不让一条看似生效的规则一直不起作用。
enum PreferenceRuleInput {
    /// 规范化输入：去掉首尾空白与点，也去掉开头的 `*`（用户习惯写「*.pdf」）。
    static func normalized(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("*") { text.removeFirst() }
        return text
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
    }

    /// 不能当单个扩展名时的说明；可以添加时为 nil。
    static func extensionIssue(_ normalized: String) -> String? {
        guard !normalized.isEmpty else { return nil }
        if normalized.contains(where: { $0 == "." || $0 == "*" || $0 == "/" || $0 == "," || $0.isWhitespace }) {
            return String(localized: "只填一个扩展名，例如 pdf；.tar.gz 请填 gz。")
        }
        return nil
    }
}

/// 「更新」一节：与 Kanjo 相同的 Sparkle 应用内更新。没有启用更新（本地试用包）时说明原因。
private struct UpdateSettingsSection: View {
    @ObservedObject private var updates = UpdateController.shared

    var body: some View {
        Section("更新") {
            if UpdateGate.installLocationIssue(bundleURL: Bundle.main.bundleURL) != nil {
                Label("Tidy Mac 正在临时位置或只读磁盘映像中运行，应用内更新已停用。请将它移到「应用程序」后重新打开。", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if updates.isActive {
                Toggle("自动检查更新", isOn: $updates.automaticallyChecksForUpdates)
                Toggle("自动下载并安装更新", isOn: $updates.automaticallyDownloadsUpdates)
                    .disabled(!updates.automaticallyChecksForUpdates)
                Text(UpdateFormatting.autoCheckDescription(
                    checksAutomatically: updates.automaticallyChecksForUpdates,
                    downloadsAutomatically: updates.automaticallyDownloadsUpdates
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let staged = updates.stagedUpdateVersion {
                    // 关掉自动下载并安装后，关窗口不会再装：文案要跟着变，不能还承诺空闲时安装。
                    Text(UpdateFormatting.stagedUpdateDescription(version: staged,
                                                                 autoInstall: updates.automaticallyDownloadsUpdates))
                        .font(.caption)
                        .foregroundStyle(.tint)
                }
                LabeledContent("上次成功检查", value: updates.formattedLastSuccessDate)
                if let failure = updates.health.lastFailure {
                    let when = UpdateFormatting.lastCheckDescription(date: failure.date)
                    Text("上次检查失败：\(failure.message)（\(when)）")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("立即检查更新…") { updates.checkForUpdates() }
                        .disabled(!updates.canCheckForUpdates || updates.isChecking)
                    if updates.isChecking {
                        ProgressView().controlSize(.small)
                    }
                }
            } else {
                Text("这是本机构建的试用版，没有带发布签名公钥，应用内更新未启用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// 界面语言：跟随系统，或为 Tidy Mac 单独指定。重新启动后生效。
private struct InterfaceLanguageSection: View {
    @State private var selection = InterfaceLanguage.current()

    var body: some View {
        Section("界面语言") {
            Picker("语言", selection: $selection) {
                ForEach(InterfaceLanguage.allCases) { language in
                    Text(verbatim: language.nativeName).tag(language)
                }
            }
            .onChange(of: selection) { _, value in InterfaceLanguage.select(value) }

            // 和「本次启动实际生效的语言」比，而不是和视图里的 @State 比：
            // 切到别的设置页再回来时这个视图会重建，用 @State 记的基准会被新选择覆盖，
            // 提示和「立即重新启动」就消失了（界面其实还是旧语言）。
            if selection != InterfaceLanguage.launched {
                HStack {
                    Text("重新启动 Tidy Mac 后生效。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("立即重新启动") { InterfaceLanguage.relaunch() }
                        .controlSize(.small)
                }
            } else {
                Text("磁盘上已有的分类文件夹名不会随界面语言改变。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
