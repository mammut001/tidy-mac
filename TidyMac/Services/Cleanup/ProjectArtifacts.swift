import Foundation

// 「项目构建产物」清理：git 项目（包括 AI 助手开的工作树）里的依赖和编译输出——
// Rust 的 target、node_modules、Next.js 的 .next、SwiftPM 的 .build、Python 的 .venv。
// 删掉不会丢任何代码，下次构建、安装依赖时会重新生成。
//
// 规矩（见 ProjectArtifactTests）：
// 1. 只在 git 仓库和它登记的工作树里找，往下最多 3 层；不进隐藏文件夹、不进别的依赖文件夹。
// 2. 名字对得上还不够，旁边必须有对应的项目文件：target ↔ Cargo.toml，node_modules、.next ↔ package.json，
//    .build ↔ Package.swift，.venv/venv ↔ 里面有 pyvenv.cfg。dist、build 这种可能被提交进仓库的名字不碰。
// 3. 符号链接不碰（工作树里的 .venv、node_modules 常常是指向别处共享依赖的链接）。
// 4. 三天内构建过的不能选（可能正在用）；两周没构建过的算建议项。
// 5. 删之前再核对一遍规则 2、3、4，然后移到废纸篓；确认后也可以直接删除（马上腾出空间，不可恢复）。

struct ProjectArtifact: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable, Equatable, CaseIterable {
        case rustTarget, nodeModules, nextBuild, swiftBuild, pythonVenv
    }

    var id: String { path }
    /// 项目文件夹（仓库或工作树，绝对路径）。
    let project: String
    /// 构建产物文件夹（绝对路径）。
    let path: String
    let kind: Kind
    let size: Int64
    let lastBuilt: Date
    let isRecent: Bool
    let isPreselected: Bool

    var projectName: String { (project as NSString).lastPathComponent }

    /// 「~/Documents/GitHub/app」：个人文件夹里的路径用 ~ 开头，好读。
    static func tildePath(_ path: String, home: String = BookmarkDevRootAccess.realHome.path) -> String {
        path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
    /// 相对项目的路径（「src-tauri/target」）。
    var relativePath: String {
        path.hasPrefix(project + "/") ? String(path.dropFirst(project.count + 1)) : (path as NSString).lastPathComponent
    }
}

struct ProjectArtifactScanner: Sendable {
    static let recentWindow: TimeInterval = 3 * 86_400
    static let preselectAge: TimeInterval = 14 * 86_400
    static let maxDepth = 3

    var sizer: @Sendable (URL) -> Int64 = DevCacheScanner.allocatedSize
    var repositories: @Sendable (URL) -> [URL] = { WorktreeScanner().repositories(home: $0) }

    // l10n:data-begin
    /// 文件夹名 → 种类。
    static let names: [String: ProjectArtifact.Kind] = [
        "target": .rustTarget, "node_modules": .nodeModules, ".next": .nextBuild,
        ".build": .swiftBuild, ".venv": .pythonVenv, "venv": .pythonVenv,
    ]
    /// 找的时候不往里走的文件夹（它们自己就是依赖或输出）。
    static let skipped: Set<String> = ["node_modules", "target", ".build", ".next", ".venv", "venv", "dist", "build",
                                       "Pods", "DerivedData", "vendor", ".git"]
    // l10n:data-end

    /// 名字和旁边的项目文件都对得上（规则 2），而且是真的文件夹、不是链接（规则 3）。
    static func kind(of url: URL) -> ProjectArtifact.Kind? {
        guard let kind = names[url.lastPathComponent],
              (try? FileInspection.fileType(at: url)) == .directory else { return nil }
        let parent = url.deletingLastPathComponent()
        let fm = FileManager.default
        func has(_ name: String) -> Bool { fm.fileExists(atPath: parent.appendingPathComponent(name).path) }
        switch kind {
        case .rustTarget: return has("Cargo.toml") ? kind : nil
        case .nodeModules, .nextBuild: return has("package.json") ? kind : nil
        case .swiftBuild: return has("Package.swift") ? kind : nil
        case .pythonVenv: return fm.fileExists(atPath: url.appendingPathComponent("pyvenv.cfg").path) ? kind : nil
        }
    }

