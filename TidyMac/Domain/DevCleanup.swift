import Foundation

// 「开发者空间」清理：Xcode、包管理器和 AI 工具留下的缓存。
//
// 规矩（每条都有测试，见 DevCacheScannerTests）：
// 1. 只处理目录表里写明的位置；表外的一律不碰。「看起来像缓存」不是理由。
// 2. 三种处理方式：
//    - 可清理：工具会自己重建的缓存（DerivedData、旧的设备支持文件、包管理器缓存、AI 工具缓存）；
//    - 只给建议：由别的程序管理、我们在沙盒里不能安全处理的（模拟器设备、测试设备副本、AI 会话记录），
//      给出官方命令，或指到本 App 里处理它的那一页（Codex 会话 → 「AI 会话」）；
//    - 受保护：模型文件、归档、会被工具直接运行的浏览器等，列出来但永远不动。
// 3. 只移到废纸篓（可以在 Finder 里「放回原处」），从不直接删除。
// 4. 对应 App 正在运行时，它的缓存不能选（与 Kanjo 的「active」一样）。
// 5. 路径上任何一层是符号链接的不碰；目标必须是真正的文件夹。
// 6. 只有明显安全的才算建议项；体积大但会重新下载很久的（uv、Cargo 的压缩包、Gradle 缓存）只列出。
// 7. Electron／Chromium App 只碰磁盘缓存（Cache、Code Cache、GPUCache、Dawn*Cache、Service Worker/CacheStorage，
//    根目录和 Partitions/* 下各一份）；Local Storage、IndexedDB、Cookies、Session Storage 是登录和数据，永远不碰。
//    每个 App 用它真正的 bundle ID 守着（写错了规则 4 就悄悄失效，所以 ID 要从 App 的 Info.plist 核对）。
// 8. 按版本存放的（Cursor 的 CachedData、设备支持文件）：最新的那个保留，正在用的永远不列。
// 9. 设备支持文件：除了最新的系统版本都能选；只有「这台设备型号已经有更新版本」的才算建议项。
//    文件夹的修改时间是 Xcode 复制符号的时间，不代表最近有没有用，所以不拿它判断建议项。
// 10. 只给建议的大目录，如果官方命令腾不出它显示的空间（模拟器设备），就不算大小、不算进可以腾出的空间，
//     改由专门的页面（「模拟器」页）逐台处理。
// 11. 后来加的位置（~/.cargo、~/.gradle、~/.android）只通过整个个人文件夹的授权访问，不再单独多一个授权按钮。
// 12. 构建只读不写的缓存（Cargo 的 registry/src、git/checkouts），文件夹的修改时间说明不了最近有没有在用：
//     改看工具自己记录使用的文件（Cargo 的 ~/.cargo/.global-cache），它最近改过就不算建议项；
//     这个文件不存在（老版本 Cargo）就看不出来，也不算建议项。只影响建议项，照样能手动选。
// 13. Claude 桌面版的 iOS 模拟器构建缓存（Application Support/Claude/simulator-builds、simulator-build-cache）：
//     每个子文件夹是一个项目的构建输出，下次构建会重新生成。Claude 桌面版一直开着，它的 iOS 模拟器小程序
//     （com.anthropic.claude.ios-sim，没有图标和界面的后台程序）也会跟着常驻整个会话，所以两者都不能拿来守卫
//     （会永远选不了，而且用户也没法单独退出小程序）。只看每个子文件夹自己的 `.last-used`
//     （内容是毫秒时间戳，读不出就用文件夹的修改时间），三天内用过的不能选；清理前服务层会再查一次。不预勾；
//     只有 `.project` 里记的源项目已经不存在（明确是 ENOENT）、又三天没用的，才算建议项。
// 14. DerivedData（和 Xcode 缓存）：构建写在 Logs／Build／Index 的深处，文件夹自己和第一层的修改时间不变，
//     所以活动时间取整个文件夹里最新的修改时间（最多看 5 万项，被取消当作还在用，不能选）。
//     文件太多、没查完时不当作在用：照样可以手动选，但不预勾，行里写明「文件太多，没能全部检查」；
//     清理前复核时建议项照旧跳过，用户亲手勾选的照常清理，但复核中真的发现近期改动仍跳过。
//     命令行的 xcodebuild、swift build 检测不到 Xcode.app，所以内核进程表里有编译器或 xcodebuild／XCBBuildService／
//     SWBBuildService 时，DerivedData 整项不能选（读不出进程表也当作有）；清理前服务层再查一次。
//     所有项目共用的编译缓存（SDKExplicitPrecompiledModules、ModuleCache.noindex、CompilationCache.noindex）
//     每次构建都读但只在生成新模块时才写，修改时间看不出在用：永远不是建议项，写明下次构建会重新生成。
// 15. DerivedData 的源项目已经不存在（info.plist 里的 WorkspacePath）：那个路径不会再构建，这份数据不会再被用到，
//     所以最短闲置时间从 7 天降到 1 天，行里写明「源项目已经不存在」。判断要保守：只有对路径和它的上级都能正常
//     lstat、而且明确返回 ENOENT 才算；读不到 plist、没有权限（EPERM／EACCES）、`/Volumes/<名字>` 的卷没挂载，
//     一律按还在处理。清理前再读一次，源项目又出现了就回到 7 天。
// 16. 有程序正从构建产物里运行（构建出来的 App、.build/release 里的命令行工具、Rust 的 target/release、
//     `next start` 用的 .next）时不算建议项，清理时跳过：程序运行不会改动这些文件夹，修改时间看不出在用。

/// 需要你单独授权的位置（沙盒应用只能访问你在弹窗里选过的文件夹）。
enum DevRoot: String, CaseIterable, Codable, Sendable, Identifiable {
    case library = "Library"
    case npm = ".npm"
    case dotCache = ".cache"
    case codex = ".codex"
    case gemini = ".gemini"
    case cargo = ".cargo"
    case gradle = ".gradle"
    case android = ".android"
    case nuget = ".nuget"
    case local = ".local"
    case pubCache = ".pub-cache"

