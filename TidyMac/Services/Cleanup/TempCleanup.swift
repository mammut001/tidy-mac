import AppKit
import Darwin
import Foundation

// 「临时文件」清理：/tmp 和系统给你的临时文件夹里，AI 助手、构建脚本、App 更新留下的东西。
//
// 规矩（见 TempCleanupTests）：
// 1. 只看这两个文件夹的第一层（Claude Code 的「claude-<uid>」再往下一层，按项目列；
//    它的会话目录「claude-<uid>/s」再往下一层，每个会话一行，不合成一大行）。
// 2. 只碰你自己的文件（属主是你）；系统的（com.apple.*、隐藏的、套接字）不碰。
// 3. 三天内还在改的不能选（可能正在用）；一周没动过的算建议项。看整个目录里最新的改动（最多看 5 万项），
//    非模块缓存还要看根项来到这里的时间（ctime，防 mv／tar／cp -p 保留旧修改时间）；
//    看不完或读不出时间的当作还在用、不能选（新改的可能正好在没看到的那部分）。
// 4. 移到废纸篓，或经你确认后直接删除；动之前再核对：还在原处、不是符号链接、仍然够旧、里面没有 git 工作树
//    （核对时查不完，同样不动）。直接删除中途失败的，重新量一遍，按实际删掉的记。
// 5. 里面有 git 工作树（往下几层有「.git」文件）的一行永远不能选，请到「Git 工作树」里清理：
//    直接扔掉工作树会丢掉没合并的改动，git 的登记也会错乱。文件夹太多、没找完就停下的，
//    当作可能有：同样不能选，也不算建议项。
//    里面有普通 git 仓库（「.git」是文件夹）的，或搜索深度之外还有未打开的子文件夹（可能藏着仓库）的，
//    没推送的提交和暂存只在本地：永远不算建议项，也不能直接删除，只能移到废纸篓（可以「放回原处」）；
//    确认框和这一行都会说明。
// 6. Claude Code 的会话目录（claude-<uid>/s/<id>）看整个目录里最新的改动（最多看 5 万项），
//    一天内改过的算还在用；看不完的当作还在用、不能选（新改的可能正好在没看到的那部分）；
//    系统重启时本来就会清掉，所以从不算建议项。
// 7. 系统临时文件夹：沙盒里系统给的是「…/T/<本 App 的 bundle ID>」，要换成它的上一级「…/T」。
// 8. 系统缓存文件夹（…/C，`.userCache`）：里面全是各 App 和系统自己的缓存，只认「clang/ModuleCache」
//    下的一层哈希文件夹（命令行 clang / swiftc 的模块缓存，下次编译会自动重建），每个哈希文件夹一行；
//    其余一律不列。整个文件夹里最新的改动要超过三天才能选、超过 14 天才算建议项；
//    正在运行编译器（或查不出来）时，这些行全部不能选。
// 9. 有程序正从这个文件夹里运行（可执行文件、命令行参数里的路径、工作目录落在里面）时不动：
//    跑了一周没写文件的开发服务器、数据库、脚本，删掉就是它正在用的程序和目录。
//    进程表读不出来（有进程不让看）时不整批挡住，只挡确认在用的（同项目构建产物那一页）。

enum TempRoot: String, CaseIterable, Codable, Sendable, Identifiable {
    /// /private/tmp
    case shared
    /// 系统给你的临时文件夹（/var/folders/…/T）。
    case user
    /// 系统给你的缓存文件夹（/var/folders/…/C），只看里面的 clang/ModuleCache（规则 8）。
    case userCache

    var id: String { rawValue }

    /// 真实路径。
    var url: URL {
        switch self {
        case .shared:
            return URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        case .user:
            return Self.userFolder(_CS_DARWIN_USER_TEMP_DIR, fallback: NSTemporaryDirectory())
        case .userCache:
            return Self.userFolder(_CS_DARWIN_USER_CACHE_DIR, fallback: nil)
        }
    }

    /// confstr 给的用户文件夹，去掉沙盒加的 bundle ID 那一层。拿不到缓存文件夹时（没有备用路径）给一个不存在的路径，
    /// 这样扫描什么也找不到，而不是退到别的文件夹。
    private static func userFolder(_ name: Int32, fallback: String?) -> URL {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(name, &buffer, buffer.count)
        guard let path = length > 0 ? String(cString: buffer) : fallback else {
            return URL(fileURLWithPath: "/private/var/empty/TidyMac-no-user-cache", isDirectory: true)
        }
        return URL(fileURLWithPath: userTempPath(path, bundleID: Bundle.main.bundleIdentifier), isDirectory: true)
            .resolvingSymlinksInPath()
    }

    /// 规则 7：沙盒里 confstr 给的是「…/T/<bundle ID>」（只属于本 App），真正的临时文件夹是它的上一级。
    static func userTempPath(_ path: String, bundleID: String?) -> String {
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        if let bundleID, !bundleID.isEmpty, url.lastPathComponent == bundleID {
            return url.deletingLastPathComponent().path
        }
        return url.path
    }

