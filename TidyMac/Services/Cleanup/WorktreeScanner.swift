import Foundation

// 「Git 工作树」清理：AI 助手、并行开发留下的工作树（Conductor、Codex、Claude Code 的 worktrees 等）。
//
// 规矩（见 WorktreeTests）：
// 1. 只从仓库自己的登记（.git/worktrees/<名字>/gitdir）找工作树，不靠猜文件夹名。
// 2. Tidy Mac 不直接删工作树：删除交给 git，在「终端」里运行。脚本对每个工作树先核对
//    ——没有未提交的改动、当前提交已经进了主分支——都满足才 `git worktree remove`，
//    （没被 git 管的依赖、构建产物：整个未跟踪的 .venv、node_modules，和最外层的 dist、build… 不算改动，会随工作树一起删；
//     除此之外任何改动、任何别的未跟踪文件都算，跳过）
//    被 git 忽略的东西 `git worktree remove` 会不声不响地删掉（.env.local、密钥、本地数据库），所以脚本自己先看：
//    依赖、构建产物、符号链接，以及和主仓库里同一位置一模一样的文件不算；别的就是「只在这里有」，跳过并写出是哪个。
//    「进了主分支」：普通合并（是主分支的祖先），或 squash 合并（把它合进主分支，主分支一点不变）。
//    普通合并的分支用 `git branch -d` 删；squash 合并的分支 git 认不出，确认分支就停在这个提交上才 `-D`。
//    你另外选了「已推送的也清理」时：没进主分支、但提交都在远程分支上的，也移除工作树并删本地分支
//    （远程分支不动）；有还没推送的提交的，跳过。不满足的跳过并说明原因。
//    开始前先 `git fetch --prune origin`，连不上就用本地已有的远程记录。
//    「合进主分支后主分支又改了同几行」的 squash 合并，用补丁指纹（git patch-id）再认一次；
//    指纹只是很像，不是证明（同样的改动可能在别处，也可能合并后又撤回了），所以只移除工作树，分支留着。
//    从不用 `git worktree remove --force`：先只删掉核对过的依赖、构建产物，剩下的交给 git 自己再把一次关。
//    下面这些 `git status` 看不出来，脚本单独查，有就跳过：标了 skip-worktree／assume-unchanged 的文件、子模块、
//    里面嵌着的别的 git 仓库或工作树、没做完的合并／变基（自动暂存的改动只在它的登记里）。
//    移除前的最后一刻再从头核对一遍，和第一次不一样就不动。
// 3. 锁住的工作树（git worktree lock）不能选；一天内改动过的也不能选（可能有 AI 助手、编辑器正在里面干活）。
//    脚本自己在移除前再核对一次：有终端或程序的当前目录在工作树里（lsof），或者最新的文件改动不到一天
//    （已跟踪的和没被忽略的未跟踪文件），就跳过；查不出来（没有 lsof、读不到修改时间）同样跳过——拿不准就不删。
// 4. 工作树文件夹已经不在的登记，用 `git worktree remove` 逐个清掉。不用 `git worktree prune`：
//    它没有「只清这一个」的选项，会把没选中的失效登记（例如在没挂载的外接盘上的）一起清掉。
//    它所在的磁盘没连接、登记里还有暂存的内容或没做完的合并／变基，都不清：文件夹可能只是暂时不在。
// 5. 「空壳」：文件夹还在，但里面没有 `.git`（文件被清理工具删光，只剩空的目录树）。git 认为这种登记已失效
//    （prunable），文件夹在时 `git worktree remove` 也拒绝处理。只在 git 自己列为 prunable、里面没有任何文件
//    （也没有链接）时，才先删掉空目录树，再按规则 4 清掉这一个登记。
//    对空壳从不运行 status / rev-parse（在仓库里时 `git -C` 会往上读到别的仓库）。
//    空壳必须同时满足：没有 `.git`，并且整棵目录树里没有任何文件或链接（只剩空目录）。有文件的不是空壳：
//    它的登记里还有 index、HEAD，清掉就永久丢了。脚本里再核对一遍。
//    规则 4、5 都要求工作树的 HEAD 停在某个分支、远程分支或标签上才清（游离 HEAD 的提交可能只在登记目录里，
//    清掉之后就找不回来了）。

struct Worktree: Identifiable, Sendable, Equatable {
    var id: String { path }
    /// 主仓库（绝对路径）。
    let repository: String
    /// 工作树文件夹（绝对路径）。
    let path: String
    /// 分支名；分离头指针时为 nil。
    let branch: String?
    let isLocked: Bool
    /// 文件夹已经不在了，只剩登记。
    let isMissing: Bool
    let size: Int64
    let lastModified: Date
    /// 本地分支和 origin 上的同名分支停在同一个提交（只是提示；真正的核对在终端里做）。
    var isPushed: Bool = false
    /// 空壳：文件夹还在，里面没有 `.git`，也没有任何文件（只剩空目录），登记已经失效。和 isMissing 互斥。
    var isHollow: Bool = false
    /// 分离头指针时 HEAD 指向的提交（用于悬停提示区分不同游离工作树）。
    var headSHA: String? = nil
    /// 工作树在授权的个人文件夹之外：沙盒里不能量大小、也不能读里面最新改动，终端脚本会再核对。
    var isOutsideHome: Bool = false

    var name: String { (path as NSString).lastPathComponent }
    var repositoryName: String { (repository as NSString).lastPathComponent }

    /// 界面显示的简短名字：Codex 的 `.codex/worktrees/<task>/<repo>` 取 `<task>`，
    /// `.claude/worktrees/<n>` 取 `<n>`，`…/<parent>/scratch/wt` 取 `<parent前8位>/wt`，其余取末级目录名。
    var displayName: String {
        Self.displayName(forPath: path)
    }

    static func displayName(forPath path: String) -> String {
        let components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return (path as NSString).lastPathComponent }
        // ~/.codex/worktrees/<task>/<repo> -> <task>
        if let codex = components.lastIndex(of: ".codex"),
           codex + 3 < components.count,
           components[codex + 1] == "worktrees" {
            return components[codex + 2]
        }
        // …/.claude/worktrees/<name> -> <name>
        if let claude = components.lastIndex(of: ".claude"),
           claude + 2 < components.count,
           components[claude + 1] == "worktrees" {
            return components[claude + 2]
        }
        // …/<uuid>/scratch/wt -> <uuid前8位>/wt
        if components.count >= 3,
           components[components.count - 2] == "scratch",
           components[components.count - 1] == "wt" {
            let parent = components[components.count - 3]
            return String(parent.prefix(8)) + "/wt"
        }
        return components[components.count - 1]
    }

    /// 短提交哈希（最多 7 位）。
    var shortHeadSHA: String? {
        guard let headSHA, !headSHA.isEmpty else { return nil }
        return String(headSHA.prefix(7))
    }

    /// 一天内改动过：AI 助手、编辑器可能正在里面干活（文件夹已经不在、空壳或在个人文件夹外的不算）。
    func isRecent(now: Date = Date()) -> Bool {
        !isMissing && !isHollow && !isOutsideHome && now.timeIntervalSince(lastModified) < WorktreeCleanupScript.recentWindow
    }

    /// 能不能选：锁住的不能；一天内改动过的不能（文件夹已经不在或在个人文件夹外的由终端脚本再核对）。
    func isSelectable(now: Date = Date()) -> Bool {
        if isLocked { return false }
        return isMissing || isOutsideHome || !isRecent(now: now)
    }

    /// 每个工作树去掉「项目构建产物」页已经单独列出的 node_modules、target、.venv 等之后的大小（键是工作树路径）。
    /// 概览把两页的数字加在一起，同一份文件夹不能算两次；还没查构建产物时 `artifacts` 为空，大小不变。
    /// 构建产物放在最里面（路径最长）的那个工作树名下，同一个路径只扣一次；扣得比工作树本身还大时按 0 算。
    static func sizesExcludingArtifacts(_ worktrees: [Worktree], artifacts: [ProjectArtifact]) -> [String: Int64] {
        func normalized(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }
        let owners = worktrees.filter { !$0.isMissing && !$0.isHollow && !$0.isOutsideHome }
            .map { (id: $0.id, prefix: normalized($0.path) + "/") }
            .sorted { $0.prefix.count > $1.prefix.count }
        var covered: [String: Int64] = [:]
        var seen: Set<String> = []
        for artifact in artifacts {
            let path = normalized(artifact.path)
            guard seen.insert(path).inserted,
                  let owner = owners.first(where: { path.hasPrefix($0.prefix) }) else { continue }
            covered[owner.id, default: 0] += artifact.size
        }
        return Dictionary(worktrees.map { ($0.id, max(0, $0.size - (covered[$0.id] ?? 0))) },
                          uniquingKeysWith: { first, _ in first })
    }
}