    var id: String { rawValue }

    /// 能在「已授权的位置」里单独授权的位置。后来加的只通过整个个人文件夹的授权访问（规则 11）。
    var isIndividuallyGrantable: Bool {
        switch self {
        case .library, .npm, .dotCache, .codex, .gemini: true
        case .cargo, .gradle, .android, .nuget, .local, .pubCache: false
        }
    }

    static var individuallyGrantable: [DevRoot] { allCases.filter(\.isIndividuallyGrantable) }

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
        case cursor, manus, grok, lark, python, cargo, gradle, android
        case nuget, dart, appleML, androidStudio
    }

    enum Layout: Sendable, Equatable {
        /// 整个文件夹是一个缓存。
        case directory
        /// 每个子文件夹各算一项（DerivedData 里每个项目）。
        case eachChild
        /// 设备支持文件：每个子文件夹一项，最新的系统版本保留（规则 9）。
        case deviceSupport
        /// 每个子文件夹各算一项，最近改动的那个保留（Cursor 的 CachedData：每个版本一个，最新的正在用）。
        case eachChildExceptNewest
        /// 名字整个符合正则的子文件夹，每个一项（Gradle 的 caches/8.9）。
        case childrenMatching(pattern: String)
        /// Electron／Chromium App 的磁盘缓存：根目录和 Partitions/* 下的 `electronCacheSubpaths`（规则 7）。
        case electronCaches
        /// 根目录下名字以某前缀开头的文件夹里的同名子目录（.gemini/antigravity*/cache）。
        case matchingChildren(prefixes: [String], subpath: String)
        /// 名字以某后缀结尾的子文件夹，每个一项（Caches 里的「*-updater」「*.ShipIt」）。
        case childrenWithSuffix(String)
        /// 名字以某后缀结尾的子文件夹里的同名子目录（.android/avd/*.avd/snapshots/default_boot）。
        case childrenWithSuffixSubpath(suffix: String, subpath: String)
        /// 名字是标准 UUID、且不在指定目录集合里的子文件夹（Logs/CoreSimulator 里已不存在设备的日志）。
        /// 只读那些目录里的文件夹名（不解析 plist）；任一目录是符号链接或无法读取时保守地返回空（不确定就不动）。
        case childrenNotIn(deviceSets: [String])
        /// 根目录下直接子文件夹里的同名孙目录（Caches/<进程名>/com.apple.e5rt.e5bundlecache），跳过指定前缀。
        case grandchildNamed(String, excludingPrefixes: [String])
        /// 只列出明确写名的普通文件（不跟随符号链接，其余文件如会话数据、密钥、.origin 永远不列）。
        case namedChildren([String])
        /// 按版本存放的子目录，排除指定符号链接（相对 root）解析后指向的版本目录。
        /// 符号链接无法解析或指向目录外时保守返回空（不猜最新）；隐藏的半成品下载只在超过 `includeHiddenOlderThan` 后列出。
        case versionedDirsExcludingSymlinkTargets(symlinks: [String], includeHiddenOlderThan: TimeInterval)
        /// Playwright 浏览器目录（Caches/ms-playwright）：只列出可识别的版本目录，按 `.links/*` 指向项目的 `browsers.json` 判断是否在用；
        /// 任一链接不可读、无法解析或超出授权范围时保守地全部当作在用。`.links` 和未知目录永远不列。
        case playwrightBrowsers
        /// Antigravity 脑区 scratch 里按内容识别出的 Xcode DerivedData（深度 <= 2），跳过包含 `.git` 的目录，所属对话 1 小时内活跃时不可选。
        case antigravityScratchDerivedData
    }

    enum Handling: Sendable, Equatable {
        /// 可以清理。`preselect` 时满足条件（够旧、对应 App 没在运行）就算建议项。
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
    /// 只给建议的项：每一项自己的命令，「{name}」换成这一项的名字（去掉 `childrenWithSuffix` 的后缀）。
    /// 这种命令只给你复制，不在终端里替你运行（终端只运行目录表里写死的命令）。
    var itemCommandTemplate: String? = nil
    /// 只给建议的项要不要算大小（规则 10）。
    var measuresSize = true
    /// 工具自己记录使用的文件（相对 `root`）。它们里最新的修改时间也算这一项最近的活动；
    /// 写了但一个都不存在时看不出最近有没有在用，不算建议项（规则 12）。
    var activityMarkers: [String] = []
    /// 每个子文件夹自己的使用记录文件名（内容是毫秒时间戳，规则 13）。写了它，子文件夹在 `minimumAge` 内用过就不能选；
    /// 读不出内容时用文件夹的修改时间。
    var childActivityFile: String? = nil
    /// 子文件夹里记着源项目路径的文件名（规则 13）。记的路径已经不存在（ENOENT）就是孤儿，算建议项。
    var orphanProjectFile: String? = nil
    /// 活动时间要往深处看（DerivedData：构建写在 Logs／Build／Index 里，文件夹和第一层的修改时间不变）。
    /// 在 `DevCacheScanner.deepLimit` 项内取整个文件夹里最新的修改时间；看不完就当作还在用（规则 14）。
    var deepActivityScan = false
    /// 有编译器或构建工具（xcodebuild 等）在运行时整项不能清理（规则 14）。
    var guardsBuildProcesses = false
    /// 这些名字的子文件夹是所有项目共用的编译缓存：构建只读它，修改时间看不出在用，所以永远不是建议项（规则 14）。
    var sharedCacheChildren: Set<String> = []
    /// 父文件夹名是进程名：该进程正在运行（或进程表读不出）时不能清理（用于 com.apple.e5rt.e5bundlecache）。
    var guardsParentProcessName = false
    /// 最近这么久内改过就直接跳过不列出（用于 GoogleUpdater crx_cache 等定时活跃的更新缓存）。
    var skipIfModifiedWithin: TimeInterval? = nil
    /// 最近这么久内改过就当作还在用、不能选（用于 Logs/CoreSimulator 的孤儿日志：3 天内改过不能选，7 天以上才建议）。
    var blockIfModifiedWithin: TimeInterval? = nil
    /// Android AVD 快照守卫：对父目录的 `multiinstance.lock` 试加非阻塞排他锁，并检查锁文件与
    /// `hardware-qemu.ini` 是否在一小时内改过；打不开、是符号链接或不确定时一律当作在用。
    var guardsAVDLock = false
    /// 检查是否有正在运行的进程（proc_pidpath）的可执行文件位于该项目录内；读不出进程表或路径时保守当作在用。
    var guardsProcessExecutablePath = false
    /// 仅允许移到废纸篓，不提供直接删除（例如 Claude Cowork 镜像、Playwright 浏览器、Antigravity scratch DerivedData）。
    var trashOnly = false
    /// 源项目已经不存在的项（规则 15）改用这个最短闲置时间：设了就表示要读 info.plist 里的 WorkspacePath。
    /// nil 表示这一项不看源项目在不在。
    var orphanWorkspaceMinimumAge: TimeInterval? = nil

    /// Cargo 每次运行都会更新的使用记录（Cargo 1.78 起的 last-use 数据库）。
    static let cargoActivityMarkers = [".global-cache", ".global-cache-wal", ".global-cache-journal"]

    /// Electron／Chromium 的磁盘缓存子目录（规则 7）。存储类的（Local Storage、IndexedDB、Cookies、Session Storage）不在里面。
    /// Cache.noindex 是部分 Chromium 构建使用的真实缓存目录（Cache 常是指向它的符号链接）；GraphiteDawnCache 是新版 Chromium 的 Dawn 缓存。
    static let electronCacheSubpaths = ["Cache", "Cache.noindex", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache",
                                        "GraphiteDawnCache", "Service Worker/CacheStorage"]

    /// 「最近用过」的占位原因：放在 `DevCandidate.blockedBy` 里表示不能选，但不是因为某个 App 在运行（规则 13）。
    static let recentlyUsedBlock = "tidymac.recentlyUsed"
    /// 「里面最近有改动」的占位原因（规则 14）：当作正在用，不能选。文件太多没查完不在此列（可以手动选）。
    static let recentActivityBlock = "tidymac.recentActivity"
    /// 「有编译器或构建工具在运行」的占位原因（规则 14）：不能选。
    static let buildRunningBlock = "tidymac.buildRunning"
    /// 「对应的进程正在运行，或无法读取进程表」的占位原因：不能选。
    static let processRunningBlock = "tidymac.processRunning"
    /// 「Android 模拟器可能正在运行（或无法确认锁状态）」的占位原因：不能选。
    static let avdInUseBlock = "tidymac.avdInUse"
    /// 「Playwright 浏览器仍被项目使用（或无法确认引用）」的占位原因：不能选。
    static let playwrightInUseBlock = "tidymac.playwrightInUse"
    /// DerivedData 里所有项目共用的编译缓存文件夹（规则 14）。
    static let derivedDataSharedCaches: Set<String> = ["SDKExplicitPrecompiledModules", "ModuleCache.noindex", "CompilationCache.noindex"]

    /// DerivedData 的源项目已经不存在时的最短闲置时间（规则 15）：那个路径不会再构建，一天没用过就够旧了。
    static let derivedDataOrphanMinimumAge: TimeInterval = 86_400

    /// 实际用的最短闲置时间（规则 15）：源项目已经不存在的 DerivedData 用 `orphanWorkspaceMinimumAge`，
    /// 其余用目录表写的。扫描、往深处看、清理前复核都用它，三处的门槛才不会各算一套。
    func minimumAge(orphanWorkspaceMissing: Bool) -> TimeInterval? {
        guard case let .cleanable(_, minimumAge) = handling else { return nil }
        guard orphanWorkspaceMissing, let orphanWorkspaceMinimumAge else { return minimumAge }
        return min(orphanWorkspaceMinimumAge, minimumAge)
    }

    /// 某一项对应的、运行时不能清理的 App。
    func guardingApps(forItemNamed name: String) -> [String] {
        var apps = runningAppBundleIDs
        if let suffix = appBundleIDFromChildSuffix, name.hasSuffix(suffix), name.count > suffix.count {
            apps.append(String(name.dropLast(suffix.count)))
        }
        return apps
    }

    /// 只给建议的某一项要显示的命令：目录表写死的命令，或者按模板给这一项生成的命令。
    /// 名字里有空格、引号等不安全的字符时不生成（宁可不给命令）。
    func advisoryCommand(forItemNamed name: String) -> String? {
        guard case let .advisory(command) = handling else { return nil }
        if let command { return command }
        guard let template = itemCommandTemplate else { return nil }
        var item = name
        if case let .childrenWithSuffix(suffix) = layout, item.hasSuffix(suffix) { item = String(item.dropLast(suffix.count)) }
        guard !item.isEmpty, item.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else { return nil }
        return template.replacingOccurrences(of: "{name}", with: item)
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
    /// 比文件夹名更好认的名字（npx 的包名）。读不出就是 nil。
    var label: String? = nil
    /// 记着的源项目已经不存在（规则 13）。
    var isOrphan = false
    /// 仅允许移到废纸篓（不提供直接删除）。
    var trashOnly = false

    var name: String { (homeRelativePath as NSString).lastPathComponent }

    /// 因为最近用过而不能选（不是某个 App 在运行）。
    var isRecentlyUsed: Bool { blockedBy == DevTarget.recentlyUsedBlock }
    /// 里面最近有改动，当作正在用（规则 14）。
    var isRecentlyActive: Bool { blockedBy == DevTarget.recentActivityBlock }
    /// 有编译器或构建工具在运行（规则 14）。
    var isBuildRunning: Bool { blockedBy == DevTarget.buildRunningBlock }
    /// 对应的进程可能正在运行（或进程表读不出）。
    var isProcessRunning: Bool { blockedBy == DevTarget.processRunningBlock }
    /// Android 模拟器可能正在运行（或无法确认锁状态）。
    var isAVDInUse: Bool { blockedBy == DevTarget.avdInUseBlock }
    /// Playwright 浏览器仍被某个项目引用，或无法安全核对 `.links`。
    var isPlaywrightInUse: Bool { blockedBy == DevTarget.playwrightInUseBlock }
    /// 不能选的原因是「在用」而不是某个 App 在运行：照常列在各组里，灰着并写明原因。
    var isInUseBlock: Bool { isRecentlyUsed || isRecentlyActive || isBuildRunning || isProcessRunning || isAVDInUse || isPlaywrightInUse }
    /// 所有项目共用的编译缓存（规则 14）：永远不是建议项。
    var isSharedCache = false
    /// 深处文件太多、没能全部检查（规则 14）：可以手动选，但不预勾，行里要写明「没查完」。
    var deepCheckIncomplete = false

    var group: Group {
        switch owner {
        case .xcode, .simulator: .xcode
        case .claude, .codex, .antigravity, .cursor, .manus, .grok: .aiTools
        case .appUpdates, .chrome, .firefox, .lark, .appleML, .androidStudio: .otherApps
        default: .packageManagers
        }
    }
}

/// 只给建议、或受保护的大目录。
struct DevNotice: Identifiable, Sendable, Equatable {
    /// 同一条目录表项可以有好几项（每个 Android 模拟器一项），所以用路径当 ID。
    var id: String { homeRelativePath }
    let targetID: String
    let homeRelativePath: String
    let owner: DevTarget.Owner
    /// nil：还在计算。这些位置往往极大（模拟器上百 GB、几十万个文件），算完要几十秒，
    /// 不能挡住可以清理的那些先显示出来。
    var size: Int64?
    let isProtected: Bool
    let command: String?
    /// false：不算大小（规则 10），界面上也不显示「计算中」。
    var measuresSize = true

    var name: String { (homeRelativePath as NSString).lastPathComponent }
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

    /// 因为对应 App 正在运行而不能选的项，按 App 汇总：界面上每个 App 只给一条「退出后重新检查」。
    struct BlockedApp: Identifiable, Sendable, Equatable {
        var id: String { bundleID }
        let bundleID: String
        let count: Int
        let size: Int64
    }

    var blockedApps: [BlockedApp] {
        Dictionary(grouping: candidates.filter { $0.blockedBy != nil && !$0.isInUseBlock }, by: { $0.blockedBy! })
            .map { BlockedApp(bundleID: $0.key, count: $0.value.count, size: $0.value.reduce(0) { $0 + $1.size }) }
            .sorted { ($0.size, $0.bundleID) > ($1.size, $1.bundleID) }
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
        .cursor: cursorBundleID,
        .manus: manusBundleID,
        .grok: grokBundleID,
        .lark: larkBundleID,
        .androidStudio: androidStudioBundleID,
    ]
    static let simulatorBundleIDs = ["com.apple.iphonesimulator"]

    // 各 App 真正的 bundle ID（2026-12 从 /Applications/<App>.app/Contents/Info.plist 核对过；规则 7）。
    static let claudeBundleID = "com.anthropic.claudefordesktop"
    static let antigravityBundleID = "com.google.antigravity"
    static let cursorBundleID = "com.todesktop.230313mzl4w4u92"
    /// 「Manus Studio.app」，数据在 Application Support/Manus。
    static let manusBundleID = "im.manus.desktop"
    /// 「Grok Bot.app」。
    static let grokBundleID = "com.anysphere.sand"
    /// 「Lark.app」（飞书国际版），数据在 Application Support/LarkShell。
    static let larkBundleID = "com.electron.lark"
    static let codexBundleID = "com.openai.codex"
    /// 「Trae CN.app」。
    static let traeCNBundleID = "cn.trae.app"
    /// 「Android Studio.app」。
    static let androidStudioBundleID = "com.google.android.studio"

    /// 一个 Electron／Chromium App 的磁盘缓存（规则 7）。`folder` 是 Application Support 下的文件夹名。
    /// `path` 默认是 Application Support 下的 `folder`；Codex 的缓存在 Caches 里，要写明路径。
    static func electronApp(id: String, folder: String, owner: DevTarget.Owner, bundleID: String, path: String? = nil) -> DevTarget {
        DevTarget(id: id, root: .library, path: path ?? "Application Support/" + folder, layout: .electronCaches, owner: owner,
                  handling: .cleanable(preselect: true, minimumAge: 3_600), runningAppBundleIDs: [bundleID])
    }

    // l10n:data-begin
    static let all: [DevTarget] = [
        // Xcode
        DevTarget(id: "xcode.derivedData", root: .library, path: "Developer/Xcode/DerivedData",
                  layout: .eachChild, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 7 * 86_400),
                  runningAppBundleIDs: xcodeBundleIDs,
                  deepActivityScan: true, guardsBuildProcesses: true, sharedCacheChildren: DevTarget.derivedDataSharedCaches,
                  guardsProcessExecutablePath: true, orphanWorkspaceMinimumAge: DevTarget.derivedDataOrphanMinimumAge),
        // 设备支持文件：建议项看「这台设备型号有没有更新的版本」，不看修改时间（那是复制符号的时间，规则 9）。
        DevTarget(id: "xcode.deviceSupport.iOS", root: .library, path: "Developer/Xcode/iOS DeviceSupport",
                  layout: .deviceSupport, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 0), runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "xcode.deviceSupport.watchOS", root: .library, path: "Developer/Xcode/watchOS DeviceSupport",
                  layout: .deviceSupport, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 0), runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "xcode.deviceSupport.tvOS", root: .library, path: "Developer/Xcode/tvOS DeviceSupport",
                  layout: .deviceSupport, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 0), runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "xcode.deviceSupport.visionOS", root: .library, path: "Developer/Xcode/visionOS DeviceSupport",
                  layout: .deviceSupport, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 0), runningAppBundleIDs: xcodeBundleIDs),
        DevTarget(id: "xcode.cache", root: .library, path: "Caches/com.apple.dt.Xcode",
                  layout: .directory, owner: .xcode,
                  handling: .cleanable(preselect: true, minimumAge: 3_600), runningAppBundleIDs: xcodeBundleIDs,
                  deepActivityScan: true),
        // 模拟器设备：这条命令只删已经不能用的设备，往往一点空间也腾不出；整个文件夹的大小不算（规则 10），
        // 每台设备占多少、怎么删，交给「模拟器」页。测试副本也一样：「模拟器」页本来就量它，这里再量一遍
        // 是把同一个文件夹（曾有 1576 个副本、82 GB）在一次检查里读两遍。
        DevTarget(id: "simulator.devices", root: .library, path: "Developer/CoreSimulator/Devices",
                  layout: .directory, owner: .simulator, handling: .advisory(command: "xcrun simctl delete unavailable"),
                  measuresSize: false),
        DevTarget(id: "simulator.testDevices", root: .library, path: "Developer/XCTestDevices",
                  layout: .directory, owner: .simulator, handling: .advisory(command: "xcrun simctl --set testing delete all"),
                  measuresSize: false),
        // 已经不存在的模拟器设备留下的日志（Logs/CoreSimulator/<UDID>）：
        // 不在 Developer/CoreSimulator/Devices 和 Developer/XCTestDevices 里的标准 UUID 子文件夹。
        // 顶层 *.log 文件和非 UUID 目录一律忽略；3 天内改过、或「模拟器」／Xcode 在运行时不能选；超过 7 天算建议项。
        DevTarget(id: "simulator.orphanLogs", root: .library, path: "Logs/CoreSimulator",
                  layout: .childrenNotIn(deviceSets: ["Developer/CoreSimulator/Devices", "Developer/XCTestDevices"]),
                  owner: .simulator, handling: .cleanable(preselect: true, minimumAge: 7 * 86_400),
                  runningAppBundleIDs: simulatorBundleIDs + xcodeBundleIDs,
                  blockIfModifiedWithin: 3 * 86_400),
        DevTarget(id: "xcode.archives", root: .library, path: "Developer/Xcode/Archives",
                  layout: .directory, owner: .xcode, handling: .protected),

        // 包管理器
        DevTarget(id: "npm.cache", root: .npm, path: "_cacache", layout: .directory, owner: .npm,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        // npx 下载的包，每个一个文件夹。MCP 服务器常从这里运行，而 npx 复用缓存时不改动任何文件，
        // 所以「多久没改过」看不出是不是正在跑：只列出、不算建议项，删了下次 npx 会重新下载。
        DevTarget(id: "npm.npx", root: .npm, path: "_npx", layout: .eachChild, owner: .npm,
                  handling: .cleanable(preselect: false, minimumAge: 7 * 86_400)),
        DevTarget(id: "yarn.cache", root: .library, path: "Caches/Yarn", layout: .directory, owner: .yarn,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        // pnpm 的缓存（v11、v12… 以及 pnpm 10 及更早的 metadata-v1.3、metadata-full-v1.3、metadata-ff-v1.3）：
        // 装过的包元数据按版本存，删了下次安装会重新下载。
        // 只认这些子文件夹：`dlx/` 是 `pnpm dlx` 下载的、常被 MCP 服务器直接从里面运行的安装
        // （和 npx 的 `_npx` 一样，复用时不改动任何文件，看不出在用），`lockfile-verified.jsonl` 是校验记录，都不碰。
        DevTarget(id: "pnpm.cache", root: .library, path: "Caches/pnpm",
                  layout: .childrenMatching(pattern: #"^(v[0-9]+|metadata(-[a-z]+)*-v[0-9]+(\.[0-9]+)*)$"#), owner: .pnpm,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        // pnpm 全局存储：links/ 与 projects/ 可能被沙盒外的项目通过符号链接引用，无法安全确认没有项目在用，
        // 只给官方命令 pnpm store prune（由 pnpm 自己判断引用关系），不直接清理。
        DevTarget(id: "pnpm.store", root: .library, path: "pnpm/store",
                  layout: .childrenMatching(pattern: #"^v[0-9]+$"#), owner: .pnpm,
                  handling: .advisory(command: "pnpm store prune")),
        // NuGet 与 Dart pub 缓存：均可重新下载，但重新下载较慢且需要联网，只列出、不算建议项。
        // ~/.nuget、~/.local/share、~/.pub-cache 只通过整个个人文件夹授权访问（规则 11）。
        DevTarget(id: "nuget.packages", root: .nuget, path: "packages", layout: .directory, owner: .nuget,
                  handling: .cleanable(preselect: false, minimumAge: 3_600)),
        DevTarget(id: "nuget.httpCache", root: .local, path: "share/NuGet/http-cache", layout: .directory, owner: .nuget,
                  handling: .cleanable(preselect: false, minimumAge: 3_600)),
        DevTarget(id: "dart.pubCache", root: .pubCache, path: "hosted", layout: .directory, owner: .dart,
                  handling: .cleanable(preselect: false, minimumAge: 3_600)),
        DevTarget(id: "pip.cache", root: .library, path: "Caches/pip", layout: .directory, owner: .pip,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        DevTarget(id: "homebrew.cache", root: .library, path: "Caches/Homebrew", layout: .directory, owner: .homebrew,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        DevTarget(id: "cocoapods.cache", root: .library, path: "Caches/CocoaPods", layout: .directory, owner: .cocoapods,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        DevTarget(id: "go.buildCache", root: .library, path: "Caches/go-build", layout: .directory, owner: .go,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
        // Python 的字节码缓存（pycache_prefix）：下次运行重新生成。
        DevTarget(id: "python.bytecode", root: .library, path: "Caches/com.apple.python", layout: .directory, owner: .python,
                  handling: .cleanable(preselect: true, minimumAge: 86_400)),
        // Cargo：registry/src 是从 registry/cache 里的压缩包解出来的，删了下次构建在本机重新解压；
        // registry/cache 是下载的压缩包，删了要重新下载，只列出；registry/index 和 git/db 不碰。
        // 命令行工具检测不到在不在运行；构建只读这些文件夹、不改它们的修改时间，
        // 所以看 Cargo 自己的使用记录：一天内用过 Cargo 就不算建议项，免得打断正在进行的构建（规则 12）。
        DevTarget(id: "cargo.registrySrc", root: .cargo, path: "registry/src", layout: .directory, owner: .cargo,
                  handling: .cleanable(preselect: true, minimumAge: 86_400),
                  activityMarkers: DevTarget.cargoActivityMarkers),
        DevTarget(id: "cargo.registryCache", root: .cargo, path: "registry/cache", layout: .directory, owner: .cargo,
                  handling: .cleanable(preselect: false, minimumAge: 86_400),
                  activityMarkers: DevTarget.cargoActivityMarkers),
        DevTarget(id: "cargo.gitCheckouts", root: .cargo, path: "git/checkouts", layout: .directory, owner: .cargo,
                  handling: .cleanable(preselect: true, minimumAge: 86_400),
                  activityMarkers: DevTarget.cargoActivityMarkers),
        // Gradle：按版本的缓存（caches/8.9）和下载的依赖（caches/modules-2）删了要重新下载、重新转换，只列出；
        // 守护进程的日志（daemon/8.9）一天没写过就说明没有守护进程在跑，算建议项。
        DevTarget(id: "gradle.versionCaches", root: .gradle, path: "caches",
                  layout: .childrenMatching(pattern: #"^[0-9]+(\.[0-9]+)+$"#), owner: .gradle,
                  handling: .cleanable(preselect: false, minimumAge: 86_400)),
        DevTarget(id: "gradle.modules", root: .gradle, path: "caches/modules-2", layout: .directory, owner: .gradle,
                  handling: .cleanable(preselect: false, minimumAge: 86_400)),
        DevTarget(id: "gradle.daemonLogs", root: .gradle, path: "daemon", layout: .eachChild, owner: .gradle,
                  handling: .cleanable(preselect: true, minimumAge: 86_400)),
        // Android 模拟器：里面装着模拟器里的 App 和数据，只给每台的命令（或用 Android Studio 的 Device Manager 删除）。
        DevTarget(id: "android.avd", root: .android, path: "avd", layout: .childrenWithSuffix(".avd"), owner: .android,
                  handling: .advisory(command: nil), itemCommandTemplate: "avdmanager delete avd -n {name}"),
        // Android 模拟器的快速启动快照（<avd>/snapshots/default_boot）：纯启动加速，删掉只是下次冷启动慢一两分钟，
        // 关闭模拟器时会自动重新生成。同一个文件夹里别的快照是用户自己存的，不列出；userdata 和 sdcard 不碰；
        // 只列出不建议，拿不准是否在用就不能选。
        DevTarget(id: "android.avdSnapshots", root: .android, path: "avd",
                  layout: .childrenWithSuffixSubpath(suffix: ".avd", subpath: "snapshots/default_boot"), owner: .android,
                  handling: .cleanable(preselect: false, minimumAge: 86_400),
                  guardsAVDLock: true),
        // uv 的虚拟环境常常和缓存共用硬链接：删了腾出的空间可能远小于显示的大小，重新下载也慢。只列出。
        DevTarget(id: "uv.cache", root: .dotCache, path: "uv", layout: .directory, owner: .uv,
                  handling: .cleanable(preselect: false, minimumAge: 3_600)),
        // 模型文件受保护；Playwright 浏览器按 `.links/*/browsers.json` 判断孤儿修订版（不预勾、仅移到废纸篓，拿不准全当在用）。
        // `.links` 只在 `playwright install` 时写，项目 B 复用已有浏览器时不会再写：没有活链接不等于没人用。
        // 所以再看一遍有没有进程正从这个文件夹里运行（浏览器、Playwright MCP 服务器），有就不动。
        DevTarget(id: "huggingface.models", root: .dotCache, path: "huggingface", layout: .directory, owner: .huggingface,
                  handling: .protected),
        DevTarget(id: "playwright.browsers", root: .library, path: "Caches/ms-playwright",
                  layout: .playwrightBrowsers, owner: .playwright,
                  handling: .cleanable(preselect: false, minimumAge: 0),
                  guardsProcessExecutablePath: true, trashOnly: true),

        // AI 工具（来自 Kanjo 的规则：缓存随时可删；会话在「AI 会话」页确认后才移走；记忆永远不删）
        // Electron／Chromium App 的磁盘缓存（规则 7），每个 App 由它自己的 bundle ID 守着。
        electronApp(id: "claude.electronCache", folder: "Claude", owner: .claude, bundleID: claudeBundleID),
        electronApp(id: "antigravity.electronCache", folder: "Antigravity", owner: .antigravity, bundleID: antigravityBundleID),
        electronApp(id: "cursor.electronCache", folder: "Cursor", owner: .cursor, bundleID: cursorBundleID),
        electronApp(id: "manus.electronCache", folder: "Manus", owner: .manus, bundleID: manusBundleID),
        electronApp(id: "grok.electronCache", folder: "Grok Bot", owner: .grok, bundleID: grokBundleID),
        // Claude 桌面版 iOS 模拟器的构建输出（规则 13）：DerivedData、共享编译缓存，下次模拟器构建会重新生成（第一次会慢一些）。
        // 文件夹名是项目哈希，每个子文件夹一项。不拿 Claude 主程序和它的 iOS 模拟器小程序守卫（都是整个会话常驻，
        // 会让这两项永远选不了）：看每个子文件夹的 `.last-used`，三天内用过的不能选。
        DevTarget(id: "claude.iosSim.builds", root: .library, path: "Application Support/Claude/simulator-builds",
                  layout: .eachChild, owner: .claude, handling: .cleanable(preselect: false, minimumAge: 3 * 86_400),
                  childActivityFile: ".last-used", orphanProjectFile: ".project"),
        DevTarget(id: "claude.iosSim.cache", root: .library, path: "Application Support/Claude/simulator-build-cache",
                  layout: .eachChild, owner: .claude, handling: .cleanable(preselect: false, minimumAge: 3 * 86_400),
                  childActivityFile: ".last-used"),
        // Claude Cowork 虚拟机镜像：只列明确的 5 个可重新下载镜像文件，绝不碰 sessiondata.img、machineIdentifier、
        // gvisorMacAddress、vmIP、.cowork-adopted 和 .*.origin。不预勾、仅移到废纸篓、Claude 运行时不能选。
        DevTarget(id: "claude.coworkVM", root: .library, path: "Application Support/Claude/vm_bundles/claudevm.bundle",
                  layout: .namedChildren(["rootfs.img", "rootfs.img.zst", "initrd", "initrd-micro", "vmlinuz"]),
                  owner: .claude, handling: .cleanable(preselect: false, minimumAge: 7 * 86_400),
                  runningAppBundleIDs: [claudeBundleID], trashOnly: true),
        // Claude 桌面版缓存的 Claude Code 与 VM 版本目录：只看子目录（忽略 predownload-version 和 .sdk-version），
        // 保留最新、不预勾，Claude 运行时或有进程可执行文件位于目录内时不能选。
        DevTarget(id: "claude.code", root: .library, path: "Application Support/Claude/claude-code",
                  layout: .eachChildExceptNewest, owner: .claude,
                  handling: .cleanable(preselect: false, minimumAge: 7 * 86_400),
                  runningAppBundleIDs: [claudeBundleID], guardsProcessExecutablePath: true),
        DevTarget(id: "claude.codeVM", root: .library, path: "Application Support/Claude/claude-code-vm",
                  layout: .eachChildExceptNewest, owner: .claude,
                  handling: .cleanable(preselect: false, minimumAge: 7 * 86_400),
                  runningAppBundleIDs: [claudeBundleID], guardsProcessExecutablePath: true),
        // Cursor 每个版本留一份编译好的代码缓存，只有最新的那个在用（规则 8）。旧版本的跟 Cursor 运行与否无关。
        DevTarget(id: "cursor.cachedData", root: .library, path: "Application Support/Cursor/CachedData",
                  layout: .eachChildExceptNewest, owner: .cursor, handling: .cleanable(preselect: true, minimumAge: 86_400)),
        // cursor-agent 旧版本（~/.local/share/cursor-agent/versions）：以 ~/.local/bin/{cursor-agent,agent} 符号链接指向为准，
        // 无法解析时不猜测最新、直接返回空；隐藏的半成品下载只在超过 7 天后列出；不预勾、有进程从目录内运行时不能选。
        DevTarget(id: "cursor.agentVersions", root: .local, path: "share/cursor-agent/versions",
                  layout: .versionedDirsExcludingSymlinkTargets(symlinks: ["bin/cursor-agent", "bin/agent"],
                                                               includeHiddenOlderThan: 7 * 86_400),
                  owner: .cursor, handling: .cleanable(preselect: false, minimumAge: 14 * 86_400),
                  guardsProcessExecutablePath: true),
        DevTarget(id: "antigravity.appCache", root: .library, path: "Caches/com.google.antigravity",
                  layout: .directory, owner: .antigravity, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: [antigravityBundleID]),
        DevTarget(id: "codex.logs", root: .codex, path: "logs", layout: .directory, owner: .codex,
                  handling: .cleanable(preselect: true, minimumAge: 86_400),
                  runningAppBundleIDs: ["com.openai.codex"]),
        DevTarget(id: "codex.sessions", root: .codex, path: "sessions", layout: .directory, owner: .codex,
                  handling: .advisory(command: nil)),
        DevTarget(id: "antigravity.cache", root: .gemini, path: ".",
                  layout: .matchingChildren(prefixes: ["antigravity", "gemini-cli"], subpath: "cache"),
                  owner: .antigravity, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["com.google.antigravity"]),
        // Antigravity 脑区 scratch 里按内容识别的 Xcode DerivedData（深度 <= 2）：不碰 brain 其他内容和 .system_generated；
        // 含 .git 的跳过；所属对话 1 小时内活跃时不可选；构建进程运行时不可选；不预勾、仅移到废纸篓。
        DevTarget(id: "antigravity.scratchDerivedData", root: .gemini, path: ".",
                  layout: .antigravityScratchDerivedData, owner: .antigravity,
                  handling: .cleanable(preselect: false, minimumAge: 0),
                  guardsBuildProcesses: true, trashOnly: true),
        // Codex 桌面版的 Chromium 磁盘缓存在 Caches/Codex 里：实测只有 Default 和 codex-browser-app 两个配置文件夹，
        // 里面都是 Cache、Code Cache 之类，没有可执行文件；真正的数据在 Application Support/Codex，不碰。
        // 只认这两个文件夹下 `electronCacheSubpaths` 列出的缓存子目录（含 Default/Partitions/*），
        // Caches/Codex 里其他任何东西都不在目录表里，不会被列出。Codex 运行时不能选。
        electronApp(id: "codex.electronCache.default", folder: "Codex", owner: .codex, bundleID: codexBundleID,
                    path: "Caches/Codex/Default"),
        electronApp(id: "codex.electronCache.browserApp", folder: "Codex", owner: .codex, bundleID: codexBundleID,
                    path: "Caches/Codex/codex-browser-app"),

        // 其他 App
        // App 自动更新下载好的安装包：Electron 的「*-updater」、Squirrel 的「*.ShipIt」。删了只是下次更新重新下载。
        // ShipIt 在 App 退出时安装更新：App 运行时不动它的文件夹；刚下载的（一天内）可能正等着安装，只列出。
        DevTarget(id: "updates.electron", root: .library, path: "Caches", layout: .childrenWithSuffix("-updater"),
                  owner: .appUpdates, handling: .cleanable(preselect: true, minimumAge: 86_400)),
        DevTarget(id: "updates.shipit", root: .library, path: "Caches", layout: .childrenWithSuffix(".ShipIt"),
                  owner: .appUpdates, handling: .cleanable(preselect: true, minimumAge: 86_400),
                  appBundleIDFromChildSuffix: ".ShipIt"),
        // 待安装的更新包（如 WorkBuddy 的 *.BundleMigration）：包含下载的包、解压后的新版本和旧版本备份，
        // 可能是还没应用的更新，只列出不建议，且对应 App 运行时不能选。
        DevTarget(id: "updates.bundleMigration", root: .library, path: "Caches", layout: .childrenWithSuffix(".BundleMigration"),
                  owner: .appUpdates, handling: .cleanable(preselect: false, minimumAge: 7 * 86_400),
                  appBundleIDFromChildSuffix: ".BundleMigration"),
        // GoogleUpdater 下载的更新包缓存（crx_cache）：不碰旁边带版本号的程序目录和 Current 符号链接。
        // 只列出不建议；一小时内有改动说明更新器正在工作，直接跳过。
        DevTarget(id: "updates.googleUpdater", root: .library, path: "Application Support/Google/GoogleUpdater/crx_cache",
                  layout: .directory, owner: .appUpdates, handling: .cleanable(preselect: false, minimumAge: 86_400),
                  skipIfModifiedWithin: 3_600),
        // Trae CN 的 electron-updater 更新包文件夹不带「-updater」后缀，单独列一条并用它的 bundle ID 守卫。
        DevTarget(id: "updates.traeCN", root: .library, path: "Caches/Trae CN", layout: .directory,
                  owner: .appUpdates, handling: .cleanable(preselect: true, minimumAge: 86_400),
                  runningAppBundleIDs: [traeCNBundleID]),
        // Neural Engine／CoreML 编译模型缓存：跳过 com.apple.* 系统进程和受保护的 Playwright 浏览器；父目录名是进程名而不是 bundle ID，
        // 所以只列出不建议、至少闲置 1 天（往深处检查修改时间），并在该进程运行时阻止清理。
        DevTarget(id: "appleML.e5bundlecache", root: .library, path: "Caches",
                  layout: .grandchildNamed("com.apple.e5rt.e5bundlecache", excludingPrefixes: ["com.apple.", "ms-playwright"]),
                  owner: .appleML, handling: .cleanable(preselect: false, minimumAge: 86_400),
                  deepActivityScan: true, guardsParentProcessName: true),
        // Lark（飞书）下载好、等着安装的更新：整个 update 文件夹一起算一项——update.task 记着要装 update.noindex 里的包，
        // 只删包会留下指向空处的安装任务。里面还有更新程序 darwin-updater，删了要靠 Lark 下次更新时重新下载，
        // 所以只列出、不算建议项；Lark 运行时不能选。
        DevTarget(id: "lark.update", root: .library, path: "Application Support/LarkShell/update", layout: .directory,
                  owner: .lark, handling: .cleanable(preselect: false, minimumAge: 7 * 86_400),
                  runningAppBundleIDs: [larkBundleID]),
        // 浏览器：只碰磁盘缓存子目录，不碰配置文件。
        DevTarget(id: "chrome.cache", root: .library, path: "Caches/Google/Chrome",
                  layout: .matchingChildren(prefixes: ["Default", "Profile "], subpath: "Cache"),
                  owner: .chrome, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["com.google.Chrome"]),
        DevTarget(id: "chrome.codeCache", root: .library, path: "Caches/Google/Chrome",
                  layout: .matchingChildren(prefixes: ["Default", "Profile "], subpath: "Code Cache"),
                  owner: .chrome, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["com.google.Chrome"]),
        // Android Studio 的索引与缓存：只碰 index 和 caches，不碰 plugins、gmaven.index 或 Application Support 设置。
        DevTarget(id: "androidStudio.index", root: .library, path: "Caches/Google",
                  layout: .matchingChildren(prefixes: ["AndroidStudio"], subpath: "index"),
                  owner: .androidStudio, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: [androidStudioBundleID]),
        DevTarget(id: "androidStudio.caches", root: .library, path: "Caches/Google",
                  layout: .matchingChildren(prefixes: ["AndroidStudio"], subpath: "caches"),
                  owner: .androidStudio, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: [androidStudioBundleID]),
        DevTarget(id: "firefox.cache", root: .library, path: "Caches/Firefox/Profiles",
                  layout: .matchingChildren(prefixes: [""], subpath: "cache2"),
                  owner: .firefox, handling: .cleanable(preselect: true, minimumAge: 3_600),
                  runningAppBundleIDs: ["org.mozilla.firefox"]),
        DevTarget(id: "swiftpm.cache", root: .library, path: "Caches/org.swift.swiftpm", layout: .directory, owner: .swiftpm,
                  handling: .cleanable(preselect: true, minimumAge: 3_600)),
    ]
    // l10n:data-end
}
