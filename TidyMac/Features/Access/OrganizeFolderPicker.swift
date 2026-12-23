import AppKit
import Foundation
import Observation
import SwiftUI

/// 个人文件夹内的整理目录候选与边界规则。
enum OrganizeFolderRules {
    /// 排在最前面的常用文件夹（按此顺序，存在才列）。
    static let preferredFolderNames = ["Downloads", "Desktop", "Documents"] // l10n:data
    /// 顶层排除位置（不区分大小写）。
    static let excludedTopLevelNames: Set<String> = ["library", "applications", "public"] // l10n:data

    struct Candidate: Identifiable, Equatable, Sendable {
        let url: URL
        let displayName: String
        let isPreferred: Bool

        var id: String { url.standardizedFileURL.path }
    }

    /// 仅读取个人文件夹顶层一层和每一项自身的属性，绝不进入候选文件夹内部读取。
    static func candidates(inHome home: URL) -> [Candidate] {
        let resolvedHome = home.standardizedFileURL.resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isPackageKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: resolvedHome,
            includingPropertiesForKeys: keys,
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return []
        }

        let preferredIndex = Dictionary(
            uniqueKeysWithValues: preferredFolderNames.enumerated().map { ($0.element.lowercased(), $0.offset) }
        )

        var preferred: [(order: Int, candidate: Candidate)] = []
        var others: [Candidate] = []
        var seen = Set<String>()

        for entry in entries {
            guard let validated = validatedFolderInsideHome(entry, home: resolvedHome) else { continue }
            let key = validated.path
            guard seen.insert(key).inserted else { continue }
            let name = validated.lastPathComponent
            let displayName = FileManager.default.displayName(atPath: validated.path)
            let finalName = displayName.isEmpty ? name : displayName
            if let order = preferredIndex[name.lowercased()] {
                preferred.append((order, Candidate(url: validated, displayName: finalName, isPreferred: true)))
            } else {
                others.append(Candidate(url: validated, displayName: finalName, isPreferred: false))
            }
        }

        preferred.sort { $0.order < $1.order }
        others.sort {
            let cmp = $0.displayName.localizedStandardCompare($1.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
        return preferred.map(\.candidate) + others
    }

    /// 校验 `url` 是否严格位于 `home` 之内、路径上无 `..` 与符号链接、不是隐藏项或包、
    /// 且顶层不在排除列表中。通过后返回规范化后的实际目录 URL。
    static func validatedFolderInsideHome(_ url: URL, home: URL) -> URL? {
        // 先拒绝任何包含 ".." 的原始路径，避免 standardizedFileURL 把它消掉。
        if rawPathContainsParentReference(url) { return nil }

        let resolvedHome = home.standardizedFileURL.resolvingSymlinksInPath()
        let homeComps = alignSystemPrefix(home.standardizedFileURL.pathComponents)
        let resolvedHomeComps = alignSystemPrefix(resolvedHome.pathComponents)
        let urlComps = alignSystemPrefix(url.standardizedFileURL.pathComponents)

        let relativeComps: [String]
        if urlComps.count > homeComps.count, Array(urlComps.prefix(homeComps.count)) == homeComps {
            relativeComps = Array(urlComps.dropFirst(homeComps.count))
        } else if urlComps.count > resolvedHomeComps.count,
                  Array(urlComps.prefix(resolvedHomeComps.count)) == resolvedHomeComps {
            relativeComps = Array(urlComps.dropFirst(resolvedHomeComps.count))
        } else {
            return nil
        }

        guard !relativeComps.isEmpty else { return nil }
        guard !excludedTopLevelNames.contains(relativeComps[0].lowercased()) else { return nil }

        var current = resolvedHome
        for component in relativeComps {
            guard !component.isEmpty, component != ".", component != "..", component != "/" else { return nil }
            // 点开头（含 ~/.Trash）一律排除。
            if component.hasPrefix(".") { return nil }
            current = current.appendingPathComponent(component, isDirectory: true)
            // 使用 lstat 检查：符号链接、不存在、非目录一律拒绝。
            guard (try? FileInspection.fileType(at: current)) == .directory else { return nil }
            // 带隐藏标记或 ~$ 前缀的文件夹排除。
            if FileInspection.isHidden(at: current) { return nil }
            // 包（如 .app）排除。
            if FileInspection.isPackage(at: current) { return nil }
        }
        return current
    }

    /// 比较两个绝对路径是否指向同一位置（仅对齐 macOS 的 /var 与 /tmp 系统前缀）。
    static func normalizedPathForComparison(_ path: String) -> String {
        let comps = alignSystemPrefix(URL(fileURLWithPath: path).standardizedFileURL.pathComponents)
        guard !comps.isEmpty else { return path }
        var result = comps[0] == "/" ? "" : comps[0]
        for component in comps.dropFirst() {
            if component == "/" { continue }
            result += "/" + component
        }
        return result.isEmpty ? "/" : result
    }

    private static func rawPathContainsParentReference(_ url: URL) -> Bool {
        if url.pathComponents.contains("..") { return true }
        return url.path.split(separator: "/").contains("..")
    }

    /// macOS 上 /var 与 /tmp 是指向 /private/var 与 /private/tmp 的系统符号链接；
    /// 只对齐这一层前缀，个人文件夹以下的每一层仍由 lstat 严格检查。
    private static func alignSystemPrefix(_ comps: [String]) -> [String] {
        if comps.count >= 2, comps[0] == "/", comps[1] == "var" || comps[1] == "tmp" {
            return ["/", "private"] + comps.dropFirst()
        }
        return comps
    }
}

/// 目录选择窗口的状态模型（可在测试里直接驱动，不依赖弹出系统窗口）。
@MainActor
@Observable
final class OrganizeFolderPickerModel {
    enum Phase: Equatable {
        case needsHomeAccess
        case choosingFolder
    }

