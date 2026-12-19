import AppKit
import Darwin
import Foundation

// 「临时文件」清理：/tmp 和系统给你的临时文件夹里，AI 助手、构建脚本、App 更新留下的东西。
//
// 规矩（见 TempCleanupTests）：
// 1. 只看这两个文件夹的第一层（Claude Code 的「claude-<uid>」再往下一层，按项目列；
//    它的会话目录「claude-<uid>/s」再往下一层，每个会话一行，不合成一大行）。
// 2. 只碰你自己的文件（属主是你）；系统的（com.apple.*、隐藏的、套接字）不碰。
// 3. 三天内还在改的不能选（可能正在用）；一周没动过的算建议项。
// 4. 移到废纸篓，或经你确认后直接删除；动之前再核对：还在原处、不是符号链接、仍然够旧、里面没有 git 工作树
//    （核对时查不完，同样不动）。
// 5. 里面有 git 工作树（往下几层有「.git」文件）的一行永远不能选，请到「Git 工作树」里清理：
//    直接扔掉工作树会丢掉没合并的改动，git 的登记也会错乱。文件夹太多、没找完就停下的，
//    当作可能有：同样不能选，也不算建议项。
//    里面有普通 git 仓库（「.git」是文件夹）的，没推送的提交和暂存只在本地：永远不算建议项，
//    也不能直接删除，只能移到废纸篓（可以「放回原处」）；确认框和这一行都会说明。
// 6. Claude Code 的会话目录（claude-<uid>/s/<id>）看整个目录里最新的改动（最多看 5 万项），
//    一天内改过的算还在用；看不完的当作还在用、不能选（新改的可能正好在没看到的那部分）；
//    系统重启时本来就会清掉，所以从不算建议项。
// 7. 系统临时文件夹：沙盒里系统给的是「…/T/<本 App 的 bundle ID>」，要换成它的上一级「…/T」。

enum TempRoot: String, CaseIterable, Codable, Sendable, Identifiable {
    /// /private/tmp
    case shared
    /// 系统给你的临时文件夹（/var/folders/…/T）。
    case user

    var id: String { rawValue }

    /// 真实路径。
    var url: URL {
        switch self {
        case .shared:
            return URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        case .user:
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
            let path = length > 0 ? String(cString: buffer) : NSTemporaryDirectory()
            return URL(fileURLWithPath: Self.userTempPath(path, bundleID: Bundle.main.bundleIdentifier), isDirectory: true)
                .resolvingSymlinksInPath()
        }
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
        }
    }
}

struct TempItem: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case claudeScratch
        case appUpdate
        case buildCache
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

    var name: String { (relativePath as NSString).lastPathComponent }
    /// 能不能勾选。
    var isSelectable: Bool { !isRecent && !isGitWorktree && !isTooLargeToCheck }
    /// 给人看的完整路径（「/tmp/claude-501/s/123」）。
    var displayPath: String {
        switch root {
        case .shared: "/tmp/" + relativePath
        case .user: root.url.appendingPathComponent(relativePath).path
        }
    }
}

struct TempScanner: Sendable {
    static let recentWindow: TimeInterval = 3 * 86_400
    static let preselectAge: TimeInterval = 7 * 86_400
    /// Claude Code 会话目录：一天内改过算还在用（规则 6）。
    static let sessionRecentWindow: TimeInterval = 86_400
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

    /// 找 git 工作树的结果。
    enum WorktreeSearch: Sendable, Equatable {
        /// 找完了，没有。
        case none
        /// 有。
        case found
        /// 没有工作树，但有普通 git 仓库（.git 是文件夹）：只能移到废纸篓，不算建议项。
        case repository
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

