import AppKit
import Darwin
import Foundation

// 「临时文件」清理：/tmp 和系统给你的临时文件夹里，AI 助手、构建脚本、App 更新留下的东西。
//
// 规矩（见 TempCleanupTests）：
// 1. 只看这两个文件夹的第一层（Claude Code 的「claude-<uid>」再往下一层，按项目列）。
// 2. 只碰你自己的文件（属主是你）；系统的（com.apple.*、隐藏的、套接字）不碰。
// 3. 三天内还在改的不能选（可能正在用）；一周没动过的算建议项。
// 4. 移到废纸篓，或经你确认后直接删除；动之前再核对：还在原处、不是符号链接、仍然够旧。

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
            return URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        }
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
    /// 三天内还在改：不能选。
    let isRecent: Bool
    let isPreselected: Bool

    var name: String { (relativePath as NSString).lastPathComponent }
}

struct TempScanner: Sendable {
    static let recentWindow: TimeInterval = 3 * 86_400
    static let preselectAge: TimeInterval = 7 * 86_400

    var sizer: @Sendable (URL) -> Int64 = { url in
        (try? FileInspection.fileType(at: url)) == .directory
            ? DevCacheScanner.allocatedSize(url)
            : Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }
    var ownerID: uid_t = getuid()

    /// Claude Code 的临时目录：「claude-<uid>」。
    var claudeFolder: String { "claude-\(ownerID)" }

    // l10n:data-begin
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
                for child in ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
                where !child.hasPrefix(".") {
                    let childURL = url.appendingPathComponent(child)
                    guard let childType = try? FileInspection.fileType(at: childURL),
                          childType == .directory || childType == .regular, isOwned(childURL) else { continue }
                    result.append(name + "/" + child)
                }
            } else {
                result.append(name)
            }
        }
        return result
    }

    /// 最近修改时间：文件本身；文件夹看自身和往下两层里最新的（正在用的临时目录里总有新文件）。
    static func lastModified(_ url: URL) -> Date {
        var latest = DevCacheScanner.latestModification(of: url)
        if (try? FileInspection.fileType(at: url)) == .directory {
            for child in DevCacheScanner.childDirectories(of: url).prefix(200) {
                latest = max(latest, DevCacheScanner.latestModification(of: child))
            }
        }
        return latest
    }

    func scan(roots: [TempRoot: URL], now: Date) -> [TempItem] {
        var work: [(TempRoot, URL, String)] = []
        for (root, url) in roots {
            for relative in entries(in: url) { work.append((root, url, relative)) }
        }
        let box = TempBox(count: work.count)
        let sizer = sizer
        let claude = claudeFolder
        DispatchQueue.concurrentPerform(iterations: work.count) { index in
            let (root, base, relative) = work[index]
            let url = base.appendingPathComponent(relative)
            let modified = Self.lastModified(url)
            let age = now.timeIntervalSince(modified)
            let size = sizer(url)
            guard size > 0 else { return }
            let recent = age < Self.recentWindow
            let kind = Self.kind(of: (relative as NSString).lastPathComponent, inClaudeFolder: relative.hasPrefix(claude + "/"))
            box.set(index, TempItem(root: root, relativePath: relative, kind: kind, size: size, lastModified: modified,
                                    isRecent: recent, isPreselected: !recent && age >= Self.preselectAge))
        }
        return box.values.compactMap { $0 }.sorted { $0.size > $1.size }
    }

    /// 移动前再核对（规则 4），然后移到废纸篓（`permanently` 时直接删除）。返回动过的项。
    func trash(_ items: [TempItem], roots: [TempRoot: URL], now: Date, mutator: any FileSystemMutating,
               permanently: Bool = false) -> (moved: [TempRemoval], skipped: Int) {
        var moved: [TempRemoval] = []
        var skipped = 0
        for item in items {
            guard !item.isRecent, let base = roots[item.root],
                  entries(in: base).contains(item.relativePath) else { skipped += 1; continue }
            let url = base.appendingPathComponent(item.relativePath)
            guard DevCacheScanner.isRealDirectoryPath(url.deletingLastPathComponent(), under: base),
                  now.timeIntervalSince(Self.lastModified(url)) >= Self.recentWindow
            else { skipped += 1; continue }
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

    func grantedRoots() -> Set<TempRoot> { Set(bookmarks().keys.compactMap(TempRoot.init(rawValue:))) }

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