    private(set) var phase: Phase = .needsHomeAccess
    private(set) var candidates: [OrganizeFolderRules.Candidate] = []
    /// 默认不选中任何一项（防误触）。
    var selectedURL: URL?
    private(set) var isProcessing = false
    var errorMessage: String?
    let currentGrantPath: String?

    @ObservationIgnored private let homeAccess: any DevRootAccessing
    @ObservationIgnored private let requestHome: @MainActor () async -> Bool
    @ObservationIgnored private let authorizeFolder: @MainActor (URL) async -> Bool
    @ObservationIgnored private let isBusy: @MainActor () -> Bool
    @ObservationIgnored private let consentText: @MainActor (URL) -> String
    @ObservationIgnored private let onAuthorized: @MainActor () -> Void
    @ObservationIgnored private let onFallbackToSystemPanel: @MainActor (String?) -> Void
    @ObservationIgnored private let onClose: @MainActor () -> Void

    init(
        homeAccess: any DevRootAccessing,
        currentGrantPath: String?,
        requestHome: @escaping @MainActor () async -> Bool,
        authorizeFolder: @escaping @MainActor (URL) async -> Bool,
        isBusy: @escaping @MainActor () -> Bool,
        consentText: @escaping @MainActor (URL) -> String,
        onAuthorized: @escaping @MainActor () -> Void = {},
        onFallbackToSystemPanel: @escaping @MainActor (String?) -> Void = { _ in },
        onClose: @escaping @MainActor () -> Void = {}
    ) {
        self.homeAccess = homeAccess
        self.currentGrantPath = currentGrantPath
        self.requestHome = requestHome
        self.authorizeFolder = authorizeFolder
        self.isBusy = isBusy
        self.consentText = consentText
        self.onAuthorized = onAuthorized
        self.onFallbackToSystemPanel = onFallbackToSystemPanel
        self.onClose = onClose
        refresh()
    }

    /// 每次都通过 `beginHome()` 实际打开一次再立刻关闭，不依赖可能过时的缓存值。
    func refresh() {
        guard let session = homeAccess.beginHome() else {
            phase = .needsHomeAccess
            candidates = []
            selectedURL = nil
            return
        }
        defer { session.end() }
        phase = .choosingFolder
        candidates = OrganizeFolderRules.candidates(inHome: session.url)
        if let selectedURL, !candidates.contains(where: { $0.url.standardizedFileURL.path == selectedURL.standardizedFileURL.path }) {
            self.selectedURL = nil
        }
    }

    var selectedConsentStatement: String? {
        guard let selectedURL else { return nil }
        return consentText(selectedURL)
    }

    var canConfirm: Bool {
        phase == .choosingFolder && selectedURL != nil && !isProcessing
    }

    func isCurrent(_ candidate: OrganizeFolderRules.Candidate) -> Bool {
        guard let currentGrantPath else { return false }
        return OrganizeFolderRules.normalizedPathForComparison(candidate.url.path)
            == OrganizeFolderRules.normalizedPathForComparison(currentGrantPath)
    }

    /// 请求个人文件夹授权；成功后同一个窗口直接切换到选目录状态，取消或失败留在原地。
    func grantHome() async {
        guard !isProcessing else { return }
        isProcessing = true
        errorMessage = nil
        defer { isProcessing = false }
        guard await requestHome() else { return }
        refresh()
        if phase == .needsHomeAccess {
            errorMessage = String(localized: "没能打开个人文件夹，请重试或只选一个文件夹。")
        }
    }

    /// 确认选择并授权：先核对没有在移动文件，再走个人文件夹内授权；失败时说明原因并退回系统选择窗口。
    @discardableResult
    func confirmSelection() async -> Bool {
        guard !isProcessing, let url = selectedURL else { return false }
        guard !isBusy() else {
            errorMessage = String(localized: "正在整理文件，请完成后再选择目录。")
            return false
        }
        isProcessing = true
        errorMessage = nil
        defer { isProcessing = false }
        let succeeded = await authorizeFolder(url)
        if succeeded {
            onClose()
            onAuthorized()
            return true
        }
        let reason = String(localized: "无法直接授权这个文件夹，请改用系统窗口选择。")
        errorMessage = reason
        onClose()
        onFallbackToSystemPanel(reason)
        return false
    }

