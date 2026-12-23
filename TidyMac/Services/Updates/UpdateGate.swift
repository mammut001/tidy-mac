import Foundation

/// 应用内更新（Sparkle）该不该启动：纯逻辑，不依赖 Sparkle，方便测试。
///
/// 与 Kanjo 的 `UpdateGate` 同一套判断。只有同时满足才启动：
/// - 从打包好的 .app 运行；
/// - 不是测试宿主／隔离环境，也不是开发探针；
/// - Info.plist 里有 https 的 `SUFeedURL`，且 `SUPublicEDKey` 不是仓库里的占位符。
///
/// 否则界面上所有更新相关的东西都不出现，本地试用包照常可用。
enum UpdateGate {
    /// `config/sparkle-public-ed-key.txt` 与 project.yml 里的占位符。
    static let placeholderPublicKey = "REPLACE_WITH_TIDYMAC_SPARKLE_PUBLIC_KEY"

    static let feedKey = "SUFeedURL"
    static let publicKeyKey = "SUPublicEDKey"

    static func isPackagedApp(bundleURL: URL?) -> Bool {
        bundleURL?.pathExtension.lowercased() == "app"
    }

    /// 发布源必须是 https 且带主机名；没被构建设置展开的 `$(…)` 也算不可用。
    static func isUsableFeedURL(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              !trimmed.contains("$("),
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    static func isUsablePublicKey(_ raw: String?) -> Bool {
        guard let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return false }
        return key != placeholderPublicKey && !key.contains("$(")
    }

    enum InstallLocationIssue: Equatable, Sendable {
        /// 从下载的压缩包直接打开，被系统隔离开关放在 AppTranslocation 随机目录里。
        case translocated
        /// 从只读的卷（通常是磁盘映像）里直接运行。
        case mountedVolume
    }

    static func installLocationIssue(
        bundleURL: URL?,
        resolveSymlinks: (URL) -> URL = { $0.resolvingSymlinksInPath() },
        isReadOnly: (URL) -> Bool = { (try? $0.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false }
    ) -> InstallLocationIssue? {
        guard let url = bundleURL else { return nil }
        let path = url.standardizedFileURL.path
        if path.contains("/AppTranslocation/") {
            return .translocated
        }
        if path.hasPrefix("/Volumes/") {
            let components = url.standardizedFileURL.pathComponents
            if components.count >= 3 {
                let volumeRoot = URL(fileURLWithPath: "/" + components[1] + "/" + components[2], isDirectory: true)
                if resolveSymlinks(volumeRoot).standardizedFileURL.path == "/" {
                    return nil
                }
            }
            // 外接硬盘是可写的，更新照常能装；只有只读的（磁盘映像）才装不上。
            return isReadOnly(url) ? .mountedVolume : nil
        }
        return nil
    }

    static func shouldStartUpdater(
        bundleURL: URL?,
        infoDictionary: [String: Any]?,
        isIsolated: Bool,
        isProbe: Bool
    ) -> Bool {
        guard !isIsolated, !isProbe else { return false }
        guard isPackagedApp(bundleURL: bundleURL) else { return false }
        guard isUsableFeedURL(infoDictionary?[feedKey] as? String) else { return false }
        return isUsablePublicKey(infoDictionary?[publicKeyKey] as? String)
    }
}

/// 更新相关文案。
enum UpdateFormatting {
    /// "0.2.0 (3)"；build 为空或与版本相同时只显示版本号。
    static func versionString(marketing: String?, build: String?) -> String {
        let cleanMarketing = marketing?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanBuild = build?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cleanMarketing.isEmpty else { return "—" }
        if cleanBuild.isEmpty || cleanBuild == cleanMarketing { return cleanMarketing }
        return "\(cleanMarketing) (\(cleanBuild))"
    }

    static func lastCheckDescription(date: Date?, now: Date = Date()) -> String {
        guard let date else { return String(localized: "还没检查过", comment: "Last update check: never") }
        let interval = now.timeIntervalSince(date)
        switch interval {
        case ..<60: return String(localized: "刚刚", comment: "Relative time: less than a minute ago")
        case ..<3_600:
            let minutes = max(1, Int(interval / 60))
            return String(localized: "\(minutes) 分钟前")
        case ..<86_400:
            let hours = max(1, Int(interval / 3_600))
            return String(localized: "\(hours) 小时前")
        default: return date.formatted(date: .abbreviated, time: .shortened)
        }
    }

