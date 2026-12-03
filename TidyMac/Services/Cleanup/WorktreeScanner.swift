import Foundation

// 「Git 工作树」清理：AI 助手、并行开发留下的工作树（Conductor、Codex、Claude Code 的 worktrees 等）。
//
// 规矩（见 WorktreeTests）：
// 1. 只从仓库自己的登记（.git/worktrees/<名字>/gitdir）找工作树，不靠猜文件夹名。
// 2. Tidy Mac 不直接删工作树：删除交给 git，在「终端」里运行。脚本对每个工作树先核对
//    ——没有未提交的改动、当前提交已经合并进主分支——都满足才 `git worktree remove`，
//    （没被 git 管的依赖、构建产物：.venv、node_modules、dist、build… 不算改动，会随工作树一起删；
//     除此之外任何改动、任何别的未跟踪文件都算，跳过）
//    再用 `git branch -d`（没合并的分支 git 会拒绝）删分支。不满足的跳过并说明原因。
// 3. 锁住的工作树（git worktree lock）不能选；一天内还在改的不默认勾选。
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
                lastModified: exists ? DevCacheScanner.latestModification(of: url) : .distantPast))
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

        static var localized: Messages {
            Messages(
                removed: String(localized: "已移除"),
                dirty: String(localized: "跳过：有没提交的改动"),
                unmerged: String(localized: "跳过：还没合并进主分支"),
                failed: String(localized: "没能移除"),
                pruned: String(localized: "已清掉不存在的工作树登记"),
                done: String(localized: "完成。回到 Tidy Mac 会自动重新检查。")
            )
        }
    }

    /// 不算「改动」的未跟踪文件夹：工具会自己重新安装、重新生成的依赖和构建产物。
    // l10n:data-begin
    static let regenerableNames = [".venv", "venv", "node_modules", "dist", "build", "__pycache__", ".next",
                                   ".pytest_cache", ".mypy_cache", ".ruff_cache", ".turbo", ".parcel-cache", ".gradle"]
    // l10n:data-end

    /// 匹配「?? 路径」里任何一层是上面这些名字的行。
    static var regenerablePattern: String {
        let names = regenerableNames.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return "^\\?\\? (.*/)?(\(names))(/|$)"
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func make(_ worktrees: [Worktree], messages: Messages = .localized) -> String {
        var lines = [
            "#!/bin/bash",
            "set -u",
            "export GIT_TERMINAL_PROMPT=0",
            // 提示文字放进变量，翻译里的引号、$ 不会被 shell 解释。
            "M_REMOVED=\(quote(messages.removed))",
            "M_DIRTY=\(quote(messages.dirty))",
            "M_UNMERGED=\(quote(messages.unmerged))",
            "M_FAILED=\(quote(messages.failed))",
            "REGENERABLE=\(quote(regenerablePattern))",
            "tidy_clean() {",
            "  local repo=\"$1\" wt=\"$2\" branch=\"$3\"",
            "  local status; status=$(git -C \"$wt\" status --porcelain 2>/dev/null) || { echo \"– $wt: $M_FAILED\"; return; }",
            // 去掉依赖、构建产物之后还有东西：是真的改动，跳过。
            "  if [ -n \"$(printf '%s\\n' \"$status\" | grep -vE \"$REGENERABLE\" | grep -v '^$')\" ]; then echo \"– $wt: $M_DIRTY\"; return; fi",
            "  local force=\"\"; if [ -n \"$status\" ]; then force=\"--force\"; fi",
            "  local head; head=$(git -C \"$wt\" rev-parse HEAD 2>/dev/null) || { echo \"– $wt: $M_FAILED\"; return; }",
            "  local merged=no",
            "  for base in $(git -C \"$repo\" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) origin/main origin/master main master; do",
            "    if git -C \"$repo\" rev-parse --verify --quiet \"$base\" >/dev/null && git -C \"$repo\" merge-base --is-ancestor \"$head\" \"$base\"; then merged=yes; break; fi",
            "  done",
            "  if [ \"$merged\" != yes ]; then echo \"– $wt: $M_UNMERGED\"; return; fi",
            "  if git -C \"$repo\" worktree remove $force \"$wt\"; then",
            "    echo \"✓ $wt: $M_REMOVED\"",
            "    if [ -n \"$branch\" ]; then git -C \"$repo\" branch -d \"$branch\" >/dev/null 2>&1; fi",
            "  else echo \"– $wt: $M_FAILED\"; fi",
            "}",
        ]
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
