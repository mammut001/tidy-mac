import AppKit
import SwiftUI

/// 清理里的「模拟器」：每台模拟器占多少、多久没用；勾选后在终端里用 `xcrun simctl delete` 真的删掉。
struct SimulatorsView: View {
    @Environment(CleanupOverviewModel.self) private var overview
    @State private var chosen: Set<String>?
    @State private var clonesChosen: Bool?
    @State private var confirming = false
    @State private var note: String?
    @State private var rescanOnActivate = false

    private var model: SimulatorsModel? { overview.simulators }
    private var devices: [SimulatorDevice] { model?.devices ?? [] }
    private var clones: SimulatorTestClones { model?.testClones ?? .empty }
    private var selectable: Set<String> { Set(devices.filter { !$0.isBooted }.map(\.id)) }
    /// 默认零选中：规则只给建议，删什么由你勾。点「全选建议项」才按规则勾上。
    private var selection: Set<String> {
        get { (chosen ?? []).intersection(selectable) }
        nonmutating set { chosen = newValue }
    }
    private var includeClones: Bool {
        get { !clones.anyBooted && clones.size > 0 && (clonesChosen ?? false) }
        nonmutating set { clonesChosen = newValue }
    }
    private var selectedDevices: [SimulatorDevice] { devices.filter { selection.contains($0.id) } }
    private var selectedSize: Int64 {
        selectedDevices.reduce(0) { $0 + $1.size } + (includeClones ? clones.size : 0)
    }
    private var selectedCount: Int { selectedDevices.count + (includeClones ? 1 : 0) }

    var body: some View {
        VStack(spacing: 0) {
            if !overview.dev.hasHomeAccess {
                HomeAccessPrompt()
            } else if let model, model.isScanning && devices.isEmpty && clones.count == 0 {
                ScanningPlaceholder(text: String(localized: "正在检查模拟器…"))
            } else if devices.isEmpty && clones.count == 0 {
                ContentUnavailableView(String(localized: "没有找到模拟器"), systemImage: "iphone",
                                       description: Text("会在 ~/Library/Developer 里找 Xcode 的模拟器和测试副本。"))
                    .frame(maxHeight: .infinity)
            } else {
                List {
                    if let note {
                        Label(note, systemImage: "terminal").font(.callout).foregroundStyle(.tint)
                    }
                    if clones.count > 0 { clonesSection }
                    Section {
                        ForEach(devices) { row($0) }
                    } header: {
                        Text("两周没用过的是建议项。删除用 Apple 的 xcrun simctl delete，设备里装的 App 和数据会一起删掉，不经过废纸篓；需要时可以在 Xcode 里重新添加同款设备。开着的设备不能选。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
            Divider()
            HStack(spacing: 10) {
                Text(selectedCount == 0
                     ? String(localized: "未选择")
                     : String(localized: "已选择 \(selectedCount) 项 · \(FileInspection.formatBytes(selectedSize))"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "全选建议项")) {
                    selection = Set(devices.filter { $0.isPreselected(now: Date()) }.map(\.id))
                    clonesChosen = true
                }
                .disabled(model?.isScanning ?? true || !overview.dev.hasHomeAccess)
                Button(String(localized: "重新检查")) { Task { await model?.scan() } }
                    .disabled(model?.isScanning ?? true || !overview.dev.hasHomeAccess)
                Button(String(localized: "在终端中删除…")) { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedCount == 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .task {
            if overview.dev.hasHomeAccess, let model, model.scannedAt == .distantPast { await model.scan() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard rescanOnActivate else { return }
            rescanOnActivate = false
            chosen = nil
            clonesChosen = nil
            Task { await model?.scan() }
        }
        .confirmationDialog(String(localized: "在「终端」里删除 \(selectedCount) 项，腾出 \(FileInspection.formatBytes(selectedSize))？"),
                            isPresented: $confirming, titleVisibility: .visible) {
            Button(String(localized: "在终端中运行"), role: .destructive) { run() }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text("模拟器连同里面装的 App 和数据会被直接删除，不经过废纸篓。删除前会再核对一遍：开着的模拟器、正在跑的测试都会跳过。")
        }
    }

    private var clonesSection: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Toggle(isOn: Binding(get: { includeClones }, set: { includeClones = $0 })) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(clones.anyBooted)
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
        }
    }

    private func row(_ device: SimulatorDevice) -> some View {
        HStack(alignment: .top, spacing: 10) {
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
            .disabled(device.isBooted)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(device.isOrphan ? String(localized: "残留的模拟器文件夹") : device.name)
                        .font(.callout.weight(.medium))
                    if !device.runtime.isEmpty {
                        Text(verbatim: device.runtime)
                            .font(.caption)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                }
                Text(Self.detail(device))
                    .font(.caption)
                    .foregroundStyle(device.isBooted ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(FileInspection.formatBytes(device.size))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .opacity(device.isBooted ? 0.6 : 1)
    }

    static func detail(_ device: SimulatorDevice) -> String {
        if device.isBooted { return String(localized: "正开着，不能选") }
        if device.isOrphan { return String(localized: "模拟器服务已经不认它了，只剩文件夹") }
        guard let last = device.lastUsedAt else { return String(localized: "从没用过") }
        return String(localized: "上次使用 \(last.formatted(.relative(presentation: .named)))")
    }

    private func run() {
        switch TerminalLauncher.runSimulatorCleanup(selectedDevices, includeTestClones: includeClones) {
        case .ranInTerminal:
            note = String(localized: "已在「终端」中运行。命令结束后回到 Tidy Mac，会自动重新检查。")
            rescanOnActivate = true
        case .copiedAndOpenedTerminal:
            note = String(localized: "没能控制「终端」：命令已复制，在打开的终端窗口里粘贴并按回车。完成后回到这里会自动重新检查。")
            rescanOnActivate = true
        case .refused:
            note = nil
        }
    }
}