    var displayPath: String {
        switch self {
        case .shared: "/tmp"
        case .user: String(localized: "系统临时文件夹")
        case .userCache: String(localized: "系统缓存文件夹")
        }
    }
}

struct TempItem: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case claudeScratch
        case appUpdate
        case buildCache
        /// 命令行 clang / swiftc 的模块缓存（系统缓存文件夹里的 clang/ModuleCache/<哈希>，规则 8）。
        case compilerModuleCache
        case other
    }

    var id: String { root.rawValue + ":" + relativePath }
    let root: TempRoot
    /// 相对根的路径（「gaokao-mobile-ci.jyV1TU」「claude-501/-Users-me-proj」）。
    let relativePath: String
    let kind: Kind
    let size: Int64
    let lastModified: Date
    /// 还在改（一般三天内；Claude Code 会话目录一天内）：不能选。
    let isRecent: Bool
    let isPreselected: Bool
    /// 里面有 git 工作树：永远不能选，要到「Git 工作树」里清理（规则 5）。
    var isGitWorktree: Bool = false
    /// Claude Code 的一个会话目录（claude-<uid>/s/<id>，规则 6）。
    var isClaudeSession: Bool = false
    /// 东西太多，没查完是否还在用、有没有 git 工作树：当作可能在用，不能选（规则 5、6）。
    var isTooLargeToCheck: Bool = false
    /// 里面有普通 git 仓库（.git 是文件夹）：没推送的提交只在本地。不算建议项，只能移到废纸篓（规则 5）。
    var hasGitRepository: Bool = false
    /// 系统缓存文件夹里的模块缓存，而现在有编译器在运行（或查不出来）：可能正在读写，不能选（规则 8）。
    var isCompilerRunning: Bool = false

    var name: String { (relativePath as NSString).lastPathComponent }
    /// 能不能勾选。
    var isSelectable: Bool { !isRecent && !isGitWorktree && !isTooLargeToCheck && !isCompilerRunning }
    /// 给人看的完整路径（「/tmp/claude-501/s/123」）。
    var displayPath: String {
        switch root {
        case .shared: "/tmp/" + relativePath
        case .user, .userCache: root.url.appendingPathComponent(relativePath).path
        }
    }
}

struct TempScanner: Sendable {
    static let recentWindow: TimeInterval = 3 * 86_400
    static let preselectAge: TimeInterval = 7 * 86_400
    /// Claude Code 会话目录：一天内改过算还在用（规则 6）。
    static let sessionRecentWindow: TimeInterval = 86_400
    /// 模块缓存：整个文件夹 14 天没写过才算建议项（规则 8；三天内的不能选，沿用 `recentWindow`）。
    static let moduleCachePreselectAge: TimeInterval = 14 * 86_400
    /// 会话目录最多看这么多项来找最新的改动时间；看不完的当作还在用（规则 6）。
    static let deepScanLimit = 50_000
    /// 找 git 工作树最多看这么多个文件夹；找不完的当作可能有（规则 5）。
    static let worktreeSearchBudget = 5_000
    /// 找 git 工作树最多往下几层（「s/<id>/scratchpad/wt/<名字>/.git」是第 4 层）。
    static let worktreeSearchDepth = 4
    /// 同时量几项：电脑本来就可能因为磁盘读写卡住，不要再一下子全开。
    static let maxParallel = DiskWalk.maxParallel

    /// 量一项的大小。第二个参数是取消检查：取消后尽快返回，返回值此时不能当最终大小。
    var sizer: FolderSizer = { url, isCancelled in
        (try? FileInspection.fileType(at: url)) == .directory
            ? DevCacheScanner.allocatedSize(url, isCancelled: isCancelled)
            : Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }
    var ownerID: uid_t = getuid()
    /// 扫描和动之前核对用的上限（测试里调小）。
    var deepLimit: Int = Self.deepScanLimit
    var worktreeBudget: Int = Self.worktreeSearchBudget
    /// 现在有没有编译器在运行；查不出来也当作有（规则 8）。测试里替换。
    var compilerRunning: @Sendable () -> Bool = { TempScanner.isCompilerRunning() }
    /// 可选的列举替代函数（测试里用来确认每个根只列一次，或模拟列表变化）。
    var entriesProvider: (@Sendable (URL, TempRoot?) -> [String])? = nil
    /// 正在运行进程用到的路径（可执行文件、参数里的路径、工作目录）；读不出来时返回 nil。测试里可以换掉。
    var runningProcessUsage: @Sendable () -> [DevCacheScanner.ProcessUsage]? = { DevCacheScanner.runningProcessUsages() }
    /// 根项来到这个临时目录的时间（默认取根项自己的 ctime）。
    /// `mv`、`tar`、`cp -p` 会保留旧的修改时间，但会刷新根项的 ctime；只看根项、不看子项的 ctime，
    /// 避免硬链接、改权限或扩展属性让旧文件夹显得像刚改过。返回 nil（读不出来）时按「刚来到」处理。
    /// 测试里可替换（回拨 mtime 改不了 ctime）。
    var arrivalDate: @Sendable (URL) -> Date? = { try? FileInspection.version(at: $0).statusChangedAt }