struct WorktreeScanner: Sendable {
    /// 找仓库时最多往下几层（~/Documents/GitHub/<仓库> 是第 3 层）。
    var maxDepth = 4
    var sizer: FolderSizer = { url, isCancelled in DevCacheScanner.allocatedSize(url, isCancelled: isCancelled) }
    /// 列出目录项的名字（测试可注入以统计遍历了哪些目录、验证遇到仓库就不再往下钻）。
    var listDirectory: @Sendable (URL) -> [String]? = { try? FileManager.default.contentsOfDirectory(atPath: $0.path) }

    // l10n:data-begin
    /// 找仓库时跳过的文件夹：依赖、构建产物、系统和应用数据。
    static let skippedNames: Set<String> = ["node_modules", "Library", "build", ".build", "DerivedData", "Pods",
                                             ".Trash", "dist", "target", ".venv", "venv", "vendor"]
    /// 隐藏文件夹里只进这几个（AI 助手放工作树的地方）。
    static let hiddenAllowed: Set<String> = [".codex", ".claude", ".grok", ".cursor", ".worktrees", ".conductor"]
    // l10n:data-end

    /// 找仓库时会不会进入这个名字的子文件夹（`discoverRepositories` 与 `FileInspection.unreadableChildren(of:)` 共用）。
    static func shouldEnterDirectory(named name: String) -> Bool {
        if skippedNames.contains(name) || name == ".git" { return false }
        if name.hasPrefix("."), !hiddenAllowed.contains(name) { return false }
        return true
    }

    /// 找仓库的结果：找到的仓库，以及个人文件夹顶层因为没权限而列不出来的文件夹（规则 3）。
    /// 后者用来在界面上说明「结果不完整」，免得一个空列表看起来像「这里没有工作树」。
    struct RepositoryDiscovery: Sendable, Equatable {
        var repositories: [URL] = []
        /// 相对个人文件夹的路径，例如「Documents」。只报告顶层：macOS 的授权是按顶层文件夹问的。
        var unreadableFolders: [String] = []
    }

    /// 个人文件夹下的 git 仓库（有 .git 文件夹的）。
    /// 找到仓库后仍往下找：外层文件夹随手 `git init` 过、真正的仓库在里面，是常见的摆法。
    /// 每个目录查一次 `isCancelled()`，取消后立即停下（返回不完整结果，调用者需自行丢弃）。
    func discoverRepositories(home: URL, isCancelled: () -> Bool = { false }) -> RepositoryDiscovery {
        var found: [URL] = []
        var unreadable: [String] = []
        var cancelled = false
        func visit(_ url: URL, depth: Int, relative: String) {
            guard depth <= maxDepth, !cancelled else { return }
            if isCancelled() {
                cancelled = true
                return
            }
            let listed = listDirectory(url)
            // 列不出来时要知道是不是没权限：没权限的顶层文件夹要报出来，空文件夹、不存在的都不报。
            if listed == nil, depth == 1, FileInspection.isPermissionDeniedListing(at: url) {
                unreadable.append(relative)
            }
            let names = listed ?? []
            let isRepo = names.contains(".git")
                && (try? FileInspection.fileType(at: url.appendingPathComponent(".git"))) == .directory
            if isRepo {
                found.append(url)
            }
            for name in names.sorted() {
                if cancelled { return }
                guard Self.shouldEnterDirectory(named: name) else { continue }
                let child = url.appendingPathComponent(name, isDirectory: true)
                guard (try? FileInspection.fileType(at: child)) == .directory else { continue }
                visit(child, depth: depth + 1, relative: relative.isEmpty ? name : relative + "/" + name)
            }
        }
        visit(home, depth: 0, relative: "")
        return RepositoryDiscovery(repositories: found, unreadableFolders: unreadable.sorted())
    }

    /// 只要仓库列表（旧的调用方式）。
    func repositories(home: URL, isCancelled: () -> Bool = { false }) -> [URL] {
        discoverRepositories(home: home, isCancelled: isCancelled).repositories
    }

    /// 读一个引用指向的提交：先看单独的引用文件，再看 packed-refs。
    static func resolve(_ ref: String, gitDir: URL) -> String? {
        if let loose = try? String(contentsOf: gitDir.appendingPathComponent(ref), encoding: .utf8) {
            let sha = loose.trimmingCharacters(in: .whitespacesAndNewlines)
            return sha.isEmpty || sha.hasPrefix("ref:") ? nil : sha
        }
        guard let packed = try? String(contentsOf: gitDir.appendingPathComponent("packed-refs"), encoding: .utf8) else { return nil }
        for line in packed.split(separator: "\n") where line.hasSuffix(" " + ref) {
            return String(line.prefix { $0 != " " })
        }
        return nil
    }

    /// 本地分支是否和 origin 上的同名分支一致。
    static func isPushed(branch: String?, repository: URL) -> Bool {
        guard let branch else { return false }
        let gitDir = repository.appendingPathComponent(".git", isDirectory: true)
        guard let local = resolve("refs/heads/" + branch, gitDir: gitDir) else { return false }
        return resolve("refs/remotes/origin/" + branch, gitDir: gitDir) == local
    }

    /// 读工作树自己的 `.git` 文件里的 `gitdir:` 指向（相对路径按工作树本身解析）；不是普通文件、读不到或格式不对时返回 nil。
    private static func gitdirTarget(of worktreePath: String) -> URL? {
        let worktreeURL = URL(fileURLWithPath: worktreePath, isDirectory: true)
        let dotGitFile = worktreeURL.appendingPathComponent(".git")
        guard (try? FileInspection.fileType(at: dotGitFile)) == .regular,
              let content = try? String(contentsOf: dotGitFile, encoding: .utf8),
              let firstLine = content.split(separator: "\n", maxSplits: 1).first else { return nil }
        let line = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("gitdir:") else { return nil }
        let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return raw.hasPrefix("/")
            ? URL(fileURLWithPath: raw, isDirectory: true)
            : URL(fileURLWithPath: raw, relativeTo: worktreeURL).standardizedFileURL
    }

