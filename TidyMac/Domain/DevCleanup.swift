import Foundation

// 「开发者空间」清理：Xcode、包管理器和 AI 工具留下的缓存。
//
// 规矩（每条都有测试，见 DevCacheScannerTests）：
// 1. 只处理目录表里写明的位置；表外的一律不碰。「看起来像缓存」不是理由。
// 2. 三种处理方式：
//    - 可清理：工具会自己重建的缓存（DerivedData、旧的设备支持文件、包管理器缓存、AI 工具缓存）；
//    - 只给建议：由别的程序管理、我们在沙盒里不能安全处理的（模拟器设备、测试设备副本、AI 会话记录），
//      给出官方命令或交给 Kanjo；
//    - 受保护：模型文件、归档、会被工具直接运行的浏览器等，列出来但永远不动。
// 3. 只移到废纸篓（可以在 Finder 里「放回原处」），从不直接删除。
// 4. 对应 App 正在运行时，它的缓存不能选（与 Kanjo 的「active」一样）。
// 5. 路径上任何一层是符号链接的不碰；目标必须是真正的文件夹。
// 6. 只有明显安全的才默认勾选；体积大但会重新下载很久的（uv）只列出。

/// 需要你单独授权的位置（沙盒应用只能访问你在弹窗里选过的文件夹）。
enum DevRoot: String, CaseIterable, Codable, Sendable, Identifiable {
    case library = "Library"
    case npm = ".npm"
    case dotCache = ".cache"
    case codex = ".codex"
    case gemini = ".gemini"

    var id: String { rawValue }

    /// 相对用户主目录的路径。
    var homeRelativePath: String { rawValue }

    /// 界面上显示的路径，例如「~/Library」。
    var displayPath: String { "~/" + rawValue }
}

/// 目录表里的一项。
struct DevTarget: Sendable, Identifiable, Equatable {
    enum Owner: String, Sendable, CaseIterable {
        case xcode, npm, yarn, pnpm, pip, homebrew, cocoapods, go, uv, claude, codex, antigravity, simulator, huggingface, playwright
        case appUpdates, chrome, firefox, swiftpm
    }

    enum Layout: Sendable, Equatable {
        /// 整个文件夹是一个缓存。
        case directory
        /// 每个子文件夹各算一项（DerivedData 里每个项目）。
        case eachChild
        /// 设备支持文件：每个子文件夹一项，保留每个平台最新的版本。
        case deviceSupport
        /// 根目录下名字以某前缀开头的文件夹里的同名子目录（.gemini/antigravity*/cache）。
        case matchingChildren(prefixes: [String], subpath: String)
        /// 名字以某后缀结尾的子文件夹，每个一项（Caches 里的「*-updater」「*.ShipIt」）。
        case childrenWithSuffix(String)
    }

    enum Handling: Sendable, Equatable {
        /// 可以清理。`preselect` 时满足条件（够旧、对应 App 没在运行）就默认勾选。
        case cleanable(preselect: Bool, minimumAge: TimeInterval)
        /// 只给建议：附官方命令（可为空）。
        case advisory(command: String?)
        /// 受保护：永远不动。
        case protected
    }

    let id: String
    let root: DevRoot
    /// 相对 `root` 的路径。
    let path: String
    let layout: Layout
    let owner: Owner
    let handling: Handling
    /// 正在运行就不能清理的 App（bundle ID）。
    var runningAppBundleIDs: [String] = []
    /// 子文件夹名去掉这个后缀就是对应 App 的 bundle ID（Squirrel 的「com.example.App.ShipIt」）。
    var appBundleIDFromChildSuffix: String? = nil
    /// 只给建议的项交给哪个 App 处理（例如 Codex 会话交给 Kanjo）。
    var advisoryApp: String? = nil

    /// 某一项对应的、运行时不能清理的 App。
    func guardingApps(forItemNamed name: String) -> [String] {
        var apps = runningAppBundleIDs
        if let suffix = appBundleIDFromChildSuffix, name.hasSuffix(suffix), name.count > suffix.count {
            apps.append(String(name.dropLast(suffix.count)))
        }
        return apps
    }
}

/// 扫描出的一项。
struct DevCandidate: Identifiable, Sendable, Equatable {
    enum Group: Int, CaseIterable, Sendable, Comparable {
        case xcode, packageManagers, aiTools, otherApps
        static func < (lhs: Group, rhs: Group) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// 相对用户主目录的路径，也是唯一 ID。
    var id: String { homeRelativePath }
    let targetID: String
    let root: DevRoot
    let homeRelativePath: String
    let owner: DevTarget.Owner
    let size: Int64
    let modifiedAt: Date
    /// 不能选的原因（例如对应 App 正在运行）。
    let blockedBy: String?
    let isPreselected: Bool

