import SwiftUI
import UniformTypeIdentifiers

struct SettingsWindow: View {
    @Environment(AppModel.self) private var model
    @State private var newExtension = ""
    @State private var newCategoryID = ArchiveCategories.receipts.id
    @State private var showingClearCacheConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            if let banner = model.banner {
                BannerView(banner: banner) { model.banner = nil }
            }
            TabView {
            generalTab
                .tabItem { Label("通用", systemImage: "gearshape") }
            preferencesTab
                .tabItem { Label("偏好规则", systemImage: "list.bullet.rectangle") }
            privacyTab
                .tabItem { Label("数据与隐私", systemImage: "lock.shield") }
            }
        }
        .frame(width: 560, height: 480)
        .task { await model.refreshClassifierAvailability() }
    }

    // MARK: 通用

    private var generalTab: some View {
        Form {
            Section("目录") {
                if let grant = model.grant {
                    LabeledContent("当前目录") {
                        Text(grant.displayPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    if grant.status != .active {
                        Label("授权已失效，需要重新选择目录", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .font(.caption)
                    }
                    Button("更换整理目录…") { DirectoryPicker.present(for: model) }
                        .disabled(model.isScanning || model.isExecuting)
                    Button("移除这个目录的授权", role: .destructive) {
                        Task { await model.removeGrant() }
                    }
                } else {
                    Text("尚未授权任何目录")
                        .foregroundStyle(.secondary)
                    Button("选择整理目录…") { DirectoryPicker.present(for: model) }
                }
            }

            Section("自动整理") {
                Toggle("新下载的文件自动分类", isOn: Binding(
                    get: { model.settings.autoSortEnabled },
                    set: { value in Task { await model.setAutoSortEnabled(value) } }
                ))

                Text("按文件类型移入「文档」「软件」「图片」「音视频」「压缩包」文件夹，含私钥、证件、签证等敏感特征的移入「安全箱」。只移动不删除，认不出的留在原地等你判断。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabeledContent("等待时间", value: "\(model.settings.autoSortDelayHours) 小时后整理")
                Text("刚下载的文件先留在原地，避免移动你正在使用的内容。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let summary = model.lastAutoSortSummary {
                    let detail = summary.byKind
                        .sorted { $0.value > $1.value }
                        .map { "\($0.key) \($0.value)" }
                        .joined(separator: "、")
                    Text("上次整理：\(summary.movedCount) 个文件（\(detail)）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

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

                Toggle("每周摘要提醒", isOn: Binding(
                    get: { model.settings.notificationsEnabled },
                    set: { value in Task { await model.setNotificationsEnabled(value) } }
                ))
                Text("最多每周一次，只在出现新的可操作建议时提醒。通知不含文件名。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("时间设置") {
                LabeledContent("这次保留", value: "\(model.thresholds.keepSuppressionDays) 天")
                LabeledContent("新文件缓冲", value: "\(model.thresholds.newFileBufferDays) 天")
                LabeledContent("稍后提醒预设", value: model.thresholds.snoozePresets.map { "\($0) 天" }.joined(separator: "、"))
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 偏好

    private var preferencesTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("偏好只用来生成待确认的建议，不会自动移动文件。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 8)

            List {
                if model.preferenceRules.isEmpty {
                    Text("还没有偏好规则")
                        .foregroundStyle(.secondary)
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

            Divider()

            HStack(spacing: 8) {
                TextField("扩展名，例如 pdf", text: $newExtension)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 130)

                Picker("归档到", selection: $newCategoryID) {
                    ForEach(ArchiveCategories.all) { category in
                        Text(category.displayName).tag(category.id)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("新偏好规则的归档类别")
                .frame(width: 110)

                Button("添加规则") {
                    let ext = newExtension
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        .lowercased()
                    guard !ext.isEmpty else { return }
                    Task {
                        await model.addPreferenceRule(
                            condition: .fileExtension(ext),
                            categoryID: newCategoryID
                        )
                        newExtension = ""
                    }
                }
                .disabled(newExtension.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(12)
        }
    }

    // MARK: 隐私

    private var privacyTab: some View {
        Form {
            Section("本地内容分析") {
                Toggle("用本机 AI 分析文本与 PDF，提供归档建议", isOn: Binding(
                    get: { model.settings.contentAnalysisEnabled },
                    set: { value in
                        Task { await model.setContentAnalysisEnabled(value) }
                    }
                ))

                Text("仅在已授权的目录内按需读取支持的 txt／md／文字型 PDF。内容不上传，也不联网。")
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
                Text("只清除建议与决策，保留操作记录和找回入口。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("关于") {
                LabeledContent("版本", value: "0.1.0（本机试用）")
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
            Text("会重新扫描后才能再次看到建议。你的文件不会被改动。")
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
            .labelsHidden()
            .accessibilityLabel("启用偏好：\(rule.condition.localizedDescription)")

            VStack(alignment: .leading, spacing: 2) {
                Text(rule.condition.localizedDescription)
                    .font(.callout)
                Text("归档到「\(ArchiveCategories.category(id: rule.targetCategoryID)?.displayName ?? rule.targetCategoryID)」")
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
        .padding(.vertical, 2)
    }
}