    /// 两个目录是不是同一个：优先按文件身份比较（不受符号链接、/private 与大小写影响）。
    private static func isSameDirectory(_ lhs: URL, _ rhs: URL) -> Bool {
        if let leftID = try? FileInspection.version(at: lhs).identity,
           let rightID = try? FileInspection.version(at: rhs).identity {
            return leftID == rightID
        }
        return lhs.resolvingSymlinksInPath().standardizedFileURL.path
            == rhs.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// 一个仓库登记的工作树（支持 git 2.48+ 的相对路径 gitdir）。
    func worktrees(of repository: URL) -> [(path: String, branch: String?, locked: Bool, headSHA: String?)] {
        let admin = repository.appendingPathComponent(".git/worktrees", isDirectory: true)
        var result: [(String, String?, Bool, String?)] = []
        for name in SpaceAnalyzer.children(of: admin) {
            let folder = admin.appendingPathComponent(name, isDirectory: true)
            guard let gitdir = try? String(contentsOf: folder.appendingPathComponent("gitdir"), encoding: .utf8) else { continue }
            let dotGit = gitdir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dotGit.isEmpty else { continue }
            let resolvedDotGit = dotGit.hasPrefix("/")
                ? dotGit
                : URL(fileURLWithPath: dotGit, relativeTo: folder).standardizedFileURL.path
            guard resolvedDotGit.hasSuffix("/.git") else { continue }
            let path = (resolvedDotGit as NSString).deletingLastPathComponent
            // 复制过的仓库里 gitdir 还指着原仓库的工作树：只有工作树的 .git 可读且明确指向别的已有登记目录时才跳过，
            // 让真正的所属仓库在扫描时认领它；缺失、空壳、读不到或原仓库已挪走的照旧保留。
            if let target = Self.gitdirTarget(of: path),
               (try? FileInspection.fileType(at: target)) == .directory,
               !Self.isSameDirectory(target, folder) {
                continue
            }
            let head = (try? String(contentsOf: folder.appendingPathComponent("HEAD"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let branch = head.hasPrefix("ref: refs/heads/") ? String(head.dropFirst("ref: refs/heads/".count)) : nil
            let headSHA = branch == nil && !head.isEmpty && !head.hasPrefix("ref:") ? head : nil
            let locked = FileManager.default.fileExists(atPath: folder.appendingPathComponent("locked").path)
            result.append((path, branch, locked, headSHA))
        }
        return result
    }

    /// 标准化后的路径是否落在 `home` 目录内（考虑 `/var` 与 `/private/var` 等价写法，不跟随链接）。
    static func isUnder(_ path: String, home: URL) -> Bool {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let homePath = home.standardizedFileURL.path
        var prefixes = [homePath]
        if homePath.hasPrefix("/private/") {
            prefixes.append(String(homePath.dropFirst("/private".count)))
        } else if homePath.hasPrefix("/var/") || homePath.hasPrefix("/tmp/") {
            prefixes.append("/private" + homePath)
        }
        return prefixes.contains { normalized == $0 || normalized.hasPrefix($0 + "/") }
    }

    /// 文件夹里确定没有 `.git`（连链接也没有）才算空壳；读不到（权限等）当作不是，宁可少做。
    static func lacksDotGit(_ folder: URL) -> Bool {
        do {
            _ = try FileInspection.fileType(at: folder.appendingPathComponent(".git"))
            return false
        } catch let error as POSIXError {
            return error.code == .ENOENT
        } catch {
            return false
        }
    }

    /// 整棵目录树里没有任何文件、链接或别的非目录（只剩空目录）才算；读不到（权限等）当作有，宁可少做。
    static func holdsNoFiles(_ folder: URL, budget: Int = 20_000) -> Bool {
        var pending = [folder]
        var visited = 0
        while let current = pending.popLast() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: current.path) else { return false }
            for name in names {
                visited += 1
                if visited > budget { return false }
                let child = current.appendingPathComponent(name, isDirectory: true)
                guard let type = try? FileInspection.fileType(at: child), type == .directory else { return false }
                pending.append(child)
            }
        }
        return true
    }

    func scan(home: URL, repositories: [URL]? = nil, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [Worktree] {
        let repos = repositories ?? self.repositories(home: home, isCancelled: isCancelled)
        guard !isCancelled() else { return [] }
        var collected: [(repo: String, path: String, branch: String?, locked: Bool, headSHA: String?)] = []
        var seen: Set<String> = []
        for repo in repos {
            guard !isCancelled() else { return [] }
            for entry in worktrees(of: repo) where seen.insert(entry.path).inserted {
                collected.append((repo.path, entry.path, entry.branch, entry.locked, entry.headSHA))
            }
        }
        let items = collected
        let box = WorktreeBox(count: items.count)
        let sizer = sizer
        BoundedParallel.forEach(count: items.count, maxConcurrent: DiskWalk.maxParallel, isCancelled: isCancelled) { index in
            guard !isCancelled() else { return }
            let item = items[index]
            let url = URL(fileURLWithPath: item.path, isDirectory: true)
            let exists = (try? FileInspection.fileType(at: url)) == .directory
            let outsideHome = !Self.isUnder(item.path, home: home)
            let size = exists && !outsideHome ? sizer(url, isCancelled) : 0
            guard !isCancelled() else { return }   // 量到一半被取消：大小是截断的，不记
            box.set(index, Worktree(
                repository: item.repo, path: item.path, branch: item.branch, isLocked: item.locked,
                isMissing: !exists, size: size,
                lastModified: exists && !outsideHome ? DevCacheScanner.latestModification(of: url) : .distantPast,
                isPushed: Self.isPushed(branch: item.branch, repository: URL(fileURLWithPath: item.repo, isDirectory: true)),
                isHollow: exists && !outsideHome && Self.lacksDotGit(url) && Self.holdsNoFiles(url),
                headSHA: item.headSHA,
                isOutsideHome: outsideHome))
        }
        return box.values.compactMap { $0 }.sorted { $0.size > $1.size }
    }
}

private final class WorktreeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Worktree?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: Worktree) { lock.withLock { storage[index] = value } }
    var values: [Worktree?] { lock.withLock { storage } }
}

/// 生成在「终端」里运行的清理脚本（规则 2）。
enum WorktreeCleanupScript {
    struct Messages {
        var removed: String
        var dirty: String
        var unmerged: String
        var failed: String
        var pruned: String
        var done: String
        var removedPushed = ""
        var unpushed = ""
        /// 没能确认提交已经在 origin 远程上（没有 origin，或这次没更新成功）。
        var unverified = ""
        var fetching = ""
        var offline = ""
        var inUse = ""
        var recent = ""
        var hollowDone = ""
        var hollowSkipped = ""
        var hollowHasFiles = ""
        var hollowUnreachable = ""
        /// 有被忽略、只在这里有的文件；{path} 由脚本替换成其中一个。
        var ignored = ""
        /// 有子模块、嵌着别的 git 仓库，或没做完的合并／变基。
        var special = ""
        /// 失效的登记里还有暂存的内容，或没做完的合并／变基。
        var recordBusy = ""
        /// 检查之后被锁上了。
        var locked = ""
        /// 工作树自己的 .git 指向另一个仓库（复制过的仓库残留的登记）。
        var foreignRepo = ""
        /// 分支没删：只是看起来合并过、移除期间又有新提交、或别处还在用。
        var branchLeft = ""
        /// 移到一半失败：登记没了，文件夹还剩一部分。
        var partial = ""
        /// 工作树所在的磁盘没有连接。
        var unmounted = ""
        var branchKept = ""
        /// 删掉分支后的提示，{branch}、{sha} 由脚本替换。
        var restoreHint = ""
        /// 最后的提示，{path} 是记录文件的路径。
        var logNote = ""

        static var localized: Messages {
            Messages(
                removed: String(localized: "已移除"),
                dirty: String(localized: "跳过：有没提交的改动"),
                unmerged: String(localized: "跳过：还没合并进主分支"),
                failed: String(localized: "没能移除"),
                pruned: String(localized: "已清掉不存在的工作树登记"),
                done: String(localized: "完成。回到 Tidy Mac 会自动重新检查。"),
                removedPushed: String(localized: "已移除（还没进主分支，改动留在远程分支上）"),
                unpushed: String(localized: "跳过：有还没推送到远程的提交"),
                unverified: String(localized: "跳过：没能确认提交已经在 origin 远程上（连不上远程，或没有 origin）"),
                fetching: String(localized: "正在从远程更新分支信息…"),
                offline: String(localized: "连不上远程，用本地已有的记录核对"),
                inUse: String(localized: "跳过：可能正在使用（有程序在里面运行，或无法确认）"),
                recent: String(localized: "跳过：一天内有文件改过，可能正在使用"),
                hollowDone: String(localized: "已清掉失效的登记和空文件夹"),
                hollowSkipped: String(localized: "跳过：git 没有把这个登记列为已失效"),
                hollowHasFiles: String(localized: "跳过：文件夹里还有文件，不是空壳"),
                hollowUnreachable: String(localized: "跳过：它的提交不在任何分支、远程或标签上，清掉登记会让这些提交找不回来"),
                ignored: String(localized: "跳过：有被 git 忽略、只在这里有的文件（例如 {path}）"),
                special: String(localized: "跳过：里面有子模块、别的 git 仓库，或没做完的合并／变基"),
                recordBusy: String(localized: "跳过：登记里还有暂存的内容，或没做完的合并／变基"),
                locked: String(localized: "跳过：工作树已被锁住"),
                foreignRepo: String(localized: "跳过：这个工作树不属于这个仓库"),
                branchLeft: String(localized: "分支 {branch} 保留没删（改动可能没全进主分支，或者别处还在用它）"),
                partial: String(localized: "只移除了一部分：git 的登记已经没了，剩下的文件夹请自己查看后删除；分支没有删"),
                unmounted: String(localized: "跳过：它所在的磁盘没有连接"),
                branchKept: String(localized: "工作树已移除；这是主分支，分支保留没删"),
                restoreHint: String(localized: "  分支 {branch} 删除前停在 {sha}；要找回：git branch {branch} {sha}"),
                logNote: String(localized: "移除记录（时间、仓库、分支、提交）已追加到 {path}")
            )
        }
    }

