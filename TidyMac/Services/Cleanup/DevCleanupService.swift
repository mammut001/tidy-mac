import AppKit
import Foundation

// MARK: - 位置授权

/// 开发者空间各个位置的访问权。沙盒应用只能访问你在弹窗里亲自选过的文件夹；
/// 选过之后保存书签，下次不用再选。
protocol DevRootAccessing: Sendable {
    func grantedRoots() -> Set<DevRoot>
    /// 开始访问；返回位置的 URL 和结束访问的闭包。没授权或书签失效时返回 nil。
    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)?
}

/// 用 security-scoped 书签保存授权。
struct BookmarkDevRootAccess: DevRootAccessing {
    static let defaultsKey = "TidyMac.DevRootBookmarks.v1"

    /// 真正的用户主目录（沙盒里 `homeDirectoryForCurrentUser` 指向容器，不能用）。
    static var realHome: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    static func expectedURL(for root: DevRoot) -> URL {
        realHome.appendingPathComponent(root.homeRelativePath, isDirectory: true)
    }

    private func bookmarks() -> [String: Data] {
        UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: Data] ?? [:]
    }

    func grantedRoots() -> Set<DevRoot> {
        Set(bookmarks().keys.compactMap(DevRoot.init(rawValue:)))
    }

    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? {
        guard let data = bookmarks()[root.rawValue] else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil,
                                 bookmarkDataIsStale: &stale),
              url.standardizedFileURL.path == Self.expectedURL(for: root).standardizedFileURL.path,
              url.startAccessingSecurityScopedResource()
        else { return nil }
        return (url, { url.stopAccessingSecurityScopedResource() })
    }

    /// 弹出文件夹选择，预先定位到这个位置。只接受这个位置本身（选了别的文件夹不算）。
    @MainActor
    static func request(_ root: DevRoot) -> Bool {
        let expected = expectedURL(for: root)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = expected
        panel.prompt = String(localized: "授权")
        panel.message = String(localized: "选择「\(root.displayPath)」并点「授权」。Tidy Mac 只会读取这里目录表列出的缓存，移动前都会让你确认。")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url,
              url.standardizedFileURL.resolvingSymlinksInPath().path
                == expected.standardizedFileURL.resolvingSymlinksInPath().path,
              let data = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        else { return false }
        var stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        stored[root.rawValue] = data
        UserDefaults.standard.set(stored, forKey: defaultsKey)
        return true
    }

    static func revoke(_ root: DevRoot) {
        var stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        stored.removeValue(forKey: root.rawValue)
        UserDefaults.standard.set(stored, forKey: defaultsKey)
    }
}

// MARK: - 记录

/// 移到废纸篓的开发者缓存。在 Finder 的废纸篓里可以「放回原处」。
struct DevCleanupLogEntry: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let at: Date
    let homeRelativePath: String
    let size: Int64
    let trashPath: String
}

/// 记录保存在应用自己的数据目录里，最多留 500 条。
struct DevCleanupLog: Sendable {
    let url: URL
    static let limit = 500

    static var standard: DevCleanupLog {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TidyMac", isDirectory: true)
        return DevCleanupLog(url: base.appendingPathComponent("dev-cleanup-log.json"))
    }

    func load() -> [DevCleanupLogEntry] {
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([DevCleanupLogEntry].self, from: data) else { return [] }
        return entries
    }

    func append(_ new: [DevCleanupLogEntry]) {
        guard !new.isEmpty else { return }
        let entries = Array((new + load()).prefix(Self.limit))
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - 执行

enum DevCleanupService {
    enum SkipReason: Equatable, Sendable {
        case notAuthorized
        /// 已经不在目录表的范围里（被移走、换成了符号链接、或者成了最新的设备支持文件）。
        case noLongerEligible
        case appRunning(String)
        case trashFailed
    }

    struct Result: Sendable {
        var moved: [DevCleanupLogEntry] = []
        var skipped: [(candidate: DevCandidate, reason: SkipReason)] = []
        var freedSize: Int64 { moved.reduce(0) { $0 + $1.size } }
    }

    /// 移动前再核对每一项，然后移到废纸篓。调用方负责在调用期间保持各位置的访问权。
    static func trash(
        _ candidates: [DevCandidate],
        roots: [DevRoot: URL],
        runningBundleIDs: Set<String>,
        mutator: any FileSystemMutating,
        now: Date = Date(),
        scanner: DevCacheScanner = DevCacheScanner(),
        catalog: [DevTarget] = DevTargetCatalog.all
    ) -> Result {
        var result = Result()
        for candidate in candidates {
            guard let root = roots[candidate.root] else {
                result.skipped.append((candidate, .notAuthorized)); continue
            }
            guard let target = catalog.first(where: { $0.id == candidate.targetID }),
                  case .cleanable = target.handling else {
                result.skipped.append((candidate, .noLongerEligible)); continue
            }
            if let running = target.guardingApps(forItemNamed: (candidate.homeRelativePath as NSString).lastPathComponent)
                .first(where: runningBundleIDs.contains) {
                result.skipped.append((candidate, .appRunning(running))); continue
            }
            // 现在还在目录表给出的位置里（重新推一遍，而不是相信扫描时的结果）。
            let prefix = candidate.root.homeRelativePath + "/"
            let inside = candidate.homeRelativePath.hasPrefix(prefix)
                ? String(candidate.homeRelativePath.dropFirst(prefix.count)) : ""
            let url = root.appendingPathComponent(inside, isDirectory: true)
            let current = Set(scanner.locations(of: target, root: root).map { $0.standardizedFileURL.path })
            guard !inside.isEmpty, current.contains(url.standardizedFileURL.path),
                  DevCacheScanner.isRealDirectoryPath(url, under: root) else {
                result.skipped.append((candidate, .noLongerEligible)); continue
            }
            do {
                let trashed = try mutator.moveToTrash(url)
                result.moved.append(DevCleanupLogEntry(id: UUID(), at: now, homeRelativePath: candidate.homeRelativePath,
                                                       size: candidate.size, trashPath: trashed.path))
            } catch {
                result.skipped.append((candidate, .trashFailed))
            }
        }
        return result
    }

    static func runningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }
}