    func chooseWithSystemPanel() {
        guard !isProcessing else { return }
        guard !isBusy() else {
            errorMessage = String(localized: "正在整理文件，请完成后再选择目录。")
            return
        }
        onClose()
        onFallbackToSystemPanel(nil)
    }

    func cancel() {
        guard !isProcessing else { return }
        onClose()
    }
}

/// 在应用里选择整理目录的小窗口（支持「先授权个人文件夹」和「选择子文件夹」两种状态）。
struct OrganizeFolderPickerView: View {
    @Bindable var picker: OrganizeFolderPickerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            Group {
                switch picker.phase {
                case .needsHomeAccess:
                    needsHomeContent
                case .choosingFolder:
                    choosingFolderContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let errorMessage = picker.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
            }
            Divider()
            footer
        }
        .frame(width: Self.preferredWidth)
        .frame(minHeight: picker.phase == .needsHomeAccess ? 230 : 380,
               maxHeight: picker.phase == .needsHomeAccess ? 280 : 520)
        .tidyAppearance()
    }

    static let preferredWidth: CGFloat = 560

    private var header: some View {
        HStack(spacing: 12) {
            TidyIconTile(systemImage: "folder.badge.plus", color: TidyPalette.accent, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text("选择整理目录")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(TidyPalette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(picker.phase == .needsHomeAccess
                     ? String(localized: "授权一次个人文件夹，里面的目录以后可以直接在这里选")
                     : String(localized: "只检查所选文件夹的顶层文件。"))
                    .font(.caption)
                    .foregroundStyle(TidyPalette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var needsHomeContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("授权个人文件夹后，Tidy Mac 可以在这里直接列出里面的常用目录，清理页也共用这份授权。")
                .font(.callout)
                .foregroundStyle(TidyPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("如果你只想让应用访问某一个目录，也可以点下方的「只选一个文件夹…」。")
                .font(.caption)
                .foregroundStyle(TidyPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
    }

    private var choosingFolderContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if picker.candidates.isEmpty {
                ContentUnavailableView(
                    "个人文件夹里没有可选目录",
                    systemImage: "folder.badge.questionmark",
                    description: Text("请点「其他文件夹…」通过系统窗口选择。")
                )
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                List(selection: $picker.selectedURL) {
                    ForEach(picker.candidates) { candidate in
                        HStack(spacing: 10) {
                            Image(systemName: candidate.isPreferred ? "folder.fill" : "folder")
                                .foregroundStyle(candidate.isPreferred ? TidyPalette.accent : TidyPalette.textSecondary)
                                .frame(width: 18)
                                .accessibilityHidden(true)
                            Text(candidate.displayName)
                                .font(.callout)
                                .foregroundStyle(TidyPalette.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            if picker.isCurrent(candidate) {
                                TidyBadge(text: String(localized: "当前", comment: "badge marking the currently selected folder"), color: TidyPalette.accent)
                            }
                        }
                        .padding(.vertical, 3)
                        .tag(candidate.url)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(picker.isCurrent(candidate)
                                            ? String(localized: "\(candidate.displayName)（当前）")
                                            : candidate.displayName)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 180, maxHeight: 280)
                .accessibilityLabel("可选整理目录")
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                if let url = picker.selectedURL {
                    Text(url.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(TidyPalette.textPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let statement = picker.selectedConsentStatement {
                        Text(statement)
                            .font(.caption)
                            .foregroundStyle(TidyPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("请在上方选择一个文件夹。")
                        .font(.caption)
                        .foregroundStyle(TidyPalette.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            switch picker.phase {
            case .needsHomeAccess:
                Button("只选一个文件夹…") {
                    picker.chooseWithSystemPanel()
                }
                .lineLimit(1)
                .fixedSize()
                .disabled(picker.isProcessing)
                Spacer(minLength: 8)
                Button("取消") {
                    picker.cancel()
                }
                .lineLimit(1)
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .disabled(picker.isProcessing)
                Button("授权个人文件夹…") {
                    Task { await picker.grantHome() }
                }
                .lineLimit(1)
                .fixedSize()
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(picker.isProcessing)
            case .choosingFolder:
                Button("其他文件夹…") {
                    picker.chooseWithSystemPanel()
                }
                .lineLimit(1)
                .fixedSize()
                .disabled(picker.isProcessing)
                Spacer(minLength: 8)
                Button("取消") {
                    picker.cancel()
                }
                .lineLimit(1)
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .disabled(picker.isProcessing)
                Button("选择并扫描") {
                    Task { await picker.confirmSelection() }
                }
                .lineLimit(1)
                .fixedSize()
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!picker.canConfirm)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }
}