    /// 不算「改动」的未跟踪文件夹：工具会自己重新安装、重新生成的依赖和构建产物。
    /// 这些名字只有工具会用，在任何一层都算。
    // l10n:data-begin
    static let regenerableNames = [".venv", "node_modules", "__pycache__", ".next",
                                   ".pytest_cache", ".mypy_cache", ".ruff_cache", ".turbo", ".parcel-cache", ".gradle"]
    /// build、dist、venv 这类名字常被人拿来放真正的源码（internal/build/x.go、docs/dist/a.md），
    /// 没被忽略时只有在工作树最外层才算；更深的一律当作改动，宁可多跳过。
    static let regenerableTopLevelNames = ["venv", "dist", "build"]
    /// 被 .gitignore 忽略时，这些文件夹在任何一层都算可重新生成（项目自己说了不用管）。
    static let ignoredFolderNames = ["target", ".build", "DerivedData", "Pods", ".swiftpm", "coverage", ".nyc_output",
                                     ".nuxt", ".svelte-kit", "out", ".expo", ".tox", ".dart_tool", ".cache", "xcuserdata",
                                     // Playwright 的测试输出：跑一次测试就重新生成，不该挡住整个工作树。
                                     "test-results", "playwright-report"]
    /// 被忽略的、可重新生成的单个文件（正则，匹配最后一层的名字）。
    static let ignoredFilePatterns = [#"\.DS_Store"#, #".*\.py[co]"#, #".*\.tsbuildinfo"#, #"next-env\.d\.ts"#, #"\.eslintcache"#, #".*\.egg-info/"#, #"\.husky/_/"#]
    // l10n:data-end

    private static func alternatives(_ names: [String]) -> String {
        names.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
    }

    /// 匹配 git 列出的「整个未跟踪的文件夹」（路径以 / 结尾）：文件夹里已有被 git 跟踪的文件时，
    /// 新文件会单独列出（build/notes.txt），那是真改动，不匹配。
    static var regenerablePattern: String {
        "^((.*/)?(\(alternatives(regenerableNames)))|(\(alternatives(regenerableTopLevelNames))))/$"
    }

    /// 匹配被忽略的可重新生成的文件夹、文件。
    static var ignoredPattern: String {
        let folders = alternatives(regenerableNames + regenerableTopLevelNames + ignoredFolderNames)
        return "^(.*/)?((\(folders))/|(\(ignoredFilePatterns.joined(separator: "|"))))$"
    }

    /// 工作树里最新的文件改动要比这个更早，才会被移除（秒）。和界面里「一天内改动过的不能选」一致。
    static let recentWindow: TimeInterval = 86_400

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// - Parameter recentWindow: 最新的文件改动距今不到这么久就跳过；0 表示不看新旧（只给测试用，是否有程序在用照样核对）。
    static func make(_ worktrees: [Worktree], includePushed: Bool = false, messages: Messages = .localized,
                     recentWindow: TimeInterval = WorktreeCleanupScript.recentWindow) -> String {
        var lines = [
            "#!/bin/bash",
            "set -u",
            // 从别的 git 命令里带来的环境变量会让 git -C 读到别的仓库。
            "unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_NAMESPACE",
            "export GIT_TERMINAL_PROMPT=0",
            "INCLUDE_PUSHED=\(includePushed ? 1 : 0)",
            // 提示文字放进变量，翻译里的引号、$ 不会被 shell 解释。
            "M_REMOVED=\(quote(messages.removed))",
            "M_DIRTY=\(quote(messages.dirty))",
            "M_UNMERGED=\(quote(messages.unmerged))",
            "M_FAILED=\(quote(messages.failed))",
            "M_PRUNED=\(quote(messages.pruned))",
            "M_REMOVED_PUSHED=\(quote(messages.removedPushed))",
            "M_UNPUSHED=\(quote(messages.unpushed))",
            "M_UNVERIFIED=\(quote(messages.unverified))",
            "M_OFFLINE=\(quote(messages.offline))",
            "M_INUSE=\(quote(messages.inUse))",
            "M_RECENT=\(quote(messages.recent))",
            "RECENT_SECONDS=\(Int(max(0, recentWindow)))",
            "M_HOLLOW_DONE=\(quote(messages.hollowDone))",
            "M_HOLLOW_SKIPPED=\(quote(messages.hollowSkipped))",
            "M_HOLLOW_HASFILES=\(quote(messages.hollowHasFiles))",
            "M_HOLLOW_UNREACHABLE=\(quote(messages.hollowUnreachable))",
            "M_IGNORED=\(quote(messages.ignored))",
            "M_SPECIAL=\(quote(messages.special))",
            "M_RECORD_BUSY=\(quote(messages.recordBusy))",
            "M_LOCKED=\(quote(messages.locked))",
            "M_FOREIGN=\(quote(messages.foreignRepo))",
            "M_BRANCH_LEFT=\(quote(messages.branchLeft))",
            "M_PARTIAL=\(quote(messages.partial))",
            "M_UNMOUNTED=\(quote(messages.unmounted))",
            "M_BRANCH_KEPT=\(quote(messages.branchKept))",
            // 主干分支（origin/HEAD 指向的、main、master、develop、dev、trunk、release/*）：移除工作树后也不删分支。
            #"tidy_is_trunk() {"#,
            #"  local b="$2" h; case "$b" in main|master|develop|dev|trunk|release/*) return 0;; esac"#,
            #"  h=$(git -C "$1" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) && [ "${h#origin/}" = "$b" ] && return 0"#,
            #"  return 1"#,
            #"}"#,
            "M_RESTORE=\(quote(messages.restoreHint))",
            "M_LOGNOTE=\(quote(messages.logNote))",
            // 移除记录：只由这个在终端里运行的脚本写（应用本身在沙盒里，不读不写）。追加一行，写不进去不影响清理。
            "TIDY_LOG=\"${HOME:+$HOME/.tidy-mac-worktree-removals.log}\"",
            "TIDY_LOGGED=0",
            // 记一行：时间、仓库、工作树、分支、分支停在的完整提交、核对方式（yes 已合并 / squash / pushed）。
            "tidy_log() {",
            "  [ -n \"$TIDY_LOG\" ] || return 1",
            "  local f1=\"${2//$'\\n'/ }\" f2=\"${3//$'\\n'/ }\" f3=\"${4//$'\\n'/ }\"",
            "  printf '%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n' \"$(date '+%Y-%m-%dT%H:%M:%S%z')\" \"$f1\" \"$f2\" \"$f3\" \"$1\" \"$5\" 2>/dev/null >>\"$TIDY_LOG\"",
            "}",
            // 只有这次从 origin 成功更新过的仓库，才信它的远程分支记录（「已推送」的核对靠这个）。
            // 没有 origin、连不上，都不记：本地缓存的 origin/xxx 可能早就在远程被删、被强推走了。
            "FETCHED_OK=''",
            // 写明要更新哪些：不受用户设置影响——不删本地标签（fetch.pruneTags），也不会漏掉已在远程删掉的分支（只跟踪 main 的仓库）。
            "tidy_fetch() {",
            "  git -C \"$1\" remote get-url origin >/dev/null 2>&1 || return 1",
            "  local c=\"${GIT_SSH_COMMAND:-}\" cmd=\"\" ok=0",
            "  [ -n \"$c\" ] || c=$(git -C \"$1\" config --get core.sshCommand 2>/dev/null) || c=\"\"",
            "  if [ -z \"$c\" ] && [ -z \"${GIT_SSH:-}\" ]; then c=ssh; fi",
            // 只给 OpenSSH（第一个词的命令名是 ssh）补上不问密码、超时选项，免得把别的包装脚本或 plink 弄坏。
            #"  cmd=$(printf '%s\n' "$c" | awk '{print $1}')"#,
            #"  if [ -n "$cmd" ] && [ "$(basename -- "$cmd")" = "ssh" ]; then"#,
            #"    if GIT_SSH_COMMAND="$c -o BatchMode=yes -o ConnectTimeout=10" git -C "$1" fetch --quiet --prune --no-prune-tags origin '+refs/heads/*:refs/remotes/origin/*' >/dev/null 2>&1; then ok=1; fi"#,
            #"  else"#,
            #"    if git -C "$1" fetch --quiet --prune --no-prune-tags origin '+refs/heads/*:refs/remotes/origin/*' >/dev/null 2>&1; then ok=1; fi"#,
            #"  fi"#,
            "  if [ \"$ok\" = 1 ]; then FETCHED_OK=\"$FETCHED_OK\"$'\\n'\"$1\"; return 0; fi",
            "  echo \"– $(basename \"$1\"): $M_OFFLINE\"; return 1",
            "}",
            "REGENERABLE=\(quote(regenerablePattern))",
            "IGNORED_OK=\(quote(ignoredPattern))",
            // 名字里有换行的一律不算匹配（grep 逐行看，会只看到其中一行）。
            #"tidy_match() { case "$1" in *$'\n'*) return 1;; esac; printf '%s\n' "$1" | grep -qE -- "$2"; }"#,
            // 被忽略的 $3（相对路径）能不能随工作树删：符号链接、或里面每个文件都和主仓库同一位置的一样
            // （-ef：主仓库那边其实就是这里的同一个文件时不算，删了两边都没了）。
            // 不能时把那个文件的相对路径放进 T_PATH，返回 1。读不了的当作不能。
            #"tidy_ignored_ok() {"#,
            #"  local repo="$1" wt="$2" rel="$3" list f"#,
            #"  T_PATH="$rel""#,
            #"  [ -L "$wt/${rel%/}" ] && return 0"#,
            #"  if [ ! -d "$wt/$rel" ]; then [ -f "$wt/$rel" ] && [ ! -L "$repo/$rel" ] && [ ! "$wt/$rel" -ef "$repo/$rel" ] && cmp -s -- "$wt/$rel" "$repo/$rel"; return; fi"#,
            #"  list=$(mktemp) || return 1"#,
            #"  if ! (cd "$wt" && find "./$rel" ! -type d ! -type l ! -name .DS_Store -print0) >"$list" 2>/dev/null; then rm -f "$list"; return 1; fi"#,
            #"  while IFS= read -r -d '' f; do"#,
            #"    if [ ! -f "$wt/$f" ] || [ -L "$repo/$f" ] || [ "$wt/$f" -ef "$repo/$f" ] || ! cmp -s -- "$wt/$f" "$repo/$f"; then T_PATH="${f#./}"; rm -f "$list"; return 1; fi"#,
            #"  done <"$list""#,
            #"  rm -f "$list"; return 0"#,
            #"}"#,
            // 文件夹在、里面有东西（读不了也算有）。
            #"tidy_filled() { [ -d "$1" ] || return 1; local n; n=$(ls -A "$1" 2>/dev/null) || return 0; [ -n "$n" ]; }"#,
            // 名字像构建产物的文件夹里往下几层有没有别的 git 仓库；Python 虚拟环境只查 src/ 下面一层（pip 可编辑安装的位置）。node_modules、.build 这类只由工具写的不查；CMake 的 _deps、Xcode 的 SourcePackages 是下载的。
            #"tidy_nested_repo() {"#,
            #"  [ -L "$1" ] && return 1; [ -e "$1/.git" ] && return 0"#,
            #"  case "${1##*/}" in .venv|venv) [ -d "$1/src" ] && [ ! -L "$1/src" ] || return 1; local s; s=$(find "$1/src" -maxdepth 2 -name .git -print 2>/dev/null) || return 0; [ -n "$s" ]; return;; esac"#,
            #"  case "${1##*/}" in build|dist|out|target|.cache|coverage|test-results|playwright-report) ;; *) return 1;; esac"#,
            #"  local n; n=$(find "$1" -maxdepth 4 -name _deps -prune -o -name SourcePackages -prune -o -name node_modules -prune -o -name .git -print 2>/dev/null) || return 0; [ -n "$n" ]"#,
            #"}"#,
            // 登记目录里有没有没做完的合并、变基、拣选、二分查找。
            #"tidy_unfinished() {"#,
            #"  local f; for f in rebase-merge rebase-apply sequencer MERGE_HEAD MERGE_AUTOSTASH CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do [ -e "$1/$f" ] && return 0; done; return 1"#,
            #"}"#,
            // git status 看不出来、但删了就没了的东西。返回 0 表示没有；T_STATE 是 dirty 或 special 或 failed。
            #"tidy_hidden_ok() {"#,
            #"  local repo="$1" wt="$2" list gitdir entry p"#,
            #"  T_STATE=failed"#,
            #"  gitdir=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || return 1"#,
            #"  if [ -e "$gitdir/locked" ]; then T_STATE=locked; return 1; fi"#,
            #"  if tidy_unfinished "$gitdir" || tidy_filled "$gitdir/modules"; then T_STATE=special; return 1; fi"#,
            #"  list=$(mktemp) || return 1"#,
            // 标了 skip-worktree（S）、assume-unchanged（小写）的文件：改了 git 也不说。在磁盘上就当作改过。
            #"  if ! git -C "$wt" ls-files -v -z >"$list" 2>/dev/null; then rm -f "$list"; return 1; fi"#,
            #"  while IFS= read -r -d '' entry; do"#,
            #"    case "$entry" in [Sabcdefghijklmnopqrstuvwxyz]' '*) if [ -e "$wt/${entry:2}" ] || [ -L "$wt/${entry:2}" ]; then T_STATE=dirty; rm -f "$list"; return 1; fi;; esac"#,
            #"  done <"$list""#,
            // 取出来过的子模块：它的分支、没推送的提交在这个工作树的登记目录里，会一起被删；
            // 没取出来的，git 也不会说里面多了什么。文件夹里只要有东西就不动。
            #"  if ! git -C "$wt" ls-files -s -z >"$list" 2>/dev/null; then rm -f "$list"; return 1; fi"#,
            #"  while IFS= read -r -d '' entry; do"#,
            #"    case "$entry" in 160000*) p="${entry#*$'\t'}"; if tidy_filled "$wt/$p"; then T_STATE=special; rm -f "$list"; return 1; fi;; esac"#,
            #"  done <"$list""#,
            #"  rm -f "$list""#,
            // 里面还有这个仓库的别的工作树。
            #"  while IFS= read -r p; do"#,
            #"    case "$p" in "$wt"/*) if [ -e "$p" ]; then T_STATE=special; return 1; fi;; esac"#,
            #"  done < <(git -C "$repo" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')"#,
            #"  return 0"#,
            #"}"#,
            // 逐条看 git 列出的东西（-z：路径原样，不加引号）。结果放进 T_STATE：
            // clean 可以移除 / dirty 真改动 / ignored 只在这里有的忽略文件 / special 子模块、别的仓库、没做完的合并 / failed。
            // 可以随工作树删的依赖、构建产物写进文件 $3（以 NUL 分隔的相对路径），移除前先删它们。
            // 明确写 --untracked-files、--ignore-submodules：用户的 git 设置可能让 status 少列东西。
            #"tidy_state() {"#,
            #"  local repo="$1" wt="$2" junk="$3" list entry rel found="""#,
            #"  T_PATH=""; : >"$junk" || { T_STATE=failed; return; }"#,
            #"  tidy_hidden_ok "$repo" "$wt" || return"#,
            #"  T_STATE=failed; list=$(mktemp) || return"#,
            #"  if ! git -C "$wt" status --porcelain=v1 -z --untracked-files=normal --ignored=traditional --ignore-submodules=none >"$list" 2>/dev/null; then rm -f "$list"; return; fi"#,
            #"  T_STATE=clean"#,
            #"  while IFS= read -r -d '' entry; do"#,
            #"    rel="${entry:3}""#,
            #"    case "$entry" in"#,
            #"      '!! '*)"#,
            #"        if [ ! -L "$wt/${rel%/}" ] && tidy_match "$rel" "$IGNORED_OK"; then"#,
            #"          if tidy_nested_repo "$wt/${rel%/}"; then T_STATE=special; break; fi"#,
            #"          printf '%s\0' "$rel" >>"$junk""#,
            #"        else [ -n "$found" ] || tidy_ignored_ok "$repo" "$wt" "$rel" || found="$T_PATH"; fi;;"#,
            #"      '?? '*)"#,
            #"        if tidy_match "$rel" "$REGENERABLE" || tidy_match "$rel" '(^|/)\.DS_Store$' || { [ -L "$wt/$rel" ] && tidy_match "$rel/" "$REGENERABLE"; }; then"#,
            #"          if tidy_nested_repo "$wt/${rel%/}"; then T_STATE=special; break; fi"#,
            #"          printf '%s\0' "$rel" >>"$junk""#,
            #"        else T_STATE=dirty; break; fi;;"#,
            #"      *) T_STATE=dirty; break;;"#,
            #"    esac"#,
            #"  done <"$list""#,
            #"  rm -f "$list""#,
            #"  if [ "$T_STATE" = clean ] && [ -n "$found" ]; then T_STATE=ignored; T_PATH="$found"; fi"#,
            #"}"#,
            // 不能移除时说明原因，返回 1。
            #"tidy_state_report() {"#,
            #"  case "$T_STATE" in"#,
            #"    clean) return 0;;"#,
            #"    dirty) echo "– $1: $M_DIRTY";;"#,
            #"    ignored) echo "– $1: ${M_IGNORED//'{path}'/$T_PATH}";;"#,
            #"    locked) echo "– $1: $M_LOCKED";;"#,
            #"    special) echo "– $1: $M_SPECIAL";;"#,
            #"    *) echo "– $1: $M_FAILED";;"#,
            #"  esac"#,
            #"  return 1"#,
            #"}"#,
            // squash 合并后主分支又改了同几行：主分支上有没有一个提交，补丁和这个分支的全部改动一模一样。
            // --verbatim：空白也要一样。有二进制文件的认不准，不用这个办法。
            #"tidy_squashed() {"#,
            #"  local repo="$1" base="$2" head="$3" mb want"#,
            #"  mb=$(git -C "$repo" merge-base "$base" "$head" 2>/dev/null) || return 1"#,
            #"  git -C "$repo" diff-tree -r --numstat --no-renames --ignore-submodules=none "$mb" "$head" 2>/dev/null | grep -q '^-' && return 1"#,
            #"  want=$(git -C "$repo" diff-tree -r -p --no-renames --no-ext-diff --no-textconv --ignore-submodules=none --src-prefix=a/ --dst-prefix=b/ "$mb" "$head" 2>/dev/null | git patch-id --verbatim | cut -d' ' -f1)"#,
            #"  [ -n "$want" ] || return 1"#,
            #"  git -C "$repo" log --no-merges -n 800 -p --no-renames --no-ext-diff --no-textconv --ignore-submodules=none --src-prefix=a/ --dst-prefix=b/ --no-color --format='commit %H' "$mb..$base" 2>/dev/null | git patch-id --verbatim | cut -d' ' -f1 | grep -qxF -- "$want""#,
            #"}"#,
            // 有进程的当前目录在工作树里（终端、AI 助手、编辑器的终端）：返回 0。没有 lsof 或没读到任何输出，
            // 说明查不出来，也返回 0（当作在用）。路径走环境变量，不被 awk 当转义或正则解释；同时比对原路径和真实路径。
            #"tidy_in_use() {"#,
            // lsof 会把反斜杠写成两个、把认不出的字写成 \x…：逐行用 printf %b 还原再比，不分大小写。
            // /bin/pwd（不是 bash 自带的）给出磁盘上真正的写法：带重音的字母可能是拆开存的。
            #"  local lsof out phys line; case "$1" in *[[:cntrl:]]*) return 0;; esac"#,
            #"  lsof=$(command -v lsof || echo /usr/sbin/lsof); [ -x "$lsof" ] || return 0"#,
            #"  phys=$(cd "$1" 2>/dev/null && /bin/pwd -P) || return 0"#,
            #"  out=$(LC_ALL=en_US.UTF-8 "$lsof" -a -d cwd -Fn 2>/dev/null); [ -n "$out" ] || return 0"#,
            #"  printf '%s\n' "$out" | while IFS= read -r line; do printf '%b\n' "$line"; done | WT="$1" PHYS="$phys" LC_ALL=en_US.UTF-8 awk 'BEGIN { w = tolower(ENVIRON["WT"]); p = tolower(ENVIRON["PHYS"]); r = 1 } /^n/ { d = tolower(substr($0, 2)); if (d == w || d == p || index(d, w "/") == 1 || index(d, p "/") == 1) r = 0 } END { exit r }'"#,
            // awk 只有正常看完、确实没找到才返回 1；遇到认不出的字节会中途退出（2），当作在用。
            #"  case $? in 1) return 1;; *) return 0;; esac"#,
            #"}"#,
            // 最新的文件改动时间（秒）：已跟踪的和没被忽略的未跟踪文件，加上工作树文件夹本身（新建的工作树靠它）。查不出来返回 1。
            #"tidy_newest() {"#,
            #"  local list newest; list=$(mktemp) || return 1"#,
            #"  if ! git -C "$1" ls-files -z --cached --others --exclude-standard >"$list" 2>/dev/null; then rm -f "$list"; return 1; fi"#,
            #"  newest=$({ stat -f %m "$1"; (cd "$1" && xargs -0 stat -f %m -- <"$list" 2>/dev/null); } 2>/dev/null | sort -n | tail -n1)"#,
            #"  rm -f "$list""#,
            #"  [ -n "$newest" ] || return 1"#,
            #"  printf '%s\n' "$newest""#,
            #"}"#,
            "tidy_clean() {",
            #"  local junk; junk=$(mktemp) || { echo "– $2: $M_FAILED"; return; }"#,
            #"  tidy_clean_checked "$1" "$2" "$3" "$junk"; rm -f "$junk""#,
            "}",
            "tidy_clean_checked() {",
            "  local repo=\"$1\" wt=\"$2\" branch=\"$3\" junk=\"$4\"",
            // 沙盒里的应用读不到授权文件夹以外的路径（/private/tmp 等），认不出那里的空壳；脚本自己再认一次：
            // 文件夹在、没有 .git（连链接也没有）就走空壳的核对，不运行 status（空文件夹里 git -C 会往上读到别的仓库）。
            "  if [ -d \"$wt\" ] && [ ! -e \"$wt/.git\" ] && [ ! -L \"$wt/.git\" ]; then tidy_hollow \"$repo\" \"$wt\"; return; fi",
            // 登记的路径本身是链接：git 会清空链接指向的真文件夹，不动。
            #"  if [ -L "$wt" ]; then echo "– $wt: $M_FAILED"; return; fi"#,
            // 复制过的仓库里 .git/worktrees/*/gitdir 还指着原仓库的工作树：两边必须是同一个公共 git 目录才动，免得误删原工作树的依赖。
            #"  local common_wt common_repo"#,
            #"  common_wt=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common_wt="""#,
            #"  common_repo=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common_repo="""#,
            #"  if [ -z "$common_wt" ] || [ -z "$common_repo" ] || [ ! "$common_wt" -ef "$common_repo" ]; then echo "– $wt: $M_FOREIGN"; return; fi"#,
            #"  local T_STATE T_PATH rel"#,
            #"  tidy_state "$repo" "$wt" "$junk""#,
            #"  tidy_state_report "$wt" || return"#,
            "  local head; head=$(git -C \"$wt\" rev-parse HEAD 2>/dev/null) || { echo \"– $wt: $M_FAILED\"; return; }",
            "  local merged=no base tree mb tried=\"\"",
            "  for base in $(git -C \"$repo\" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) origin/main origin/master main master; do",
            "    git -C \"$repo\" rev-parse --verify --quiet \"$base\" >/dev/null || continue",
            "    if git -C \"$repo\" merge-base --is-ancestor \"$head\" \"$base\"; then merged=yes; break; fi",
            // 同一个提交有几个名字（origin/HEAD、origin/main、main）时只查一次。
            #"    tree=$(git -C "$repo" rev-parse "$base^{commit}" 2>/dev/null); case " $tried " in *" $tree "*) continue;; esac; tried="$tried $tree""#,
            // squash 合并：把它合进主分支，主分支的内容一点不变。
            #"    if tree=$(git -C "$repo" merge-tree --write-tree "$base" "$head" 2>/dev/null) && [ "$(printf '%s\n' "$tree" | head -n1)" = "$(git -C "$repo" rev-parse "$base^{tree}")" ]; then"#,
            // 净改动为空（如提交后又 revert、空提交、或 squash 后又把主分支合回来）：不删分支；停在该分支上时只移除工作树，游离 HEAD 则跳过，并继续看后续基准分支。
            #"      mb=$(git -C "$repo" merge-base "$base" "$head" 2>/dev/null) || mb="""#,
            #"      if [ -n "$mb" ] && git -C "$repo" diff-tree --quiet --ignore-submodules=none "$mb" "$head" 2>/dev/null; then"#,
            #"        [ -n "$branch" ] && [ "$(git -C "$wt" symbolic-ref --quiet HEAD 2>/dev/null)" = "refs/heads/$branch" ] && merged=patch"#,
            #"        continue"#,
            #"      fi"#,
            #"      merged=squash; break"#,
            #"    fi"#,
            // 指纹认出来的分支会留着，所以只用于现在确实停在那个分支上的（扫描之后可能变成了游离 HEAD，提交只剩这里有）。
            #"    [ -n "$branch" ] && [ "$(git -C "$wt" symbolic-ref --quiet HEAD 2>/dev/null)" = "refs/heads/$branch" ] && tidy_squashed "$repo" "$base" "$head" && { merged=patch; break; }"#,
            "  done",
            "  if [ \"$merged\" = no ]; then",
            "    if [ \"$INCLUDE_PUSHED\" != 1 ]; then echo \"– $wt: $M_UNMERGED\"; return; fi",
            // 提交都在 origin 的某个分支上：删本地的不会丢东西。必须是这次刚从 origin 更新成功的记录；
            // 别的远程（fork 等）不会被更新、清理，不算数。
            "    if ! printf '%s\\n' \"$FETCHED_OK\" | grep -qxF -- \"$repo\"; then echo \"– $wt: $M_UNVERIFIED\"; return; fi",
            "    if [ -z \"$(git -C \"$repo\" for-each-ref --contains \"$head\" --format='%(refname)' refs/remotes/origin 2>/dev/null | grep -vx 'refs/remotes/origin/HEAD')\" ]; then echo \"– $wt: $M_UNPUSHED\"; return; fi",
            "    merged=pushed",
            "  fi",
            // 移除前最后一道关：有程序在里面、或一天内还有文件改动，都不删；查不出来也不删。
            "  if tidy_in_use \"$wt\"; then echo \"– $wt: $M_INUSE\"; return; fi",
            "  if [ \"$RECENT_SECONDS\" -gt 0 ]; then",
            "    local newest; newest=$(tidy_newest \"$wt\") || { echo \"– $wt: $M_INUSE\"; return; }",
            "    case \"$newest\" in ''|*[!0-9]*) echo \"– $wt: $M_INUSE\"; return;; esac",
            "    if [ $(( $(date +%s) - newest )) -lt \"$RECENT_SECONDS\" ]; then echo \"– $wt: $M_RECENT\"; return; fi",
            "  fi",
            // 从第一次核对到现在，里面可能又多了东西（被忽略的文件 git 自己不会拦）：再从头核对一遍。
            #"  tidy_state "$repo" "$wt" "$junk"; tidy_state_report "$wt" || return"#,
            #"  if [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" != "$head" ]; then echo "– $wt: $M_RECENT"; return; fi"#,
            // 检查之后换过分支：只移除工作树，不删任何分支。
            #"  [ "$(git -C "$wt" symbolic-ref --quiet HEAD 2>/dev/null)" = "refs/heads/$branch" ] || branch="""#,
            #"  if [ "$merged" = patch ] && [ -z "$branch" ]; then echo "– $wt: $M_RECENT"; return; fi"#,
            // 移除前记下分支现在停在哪个提交：移除后这是找回的唯一线索。
            "  local tip; tip=$(git -C \"$repo\" rev-parse --verify --quiet \"refs/heads/$branch^{commit}\" 2>/dev/null) || tip=\"\"",
            "  if [ -z \"$branch\" ] || [ -z \"$tip\" ]; then tip=\"$head\"; fi",
            // 先删核对过的依赖、构建产物，再让 git 不带 --force 移除：这期间冒出来的改动 git 会拦下。
            // 每次删之前确认它的上一层真的还在工作树里（没被换成指向别处的链接）。
            #"  local real parent; real=$(cd "$wt" 2>/dev/null && /bin/pwd -P) || { echo "– $wt: $M_FAILED"; return; }"#,
            #"  while IFS= read -r -d '' rel; do"#,
            #"    parent=$(cd "$(dirname -- "$wt/${rel%/}")" 2>/dev/null && /bin/pwd -P) || continue"#,
            #"    case "$parent/" in "$real"/*) ;; *) echo "– $wt: $M_FAILED"; return;; esac"#,
            #"    rm -rf -- "$wt/${rel%/}" 2>/dev/null || { echo "– $wt: $M_FAILED"; return; }"#,
            #"  done <"$junk""#,
            // 删依赖可能要好一会儿：这期间又写进来的（尤其是被忽略的文件，git 不会拦）要保住。
            #"  tidy_state "$repo" "$wt" "$junk"; tidy_state_report "$wt" || return"#,
            #"  if [ -s "$junk" ] || [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" != "$head" ]; then echo "– $wt: $M_RECENT"; return; fi"#,
            #"  if git -C "$repo" worktree remove "$wt"; then"#,
            "    if [ \"$merged\" = pushed ]; then echo \"✓ $wt: $M_REMOVED_PUSHED\"; else echo \"✓ $wt: $M_REMOVED\"; fi",
            "    local gone=0",
            "    if [ -n \"$branch\" ] && tidy_is_trunk \"$repo\" \"$branch\"; then echo \"  $branch: $M_BRANCH_KEPT\"",
            "    elif [ -n \"$branch\" ]; then",
            // 只有分支还停在核对过的提交上才删（update-ref 带着旧值，由 git 一次完成比较和删除）；别的工作树正用着的不删。
            #"      if [ "$merged" != patch ] && [ "$tip" = "$head" ] && ! git -C "$repo" worktree list --porcelain 2>/dev/null | grep -qxF -- "branch refs/heads/$branch" && git -C "$repo" update-ref -d "refs/heads/$branch" "$head" 2>/dev/null; then gone=1; git -C "$repo" config --local --remove-section "branch.$branch" 2>/dev/null"#,
            #"      else echo "  ${M_BRANCH_LEFT//'{branch}'/$branch}"; fi"#,
            "    fi",
            "    if [ -n \"$M_RESTORE\" ] && [ \"$gone\" = 1 ]; then",
            "      local hint=\"${M_RESTORE//'{branch}'/$branch}\"; hint=\"${hint//'{sha}'/$tip}\"; echo \"$hint\"",
            "    fi",
            "    if tidy_log \"$tip\" \"$repo\" \"$wt\" \"$branch\" \"$merged\"; then TIDY_LOGGED=$((TIDY_LOGGED + 1)); fi",
            // git 可能删到一半才失败：登记已经没了，应用以后也列不出它，要说清楚并记下来。
            #"  elif ! tidy_listed "$repo" "$wt" && [ -d "$wt" ]; then echo "– $wt: $M_PARTIAL"; if tidy_log "$tip" "$repo" "$wt" "$branch" partial; then TIDY_LOGGED=$((TIDY_LOGGED + 1)); fi"#,
            "  else echo \"– $wt: $M_FAILED\"; fi",
            "}",
            // 相对路径 gitdir（worktree.useRelativePaths=true）先按基准目录拼成绝对路径，只做字符串计算，不用 cd（工作树目录可能已不在）。
            #"tidy_resolve_rel() {"#,
            #"  local b="${1%/}" g="$2""#,
            #"  while :; do"#,
            #"    case "$g" in"#,
            #"      ../*) g="${g#../}"; b="${b%/*}";;"#,
            #"      ./*) g="${g#./}";;"#,
            #"      *) break;;"#,
            #"    esac"#,
            #"  done"#,
            #"  printf '%s\n' "$b/$g""#,
            #"}"#,
            // 查登记目录里与 $wt 对应的条目：相对 gitdir 按 $common（解析链接）和 $repo/.git（不解析链接，与扫描器一致）各拼一次，
            // 任意一个等于 $wt/.git 就算对上；找到时把登记目录放进 T_DIR，把 git 登记列表里的路径放进 T_WT。
            // 绝对路径 gitdir 保持原样比对；对不上返回 1（拿不准就不删）。
            #"tidy_find_record() {"#,
            #"  local repo="$1" wt="$2" common dir name g g_abs g_raw"#,
            #"  T_DIR=""; T_WT="""#,
            #"  common=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1"#,
            #"  for dir in "$common"/worktrees/*/; do"#,
            #"    [ -d "$dir" ] || continue"#,
            #"    g=$(cat "${dir}gitdir" 2>/dev/null)"#,
            #"    case "$g" in"#,
            #"      '') continue;;"#,
            #"      /*) [ "$g" = "$wt/.git" ] || continue; g_abs="$g";;"#,
            #"      *)"#,
            #"        name=${dir%/}; name=${name##*/}"#,
            #"        g_abs=$(tidy_resolve_rel "${dir%/}" "$g")"#,
            #"        if [ "$g_abs" != "$wt/.git" ]; then"#,
            #"          [ "${repo%/}/.git" -ef "$common" ] || continue"#,
            #"          g_raw=$(tidy_resolve_rel "${repo%/}/.git/worktrees/$name" "$g")"#,
            #"          [ "$g_raw" = "$wt/.git" ] || continue"#,
            #"        fi"#,
            #"        ;;"#,
            #"    esac"#,
            #"    case "$g_abs" in */.git) T_DIR="${dir%/}"; T_WT="${g_abs%/.git}"; return 0;; esac"#,
            #"    return 1"#,
            #"  done"#,
            #"  return 1"#,
            #"}"#,
            // 登记已经失效的（空壳、文件夹不在了）：不运行 status / rev-parse，只看 git 自己的登记列表。
            #"tidy_wt_key() { local T_DIR="" T_WT=""; if tidy_find_record "$1" "$2"; then printf '%s\n' "$T_WT"; else printf '%s\n' "$2"; fi; }"#,
            #"tidy_listed() { local k; k=$(tidy_wt_key "$1" "$2"); git -C "$1" worktree list --porcelain 2>/dev/null | WT="$k" awk 'BEGIN{RS="";FS="\n"} ($1==("worktree " ENVIRON["WT"])){f=1} END{exit f?0:1}'; }"#,
            #"tidy_prunable() { local k; k=$(tidy_wt_key "$1" "$2"); git -C "$1" worktree list --porcelain 2>/dev/null | WT="$k" awk 'BEGIN{RS="";FS="\n"} ($1==("worktree " ENVIRON["WT"])){for(i=2;i<=NF;i++) if($i ~ /^prunable/) f=1} END{exit f?0:1}'; }"#,
            // 登记目录里记的 HEAD（空壳没有 .git，只能这样读）。
            #"tidy_wt_head() { local k; k=$(tidy_wt_key "$1" "$2"); git -C "$1" worktree list --porcelain 2>/dev/null | WT="$k" awk 'BEGIN{RS="";FS="\n"} ($1==("worktree " ENVIRON["WT"])){for(i=2;i<=NF;i++) if($i ~ /^HEAD /){print substr($i,6); exit}}'; }"#,
            // HEAD 要停在某个分支、远程分支或标签上（游离 HEAD 的提交可能只在登记目录里）。全 0 是还没有提交。
            #"tidy_reachable() {"#,
            #"  local repo="$1" wt="$2" head refs"#,
            #"  head=$(tidy_wt_head "$repo" "$wt"); [ -n "$head" ] || { echo "– $wt: $M_FAILED"; return 1; }"#,
            #"  [ -n "${head//0/}" ] || return 0"#,
            #"  refs=$(git -C "$repo" for-each-ref --count=1 --contains "$head" --format='%(refname)' refs/heads refs/remotes refs/tags 2>/dev/null) || { echo "– $wt: $M_FAILED"; return 1; }"#,
            #"  [ -n "$refs" ] || { echo "– $wt: $M_HOLLOW_UNREACHABLE"; return 1; }"#,
            #"}"#,
            // 登记目录里还有不能丢的东西：暂存的内容（和 HEAD 不一样）、没做完的合并／变基。找不到登记目录也算有。
            #"tidy_record_ok() {"#,
            #"  local repo="$1" wt="$2" head T_DIR="" T_WT="""#,
            #"  tidy_find_record "$repo" "$wt" || return 1"#,
            #"  head=$(tidy_wt_head "$repo" "$wt")"#,
            // 子模块的提交也在登记目录里（modules），清掉就没了。
            #"  { tidy_unfinished "$T_DIR" || tidy_filled "$T_DIR/modules"; } && return 1"#,
            #"  [ -e "$T_DIR/index" ] || return 0"#,
            #"  [ -n "${head//0/}" ] || return 1"#,
            #"  GIT_INDEX_FILE="$T_DIR/index" git -C "$repo" diff-index --cached --quiet "$head" -- 2>/dev/null"#,
            #"}"#,
            // 只清这一个登记。文件夹必须真的不在：在的话 git 会去删它。
            #"tidy_drop_record() {"#,
            #"  local repo="$1" wt="$2" key="$2" T_DIR="" T_WT="""#,
            #"  if [ -e "$wt" ] || [ -L "$wt" ]; then return 1; fi"#,
            #"  if tidy_find_record "$repo" "$wt"; then key="$T_WT"; fi"#,
            #"  if [ -e "$key" ] || [ -L "$key" ]; then return 1; fi"#,
            #"  git -C "$repo" worktree remove "$key" >/dev/null 2>&1 && ! tidy_listed "$repo" "$wt" && ! tidy_listed "$repo" "$key""#,
            #"}"#,
            #"tidy_missing() {"#,
            #"  local repo="$1" wt="$2""#,
            #"  if [ -e "$wt" ] || [ -L "$wt" ] || ! tidy_prunable "$repo" "$wt"; then echo "– $wt: $M_HOLLOW_SKIPPED"; return; fi"#,
            #"  case "$wt" in /Volumes/*) local v="${wt#/Volumes/}"; if [ ! -d "/Volumes/${v%%/*}" ]; then echo "– $wt: $M_UNMOUNTED"; return; fi;; esac"#,
            #"  tidy_reachable "$repo" "$wt" || return"#,
            #"  tidy_record_ok "$repo" "$wt" || { echo "– $wt: $M_RECORD_BUSY"; return; }"#,
            #"  if tidy_drop_record "$repo" "$wt"; then echo "✓ $wt: $M_PRUNED"; else echo "– $wt: $M_FAILED"; fi"#,
            #"}"#,
            #"tidy_hollow() {"#,
            #"  local repo="$1" wt="$2" leftover"#,
            #"  if [ -L "$wt" ] || [ -e "$wt/.git" ] || [ -L "$wt/.git" ]; then echo "– $wt: $M_FAILED"; return; fi"#,
            #"  if ! tidy_prunable "$repo" "$wt"; then echo "– $wt: $M_HOLLOW_SKIPPED"; return; fi"#,
            // 有程序的当前目录还在这个空文件夹里：不动。
            #"  if tidy_in_use "$wt"; then echo "– $wt: $M_INUSE"; return; fi"#,
            // 有任何一个文件、链接或别的非目录：不是空壳，登记里还有 index、HEAD，不能清。
            #"  leftover=$(find "$wt" ! -type d -print -quit 2>/dev/null) || { echo "– $wt: $M_HOLLOW_HASFILES"; return; }"#,
            #"  if [ -n "$leftover" ]; then echo "– $wt: $M_HOLLOW_HASFILES"; return; fi"#,
            #"  tidy_reachable "$repo" "$wt" || return"#,
            #"  tidy_record_ok "$repo" "$wt" || { echo "– $wt: $M_RECORD_BUSY"; return; }"#,
            // 只删空目录；这期间冒出文件的话文件夹会留下，登记也就不动。
            #"  find "$wt" -depth -type d -empty -delete 2>/dev/null"#,
            #"  if [ -e "$wt" ]; then echo "– $wt: $M_HOLLOW_HASFILES"; return; fi"#,
            #"  if tidy_drop_record "$repo" "$wt"; then echo "✓ $wt: $M_HOLLOW_DONE"; else echo "– $wt: $M_FAILED"; fi"#,
            #"}"#,
        ]
        var fetchRepos: [String] = []
        for worktree in worktrees where !worktree.isLocked && !worktree.isMissing && !worktree.isHollow && !fetchRepos.contains(worktree.repository) {
            fetchRepos.append(worktree.repository)
        }
        if !fetchRepos.isEmpty { lines.append("echo \(quote(messages.fetching))") }
        for repo in fetchRepos { lines.append("tidy_fetch \(quote(repo))") }
        // 一个工作树嵌在另一个里面时，先处理里面的。
        for worktree in worktrees.sorted(by: { $0.path.utf8.count > $1.path.utf8.count }) where !worktree.isLocked {
            let target = quote(worktree.repository) + " " + quote(worktree.path)
            if worktree.isMissing {
                lines.append("tidy_missing \(target)")
            } else if worktree.isHollow {
                lines.append("tidy_hollow \(target)")
            } else {
                // 应用没认出空壳也可能是空壳（读不到的路径）：tidy_clean 会自己分流。
                lines.append("tidy_clean \(target) \(quote(worktree.branch ?? ""))")
            }
        }
        lines.append("echo")
        lines.append("if [ \"$TIDY_LOGGED\" -gt 0 ] && [ -n \"$M_LOGNOTE\" ]; then note=\"${M_LOGNOTE//'{path}'/$TIDY_LOG}\"; echo \"$note\"; fi")
        lines.append("echo \(quote(messages.done))")
        return lines.joined(separator: "\n") + "\n"
    }
}
