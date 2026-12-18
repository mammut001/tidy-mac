import Foundation

// 「Git 工作树」清理：AI 助手、并行开发留下的工作树（Conductor、Codex、Claude Code 的 worktrees 等）。
//
// 规矩（见 WorktreeTests）：
// 1. 只从仓库自己的登记（.git/worktrees/<名字>/gitdir）找工作树，不靠猜文件夹名。
// 2. Tidy Mac 不直接删工作树：删除交给 git，在「终端」里运行。脚本对每个工作树先核对
//    ——没有未提交的改动、当前提交已经进了主分支——都满足才 `git worktree remove`，
//    （没被 git 管的依赖、构建产物：.venv、node_modules、dist、build… 不算改动，会随工作树一起删；
//     除此之外任何改动、任何别的未跟踪文件都算，跳过）
//    「进了主分支」：普通合并（是主分支的祖先），或 squash 合并（把它合进主分支，主分支一点不变）。
//    普通合并的分支用 `git branch -d` 删；squash 合并的分支 git 认不出，确认分支就停在这个提交上才 `-D`。
//    你另外选了「已推送的也清理」时：没进主分支、但提交都在远程分支上的，也移除工作树并删本地分支
//    （远程分支不动）；有还没推送的提交的，跳过。不满足的跳过并说明原因。
//    开始前先 `git fetch --prune origin`，连不上就用本地已有的远程记录。
// 3. 锁住的工作树（git worktree lock）不能选；一天内还在改的不算建议项。
// 4. 工作树文件夹已经不在的登记，用 `git worktree prune` 清掉。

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

    var name: String { (path as NSString).lastPathComponent }
    var repositoryName: String { (repository as NSString).lastPathComponent }
}

struct WorktreeScanner: Sendable {
    /// 找仓库时最多往下几层（~/Documents/GitHub/<仓库> 是第 3 层）。
    var maxDepth = 4
    var sizer: @Sendable (URL) -> Int64 = DevCacheScanner.allocatedSize

    // l10n:data-begin
    /// 找仓库时跳过的文件夹：依赖、构建产物、系统和应用数据。
    static let skippedNames: Set<String> = ["node_modules", "Library", "build", ".build", "DerivedData", "Pods",
                                             ".Trash", "dist", "target", ".venv", "venv", "vendor"]
    /// 隐藏文件夹里只进这几个（AI 助手放工作树的地方）。
    static let hiddenAllowed: Set<String> = [".codex", ".claude", ".grok", ".cursor", ".worktrees", ".conductor"]
    // l10n:data-end

