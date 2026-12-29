import Foundation

// 「项目构建产物」清理：git 项目（包括 AI 助手开的工作树）里的依赖和编译输出——
// Rust 的 target、node_modules、Next.js 的 .next、SwiftPM 的 .build、Python 的 .venv、项目里的 Xcode 构建数据。
// 删掉不会丢任何代码，下次构建、安装依赖时会重新生成。
//
// 规矩（见 ProjectArtifactTests）：
// 1. 只在 git 仓库和它登记的工作树里找，往下最多 3 层；不进隐藏文件夹、不进别的依赖文件夹。
// 2. 名字对得上还不够，旁边必须有对应的项目文件：target ↔ Cargo.toml，node_modules、.next ↔ package.json，
//    .build ↔ Package.swift，.venv/venv ↔ 里面有 pyvenv.cfg。
// 3. 符号链接不碰（工作树里的 .venv、node_modules 常常是指向别处共享依赖的链接）。
// 4. 三天内构建过的不能选（可能正在用）；两周没构建过的算建议项。
// 5. 删之前再核对一遍规则 2、3、4（Rust 看规则 6、Xcode 看规则 7），然后移到废纸篓；
//    确认后也可以直接删除（马上腾出空间，不可恢复）。直接删除中途失败的，重新量一遍，按实际删掉的记。
// 6. Rust 的 target 不看三天：cargo 正在编译（锁被拿着，见 CargoTargetSweep）时不能选、不能精简，
//    其余时候都能选，但两周内构建过的不算建议项，而且要说清楚整个删掉下次得全量重编。
//    删或精简时拿住 cargo 的锁，动完就放。「精简」只删三天里没有任何构建用到的部分（按 cargo 记下的依赖关系算），
//    三天里用过的构建连同它依赖的 crate 都保留。
// 7. Xcode 构建数据（xcodebuild -derivedDataPath build/…）按内容认：在 build、dist、DerivedData、…DerivedData 文件夹里
//    往下最多两层，找真的文件夹，里面有 Build/Intermediates.noindex，并且有 info.plist、Logs 或 ModuleCache.noindex。
//    认出来的是这个文件夹本身，绝不是装着它的 build/、dist/（旁边的 .app、.dmg 不能跟着没了）。三天、两周的规矩照旧。
// 8. 扫描和删除都在低优先级（.utility）里做，量大小最多同时 3 个，免得把正在编译的电脑拖住。