    /// 找 git 工作树的结果。
    enum WorktreeSearch: Sendable, Equatable {
        /// 找完了，没有。
        case none
        /// 有。
        case found
        /// 没有工作树，但有普通 git 仓库（.git 是文件夹）：只能移到废纸篓，不算建议项。
        case repository
        /// 到了搜索深度上限，下面还有未打开的非跳过文件夹（可能藏着 git 仓库）：按 `.repository` 对待，只能移到废纸篓，不算建议项。
        case deeper
        /// 文件夹太多，没找完：当作可能有。
        case unknown
    }

    /// Claude Code 的临时目录：「claude-<uid>」。
    var claudeFolder: String { "claude-\(ownerID)" }

    /// 「claude-<uid>/s/<id>」：Claude Code 的一个会话目录。
    func isClaudeSession(_ relativePath: String) -> Bool {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0] == claudeFolder && parts[1] == Self.sessionsFolder
    }

    // l10n:data-begin
    /// 系统缓存文件夹里只看这一条路径（规则 8）。
    static let moduleCachePath = ["clang", "ModuleCache"]
    /// 算作编译器的进程名（内核只记前 16 个字符）：clang 和 clang-17 之类按前缀，其余要完全一样。
    /// 不用「swift」前缀：Xcode 开着时 swift-plugin-server 之类会一直在，那样这一页永远选不了。
    static let compilerProcessPrefix = "clang"
    static let compilerProcessNames: Set<String> = [
        "swift", "swiftc", "swift-frontend", "swift-driver", "swift-build", "swift-test", "swift-package",
        "swift-autolink-e", "c++", "cc", "ld", "ld-prelink",
    ]
    /// 构建工具的进程名（不含上面的编译器）。只给开发者空间的 DerivedData 用，不影响临时文件页的模块缓存规则：
    /// XCBBuildService 会在 Xcode 开着时一直在，放进编译器集合会让那一页永远选不了。
    static let buildToolProcessNames: Set<String> = ["xcodebuild", "XCBBuildService", "SWBBuildService"]
    /// 真正在构建才会出现的构建工具（项目构建产物只看这些）：Xcode 一开着，XCBBuildService、SWBBuildService 就一直在。
    static let projectBuildToolProcessNames: Set<String> = ["xcodebuild"]
    /// Claude Code 把每个会话的临时目录放在「claude-<uid>/s/<id>」。
    static let sessionsFolder = "s"
    /// 找 git 工作树时不往里钻的文件夹：依赖和构建输出，里面不会有工作树，却有成千上万个子文件夹。
    static let worktreeSearchSkipped: Set<String> = [".git", "node_modules", "target", ".build", "DerivedData", ".next"]

    static func kind(of name: String, inClaudeFolder: Bool) -> TempItem.Kind {
        if inClaudeFolder { return .claudeScratch }
        if name.contains(".ShipIt") || name.hasSuffix("-updater") || name.hasPrefix("update-") { return .appUpdate }
        if ["node-compile-cache", "go-build", "swift-build", "clang", "xcrun_db", "TemporaryItems"].contains(name)
            || name.hasPrefix("metro-") || name.hasPrefix("haste-map") || name.hasPrefix("jest_") {
            return .buildCache
        }
        return .other
    }

    /// 不碰的：系统的、隐藏的。
    static func isExcluded(_ name: String) -> Bool {
        name.hasPrefix(".") || name.hasPrefix("com.apple.") || name.hasPrefix("powerlog") || name.hasPrefix("launchd")
            || ["TemporaryItems", "Cleanup At Startup", "mds", "tmp", "boost_interprocess"].contains(name)
    }
    // l10n:data-end

    func isOwned(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_uid == ownerID
    }

    /// 系统缓存文件夹里的项：「clang/ModuleCache/<哈希>」，只列你自己的、真实的（非符号链接）、不隐藏的文件夹（规则 8）。
    /// 路径上的每一层也必须是你自己的真实文件夹。
    func moduleCacheEntries(in root: URL) -> [String] {
        var directory = root
        for component in Self.moduleCachePath {
            directory = directory.appendingPathComponent(component, isDirectory: true)
            guard (try? FileInspection.fileType(at: directory)) == .directory, isOwned(directory) else { return [] }
        }
        let prefix = Self.moduleCachePath.joined(separator: "/")
        return listed(directory).compactMap { name in
            let url = directory.appendingPathComponent(name)
            guard (try? FileInspection.fileType(at: url)) == .directory, isOwned(url) else { return nil }
            return prefix + "/" + name
        }
    }

    /// 内核进程表里有没有编译器在运行。读不出来时返回 true（保守：当作有）。
    static func isCompilerRunning() -> Bool {
        guard let names = runningProcessNames() else { return true }
        return names.contains(where: isCompilerName)
    }

    /// 内核进程表里有没有编译器或构建工具（xcodebuild 等）在运行。读不出来时返回 true（保守：当作有）。
    /// 开发者空间用它挡住 DerivedData：构建写的是深处的文件，文件夹自己的修改时间看不出来。
    static func isBuildRunning() -> Bool {
        isBuildRunning(among: runningProcessNames())
    }

    /// `names` 里有没有编译器或构建工具；`nil`（进程表读不出来）当作有。
    static func isBuildRunning(among names: [String]?) -> Bool {
        guard let names else { return true }
        return names.contains { isCompilerName($0) || buildToolProcessNames.contains($0) }
    }

    /// 项目构建产物用：只看真正的编译器和 xcodebuild、swift-build，不算常驻的 XCBBuildService、SWBBuildService。
    /// Xcode 一开着这两个服务就一直在（见上面的说明），算进来会让旧项目的 .build 和构建数据永远清不掉。
    /// 读不出进程表时照旧当作有。
    static func isProjectBuildRunning() -> Bool {
        isProjectBuildRunning(among: runningProcessNames())
    }

    static func isProjectBuildRunning(among names: [String]?) -> Bool {
        guard let names else { return true }
        return names.contains { isCompilerName($0) || projectBuildToolProcessNames.contains($0) }
    }

    /// 内核进程表里所有进程的名字；读不出来时返回 nil。
    static func runningProcessNames() -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        // 查询和读取之间进程数会变，多留一些余量。
        var capacity = size + size / 4 + MemoryLayout<kinfo_proc>.stride * 16
        var buffer = [UInt8](repeating: 0, count: capacity)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &capacity, nil, 0) == 0 else { return nil }
        let count = capacity / MemoryLayout<kinfo_proc>.stride
        guard count > 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> [String] in
            (0..<count).map { index in
                let info = raw.loadUnaligned(fromByteOffset: index * MemoryLayout<kinfo_proc>.stride, as: kinfo_proc.self)
                return withUnsafePointer(to: info.kp_proc.p_comm) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
                }
            }
        }
    }

    static func isCompilerName(_ name: String) -> Bool {
        name.hasPrefix(compilerProcessPrefix) || compilerProcessNames.contains(name)
    }

    /// 某个根下要列的项（相对路径）。
    func entries(in root: URL, kind: TempRoot? = nil) -> [String] {
        if kind == .userCache { return moduleCacheEntries(in: root) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var result: [String] = []
        for name in names.sorted() where !Self.isExcluded(name) {
            let url = root.appendingPathComponent(name)
            guard let type = try? FileInspection.fileType(at: url), type == .directory || type == .regular,
                  isOwned(url) else { continue }
            if name == claudeFolder, type == .directory {
                for child in listed(url) {
                    let childURL = url.appendingPathComponent(child)
                    guard let childType = try? FileInspection.fileType(at: childURL),
                          childType == .directory || childType == .regular, isOwned(childURL) else { continue }
                    if child == Self.sessionsFolder, childType == .directory {
                        // 规则 1：每个会话一行。
                        for session in listed(childURL) {
                            let sessionURL = childURL.appendingPathComponent(session)
                            guard let sessionType = try? FileInspection.fileType(at: sessionURL),
                                  sessionType == .directory || sessionType == .regular, isOwned(sessionURL) else { continue }
                            result.append(name + "/" + child + "/" + session)
                        }
                    } else {
                        result.append(name + "/" + child)
                    }
                }
            } else {
                result.append(name)
            }
        }
        return result
    }

    /// 不隐藏的子项，按名字排序。
    private func listed(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted().filter { !$0.hasPrefix(".") }
    }

    /// 规则 6：整个目录里最新的改动时间（自身和所有子项，不跟随符号链接）。最多看 `limit` 项；
    /// 超过就返回 nil（看不完：新改的可能正好在没看到的那部分，调用方要当作还在用）。
    /// 取消时也返回 nil（按「看不完」处理，调用方本来就会丢掉被取消的结果）。
    static func deepLastModified(_ url: URL, limit: Int = deepScanLimit,
                                 isCancelled: @Sendable () -> Bool = { false }) -> Date? {
        var latest = (try? FileInspection.version(at: url).modifiedAt) ?? .distantPast
        guard (try? FileInspection.fileType(at: url)) == .directory,
              let enumerator = FileManager.default.enumerator(
                  at: url, includingPropertiesForKeys: [.contentModificationDateKey], options: [],
                  errorHandler: { _, _ in true })
        else { return latest }
        var seen = 0
        for case let item as URL in enumerator {
            seen += 1
            if seen > limit || isCancelled() { return nil }
            if let date = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date > latest {
                latest = date
            }
        }
        return latest
    }

    /// 规则 5：有没有工作树，或者没找完（这两种都不能动）。
    static func containsGitWorktree(_ url: URL, depth: Int = worktreeSearchDepth,
                                    budget: Int = worktreeSearchBudget) -> Bool {
        let result = searchGitWorktree(url, depth: depth, budget: budget)
        return result == .found || result == .unknown
    }

    /// 规则 5：往下 `depth` 层里有没有「.git」文件（git 工作树、子模块的标志，`.found`），
    /// 或「.git」文件夹（普通仓库，`.repository`；工作树和没找完的优先）。
    /// 到了 `depth` 层还有未打开的非跳过子文件夹时返回 `.deeper`（里面可能有普通仓库，按 `.repository` 限制权限）。
    /// 不跟随符号链接，不进依赖和构建输出；最多看 `budget` 个文件夹，超过就是 `.unknown`。
    /// 取消时同样是 `.unknown`（保守：没找完就当作可能有；被取消的扫描结果本来就会被丢掉）。
    ///
    /// `.git` 文件指向的东西已经跟着这个文件夹一起没了（源仓库被删），或者本来就在这个文件夹里
    /// （脚本在一个临时文件夹里同时建了仓库和工作树）时，按普通仓库对待（`.repository`：不算建议项、只能移到废纸篓）：
    /// 「Git 工作树」页只找个人文件夹里的仓库，那种条目在那里永远清不掉。
    static func searchGitWorktree(_ url: URL, depth: Int = worktreeSearchDepth,
                                  budget: Int = worktreeSearchBudget,
                                  isCancelled: @Sendable () -> Bool = { false }) -> WorktreeSearch {
        guard (try? FileInspection.fileType(at: url)) == .directory else { return .none }
        var level: [URL] = [url]
        var visited = 0
        var sawRepository = false
        var sawDeeper = false
        for current in 0...depth {
            var next: [URL] = []
            for directory in level {
                visited += 1
                if visited > budget || isCancelled() { return .unknown }
                let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                var hasHeadFile = false
                var hasObjectsDir = false
                var hasRefsDir = false
                for name in names {
                    let child = directory.appendingPathComponent(name)
                    let type = try? FileInspection.fileType(at: child)
                    // 死链接或自己在这个文件夹里的工作树：继续找，同一个文件夹里可能还有指向外面的活仓库。
                    if name == ".git", type == .regular {
                        if isDeadOrSelfContainedGitdir(child, searchRoot: url) { sawRepository = true } else { return .found }
                    }
                    if name == ".git", type == .directory { sawRepository = true }
                    // 裸 git 仓库（git init --bare）没有 .git，而是直接放 HEAD 文件和 objects、refs 文件夹。
                    if name == "HEAD", type == .regular { hasHeadFile = true }
                    if name == "objects", type == .directory { hasObjectsDir = true }
                    if name == "refs", type == .directory { hasRefsDir = true }
                    if type == .directory, !worktreeSearchSkipped.contains(name) {
                        if current < depth {
                            next.append(child)
                        } else {
                            sawDeeper = true
                        }
                    }
                }
                if hasHeadFile && hasObjectsDir && hasRefsDir { sawRepository = true }
            }
            level = next
            if level.isEmpty { break }
        }
        if sawRepository { return .repository }
        return sawDeeper ? .deeper : .none
    }

    /// `.git` 文件里的 `gitdir:` 指向的东西已经跟着这个临时项一起没了：目标就在这个项里面
    /// （脚本在一个临时文件夹里同时建了仓库和工作树），或者经 `DevCacheScanner.workspaceIsMissing`
    /// 确认路径确实不存在（上级可列举或位于系统临时目录、且外接盘已挂载）。
    ///
    /// 其余情况一律 false（当作还连着活仓库）：读不懂、被沙箱拒绝（EPERM／EACCES）、
    /// TCC 保护目录返回不可信的 ENOENT、其他错误、外接磁盘没连接。不确定就不动。
    static func isDeadOrSelfContainedGitdir(
        _ file: URL,
        searchRoot: URL,
        lstatMode: (String) -> DevCacheScanner.PathStatResult = DevCacheScanner.lstatMode,
        canListDirectory: (String) -> Bool = DevCacheScanner.canListDirectory
    ) -> Bool {
        guard let target = gitdirTarget(of: file) else { return false }
        let targetPaths = pathVariants(target)
        // (a) 目标就在这个项里面：整项扔掉不会牵连别处，按普通仓库处理即可。
        for root in pathVariants(searchRoot.standardizedFileURL.path) {
            if targetPaths.contains(where: { $0 == root || $0.hasPrefix(root + "/") }) { return true }
        }
        // (b) 复用 workspaceIsMissing：处理未挂载卷、逐层要求 ENOENT，且只在所在目录可列举或为系统临时目录时才信任。
        return DevCacheScanner.workspaceIsMissing(target, lstatMode: lstatMode, canListDirectory: canListDirectory)
    }

    /// `.git` 文件里 `gitdir:` 后面的绝对路径（相对路径按文件所在文件夹解析）；读不懂返回 nil。
    private static func gitdirTarget(of file: URL) -> String? {
        guard let data = try? Data(contentsOf: file), data.count <= 4_096,
              let text = String(data: data, encoding: .utf8),
              let line = text.split(separator: "\n", omittingEmptySubsequences: true).first
        else { return nil }
        let prefix = "gitdir:"
        guard line.hasPrefix(prefix) else { return nil }
        let raw = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty, !raw.contains("\0") else { return nil }
        let base = file.deletingLastPathComponent()
        let url = raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : URL(fileURLWithPath: raw, relativeTo: base)
        return url.standardizedFileURL.path
    }

    /// 同一个路径的两种写法：`/tmp` 与 `/private/tmp`、`/var` 与 `/private/var`。
    private static func pathVariants(_ path: String) -> [String] {
        if path.hasPrefix("/private/") { return [path, String(path.dropFirst("/private".count))] }
        if path.hasPrefix("/tmp/") || path.hasPrefix("/var/") { return [path, "/private" + path] }
        return [path]
    }

    /// 有没有正在运行的进程从 `folder` 里运行、或者在用它：可执行文件、命令行参数里的路径、
    /// 或者工作目录落在文件夹里（这里每个进程都看工作目录，不只解释器——临时文件夹里的程序
    /// 可能是个 `./server` 或别的自定义二进制）。`usages` 为 nil（进程表读不出来）时返回 nil（不能确认）。
    static func isFolderInUse(_ folder: URL, usages: [DevCacheScanner.ProcessUsage]?) -> Bool? {
        guard let usages else { return nil }
        let aliases = folderAliases(folder)
        func inside(_ path: String) -> Bool {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            let variants = pathVariants(standardized)
            return aliases.contains { alias in variants.contains { $0 == alias || $0.hasPrefix(alias + "/") } }
        }
        for usage in usages {
            if inside(usage.executable) { return true }
            if usage.argumentPaths.contains(where: inside) { return true }
            if let workingDirectory = usage.workingDirectory, inside(workingDirectory) { return true }
        }
        return false
    }

    /// 文件夹本身的几种写法：标准路径、`/private` 的写法，以及解析符号链接之后的（测试临时目录常见）。
    /// 只解析文件夹本身，不解析里面的东西。
    private static func folderAliases(_ url: URL) -> [String] {
        var aliases = pathVariants(url.standardizedFileURL.path)
        for alias in pathVariants(url.resolvingSymlinksInPath().path) where !aliases.contains(alias) {
            aliases.append(alias)
        }
        return aliases
    }

    /// 最近修改时间：文件本身；文件夹看自身和往下两层里最新的（正在用的临时目录里总有新文件）。
    static func lastModified(_ url: URL, isCancelled: @Sendable () -> Bool = { false }) -> Date {
        var latest = DevCacheScanner.latestModification(of: url)
        if (try? FileInspection.fileType(at: url)) == .directory {
            for child in DevCacheScanner.childDirectories(of: url).prefix(200) {
                if isCancelled() { break }
                latest = max(latest, DevCacheScanner.latestModification(of: child))
            }
        }
        return latest
    }

    /// 用来算「多久没动」的时间：模块缓存只看 mtime；其余还要取根项来到这里的时间（ctime）的较大值。
    /// 非模块缓存读不到根项 ctime 时返回 nil（调用方按「刚来到」处理）。
    private func activityDate(for url: URL, root: TempRoot?, modified: Date) -> Date? {
        if root == .userCache { return modified }
        guard let arrived = arrivalDate(url) else { return nil }
        return max(modified, arrived)
    }

    /// `isCancelled`：取消后尽快停下，返回的是不完整的结果，调用者要丢掉它。
    func scan(roots: [TempRoot: URL], now: Date, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [TempItem] {
        var work: [(TempRoot, URL, String)] = []
        for (root, url) in roots {
            for relative in entries(in: url, kind: root) { work.append((root, url, relative)) }
        }
        let jobs = work
        // 规则 8：有模块缓存行时才去查编译器，整次扫描只查一次。
        let compiling = jobs.contains { $0.0 == .userCache } && compilerRunning()
        let box = TempBox(count: jobs.count)
        let sizer = sizer
        let claude = claudeFolder
        let scanner = self
        BoundedParallel.forEach(count: jobs.count, maxConcurrent: Self.maxParallel, isCancelled: isCancelled) { index in
            guard !isCancelled() else { return }
            let (root, base, relative) = jobs[index]
            let url = base.appendingPathComponent(relative)
            let session = scanner.isClaudeSession(relative)
            let moduleCache = root == .userCache
            // 规则 3、6、8：所有临时项都看整个目录里最新的改动；看不完时当作刚改过（还在用）。
            let deep = Self.deepLastModified(url, limit: scanner.deepLimit, isCancelled: isCancelled)
            let modified = deep ?? now
            // 非模块缓存还要看根项来到这里的时间（ctime）：mv、tar、cp -p 会保留旧的 mtime，
            // 但会刷新根项的 ctime。不看子项的 ctime（硬链接、chmod、xattr 会让旧目录显得像刚改过）。
            let active = deep.map { scanner.activityDate(for: url, root: root, modified: $0) ?? now } ?? now
            let age = now.timeIntervalSince(active)
            let size = sizer(url, isCancelled)
            guard size > 0 else { return }
            let search = Self.searchGitWorktree(url, budget: scanner.worktreeBudget, isCancelled: isCancelled)
            guard !isCancelled() else { return }   // 中途被取消：大小、最近改动、工作树结果都可能是截断的，不记
            let worktree = search == .found
            let tooLarge = deep == nil || search == .unknown
            let recent = age < (session ? Self.sessionRecentWindow : Self.recentWindow)
            let kind = moduleCache
                ? TempItem.Kind.compilerModuleCache
                : Self.kind(of: (relative as NSString).lastPathComponent, inClaudeFolder: relative.hasPrefix(claude + "/"))
            // 规则 5、6：工作树、没查完的、会话目录从不算建议项；普通仓库或深度之外还有未打开目录同样不算建议项、只能移到废纸篓。
            let repository = search == .repository || search == .deeper
            // 普通 git 仓库里可能有只在本地的提交，同样不算建议项。
            // 模块缓存要 14 天没写过；编译器在运行时一律不算。
            let preselect = !recent && !worktree && !tooLarge && !repository && !session && !(moduleCache && compiling)
                && age >= (moduleCache ? Self.moduleCachePreselectAge : Self.preselectAge)
            box.set(index, TempItem(root: root, relativePath: relative, kind: kind, size: size, lastModified: modified,
                                    isRecent: recent, isPreselected: preselect,
                                    isGitWorktree: worktree, isClaudeSession: session, isTooLargeToCheck: tooLarge,
                                    hasGitRepository: repository, isCompilerRunning: moduleCache && compiling))
        }
        return box.values.compactMap { $0 }.sorted { $0.size > $1.size }
    }

    /// 动之前再核对用的「够旧」：全部看整个目录（看不完算不够旧）；非模块缓存还要看根项来到这里的时间（ctime），
    /// 读不出来也算不够旧。会话目录一天，其他三天。
    func isStillOld(_ url: URL, relativePath: String, now: Date, root: TempRoot? = nil) -> Bool {
        guard let modified = Self.deepLastModified(url, limit: deepLimit),
              let active = activityDate(for: url, root: root, modified: modified) else { return false }
        let window = root != .userCache && isClaudeSession(relativePath) ? Self.sessionRecentWindow : Self.recentWindow
        return now.timeIntervalSince(active) >= window
    }

    /// 移动前再核对（规则 4），然后移到废纸篓（`permanently` 时直接删除）。返回动过的项。
    /// `onItem` 在每一项移走（或删除）之后立刻调用，用来马上写进清理记录（中途退出或崩溃时不丢）。
    func trash(_ items: [TempItem], roots: [TempRoot: URL], now: Date, mutator: any FileSystemMutating,
               permanently: Bool = false, onItem: (@Sendable (TempRemoval) -> Void)? = nil,
               isCancelled: @Sendable () -> Bool = { false })
        -> (moved: [TempRemoval], skipped: Int) {
        var moved: [TempRemoval] = []
        func record(_ removal: TempRemoval) {
            moved.append(removal)
            onItem?(removal)
        }
        var skipped = 0
        // 每个根在本次调用里只列举一次，避免 O(选中数 × 根下总项数) 的重复 lstat。
        var validByRoot: [TempRoot: Set<String>] = [:]
        func validEntries(for root: TempRoot, base: URL) -> Set<String> {
            if let cached = validByRoot[root] { return cached }
            let listed = entriesProvider?(base, root) ?? entries(in: base, kind: root)
            let set = Set(listed)
            validByRoot[root] = set
            return set
        }
        // 规则 8：每一项模块缓存移动或删除前都现查编译器，整批过程中才开始的编译也挡得住。
        for item in items {
            if isCancelled() { break }
            guard item.isSelectable, let base = roots[item.root],
                  !(item.root == .userCache && compilerRunning()),
                  validEntries(for: item.root, base: base).contains(item.relativePath) else { skipped += 1; continue }
            let url = base.appendingPathComponent(item.relativePath)
            guard DevCacheScanner.isRealDirectoryPath(url.deletingLastPathComponent(), under: base),
                  let type = try? FileInspection.fileType(at: url),
                  type == .directory || type == .regular,
                  isOwned(url),
                  isStillOld(url, relativePath: item.relativePath, now: now, root: item.root)
            else { skipped += 1; continue }
            // 再查一遍：工作树和没查完的不动；普通仓库和深度之外还有未打开目录只能移到废纸篓，不能直接删除（规则 5）。
            switch Self.searchGitWorktree(url, budget: worktreeBudget) {
            case .none: break
            case .repository where !permanently, .deeper where !permanently: break
            default: skipped += 1; continue
            }
            // 规则 9：有程序正从这个文件夹里运行（可执行文件、参数、工作目录落在里面）就不动：
            // 删掉的是它正在用的程序和数据。进程表读不出来（nil）时不整批挡住，只挡确认在用的。
            if item.root != .userCache, Self.isFolderInUse(url, usages: runningProcessUsage()) == true {
                skipped += 1; continue
            }
            if permanently {
                // 失败时要按删除前刚量的大小算腾出多少，避免扫描后变大过导致部分删除算成 0。
                let sizeBeforeDelete = sizer(url, isCancelled)
                if item.root == .userCache && compilerRunning() { skipped += 1; continue }
                // 量大小要时间，这期间可能刚从这个文件夹里启动了程序：删除前再查一次。
                if item.root != .userCache, Self.isFolderInUse(url, usages: runningProcessUsage()) == true {
                    skipped += 1; continue
                }
                do {
                    try mutator.removePermanently(url)
                    record(TempRemoval(item: item, path: url.path, trashPath: ""))
                } catch {
                    // 删到一半失败：重新量一遍剩下的，按实际删掉的记（规则 4）。
                    let left = (try? FileInspection.fileType(at: url)) == nil ? 0 : sizer(url, isCancelled)
                    let freed = max(0, sizeBeforeDelete - left)
                    if freed > 0 {
                        record(TempRemoval(item: item, path: url.path, trashPath: "", freed: freed, isComplete: false))
                    } else {
                        skipped += 1
                    }
                }
            } else {
                if item.root == .userCache && compilerRunning() { skipped += 1; continue }
                guard let destination = try? mutator.moveToTrash(url) else { skipped += 1; continue }
                record(TempRemoval(item: item, path: url.path, trashPath: destination.path))
            }
        }
        return (moved, skipped)
    }
}

/// 一项被动过的临时文件：原本在哪、去了哪里（直接删除时没有废纸篓位置）。
struct TempRemoval: Sendable, Equatable {
    /// 对应的清理记录条目的 id：逐项写入和批量结束时再写一次用同一个 id，不会重复。
    let id = UUID()
    let item: TempItem
    /// 原来的绝对路径。
    let path: String
    /// 移到废纸篓时系统给出的位置；直接删除时为空。
    let trashPath: String
    /// 实际腾出（或移走）的大小；删到一半失败时是重新量过、真正删掉的那部分。
    let freed: Int64
    /// 删到一半失败、只删了一部分。
    let isComplete: Bool

    init(item: TempItem, path: String, trashPath: String, freed: Int64? = nil, isComplete: Bool = true) {
        self.item = item
        self.path = path
        self.trashPath = trashPath
        self.freed = freed ?? item.size
        self.isComplete = isComplete
    }
}

private final class TempBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TempItem?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: TempItem) { lock.withLock { storage[index] = value } }
    var values: [TempItem?] { lock.withLock { storage } }
}