    /// 设置里「已下载的更新」那一行。关掉「自动下载并安装更新」后，关窗口不会再装
    /// （`UpdateInstallPolicy.canInstallNow` 此时返回 false），所以不能说成空闲时安装。
    static func stagedUpdateDescription(version: String, autoInstall: Bool) -> String {
        autoInstall
            ? String(localized: "Tidy Mac \(version) 已下载，关闭窗口后会在空闲时安装。")
            : String(localized: "Tidy Mac \(version) 已下载，退出 Tidy Mac 时安装；也可以点菜单栏面板里的「现在更新」马上安装。")
    }

    /// 设置里「自动检查更新」下方的说明。关掉自动检查后不会再按 6 小时检查，不能再那样写。
    static func autoCheckDescription(checksAutomatically: Bool, downloadsAutomatically: Bool) -> String {
        guard checksAutomatically else {
            return String(localized: "自动检查已关闭；只有点「立即检查更新…」才会检查。")
        }
        return downloadsAutomatically
            ? String(localized: "每 6 小时检查一次。新版本在后台下载，等 Tidy Mac 空闲（没有在整理文件、没有打开的窗口）时安装并重新打开。")
            : String(localized: "每 6 小时检查一次。发现新版本时，菜单栏面板顶部会出现一行提示；只有你点「更新」才会安装。")
    }
}

/// 自动更新什么时候真正安装。
///
/// Sparkle 在后台下载好更新后，默认要等应用退出才安装；菜单栏应用很少退出，等于永远装不上。
/// 所以下载好以后我们主动安装（退出 → 替换 → 重新打开），但只在不打扰的时候：
/// 没有在扫描或移动文件（移动到一半被打断会留下待核对项），也没有打开的窗口（你可能正在看、正在勾选）。
enum UpdateInstallPolicy {
    /// `autoInstall`：设置里「自动下载并安装更新」还开着。下载好之后才关掉的，不再替你重启；
    /// 重新打开就继续等空闲，不然等你自己退出时由 Sparkle 装上。
    static func canInstallNow(isBusy: Bool, hasVisibleWindow: Bool, autoInstall: Bool = true) -> Bool {
        autoInstall && !isBusy && !hasVisibleWindow
    }

    /// 上次运行的版本与这次不同：刚被更新过（第一次运行、或同一版本重开都不算）。
    static func justUpdated(previous: String?, current: String?) -> String? {
        guard let previous, let current, !previous.isEmpty, previous != current else { return nil }
        return current
    }
}

/// 自动更新健康状态：纯逻辑，不依赖 Sparkle，方便测试。
///
/// Sparkle 即使检查失败也会更新 `lastUpdateCheckDate`，自动更新驱动在没弹窗时还会静默吞掉错误。
/// 这里单独记录最近一次真正成功的检查（含「没有新版本」与「用户取消安装」）和最近的失败。
struct UpdateHealth: Equatable, Sendable {
    struct Failure: Equatable, Sendable {
        let message: String
        let date: Date
    }

    private(set) var lastSuccessfulCheck: Date?
    private(set) var lastFailure: Failure?
    private(set) var consecutiveFailures: Int = 0

    /// 本次检查是否算成功（没有新版本或用户取消安装都不算故障）。
    mutating func recordSuccess(at date: Date = Date()) {
        lastSuccessfulCheck = date
        lastFailure = nil
        consecutiveFailures = 0
    }

    mutating func recordFailure(message: String, at date: Date = Date()) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = trimmed.isEmpty ? String(localized: "更新检查失败") : String(trimmed.prefix(160))
        lastFailure = Failure(message: short, date: date)
        consecutiveFailures += 1
    }

    /// 按检查结果更新状态：无新版本或用户取消按成功算；其余记为失败并累计次数。
    mutating func recordCycle(isBenign: Bool, errorMessage: String?, at date: Date = Date()) {
        if isBenign {
            recordSuccess(at: date)
        } else {
            recordFailure(message: errorMessage ?? "", at: date)
        }
    }
}