struct ProjectArtifact: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable, Equatable, CaseIterable {
        case rustTarget, nodeModules, nextBuild, swiftBuild, pythonVenv, xcodeDerivedData
    }

    // 扫描后同一路径可能已换成另一个目录，旧选择不能跟着路径转移。
    let identity: FileIdentity?
    var id: String {
        guard let identity else { return path }
        return "\(identity.deviceID):\(identity.fileID):\(path)"
    }
    /// 项目文件夹（仓库或工作树，绝对路径）。
    let project: String
    /// 构建产物文件夹（绝对路径）。
    let path: String
    let kind: Kind
    let size: Int64
    let lastBuilt: Date
    /// 三天内构建过。Rust 的 target 不靠它挡（规则 6），别的种类靠它挡（规则 4）。
    let isRecent: Bool
    let isPreselected: Bool
    /// Rust：cargo 正在编译（锁被别人拿着）。别的种类总是 false。
    let isBuilding: Bool
    /// Rust：「精简」能腾出的空间（保守估计）；别的种类是 0。
    let trimmableSize: Int64

    init(project: String, path: String, kind: Kind, size: Int64, lastBuilt: Date, isRecent: Bool,
         isPreselected: Bool, isBuilding: Bool = false, trimmableSize: Int64 = 0, identity: FileIdentity? = nil) {
        self.identity = identity
        self.project = project
        self.path = path
        self.kind = kind
        self.size = size
        self.lastBuilt = lastBuilt
        self.isRecent = isRecent
        self.isPreselected = isPreselected
        self.isBuilding = isBuilding
        self.trimmableSize = trimmableSize
    }

    /// 能不能勾选整个删掉：Rust 只要没在编译就能选（规则 6）；别的三天内构建过的不能选（规则 4）。
    var isSelectable: Bool { kind == .rustTarget ? !isBuilding : !isRecent }
    /// 能「精简」：没在编译的 Rust target，而且有能腾出的部分。
    var canTrim: Bool { kind == .rustTarget && !isBuilding && trimmableSize > 0 }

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
    /// 量大小时最多同时走几个文件夹（规则 8）。
    static let sizingWorkers = 3
    /// Xcode 构建数据在 build、dist 这些文件夹里往下找几层（规则 7）。
    static let derivedDataDepth = 2

    var sizer: @Sendable (URL) -> Int64 = DevCacheScanner.allocatedSize
    var repositories: @Sendable (URL) -> [URL] = { WorktreeScanner().repositories(home: $0) }
    /// 拿住一个 Rust target 里 cargo 的全部锁；正在编译时返回 nil（规则 6）。测试里可以换掉。
    var cargoLocks: @Sendable (URL) -> CargoLockHold? = CargoBuildLock.acquire

    // l10n:data-begin
    /// 文件夹名 → 种类。
    static let names: [String: ProjectArtifact.Kind] = [
        "target": .rustTarget, "node_modules": .nodeModules, ".next": .nextBuild,
        ".build": .swiftBuild, ".venv": .pythonVenv, "venv": .pythonVenv,
    ]
    /// 找的时候不往里走的文件夹（它们自己就是依赖或输出）。
    static let skipped: Set<String> = ["node_modules", "target", ".build", ".next", ".venv", "venv", "dist", "build",
                                       "Pods", "DerivedData", "vendor", ".git"]
    /// 可能装着 Xcode 构建数据、自己却绝不能整个删的文件夹（规则 7）。
    static let derivedDataParents: Set<String> = ["build", "dist"]
    // l10n:data-end

    /// 名字和旁边的项目文件都对得上（规则 2），而且是真的文件夹、不是链接（规则 3）。Xcode 构建数据按内容认，见 `isXcodeDerivedData`。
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
        case .xcodeDerivedData: return nil
        }
    }

    /// 可能装着 Xcode 构建数据的文件夹：build、dist、DerivedData 和 …DerivedData（规则 7）。
    static func isDerivedDataContainer(_ name: String) -> Bool {
        derivedDataParents.contains(name) || name.hasSuffix("DerivedData")
    }

    /// Xcode 构建数据（规则 7）：真的文件夹，有 Build/Intermediates.noindex，并且有 info.plist、Logs 或 ModuleCache.noindex。
    /// 叫 build、dist 的只有当它本身在另一个 build、dist、…DerivedData 里（不是项目里那个装东西的 build/）才算。
    static func isXcodeDerivedData(_ url: URL, project: URL) -> Bool {
        func type(_ relative: String) -> FileType? {
            try? FileInspection.fileType(at: relative.isEmpty ? url : url.appendingPathComponent(relative))
        }
        let parent = url.deletingLastPathComponent()
        if derivedDataParents.contains(url.lastPathComponent) {
            guard parent.standardizedFileURL.path != project.standardizedFileURL.path,
                  isDerivedDataContainer(parent.lastPathComponent) else { return false }
        }
        return type("") == .directory && type("Build") == .directory
            && type("Build/Intermediates.noindex") == .directory
            && (type("info.plist") != nil || type("Logs") == .directory || type("ModuleCache.noindex") == .directory)
    }

    /// 一个 build、dist、…DerivedData 文件夹里的 Xcode 构建数据：它本身，或者往下最多两层（规则 7）。
    static func derivedData(in container: URL, project: URL) -> [URL] {
        if isXcodeDerivedData(container, project: project) { return [container] }
        var found: [URL] = []
        func visit(_ url: URL, depth: Int) {
            for child in DevCacheScanner.childDirectories(of: url) {
                if isXcodeDerivedData(child, project: project) {
                    found.append(child)
                } else if depth < derivedDataDepth {
                    visit(child, depth: depth + 1)
                }
            }
        }
        visit(container, depth: 1)
        return found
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
                if Self.isDerivedDataContainer(name), (try? FileInspection.fileType(at: child)) == .directory {
                    found += Self.derivedData(in: child, project: project).map { ($0, .xcodeDerivedData) }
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

    /// cargo 正在编译吗：试一下锁，马上放开。
    func isBuilding(_ target: URL) -> Bool {
        guard let hold = cargoLocks(target) else { return true }
        hold.release()
        return false
    }

    /// 量一项：Rust 的 target 走一遍同时算出精简能腾出多少，别的用 `sizer`。
    func measure(_ url: URL, kind: ProjectArtifact.Kind, now: Date,
                 isCancelled: @escaping @Sendable () -> Bool = { false }) -> CargoTargetMeasure {
        guard kind == .rustTarget else { return CargoTargetMeasure(size: sizer(url), trimmable: 0) }
        return CargoTargetSweep.measure(url, now: now, isCancelled: isCancelled)
    }

    func scan(home: URL, now: Date, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [ProjectArtifact] {
        var work: [(project: URL, url: URL, kind: ProjectArtifact.Kind)] = []
        // 父仓库也会扫到子仓库的产物，优先归到最内层项目。
        let roots = projects(home: home).sorted { $0.path.count > $1.path.count }
        var seen = Set<String>()
        for project in roots where !isCancelled() {
            for (url, kind) in artifacts(in: project) where seen.insert(url.standardizedFileURL.path).inserted {
                work.append((project, url, kind))
            }
        }
        let items = work
        let box = ArtifactBox(count: items.count)
        let next = IndexCounter()
        // 最多同时量 3 个（规则 8）：每个工作线程依次领下一项。
        DispatchQueue.concurrentPerform(iterations: min(Self.sizingWorkers, items.count)) { _ in
            while !isCancelled(), let index = next.take(below: items.count) {
                let item = items[index]
                guard let identity = try? FileInspection.version(at: item.url).identity else { continue }
                let building = item.kind == .rustTarget && isBuilding(item.url)
                let measured = measure(item.url, kind: item.kind, now: now, isCancelled: isCancelled)
                guard measured.size > 0, (try? FileInspection.version(at: item.url).identity) == identity else { continue }
                let built = Self.lastBuilt(item.url)
                let age = now.timeIntervalSince(built)
                let recent = age < Self.recentWindow
                let selectable = item.kind == .rustTarget ? !building : !recent
                box.set(index, ProjectArtifact(project: item.project.path, path: item.url.path, kind: item.kind,
                                               size: measured.size, lastBuilt: built, isRecent: recent,
                                               isPreselected: selectable && age >= Self.preselectAge,
                                               isBuilding: building, trimmableSize: measured.trimmable, identity: identity))
            }
        }
        return box.values.compactMap { $0 }.sorted { $0.size > $1.size }
    }

    /// 还对得上吗（规则 2、3、7）。
    private static func stillMatches(_ item: ProjectArtifact, _ url: URL, home: URL) -> Bool {
        guard DevCacheScanner.isRealDirectoryPath(url, under: home),
              let identity = item.identity, (try? FileInspection.version(at: url).identity) == identity else { return false }
        if item.kind == .xcodeDerivedData {
            return isXcodeDerivedData(url, project: URL(fileURLWithPath: item.project, isDirectory: true))
        }
        return kind(of: url) == item.kind
    }

    /// 删之前再核对（规则 5、6、7），然后移到废纸篓（`permanently` 时直接删除）。返回动过的项和跳过的个数。
    /// Rust 的 target 动的时候拿住 cargo 的锁，动完就放。
    func remove(_ items: [ProjectArtifact], home: URL, now: Date, mutator: any FileSystemMutating,
                permanently: Bool = false)
        -> (removed: [ProjectArtifactRemoval], skipped: Int) {
        var removed: [ProjectArtifactRemoval] = []
        var skipped = 0
        for item in items {
            let url = URL(fileURLWithPath: item.path, isDirectory: true)
            guard item.isSelectable, Self.stillMatches(item, url, home: home) else { skipped += 1; continue }
            var hold: CargoLockHold?
            if item.kind == .rustTarget {
                // 正在编译就不动；拿到的锁一直拿到删完。
                guard let locks = cargoLocks(url) else { skipped += 1; continue }
                hold = locks
            } else {
                guard now.timeIntervalSince(Self.lastBuilt(url)) >= Self.recentWindow else { skipped += 1; continue }
            }
            defer { hold?.release() }
            guard Self.stillMatches(item, url, home: home) else { skipped += 1; continue }
            if permanently {
                do {
                    try mutator.removePermanently(url)
                    removed.append(ProjectArtifactRemoval(item: item, trashPath: ""))
                } catch {
                    // 删到一半失败：重新量一遍剩下的，按实际删掉的记（规则 5）。
                    let left = (try? FileInspection.fileType(at: url)) == nil
                        ? 0 : measure(url, kind: item.kind, now: now).size
                    let freed = max(0, item.size - left)
                    if freed > 0 {
                        removed.append(ProjectArtifactRemoval(item: item, trashPath: "", freed: freed, isComplete: false))
                    } else {
                        skipped += 1
                    }
                }
            } else {
                guard let moved = try? mutator.moveToTrash(url) else { skipped += 1; continue }
                removed.append(ProjectArtifactRemoval(item: item, trashPath: moved.path))
            }
        }
        return (removed, skipped)
    }

    /// 「精简」一个 Rust target（规则 6）：再核对一遍，拿住 cargo 的锁，只删三天里没有任何构建用到的部分。直接删除。
    func trim(_ item: ProjectArtifact, home: URL, now: Date) -> ProjectArtifactTrimOutcome {
        let url = URL(fileURLWithPath: item.path, isDirectory: true)
        guard item.kind == .rustTarget, Self.stillMatches(item, url, home: home) else { return .unavailable }
        guard let hold = cargoLocks(url) else { return .building }
        defer { hold.release() }
        guard Self.stillMatches(item, url, home: home) else { return .unavailable }
        let result = CargoTargetSweep.trim(url, now: now)
        return .trimmed(freed: result.freed, complete: result.isComplete)
    }
}

/// 一项被动过的构建产物：去了哪里（直接删除时没有废纸篓位置）、腾出了多少。
struct ProjectArtifactRemoval: Sendable, Equatable {
    let item: ProjectArtifact
    /// 移到废纸篓时系统给出的位置；直接删除时为空。
    let trashPath: String
    /// 实际腾出（或移走）的大小；删到一半失败时是重新量过、真正删掉的那部分。
    let freed: Int64
    /// 删到一半失败、只删了一部分。
    let isComplete: Bool

    init(item: ProjectArtifact, trashPath: String, freed: Int64? = nil, isComplete: Bool = true) {
        self.item = item
        self.trashPath = trashPath
        self.freed = freed ?? item.size
        self.isComplete = isComplete
    }
}

/// 精简一个 Rust target 的结果。
enum ProjectArtifactTrimOutcome: Sendable, Equatable {
    /// 精简了；`complete` 为 false 时有一部分没删掉，`freed` 是实际腾出的。
    case trimmed(freed: Int64, complete: Bool)
    /// cargo 正在编译，没动。
    case building
    /// 文件夹已经不在、换成了链接或者不再是 Rust target，没动。
    case unavailable
}

private final class ArtifactBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ProjectArtifact?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: ProjectArtifact) { lock.withLock { storage[index] = value } }
    var values: [ProjectArtifact?] { lock.withLock { storage } }
}

/// 几个工作线程依次领下一项。
private final class IndexCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var next = 0
    func take(below limit: Int) -> Int? {
        lock.withLock {
            guard next < limit else { return nil }
            defer { next += 1 }
            return next
        }
    }
}