    /// 上次构建：文件夹本身和往下两层里最新的修改时间。
    static func lastBuilt(_ url: URL) -> Date {
        var latest = DevCacheScanner.latestModification(of: url)
        for child in DevCacheScanner.childDirectories(of: url).prefix(200) {
            latest = max(latest, DevCacheScanner.latestModification(of: child))
        }
        return latest
    }

    /// 项目文件夹：仓库本身和它登记的、还在的工作树。
    func projects(home: URL) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        let worktrees = WorktreeScanner()
        for repo in repositories(home) {
            if seen.insert(repo.standardizedFileURL.path).inserted { result.append(repo) }
            for entry in worktrees.worktrees(of: repo) {
                let url = URL(fileURLWithPath: entry.path, isDirectory: true)
                guard (try? FileInspection.fileType(at: url)) == .directory,
                      seen.insert(url.standardizedFileURL.path).inserted else { continue }
                result.append(url)
            }
        }
        return result
    }

    /// 一个项目里的构建产物文件夹。
    func artifacts(in project: URL) -> [(URL, ProjectArtifact.Kind)] {
        var found: [(URL, ProjectArtifact.Kind)] = []
        func visit(_ url: URL, depth: Int) {
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() {
                let child = url.appendingPathComponent(name, isDirectory: true)
                if let kind = Self.kind(of: child) {
                    found.append((child, kind))
                    continue
                }
                guard depth < Self.maxDepth, !name.hasPrefix("."), !Self.skipped.contains(name),
                      (try? FileInspection.fileType(at: child)) == .directory else { continue }
                visit(child, depth: depth + 1)
            }
        }
        visit(project, depth: 1)
        return found
    }

    func scan(home: URL, now: Date, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [ProjectArtifact] {
        var work: [(project: URL, url: URL, kind: ProjectArtifact.Kind)] = []
        for project in projects(home: home) where !isCancelled() {
            for (url, kind) in artifacts(in: project) { work.append((project, url, kind)) }
        }
        let box = ArtifactBox(count: work.count)
        let sizer = sizer
        DispatchQueue.concurrentPerform(iterations: work.count) { index in
            guard !isCancelled() else { return }
            let item = work[index]
            let size = sizer(item.url)
            guard size > 0 else { return }
            let built = Self.lastBuilt(item.url)
            let age = now.timeIntervalSince(built)
            let recent = age < Self.recentWindow
            box.set(index, ProjectArtifact(project: item.project.path, path: item.url.path, kind: item.kind, size: size,
                                           lastBuilt: built, isRecent: recent,
                                           isPreselected: !recent && age >= Self.preselectAge))
        }
        return box.values.compactMap { $0 }.sorted { $0.size > $1.size }
    }

    /// 删之前再核对（规则 5），然后移到废纸篓（`permanently` 时直接删除）。返回动过的项和跳过的个数。
    func remove(_ items: [ProjectArtifact], home: URL, now: Date, mutator: any FileSystemMutating,
                permanently: Bool = false)
        -> (removed: [ProjectArtifactRemoval], skipped: Int) {
        var removed: [ProjectArtifactRemoval] = []
        var skipped = 0
        for item in items {
            let url = URL(fileURLWithPath: item.path, isDirectory: true)
            guard !item.isRecent,
                  DevCacheScanner.isRealDirectoryPath(url, under: home),
                  Self.kind(of: url) == item.kind,
                  now.timeIntervalSince(Self.lastBuilt(url)) >= Self.recentWindow
            else { skipped += 1; continue }
            if permanently {
                guard (try? mutator.removePermanently(url)) != nil else { skipped += 1; continue }
                removed.append(ProjectArtifactRemoval(item: item, trashPath: ""))
            } else {
                guard let moved = try? mutator.moveToTrash(url) else { skipped += 1; continue }
                removed.append(ProjectArtifactRemoval(item: item, trashPath: moved.path))
            }
        }
        return (removed, skipped)
    }
}

/// 一项被动过的构建产物：去了哪里（直接删除时没有废纸篓位置）。
struct ProjectArtifactRemoval: Sendable, Equatable {
    let item: ProjectArtifact
    /// 移到废纸篓时系统给出的位置；直接删除时为空。
    let trashPath: String
}

private final class ArtifactBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ProjectArtifact?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: ProjectArtifact) { lock.withLock { storage[index] = value } }
    var values: [ProjectArtifact?] { lock.withLock { storage } }
}