    /// 个人文件夹下的 git 仓库（有 .git 文件夹的）。
    func repositories(home: URL) -> [URL] {
        var found: [URL] = []
        func visit(_ url: URL, depth: Int) {
            guard depth <= maxDepth else { return }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            if names.contains(".git"),
               (try? FileInspection.fileType(at: url.appendingPathComponent(".git"))) == .directory {
                found.append(url)
            }
            for name in names.sorted() {
                guard !Self.skippedNames.contains(name), name != ".git" else { continue }
                if name.hasPrefix("."), !Self.hiddenAllowed.contains(name) { continue }
                let child = url.appendingPathComponent(name, isDirectory: true)
                guard (try? FileInspection.fileType(at: child)) == .directory else { continue }
                visit(child, depth: depth + 1)
            }
        }
        visit(home, depth: 0)
        return found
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

    /// 一个仓库登记的工作树。
    func worktrees(of repository: URL) -> [(path: String, branch: String?, locked: Bool)] {
        let admin = repository.appendingPathComponent(".git/worktrees", isDirectory: true)
        var result: [(String, String?, Bool)] = []
        for name in SpaceAnalyzer.children(of: admin) {
            let folder = admin.appendingPathComponent(name, isDirectory: true)
            guard let gitdir = try? String(contentsOf: folder.appendingPathComponent("gitdir"), encoding: .utf8) else { continue }
            let dotGit = gitdir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard dotGit.hasPrefix("/") else { continue }
            let path = (dotGit as NSString).deletingLastPathComponent
            let head = (try? String(contentsOf: folder.appendingPathComponent("HEAD"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let branch = head.hasPrefix("ref: refs/heads/") ? String(head.dropFirst("ref: refs/heads/".count)) : nil
            let locked = FileManager.default.fileExists(atPath: folder.appendingPathComponent("locked").path)
            result.append((path, branch, locked))
        }
        return result
    }

    func scan(home: URL, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [Worktree] {
        let repos = repositories(home: home)
        var items: [(repo: String, path: String, branch: String?, locked: Bool)] = []
        var seen: Set<String> = []
        for repo in repos {
            for entry in worktrees(of: repo) where seen.insert(entry.path).inserted {
                items.append((repo.path, entry.path, entry.branch, entry.locked))
            }
        }
        let box = WorktreeBox(count: items.count)
        let sizer = sizer
        DispatchQueue.concurrentPerform(iterations: items.count) { index in
            guard !isCancelled() else { return }
            let item = items[index]
            let url = URL(fileURLWithPath: item.path, isDirectory: true)
            let exists = (try? FileInspection.fileType(at: url)) == .directory
            box.set(index, Worktree(
                repository: item.repo, path: item.path, branch: item.branch, isLocked: item.locked,
                isMissing: !exists, size: exists ? sizer(url) : 0,
                lastModified: exists ? DevCacheScanner.latestModification(of: url) : .distantPast,
                isPushed: Self.isPushed(branch: item.branch, repository: URL(fileURLWithPath: item.repo, isDirectory: true))))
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
        var fetching = ""
        var offline = ""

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
                fetching: String(localized: "正在从远程更新分支信息…"),
                offline: String(localized: "连不上远程，用本地已有的记录核对")
            )
        }
    }

    /// 不算「改动」的未跟踪文件夹：工具会自己重新安装、重新生成的依赖和构建产物。
    // l10n:data-begin
    static let regenerableNames = [".venv", "venv", "node_modules", "dist", "build", "__pycache__", ".next",
                                   ".pytest_cache", ".mypy_cache", ".ruff_cache", ".turbo", ".parcel-cache", ".gradle"]
    // l10n:data-end

    private static var regenerableAlternatives: String {
        regenerableNames.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
    }

    /// 只匹配「整个未跟踪文件夹」：行以 / 结尾，最后一层的名字是上面这些。
    /// 文件夹里已有被 git 跟踪的文件时，新文件会单独列出（如「?? build/notes.txt」），那是真改动，不匹配。
    static var regenerablePattern: String {
        "^\\?\\? (.*/)?(\(regenerableAlternatives))/$"
    }

    /// 没有 / 结尾的同名条目（如指向共享依赖的 .venv 链接）：脚本里还要确认它真的是符号链接才放过。
    static var regenerableLinkPattern: String {
        "^\\?\\? (.*/)?(\(regenerableAlternatives))$"
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func make(_ worktrees: [Worktree], includePushed: Bool = false, messages: Messages = .localized) -> String {
        var lines = [
            "#!/bin/bash",
            "set -u",
            "export GIT_TERMINAL_PROMPT=0",
            // 不让 ssh 卡在问密码、问主机指纹上。
            "export GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=10'",
            "INCLUDE_PUSHED=\(includePushed ? 1 : 0)",
            // 提示文字放进变量，翻译里的引号、$ 不会被 shell 解释。
            "M_REMOVED=\(quote(messages.removed))",
            "M_DIRTY=\(quote(messages.dirty))",
            "M_UNMERGED=\(quote(messages.unmerged))",
            "M_FAILED=\(quote(messages.failed))",
            "M_REMOVED_PUSHED=\(quote(messages.removedPushed))",
            "M_UNPUSHED=\(quote(messages.unpushed))",
            "M_OFFLINE=\(quote(messages.offline))",
            "tidy_fetch() {",
            "  git -C \"$1\" remote get-url origin >/dev/null 2>&1 || return 0",
            "  git -C \"$1\" fetch --quiet --prune origin >/dev/null 2>&1 || echo \"– $(basename \"$1\"): $M_OFFLINE\"",
            "}",
            "REGENERABLE=\(quote(regenerablePattern))",
            "REGENERABLE_LINK=\(quote(regenerableLinkPattern))",
            // 有没有「真改动」：整个未跟踪的依赖/构建文件夹，或同名符号链接之外的任何一行。
            "tidy_has_real_change() {",
            "  local wt=\"$1\" line",
            "  while IFS= read -r line; do",
            "    [ -z \"$line\" ] && continue",
            "    if printf '%s\\n' \"$line\" | grep -qE \"$REGENERABLE\"; then continue; fi",
            "    if printf '%s\\n' \"$line\" | grep -qE \"$REGENERABLE_LINK\" && [ -L \"$wt/${line#?? }\" ]; then continue; fi",
            "    return 0",
            "  done <<< \"$2\"",
            "  return 1",
            "}",
            "tidy_clean() {",
            "  local repo=\"$1\" wt=\"$2\" branch=\"$3\"",
            "  local status; status=$(git -C \"$wt\" status --porcelain 2>/dev/null) || { echo \"– $wt: $M_FAILED\"; return; }",
            // 去掉依赖、构建产物之后还有东西：是真的改动，跳过。
            "  if tidy_has_real_change \"$wt\" \"$status\"; then echo \"– $wt: $M_DIRTY\"; return; fi",
            "  local force=\"\"; if [ -n \"$status\" ]; then force=\"--force\"; fi",
            "  local head; head=$(git -C \"$wt\" rev-parse HEAD 2>/dev/null) || { echo \"– $wt: $M_FAILED\"; return; }",
            "  local merged=no base tree",
            "  for base in $(git -C \"$repo\" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) origin/main origin/master main master; do",
            "    git -C \"$repo\" rev-parse --verify --quiet \"$base\" >/dev/null || continue",
            "    if git -C \"$repo\" merge-base --is-ancestor \"$head\" \"$base\"; then merged=yes; break; fi",
            // squash 合并：把它合进主分支，主分支的内容一点不变。
            "    if tree=$(git -C \"$repo\" merge-tree --write-tree \"$base\" \"$head\" 2>/dev/null) && [ \"$(printf '%s\\n' \"$tree\" | head -n1)\" = \"$(git -C \"$repo\" rev-parse \"$base^{tree}\")\" ]; then merged=squash; break; fi",
            "  done",
            "  if [ \"$merged\" = no ]; then",
            "    if [ \"$INCLUDE_PUSHED\" != 1 ]; then echo \"– $wt: $M_UNMERGED\"; return; fi",
            // 提交都在某个远程分支上：删本地的不会丢东西。
            "    if [ -z \"$(git -C \"$repo\" branch -r --contains \"$head\" 2>/dev/null)\" ]; then echo \"– $wt: $M_UNPUSHED\"; return; fi",
            "    merged=pushed",
            "  fi",
            "  if git -C \"$repo\" worktree remove $force \"$wt\"; then",
            "    if [ \"$merged\" = pushed ]; then echo \"✓ $wt: $M_REMOVED_PUSHED\"; else echo \"✓ $wt: $M_REMOVED\"; fi",
            "    if [ -n \"$branch\" ]; then",
            "      if [ \"$merged\" = yes ]; then git -C \"$repo\" branch -d \"$branch\" >/dev/null 2>&1",
            // 分支就停在核对过的提交上，才强制删（git 认不出 squash 合并）。
            "      elif [ \"$(git -C \"$repo\" rev-parse --verify --quiet \"refs/heads/$branch\")\" = \"$head\" ]; then git -C \"$repo\" branch -D \"$branch\" >/dev/null 2>&1; fi",
            "    fi",
            "  else echo \"– $wt: $M_FAILED\"; fi",
            "}",
        ]
        var fetchRepos: [String] = []
        for worktree in worktrees where !worktree.isLocked && !worktree.isMissing && !fetchRepos.contains(worktree.repository) {
            fetchRepos.append(worktree.repository)
        }
        if !fetchRepos.isEmpty { lines.append("echo \(quote(messages.fetching))") }
        for repo in fetchRepos { lines.append("tidy_fetch \(quote(repo))") }
        var pruneRepos: [String] = []
        for worktree in worktrees where !worktree.isLocked {
            if worktree.isMissing {
                if !pruneRepos.contains(worktree.repository) { pruneRepos.append(worktree.repository) }
            } else {
                lines.append("tidy_clean \(quote(worktree.repository)) \(quote(worktree.path)) \(quote(worktree.branch ?? ""))")
            }
        }
        for repo in pruneRepos {
            lines.append("git -C \(quote(repo)) worktree prune && echo \(quote("✓ " + (repo as NSString).lastPathComponent + ": " + messages.pruned))")
        }
        lines.append("echo")
        lines.append("echo \(quote(messages.done))")
        return lines.joined(separator: "\n") + "\n"
    }
}