/// 两个临时文件夹的授权（书签），和开发者空间一样只问一次。
protocol TempRootAccessing: Sendable {
    func grantedRoots() -> Set<TempRoot>
    func begin(_ root: TempRoot) -> (url: URL, end: @Sendable () -> Void)?
}

struct BookmarkTempRootAccess: TempRootAccessing {
    static let defaultsKey = "TidyMac.TempRootBookmarks.v1"

    private func bookmarks() -> [String: Data] {
        UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: Data] ?? [:]
    }

    /// 只算书签还指向现在这个位置的：旧版本存的系统临时文件夹书签指向 …/T/<bundle id>，
    /// 规则 7 改成 …/T 之后它打不开，不能当作已授权（否则那一页一直是空的，也不会再请你授权）。
    func grantedRoots() -> Set<TempRoot> {
        Set(bookmarks().compactMap { key, data -> TempRoot? in
            guard let root = TempRoot(rawValue: key) else { return nil }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                                     relativeTo: nil, bookmarkDataIsStale: &stale),
                  url.resolvingSymlinksInPath().path == root.url.resolvingSymlinksInPath().path else { return nil }
            return root
        })
    }

    func begin(_ root: TempRoot) -> (url: URL, end: @Sendable () -> Void)? {
        guard let data = bookmarks()[root.rawValue] else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil,
                                 bookmarkDataIsStale: &stale),
              url.resolvingSymlinksInPath().path == root.url.resolvingSymlinksInPath().path,
              url.startAccessingSecurityScopedResource()
        else { return nil }
        return (root.url, { url.stopAccessingSecurityScopedResource() })
    }

    @MainActor
    static func request(_ root: TempRoot) -> Bool {
        let expected = root.url.resolvingSymlinksInPath()
        guard let data = BookmarkDevRootAccess.presentFolderPanel(
            expected: expected,
            promptMessage: String(localized: "选择「\(root.displayPath)」并点「授权」。Tidy Mac 只列出你自己的、三天以上没动过的临时文件，移动前都会让你确认。"),
            showsHiddenFiles: true
        ) else { return false }
        var stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        stored[root.rawValue] = data
        UserDefaults.standard.set(stored, forKey: defaultsKey)
        return true
    }
}