    var name: String { (homeRelativePath as NSString).lastPathComponent }

    var group: Group {
        switch owner {
        case .xcode, .simulator: .xcode
        case .claude, .codex, .antigravity: .aiTools
        case .appUpdates, .chrome, .firefox: .otherApps
        default: .packageManagers
        }
    }
}

/// 只给建议、或受保护的大目录。
struct DevNotice: Identifiable, Sendable, Equatable {
    var id: String { targetID }
    let targetID: String
    let homeRelativePath: String
    let owner: DevTarget.Owner
    /// nil：还在计算。这些位置往往极大（模拟器上百 GB、几十万个文件），算完要几十秒，
    /// 不能挡住可以清理的那些先显示出来。
    var size: Int64?
    let isProtected: Bool
    let command: String?
    /// 交给哪个 App 处理（bundle ID）。
    var appBundleID: String? = nil
}

struct DevCleanupReport: Sendable, Equatable {
    var candidates: [DevCandidate]
    var notices: [DevNotice]
    var scannedAt: Date

    static let empty = DevCleanupReport(candidates: [], notices: [], scannedAt: .distantPast)

    var preselectedIDs: Set<String> { Set(candidates.filter(\.isPreselected).map(\.id)) }

    func totalSize(of ids: Set<String>) -> Int64 {
        candidates.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.size }
    }
}

/// 目录表。新增一项必须同时写测试：它会清理什么、绝不清理什么。
enum DevTargetCatalog {
    static let xcodeBundleIDs = ["com.apple.dt.Xcode"]

    /// 有桌面 App 的工具：它们的缓存在 App 运行时不能清理（规则 4）。命令行工具检测不到，靠最短闲置时间兜底。
    static let desktopAppOwners: [DevTarget.Owner: String] = [
        .xcode: "com.apple.dt.Xcode",
        .claude: "com.anthropic.claudefordesktop",
        .codex: "com.openai.codex",
        .antigravity: "com.google.antigravity",
        .chrome: "com.google.Chrome",
        .firefox: "org.mozilla.firefox",
    ]
    static let simulatorBundleIDs = ["com.apple.iphonesimulator"]