    /// 某个根下要列的项（相对路径）。
    func entries(in root: URL) -> [String] {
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
    /// 不跟随符号链接，不进依赖和构建输出；最多看 `budget` 个文件夹，超过就是 `.unknown`。
    /// 取消时同样是 `.unknown`（保守：没找完就当作可能有；被取消的扫描结果本来就会被丢掉）。
    static func searchGitWorktree(_ url: URL, depth: Int = worktreeSearchDepth,
                                  budget: Int = worktreeSearchBudget,
                                  isCancelled: @Sendable () -> Bool = { false }) -> WorktreeSearch {
        guard (try? FileInspection.fileType(at: url)) == .directory else { return .none }
        var level: [URL] = [url]
        var visited = 0
        var sawRepository = false
        for current in 0...depth {
            var next: [URL] = []
            for directory in level {
                visited += 1
                if visited > budget || isCancelled() { return .unknown }
                let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                for name in names {
                    let child = directory.appendingPathComponent(name)
                    let type = try? FileInspection.fileType(at: child)
                    if name == ".git", type == .regular { return .found }
                    if name == ".git", type == .directory { sawRepository = true }
                    if current < depth, type == .directory, !worktreeSearchSkipped.contains(name) {
                        next.append(child)
                    }
                }
            }
            level = next
            if level.isEmpty { break }
        }
        return sawRepository ? .repository : .none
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

    /// `isCancelled`：取消后尽快停下，返回的是不完整的结果，调用者要丢掉它。
    func scan(roots: [TempRoot: URL], now: Date, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [TempItem] {
        var work: [(TempRoot, URL, String)] = []
        for (root, url) in roots {
            for relative in entries(in: url) { work.append((root, url, relative)) }
        }
        let jobs = work
        let box = TempBox(count: jobs.count)
        let sizer = sizer
        let claude = claudeFolder
        let scanner = self
        BoundedParallel.forEach(count: jobs.count, maxConcurrent: Self.maxParallel) { index in
            guard !isCancelled() else { return }
            let (root, base, relative) = jobs[index]
            let url = base.appendingPathComponent(relative)
            let session = scanner.isClaudeSession(relative)
            // 规则 6：会话目录看不完时当作刚改过（还在用）。
            let deep = session ? Self.deepLastModified(url, limit: scanner.deepLimit, isCancelled: isCancelled) : nil
            let modified = session ? deep ?? now : Self.lastModified(url, isCancelled: isCancelled)
            let age = now.timeIntervalSince(modified)
            let size = sizer(url, isCancelled)
            guard size > 0 else { return }
            let search = Self.searchGitWorktree(url, budget: scanner.worktreeBudget, isCancelled: isCancelled)
            guard !isCancelled() else { return }   // 中途被取消：大小、最近改动、工作树结果都可能是截断的，不记
            let worktree = search == .found
            let tooLarge = (session && deep == nil) || search == .unknown
            let recent = age < (session ? Self.sessionRecentWindow : Self.recentWindow)
            let kind = Self.kind(of: (relative as NSString).lastPathComponent, inClaudeFolder: relative.hasPrefix(claude + "/"))
            // 规则 5、6：工作树、没查完的、会话目录从不算建议项。
            let repository = search == .repository
            // 普通 git 仓库里可能有只在本地的提交，同样不算建议项。
            let preselect = !recent && !worktree && !tooLarge && !repository && !session && age >= Self.preselectAge
            box.set(index, TempItem(root: root, relativePath: relative, kind: kind, size: size, lastModified: modified,
                                    isRecent: recent, isPreselected: preselect,
                                    isGitWorktree: worktree, isClaudeSession: session, isTooLargeToCheck: tooLarge,
                                    hasGitRepository: repository))
        }
        return box.values.compactMap { $0 }.sorted { $0.size > $1.size }
    }

    /// 动之前再核对用的「够旧」：会话目录看整个目录、一天（看不完算不够旧）；其他看两层、三天。
    func isStillOld(_ url: URL, relativePath: String, now: Date) -> Bool {
        guard isClaudeSession(relativePath) else {
            return now.timeIntervalSince(Self.lastModified(url)) >= Self.recentWindow
        }
        guard let modified = Self.deepLastModified(url, limit: deepLimit) else { return false }
        return now.timeIntervalSince(modified) >= Self.sessionRecentWindow
    }

    /// 移动前再核对（规则 4），然后移到废纸篓（`permanently` 时直接删除）。返回动过的项。
    func trash(_ items: [TempItem], roots: [TempRoot: URL], now: Date, mutator: any FileSystemMutating,
               permanently: Bool = false) -> (moved: [TempRemoval], skipped: Int) {
        var moved: [TempRemoval] = []
        var skipped = 0
        for item in items {
            guard item.isSelectable, let base = roots[item.root],
                  entries(in: base).contains(item.relativePath) else { skipped += 1; continue }
            let url = base.appendingPathComponent(item.relativePath)
            guard DevCacheScanner.isRealDirectoryPath(url.deletingLastPathComponent(), under: base),
                  isStillOld(url, relativePath: item.relativePath, now: now)
            else { skipped += 1; continue }
            // 再查一遍：工作树和没查完的不动；普通仓库只能移到废纸篓，不能直接删除（规则 5）。
            switch Self.searchGitWorktree(url, budget: worktreeBudget) {
            case .none: break
            case .repository where !permanently: break
            default: skipped += 1; continue
            }
            if permanently {
                guard (try? mutator.removePermanently(url)) != nil else { skipped += 1; continue }
                moved.append(TempRemoval(item: item, path: url.path, trashPath: ""))
            } else {
                guard let destination = try? mutator.moveToTrash(url) else { skipped += 1; continue }
                moved.append(TempRemoval(item: item, path: url.path, trashPath: destination.path))
            }
        }
        return (moved, skipped)
    }
}

/// 一项被动过的临时文件：原本在哪、去了哪里（直接删除时没有废纸篓位置）。
struct TempRemoval: Sendable, Equatable {
    let item: TempItem
    /// 原来的绝对路径。
    let path: String
    /// 移到废纸篓时系统给出的位置；直接删除时为空。
    let trashPath: String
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
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = expected
        panel.prompt = String(localized: "授权")
        panel.message = String(localized: "选择「\(root.displayPath)」并点「授权」。Tidy Mac 只列出你自己的、三天以上没动过的临时文件，移动前都会让你确认。")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url,
              url.resolvingSymlinksInPath().path == expected.path,
              let data = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        else { return false }
        var stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        stored[root.rawValue] = data
        UserDefaults.standard.set(stored, forKey: defaultsKey)
        return true
    }
}
