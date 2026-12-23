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
//    但只看产物自己的修改时间不够：用 venv、读 node_modules 不会改动它们，天天在用的项目也会显得「很久没动」。
//    所以还看项目的活动时间（.git 的 index、HEAD、logs/HEAD，加上项目顶层的文件和文件夹）：三天内有动静的项目，
//    它的构建产物（Rust 的 target 除外，它有 cargo 的锁）不算建议项，行里说明「可能正在用」；仍然可以手动选，
//    但扫描之后项目又有新动静，删之前跳过。Python 虚拟环境旁边没有 requirements*.txt、pyproject.toml、
//    Pipfile.lock、poetry.lock、uv.lock 时也不算建议项（删掉可能装不回原来的包）。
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

    var id: String { path }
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
    /// 项目最近一次有动静的时间（规则 4）：删之前再算一遍，比它新说明扫描之后项目又有人在动。
    let projectActivity: Date
    /// 项目三天内有动静，可能正在用，所以不算建议项。Rust 的 target 不看这一条（规则 6），总是 false。
    let isProjectActive: Bool
    /// Python 虚拟环境：旁边没有依赖清单，删掉可能装不回来，所以不算建议项。别的种类总是 false。
    let lacksDependencyManifest: Bool
    /// Python 虚拟环境：`src/` 里有 git 仓库（或 `src` 存在但列不出来），可能藏着没推送的改动，不算建议项，也不能直接删除。别的种类总是 false。
    let containsGitClone: Bool

    init(project: String, path: String, kind: Kind, size: Int64, lastBuilt: Date, isRecent: Bool,
         isPreselected: Bool, isBuilding: Bool = false, trimmableSize: Int64 = 0,
         projectActivity: Date = .distantPast, isProjectActive: Bool = false, lacksDependencyManifest: Bool = false,
         containsGitClone: Bool = false) {
        self.project = project
        self.path = path
        self.kind = kind
        self.size = size
        self.lastBuilt = lastBuilt
        self.isRecent = isRecent
        self.isPreselected = isPreselected
        self.isBuilding = isBuilding
        self.trimmableSize = trimmableSize
        self.projectActivity = projectActivity
        self.isProjectActive = isProjectActive
        self.lacksDependencyManifest = lacksDependencyManifest
        self.containsGitClone = containsGitClone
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
    static let sizingWorkers = DiskWalk.maxParallel
    /// Xcode 构建数据在 build、dist 这些文件夹里往下找几层（规则 7）。
    static let derivedDataDepth = 2

    var sizer: FolderSizer = { url, isCancelled in DevCacheScanner.allocatedSize(url, isCancelled: isCancelled) }
    var repositories: @Sendable (URL) -> [URL] = { WorktreeScanner().repositories(home: $0) }
    /// 拿住一个 Rust target 里 cargo 的全部锁；正在编译时返回 nil（规则 6）。测试里可以换掉。
    var cargoLocks: @Sendable (URL) -> CargoLockHold? = CargoBuildLock.acquire
    /// 现在有没有编译器或构建工具（xcodebuild 等）在运行（读不出来也当作有）。测试里可以换掉。
    /// 项目构建产物只看真正的编译器和 xcodebuild、swift-build：Xcode 一开着，常驻的 XCBBuildService、
    /// SWBBuildService 就一直在，算进来会让旧项目的 .build 和构建数据永远清不掉（规则 7）。
    var buildRunning: @Sendable () -> Bool = { TempScanner.isProjectBuildRunning() }
    /// 正在运行进程用到的路径（可执行文件、参数里的路径、工作目录）；读不出来时返回 nil。测试里可以换掉。
    /// `.venv/bin/python` 默认是指向外面的符号链接、`node` 也在 node_modules 外面，只看可执行文件路径看不出在用。
    var runningProcessUsage: @Sendable () -> [DevCacheScanner.ProcessUsage]? = { DevCacheScanner.runningProcessUsages() }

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
    /// Python 虚拟环境旁边有这些之一，才算装得回来（规则 4）；另外 requirements*.txt 也算。
    static let pythonManifests: Set<String> = ["pyproject.toml", "Pipfile.lock", "poetry.lock", "uv.lock"]
    /// 项目活动时间看的 git 文件（相对 git 目录）。
    static let gitActivityFiles = ["index", "HEAD", "logs/HEAD"]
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

    /// 虚拟环境旁边有没有能装回依赖的清单（规则 4）。
    static func hasDependencyManifest(besideVenv venv: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: venv.deletingLastPathComponent().path)) ?? []
        return names.contains { name in
            pythonManifests.contains(name) || (name.hasPrefix("requirements") && name.hasSuffix(".txt"))
        }
    }

    /// Python 虚拟环境的 `src/` 里有没有 git 仓库（如 `pip install -e git+...` 的默认位置）：
    /// `src` 是真的文件夹且任一直接子目录里有 `.git`（文件或文件夹，不跟随符号链接），
    /// 或 `src` 存在但列不出来时返回 true。不扫描 site-packages。
    static func containsGitClone(inVenv venv: URL) -> Bool {
        let src = venv.appendingPathComponent("src", isDirectory: true)
        let srcType: FileType
        do {
            srcType = try FileInspection.fileType(at: src)
        } catch let error as POSIXError where error.code == .ENOENT {
            return false
        } catch {
            return true
        }
        guard srcType == .directory else { return false }
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: src.path) else {
            return true
        }
        for name in children {
            let child = src.appendingPathComponent(name, isDirectory: true)
            let childType: FileType
            do {
                childType = try FileInspection.fileType(at: child)
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            } catch {
                return true
            }
            guard childType == .directory else { continue }
            do {
                let dotGitType = try FileInspection.fileType(at: child.appendingPathComponent(".git"))
                if dotGitType == .directory || dotGitType == .regular { return true }
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            } catch {
                return true
            }
        }
        return false
    }

    /// 项目的 git 目录：仓库里是 .git 文件夹，工作树里是 .git 文件（「gitdir: 路径」，可以是相对路径）。
    static func gitDirectory(of project: URL) -> URL? {
        let dotGit = project.appendingPathComponent(".git")
        switch try? FileInspection.fileType(at: dotGit) {
        case .directory:
            return dotGit
        case .regular:
            guard let text = try? String(contentsOf: dotGit, encoding: .utf8),
                  let line = text.split(whereSeparator: \.isNewline).first,
                  line.hasPrefix("gitdir:") else { return nil }
            let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, relativeTo: project).standardizedFileURL
        default:
            return nil
        }
    }

    /// 项目最近一次有动静的时间（规则 4）：git 的 index、HEAD、logs/HEAD，加上项目顶层的文件和文件夹自己的修改时间
    /// （不进依赖和输出文件夹）。读不到的当作没有。
    static func projectActivity(_ project: URL) -> Date {
        var latest = Date.distantPast
        func consider(_ url: URL) {
            if let date = try? FileInspection.version(at: url).modifiedAt, date > latest { latest = date }
        }
        if let git = gitDirectory(of: project) {
            for name in gitActivityFiles { consider(git.appendingPathComponent(name)) }
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: project.path)) ?? []
        for name in names.sorted().prefix(500) where !skipped.contains(name) && name != ".DS_Store" {
            consider(project.appendingPathComponent(name))
        }
        return latest
    }

    /// 项目文件夹：仓库本身和它登记的、还在的工作树。
    func projects(home: URL, repositories: [URL]? = nil, isCancelled: () -> Bool = { false }) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        let worktrees = WorktreeScanner()
        let repos = repositories ?? self.repositories(home)
        for repo in repos {
            guard !isCancelled() else { return [] }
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
        guard kind == .rustTarget else { return CargoTargetMeasure(size: sizer(url, isCancelled), trimmable: 0) }
        return CargoTargetSweep.measure(url, now: now, isCancelled: isCancelled)
    }

    func scan(home: URL, now: Date, repositories: [URL]? = nil, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [ProjectArtifact] {
        var work: [(project: URL, url: URL, kind: ProjectArtifact.Kind)] = []
        for project in projects(home: home, repositories: repositories, isCancelled: isCancelled) where !isCancelled() {
            for (url, kind) in artifacts(in: project) { work.append((project, url, kind)) }
        }
        guard !isCancelled() else { return [] }
        // 嵌套仓库或仓库内的非隐藏工作树：同一个产物可能被外层和内层项目各扫到一次。
        // 按规范化产物路径只留一份，归属给项目路径最长的（最内层）项目，活动时间、进程占用和显示都以它为准。
        // 不在 artifacts(in:) 里遇到 .git 就停，否则子模块（只有 .git 文件、不会被当作独立项目）的产物会漏掉。
        var owned: [String: (project: URL, url: URL, kind: ProjectArtifact.Kind)] = [:]
        var orderedKeys: [String] = []
        for entry in work {
            let key = entry.url.standardizedFileURL.path
            if let existing = owned[key] {
                if entry.project.standardizedFileURL.path.count > existing.project.standardizedFileURL.path.count {
                    owned[key] = entry
                }
            } else {
                owned[key] = entry
                orderedKeys.append(key)
            }
        }
        let items = orderedKeys.compactMap { owned[$0] }
        // 只有真有归属于自己的非 Rust 构建产物的项目才算活动时间。
        var activities: [String: Date] = [:]
        for item in items where item.kind != .rustTarget && activities[item.project.path] == nil {
            activities[item.project.path] = Self.projectActivity(item.project)
        }
        let activityByProject = activities
        // 每一种都要看有没有程序正从里面运行（规则 16）：构建出来的 App、.build/release 里的工具、
        // target/release 里的二进制、`next start` 用的 .next 被运行时都不会改动文件夹，修改时间看不出在用。
        let processUsage = items.isEmpty ? nil : runningProcessUsage()
        let box = ArtifactBox(count: items.count)
        // 统一走 BoundedParallel，受全进程磁盘遍历上限约束（规则 8）。
        BoundedParallel.forEach(count: items.count, maxConcurrent: Self.sizingWorkers, isCancelled: isCancelled) { index in
            guard !isCancelled() else { return }
            let item = items[index]
            let building = item.kind == .rustTarget && isBuilding(item.url)
            let measured = measure(item.url, kind: item.kind, now: now, isCancelled: isCancelled)
            guard !isCancelled() else { return }   // 量到一半被取消：大小是截断的，不记
            guard measured.size > 0 else { return }
            let built = Self.lastBuilt(item.url)
            let age = now.timeIntervalSince(built)
            let recent = age < Self.recentWindow
            let selectable = item.kind == .rustTarget ? !building : !recent
            // 项目活动（规则 4）：Rust 的 target 有 cargo 的锁，不看这一条。
            let activity = activityByProject[item.project.path] ?? .distantPast
            let projectActive = item.kind != .rustTarget && now.timeIntervalSince(activity) < Self.recentWindow
            let unpinned = item.kind == .pythonVenv && !Self.hasDependencyManifest(besideVenv: item.url)
            let hasGitClone = item.kind == .pythonVenv && Self.containsGitClone(inVenv: item.url)
            // 有程序在用这个文件夹：不建议，但可以手动选（规则 16）。
            // 进程用到的路径读不出来时不能当作建议项（但不整批挡住）。
            // 只有 .venv、node_modules、.next 才看「解释器的工作目录在项目里」：项目里随便一个 node 进程
            // 不该挡住 Rust 的 target、.build 和 Xcode 构建数据（那几种看进程自己用到的路径）。
            let processProject = item.kind == .pythonVenv || item.kind == .nodeModules || item.kind == .nextBuild
            let processInUse = DevCacheScanner.isFolderInUse(item.url, project: processProject ? item.project : nil,
                                                            usages: processUsage)
            let processUnknown = processInUse == nil
            let processRunning = processInUse == true
            box.set(index, ProjectArtifact(project: item.project.path, path: item.url.path, kind: item.kind,
                                           size: measured.size, lastBuilt: built, isRecent: recent,
                                           isPreselected: selectable && !projectActive && !unpinned && !hasGitClone && !processUnknown && !processRunning && age >= Self.preselectAge,
                                           isBuilding: building, trimmableSize: measured.trimmable,
                                           projectActivity: activity, isProjectActive: projectActive,
                                           lacksDependencyManifest: unpinned,
                                           containsGitClone: hasGitClone))
        }
        return box.values.compactMap { $0 }.sorted { $0.size > $1.size }
    }

    /// 还对得上吗（规则 2、3、7）。
    private static func stillMatches(_ item: ProjectArtifact, _ url: URL, home: URL) -> Bool {
        guard DevCacheScanner.isRealDirectoryPath(url, under: home) else { return false }
        if item.kind == .xcodeDerivedData {
            return isXcodeDerivedData(url, project: URL(fileURLWithPath: item.project, isDirectory: true))
        }
        return kind(of: url) == item.kind
    }

    /// 删之前再核对（规则 5、6、7），然后移到废纸篓（`permanently` 时直接删除）。返回动过的项、跳过个数与明确原因计数。
    /// Rust 的 target 动的时候拿住 cargo 的锁，动完就放。
    /// `onItem` 在每一项移走（或删除）之后立刻调用，用来马上写进清理记录：整批要几分钟，中途退出或崩溃时已经动过的不会没有记录。
    func remove(_ items: [ProjectArtifact], home: URL, now: Date, mutator: any FileSystemMutating,
                permanently: Bool = false, isCancelled: @Sendable () -> Bool = { false },
                onItem: (@Sendable (ProjectArtifactRemoval) -> Void)? = nil)
        -> (removed: [ProjectArtifactRemoval], skipped: Int, skippedReasons: [ProjectArtifactSkipReason: Int]) {
        var removed: [ProjectArtifactRemoval] = []
        func record(_ removal: ProjectArtifactRemoval) {
            removed.append(removal)
            onItem?(removal)
        }
        var skipped = 0
        var skippedReasons: [ProjectArtifactSkipReason: Int] = [:]
        func skip(_ reason: ProjectArtifactSkipReason? = nil) {
            if let reason { skippedReasons[reason, default: 0] += 1 }
            skipped += 1
        }
        func checkInUse(_ item: ProjectArtifact, _ url: URL) -> ProjectArtifactSkipReason? {
            switch item.kind {
            case .xcodeDerivedData, .swiftBuild:
                if buildRunning() { return .buildRunning }
            case .pythonVenv, .nodeModules, .nextBuild, .rustTarget:
                break
            }
            // 规则 16：每一项删除前都重新读一次进程用到的路径（批量可能要好几分钟，中途启动的服务也要挡住）。
            // 进程表读不出来（nil）时不整批挡住，只在确认有进程在用这个文件夹时跳过。
            guard let usages = runningProcessUsage() else { return nil }
            let processProject = item.kind == .pythonVenv || item.kind == .nodeModules || item.kind == .nextBuild
            let inUse = DevCacheScanner.isFolderInUse(url, project: processProject ? URL(fileURLWithPath: item.project, isDirectory: true) : nil,
                                                      usages: usages)
            return inUse == true ? .processRunning : nil
        }
        // 每个项目动过之后的活动时间：我们自己删东西会改动项目顶层文件夹的修改时间，不能当成别人在用。
        var ownActivity: [String: Date] = [:]
        for item in items {
            // 用户点了「停止」：手上这一项已经处理完，后面的不再开始（已经动过的照常记录）。
            if isCancelled() { break }
            let url = URL(fileURLWithPath: item.path, isDirectory: true)
            guard item.isSelectable, Self.stillMatches(item, url, home: home) else { skip(); continue }
            let projectURL = URL(fileURLWithPath: item.project, isDirectory: true)
            if item.kind != .rustTarget {
                // 扫描之后项目又有动静、而且是三天内：可能正在用，跳过（规则 4）。
                let activity = Self.projectActivity(projectURL)
                let baseline = max(item.projectActivity, ownActivity[item.project] ?? .distantPast)
                guard activity <= baseline || now.timeIntervalSince(activity) >= Self.recentWindow else { skip(); continue }
            }
            if let reason = checkInUse(item, url) { skip(reason); continue }
            var didRemove = false
            defer { if didRemove { ownActivity[item.project] = Self.projectActivity(projectURL) } }
            var hold: CargoLockHold?
            if item.kind == .rustTarget {
                // 正在编译就不动；拿到的锁一直拿到删完。
                guard let locks = cargoLocks(url) else { skip(); continue }
                hold = locks
            } else {
                guard now.timeIntervalSince(Self.lastBuilt(url)) >= Self.recentWindow else { skip(); continue }
            }
            defer { hold?.release() }
            if permanently {
                if item.kind == .pythonVenv, Self.containsGitClone(inVenv: url) { skip(.containsGitClone); continue }
                // 失败时要按删除前刚量的大小算腾出多少，避免扫描后变大过导致部分删除算成 0。
                let sizeBeforeDelete = measure(url, kind: item.kind, now: now).size
                if let reason = checkInUse(item, url) { skip(reason); continue }
                if item.kind == .pythonVenv, Self.containsGitClone(inVenv: url) { skip(.containsGitClone); continue }
                do {
                    try mutator.removePermanently(url)
                    didRemove = true
                    record(ProjectArtifactRemoval(item: item, trashPath: ""))
                } catch {
                    // 删到一半失败：重新量一遍剩下的，按实际删掉的记（规则 5）。
                    let left = (try? FileInspection.fileType(at: url)) == nil
                        ? 0 : measure(url, kind: item.kind, now: now).size
                    let freed = max(0, sizeBeforeDelete - left)
                    if freed > 0 {
                        didRemove = true
                        record(ProjectArtifactRemoval(item: item, trashPath: "", freed: freed, isComplete: false))
                    } else {
                        skip()
                    }
                }
            } else {
                guard let moved = try? mutator.moveToTrash(url) else { skip(); continue }
                didRemove = true
                record(ProjectArtifactRemoval(item: item, trashPath: moved.path))
            }
        }
        return (removed, skipped, skippedReasons)
    }

    /// 「精简」一个 Rust target（规则 6）：再核对一遍，拿住 cargo 的锁，只删三天里没有任何构建用到的部分。直接删除。
    func trim(_ item: ProjectArtifact, home: URL, now: Date) -> ProjectArtifactTrimOutcome {
        let url = URL(fileURLWithPath: item.path, isDirectory: true)
        guard item.kind == .rustTarget, Self.stillMatches(item, url, home: home) else { return .unavailable }
        guard let hold = cargoLocks(url) else { return .building }
        defer { hold.release() }
        let result = CargoTargetSweep.trim(url, now: now)
        return .trimmed(freed: result.freed, complete: result.isComplete)
    }
}

/// 删除项目构建产物时跳过的具体原因。
enum ProjectArtifactSkipReason: Equatable, Sendable {
    /// 有编译器或构建工具（xcodebuild 等）正在运行。
    case buildRunning
    /// 有正在运行的程序在用这个文件夹或它所在的项目（可执行文件／参数在文件夹内，或解释器的工作目录在项目里）。
    case processRunning
    /// Python 虚拟环境的 `src/` 里有 git 仓库（或 `src` 存在但列不出来），只能移到废纸篓，不能直接删除。
    case containsGitClone
}

/// 一项被动过的构建产物：去了哪里（直接删除时没有废纸篓位置）、腾出了多少。
struct ProjectArtifactRemoval: Sendable, Equatable {
    /// 对应的清理记录条目的 id：逐项写入和批量结束时再写一次用同一个 id，不会重复。
    let id = UUID()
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