    // l10n:data-begin
    static let all: [DevTarget] = [
        // Xcode
        DevTarget(id: "xcode.derivedData", root: .library, path: "Developer/Xcode/DerivedData",
                  layout: .eachChild, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 7 * 86_400),
                  runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "xcode.deviceSupport.iOS", root: .library, path: "Developer/Xcode/iOS DeviceSupport",
                  layout: .deviceSupport, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 30 * 86_400), runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "xcode.deviceSupport.watchOS", root: .library, path: "Developer/Xcode/watchOS DeviceSupport",
                  layout: .deviceSupport, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 30 * 86_400), runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "xcode.deviceSupport.tvOS", root: .library, path: "Developer/Xcode/tvOS DeviceSupport",
                  layout: .deviceSupport, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 30 * 86_400), runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "xcode.deviceSupport.visionOS", root: .library, path: "Developer/Xcode/visionOS DeviceSupport",
                  layout: .deviceSupport, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 30 * 86_400), runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "xcode.cache", root: .library, path: "Caches/com.apple.dt.Xcode",
                  layout: .directory, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 3_600), runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "simulator.devices", root: .library, path: "Developer/CoreSimulator/Devices",
                  layout: .directory, owner: .simulator, handling: .advisory(command: "xcrun simctl delete unavailable")),
        DevTarget(id: "simulator.testDevices", root: .library, path: "Developer/XCTestDevices",
                  layout: .directory, owner: .simulator, handling: .advisory(command: "xcrun simctl --set testing delete all")),
        DevTarget(id: "xcode.archives", root: .library, path: "Developer/Xcode/Archives",
                  layout: .directory, owner: .xcode, handling: .protected),

        // 包管理器
        DevTarget(id: "npm.cache", root: .npm, path: "_cacache", layout: .directory, owner: .npm,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        DevTarget(id: "yarn.cache", root: .library, path: "Caches/Yarn", layout: .directory, owner: .yarn,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        DevTarget(id: "pnpm.cache", root: .library, path: "Caches/pnpm", layout: .directory, owner: .pnpm,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        DevTarget(id: "pip.cache", root: .library, path: "Caches/pip", layout: .directory, owner: .pip,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        DevTarget(id: "homebrew.cache", root: .library, path: "Caches/Homebrew", layout: .directory, owner: .homebrew,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        DevTarget(id: "cocoapods.cache", root: .library, path: "Caches/CocoaPods", layout: .directory, owner: .cocoapods,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        DevTarget(id: "go.buildCache", root: .library, path: "Caches/go-build", layout: .directory, owner: .go,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        // uv 的虚拟环境常常和缓存共用硬链接：删了腾出的空间可能远小于显示的大小，重新下载也慢。只列出。
        DevTarget(id: "uv.cache", root: .dotCache, path: "uv", layout: .directory, owner: .uv,
                  handling: .cleanable(preselect: false, minimumAge: 3_600)),
        // 模型文件与 Playwright 浏览器：看着像缓存，其实是工具要直接用的东西（Mole 的教训）。
        DevTarget(id: "huggingface.models", root: .dotCache, path: "huggingface", layout: .directory, owner: .huggingface,
                  handling: .protected),
        DevTarget(id: "playwright.browsers", root: .library, path: "Caches/ms-playwright", layout: .directory, owner: .playwright,
                  handling: .protected),

        // AI 工具（来自 Kanjo 的规则：缓存随时可删；会话要先由 Kanjo 记下用量；记忆永远不删）
        DevTarget(id: "claude.desktopCache", root: .library, path: "Application Support/Claude/Cache",
                  layout: .directory, owner: .claude, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["com.anthropic.claudefordesktop"]),
        DevTarget(id: "claude.desktopCodeCache", root: .library, path: "Application Support/Claude/Code Cache",
                  layout: .directory, owner: .claude, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["com.anthropic.claudefordesktop"]),
        DevTarget(id: "claude.desktopGPUCache", root: .library, path: "Application Support/Claude/GPUCache",
                  layout: .directory, owner: .claude, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["com.anthropic.claudefordesktop"]),
        DevTarget(id: "codex.logs", root: .codex, path: "logs", layout: .directory, owner: .codex,
                  handling: .cleanable(preselect: true, minimumAge: 86_400),
                  runningAppBundleIDs: ["com.openai.codex"]),
        DevTarget(id: "codex.sessions", root: .codex, path: "sessions", layout: .directory, owner: .codex,
                  handling: .advisory(command: nil), advisoryApp: "com.lanshuagent.kanjo"),
        DevTarget(id: "antigravity.cache", root: .gemini, path: ".",
                  layout: .matchingChildren(prefixes: ["antigravity", "gemini-cli"], subpath: "cache"),
                  owner: .antigravity, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["com.google.antigravity"]),
        // Codex 桌面版在这里放着它要运行的浏览器（codex-browser-app）：不是缓存。
        DevTarget(id: "codex.browser", root: .library, path: "Caches/Codex", layout: .directory, owner: .codex,
                  handling: .protected),

        // 其他 App
        // App 自动更新下载好的安装包：Electron 的「*-updater」、Squirrel 的「*.ShipIt」。删了只是下次更新重新下载。
        // ShipIt 在 App 退出时安装更新：App 运行时不动它的文件夹；刚下载的（一天内）可能正等着安装，只列出。
        DevTarget(id: "updates.electron", root: .library, path: "Caches", layout: .childrenWithSuffix("-updater"),
                  owner: .appUpdates, handling: .cleanable(preselect: true, minimumAge: 86_400)),
        DevTarget(id: "updates.shipit", root: .library, path: "Caches", layout: .childrenWithSuffix(".ShipIt"),
                  owner: .appUpdates, handling: .cleanable(preselect: true, minimumAge: 86_400),
                  appBundleIDFromChildSuffix: ".ShipIt"),
        // 浏览器：只碰磁盘缓存子目录，不碰配置文件。
        DevTarget(id: "chrome.cache", root: .library, path: "Caches/Google/Chrome",
                  layout: .matchingChildren(prefixes: ["Default", "Profile "], subpath: "Cache"),
                  owner: .chrome, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["com.google.Chrome"]),
        DevTarget(id: "chrome.codeCache", root: .library, path: "Caches/Google/Chrome",
                  layout: .matchingChildren(prefixes: ["Default", "Profile "], subpath: "Code Cache"),
                  owner: .chrome, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["com.google.Chrome"]),
        DevTarget(id: "firefox.cache", root: .library, path: "Caches/Firefox/Profiles",
                  layout: .matchingChildren(prefixes: [""], subpath: "cache2"),
                  owner: .firefox, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["org.mozilla.firefox"]),
        DevTarget(id: "swiftpm.cache", root: .library, path: "Caches/org.swift.swiftpm", layout: .directory, owner: .swiftpm,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
    ]
    // l10n:data-end
}
