import Darwin
import Foundation
import Testing
@testable import TidyMac

/// 这一次测试进程自己的「个人文件夹」。
private let isolatedHome: URL = {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("TidyMacTests-home-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}()

@discardableResult
private func shell(_ command: String, in directory: URL) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-c", command]
    process.currentDirectoryURL = directory
    var environment = ProcessInfo.processInfo.environment
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["HOME"] = isolatedHome.path   // 清理脚本会往 ~ 里写记录：绝不能写进真实的个人文件夹
    environment["GIT_AUTHOR_NAME"] = "t"; environment["GIT_AUTHOR_EMAIL"] = "t@t"
    environment["GIT_COMMITTER_NAME"] = "t"; environment["GIT_COMMITTER_EMAIL"] = "t@t"
    process.environment = environment
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

@Suite("Git 工作树：查找与清理脚本")
struct WorktreeTests {
    private func fakeRepo(_ home: URL, repo: String, worktrees: [(name: String, path: String, branch: String?, locked: Bool)]) throws {
        let admin = home.appendingPathComponent(repo + "/.git/worktrees")
        for tree in worktrees {
            let folder = admin.appendingPathComponent(tree.name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try (tree.path + "/.git\n").write(to: folder.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
            try (tree.branch.map { "ref: refs/heads/\($0)\n" } ?? "abc123\n")
                .write(to: folder.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
            if tree.locked { try "".write(to: folder.appendingPathComponent("locked"), atomically: true, encoding: .utf8) }
        }
    }

    @Test("从仓库的登记里找工作树：分支、锁定、文件夹不在了；node_modules、Library 里的不找")
    func findsRegisteredWorktrees() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let wtA = home.root.appendingPathComponent("Documents/GitHub/app-wt/feature-a").path
        let wtB = home.root.appendingPathComponent("Documents/GitHub/app-wt/locked-b").path
        try FileManager.default.createDirectory(atPath: wtA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: wtB, withIntermediateDirectories: true)
        try Data(count: 5_000).write(to: URL(fileURLWithPath: wtA + "/big.bin"))
        try fakeRepo(home.root, repo: "Documents/GitHub/app", worktrees: [
            ("feature-a", wtA, "feat/a", false),
            ("locked-b", wtB, "feat/b", true),
            ("gone", home.root.appendingPathComponent("nowhere").path, nil, false),
        ])
        try fakeRepo(home.root, repo: "Documents/GitHub/app/node_modules/dep", worktrees: [("x", wtA + "x", "x", false)])
        try fakeRepo(home.root, repo: "Library/Something", worktrees: [("y", wtA + "y", "y", false)])

        let found = WorktreeScanner().scan(home: home.root)
        #expect(found.count == 3)
        let byName = Dictionary(uniqueKeysWithValues: found.map { ($0.name, $0) })
        #expect(byName["feature-a"]?.branch == "feat/a")
        #expect(byName["feature-a"]?.repositoryName == "app")
        #expect((byName["feature-a"]?.size ?? 0) > 0)
        #expect(byName["locked-b"]?.isLocked == true)
        #expect(byName["nowhere"]?.isMissing == true)
    }

    @Test("相对路径 gitdir 登记（git 2.48+ relativeWorktrees）：能解析出绝对路径并传给清理脚本")
    func findsRelativeGitdirWorktrees() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let wtRel = home.root.appendingPathComponent("Documents/GitHub/app-wt/rel-a")
        try FileManager.default.createDirectory(at: wtRel, withIntermediateDirectories: true)
        try Data(count: 2_048).write(to: wtRel.appendingPathComponent("file.bin"))
        let admin = home.root.appendingPathComponent("Documents/GitHub/app/.git/worktrees/rel-a")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        // 从 .git/worktrees/rel-a 回到 Documents/GitHub/app-wt/rel-a/.git
        try "../../../../app-wt/rel-a/.git\n".write(to: admin.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/feat/rel\n".write(to: admin.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)

        let found = WorktreeScanner().scan(home: home.root)
        #expect(found.count == 1)
        let wt = try #require(found.first)
        #expect(wt.path == wtRel.standardizedFileURL.path)
        #expect(wt.branch == "feat/rel")
        #expect(wt.size > 0)
        #expect(!wt.isOutsideHome)

        // 真实 git --relative-paths（若本机 git 支持）。
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let initRes = try shell("git init -q -b main && echo a > a.txt && git add . && git commit -qm one", in: repo)
        #expect(initRes.status == 0, "\(initRes.output)")
        let addRes = try shell("git worktree add --relative-paths -q -b rel-b ../wt-rel", in: repo)
        if addRes.status == 0 {
            let expectedWT = dir.root.appendingPathComponent("wt-rel").resolvingSymlinksInPath().path
            let scanned = WorktreeScanner().scan(home: dir.root)
            let realWT = try #require(scanned.first { $0.name == "wt-rel" })
            #expect(URL(fileURLWithPath: realWT.path).resolvingSymlinksInPath().path == expectedWT)
            let script = WorktreeCleanupScript.make([realWT], messages: Self.testMessages)
            #expect(script.contains(realWT.path))
        }
    }

    @Test("个人文件夹外的工作树：标记为大小未知、不误报 0 B 或最近改动时间，仍可勾选交由终端脚本核对")
    @MainActor func outsideHomeWorktreesHaveUnknownSize() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let outside = try TestDirectory(); defer { outside.cleanup() }
        let outsideWT = outside.root.appendingPathComponent("wt-outside")
        try FileManager.default.createDirectory(at: outsideWT, withIntermediateDirectories: true)
        try Data(count: 4_096).write(to: outsideWT.appendingPathComponent("big.bin"))
        try fakeRepo(home.root, repo: "Documents/GitHub/app", worktrees: [
            ("outside", outsideWT.path, "feat/out", false),
        ])

        let found = WorktreeScanner().scan(home: home.root)
        let wt = try #require(found.first)
        #expect(wt.isOutsideHome)
        #expect(!wt.isMissing)
        #expect(wt.size == 0)
        #expect(!wt.isRecent(now: Date()))
        #expect(wt.isSelectable(now: Date()))

        let detail = WorktreesView.detail(wt)
        #expect(detail.contains("在个人文件夹外"))
        #expect(!detail.contains("最后改动"))

        let summary = WorktreesView.selectionSummary([wt], includePushed: false)
        #expect(summary.contains("大小未知"))
        let inside = Worktree(repository: "/r/app", path: "/r/wt-in", branch: "in",
                              isLocked: false, isMissing: false, size: 2_048,
                              lastModified: Date().addingTimeInterval(-3 * 86_400))
        let mixed = WorktreesView.selectionSummary([inside, wt], includePushed: false)
        #expect(mixed.contains("另有 1 个大小未知"))
    }

    @Test("勾选「已推送的也清理」后，工作树摘要与提示不再说没合并的会跳过")
    @MainActor func selectionSummaryAndHelpReflectIncludePushed() {
        let inside = Worktree(repository: "/r/app", path: "/r/wt-in", branch: "feat/pushed",
                              isLocked: false, isMissing: false, size: 2_048,
                              lastModified: Date().addingTimeInterval(-3 * 86_400))

        let defaultSummary = WorktreesView.selectionSummary([inside], includePushed: false)
        #expect(defaultSummary.contains("没合并或有改动的会跳过"))
        let pushedSummary = WorktreesView.selectionSummary([inside], includePushed: true)
        #expect(!pushedSummary.contains("没合并"))
        #expect(pushedSummary.contains("有改动或有没推送的提交的会跳过"))

        let defaultHelp = WorktreesView.bulkSelectHelp(includePushed: false)
        #expect(defaultHelp.contains("没合并、有改动或没推送的会跳过"))
        let pushedHelp = WorktreesView.bulkSelectHelp(includePushed: true)
        #expect(!pushedHelp.contains("没合并"))
        #expect(pushedHelp.contains("有改动或有没推送的提交的会跳过"))

        // 大小未知的两种摘要本来没提「没合并」，保持原样。
        let outside = Worktree(repository: "/r/app", path: "/outside/wt-out", branch: "feat/out",
                               isLocked: false, isMissing: false, size: 0,
                               lastModified: Date().addingTimeInterval(-3 * 86_400), isOutsideHome: true)
        #expect(WorktreesView.selectionSummary([outside], includePushed: true)
            == WorktreesView.selectionSummary([outside], includePushed: false))
        #expect(WorktreesView.selectionSummary([inside, outside], includePushed: true)
            == WorktreesView.selectionSummary([inside, outside], includePushed: false))
    }

    @Test("清理脚本：路径里的引号安全；锁定的不进脚本；不在了的只清自己那个登记")
    func scriptQuoting() {
        let trees = [
            Worktree(repository: "/r/it's", path: "/r/wt's", branch: "feat/x", isLocked: false, isMissing: false, size: 1, lastModified: .now),
            Worktree(repository: "/r/a", path: "/r/locked", branch: "l", isLocked: true, isMissing: false, size: 1, lastModified: .now),
            Worktree(repository: "/r/b", path: "/r/gone", branch: nil, isLocked: false, isMissing: true, size: 0, lastModified: .now),
        ]
        let script = WorktreeCleanupScript.make(trees, messages: .init(removed: "R", dirty: "D", unmerged: "U", failed: "F",
                                                                         pruned: "P'q", done: "OK"))
        #expect(script.contains(#"tidy_clean '/r/it'\''s' '/r/wt'\''s' 'feat/x'"#))
        #expect(!script.contains("/r/locked"))
        #expect(script.contains("tidy_missing '/r/b' '/r/gone'"))
        // 整仓的 prune 会连没选中的失效登记一起清：脚本里不能出现。
        #expect(!script.contains("worktree prune"))
        #expect(script.contains(#"M_DIRTY='D'"#))
    }

    @Test("真的跑一遍：已合并且干净的移除并删分支；有改动的、没合并的都跳过")
    func scriptRunsAgainstRealGit() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let setup = try shell("""
        git init -q -b main && echo a > a.txt && git add . && git commit -qm one &&
        git worktree add -q -b merged ../wt-merged &&
        git worktree add -q -b dirty ../wt-dirty && echo change >> ../wt-dirty/a.txt &&
        git worktree add -q -b ahead ../wt-ahead && (cd ../wt-ahead && echo b > b.txt && git add . && git commit -qm two) &&
        mkdir -p ../shared && echo keep > ../shared/precious.txt &&
        git worktree add -q -b deps ../wt-deps && ln -s ../shared ../wt-deps/.venv && mkdir -p ../wt-deps/sub/node_modules/x &&
        echo tracked > ../wt-deps/sub/t.txt && (cd ../wt-deps && git add sub/t.txt && git commit -qm deps) && git merge -q deps &&
        git worktree add -q -b junk ../wt-junk && ln -s ../shared ../wt-junk/.venv && echo notes > ../wt-junk/notes.txt
        """, in: repo)
        let real = { (name: String) in dir.root.appendingPathComponent(name).resolvingSymlinksInPath().path }
        let trees = ["merged", "dirty", "ahead", "deps", "junk"].map { (name: String) -> Worktree in
            Worktree(repository: repo.resolvingSymlinksInPath().path, path: real("wt-" + name), branch: name,
                     isLocked: false, isMissing: false, size: 1, lastModified: .now)
        }
        let scriptURL = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: .init(removed: "REMOVED", dirty: "DIRTY", unmerged: "UNMERGED",
                                                             failed: "FAILED", pruned: "P", done: "DONE"),
                                     recentWindow: 0)
            .write(to: scriptURL, atomically: true, encoding: .utf8)
        let result = try shell("bash '\(scriptURL.path)'", in: dir.root)
        #expect(result.output.contains("wt-merged: REMOVED"), "\(setup.output)\n---\n\(result.output)")
        #expect(result.output.contains("wt-dirty: DIRTY"))
        #expect(result.output.contains("wt-ahead: UNMERGED"))
        #expect(!FileManager.default.fileExists(atPath: real("wt-merged")))
        // 只有依赖（.venv 链接、node_modules）没被 git 管：照样算干净，连同依赖一起删；链接指向的东西不动。
        #expect(result.output.contains("wt-deps: REMOVED"))
        #expect(!FileManager.default.fileExists(atPath: real("wt-deps")))
        #expect(FileManager.default.fileExists(atPath: real("shared") + "/precious.txt"))
        // 除了依赖还有别的未跟踪文件：算改动，跳过。
        #expect(result.output.contains("wt-junk: DIRTY"))
        #expect(FileManager.default.fileExists(atPath: real("wt-junk") + "/notes.txt"))
        #expect(FileManager.default.fileExists(atPath: real("wt-dirty") + "/a.txt"))
        #expect(FileManager.default.fileExists(atPath: real("wt-ahead") + "/b.txt"))
        let branches = try shell("git branch --format='%(refname:short)'", in: repo).output
        #expect(!branches.contains("merged"))
        #expect(branches.contains("dirty") && branches.contains("ahead"))
    }
    @Test("真的跑一遍：工作树停在主分支上，移除工作树但不删主分支；功能分支照样删")
    func scriptKeepsTrunkBranch() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let setup = try shell("""
        git init -q -b main && echo a > a.txt && git add . && git commit -qm one &&
        git checkout -q -b feat && git worktree add -q ../wt-main main &&
        git worktree add -q -b topic ../wt-topic && git worktree add -q -b release/1.0 ../wt-release
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let real = { (name: String) in dir.root.appendingPathComponent(name).resolvingSymlinksInPath().path }
        let trees = [("main", "wt-main"), ("topic", "wt-topic"), ("release/1.0", "wt-release")].map { (branch: String, folder: String) in
            Worktree(repository: repo.resolvingSymlinksInPath().path, path: real(folder), branch: branch,
                     isLocked: false, isMissing: false, size: 1, lastModified: .now)
        }
        let scriptURL = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: .init(removed: "REMOVED", dirty: "DIRTY", unmerged: "UNMERGED",
                                                             failed: "FAILED", pruned: "P", done: "DONE", branchKept: "KEPT"),
                                     recentWindow: 0)
            .write(to: scriptURL, atomically: true, encoding: .utf8)
        let result = try shell("bash '\(scriptURL.path)'", in: dir.root)
        #expect(result.output.contains("wt-main: REMOVED"), "\(result.output)")
        #expect(result.output.contains("main: KEPT") && result.output.contains("release/1.0: KEPT"))
        #expect(!result.output.contains("topic: KEPT"))
        for folder in ["wt-main", "wt-topic", "wt-release"] {
            #expect(!FileManager.default.fileExists(atPath: real(folder)), "\(folder)")
        }
        #expect(try shell("git rev-parse --verify --quiet refs/heads/main", in: repo).status == 0)
        #expect(try shell("git rev-parse --verify --quiet refs/heads/release/1.0", in: repo).status == 0)
        #expect(try shell("git rev-parse --verify --quiet refs/heads/topic", in: repo).status != 0)
    }

    @Test("真的跑一遍：origin/HEAD 指向的自定义主分支名也保留")
    func scriptKeepsOriginHeadBranch() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let setup = try shell("""
        git init -q --bare ../origin.git && git init -q -b prod && git remote add origin ../origin.git &&
        echo a > a.txt && git add . && git commit -qm one && git push -q origin prod &&
        git remote set-head origin prod && git checkout -q -b feat && git worktree add -q ../wt-prod prod
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let path = dir.root.appendingPathComponent("wt-prod").resolvingSymlinksInPath().path
        let trees = [Worktree(repository: repo.resolvingSymlinksInPath().path, path: path, branch: "prod",
                              isLocked: false, isMissing: false, size: 1, lastModified: .now)]
        let scriptURL = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: .init(removed: "REMOVED", dirty: "DIRTY", unmerged: "UNMERGED",
                                                             failed: "FAILED", pruned: "P", done: "DONE", branchKept: "KEPT"),
                                     recentWindow: 0)
            .write(to: scriptURL, atomically: true, encoding: .utf8)
        let result = try shell("bash '\(scriptURL.path)'", in: dir.root)
        #expect(result.output.contains("wt-prod: REMOVED"), "\(result.output)")
        #expect(result.output.contains("prod: KEPT"))
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(try shell("git rev-parse --verify --quiet refs/heads/prod", in: repo).status == 0)
    }

    private static let testMessages = WorktreeCleanupScript.Messages(
        removed: "REMOVED", dirty: "DIRTY", unmerged: "UNMERGED", failed: "FAILED", pruned: "P", done: "DONE",
        removedPushed: "REMOVED_PUSHED", unpushed: "UNPUSHED", unverified: "UNVERIFIED", fetching: "FETCHING",
        offline: "OFFLINE", inUse: "INUSE", recent: "RECENT", ignored: "IGNORED {path}", special: "SPECIAL",
        locked: "LOCKED", foreignRepo: "FOREIGN", branchLeft: "BRANCH_LEFT {branch}", partial: "PARTIAL",
        restoreHint: "RESTORE branch={branch} sha={sha}", logNote: "LOGGED {path}")

    /// 在同一个仓库里建几个工作树、各跑一段准备命令，生成脚本并运行，返回输出和「名字 → 路径」。
    private func runPrepared(_ dir: TestDirectory, base: String, _ steps: [(name: String, prepare: String)]) throws
        -> (output: String, real: (String) -> String) {
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let setup = try shell("git init -q -b main && \(base) && git add . && git commit -qm one", in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        for step in steps {
            let made = try shell("git worktree add -q -b \(step.name) ../wt-\(step.name) && cd ../wt-\(step.name) && \(step.prepare)", in: repo)
            #expect(made.status == 0, "\(step.name): \(made.output)")
        }
        let real = { (name: String) in dir.root.appendingPathComponent(name).resolvingSymlinksInPath().path }
        let trees = steps.map { step in
            Worktree(repository: repo.resolvingSymlinksInPath().path, path: real("wt-" + step.name), branch: step.name,
                     isLocked: false, isMissing: false, size: 1, lastModified: .now)
        }
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: Self.testMessages, recentWindow: 0).write(to: script, atomically: true, encoding: .utf8)
        return (try shell("bash '\(script.path)'", in: dir.root).output, real)
    }

    @Test("未跟踪的文件：只有整个未跟踪的依赖、最外层的构建文件夹能随工作树删；深一层的 build、已跟踪文件夹里的新文件、同名普通文件都是真改动")
    func untrackedSourcesAreRealChanges() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (output, real) = try runPrepared(dir, base: "mkdir -p build internal docs packages/a && echo k > build/keep.sh && echo i > internal/i && echo d > docs/d && echo p > packages/a/p", [
            ("notes", "echo precious > build/notes.txt"),
            ("nestedbuild", "mkdir -p internal/build && echo 'package x' > internal/build/x.go"),
            ("nesteddist", "mkdir -p docs/dist && echo guide > docs/dist/a.md"),
            ("plainfile", "echo precious > venv"),
            ("hiddenbygit", "git config status.showUntrackedFiles no && echo precious > notes.txt"),
            ("chinese", "echo precious > '笔记 1.txt'"),
            ("pure", "mkdir -p dist packages/a/node_modules/x .venv && echo o > dist/app.js && echo m > packages/a/node_modules/x/m.js && echo v > .venv/v"),
        ])
        for (name, file) in [("notes", "build/notes.txt"), ("nestedbuild", "internal/build/x.go"), ("nesteddist", "docs/dist/a.md"),
                             ("plainfile", "venv"), ("hiddenbygit", "notes.txt"), ("chinese", "笔记 1.txt")] {
            #expect(output.contains("wt-\(name): DIRTY"), "\(name)\n\(output)")
            #expect(FileManager.default.fileExists(atPath: real("wt-" + name) + "/" + file))
        }
        #expect(output.contains("wt-pure: REMOVED"), "\(output)")
        #expect(!FileManager.default.fileExists(atPath: real("wt-pure")))
    }

    @Test("被 git 忽略的文件：只在工作树里有的（.env.local、数据库、密钥）跳过并写出是哪个；依赖、构建产物、链接、和主仓库一模一样的不算")
    func ignoredUniqueFilesAreKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let ignore = "printf '.env*\\n*.db\\nsecrets/\\nnode_modules/\\ntarget/\\n.DS_Store\\ndist/\\n' > .gitignore && mkdir -p sub && echo s > sub/s"
        let (output, real) = try runPrepared(dir, base: ignore + " && echo same > .env && mkdir secrets && echo k > secrets/a.pem", [
            ("env", "echo mine > .env.local"),
            ("changed", "echo different > .env"),
            ("db", "echo data > 'sub/本地 1.db'"),
            ("folder", "mkdir secrets && echo k > secrets/a.pem && echo new > secrets/b.pem"),
            ("fine", "cp ../repo/.env .env && ln -s ../repo/.env .env.link && mkdir -p secrets node_modules/x sub/target sub/dist && cp ../repo/secrets/a.pem secrets/ && echo m > node_modules/x/m && echo t > sub/target/t && echo d > sub/dist/d && echo x > .DS_Store"),
        ])
        #expect(output.contains("wt-env: IGNORED .env.local"), "\(output)")
        #expect(output.contains("wt-changed: IGNORED .env\n"), "\(output)")
        #expect(output.contains("wt-db: IGNORED sub/本地 1.db"), "\(output)")
        #expect(output.contains("wt-folder: IGNORED secrets/b.pem"), "\(output)")
        for (name, file) in [("env", ".env.local"), ("changed", ".env"), ("db", "sub/本地 1.db"), ("folder", "secrets/b.pem")] {
            #expect(FileManager.default.fileExists(atPath: real("wt-" + name) + "/" + file))
        }
        #expect(output.contains("wt-fine: REMOVED"), "\(output)")
        #expect(!FileManager.default.fileExists(atPath: real("wt-fine")))
        #expect(FileManager.default.fileExists(atPath: real("repo") + "/.env"))
    }

    @Test("被忽略的 Playwright 输出（test-results、playwright-report）：随工作树一起删，不再挡住整棵工作树；没被忽略的照样算改动")
    func ignoredPlaywrightOutputDoesNotBlockRemoval() throws {
        // 项目自己 .gitignore 忽略了两个输出文件夹：跑过测试的工作树照常移除。
        do {
            let dir = try TestDirectory(); defer { dir.cleanup() }
            let ignore = "printf 'test-results/\\nplaywright-report/\\nnode_modules/\\n' > .gitignore && mkdir -p web && echo w > web/w"
            let (output, real) = try runPrepared(dir, base: ignore, [
                ("pw", "mkdir -p web/test-results/a web/playwright-report/b && echo r > web/test-results/a/r.json && echo h > web/playwright-report/b/index.html"),
            ])
            #expect(output.contains("wt-pw: REMOVED"), "\(output)")
            #expect(!FileManager.default.fileExists(atPath: real("wt-pw")), "被忽略的测试输出不该挡住整棵工作树")
        }
        // 同样叫 test-results，但项目没忽略它：是未跟踪的真改动，照旧跳过。
        do {
            let dir = try TestDirectory(); defer { dir.cleanup() }
            let ignore = "printf 'playwright-report/\\nnode_modules/\\n' > .gitignore && mkdir -p web && echo w > web/w"
            let (output, real) = try runPrepared(dir, base: ignore, [
                ("untracked", "mkdir -p web/test-results && echo r > web/test-results/a.json"),
            ])
            #expect(output.contains("wt-untracked: DIRTY"), "\(output)")
            #expect(FileManager.default.fileExists(atPath: real("wt-untracked") + "/web/test-results/a.json"))
        }
    }

    @Test("被忽略的 test-results 里嵌着一个 git 仓库：仍然当作特殊内容保住（不随工作树删）")
    func nestedRepoInsideIgnoredPlaywrightOutputIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let ignore = "printf 'test-results/\\nplaywright-report/\\n' > .gitignore && echo a > a.txt"
        let (output, real) = try runPrepared(dir, base: ignore, [
            ("nested", "mkdir -p test-results/r && cd test-results/r && git init -q && echo x > x && git add . && git commit -qm only-here"),
        ])
        #expect(output.contains("wt-nested: SPECIAL"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-nested") + "/test-results/r/x"))
    }

    @Test("Python 虚拟环境的 src 里嵌着 git 仓库：被忽略的 .venv 和未跟踪的 venv 都跳过保住，普通 .venv 照常移除")
    func nestedRepoInsideVenvSrcIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let ignore = "printf '.venv/\\n' > .gitignore && echo a > a.txt"
        let (output, real) = try runPrepared(dir, base: ignore, [
            ("ignoredvenv", "mkdir -p .venv/src/lib && cd .venv/src/lib && git init -q && echo x > x && git add . && git commit -qm only-here"),
            ("untrackedvenv", "mkdir -p venv/src/lib && cd venv/src/lib && git init -q && echo x > x && git add . && git commit -qm only-here"),
            ("gitfilevenv", "mkdir -p .venv/src/lib && echo x > .venv/src/lib/x && echo 'gitdir: /nowhere' > .venv/src/lib/.git"),
            ("plainvenv", "mkdir -p .venv/src/pkg && echo x > .venv/src/pkg/mod.py"),
        ])
        for name in ["ignoredvenv", "untrackedvenv", "gitfilevenv"] {
            #expect(output.contains("wt-\(name): SPECIAL"), "\(name)\n\(output)")
        }
        #expect(FileManager.default.fileExists(atPath: real("wt-ignoredvenv") + "/.venv/src/lib/x"))
        #expect(FileManager.default.fileExists(atPath: real("wt-untrackedvenv") + "/venv/src/lib/x"))
        #expect(FileManager.default.fileExists(atPath: real("wt-gitfilevenv") + "/.venv/src/lib/x"))
        #expect(output.contains("wt-plainvenv: REMOVED"), "\(output)")
        #expect(!FileManager.default.fileExists(atPath: real("wt-plainvenv")))
    }

    @Test("git status 看不出来的东西也要保住：skip-worktree／assume-unchanged 的改动、子模块里的提交、嵌着的仓库、没做完的变基和合并、名字带换行的文件")
    func workHiddenFromGitStatusIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let made = try shell("mkdir lib && cd lib && git init -q -b main && echo l > l && git add . && git commit -qm lib", in: dir.root)
        #expect(made.status == 0, "\(made.output)")
        let base = "printf 'out/\\n' > .gitignore && echo a > a.txt && git -c protocol.file.allow=always submodule --quiet add ../lib sub"
        let (output, real) = try runPrepared(dir, base: base, [
            ("skip", "git update-index --skip-worktree a.txt && echo SECRET > a.txt"),
            ("assume", "git update-index --assume-unchanged a.txt && echo SECRET > a.txt"),
            ("submodule", "git -c protocol.file.allow=always submodule --quiet update --init && (cd sub && git switch -qc work && git commit -q --allow-empty -m only-here && git switch -q --detach main) && mkdir node_modules && echo m > node_modules/m"),
            ("nested", "mkdir build && cd build && git init -q && echo x > x && git add . && git commit -qm only-here"),
            ("nesteddeep", "mkdir -p build/work/r && cd build/work/r && git init -q && echo x > x && git add . && git commit -qm only-here"),
            ("subfiles", "echo note > sub/note"),
            ("nestedignored", "mkdir out && cd out && git init -q && echo x > x && git add . && git commit -qm only-here"),
            ("rebase", "echo edited >> a.txt && (GIT_SEQUENCE_EDITOR='printf break\\\\n >' git rebase -q -i --autostash main || true) && test -d \"$(git rev-parse --git-dir)/rebase-merge\" && git diff --quiet"),
            ("newline", "touch \"$(printf 'notes\\nbuild')\" && mkdir \"$(printf 'x\\nbuild')\" && echo p > \"$(printf 'x\\nbuild')/p\""),
            ("plain", "mkdir -p node_modules/x && echo m > node_modules/x/m && echo d > .DS_Store"),
        ])
        for (name, want) in [("skip", "DIRTY"), ("assume", "DIRTY"), ("submodule", "SPECIAL"), ("nested", "SPECIAL"),
                             ("nesteddeep", "SPECIAL"), ("subfiles", "SPECIAL"),
                             ("nestedignored", "SPECIAL"), ("rebase", "SPECIAL"), ("newline", "DIRTY")] {
            #expect(output.contains("wt-\(name): \(want)"), "\(name)\n\(output)")
            #expect(FileManager.default.fileExists(atPath: real("wt-" + name) + "/a.txt"), "\(name)")
        }
        #expect(output.contains("wt-plain: REMOVED"), "\(output)")
        #expect(!FileManager.default.fileExists(atPath: real("wt-plain")))
    }

    @Test("主仓库里的那份其实就是工作树里的同一个文件（文件夹是指过来的链接）：不算「一模一样」，不删")
    func sameFileThroughSymlinkIsNotACopy() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (output, real) = try runPrepared(dir, base: "printf 'data\\ncfg/*.key\\n' > .gitignore && echo a > a", [
            ("folder", "mkdir data && echo d > data/db && ln -s \"$PWD/data\" ../repo/data"),
            ("file", "mkdir cfg && echo k > cfg/a.key && ln -s \"$PWD/cfg\" ../repo/cfg"),
        ])
        #expect(output.contains("wt-folder: IGNORED data/db"), "\(output)")
        #expect(output.contains("wt-file: IGNORED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-folder") + "/data/db"))
        #expect(FileManager.default.fileExists(atPath: real("wt-file") + "/cfg/a.key"))
    }

    @Test("核对之后才冒出来的东西：移除前再核对一遍，被忽略的新文件、已跟踪文件的改动都保住")
    func changesDuringTheRunAreKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, _, real) = try remoteSetup(dir)
        let setup = try shell("""
        printf '*.env\\nnode_modules/\\n' > .gitignore && git add . && git commit -qm ignore &&
        git worktree add -q -b late1 ../wt-late1 && git worktree add -q -b late2 ../wt-late2 && mkdir ../wt-late2/node_modules && echo m > ../wt-late2/node_modules/m
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        // lsof 的替身：核对「有没有程序在用」的那一刻，往工作树里写东西。
        let bin = dir.root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/bash\necho late > '\(real("wt-late1"))/new.env'\necho late >> '\(real("wt-late2"))/a.txt'\necho n/\n"
            .write(to: bin.appendingPathComponent("lsof"), atomically: true, encoding: .utf8)
        let trees = ["late1", "late2"].map { (name: String) -> Worktree in
            Worktree(repository: repo.resolvingSymlinksInPath().path, path: real("wt-" + name), branch: name,
                     isLocked: false, isMissing: false, size: 1, lastModified: .now)
        }
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: Self.testMessages, recentWindow: 0).write(to: script, atomically: true, encoding: .utf8)
        let output = try shell("chmod +x bin/lsof && PATH=\"$PWD/bin:$PATH\" bash '\(script.path)'", in: dir.root).output
        #expect(output.contains("wt-late1: IGNORED new.env") && output.contains("wt-late2: DIRTY"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-late1") + "/new.env"))
        #expect(FileManager.default.fileExists(atPath: real("wt-late2") + "/node_modules/m"), "核对没过，依赖也不先删")
    }

    @Test("删依赖的那段时间里：新写的忽略文件保住；新提交的分支不删；检查后才锁上的一点都不碰")
    func changesWhileDeletingJunkAreKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, _, real) = try remoteSetup(dir)
        let setup = try shell("""
        printf '*.env\\nnode_modules/\\n' > .gitignore && git add . && git commit -qm ignore &&
        for n in env commit locked; do git worktree add -q -b $n ../wt-$n && mkdir ../wt-$n/node_modules && echo m > ../wt-$n/node_modules/m || exit 1; done
        git worktree lock ../wt-locked
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        // rm 的替身：先照常删，再往工作树里写东西；git 的替身：开始移除的那一刻，那个分支多了一个提交。
        let bin = dir.root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try """
        #!/bin/bash
        /bin/rm "$@"
        case "$*" in *wt-env/node_modules*) echo late > '\(real("wt-env"))/new.env';; esac
        """.write(to: bin.appendingPathComponent("rm"), atomically: true, encoding: .utf8)
        try """
        #!/bin/bash
        case "$*" in *"worktree remove"*wt-commit) /usr/bin/git -C '\(real("wt-commit"))' commit -q --allow-empty -m late;; esac
        exec /usr/bin/git "$@"
        """.write(to: bin.appendingPathComponent("git"), atomically: true, encoding: .utf8)
        let trees = ["env", "commit", "locked"].map { (name: String) -> Worktree in
            Worktree(repository: repo.resolvingSymlinksInPath().path, path: real("wt-" + name), branch: name,
                     isLocked: false, isMissing: false, size: 1, lastModified: .now)
        }
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: Self.testMessages, recentWindow: 0).write(to: script, atomically: true, encoding: .utf8)
        let output = try shell("chmod +x bin/* && PATH=\"$PWD/bin:$PATH\" bash '\(script.path)'", in: dir.root).output
        #expect(output.contains("wt-env: IGNORED new.env"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-env") + "/new.env"))
        #expect(output.contains("wt-commit: REMOVED") && output.contains("BRANCH_LEFT commit"), "\(output)")
        #expect(try shell("git log -1 --format=%s refs/heads/commit", in: repo).output.contains("late"))
        #expect(output.contains("wt-locked: LOCKED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-locked") + "/node_modules/m"))
    }

    @Test("squash 合并后主分支又改了同一行：照样认得出；squash 之后又多了一个提交的不算")
    func squashIsRecognizedAfterMainMovesOn() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let setup = try shell("""
        git init -q -b main && printf '1\\n2\\n3\\n' > a.txt && git add . && git commit -qm one &&
        for w in done more; do git worktree add -q -b $w ../wt-$w && (cd ../wt-$w && printf "1\\n$w\\n3\\n" > a.txt && git commit -qam c1 && echo $w > $w.txt && git add . && git commit -qm c2) || exit 1; done
        git merge -q --squash done && git commit -qm 'squash done' && printf '1\\nlater\\n3\\n' > a.txt && git commit -qam later &&
        printf '1\\n2\\n3\\n' > a.txt && git commit -qam back && git merge -q --squash more && git commit -qm 'squash more' &&
        printf '1\\nagain\\n3\\n' > a.txt && git commit -qam again && (cd ../wt-more && echo extra > extra.txt && git add . && git commit -qm extra)
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let real = { (name: String) in dir.root.appendingPathComponent(name).resolvingSymlinksInPath().path }
        let trees = ["done", "more"].map { (name: String) -> Worktree in
            Worktree(repository: repo.resolvingSymlinksInPath().path, path: real("wt-" + name), branch: name,
                     isLocked: false, isMissing: false, size: 1, lastModified: .now)
        }
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: Self.testMessages, recentWindow: 0).write(to: script, atomically: true, encoding: .utf8)
        let output = try shell("bash '\(script.path)'", in: dir.root).output
        #expect(output.contains("wt-done: REMOVED") && output.contains("BRANCH_LEFT done"), "\(output)")
        #expect(try shell("git rev-parse --verify --quiet refs/heads/done", in: repo).status == 0, "指纹只是很像，分支要留着")
        #expect(output.contains("wt-more: UNMERGED"), "\(output)")
    }

    @Test("查「在用」时遇到认不出的字节：当作在用；扫描后变成游离 HEAD 的不靠指纹认；Xcode 下载的依赖不算嵌着的仓库")
    func undecodableLsofDetachedPatchAndSourcePackages() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, _, real) = try remoteSetup(dir)
        let setup = try shell("""
        printf 'build/\\n' > .gitignore && git add . && git commit -qm ignore &&
        git worktree add -q -b spm ../wt-spm && mkdir -p ../wt-spm/build/SourcePackages/checkouts/Dep && git init -q ../wt-spm/build/SourcePackages/checkouts/Dep &&
        git worktree add -q -b det ../wt-det && (cd ../wt-det && echo det > det.txt && git add . && git commit -qm det) &&
        git merge -q --squash det && git commit -qm 'squash det' && echo later > det.txt && git commit -qam later &&
        (cd ../wt-det && git checkout -q --detach && git commit -q --amend -m only-here)
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let trees = ["spm", "det"].map { (name: String) -> Worktree in
            Worktree(repository: repo.resolvingSymlinksInPath().path, path: real("wt-" + name), branch: name,
                     isLocked: false, isMissing: false, size: 1, lastModified: .now)
        }
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: Self.testMessages, recentWindow: 0).write(to: script, atomically: true, encoding: .utf8)
        // lsof 的替身：前面有一条认不出的路径，后面才是真的在工作树里的进程。
        let bin = dir.root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/bash\nprintf 'n/bad\\xff\\xfe\\n'\necho 'n\(real("wt-spm"))'\n"
            .write(to: bin.appendingPathComponent("lsof"), atomically: true, encoding: .utf8)
        let busy = try shell("chmod +x bin/lsof && PATH=\"$PWD/bin:$PATH\" bash '\(script.path)'", in: dir.root).output
        #expect(busy.contains("wt-spm: INUSE"), "\(busy)")
        let output = try shell("bash '\(script.path)'", in: dir.root).output
        #expect(output.contains("wt-spm: REMOVED"), "\(output)")
        #expect(output.contains("wt-det: UNMERGED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-det") + "/det.txt"))
    }

    @Test("更新远程信息：不删本地标签；只跟踪 main 的仓库也认得出远程分支已经删了")
    func fetchIsIndependentOfUserConfig() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, _) = try remoteSetup(dir)
        let setup = try shell("""
        git config fetch.pruneTags true && git tag local-only && git config remote.origin.fetch '+refs/heads/main:refs/remotes/origin/main' &&
        git --git-dir=../origin.git branch -D pushed
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let output = try runPushedOnly(dir, trees)
        #expect(output.contains("wt-pushed: UNPUSHED"), "\(output)")
        #expect(try shell("git rev-parse --verify --quiet refs/tags/local-only", in: repo).status == 0)
    }

    /// 带远程的仓库：squash 合并的、没合并但推送了的、没合并也没推送的。
    private func remoteSetup(_ dir: TestDirectory) throws -> (repo: URL, trees: [Worktree], real: (String) -> String) {
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let setup = try shell("""
        git init -q --bare ../origin.git && git init -q -b main && git remote add origin ../origin.git &&
        echo a > a.txt && git add . && git commit -qm one && git push -q origin main &&
        git worktree add -q -b squashed ../wt-squashed && (cd ../wt-squashed && echo s > s.txt && git add . && git commit -qm s1 &&
          echo s2 >> s.txt && git commit -qam s2 && git push -q origin squashed) &&
        git merge -q --squash squashed && git commit -qm 'squash' && git push -q origin main &&
        git worktree add -q -b pushed ../wt-pushed && (cd ../wt-pushed && echo p > p.txt && git add . && git commit -qm p && git push -q origin pushed) &&
        git worktree add -q -b local ../wt-local && (cd ../wt-local && echo l > l.txt && git add . && git commit -qm l) &&
        git worktree add -q -b later ../wt-later && (cd ../wt-later && echo x > x.txt && git add . && git commit -qm x && git push -q origin later &&
          echo y > y.txt && git add . && git commit -qm y)
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let real = { (name: String) in dir.root.appendingPathComponent(name).resolvingSymlinksInPath().path }
        let trees = ["squashed", "pushed", "local", "later"].map { (name: String) -> Worktree in
            Worktree(repository: repo.resolvingSymlinksInPath().path, path: real("wt-" + name), branch: name,
                     isLocked: false, isMissing: false, size: 1, lastModified: .now)
        }
        return (repo, trees, real)
    }

    /// 记录文件里的行（制表符分隔）：时间、仓库、工作树、分支、完整提交、核对方式。
    private func logRows(_ home: URL) throws -> [[String]] {
        let url = home.appendingPathComponent(".tidy-mac-worktree-removals.log")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map { $0.components(separatedBy: "\t") }
    }

    @Test("移除后留下找回线索：输出里有分支的提交和 git branch 命令，记录文件每个移除一行；跳过的不记；重建分支能找回提交")
    func removalLeavesRestoreTrail() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, _) = try remoteSetup(dir)
        let home = dir.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let squashedTip = try shell("git rev-parse squashed", in: repo).output.trimmingCharacters(in: .whitespacesAndNewlines)
        let pushedTip = try shell("git rev-parse pushed", in: repo).output.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(squashedTip.count == 40 && pushedTip.count == 40)
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, includePushed: true, messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let result = try shell("HOME='\(home.path)' bash '\(script.path)'", in: dir.root)
        #expect(result.output.contains("RESTORE branch=squashed sha=\(squashedTip)"), "\(result.output)")
        #expect(result.output.contains("RESTORE branch=pushed sha=\(pushedTip)"), "\(result.output)")
        #expect(!result.output.contains("branch=local") && !result.output.contains("branch=later"))
        #expect(result.output.contains("LOGGED \(home.path)/.tidy-mac-worktree-removals.log"), "\(result.output)")
        // 提示在「完成」之前。
        let loggedAt = try #require(result.output.range(of: "LOGGED"))
        let doneAt = try #require(result.output.range(of: "DONE"))
        #expect(loggedAt.lowerBound < doneAt.lowerBound)
        let rows = try logRows(home)
        #expect(rows.count == 2, "\(rows)")
        #expect(rows.allSatisfy { $0.count == 6 })
        let bySha = Dictionary(uniqueKeysWithValues: rows.map { ($0[3], $0) })
        #expect(bySha["squashed"]?[4] == squashedTip && bySha["squashed"]?[5] == "squash")
        #expect(bySha["pushed"]?[4] == pushedTip && bySha["pushed"]?[5] == "pushed")
        #expect(bySha["pushed"]?[1].hasSuffix("/repo") == true)
        #expect(bySha["pushed"]?[2].hasSuffix("/wt-pushed") == true)
        // 分支确实没了，但提示里的命令能把它建回来。
        #expect(try shell("git rev-parse --verify --quiet refs/heads/pushed", in: repo).status != 0)
        #expect(try shell("git branch pushed \(pushedTip) && git rev-parse pushed", in: repo).output
            .trimmingCharacters(in: .whitespacesAndNewlines) == pushedTip)
    }

    @Test("没有移除任何工作树：不写记录文件，也不提记录")
    func noRemovalWritesNoLog() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (_, trees, _) = try remoteSetup(dir)
        let home = dir.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees.filter { $0.branch == "local" || $0.branch == "later" }, includePushed: true,
                                       messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let result = try shell("HOME='\(home.path)' bash '\(script.path)'", in: dir.root)
        #expect(result.output.contains("UNPUSHED") && !result.output.contains("LOGGED") && !result.output.contains("RESTORE"))
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".tidy-mac-worktree-removals.log").path))
    }

    @Test("记录文件写不进去（HOME 不可写）：清理照常完成，不报错、不提记录")
    func unwritableLogDoesNotBlockCleanup() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, real) = try remoteSetup(dir)
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees.filter { $0.branch == "squashed" }, messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let result = try shell("HOME='\(dir.root.path)/no-such-home' bash '\(script.path)'", in: dir.root)
        #expect(result.output.contains("wt-squashed: REMOVED"), "\(result.output)")
        #expect(result.output.contains("RESTORE branch=squashed"))
        #expect(!result.output.contains("LOGGED") && !result.output.contains("No such file"), "\(result.output)")
        #expect(!FileManager.default.fileExists(atPath: real("wt-squashed")))
        #expect(try shell("git rev-parse --verify --quiet refs/heads/squashed", in: repo).status != 0)
    }

    @Test("squash 合并的认得出：移除并删分支；没合并的默认照旧跳过")
    func squashMergedIsRemoved() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, real) = try remoteSetup(dir)
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let result = try shell("bash '\(script.path)'", in: dir.root)
        #expect(result.output.contains("FETCHING"))
        #expect(!result.output.contains("OFFLINE"), "\(result.output)")
        #expect(result.output.contains("wt-squashed: REMOVED"), "\(result.output)")
        #expect(result.output.contains("wt-pushed: UNMERGED"))
        #expect(result.output.contains("wt-local: UNMERGED"))
        #expect(!FileManager.default.fileExists(atPath: real("wt-squashed")))
        #expect(FileManager.default.fileExists(atPath: real("wt-pushed") + "/p.txt"))
        let branches = try shell("git branch --format='%(refname:short)'", in: repo).output.split(separator: "\n").map(String.init)
        #expect(!branches.contains("squashed"))
        #expect(branches.contains("pushed") && branches.contains("local"))
    }

    @Test("打开「已推送的也清理」：提交都在远程上的移除、删本地分支、远程分支保留；有没推送提交的跳过")
    func pushedIsRemovedWhenOptedIn() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, real) = try remoteSetup(dir)
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, includePushed: true, messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let result = try shell("bash '\(script.path)'", in: dir.root)
        #expect(result.output.contains("wt-squashed: REMOVED"), "\(result.output)")
        #expect(result.output.contains("wt-pushed: REMOVED_PUSHED"))
        #expect(result.output.contains("wt-local: UNPUSHED"))
        #expect(result.output.contains("wt-later: UNPUSHED"))
        #expect(!FileManager.default.fileExists(atPath: real("wt-pushed")))
        #expect(FileManager.default.fileExists(atPath: real("wt-local") + "/l.txt"))
        #expect(FileManager.default.fileExists(atPath: real("wt-later") + "/y.txt"))
        let branches = try shell("git branch --format='%(refname:short)'", in: repo).output.split(separator: "\n").map(String.init)
        #expect(!branches.contains("pushed"))
        #expect(branches.contains("local") && branches.contains("later"))
        let remote = try shell("git ls-remote --heads origin", in: repo).output
        #expect(remote.contains("refs/heads/pushed"))
    }

    /// 只跑「pushed」这一个工作树（已推送、没合并），打开「已推送的也清理」。
    private func runPushedOnly(_ dir: TestDirectory, _ trees: [Worktree]) throws -> String {
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees.filter { $0.branch == "pushed" }, includePushed: true,
                                       messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        return try shell("bash '\(script.path)'", in: dir.root).output
    }

    @Test("正常推送到 origin 并且更新成功：照旧移除，不报没能确认")
    func pushedToOriginVerifiedIsRemoved() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, real) = try remoteSetup(dir)
        let output = try runPushedOnly(dir, trees)
        #expect(output.contains("wt-pushed: REMOVED_PUSHED"), "\(output)")
        #expect(!output.contains("UNVERIFIED") && !output.contains("OFFLINE"), "\(output)")
        #expect(!FileManager.default.fileExists(atPath: real("wt-pushed")))
        #expect(try shell("git rev-parse --verify --quiet refs/heads/pushed", in: repo).status != 0)
    }

    @Test("提交只在别的远程（fork）上、origin 上的分支已经没了：不算已推送，工作树和分支都保留")
    func pushedOnlyToOtherRemoteIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, real) = try remoteSetup(dir)
        let setup = try shell("""
        git init -q --bare ../fork.git && git remote add fork ../fork.git && git push -q fork pushed &&
        git --git-dir=../origin.git branch -D pushed
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let before = try shell("git rev-parse pushed", in: repo).output.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = try runPushedOnly(dir, trees)
        #expect(output.contains("wt-pushed: UNPUSHED"), "\(output)")
        #expect(!output.contains("REMOVED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-pushed") + "/p.txt"))
        #expect(try shell("git rev-parse refs/heads/pushed", in: repo).output.trimmingCharacters(in: .whitespacesAndNewlines) == before)
    }

    @Test("origin 连不上、只剩本地缓存的 origin/分支：不信缓存，跳过并说明没能确认，工作树和分支都保留")
    func pushedWithUnreachableOriginIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, real) = try remoteSetup(dir)
        // 远程上的分支其实已经没了，本地缓存里还有 origin/pushed；再让 origin 连不上。
        let setup = try shell("""
        git --git-dir=../origin.git branch -D pushed && mv ../origin.git ../origin-gone.git &&
        git rev-parse --verify --quiet refs/remotes/origin/pushed
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let output = try runPushedOnly(dir, trees)
        #expect(output.contains("OFFLINE"), "\(output)")
        #expect(output.contains("wt-pushed: UNVERIFIED"), "\(output)")
        #expect(!output.contains("REMOVED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-pushed") + "/p.txt"))
        #expect(try shell("git rev-parse --verify --quiet refs/heads/pushed", in: repo).status == 0)
    }

    @Test("仓库没有 origin：没法确认，不移除")
    func pushedWithoutOriginIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, real) = try remoteSetup(dir)
        let setup = try shell("git remote rename origin upstream", in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let output = try runPushedOnly(dir, trees)
        #expect(output.contains("wt-pushed: UNVERIFIED"), "\(output)")
        #expect(!output.contains("REMOVED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-pushed") + "/p.txt"))
        #expect(try shell("git rev-parse --verify --quiet refs/heads/pushed", in: repo).status == 0)
    }

    // MARK: 正在使用、刚改过的工作树不删

    /// 一个已合并、干净的工作树（和主分支同一个提交，就是刚建好的那种）。
    private func freshRepo(_ dir: TestDirectory, worktrees names: [String]) throws -> URL {
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let adds = names.map { "git worktree add -q -b \($0) ../wt-\($0)" }.joined(separator: " && ")
        let setup = try shell("git init -q -b main && echo a > a.txt && git add . && git commit -qm one && " + adds, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        return repo
    }

    private func tree(_ repo: URL, _ path: String, branch: String) -> Worktree {
        Worktree(repository: repo.resolvingSymlinksInPath().path, path: path, branch: branch,
                 isLocked: false, isMissing: false, size: 1, lastModified: .now)
    }

    /// 把工作树里所有文件和文件夹本身的修改时间调到很久以前（像一个放了很久的工作树）。
    private func age(_ path: String) throws {
        try shell("find . -not -path './.git' -exec touch -h -t 202001010000 {} +", in: URL(fileURLWithPath: path))
    }

    @Test("脚本里：移除前先核对有没有程序在用、最近有没有改动；任何一项过不了或查不出来都跳过")
    func scriptTextGuardsBeforeRemove() throws {
        let script = WorktreeCleanupScript.make(
            [tree(URL(fileURLWithPath: "/r"), "/r/wt", branch: "b")], messages: Self.testMessages)
        let guardRange = try #require(script.range(of: "tidy_in_use \"$wt\""))
        let recentRange = try #require(script.range(of: "$M_RECENT"))
        let removeRange = try #require(script.range(of: "worktree remove \"$wt\""))
        #expect(guardRange.lowerBound < removeRange.lowerBound)
        #expect(recentRange.lowerBound < removeRange.lowerBound)
        #expect(script.contains("lsof"))
        #expect(script.contains("M_INUSE='INUSE'") && script.contains("M_RECENT='RECENT'"))
        #expect(script.contains("RECENT_SECONDS=86400"))
        #expect(WorktreeCleanupScript.make([tree(URL(fileURLWithPath: "/r"), "/r/wt", branch: "b")],
                                           messages: Self.testMessages, recentWindow: 0)
            .contains("RECENT_SECONDS=0"))
    }

    @Test("刚建好的工作树（和主分支同一个提交）：一天内有文件改动，跳过；放了一天以上的才移除")
    func recentWorktreeIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = try freshRepo(dir, worktrees: ["fresh", "old"])
        let real = { (name: String) in dir.root.appendingPathComponent(name).resolvingSymlinksInPath().path }
        try age(real("wt-old"))
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make([tree(repo, real("wt-fresh"), branch: "fresh"), tree(repo, real("wt-old"), branch: "old")],
                                       messages: Self.testMessages)
            .write(to: script, atomically: true, encoding: .utf8)
        let result = try shell("bash '\(script.path)'", in: dir.root)
        #expect(result.output.contains("wt-fresh: RECENT"), "\(result.output)")
        #expect(result.output.contains("wt-old: REMOVED"), "\(result.output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-fresh") + "/a.txt"))
        #expect(!FileManager.default.fileExists(atPath: real("wt-old")))
        let branches = try shell("git branch --format='%(refname:short)'", in: repo).output
        #expect(branches.contains("fresh") && !branches.contains("old"))
    }

    @Test("放了很久的工作树里只要有一个文件刚改过（已跟踪的或没被忽略的未跟踪文件），就跳过")
    func recentFileInsideKeepsOldWorktree() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = try freshRepo(dir, worktrees: ["tracked", "idle"])
        let real = { (name: String) in dir.root.appendingPathComponent(name).resolvingSymlinksInPath().path }
        try age(real("wt-tracked")); try age(real("wt-idle"))
        // 已跟踪的文件被碰了一下，内容没变（git status 仍然干净）。
        try shell("touch a.txt", in: URL(fileURLWithPath: real("wt-tracked")))
        #expect(try shell("git status --porcelain", in: URL(fileURLWithPath: real("wt-tracked"))).output.isEmpty)
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make([tree(repo, real("wt-tracked"), branch: "tracked"), tree(repo, real("wt-idle"), branch: "idle")],
                                       messages: Self.testMessages)
            .write(to: script, atomically: true, encoding: .utf8)
        let result = try shell("bash '\(script.path)'", in: dir.root)
        #expect(result.output.contains("wt-tracked: RECENT"), "\(result.output)")
        #expect(result.output.contains("wt-idle: REMOVED"), "\(result.output)")
    }

    @Test("有进程的当前目录在工作树里（包括子文件夹）：跳过；没有的照样移除")
    func worktreeWithRunningProcessIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = try freshRepo(dir, worktrees: ["held", "heldsub", "free"])
        try shell("mkdir -p ../wt-heldsub/deep", in: repo)
        // 不解析符号链接的路径（/var 与 /private/var）也要认得出来。
        let held = dir.root.appendingPathComponent("wt-held").path
        let heldSub = dir.root.appendingPathComponent("wt-heldsub").path
        let free = dir.root.appendingPathComponent("wt-free").resolvingSymlinksInPath().path

        func hold(_ path: String) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["120"]
            process.currentDirectoryURL = URL(fileURLWithPath: path)
            try process.run()
            return process
        }
        let sleeper = try hold(held)
        let sleeperSub = try hold(heldSub + "/deep")
        defer { sleeper.terminate(); sleeperSub.terminate() }

        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make([tree(repo, held, branch: "held"), tree(repo, heldSub, branch: "heldsub"),
                                        tree(repo, free, branch: "free")],
                                       messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let result = try shell("bash '\(script.path)'", in: dir.root)
        #expect(result.output.contains("wt-held: INUSE"), "\(result.output)")
        #expect(result.output.contains("wt-heldsub: INUSE"), "\(result.output)")
        #expect(result.output.contains("wt-free: REMOVED"), "\(result.output)")
        #expect(FileManager.default.fileExists(atPath: held + "/a.txt"))
        #expect(FileManager.default.fileExists(atPath: heldSub + "/a.txt"))
        #expect(!FileManager.default.fileExists(atPath: free))
        let branches = try shell("git branch --format='%(refname:short)'", in: repo).output
        #expect(branches.contains("held") && !branches.contains("free"))

        // 进程退出后，同一个工作树就可以移除了。
        sleeper.terminate(); sleeper.waitUntilExit()
        sleeperSub.terminate(); sleeperSub.waitUntilExit()
        let again = try shell("bash '\(script.path)'", in: dir.root)
        #expect(again.output.contains("wt-held: REMOVED"), "\(again.output)")
        #expect(!FileManager.default.fileExists(atPath: held))
    }

    @Test("界面：一天内改动过的工作树不能选，并写明原因；放久了的、不在了的登记可以选；锁住的不能选")
    func recentWorktreesAreNotSelectable() {
        let now = Date()
        func make(_ ago: TimeInterval, locked: Bool = false, missing: Bool = false) -> Worktree {
            Worktree(repository: "/r/app", path: "/r/wt", branch: "b", isLocked: locked, isMissing: missing,
                     size: 1, lastModified: now.addingTimeInterval(-ago))
        }
        #expect(!WorktreesView.isSelectable(make(60), now: now))
        #expect(!WorktreesView.isSelectable(make(86_400 - 5), now: now))
        #expect(WorktreesView.isSelectable(make(86_400 + 5), now: now))
        #expect(!WorktreesView.isSelectable(make(86_400 * 30, locked: true), now: now))
        #expect(WorktreesView.isSelectable(make(60, missing: true), now: now))
        #expect(WorktreesView.detail(make(60), now: now).contains("不能选"))
        #expect(!WorktreesView.detail(make(86_400 * 3), now: now).contains("不能选"))
        #expect(WorktreesView.recentWindow == WorktreeCleanupScript.recentWindow)
    }

    @Test("「勾选一天没改过的」不勾在个人文件夹外、读不到最近改动的工作树；它们仍可手动勾选")
    @MainActor func bulkSelectSkipsUnknownWorktrees() {
        let now = Date()
        let old = now.addingTimeInterval(-3 * 86_400)
        let inside = Worktree(repository: "/r/app", path: "/r/wt-old", branch: "b", isLocked: false,
                              isMissing: false, size: 1_024, lastModified: old)
        let outside = Worktree(repository: "/r/app", path: "/private/tmp/wt-live", branch: "b", isLocked: false,
                               isMissing: false, size: 0, lastModified: now, isOutsideHome: true)
        let gone = Worktree(repository: "/r/app", path: "/r/wt-gone", branch: nil, isLocked: false,
                            isMissing: true, size: 0, lastModified: old)
        // 读不到最近改动不等于「一天没改过」：在个人文件夹外的那个不能批量勾上。
        #expect(WorktreesView.bulkSelectableIDs([inside, outside, gone]) == Set([inside.id, gone.id]))
        // 单独勾选照旧可以（终端脚本会再核对）。
        #expect(WorktreesView.isSelectable(outside, now: now))
    }

    @Test("自动重查后勾选保留：还在列表里的留着，已经不在了的去掉")
    func rescanKeepsStillSelectableTicks() {
        let kept = RescanSelectionPolicy.selectionAfterRescan(["a", "b", "gone"], selectable: ["a", "b", "c"])
        #expect(kept == Set(["a", "b"]))
        #expect(RescanSelectionPolicy.selectionAfterRescan([], selectable: ["a"]) == [])
    }

    private struct TickItem { let id: String; let version: FileVersion }

    private func tickItem(_ id: String, size: Int64 = 1, modified: Date = Date(timeIntervalSince1970: 100)) -> TickItem {
        TickItem(id: id, version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: size,
                                              modifiedAt: modified, statusChangedAt: modified))
    }

    @Test("重新扫描后：用户勾的留着，文件被改过的、已经不在列表里的去掉")
    func rescanKeepsUnchangedTicks() {
        let previous = [tickItem("a"), tickItem("b"), tickItem("c")]
        // b 变大了（扫描后被改过），c 不见了。
        let current = [tickItem("a"), tickItem("b", size: 9), tickItem("d")]
        let kept = RescanSelectionPolicy.selectionAfterRescan(["a", "b", "c", "gone"], previous: previous, current: current,
                                                             id: \.id, version: \.version)
        #expect(kept == ["a"])
    }

    @Test("「去处理」带来的那一项：进页面时还没有结果就先记着，第一次结果出来后补勾一次；用户动过勾选就作废")
    func focusPendingAppliesOnce() {
        var pending = CleanupFocusPending()
        pending.request("x")
        // 第一次结果里能选：勾上，然后清掉，不会在后续重查时又把用户取消的勾回来。
        #expect(pending.consume(selectable: ["x", "y"]) == "x")
        #expect(pending.consume(selectable: ["x", "y"]) == nil)

        // 第一次结果里还不能选：不勾，也不留着。
        pending.request("z")
        #expect(pending.consume(selectable: ["x"]) == nil)
        #expect(pending.consume(selectable: ["x", "z"]) == nil)

        // 用户中途动过勾选：作废。
        pending.request("x")
        pending.cancel()
        #expect(pending.consume(selectable: ["x"]) == nil)
    }

    @Test("确认时正在检查：说清楚什么都没动，请稍后再试")
    func busyNoticeText() {
        #expect(CleanupBusyNotice.text.contains("正在检查"))
        #expect(CleanupBusyNotice.text.contains("没有动任何东西"))
    }

    @Test("工作树显示名：按 Codex、Claude、Antigravity scratch 和普通目录区分；分离头指针给出提示和短提交")
    @MainActor func worktreeDisplayNameAndDetachedDetail() {
        #expect(Worktree.displayName(forPath: "/Users/x/.codex/worktrees/workers-cards/Conveyor") == "workers-cards")
        #expect(Worktree.displayName(forPath: "/Users/x/Documents/GitHub/tcf-canada/.claude/worktrees/vigorous-mestorf-0eecc7") == "vigorous-mestorf-0eecc7")
        #expect(Worktree.displayName(forPath: "/Users/x/.gemini/antigravity/brain/12345678-abcd-ef01-2345-6789abcdef01/scratch/wt") == "12345678/wt")
        #expect(Worktree.displayName(forPath: "/Users/x/worktrees/feature-a") == "feature-a")

        let now = Date()
        let old = now.addingTimeInterval(-3 * 86_400)
        let detachedWithSHA = Worktree(repository: "/r/Conveyor", path: "/r/wt-a", branch: nil, isLocked: false,
                                       isMissing: false, size: 1, lastModified: old, headSHA: "abcdef1234567890")
        let detachedNoSHA = Worktree(repository: "/r/Conveyor", path: "/r/wt-b", branch: nil, isLocked: false,
                                     isMissing: false, size: 1, lastModified: now, headSHA: nil)
        let detailWithSHA = WorktreesView.detail(detachedWithSHA, now: now)
        #expect(detailWithSHA.contains("分离头指针") && detailWithSHA.contains("abcdef1"), "\(detailWithSHA)")
        let detailNoSHA = WorktreesView.detail(detachedNoSHA, now: now)
        #expect(detailNoSHA.contains("分离头指针") && detailNoSHA.contains("不能选"), "\(detailNoSHA)")
    }

    @Test("连不上远程：说一声；已合并的照样用本地记录核对，「已推送」没法确认的一律不移除")
    func offlineFallsBack() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, trees, real) = try remoteSetup(dir)
        try shell("git remote set-url origin ../nowhere.git", in: repo)
        let home = dir.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, includePushed: true, messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let result = try shell("HOME='\(home.path)' bash '\(script.path)'", in: dir.root)
        #expect(result.output.contains("repo: OFFLINE"), "\(result.output)")
        #expect(result.output.contains("wt-squashed: REMOVED"), "\(result.output)")
        #expect(result.output.contains("wt-pushed: UNVERIFIED"), "\(result.output)")
        #expect(result.output.contains("wt-local: UNVERIFIED"), "\(result.output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-pushed") + "/p.txt"))
        #expect(try shell("git rev-parse --verify --quiet refs/heads/pushed", in: repo).status == 0)
    }

    @Test("已推送的提示：本地分支和 origin 同名分支一致（单独的引用文件或 packed-refs）")
    func pushedHint() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (repo, _, _) = try remoteSetup(dir)
        #expect(WorktreeScanner.isPushed(branch: "pushed", repository: repo))
        #expect(!WorktreeScanner.isPushed(branch: "local", repository: repo))
        #expect(!WorktreeScanner.isPushed(branch: "later", repository: repo))
        #expect(!WorktreeScanner.isPushed(branch: nil, repository: repo))
        try shell("git pack-refs --all", in: repo)
        #expect(WorktreeScanner.isPushed(branch: "pushed", repository: repo))
        #expect(!WorktreeScanner.isPushed(branch: "local", repository: repo))
    }

    /// 真实仓库 + 三个工作树：alive（完好）、hollow（文件删光、空目录树还在）、keeps（没了 .git，但还剩一个文件）。
    private func hollowSetup(_ dir: TestDirectory) throws -> (home: URL, repo: URL) {
        let home = dir.root
        let repo = home.appendingPathComponent("Documents/GitHub/repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let setup = try shell("""
        git init -q -b main && echo a > a.txt && git add . && git commit -qm one &&
        mkdir -p ../../../wts &&
        git worktree add -q -b alive ../../../wts/alive &&
        git worktree add -q -b hollow ../../../wts/hollow &&
        git worktree add -q -b keeps ../../../wts/keeps &&
        for w in hollow keeps; do
          mkdir -p ../../../wts/$w/deep/er/still ../../../wts/$w/other/empty &&
          echo x > ../../../wts/$w/deep/er/f.txt && ln -s a.txt ../../../wts/$w/link
        done &&
        rm ../../../wts/hollow/.git ../../../wts/keeps/.git &&
        find ../../../wts/hollow -type f -delete && find ../../../wts/hollow -type l -delete &&
        find ../../../wts/keeps -type f ! -name f.txt -delete && find ../../../wts/keeps -type l -delete
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        return (home, repo)
    }

    private static let hollowMessages = WorktreeCleanupScript.Messages(
        removed: "REMOVED", dirty: "DIRTY", unmerged: "UNMERGED", failed: "FAILED", pruned: "P", done: "DONE",
        hollowDone: "HOLLOW_DONE", hollowSkipped: "HOLLOW_SKIPPED",
        hollowHasFiles: "HAS_FILES", hollowUnreachable: "UNREACHABLE", recordBusy: "RECORD_BUSY", locked: "LOCKED",
        branchLeft: "BRANCH_LEFT {branch}", partial: "PARTIAL",
        unmounted: "UNMOUNTED")

    /// 把工作树按路径取出来，生成脚本并运行，返回输出。
    private func runScript(_ dir: TestDirectory, _ trees: [Worktree]) throws -> String {
        let scriptURL = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, messages: Self.hollowMessages).write(to: scriptURL, atomically: true, encoding: .utf8)
        return try shell("bash '\(scriptURL.path)'", in: dir.root).output
    }

    @Test("空壳：文件夹在、.git 没了、里面没有文件才是空壳；有文件的、完好的、文件夹不在的都不是")
    func classifiesHollowWorktrees() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try hollowSetup(dir)
        try shell("mv ../../../wts/alive ../../../wts/moved && git worktree add -q -b gone ../../../wts/gone && rm -rf ../../../wts/gone", in: repo)
        let found = WorktreeScanner().scan(home: home)
        let byName = Dictionary(uniqueKeysWithValues: found.map { ($0.name, $0) })
        #expect(byName["hollow"]?.isHollow == true && byName["hollow"]?.isMissing == false)
        // 没了 .git 但还有真实文件：不是空壳，不能当成「只剩空文件夹」。
        #expect(byName["keeps"]?.isHollow == false && byName["keeps"]?.isMissing == false)
        #expect(byName["gone"]?.isMissing == true && byName["gone"]?.isHollow == false)
        // 被挪走的完好工作树：文件夹不在（isMissing），不是空壳。
        #expect(byName["alive"]?.isMissing == true && byName["alive"]?.isHollow == false)
        try shell("mv ../../../wts/moved ../../../wts/alive", in: repo)
        let again = Dictionary(uniqueKeysWithValues: WorktreeScanner().scan(home: home).map { ($0.name, $0) })
        #expect(again["alive"]?.isHollow == false && again["alive"]?.isMissing == false)
    }

    @Test("holdsNoFiles：只有目录才算；文件、符号链接、读不到都算有")
    func holdsNoFilesRules() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let fm = FileManager.default
        let empty = dir.root.appendingPathComponent("empty")
        try fm.createDirectory(at: empty.appendingPathComponent("a/b/c"), withIntermediateDirectories: true)
        #expect(WorktreeScanner.holdsNoFiles(empty))
        let link = dir.root.appendingPathComponent("link")
        try fm.createDirectory(at: link.appendingPathComponent("a"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: link.appendingPathComponent("a/l").path, withDestinationPath: "/nonexistent")
        #expect(!WorktreeScanner.holdsNoFiles(link))
        let file = dir.root.appendingPathComponent("file")
        try fm.createDirectory(at: file.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file.appendingPathComponent("a/b/f"))
        #expect(!WorktreeScanner.holdsNoFiles(file))
        #expect(!WorktreeScanner.holdsNoFiles(empty, budget: 2))   // 超出预算：当作有，宁可少做
        #expect(!WorktreeScanner.holdsNoFiles(dir.root.appendingPathComponent("nope")))
    }

    @Test("空壳的清理脚本：清掉失效登记并删空目录树，分支保留；有文件的不动登记也不动文件；不运行 status")
    func scriptCleansHollowWorktrees() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try hollowSetup(dir)
        let found = WorktreeScanner().scan(home: home)
        let hollow = found.filter { $0.isHollow }
        #expect(Set(hollow.map(\.name)) == ["hollow"])
        let alive = try #require(found.first { $0.name == "alive" })
        let keeps = try #require(found.first { $0.name == "keeps" })
        // 完好的、有文件的被错当成空壳传进来：脚本自己再核对一遍，什么都不做。
        func forced(_ tree: Worktree) -> Worktree {
            Worktree(repository: tree.repository, path: tree.path, branch: tree.branch, isLocked: false,
                     isMissing: false, size: 1, lastModified: .now, isHollow: true)
        }
        let script = WorktreeCleanupScript.make(hollow + [forced(alive), forced(keeps)], messages: Self.hollowMessages)
        #expect(!script.contains("tidy_clean '") && !script.contains("tidy_fetch '/"))
        let wts = dir.root.appendingPathComponent("wts").resolvingSymlinksInPath().path
        let output = try runScript(dir, hollow + [forced(alive), forced(keeps)])
        #expect(output.contains("wts/hollow: HOLLOW_DONE"), "\(output)")
        #expect(output.contains("wts/keeps: HAS_FILES") && output.contains("wts/alive: FAILED"), "\(output)")
        // keeps 也是失效登记，但没通过核对：它的 index、HEAD 原样还在。
        #expect(FileManager.default.fileExists(atPath: repo.path + "/.git/worktrees/keeps/HEAD"))
        // 空目录树整个删掉；有文件的原样保留（文件和它的目录都在）。
        #expect(!FileManager.default.fileExists(atPath: wts + "/hollow"))
        #expect(FileManager.default.fileExists(atPath: wts + "/keeps/deep/er/f.txt"))
        #expect(FileManager.default.fileExists(atPath: wts + "/alive/.git"))
        // 失效的登记清掉了；完好的、有文件的登记都还在；分支都还在。
        let list = try shell("git worktree list --porcelain", in: repo).output
        #expect(!list.contains("wts/hollow") && list.contains("wts/keeps") && list.contains("wts/alive"))
        let branches = try shell("git branch --format='%(refname:short)'", in: repo).output
        #expect(branches.contains("hollow") && branches.contains("keeps") && branches.contains("alive"))
    }

    @Test("空壳：git 没把它列为失效登记时不清登记、不删文件夹")
    func hollowNotPrunableIsLeftAlone() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        // 一个根本没登记过的空文件夹。
        try FileManager.default.createDirectory(at: dir.root.appendingPathComponent("stranger/sub"), withIntermediateDirectories: true)
        try shell("git init -q -b main && echo a > a.txt && git add . && git commit -qm one", in: repo)
        let path = dir.root.appendingPathComponent("stranger").resolvingSymlinksInPath().path
        let tree = Worktree(repository: repo.resolvingSymlinksInPath().path, path: path, branch: nil, isLocked: false,
                            isMissing: false, size: 0, lastModified: .now, isHollow: true)
        let output = try runScript(dir, [tree])
        #expect(output.contains("stranger: HOLLOW_SKIPPED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: path + "/sub"))
    }

    /// 沙盒里的应用读不到授权文件夹外的路径（/private/tmp 等），scan 认不出那里的空壳，行会是 isHollow=false。
    private func unflagged(_ tree: Worktree) -> Worktree {
        Worktree(repository: tree.repository, path: tree.path, branch: tree.branch, isLocked: false,
                 isMissing: false, size: 0, lastModified: .now, isHollow: false)
    }

    @Test("应用没认出的空壳（isHollow=false）：脚本自己分流，清掉失效登记并删空目录树，分支保留")
    func scriptCleansUnflaggedHollowShell() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try hollowSetup(dir)
        // 去掉另一个失效登记（keeps），仓库里只剩 hollow 这一个。
        try shell("rm -rf .git/worktrees/keeps ../../../wts/keeps", in: repo)
        let found = WorktreeScanner().scan(home: home)
        let hollow = unflagged(try #require(found.first { $0.name == "hollow" }))
        let alive = try #require(found.first { $0.name == "alive" })
        #expect(!hollow.isHollow && !hollow.isMissing)
        let wts = dir.root.appendingPathComponent("wts").resolvingSymlinksInPath().path
        let output = try runScript(dir, [hollow, alive])
        #expect(output.contains("wts/hollow: HOLLOW_DONE"), "\(output)")
        #expect(!output.contains("wts/hollow: FAILED"), "\(output)")
        #expect(!FileManager.default.fileExists(atPath: wts + "/hollow"))
        let list = try shell("git worktree list --porcelain", in: repo).output
        #expect(!list.contains("wts/hollow") && list.contains("wts/alive"))
        #expect(try shell("git branch --format='%(refname:short)'", in: repo).output.contains("hollow"))
        #expect(FileManager.default.fileExists(atPath: wts + "/alive/.git"))
    }

    @Test("应用没认出的空壳：文件夹里还有文件时不动登记也不动文件")
    func unflaggedShellWithLeftoverFileIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try hollowSetup(dir)
        let keeps = unflagged(try #require(WorktreeScanner().scan(home: home).first { $0.name == "keeps" }))
        let wts = dir.root.appendingPathComponent("wts").resolvingSymlinksInPath().path
        let output = try runScript(dir, [keeps])
        #expect(output.contains("wts/keeps: HAS_FILES"), "\(output)")
        #expect(!output.contains("wts/keeps: FAILED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: wts + "/keeps/deep/er/f.txt"))
        #expect(FileManager.default.fileExists(atPath: repo.path + "/.git/worktrees/keeps/HEAD"))
        #expect(FileManager.default.fileExists(atPath: wts + "/hollow/deep/er"))
    }

    @Test("应用没认出的空壳：git 没把它列为失效登记时 SKIPPED，不清登记、不删文件夹")
    func unflaggedNonPrunableFolderIsSkipped() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.root.appendingPathComponent("stranger/sub"), withIntermediateDirectories: true)
        try shell("git init -q -b main && echo a > a.txt && git add . && git commit -qm one", in: repo)
        let path = dir.root.appendingPathComponent("stranger").resolvingSymlinksInPath().path
        let tree = Worktree(repository: repo.resolvingSymlinksInPath().path, path: path, branch: nil, isLocked: false,
                            isMissing: false, size: 0, lastModified: .now, isHollow: false)
        let output = try runScript(dir, [tree])
        #expect(output.contains("stranger: HOLLOW_SKIPPED"), "\(output)")
        #expect(!output.contains("stranger: FAILED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: path + "/sub"))
    }

    /// 仓库 + 三个空壳：det-lost（游离 HEAD，有只在登记目录里的提交）、det-safe（游离 HEAD，提交在 main 上）、
    /// onbranch（停在分支上）。
    private func detachedSetup(_ dir: TestDirectory) throws -> (home: URL, repo: URL) {
        let home = dir.root
        let repo = home.appendingPathComponent("Documents/GitHub/repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let setup = try shell("""
        git init -q -b main && echo a > a.txt && git add . && git commit -qm one &&
        mkdir -p ../../../wts &&
        git worktree add -q --detach ../../../wts/det-lost &&
        git worktree add -q --detach ../../../wts/det-safe &&
        git worktree add -q -b onbranch ../../../wts/onbranch &&
        git -C ../../../wts/det-lost commit -q --allow-empty -m lost1 &&
        git -C ../../../wts/det-lost commit -q --allow-empty -m lost2 &&
        for w in det-lost det-safe onbranch; do
          mkdir -p ../../../wts/$w/deep/er && rm ../../../wts/$w/.git && rm ../../../wts/$w/a.txt
        done
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        return (home, repo)
    }

    @Test("空壳：游离 HEAD 的提交不在任何分支、远程、标签上时不清登记；在分支上的照常清")
    func hollowWithUnreachableHeadIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try detachedSetup(dir)
        let found = WorktreeScanner().scan(home: home)
        let hollow = found.filter { $0.isHollow }
        #expect(Set(hollow.map(\.name)) == ["det-lost", "det-safe", "onbranch"], "\(found.map(\.name))")
        // 只选 det-lost：提交会丢，什么都不动。
        let lost = try #require(hollow.first { $0.name == "det-lost" })
        let first = try runScript(dir, [lost])
        let wts = dir.root.appendingPathComponent("wts").resolvingSymlinksInPath().path
        #expect(first.contains("wts/det-lost: UNREACHABLE"), "\(first)")
        #expect(FileManager.default.fileExists(atPath: wts + "/det-lost/deep/er"))
        #expect(FileManager.default.fileExists(atPath: repo.path + "/.git/worktrees/det-lost/HEAD"))
        #expect(try shell("git worktree list --porcelain", in: repo).output.contains("wts/det-lost"))
        // 三个一起选：只跳过 det-lost，另外两个照常清，互不影响。
        let all = try runScript(dir, hollow)
        #expect(all.contains("wts/det-lost: UNREACHABLE"), "\(all)")
        #expect(all.contains("wts/det-safe: HOLLOW_DONE") && all.contains("wts/onbranch: HOLLOW_DONE"), "\(all)")
        #expect(!FileManager.default.fileExists(atPath: repo.path + "/.git/worktrees/det-safe"))
        #expect(FileManager.default.fileExists(atPath: repo.path + "/.git/worktrees/det-lost/HEAD"))
    }

    @Test("空壳：提交在分支上的游离 HEAD 照常清，分支保留")
    func hollowWithReachableHeadIsCleaned() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try detachedSetup(dir)
        // 把提交丢失的那个还原成完好的，另外两个就是仓库里仅有的失效登记。
        try shell("rm -rf .git/worktrees/det-lost ../../../wts/det-lost; git worktree list", in: repo)
        let hollow = WorktreeScanner().scan(home: home).filter { $0.isHollow }
        #expect(Set(hollow.map(\.name)) == ["det-safe", "onbranch"])
        let output = try runScript(dir, hollow)
        #expect(output.contains("wts/det-safe: HOLLOW_DONE") && output.contains("wts/onbranch: HOLLOW_DONE"), "\(output)")
        let wts = dir.root.appendingPathComponent("wts").resolvingSymlinksInPath().path
        #expect(!FileManager.default.fileExists(atPath: wts + "/det-safe") && !FileManager.default.fileExists(atPath: wts + "/onbranch"))
        let list = try shell("git worktree list --porcelain", in: repo).output
        #expect(!list.contains("wts/"))
        #expect(try shell("git branch --format='%(refname:short)'", in: repo).output.contains("onbranch"))
    }

    @Test("空壳：仓库里有没选中的失效登记（比如外接盘没挂载）时，只清选中的，别的登记不动")
    func hollowLeavesOtherStaleRecordsAlone() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try hollowSetup(dir)
        // 一个没选中的、文件夹暂时不在的完好工作树（像是挂载点不在了）。
        try shell("mv ../../../wts/alive ../../../wts/unmounted", in: repo)
        let found = WorktreeScanner().scan(home: home)
        let hollow = try #require(found.first { $0.name == "hollow" })
        #expect(found.first { $0.name == "alive" }?.isMissing == true)
        let output = try runScript(dir, [hollow])
        #expect(output.contains("wts/hollow: HOLLOW_DONE"), "\(output)")
        let wts = dir.root.appendingPathComponent("wts").resolvingSymlinksInPath().path
        #expect(!FileManager.default.fileExists(atPath: wts + "/hollow"))
        // 没选中的那个登记原样还在，挂回来就能用。
        #expect(FileManager.default.fileExists(atPath: repo.path + "/.git/worktrees/alive/HEAD"))
        try shell("mv ../../../wts/unmounted ../../../wts/alive", in: repo)
        #expect(try shell("git -C ../../../wts/alive status --porcelain", in: repo).status == 0)
    }

    @Test("「文件夹已经不在」和空壳同时选：逐个清，没通过核对的、没选中的登记都不动")
    func hollowTogetherWithMissingRow() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try detachedSetup(dir)
        try shell("git worktree add -q -b gone ../../../wts/gone && rm -rf ../../../wts/gone", in: repo)
        let found = WorktreeScanner().scan(home: home)
        let gone = try #require(found.first { $0.name == "gone" && $0.isMissing })
        let lost = try #require(found.first { $0.name == "det-lost" })
        let safe = try #require(found.first { $0.name == "det-safe" })
        try shell("git worktree add -q -b other ../../../wts/other && rm -rf ../../../wts/other", in: repo)
        let output = try runScript(dir, [gone, lost, safe])
        #expect(output.contains("wts/gone: P") && output.contains("wts/det-safe: HOLLOW_DONE"), "\(output)")
        #expect(output.contains("wts/det-lost: UNREACHABLE"), "\(output)")
        let records = repo.path + "/.git/worktrees/"
        #expect(!FileManager.default.fileExists(atPath: records + "gone"))
        #expect(FileManager.default.fileExists(atPath: records + "det-lost/HEAD"))
        // 没选中的失效登记（可能在没挂载的盘上）还在。
        #expect(FileManager.default.fileExists(atPath: records + "other/HEAD"))
        #expect(try shell("git branch --format='%(refname:short)'", in: repo).output.contains("gone"))
    }

    @Test("「文件夹已经不在」：提交只在登记里的不清；确认后文件夹又回来了的不动")
    func missingRecordIsRecheckedBeforeDropping() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try detachedSetup(dir)
        try shell("rm -rf ../../../wts/det-lost && git worktree add -q -b back ../../../wts/back && mv ../../../wts/back ../../../wts/away", in: repo)
        let found = WorktreeScanner().scan(home: home)
        let lost = try #require(found.first { $0.name == "det-lost" && $0.isMissing })
        let back = try #require(found.first { $0.name == "back" && $0.isMissing })
        try shell("mv ../../../wts/away ../../../wts/back", in: repo)
        let output = try runScript(dir, [lost, back])
        #expect(output.contains("wts/det-lost: UNREACHABLE") && output.contains("wts/back: HOLLOW_SKIPPED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: repo.path + "/.git/worktrees/det-lost/HEAD"))
        #expect(FileManager.default.fileExists(atPath: dir.root.path + "/wts/back/a.txt"))
    }

    @Test("「文件夹已经不在」：登记里还有暂存内容的不清（可能只是搬走了）；所在的磁盘没连接的不清")
    func missingRecordWithStagedWorkOrUnmountedVolumeIsKept() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (home, repo) = try detachedSetup(dir)
        let setup = try shell("""
        git worktree add -q -b staged ../../../wts/staged && (cd ../../../wts/staged && echo new > n.txt && git add n.txt) && mv ../../../wts/staged ../../../wts/moved &&
        git worktree add -q -b disk ../../../wts/disk && rm -rf ../../../wts/disk && echo /Volumes/TidyMacNoSuchDisk/wt/.git > .git/worktrees/disk/gitdir
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let staged = try #require(WorktreeScanner().scan(home: home).first { $0.name == "staged" && $0.isMissing })
        let disk = Worktree(repository: staged.repository, path: "/Volumes/TidyMacNoSuchDisk/wt", branch: "disk", isLocked: false,
                            isMissing: true, size: 0, lastModified: .distantPast)
        let output = try runScript(dir, [staged, disk])
        #expect(output.contains("wts/staged: RECORD_BUSY") && output.contains("TidyMacNoSuchDisk/wt: UNMOUNTED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: repo.path + "/.git/worktrees/staged/index"))
        #expect(FileManager.default.fileExists(atPath: repo.path + "/.git/worktrees/disk/HEAD"))
    }

    private final class DirectoryListRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []

        func record(_ path: String) {
            lock.withLock { storage.append(path) }
        }

        var paths: [String] {
            lock.withLock { storage }
        }
    }

    @Test("仓库查找：取消 N 个目录后立刻停下，不继续遍历剩下的目录")
    func repositoryDiscoveryStopsWhenCancelledAfterNDirectories() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        for index in 0..<8 {
            try FileManager.default.createDirectory(
                at: home.root.appendingPathComponent("d\(index)/sub", isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let recorder = DirectoryListRecorder()
        var scanner = WorktreeScanner()
        scanner.listDirectory = { url in
            recorder.record(url.standardizedFileURL.path)
            return try? FileManager.default.contentsOfDirectory(atPath: url.path)
        }
        var checks = 0
        _ = scanner.repositories(home: home.root, isCancelled: {
            checks += 1
            return checks > 3
        })
        #expect(recorder.paths.count == 3, "\(recorder.paths)")
        #expect(checks == 4)
    }

    @Test("仓库查找：没权限读的顶层文件夹要报出来，空文件夹、不存在的都不报")
    func repositoryDiscoveryReportsUnreadableTopLevelFolders() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try FileManager.default.createDirectory(at: home.root.appendingPathComponent("Documents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.root.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        // 沙盒里拒绝访问「文稿」时列举会失败（这里用不可读的权限模拟）。
        let locked = home.root.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked.appendingPathComponent("repo/.git"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        let discovery = WorktreeScanner().discoverRepositories(home: home.root)
        #expect(discovery.unreadableFolders == ["Locked"], "\(discovery.unreadableFolders)")
        #expect(discovery.repositories.isEmpty)
        // 旧的调用方式照旧只给仓库列表。
        #expect(WorktreeScanner().repositories(home: home.root).isEmpty)
    }

    @Test("没权限读时工作树页不显示「没有找到工作树」，而是说明哪个文件夹没读到")
    @MainActor
    func unreadableFoldersAreExplained() throws {
        let folders = ["Documents"]
        let text = try #require(UnreadableFoldersNotice.text(folders))
        #expect(text.contains("~/Documents") && text.contains("没有权限") && text.contains("系统设置"))
        #expect(UnreadableFoldersNotice.text([]) == nil)
        // 空列表的状态：没权限读时不能显示「没有找到」，真的没有时才显示。
        #expect(UnreadableFoldersNotice.emptyState(folders) == .unreadable(text))
        #expect(UnreadableFoldersNotice.emptyState([]) == .nothingFound)
        // 两个文件夹时都要点名。
        let both = try #require(UnreadableFoldersNotice.text(["Documents", "Desktop"]))
        #expect(both.contains("~/Documents") && both.contains("~/Desktop"))
    }

    @Test("仓库查找：仓库里嵌着的仓库也要找到（外层文件夹随手 git init 过）")
    func repositoryDiscoveryFindsNestedRepositories() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let app = home.root.appendingPathComponent("app", isDirectory: true)
        let nested = app.appendingPathComponent("src/nested", isDirectory: true)
        let extra = app.appendingPathComponent(".claude/worktrees/extra", isDirectory: true)
        for repo in [app, nested, extra] {
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git", isDirectory: true),
                                                    withIntermediateDirectories: true)
        }
        let recorder = DirectoryListRecorder()
        var scanner = WorktreeScanner()
        scanner.listDirectory = { url in
            recorder.record(url.standardizedFileURL.path)
            return try? FileManager.default.contentsOfDirectory(atPath: url.path)
        }
        let found = Set(scanner.repositories(home: home.root).map(\.standardizedFileURL.path))
        #expect(found == Set([app, nested, extra].map(\.standardizedFileURL.path)))
        #expect(Set(recorder.paths).count == recorder.paths.count, "每个文件夹只列一次")
    }

    @Test("概览检查：工作树与项目构建产物共用同一次仓库查找，不走两遍个人文件夹")
    @MainActor
    func overviewCheckDiscoversRepositoriesOnce() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let app = home.root.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent(".git/worktrees", isDirectory: true),
                                                withIntermediateDirectories: true)
        try "{}".write(to: app.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        let nodeModules = app.appendingPathComponent("node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)
        try Data(count: 100).write(to: nodeModules.appendingPathComponent("a.bin"))

        let wt = home.root.appendingPathComponent("app-wt/feature", isDirectory: true)
        try FileManager.default.createDirectory(at: wt, withIntermediateDirectories: true)
        try fakeRepo(home.root, repo: "app", worktrees: [("feature", wt.path, "feat/x", false)])

        let recorder = DirectoryListRecorder()
        var wtScanner = WorktreeScanner()
        let homePath = home.root.standardizedFileURL.path
        wtScanner.listDirectory = { url in
            if url.standardizedFileURL.path == homePath {
                recorder.record(url.standardizedFileURL.path)
            }
            return try? FileManager.default.contentsOfDirectory(atPath: url.path)
        }
        let artifactRepoCalls = SizerCallCounter()
        var artifactScanner = ProjectArtifactScanner()
        artifactScanner.repositories = { _ in
            artifactRepoCalls.bump()
            return []
        }

        let access = FakeHomeAccess(home: home.root)
        let dev = DevCleanupModel(
            access: access,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("dev-log.json")),
            runningApps: { [] }, buildRunning: { false }, requestAccess: { _ in false }, requestHome: { false }
        )
        let worktrees = WorktreesModel(access: access, scanner: wtScanner)
        let artifacts = ProjectArtifactsModel(
            access: access,
            scanner: artifactScanner,
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("art-log.json"))
        )
        let name = "TidyMacTests.oncediscovery.\(UUID().uuidString)"
        let overview = CleanupOverviewModel(
            dev: dev,
            worktrees: worktrees,
            artifacts: artifacts,
            scanDownloads: { _ in },
            store: SpaceBreakdownStore(url: store.url("space.json")),
            defaults: UserDefaults(suiteName: name)!,
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            readCapacity: { nil },
            isSystemBusy: { false }
        )

        await overview.check()
        await overview.waitForBreakdown()

        #expect(recorder.paths.count == 1, "概览检查只应遍历一次个人文件夹找仓库：\(recorder.paths)")
        #expect(artifactRepoCalls.count == 0, "项目构建产物应复用概览查到的仓库列表")
        #expect(worktrees.worktrees.count == 1)
        #expect(artifacts.items.count == 1)
    }

    @Test("复制过的仓库不能认领原仓库的工作树：扫描归回原仓库，脚本不删依赖直接跳过")
    func copiedRepoCannotClaimForeignWorktree() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let orig = home.root.appendingPathComponent("Documents/app")
        let copy = home.root.appendingPathComponent("Backup/app")
        try FileManager.default.createDirectory(at: orig, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let setup = try shell("""
        git init -q -b main && echo a > a.txt && git add . && git commit -qm one &&
        git worktree add -q -b zw ../../wt-zw &&
        mkdir -p ../../wt-zw/node_modules/pkg && echo dep > ../../wt-zw/node_modules/pkg/index.js &&
        cp -R . ../../Backup/app
        """, in: orig)
        #expect(setup.status == 0, "\(setup.output)")

        let origReal = orig.resolvingSymlinksInPath().path
        let copyReal = copy.resolvingSymlinksInPath().path
        let wtReal = home.root.appendingPathComponent("wt-zw").resolvingSymlinksInPath().path

        // 扫描时 Backup/app 排在 Documents/app 前面：原工作树仍应归在 Documents/app 名下。
        let scanned = WorktreeScanner().scan(home: home.root)
        let wt = try #require(scanned.first { $0.name == "wt-zw" })
        #expect(URL(fileURLWithPath: wt.repository).resolvingSymlinksInPath().path == origReal, "\(wt.repository)")

        // 脚本层兜底：即使直接把副本仓库和原工作树传进去，也不删 node_modules，直接跳过。
        let forged = Worktree(repository: copyReal, path: wtReal, branch: "zw",
                              isLocked: false, isMissing: false, size: 1, lastModified: .now)
        let script = home.root.appendingPathComponent("clean-copy.sh")
        try WorktreeCleanupScript.make([forged], messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let bad = try shell("bash '\(script.path)'", in: home.root).output
        #expect(bad.contains("wt-zw: FOREIGN"), "\(bad)")
        #expect(!bad.contains("REMOVED"), "\(bad)")
        #expect(FileManager.default.fileExists(atPath: wtReal + "/node_modules/pkg/index.js"))
        #expect(FileManager.default.fileExists(atPath: wtReal + "/a.txt"))

        // .git 缺失或指向不存在的目录时，扫描仍保留条目（不能误隐藏空壳/失效/原仓库已挪走的行）。
        let movedRepo = home.root.appendingPathComponent("Moved/app")
        try FileManager.default.createDirectory(at: movedRepo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: movedRepo.appendingPathComponent(".git/worktrees/ghost"), withIntermediateDirectories: true)
        let ghostPath = home.root.appendingPathComponent("wt-ghost").path
        try FileManager.default.createDirectory(atPath: ghostPath, withIntermediateDirectories: true)
        try "gitdir: /no/such/repo/.git/worktrees/ghost\n".write(toFile: ghostPath + "/.git", atomically: true, encoding: .utf8)
        try (ghostPath + "/.git\n").write(to: movedRepo.appendingPathComponent(".git/worktrees/ghost/gitdir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/ghost\n".write(to: movedRepo.appendingPathComponent(".git/worktrees/ghost/HEAD"), atomically: true, encoding: .utf8)
        let scannedAgain = WorktreeScanner().scan(home: home.root)
        #expect(scannedAgain.contains { $0.name == "wt-ghost" })

        // 用指向原仓库的符号链接路径调用脚本：-ef 认定是同一个仓库，照常移除。
        let alias = home.root.appendingPathComponent("app-link")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: origReal)
        let viaAlias = Worktree(repository: alias.path, path: wtReal, branch: "zw",
                                isLocked: false, isMissing: false, size: 1, lastModified: .now)
        try WorktreeCleanupScript.make([viaAlias], messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let good = try shell("bash '\(script.path)'", in: home.root).output
        #expect(good.contains("wt-zw: REMOVED"), "\(good)")
        #expect(!FileManager.default.fileExists(atPath: wtReal))
    }

    @Test("净改动为空的分支不当作 squash 合并删分支：提交后 revert、空提交、squash 后合回主分支都保留分支；游离 HEAD 跳过")
    func netEmptyBranchesKeepBranchRef() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let setup = try shell("""
        git init -q -b main && echo a > a.txt && git add . && git commit -qm one &&
        git worktree add -q -b reverted ../wt-reverted &&
        (cd ../wt-reverted && echo exp > exp.txt && git add exp.txt && git commit -qm exp && git revert --no-edit HEAD) &&
        git worktree add -q -b empty ../wt-empty &&
        (cd ../wt-empty && git commit -q --allow-empty -m empty) &&
        git worktree add -q --detach ../wt-detached &&
        (cd ../wt-detached && echo d > d.txt && git add d.txt && git commit -qm d && git revert --no-edit HEAD) &&
        git worktree add -q -b squashedback ../wt-squashedback &&
        (cd ../wt-squashedback && echo s > s.txt && git add s.txt && git commit -qm s) &&
        git merge -q --squash squashedback && git commit -qm 'squash back' &&
        (cd ../wt-squashedback && git merge -q --no-edit main)
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let real = { (name: String) in dir.root.appendingPathComponent(name).resolvingSymlinksInPath().path }
        let repoReal = repo.resolvingSymlinksInPath().path
        let trees = [
            Worktree(repository: repoReal, path: real("wt-reverted"), branch: "reverted", isLocked: false, isMissing: false, size: 1, lastModified: .now),
            Worktree(repository: repoReal, path: real("wt-empty"), branch: "empty", isLocked: false, isMissing: false, size: 1, lastModified: .now),
            Worktree(repository: repoReal, path: real("wt-detached"), branch: nil, isLocked: false, isMissing: false, size: 1, lastModified: .now),
            Worktree(repository: repoReal, path: real("wt-squashedback"), branch: "squashedback", isLocked: false, isMissing: false, size: 1, lastModified: .now),
        ]
        let script = dir.root.appendingPathComponent("clean.sh")
        try WorktreeCleanupScript.make(trees, includePushed: false, messages: Self.testMessages, recentWindow: 0)
            .write(to: script, atomically: true, encoding: .utf8)
        let output = try shell("bash '\(script.path)'", in: dir.root).output
        // 停在分支上的：移除工作树但保留分支。
        for name in ["reverted", "empty", "squashedback"] {
            #expect(output.contains("wt-\(name): REMOVED"), "\(name)\n\(output)")
            #expect(output.contains("BRANCH_LEFT \(name)"), "\(name)\n\(output)")
            #expect(!FileManager.default.fileExists(atPath: real("wt-" + name)), "\(name)")
            #expect(try shell("git rev-parse --verify --quiet refs/heads/\(name)", in: repo).status == 0, "\(name) 分支必须保留")
        }
        // 游离 HEAD 的：提交没有分支保护，必须跳过。
        #expect(output.contains("wt-detached: UNMERGED"), "\(output)")
        #expect(FileManager.default.fileExists(atPath: real("wt-detached")))
    }

    @Test("更新远程不覆盖用户的 SSH 配置：core.sshCommand、GIT_SSH_COMMAND、非 ssh 包装脚本和 GIT_SSH 都按原样生效")
    func fetchPreservesUserSSHConfiguration() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("repo")
        let bin = dir.root.appendingPathComponent("bin")
        let log = dir.root.appendingPathComponent("ssh.log")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let originPath = dir.root.appendingPathComponent("origin.git").resolvingSymlinksInPath().path
        let setup = try shell("""
        git init -q --bare ../origin.git && git init -q -b main &&
        git remote add origin 'ssh://example.invalid\(originPath)' &&
        echo a > a.txt && git add . && git commit -qm one &&
        git push -q ../origin.git main &&
        git worktree add -q -b pushed ../wt-pushed &&
        (cd ../wt-pushed && echo p > p.txt && git add p.txt && git commit -qm p && git push -q ../origin.git pushed)
        """, in: repo)
        #expect(setup.status == 0, "\(setup.output)")
        let wtReal = dir.root.appendingPathComponent("wt-pushed").resolvingSymlinksInPath().path
        let repoReal = repo.resolvingSymlinksInPath().path

        let stubContent = """
        #!/bin/bash
        printf '%s\\n' "$@" >> '\(log.path)'
        last=""
        for arg in "$@"; do last="$arg"; done
        exec /bin/sh -c "$last"
        """
        for name in ["ssh", "my-wrapper", "my-git-ssh"] {
            let url = bin.appendingPathComponent(name)
            try stubContent.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        let tree = Worktree(repository: repoReal, path: wtReal, branch: "pushed",
                            isLocked: false, isMissing: false, size: 1, lastModified: .now)
        let script = dir.root.appendingPathComponent("clean.sh")
        let scriptText = WorktreeCleanupScript.make([tree], includePushed: true, messages: Self.testMessages, recentWindow: 0)
        #expect(!scriptText.contains("export GIT_SSH_COMMAND="))
        try scriptText.write(to: script, atomically: true, encoding: .utf8)

        func runFetchOnly(env: String = "") throws -> String {
            try? FileManager.default.removeItem(at: log)
            // 只跑 tidy_fetch，不删工作树，便于重复测四种 SSH 配置。
            let probe = dir.root.appendingPathComponent("probe.sh")
            let body = scriptText.components(separatedBy: "\n")
                .filter { !$0.hasPrefix("tidy_clean ") && !$0.hasPrefix("tidy_missing ") && !$0.hasPrefix("tidy_hollow ") }
                .joined(separator: "\n") + "\nprintf 'FETCHED=%s\\n' \"$FETCHED_OK\"\n"
            try body.write(to: probe, atomically: true, encoding: .utf8)
            return try shell("\(env) bash '\(probe.path)'", in: dir.root).output
        }

        // 1. core.sshCommand（OpenSSH）：保留 -i 等参数并补上 BatchMode/ConnectTimeout。
        try shell("git config core.sshCommand '\(bin.path)/ssh -i /fake/work_key -o IdentitiesOnly=yes'", in: repo)
        let out1 = try runFetchOnly()
        let log1 = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        #expect(out1.contains(repoReal) && !out1.contains("OFFLINE"), "\(out1)")
        #expect(log1.contains("/fake/work_key") && log1.contains("IdentitiesOnly=yes"), "\(log1)")
        #expect(log1.contains("BatchMode=yes") && log1.contains("ConnectTimeout=10"), "\(log1)")

        // 2. 环境变量 GIT_SSH_COMMAND（OpenSSH）：优先于 core.sshCommand，同样补上超时选项。
        let out2 = try runFetchOnly(env: "GIT_SSH_COMMAND='\(bin.path)/ssh -i /fake/env_key'")
        let log2 = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        #expect(out2.contains(repoReal) && !out2.contains("OFFLINE"), "\(out2)")
        #expect(log2.contains("/fake/env_key") && !log2.contains("/fake/work_key"), "\(log2)")
        #expect(log2.contains("BatchMode=yes") && log2.contains("ConnectTimeout=10"), "\(log2)")

        // 3. 非 ssh 包装脚本：原样调用，不附加 OpenSSH 参数。
        try shell("git config core.sshCommand '\(bin.path)/my-wrapper --custom'", in: repo)
        let out3 = try runFetchOnly()
        let log3 = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        #expect(out3.contains(repoReal) && !out3.contains("OFFLINE"), "\(out3)")
        #expect(log3.contains("--custom") && !log3.contains("BatchMode=yes") && !log3.contains("ConnectTimeout=10"), "\(log3)")

        // 4. GIT_SSH：不设置 GIT_SSH_COMMAND 覆盖它。
        try shell("git config --unset core.sshCommand", in: repo)
        let out4 = try runFetchOnly(env: "GIT_SSH='\(bin.path)/my-git-ssh'")
        let log4 = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        #expect(out4.contains(repoReal) && !out4.contains("OFFLINE"), "\(out4)")
        #expect(!log4.isEmpty && !log4.contains("BatchMode=yes") && !log4.contains("ConnectTimeout=10"), "\(log4)")

        // 5. 端到端跑一遍完整清理（core.sshCommand）：pushed 工作树被确认并移除。
        try shell("git config core.sshCommand '\(bin.path)/ssh -i /fake/work_key -o IdentitiesOnly=yes'", in: repo)
        let full = try shell("bash '\(script.path)'", in: dir.root).output
        #expect(full.contains("wt-pushed: REMOVED_PUSHED"), "\(full)")
        #expect(!full.contains("OFFLINE") && !full.contains("UNVERIFIED"), "\(full)")
        #expect(!FileManager.default.fileExists(atPath: wtReal))
    }

    @Test("相对路径 gitdir（worktree.useRelativePaths=true）：缺失的登记和空壳都能清掉，不再误报登记里还有暂存内容")
    func relativeGitdirMissingAndHollowAreCleaned() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let repo = dir.root.appendingPathComponent("Documents/GitHub/repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let initRes = try shell("""
        git init -q -b main && git config worktree.useRelativePaths true &&
        echo a > a.txt && git add . && git commit -qm one &&
        mkdir -p ../../../wts
        """, in: repo)
        #expect(initRes.status == 0, "\(initRes.output)")
        let addRes = try shell("""
        git worktree add -q -b rel-missing ../../../wts/rel-missing &&
        git worktree add -q -b rel-hollow ../../../wts/rel-hollow &&
        git worktree add -q -b rel-other ../../../wts/rel-other &&
        rm -rf ../../../wts/rel-missing ../../../wts/rel-other &&
        mkdir -p ../../../wts/rel-hollow/deep/empty &&
        rm ../../../wts/rel-hollow/.git ../../../wts/rel-hollow/a.txt
        """, in: repo)
        #expect(addRes.status == 0, "\(addRes.output)")

        let rawGitdir = try String(contentsOf: repo.appendingPathComponent(".git/worktrees/rel-missing/gitdir"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard rawGitdir.hasPrefix("../") else { return }

        let found = WorktreeScanner().scan(home: dir.root)
        let missing = try #require(found.first { $0.name == "rel-missing" })
        let hollow = try #require(found.first { $0.name == "rel-hollow" })
        #expect(missing.isMissing && !missing.isHollow)
        #expect(hollow.isHollow && !hollow.isMissing)

        let output = try runScript(dir, [missing, hollow])
        #expect(output.contains("wts/rel-missing: P"), "\(output)")
        #expect(output.contains("wts/rel-hollow: HOLLOW_DONE"), "\(output)")
        #expect(!output.contains("RECORD_BUSY"), "\(output)")
        let records = repo.path + "/.git/worktrees/"
        #expect(!FileManager.default.fileExists(atPath: records + "rel-missing"))
        #expect(!FileManager.default.fileExists(atPath: records + "rel-hollow"))
        #expect(!FileManager.default.fileExists(atPath: dir.root.appendingPathComponent("wts/rel-hollow").path))
        // 没选中的相对路径失效登记保留不动。
        #expect(FileManager.default.fileExists(atPath: records + "rel-other/HEAD"))
        let branches = try shell("git branch --format='%(refname:short)'", in: repo).output
        #expect(branches.contains("rel-missing") && branches.contains("rel-hollow") && branches.contains("rel-other"))
    }

    @Test("相对路径 gitdir：仓库在显式符号链接路径下，缺失和空壳都能清掉，暂存过的不动，绝对路径行为不变")
    func relativeGitdirUnderSymlinkRepoIsCleanedSafely() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let real = dir.root.appendingPathComponent("real", isDirectory: true)
        let link = dir.root.appendingPathComponent("link", isDirectory: true)
        let realRepo = real.appendingPathComponent("Documents/GitHub/repo", isDirectory: true)
        try FileManager.default.createDirectory(at: realRepo, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let linkRepo = link.appendingPathComponent("Documents/GitHub/repo", isDirectory: true)

        let initRes = try shell("""
        git init -q -b main && git config worktree.useRelativePaths true &&
        echo a > a.txt && git add . && git commit -qm one &&
        mkdir -p ../../../wts
        """, in: linkRepo)
        #expect(initRes.status == 0, "\(initRes.output)")
        let addRes = try shell("""
        git worktree add -q -b rel-missing ../../../wts/rel-missing &&
        git worktree add -q -b rel-hollow ../../../wts/rel-hollow &&
        git worktree add -q -b rel-staged ../../../wts/rel-staged &&
        git worktree add -q -b rel-other ../../../wts/rel-other &&
        git -c worktree.useRelativePaths=false worktree add -q -b abs-missing ../../../wts/abs-missing &&
        echo staged > ../../../wts/rel-staged/s.txt &&
        git -C ../../../wts/rel-staged add s.txt &&
        rm -rf ../../../wts/rel-missing ../../../wts/rel-staged ../../../wts/rel-other ../../../wts/abs-missing &&
        mkdir -p ../../../wts/rel-hollow/deep/empty &&
        rm ../../../wts/rel-hollow/.git ../../../wts/rel-hollow/a.txt
        """, in: linkRepo)
        #expect(addRes.status == 0, "\(addRes.output)")

        let rawGitdir = try String(contentsOf: linkRepo.appendingPathComponent(".git/worktrees/rel-missing/gitdir"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard rawGitdir.hasPrefix("../") else { return }

        let found = WorktreeScanner().scan(home: link)
        let missing = try #require(found.first { $0.name == "rel-missing" })
        let hollow = try #require(found.first { $0.name == "rel-hollow" })
        let staged = try #require(found.first { $0.name == "rel-staged" })
        #expect(missing.isMissing && !missing.isHollow)
        #expect(hollow.isHollow && !hollow.isMissing)
        #expect(staged.isMissing)
        // 构造一个用符号链接路径指向绝对路径登记的工作树：绝对路径行为应保持不变，不按未解析路径放行。
        let absForced = Worktree(
            repository: linkRepo.path,
            path: link.appendingPathComponent("wts/abs-missing").path,
            branch: "abs-missing",
            isLocked: false,
            isMissing: true,
            size: 0,
            lastModified: .distantPast
        )

        let output = try runScript(dir, [missing, hollow, staged, absForced])
        #expect(output.contains("link/wts/rel-missing: P"), "\(output)")
        #expect(output.contains("link/wts/rel-hollow: HOLLOW_DONE"), "\(output)")
        #expect(output.contains("link/wts/rel-staged: RECORD_BUSY"), "\(output)")
        #expect(output.contains("link/wts/abs-missing: HOLLOW_SKIPPED"), "\(output)")
        let records = realRepo.path + "/.git/worktrees/"
        #expect(!FileManager.default.fileExists(atPath: records + "rel-missing"))
        #expect(!FileManager.default.fileExists(atPath: records + "rel-hollow"))
        #expect(!FileManager.default.fileExists(atPath: real.appendingPathComponent("wts/rel-hollow").path))
        #expect(FileManager.default.fileExists(atPath: records + "rel-staged/HEAD"))
        #expect(FileManager.default.fileExists(atPath: records + "rel-other/HEAD"))
        #expect(FileManager.default.fileExists(atPath: records + "abs-missing/HEAD"))
    }

    @Test("工作树：终端提示和自动重查机会保存在模型里，清空结果时一并清掉")
    @MainActor
    func terminalNoteAndRescanStatePersistAndClear() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let model = WorktreesModel(access: FakeHomeAccess(home: home.root))
        model.note = "已在终端运行"
        model.rescanState.arm()
        #expect(model.rescanState.isArmed)
        let first = model.rescanState.consume()
        let second = model.rescanState.consume()
        let third = model.rescanState.consume()
        #expect(first)
        #expect(second)
        #expect(!third)

        model.rescanState.arm()
        model.clearResults()
        #expect(model.note == nil)
        #expect(!model.rescanState.isArmed)
    }

    @Test("工作树：第一次返回重查保留终端提示，第二次用完机会重查后收起；手动重置后重查也收起")
    @MainActor
    func terminalNoteClearsAfterRescanStateDisarms() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let model = WorktreesModel(access: FakeHomeAccess(home: home.root))
        model.note = "已在终端运行"
        model.rescanState.arm()

        let first = model.rescanState.consume()
        #expect(first)
        #expect(model.rescanState.isArmed)
        await model.scan(requireFresh: true)
        #expect(model.note == "已在终端运行")

        let second = model.rescanState.consume()
        #expect(second)
        #expect(!model.rescanState.isArmed)
        await model.scan(requireFresh: true)
        #expect(model.note == nil)

        // 手动「重新检查」先重置状态再重扫，也应收起提示。
        model.note = "已在终端运行"
        model.rescanState.arm()
        model.rescanState = RescanOnActivateState()
        await model.scan(requireFresh: true)
        #expect(model.note == nil)
    }
}

@Suite("临时文件：查找与清理")
struct TempCleanupTests {
    private func make(_ root: URL, _ path: String, daysAgo: Double, bytes: Int = 2_000, directory: Bool = true) throws {
        let url = root.appendingPathComponent(path)
        let file = directory ? url.appendingPathComponent("data.bin") : url
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: file)
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        if directory { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path) }
    }

    /// 回拨 mtime 改不了 ctime，测「旧项」时注入很早的到达时间。
    private func scannerWithOldArrival() -> TempScanner {
        var scanner = TempScanner()
        scanner.arrivalDate = { _ in .distantPast }
        return scanner
    }

    @Test("只列第一层；Claude Code 的临时目录按项目列；系统的、隐藏的不列；按新旧决定能不能选、默认勾不勾")
    func scanRules() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let scanner = scannerWithOldArrival()
        try make(tmp.root, "gaokao-ci.abc", daysAgo: 20)
        try make(tmp.root, "resume-fix.x", daysAgo: 5)
        try make(tmp.root, "fresh-work", daysAgo: 0)
        try make(tmp.root, "com.apple.something", daysAgo: 30)
        try make(tmp.root, ".hidden", daysAgo: 30)
        try make(tmp.root, "com.anysphere.sand.ShipIt.abc", daysAgo: 10)
        try make(tmp.root, "claude-\(getuid())/-Users-me-old", daysAgo: 15)
        try make(tmp.root, "claude-\(getuid())/-Users-me-now", daysAgo: 0)
        try make(tmp.root, "api.tar.gz", daysAgo: 9, directory: false)

        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        #expect(Set(byPath.keys) == ["gaokao-ci.abc", "resume-fix.x", "fresh-work", "com.anysphere.sand.ShipIt.abc",
                                    "claude-\(getuid())/-Users-me-old", "claude-\(getuid())/-Users-me-now", "api.tar.gz"])
        #expect(byPath["gaokao-ci.abc"]?.isPreselected == true)
        #expect(byPath["resume-fix.x"]?.isPreselected == false)
        #expect(byPath["resume-fix.x"]?.isRecent == false)
        #expect(byPath["fresh-work"]?.isRecent == true)
        #expect(byPath["claude-\(getuid())/-Users-me-now"]?.isRecent == true)
        #expect(byPath["claude-\(getuid())/-Users-me-old"]?.kind == .claudeScratch)
        #expect(byPath["com.anysphere.sand.ShipIt.abc"]?.kind == .appUpdate)
    }

    @Test("别人的文件不列")
    func ownerOnly() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        try make(tmp.root, "mine", daysAgo: 20)
        var scanner = TempScanner()
        scanner.ownerID = getuid() &+ 1
        #expect(scanner.scan(roots: [.shared: tmp.root], now: Date()).isEmpty)
    }

    @Test("直接删除：真的删掉；三天内的照样不动")
    func deletesPermanently() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try make(dir.root, "old-build.abc", daysAgo: 10)
        try make(dir.root, "fresh.xyz", daysAgo: 0.5)
        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: dir.root], now: Date())
        let result = scanner.trash(items, roots: [.shared: dir.root], now: Date(),
                                   mutator: POSIXFileSystemMutator(), permanently: true)
        #expect(result.moved.map(\.item.name) == ["old-build.abc"])
        #expect(result.moved.allSatisfy { $0.trashPath.isEmpty }, "直接删除的没有废纸篓位置")
        #expect(result.skipped == 1)
        #expect(!FileManager.default.fileExists(atPath: dir.root.appendingPathComponent("old-build.abc").path))
        #expect(FileManager.default.fileExists(atPath: dir.root.appendingPathComponent("fresh.xyz").path))
    }

    @Test("移到废纸篓：再核对一遍；三天内又被改过的不动")
    func trashRechecks() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(tmp.root, "old-a", daysAgo: 20)
        try make(tmp.root, "old-b", daysAgo: 20)
        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        // 扫描之后 old-b 里又写了东西。
        try Data(count: 10).write(to: tmp.root.appendingPathComponent("old-b/new.bin"))
        let result = scanner.trash(items, roots: [.shared: tmp.root], now: Date(), mutator: FakeTrashMutator(trash: trash.root))
        #expect(result.moved.map(\.item.relativePath) == ["old-a"])
        #expect(result.moved.allSatisfy { !$0.trashPath.isEmpty }, "移到废纸篓的记下位置")
        #expect(result.skipped == 1)
        #expect(!tmp.exists("old-a"))
        #expect(tmp.exists("old-b/new.bin"))
    }

    @Test("刚移入或解压的文件夹（旧 mtime、新 ctime）：算最近刚来到，不能选、不算建议项，直接删除和移到废纸篓都跳过")
    func freshArrivalWithOldMtimeIsBlocked() throws {
        let source = try TestDirectory(); defer { source.cleanup() }
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(source.root, "moved-project", daysAgo: 30)
        try FileManager.default.moveItem(at: source.url("moved-project"), to: tmp.url("moved-project"))
        try make(tmp.root, "moved-file.tar.gz", daysAgo: 30, directory: false)

        let now = Date()
        let scanner = TempScanner()
        let items = scanner.scan(roots: [.shared: tmp.root], now: now)
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        for path in ["moved-project", "moved-file.tar.gz"] {
            let item = try #require(byPath[path], "\(path)")
            #expect(item.isRecent, "\(path)")
            #expect(!item.isSelectable, "\(path)")
            #expect(!item.isPreselected, "\(path)")

            let forged = TempItem(root: .shared, relativePath: path, kind: .other, size: item.size,
                                  lastModified: .distantPast, isRecent: false, isPreselected: false)
            for permanently in [true, false] {
                let result = scanner.trash([forged], roots: [.shared: tmp.root], now: now,
                                           mutator: FakeTrashMutator(trash: trash.root), permanently: permanently)
                #expect(result.moved.isEmpty, "\(path) permanently=\(permanently)")
                #expect(result.skipped == 1, "\(path) permanently=\(permanently)")
                #expect(tmp.exists(path), "\(path) permanently=\(permanently)")
            }
        }
    }

    @Test("到达时间：5 天前移入能选但不算建议项；读不出到达时间时保守不能选且跳过；只看根项 ctime，子项改权限不影响")
    func arrivalDateEdgeCases() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(tmp.root, "five-days", daysAgo: 30)
        try make(tmp.root, "child-chmod", daysAgo: 30)
        let child = tmp.url("child-chmod/data.bin")
        let oldDate = Date().addingTimeInterval(-30 * 86_400)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: child.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: child.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: tmp.url("child-chmod").path)

        let now = Date()
        var fiveDays = TempScanner()
        fiveDays.arrivalDate = { _ in now.addingTimeInterval(-5 * 86_400) }
        let mid = try #require(fiveDays.scan(roots: [.shared: tmp.root], now: now).first { $0.relativePath == "five-days" })
        #expect(!mid.isRecent)
        #expect(mid.isSelectable)
        #expect(!mid.isPreselected, "到达不到 7 天不算建议项")

        // 只改了子项的权限（子项 ctime 变新，mtime 和根项到达时间都旧）：仍应可选且算建议项。
        let oldArrival = scannerWithOldArrival()
        let chmodItem = try #require(oldArrival.scan(roots: [.shared: tmp.root], now: now).first { $0.relativePath == "child-chmod" })
        #expect(!chmodItem.isRecent)
        #expect(chmodItem.isSelectable)
        #expect(chmodItem.isPreselected)

        // 读不出根项到达时间（nil）：保守当作刚来到。
        var unreadable = TempScanner()
        unreadable.arrivalDate = { _ in nil }
        let unknownItem = try #require(unreadable.scan(roots: [.shared: tmp.root], now: now).first { $0.relativePath == "five-days" })
        #expect(unknownItem.isRecent)
        #expect(!unknownItem.isSelectable)
        #expect(!unknownItem.isPreselected)
        let forged = TempItem(root: .shared, relativePath: "five-days", kind: .other, size: unknownItem.size,
                              lastModified: .distantPast, isRecent: false, isPreselected: false)
        let refused = unreadable.trash([forged], roots: [.shared: tmp.root], now: now,
                                       mutator: FakeTrashMutator(trash: trash.root), permanently: true)
        #expect(refused.moved.isEmpty && refused.skipped == 1)
        #expect(tmp.exists("five-days"))
    }
}

/// 系统缓存文件夹（…/C）里只认 clang/ModuleCache/<哈希>（规则 8）。
@Suite("临时文件：系统缓存里的编译器模块缓存")
struct ModuleCacheCleanupTests {
    private static let cache = "clang/ModuleCache"

    private func make(_ root: URL, _ path: String, daysAgo: Double, bytes: Int = 2_000) throws {
        let url = root.appendingPathComponent(path)
        let file = url.appendingPathComponent("data.pcm")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(count: bytes).write(to: file)
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func scanner(compiling: Bool = false) -> TempScanner {
        var scanner = TempScanner()
        scanner.compilerRunning = { compiling }
        return scanner
    }

    @Test("沙盒里系统缓存文件夹是「…/C/<bundle ID>」时用上一级；根的名字和显示名都是缓存文件夹")
    func rootResolution() {
        let base = "/var/folders/hv/abc123/C"
        #expect(TempRoot.userTempPath(base + "/com.mammut.TidyMac/", bundleID: "com.mammut.TidyMac") == base)
        #expect(TempRoot.userTempPath(base + "/com.other.app", bundleID: "com.mammut.TidyMac") == base + "/com.other.app")
        #expect(TempRoot.userCache.url.lastPathComponent == "C")
        #expect(TempRoot.userCache.url != TempRoot.user.url)
        #expect(TempRoot.userCache.displayPath == "系统缓存文件夹")
        #expect(TempRoot.allCases.contains(.userCache))
    }

    @Test("只列 clang/ModuleCache 下的哈希文件夹；系统的、别的 App 的、隐藏的、文件、别的路径都不列")
    func onlyModuleCacheHashFolders() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        try make(tmp.root, "\(Self.cache)/AAAAAAAAAAAAA", daysAgo: 20)
        try make(tmp.root, "\(Self.cache)/BBBBBBBBBBBBB", daysAgo: 1)
        try make(tmp.root, "\(Self.cache)/.hidden", daysAgo: 20)
        try Data(count: 500).write(to: tmp.root.appendingPathComponent("\(Self.cache)/AVFAudio-X.swiftmodule"))
        try Data(count: 500).write(to: tmp.root.appendingPathComponent("\(Self.cache)/modules.timestamp"))
        try make(tmp.root, "clang/Other/ZZZZZZZZZZZZZ", daysAgo: 20)
        try make(tmp.root, "com.apple.CoreSimulator.SimRenderingServices.SimMetalHost/x", daysAgo: 60)
        try make(tmp.root, "com.apple.something", daysAgo: 60)
        try make(tmp.root, "com.google.Chrome.helper", daysAgo: 60)
        try make(tmp.root, "other-app", daysAgo: 60)

        let scanner = scanner()
        #expect(Set(scanner.entries(in: tmp.root, kind: .userCache))
                == ["\(Self.cache)/AAAAAAAAAAAAA", "\(Self.cache)/BBBBBBBBBBBBB"])
        let items = scanner.scan(roots: [.userCache: tmp.root], now: Date())
        #expect(Set(items.map(\.relativePath)) == ["\(Self.cache)/AAAAAAAAAAAAA", "\(Self.cache)/BBBBBBBBBBBBB"])
        #expect(items.allSatisfy { $0.kind == .compilerModuleCache && $0.root == .userCache })
        // 别的根仍然按原来的规则：不会因为路径长得像就套用模块缓存的规则。
        #expect(!scanner.entries(in: tmp.root).contains("\(Self.cache)/AAAAAAAAAAAAA"))
    }

    @Test("14 天没写过才是建议项；三天内不能选也不建议；中间的能选但不建议；看整个文件夹里最新的改动")
    func ageRules() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        try make(tmp.root, "\(Self.cache)/OLD", daysAgo: 20)
        try make(tmp.root, "\(Self.cache)/MID", daysAgo: 8)
        try make(tmp.root, "\(Self.cache)/NEW", daysAgo: 1)
        // 文件夹本身和一级文件都很旧，但深处有个新文件：算还在用。
        try make(tmp.root, "\(Self.cache)/DEEP", daysAgo: 30)
        let nested = tmp.root.appendingPathComponent("\(Self.cache)/DEEP/sub/deeper")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(count: 10).write(to: nested.appendingPathComponent("fresh.pcm"))

        let items = scanner().scan(roots: [.userCache: tmp.root], now: Date())
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
        #expect(byName["OLD"]?.isSelectable == true && byName["OLD"]?.isPreselected == true)
        #expect(byName["MID"]?.isSelectable == true && byName["MID"]?.isPreselected == false)
        #expect(byName["NEW"]?.isSelectable == false && byName["NEW"]?.isRecent == true && byName["NEW"]?.isPreselected == false)
        #expect(byName["DEEP"]?.isSelectable == false && byName["DEEP"]?.isPreselected == false)
    }

    @Test("符号链接、别人的文件、看不完的都不能选或不列")
    func unsafeRows() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let outside = try TestDirectory(); defer { outside.cleanup() }
        try make(tmp.root, "\(Self.cache)/REAL", daysAgo: 20)
        try make(outside.root, "target", daysAgo: 20)
        try FileManager.default.createSymbolicLink(
            at: tmp.root.appendingPathComponent("\(Self.cache)/LINK"), withDestinationURL: outside.root.appendingPathComponent("target"))
        #expect(scanner().entries(in: tmp.root, kind: .userCache) == ["\(Self.cache)/REAL"])

        var others = scanner()
        others.ownerID = getuid() &+ 1
        #expect(others.scan(roots: [.userCache: tmp.root], now: Date()).isEmpty)

        var tiny = scanner()
        tiny.deepLimit = 0
        let limited = try #require(tiny.scan(roots: [.userCache: tmp.root], now: Date()).first)
        #expect(limited.isTooLargeToCheck && !limited.isSelectable && !limited.isPreselected)

        // 整条路径被换成符号链接：什么也不列。
        let swapped = try TestDirectory(); defer { swapped.cleanup() }
        try FileManager.default.createSymbolicLink(
            at: swapped.root.appendingPathComponent("clang"), withDestinationURL: tmp.root.appendingPathComponent("clang"))
        #expect(scanner().entries(in: swapped.root, kind: .userCache).isEmpty)
    }

    @Test("有编译器在运行：整行不能选、不算建议项，也不会被移动")
    func compilerRunningBlocksEverything() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(tmp.root, "\(Self.cache)/OLD", daysAgo: 20)

        let busy = scanner(compiling: true)
        let blocked = try #require(busy.scan(roots: [.userCache: tmp.root], now: Date()).first)
        #expect(blocked.isCompilerRunning && !blocked.isSelectable && !blocked.isPreselected)

        // 扫描时没在编译、移动前又开始了：不动。
        let idle = scanner(compiling: false)
        let offered = try #require(idle.scan(roots: [.userCache: tmp.root], now: Date()).first)
        #expect(offered.isSelectable && offered.isPreselected)
        var started = idle
        started.compilerRunning = { true }
        let refused = started.trash([offered], roots: [.userCache: tmp.root], now: Date(), mutator: FakeTrashMutator(trash: trash.root))
        #expect(refused.moved.isEmpty && refused.skipped == 1)
        #expect(tmp.exists("\(Self.cache)/OLD"))

        // 没在编译：移到废纸篓。
        let result = idle.trash([offered], roots: [.userCache: tmp.root], now: Date(), mutator: FakeTrashMutator(trash: trash.root))
        #expect(result.moved.map(\.item.relativePath) == ["\(Self.cache)/OLD"])
        #expect(!tmp.exists("\(Self.cache)/OLD"))
        #expect(result.moved.allSatisfy { !$0.trashPath.isEmpty })
    }

    @Test("移动前再核对：扫描之后里面又写了东西的不动；只动选中的，别的行不受影响")
    func trashRechecks() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(tmp.root, "\(Self.cache)/OLD1", daysAgo: 20)
        try make(tmp.root, "\(Self.cache)/OLD2", daysAgo: 20)
        try make(tmp.root, "\(Self.cache)/NEW", daysAgo: 1)
        try make(tmp.root, "com.apple.something", daysAgo: 60)
        let scanner = scanner()
        let items = scanner.scan(roots: [.userCache: tmp.root], now: Date())
        try Data(count: 10).write(to: tmp.root.appendingPathComponent("\(Self.cache)/OLD2/new.pcm"))
        let result = scanner.trash(items, roots: [.userCache: tmp.root], now: Date(), mutator: FakeTrashMutator(trash: trash.root))
        #expect(result.moved.map(\.item.name) == ["OLD1"])
        #expect(result.skipped == 2, "新写过的和三天内的不动")
        #expect(tmp.exists("\(Self.cache)/OLD2/new.pcm"))
        #expect(tmp.exists("\(Self.cache)/NEW"))
        #expect(tmp.exists("com.apple.something"), "系统缓存文件夹里别的东西不碰")
    }

    @Test("算作编译器的进程名")
    func compilerNames() {
        for name in ["clang", "clang-21", "swiftc", "swift-frontend", "swift-build", "c++", "ld"] {
            #expect(TempScanner.isCompilerName(name), "\(name)")
        }
        for name in ["swift-plugin-server", "swiftlint", "Xcode", "cat", "bash"] {
            #expect(!TempScanner.isCompilerName(name), "\(name)")
        }
    }

    // MARK: 授权流程和别的根一样

    final class FakeAccess: TempRootAccessing, @unchecked Sendable {
        private let lock = NSLock()
        private var granted: Set<TempRoot> = []
        let folder: URL
        init(folder: URL) { self.folder = folder }
        func allow(_ root: TempRoot) { lock.withLock { _ = granted.insert(root) } }
        func grantedRoots() -> Set<TempRoot> { lock.withLock { granted } }
        func begin(_ root: TempRoot) -> (url: URL, end: @Sendable () -> Void)? {
            lock.withLock { granted.contains(root) } && root == .userCache ? (folder, {}) : nil
        }
    }

    @Test("授权系统缓存文件夹后才列；清理只动选中的模块缓存")
    @MainActor
    func grantFlow() async throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(tmp.root, "\(Self.cache)/OLD", daysAgo: 20)
        try make(tmp.root, "\(Self.cache)/NEW", daysAgo: 1)
        let access = FakeAccess(folder: tmp.root)
        let model = TempFilesModel(
            access: access, requestAccess: { root in access.allow(root); return true },
            mutator: FakeTrashMutator(trash: trash.root), scanner: scanner(),
            logStore: DevCleanupLog(url: trash.url("log.json")))
        await model.scan()
        #expect(model.items.isEmpty && model.grantedRoots.isEmpty, "没授权时什么也不扫")

        await model.grant(.userCache)
        #expect(model.grantedRoots == [.userCache])
        #expect(Set(model.items.map(\.name)) == ["OLD", "NEW"])
        #expect(model.preselectedIDs == ["userCache:\(Self.cache)/OLD"], "只有 14 天没写过的算建议项")
        #expect(model.selectableIDs == ["userCache:\(Self.cache)/OLD"])

        await model.trash(ids: model.selectableIDs.union(["userCache:\(Self.cache)/NEW"]))
        #expect(!tmp.exists("\(Self.cache)/OLD"))
        #expect(tmp.exists("\(Self.cache)/NEW"), "三天内的即使被硬塞进选择也不动")
        #expect(model.log.count == 1)
    }

    @Test("详情和确认说明：写明在编译、不能选；删了会自动重建")
    @MainActor func detailText() {
        let base = TempItem(root: .userCache, relativePath: "clang/ModuleCache/OLD", kind: .compilerModuleCache,
                            size: 10, lastModified: Date(), isRecent: false, isPreselected: false)
        #expect(TempFilesView.detail(base).contains("编译器模块缓存"))
        var busy = base
        busy.isCompilerRunning = true
        #expect(TempFilesView.detail(busy).contains("编译器正在运行"))
        var recent = base
        recent = TempItem(root: .userCache, relativePath: base.relativePath, kind: .compilerModuleCache,
                          size: 10, lastModified: Date(), isRecent: true, isPreselected: false)
        #expect(TempFilesView.detail(recent).contains("三天内还在用"))
    }
}

@Suite("AI 会话：更多助手")
struct MoreAgentsTests {
    private func write(_ home: URL, _ path: String, _ text: String, daysAgo: Double = 30) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)], ofItemAtPath: url.path)
    }

    private static let id = "9a7c5af1-cd44-4c42-9a34-5563146c29da"

    @Test("WorkBuddy、Grok、Antigravity：标题、提问、用量；数据库型只列出；记忆（memory）不碰")
    func moreAgents() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let id = Self.id
        try write(home.root, ".workbuddy/projects/Users-me-Conveyor/\(id).jsonl", [
            #"{"type":"message","role":"user","id":"u1","timestamp":"1783455642999","cwd":"/Users/me/Conveyor","content":[{"type":"input_text","text":"<system-reminder>x</system-reminder>"},{"type":"input_text","text":"加上 computer use"}]}"#,
            #"{"type":"ai-title","aiTitle":"为项目添加 computer use"}"#,
            #"{"type":"message","role":"assistant","id":"a1","content":[{"type":"output_text","text":"好"}],"providerData":{"usage":{"prompt_tokens":100,"completion_tokens":20}}}"#,
        ].joined(separator: "\n"))
        try write(home.root, ".workbuddy/projects/Users-me-Conveyor/memory/MEMORY.md", "记忆")
        let grok = ".grok/sessions/%2FUsers%2Fme%2Fdogether/\(id)"
        try write(home.root, grok + "/summary.json",
                  #"{"generated_title":"Adversarial Verifier","num_chat_messages":64,"created_at":"2026-09-13T11:44:37.309415Z","info":{"cwd":"/Users/me/dogether"}}"#)
        try write(home.root, grok + "/usage.json", #"{"session":{"totalTokens":875341,"outputTokens":58179}}"#)
        try write(home.root, grok + "/chat_history.jsonl", [
            #"{"type":"user","synthetic_reason":"compact","content":"<user_query>合成消息</user_query>"}"#,
            #"{"type":"user","content":"<user_query>第一个问题</user_query>"}"#,
            #"{"type":"assistant","content":"第一条回复"}"#,
            #"{"type":"user","content":"<user_query>第二个问题</user_query>"}"#,
            #"{"type":"assistant","content":"第二条回复"}"#,
            #"{"type":"assistant","content":[{"type":"text","text":"第三条回复"}]}"#,
        ].joined(separator: "\n"))
        try write(home.root, grok + "/updates.jsonl", "{}")
        try write(home.root, ".gemini/antigravity/conversations/\(id).db", "sqlite")
        try write(home.root, ".gemini/antigravity/conversations/\(id).db-wal", "wal", daysAgo: 0)
        try write(home.root, ".gemini/antigravity/annotations/\(id).pbtxt",
                  #"title:"Full-Stack \"Refactor\" Plan"  last_user_view_time:{seconds:1}"#)
        try write(home.root, ".gemini/antigravity/brain/\(id)/task.md", "记忆")
        try write(home.root, ".minimax/sqlite.db", "db")

        let report = AgentSessionScanner().scan(home: home.root, now: Date(), running: [])
        let byAgent = Dictionary(grouping: report.sessions, by: \.agent)

        let work = try #require(byAgent[.workBuddy]?.first)
        #expect(work.displayTitle == "为项目添加 computer use")
        #expect(work.stats.prompts == 1)
        #expect(work.stats.firstPrompts == ["加上 computer use"])
        #expect(work.stats.replies == 1)
        #expect(work.stats.tokens == 120)

        let g = try #require(byAgent[.grok]?.first)
        #expect(g.displayTitle == "Adversarial Verifier")
        #expect(g.stats.tokens == 875_341)
        #expect(g.stats.countsKnown)
        #expect(g.stats.prompts == 2)
        #expect(g.stats.replies == 3)
        #expect(g.mainPath == grok)
        #expect(AgentSessionCleanupService.isAllowedPath(grok, for: g))

        let ag = try #require(byAgent[.antigravity]?.first)
        #expect(ag.displayTitle == #"Full-Stack "Refactor" Plan"#)
        #expect(!ag.stats.countsKnown)
        #expect(ag.extraPaths == [".gemini/antigravity/conversations/\(id).db-wal", ".gemini/antigravity/brain/\(id)"])
        // -wal 刚写过：正在进行。
        #expect(ag.isActive)
        #expect(AgentSessionCleanupService.isAllowedPath(".gemini/antigravity/brain/\(id)", for: ag))
        #expect(!AgentSessionCleanupService.isAllowedPath(".gemini/antigravity/brain/11111111-2222-3333-4444-555555555555", for: ag))

        #expect(report.databases.map(\.name) == ["MiniMax"])
        #expect(!report.sessions.flatMap(\.allPaths).contains { $0.contains("memory") })
    }
}

@Suite("临时文件：会话目录、工作树、系统临时文件夹")
struct TempSessionAndWorktreeTests {
    private let claude = "claude-\(getuid())"

    /// 建一个文件（连同上级文件夹），再把这一路的修改时间都改成 `daysAgo` 天前。
    private func make(_ root: URL, _ path: String, daysAgo: Double, bytes: Int = 2_000) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: file)
        try age(root, path, daysAgo: daysAgo)
    }

    /// 把 `path` 和它到根之间的每一层的修改时间都改成 `daysAgo` 天前。
    private func age(_ root: URL, _ path: String, daysAgo: Double) throws {
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        var parts = path.split(separator: "/").map(String.init)
        while !parts.isEmpty {
            try FileManager.default.setAttributes([.modificationDate: date],
                                                  ofItemAtPath: root.appendingPathComponent(parts.joined(separator: "/")).path)
            parts.removeLast()
        }
    }

    /// 回拨 mtime 改不了 ctime，测「旧项」时注入很早的到达时间。
    private func scannerWithOldArrival() -> TempScanner {
        var scanner = TempScanner()
        scanner.arrivalDate = { _ in .distantPast }
        return scanner
    }

    @Test("规则 1：claude-<uid>/s 下每个会话一行，不再合成一大行")
    func sessionsAreSeparateRows() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        try make(tmp.root, "\(claude)/s/111/scratchpad/a.bin", daysAgo: 2)
        try make(tmp.root, "\(claude)/s/222/b.bin", daysAgo: 2)
        try make(tmp.root, "\(claude)/bash-edit-diff/c.bin", daysAgo: 2)
        let scanner = TempScanner()
        #expect(Set(scanner.entries(in: tmp.root)) == ["\(claude)/s/111", "\(claude)/s/222", "\(claude)/bash-edit-diff"])
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let session = try #require(items.first { $0.relativePath == "\(claude)/s/111" })
        #expect(session.isClaudeSession)
        #expect(session.kind == .claudeScratch)
        #expect(session.displayPath == "/tmp/\(claude)/s/111")
        #expect(items.first { $0.relativePath == "\(claude)/bash-edit-diff" }?.isClaudeSession == false)
        #expect(scanner.isClaudeSession("\(claude)/s/111"))
        #expect(!scanner.isClaudeSession("\(claude)/s"))
        #expect(!scanner.isClaudeSession("\(claude)/s/111/scratchpad"))
    }

    @Test("规则 6：会话目录看整个目录里最新的改动，一天内改过的不能选；再旧也从不算建议项")
    func sessionRecencyIsDeepAndNeverSuggested() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        // 顶层两天没动，但很深的地方刚写过：还在用。
        try make(tmp.root, "\(claude)/s/busy/old.bin", daysAgo: 2)
        try make(tmp.root, "\(claude)/s/busy/scratchpad/logs/deep/now.log", daysAgo: 0.1)
        try age(tmp.root, "\(claude)/s/busy/scratchpad", daysAgo: 2)
        try age(tmp.root, "\(claude)/s/busy/scratchpad/logs", daysAgo: 2)
        try age(tmp.root, "\(claude)/s/busy", daysAgo: 2)
        // 两天、十天没动：能选，但不算建议项。
        try make(tmp.root, "\(claude)/s/idle/x/y/z.bin", daysAgo: 2)
        try make(tmp.root, "\(claude)/s/ancient/x.bin", daysAgo: 10)
        // 别的临时文件两天没动：还在三天的窗口里。
        try make(tmp.root, "other-work/x.bin", daysAgo: 2)

        let items = scannerWithOldArrival().scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        #expect(byPath["\(claude)/s/busy"]?.isRecent == true)
        #expect(byPath["\(claude)/s/busy"]?.isSelectable == false)
        #expect(byPath["\(claude)/s/idle"]?.isRecent == false)
        #expect(byPath["\(claude)/s/idle"]?.isPreselected == false)
        #expect(byPath["\(claude)/s/ancient"]?.isSelectable == true)
        #expect(byPath["\(claude)/s/ancient"]?.isPreselected == false, "会话目录从不算建议项")
        #expect(byPath["other-work"]?.isRecent == true)
        #expect(TempScanner.sessionRecentWindow == 86_400)
    }

    @Test("规则 4、6：会话目录动之前再看一遍整个目录；扫描后深处又写过的不动")
    func sessionTrashRechecksDeep() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(tmp.root, "\(claude)/s/a/x/y.bin", daysAgo: 2)
        try make(tmp.root, "\(claude)/s/b/x/y.bin", daysAgo: 2)
        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        #expect(items.allSatisfy { $0.isSelectable })
        try Data(count: 10).write(to: tmp.root.appendingPathComponent("\(claude)/s/b/x/new.bin"))
        try age(tmp.root, "\(claude)/s/b/x", daysAgo: 2)
        let result = scanner.trash(items, roots: [.shared: tmp.root], now: Date(), mutator: FakeTrashMutator(trash: trash.root))
        #expect(result.moved.map(\.item.relativePath) == ["\(claude)/s/a"])
        #expect(result.skipped == 1)
        #expect(tmp.exists("\(claude)/s/b/x/new.bin"))
    }

    @Test("规则 3、4：普通临时文件夹也看整个目录里最新的改动；第 4 层有新文件时不能选、移到废纸篓和直接删除都跳过；超过上限同样不动")
    func nonSessionRecencyIsDeepAndBounded() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        // job/a/b/c/run.log 在第 4 层：所有目录和文件先调到 10 天前，再只改 run.log 模拟进程追加写日志。
        try make(tmp.root, "job/a/b/c/run.log", daysAgo: 10)
        try make(tmp.root, "job/a/b/c/run.log", daysAgo: 0.1)
        try age(tmp.root, "job/a/b/c", daysAgo: 10)
        // 对照：整棵树都超过 7 天没动，仍然能选、仍是建议项。
        try make(tmp.root, "old-job/a/b/c/run.log", daysAgo: 10)

        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        let job = try #require(byPath["job"])
        #expect(job.isRecent)
        #expect(!job.isSelectable)
        #expect(!job.isPreselected)
        let oldJob = try #require(byPath["old-job"])
        #expect(!oldJob.isRecent)
        #expect(oldJob.isSelectable)
        #expect(oldJob.isPreselected)

        // 就算伪造为可选，移到废纸篓和直接删除动之前再核对，都会跳过。
        let forged = TempItem(root: .shared, relativePath: "job", kind: .other, size: job.size,
                              lastModified: .distantPast, isRecent: false, isPreselected: false)
        for permanently in [false, true] {
            let refused = scanner.trash([forged], roots: [.shared: tmp.root], now: Date(),
                                        mutator: FakeTrashMutator(trash: trash.root), permanently: permanently)
            #expect(refused.moved.isEmpty, "permanently=\(permanently)")
            #expect(refused.skipped == 1, "permanently=\(permanently)")
            #expect(tmp.exists("job/a/b/c/run.log"))
        }

        // 普通临时文件夹超过 deepLimit：看不完当作还在用，不能选、不算建议项，动之前也跳过。
        for index in 0..<6 { try make(tmp.root, "huge-dir/f\(index).bin", daysAgo: 20) }
        var tiny = scannerWithOldArrival()
        tiny.deepLimit = 3
        let huge = try #require(tiny.scan(roots: [.shared: tmp.root], now: Date()).first { $0.relativePath == "huge-dir" })
        #expect(huge.isTooLargeToCheck)
        #expect(huge.isRecent)
        #expect(!huge.isSelectable)
        #expect(!huge.isPreselected)
        let forgedHuge = TempItem(root: .shared, relativePath: "huge-dir", kind: .other, size: huge.size,
                                  lastModified: .distantPast, isRecent: false, isPreselected: false)
        let refusedHuge = tiny.trash([forgedHuge], roots: [.shared: tmp.root], now: Date(),
                                     mutator: FakeTrashMutator(trash: trash.root), permanently: true)
        #expect(refusedHuge.moved.isEmpty)
        #expect(refusedHuge.skipped == 1)
        #expect(tmp.exists("huge-dir/f0.bin"))
    }

    @Test("规则 5：深度边界之外还有未打开文件夹（如第 5 层有普通仓库）返回 .deeper，不算建议项、只能移到废纸篓、不能直接删除；边界内没有剩余目录仍为 .none")
    func gitSearchDepthGapIsTrashOnly() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        // 第 5 层普通 git 仓库（deep-repo/a/b/c/d/repo/.git/HEAD）。
        try make(tmp.root, "deep-repo/a/b/c/d/repo/.git/HEAD", daysAgo: 20, bytes: 40)
        // 同样有 5 层路径，但第 4 层目录里只有文件或被跳过的依赖目录：没有未打开的普通目录。
        try make(tmp.root, "boundary-files/a/b/c/d/file.txt", daysAgo: 20)
        try make(tmp.root, "boundary-skipped/a/b/c/d/node_modules/pkg/index.js", daysAgo: 20)

        #expect(TempScanner.searchGitWorktree(tmp.url("deep-repo")) == .deeper)
        #expect(!TempScanner.containsGitWorktree(tmp.url("deep-repo")), "深度之外未知不是已确认工作树")
        #expect(TempScanner.searchGitWorktree(tmp.url("boundary-files")) == .none)
        #expect(TempScanner.searchGitWorktree(tmp.url("boundary-skipped")) == .none)

        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        let deep = try #require(byPath["deep-repo"])
        #expect(deep.hasGitRepository)
        #expect(!deep.isGitWorktree)
        #expect(!deep.isTooLargeToCheck)
        #expect(deep.isSelectable, "深度目录仍可选，只能移到废纸篓")
        #expect(!deep.isPreselected, "不算建议项")
        #expect(byPath["boundary-files"]?.hasGitRepository == false)
        #expect(byPath["boundary-files"]?.isPreselected == true)
        #expect(byPath["boundary-skipped"]?.hasGitRepository == false)
        #expect(byPath["boundary-skipped"]?.isPreselected == true)

        // 直接删除：即使伪造没有仓库标记也会被拒。
        let forged = TempItem(root: .shared, relativePath: "deep-repo", kind: .other, size: deep.size,
                              lastModified: .distantPast, isRecent: false, isPreselected: false)
        for item in [deep, forged] {
            let denied = scanner.trash([item], roots: [.shared: tmp.root], now: Date(),
                                       mutator: FakeTrashMutator(trash: trash.root), permanently: true)
            #expect(denied.moved.isEmpty)
            #expect(denied.skipped == 1)
            #expect(tmp.exists("deep-repo/a/b/c/d/repo/.git/HEAD"))
        }

        // 移到废纸篓：允许（可放回原处）。
        let moved = scanner.trash([deep], roots: [.shared: tmp.root], now: Date(),
                                  mutator: FakeTrashMutator(trash: trash.root))
        #expect(moved.moved.map(\.item.relativePath) == ["deep-repo"])
        #expect(!tmp.exists("deep-repo"))
    }

    @Test("清理多个临时文件时每个根只列举一次；伪造或改名的项仍被跳过；取消后不再继续")
    func trashListsEachRootOnceAndSupportsCancel() throws {
        let rootA = try TestDirectory(); defer { rootA.cleanup() }
        let rootB = try TestDirectory(); defer { rootB.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        for index in 0..<50 { try make(rootA.root, "item-\(index)/a.bin", daysAgo: 20) }
        try make(rootB.root, "user-0/a.bin", daysAgo: 20)
        try make(rootB.root, "user-1/a.bin", daysAgo: 20)

        let counts = RootListCounter()
        let base = scannerWithOldArrival()
        var scanner = scannerWithOldArrival()
        scanner.entriesProvider = { url, root in
            if let root { counts.bump(root) }
            return base.entries(in: url, kind: root)
        }
        let roots: [TempRoot: URL] = [.shared: rootA.root, .user: rootB.root]
        let items = base.scan(roots: roots, now: Date())
        try #require(items.count == 52)
        let forged = TempItem(root: .shared, relativePath: "missing-or-renamed", kind: .other, size: 100,
                              lastModified: .distantPast, isRecent: false, isPreselected: false)
        let result = scanner.trash(items + [forged], roots: roots, now: Date(),
                                   mutator: FakeTrashMutator(trash: trash.root))
        #expect(counts.count(.shared) == 1)
        #expect(counts.count(.user) == 1)
        #expect(result.moved.count == 52)
        #expect(result.skipped == 1)

        // 取消：处理两项后停止，剩余项不动。
        let cancelDir = try TestDirectory(); defer { cancelDir.cleanup() }
        let cancelTrash = try TestDirectory(); defer { cancelTrash.cleanup() }
        for index in 0..<5 { try make(cancelDir.root, "c-\(index)/a.bin", daysAgo: 20) }
        let cancelItems = base.scan(roots: [.shared: cancelDir.root], now: Date())
        let seen = TempCancelCounter()
        let cancelled = base.trash(cancelItems, roots: [.shared: cancelDir.root], now: Date(),
                                   mutator: FakeTrashMutator(trash: cancelTrash.root),
                                   onItem: { _ in seen.bump() },
                                   isCancelled: { seen.count >= 2 })
        #expect(cancelled.moved.count == 2)
        #expect(cancelled.skipped == 0)
    }

    @Test("直接删除临时文件到一半失败：重新量一遍，按实际删掉的记，不算跳过；一点没删掉则算跳过")
    func tempPartialPermanentDeleteAccountsFreedSize() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        try make(tmp.root, "partial/keep.bin", daysAgo: 20, bytes: 32_768)
        try make(tmp.root, "partial/drop.bin", daysAgo: 20, bytes: 65_536)
        try make(tmp.root, "untouched/a.bin", daysAgo: 20, bytes: 32_768)
        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        let partial = try #require(byPath["partial"])
        let untouched = try #require(byPath["untouched"])

        let partialResult = scanner.trash([partial], roots: [.shared: tmp.root], now: Date(),
                                          mutator: TempPartialMutator(deleteChild: "drop.bin"), permanently: true)
        #expect(partialResult.skipped == 0)
        let removal = try #require(partialResult.moved.first)
        #expect(!removal.isComplete)
        #expect(removal.trashPath.isEmpty)
        #expect(removal.freed > 0 && removal.freed < partial.size, "\(removal.freed) vs \(partial.size)")
        #expect(tmp.exists("partial/keep.bin"))
        #expect(!tmp.exists("partial/drop.bin"))

        let failedResult = scanner.trash([untouched], roots: [.shared: tmp.root], now: Date(),
                                         mutator: TempPartialMutator(deleteChild: nil), permanently: true)
        #expect(failedResult.moved.isEmpty)
        #expect(failedResult.skipped == 1)
        #expect(tmp.exists("untouched/a.bin"))
    }

    @Test("规则 5：里面有 git 工作树（.git 文件）的一行永远不能选，也不算建议项；动之前也会再查")
    func worktreeRowsAreNeverOffered() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        // Claude 会话里的 scratchpad/wt/<名字>/.git（第 4 层），和 /tmp 第一层的工作树。
        try make(tmp.root, "\(claude)/s/wt-session/scratchpad/wt/feature/.git", daysAgo: 10, bytes: 40)
        try make(tmp.root, "\(claude)/s/wt-session/scratchpad/wt/feature/src/main.rs", daysAgo: 10)
        try make(tmp.root, "bench-wt/.git", daysAgo: 20, bytes: 40)
        try make(tmp.root, "bench-wt/a.bin", daysAgo: 20)
        // 一个普通的 git 仓库（.git 是文件夹）和深处只有依赖的目录：不算工作树。
        try make(tmp.root, "clone/.git/HEAD", daysAgo: 20, bytes: 40)
        try make(tmp.root, "deps/node_modules/x/.git", daysAgo: 20, bytes: 40)

        let scanner = TempScanner()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        for path in ["\(claude)/s/wt-session", "bench-wt"] {
            let item = try #require(byPath[path])
            #expect(item.isGitWorktree, "\(path)")
            #expect(!item.isSelectable)
            #expect(!item.isPreselected)
        }
        // 普通仓库不是工作树（不拦住勾选），但另有标记：不算建议项、不能直接删除（见 gitRepositoryRowsAreTrashOnly）。
        #expect(byPath["clone"]?.isGitWorktree == false)
        #expect(byPath["clone"]?.hasGitRepository == true)
        #expect(byPath["deps"]?.isGitWorktree == false, "依赖里不找")
        #expect(byPath["deps"]?.hasGitRepository == false, "依赖里不找")

        // 就算有人硬把它交给清理（比如扫描后才变成工作树）：动之前再查一遍，不动。
        let forged = TempItem(root: .shared, relativePath: "bench-wt", kind: .other, size: 1, lastModified: .distantPast,
                              isRecent: false, isPreselected: false)
        let result = scanner.trash([forged], roots: [.shared: tmp.root], now: Date(), mutator: FakeTrashMutator(trash: trash.root))
        #expect(result.moved.isEmpty)
        #expect(tmp.exists("bench-wt/.git"))
        #expect(TempScanner.containsGitWorktree(tmp.url("\(claude)/s/wt-session")))
        #expect(!TempScanner.containsGitWorktree(tmp.url("\(claude)/s/wt-session"), depth: 2), "超过层数不找")
    }

    @Test("规则 5：里面有普通 git 仓库（.git 是文件夹）的一行不算建议项，只能移到废纸篓、不能直接删除；动之前也会再查")
    func gitRepositoryRowsAreTrashOnly() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        // 二十天没动的克隆（第一层）、会话 scratchpad 深处的仓库、依赖里的 .git、还有一个普通文件夹。
        try make(tmp.root, "clone/.git/HEAD", daysAgo: 20, bytes: 40)
        try make(tmp.root, "clone/src/main.rs", daysAgo: 20)
        try make(tmp.root, "\(claude)/s/old-session/scratchpad/repo/.git/HEAD", daysAgo: 10, bytes: 40)
        try make(tmp.root, "deps/node_modules/x/.git/HEAD", daysAgo: 20, bytes: 40)
        try make(tmp.root, "plain/x.bin", daysAgo: 20)

        #expect(TempScanner.searchGitWorktree(tmp.url("clone")) == .repository)
        #expect(!TempScanner.containsGitWorktree(tmp.url("clone")), "普通仓库不是工作树")
        #expect(TempScanner.searchGitWorktree(tmp.url("deps")) == .none)
        #expect(TempScanner.searchGitWorktree(tmp.url("plain")) == .none)

        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        let clone = try #require(byPath["clone"])
        #expect(clone.hasGitRepository)
        #expect(!clone.isGitWorktree)
        #expect(clone.isSelectable, "能选，但只能移到废纸篓")
        #expect(!clone.isPreselected, "没推送的提交只在本地：不算建议项")
        let session = try #require(byPath["\(claude)/s/old-session"])
        #expect(session.hasGitRepository)
        #expect(!session.isPreselected)
        #expect(byPath["deps"]?.hasGitRepository == false)
        #expect(byPath["deps"]?.isPreselected == true)
        #expect(byPath["plain"]?.hasGitRepository == false)
        #expect(byPath["plain"]?.isPreselected == true)

        // 直接删除：动之前再查一遍，不动（就算这一项被伪造成没有仓库标记）。
        let forged = TempItem(root: .shared, relativePath: "clone", kind: .other, size: 1, lastModified: .distantPast,
                              isRecent: false, isPreselected: false)
        for item in [clone, forged] {
            let denied = scanner.trash([item], roots: [.shared: tmp.root], now: Date(),
                                       mutator: FakeTrashMutator(trash: trash.root), permanently: true)
            #expect(denied.moved.isEmpty)
            #expect(denied.skipped == 1)
            #expect(tmp.exists("clone/.git/HEAD"))
        }

        // 移到废纸篓：可以（放回原处能找回）。
        let mutator = FakeTrashMutator(trash: trash.root)
        let result = scanner.trash([clone], roots: [.shared: tmp.root], now: Date(), mutator: mutator)
        #expect(result.moved.map(\.item.relativePath) == ["clone"])
        #expect(!tmp.exists("clone"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: trash.root.path).count == 1)

        // 仓库藏在没找完的地方：照旧当作可能有工作树，直接删除和移到废纸篓都不动。
        var narrow = scanner
        narrow.worktreeBudget = 1
        let wide = TempItem(root: .shared, relativePath: "plain", kind: .other, size: 1, lastModified: .distantPast,
                            isRecent: false, isPreselected: false)
        try make(tmp.root, "plain/a/b.bin", daysAgo: 20)
        #expect(narrow.trash([wide], roots: [.shared: tmp.root], now: Date(), mutator: mutator).moved.isEmpty)
    }

    @Test("规则 6、4：会话目录项太多看不完：当作还在用，不能选、不算建议项；动之前看不完也不动")
    func sessionTooLargeToCheckIsNeverOffered() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        // 十天没动的一堆文件，深处有一个刚写的；上限 3 项，看不完。
        for index in 0..<6 { try make(tmp.root, "\(claude)/s/huge/old/\(index).bin", daysAgo: 10) }
        try make(tmp.root, "\(claude)/s/huge/zz/deep/now.log", daysAgo: 0.1)
        try age(tmp.root, "\(claude)/s/huge/zz/deep", daysAgo: 10)
        // 只有一项、十天没动：看得完，能选。
        try make(tmp.root, "\(claude)/s/small/x.bin", daysAgo: 10)

        var scanner = scannerWithOldArrival()
        scanner.deepLimit = 3
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        let huge = try #require(byPath["\(claude)/s/huge"])
        #expect(huge.isTooLargeToCheck)
        #expect(huge.isRecent, "看不完当作刚改过")
        #expect(!huge.isSelectable)
        #expect(!huge.isPreselected)
        #expect(byPath["\(claude)/s/small"]?.isTooLargeToCheck == false)
        #expect(byPath["\(claude)/s/small"]?.isSelectable == true)
        #expect(TempScanner.deepLastModified(tmp.url("\(claude)/s/huge"), limit: 3) == nil)
        #expect(TempScanner.deepLastModified(tmp.url("\(claude)/s/small"), limit: 3) != nil)
        #expect(TempScanner.deepScanLimit == 50_000)

        // 扫描时看得完（两天没动、能选），动之前那次看不完：不动。
        for index in 0..<6 { try make(tmp.root, "\(claude)/s/grown/x/\(index).bin", daysAgo: 2) }
        let offered = try #require(scannerWithOldArrival().scan(roots: [.shared: tmp.root], now: Date())
            .first { $0.relativePath == "\(claude)/s/grown" })
        #expect(offered.isSelectable)
        let result = scanner.trash([offered], roots: [.shared: tmp.root], now: Date(),
                                   mutator: FakeTrashMutator(trash: trash.root), permanently: true)
        #expect(result.moved.isEmpty)
        #expect(result.skipped == 1)
        #expect(tmp.exists("\(claude)/s/grown/x/0.bin"))
    }

    @Test("规则 5、4：找工作树时文件夹太多找不完：当作可能有，不能选、不算建议项；动之前找不完也不动")
    func worktreeSearchOverBudgetIsNeverOffered() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        // 第一层六个文件夹，工作树藏在第 3 层；上限 3 个文件夹，第一层都没看完就停了。
        for index in 0..<6 { try make(tmp.root, "wide/d\(index)/x.bin", daysAgo: 20) }
        try make(tmp.root, "wide/d5/sub/feature/.git", daysAgo: 20, bytes: 40)
        try age(tmp.root, "wide/d5/sub/feature", daysAgo: 20)
        // 只有一个文件：找得完，没有工作树。
        try make(tmp.root, "narrow/x.bin", daysAgo: 20)

        var scanner = scannerWithOldArrival()
        scanner.worktreeBudget = 3
        #expect(TempScanner.searchGitWorktree(tmp.url("wide"), budget: 3) == .unknown)
        #expect(TempScanner.containsGitWorktree(tmp.url("wide"), budget: 3), "找不完当作可能有")
        #expect(TempScanner.searchGitWorktree(tmp.url("wide")) == .found)
        #expect(TempScanner.searchGitWorktree(tmp.url("narrow"), budget: 3) == .none)
        #expect(TempScanner.worktreeSearchBudget == 5_000)

        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        let wide = try #require(byPath["wide"])
        #expect(wide.isTooLargeToCheck)
        #expect(!wide.isGitWorktree)
        #expect(!wide.isSelectable)
        #expect(!wide.isPreselected)
        #expect(byPath["narrow"]?.isSelectable == true)
        #expect(byPath["narrow"]?.isPreselected == true)

        // 扫描时找得完（没有工作树、能选），动之前那次找不完：不动。
        for index in 0..<6 { try make(tmp.root, "grown/d\(index)/x.bin", daysAgo: 20) }
        let offered = try #require(scannerWithOldArrival().scan(roots: [.shared: tmp.root], now: Date())
            .first { $0.relativePath == "grown" })
        #expect(offered.isSelectable)
        let result = scanner.trash([offered], roots: [.shared: tmp.root], now: Date(),
                                   mutator: FakeTrashMutator(trash: trash.root), permanently: true)
        #expect(result.moved.isEmpty)
        #expect(tmp.exists("grown/d0/x.bin"))
    }

    @Test("规则 5：.git 文件指向的仓库跟着临时项一起没了（或本来就在项里）时按普通仓库对待：不算建议项、只能移到废纸篓")
    func deadGitdirIsTrashOnlyInsteadOfBlocked() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let outside = try TestDirectory(); defer { outside.cleanup() }
        /// 在文件夹里放一个数据文件和一个 .git 文件。
        func writeGitFile(_ folder: String, _ contents: String) throws {
            try make(tmp.root, "\(folder)/src/main.rs", daysAgo: 20)
            try Data(contents.utf8).write(to: tmp.url("\(folder)/.git"))
            try age(tmp.root, "\(folder)/.git", daysAgo: 20)
        }
        // 源仓库被删：gitdir 指向一个不存在的位置。
        try writeGitFile("orphan-wt", "gitdir: \(tmp.root.path)/nowhere/.git/worktrees/orphan-wt\n")
        // 脚本在一个临时文件夹里同时建了仓库和工作树：gitdir 指回自己这个项（相对路径）。
        try writeGitFile("self-wt", "gitdir: repo/.git/worktrees/self-wt\n")
        try make(tmp.root, "self-wt/repo/data.bin", daysAgo: 20)
        // 对照：活仓库在外面的工作树照样挡住。
        try FileManager.default.createDirectory(at: outside.url("repo/.git/worktrees/live-wt"), withIntermediateDirectories: true)
        try writeGitFile("live-wt", "gitdir: \(outside.root.path)/repo/.git/worktrees/live-wt\n")
        // 同一个项里既有死链、又有指向外面活仓库的 .git：还要继续找，不能因为死链就放行。
        try make(tmp.root, "mixed/sub/data.bin", daysAgo: 20)
        try Data("gitdir: \(tmp.root.path)/gone/.git\n".utf8).write(to: tmp.url("mixed/.git"))
        try Data("gitdir: \(outside.root.path)/repo/.git/worktrees/live-wt\n".utf8)
            .write(to: tmp.url("mixed/sub/.git"))

        #expect(TempScanner.searchGitWorktree(tmp.url("orphan-wt")) == .repository)
        #expect(TempScanner.searchGitWorktree(tmp.url("self-wt")) == .repository)
        #expect(TempScanner.searchGitWorktree(tmp.url("live-wt")) == .found)
        #expect(TempScanner.searchGitWorktree(tmp.url("mixed")) == .found, "死链之后还要继续找")

        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        for path in ["orphan-wt", "self-wt"] {
            let item = try #require(byPath[path])
            #expect(!item.isGitWorktree, "\(path)")
            #expect(item.hasGitRepository, "\(path)")
            #expect(item.isSelectable, "\(path)：不能再灰着永远清不掉")
            #expect(!item.isPreselected, "\(path)：可能有只在本地的提交")
        }
        #expect(byPath["live-wt"]?.isGitWorktree == true)
        #expect(byPath["live-wt"]?.isSelectable == false)
        #expect(byPath["mixed"]?.isGitWorktree == true)

        // 直接删除：不行（按普通仓库的规矩）。移到废纸篓：可以。
        let orphan = try #require(byPath["orphan-wt"])
        let denied = scanner.trash([orphan], roots: [.shared: tmp.root], now: Date(),
                                   mutator: FakeTrashMutator(trash: trash.root), permanently: true)
        #expect(denied.moved.isEmpty)
        #expect(tmp.exists("orphan-wt/src/main.rs"))
        let moved = scanner.trash([orphan], roots: [.shared: tmp.root], now: Date(),
                                  mutator: FakeTrashMutator(trash: trash.root))
        #expect(moved.moved.map(\.item.relativePath) == ["orphan-wt"])
        #expect(!tmp.exists("orphan-wt"))
    }

    @Test("规则 5：读不懂的 .git、外接磁盘没连接的 .git 一律当作活工作树（不确定就不动）")
    func unreadableGitdirStaysBlocked() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        // 读不懂的内容。
        try make(tmp.root, "garbage/data.bin", daysAgo: 20)
        try Data("not a gitdir line\n".utf8).write(to: tmp.url("garbage/.git"))
        // 外接磁盘没连接：目标不存在，但在 /Volumes 上，那边的工作树可能还活着。
        try make(tmp.root, "disk/data.bin", daysAgo: 20)
        try Data("gitdir: /Volumes/TidyMacNoSuchDisk/wt/.git/worktrees/disk\n".utf8).write(to: tmp.url("disk/.git"))

        #expect(TempScanner.searchGitWorktree(tmp.url("garbage")) == .found)
        #expect(TempScanner.searchGitWorktree(tmp.url("disk")) == .found)
    }

    @Test("规则 5：TCC 保护目录返回 ENOENT 且上级无法列举时，不能把活工作树误判为死链")
    func tccProtectedParentEnoentStaysBlocked() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let wtDir = tmp.url("wt")
        try FileManager.default.createDirectory(at: wtDir, withIntermediateDirectories: true)
        let gitFile = wtDir.appendingPathComponent(".git")
        try Data("gitdir: /Users/tester/Documents/GitHub/repo/.git/worktrees/wt\n".utf8).write(to: gitFile)

        // 模拟 macOS TCC 行为：上级存在且 lstat 成功，但里面存在的东西返回 ENOENT，且上级目录无法列举。
        let tccLstat: (String) -> DevCacheScanner.PathStatResult = { path in
            switch path {
            case "/Users", "/Users/tester", "/Users/tester/Documents":
                return .exists(S_IFDIR | 0o755)
            default:
                return .failed(ENOENT)
            }
        }
        #expect(
            !TempScanner.isDeadOrSelfContainedGitdir(
                gitFile,
                searchRoot: wtDir,
                lstatMode: tccLstat,
                canListDirectory: { _ in false }
            ),
            "上级列不出来时不能信任 ENOENT，必须当作活工作树"
        )
        // 对照：同一路径在上级可以列举时，ENOENT 才可信（源仓库确实被删了）。
        #expect(
            TempScanner.isDeadOrSelfContainedGitdir(
                gitFile,
                searchRoot: wtDir,
                lstatMode: tccLstat,
                canListDirectory: { $0 == "/Users/tester/Documents" }
            )
        )
    }

    @Test("规则 9：有程序正从这个临时文件夹里运行（可执行文件、参数、工作目录）就不动；进程表读不出来时不整批挡住")
    func runningProgramInTempFolderIsNeverTouched() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(tmp.root, "dev-server/data.bin", daysAgo: 30)
        try make(tmp.root, "idle-job/data.bin", daysAgo: 30)
        let folder = tmp.url("dev-server")
        let real = folder.resolvingSymlinksInPath().path

        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        let server = try #require(byPath["dev-server"])
        let idle = try #require(byPath["idle-job"])
        #expect(server.isPreselected && idle.isPreselected, "对照：没有进程时都是建议项")

        // 工作目录在里面（自定义二进制，不是解释器）。
        let cases: [(String, [DevCacheScanner.ProcessUsage])] = [
            ("工作目录", [DevCacheScanner.ProcessUsage(executable: "/usr/bin/env", argumentPaths: [], workingDirectory: real)]),
            ("可执行文件", [DevCacheScanner.ProcessUsage(executable: folder.appendingPathComponent("bin/server").path,
                                                       argumentPaths: [], workingDirectory: "/")]),
            ("参数", [DevCacheScanner.ProcessUsage(executable: "/usr/bin/env",
                                                 argumentPaths: [folder.appendingPathComponent("data/db").path],
                                                 workingDirectory: "/")]),
        ]
        for (label, usages) in cases {
            var busy = scanner
            busy.runningProcessUsage = { usages }
            for permanently in [false, true] {
                let result = busy.trash([server], roots: [.shared: tmp.root], now: Date(),
                                        mutator: FakeTrashMutator(trash: trash.root), permanently: permanently)
                #expect(result.moved.isEmpty, "\(label) permanently=\(permanently)")
                #expect(result.skipped == 1, "\(label) permanently=\(permanently)")
                #expect(tmp.exists("dev-server"), "\(label) permanently=\(permanently)")
            }
        }

        // 进程表读不出来（nil）：不整批挡住，照常处理（同项目构建产物那一页）。
        var unknown = scanner
        unknown.runningProcessUsage = { nil }
        let allowed = unknown.trash([server], roots: [.shared: tmp.root], now: Date(),
                                    mutator: FakeTrashMutator(trash: trash.root), permanently: true)
        #expect(allowed.moved.map(\.item.relativePath) == ["dev-server"])
        #expect(!tmp.exists("dev-server"))

        // 用别的文件夹的进程不挡。
        var elsewhere = scanner
        elsewhere.runningProcessUsage = { [DevCacheScanner.ProcessUsage(executable: "/usr/bin/env", argumentPaths: [],
                                                                        workingDirectory: tmp.root.path)] }
        let other = elsewhere.trash([idle], roots: [.shared: tmp.root], now: Date(),
                                    mutator: FakeTrashMutator(trash: trash.root), permanently: true)
        #expect(other.moved.map(\.item.relativePath) == ["idle-job"], "只按这个文件夹判断，不按根")
    }

    @Test("规则 5：扫描和清理期间要持有个人文件夹会话，才能判断源仓库还在不在（否则死工作树永远清不掉）")
    @MainActor
    func tempModelHoldsHomeSessionWhileCheckingWorktrees() async throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        // 一个工作树：.git 指向个人文件夹里已经不存在的仓库（仓库被删，登记也被清掉）。
        try make(tmp.root, "orphan-wt/src/main.rs", daysAgo: 20)
        try Data("gitdir: \(home.root.path)/code/proj/.git/worktrees/orphan-wt\n".utf8)
            .write(to: tmp.url("orphan-wt/.git"))
        try age(tmp.root, "orphan-wt/.git", daysAgo: 20)

        let session = CountingHomeSession(home: home.root)
        let scanProbe = HomeSessionProbe()
        let trashProbe = HomeSessionProbe()
        var scanner = scannerWithOldArrival()
        // 量大小发生在扫描的工作线程里：那一刻个人文件夹会话必须是开着的。
        scanner.sizer = { url, isCancelled in
            scanProbe.note(isOpen: session.isOpen)
            return DevCacheScanner.allocatedSize(url, isCancelled: isCancelled)
        }
        let model = TempFilesModel(
            access: CleanupCancellationTests.FakeTempAccess(shared: tmp.root),
            homeAccess: session,
            requestAccess: { _ in false },
            mutator: SessionRecordingMutator(base: FakeTrashMutator(trash: trash.root),
                                             probe: trashProbe, session: session),
            scanner: scanner,
            logStore: DevCleanupLog(url: trash.url("log.json"))
        )
        await model.scan()
        #expect(scanProbe.sawOpen, "扫描期间要开着个人文件夹会话，才能列出 ~ 里的源仓库")
        #expect(session.beginCount > 0)
        #expect(session.beginCount == session.endCount, "扫描结束后会话要关掉")
        #expect(!session.isOpen)
        #expect(model.hasHomeAccess)

        let orphan = try #require(model.items.first { $0.relativePath == "orphan-wt" })
        #expect(orphan.isSelectable, "源仓库确实没了：按普通仓库对待，可以移到废纸篓")

        await model.trash(ids: [orphan.id])
        #expect(trashProbe.sawOpen, "清理前会再查一遍工作树，那一刻会话也要开着")
        #expect(session.beginCount == session.endCount, "清理结束后会话也要关掉")
        #expect(!session.isOpen)
        #expect(!tmp.exists("orphan-wt"))
    }

    @Test("规则 5：没授权个人文件夹时，工作树那一行不说「去 Git 工作树里清理」（那里清不掉）")
    func worktreeRowTextWithoutHomeAccess() {
        let item = TempItem(root: .shared, relativePath: "foo-wt", kind: .other, size: 10,
                            lastModified: Date(), isRecent: false, isPreselected: false, isGitWorktree: true)
        #expect(TempFilesView.detail(item, hasHomeAccess: true).contains("「Git 工作树」里清理"))
        let without = TempFilesView.detail(item, hasHomeAccess: false)
        #expect(!without.contains("请在「Git 工作树」里清理"), "\(without)")
        #expect(without.contains("授权个人文件夹"), "\(without)")
    }

    @Test("规则 7：系统临时文件夹是沙盒里的「…/T/<bundle ID>」时用上一级")    func userTempFolderDropsBundleID() {
        let base = "/var/folders/hv/abc123/T"
        #expect(TempRoot.userTempPath(base + "/com.mammut.TidyMac/", bundleID: "com.mammut.TidyMac") == base)
        #expect(TempRoot.userTempPath(base + "/", bundleID: "com.mammut.TidyMac") == base)
        #expect(TempRoot.userTempPath(base + "/com.other.app", bundleID: "com.mammut.TidyMac") == base + "/com.other.app")
        #expect(TempRoot.userTempPath(base, bundleID: nil) == base)
    }

    @Test("同时量的项不超过上限，每一项都量到且只量一次")
    func boundedParallelism() {
        let probe = ConcurrencyProbe()
        BoundedParallel.forEach(count: 40, maxConcurrent: 3) { index in
            probe.enter()
            usleep(2_000)
            probe.leave(index)
        }
        #expect(probe.peak <= 3)
        #expect(probe.seen.sorted() == Array(0..<40))
        #expect(TempScanner.maxParallel == 3)
    }
}

/// 记下每个临时根被列举了几次。
private final class RootListCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [TempRoot: Int] = [:]
    func bump(_ root: TempRoot) { lock.withLock { counts[root, default: 0] += 1 } }
    func count(_ root: TempRoot) -> Int { lock.withLock { counts[root, default: 0] } }
}

private final class TempCancelCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

/// 直接删除时删掉一个子文件后报错（或什么也不删就报错）。
private struct TempPartialMutator: FileSystemMutating {
    let deleteChild: String?
    func moveWithoutOverwrite(from: URL, to: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
    func createDirectory(at url: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
    func moveToTrash(_ url: URL) throws -> URL { throw FileSystemMutationError.trashUnavailable }
    func removePermanently(_ url: URL) throws {
        if let deleteChild {
            try FileManager.default.removeItem(at: url.appendingPathComponent(deleteChild))
        }
        throw FileSystemMutationError.operationRejected(EACCES)
    }
}

/// 计数的假个人文件夹授权：记下会话开了几次、关了几次、现在开着没有。
private final class CountingHomeSession: DevRootAccessing, @unchecked Sendable {
    private let lock = NSLock()
    let home: URL
    private var open = 0
    private var begins = 0
    private var ends = 0

    init(home: URL) { self.home = home }

    var hasHomeAccess: Bool { true }
    var isOpen: Bool { lock.withLock { open > 0 } }
    var beginCount: Int { lock.withLock { begins } }
    var endCount: Int { lock.withLock { ends } }

    func grantedRoots() -> Set<DevRoot> { Set(DevRoot.allCases) }
    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? { nil }

    func beginHome() -> (url: URL, end: @Sendable () -> Void)? {
        lock.withLock { open += 1; begins += 1 }
        return (home, { [weak self] in
            self?.lock.withLock { self?.open -= 1; self?.ends += 1 }
        })
    }
}

/// 记下某个动作发生时个人文件夹会话开着没有。
private final class HomeSessionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false

    func note(isOpen: Bool) { if isOpen { lock.withLock { opened = true } } }
    var sawOpen: Bool { lock.withLock { opened } }
}

/// 在移到废纸篓的那一刻记下个人文件夹会话开着没有。
private struct SessionRecordingMutator: FileSystemMutating {
    let base: FakeTrashMutator
    let probe: HomeSessionProbe
    let session: CountingHomeSession

    func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func removePermanently(_ url: URL) throws { try base.removePermanently(url) }
    func moveToTrash(_ url: URL) throws -> URL {
        probe.note(isOpen: session.isOpen)
        return try base.moveToTrash(url)
    }
}

/// 记下同时在跑的有几个、最多几个、跑过哪些。
final class ConcurrencyProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private(set) var peak = 0
    private(set) var seen: [Int] = []

    func enter() { lock.withLock { running += 1; peak = max(peak, running) } }
    func leave(_ index: Int) { lock.withLock { running -= 1; seen.append(index) } }
}

@Suite("清理结果那一行：没动的项目要说出来")
@MainActor
struct CleanupResultLineTests {
    private func temp(_ moved: Int, _ skipped: Int, permanently: Bool, incomplete: Int = 0)
        -> (moved: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int) {
        (moved, moved == 0 ? 0 : 2_048, skipped, permanently, incomplete)
    }

    private func artifact(_ removed: Int, _ skipped: Int, permanently: Bool, incomplete: Int = 0)
        -> (removed: Int, freed: Int64, skipped: Int, permanently: Bool, incomplete: Int) {
        (removed, removed == 0 ? 0 : 2_048, skipped, permanently, incomplete)
    }

    @Test("临时文件：全部移动了，没有「没有动」的提示，对勾")
    func tempAllMoved() {
        for permanently in [false, true] {
            let result = temp(3, 0, permanently: permanently)
            let text = TempFilesView.resultText(result)
            #expect(text.contains("3 项"), "\(text)")
            #expect(!text.contains("没有动") && !text.contains("没有移动任何") && !text.contains("没有删除任何"), "\(text)")
            #expect(TempFilesView.resultSymbol(result) == "checkmark.circle")
        }
    }

    @Test("临时文件：部分没动，写出有几项没动，警告图标")
    func tempPartlySkipped() {
        let trash = temp(2, 1, permanently: false)
        let trashText = TempFilesView.resultText(trash)
        #expect(trashText.contains("已把 2 项") && trashText.contains("废纸篓"), "\(trashText)")
        #expect(trashText.contains("有 1 项没有动"), "\(trashText)")
        #expect(TempFilesView.resultSymbol(trash) == "exclamationmark.triangle")

        let gone = temp(2, 4, permanently: true)
        let goneText = TempFilesView.resultText(gone)
        #expect(goneText.contains("已删除 2 项") && goneText.contains("有 4 项没有动"), "\(goneText)")
        #expect(TempFilesView.resultSymbol(gone) == "exclamationmark.triangle")
    }

    @Test("临时文件：一项都没动，不能写「已把 0 项」，警告图标")
    func tempAllSkipped() {
        let trash = temp(0, 3, permanently: false)
        let trashText = TempFilesView.resultText(trash)
        #expect(trashText.contains("没有移动任何项目") && trashText.contains("有 3 项没有动"), "\(trashText)")
        #expect(!trashText.contains("已把") && !trashText.contains("废纸篓，清空"), "\(trashText)")
        #expect(TempFilesView.resultSymbol(trash) == "exclamationmark.triangle")

        let gone = temp(0, 3, permanently: true)
        let goneText = TempFilesView.resultText(gone)
        #expect(goneText.contains("没有删除任何项目") && goneText.contains("有 3 项没有动"), "\(goneText)")
        #expect(!goneText.contains("已删除"), "\(goneText)")
        #expect(TempFilesView.resultSymbol(gone) == "exclamationmark.triangle")
    }

    @Test("临时文件：没删干净的提示保留，图标是警告")
    func tempIncompleteStillShown() {
        let result = temp(2, 0, permanently: true, incomplete: 1)
        let text = TempFilesView.resultText(result)
        #expect(text.contains("已删除 2 项") && text.contains("其中 1 项没删干净"), "\(text)")
        #expect(TempFilesView.resultSymbol(result) == "exclamationmark.triangle")
    }

    @Test("构建产物：全部移动了，对勾；部分没动、全部没动，写明并用警告图标；两种模式都一样")
    func artifactResults() {
        for permanently in [false, true] {
            let all = artifact(3, 0, permanently: permanently)
            let allText = ProjectArtifactsView.resultText(all)
            #expect(allText.contains("3 项") && !allText.contains("没有动") && !allText.contains("没有移动任何") && !allText.contains("没有删除任何"), "\(allText)")
            #expect(ProjectArtifactsView.resultSymbol(all) == "checkmark.circle")

            let some = artifact(2, 1, permanently: permanently)
            let someText = ProjectArtifactsView.resultText(some)
            #expect(someText.contains("2 项") && someText.contains("有 1 项没有动"), "\(someText)")
            #expect(ProjectArtifactsView.resultSymbol(some) == "exclamationmark.triangle")

            let none = artifact(0, 2, permanently: permanently)
            let noneText = ProjectArtifactsView.resultText(none)
            #expect(noneText.contains(permanently ? "没有删除任何项目" : "没有移动任何项目"), "\(noneText)")
            #expect(noneText.contains("有 2 项没有动"), "\(noneText)")
            #expect(!noneText.contains("已把") && !noneText.contains("已删除"), "\(noneText)")
            #expect(ProjectArtifactsView.resultSymbol(none) == "exclamationmark.triangle")
        }
    }

    @Test("列表清空后仍保留结果摘要与最近清理记录")
    func emptyListKeepsResultAndLogVisible() {
        let withResult = CleanupListVisibility.resolve(itemsEmpty: true, isScanning: false, hasResult: true, hasLog: false)
        #expect(withResult.showEmptyState && withResult.showResult && !withResult.showLog && withResult.usesListContainer)

        let withLog = CleanupListVisibility.resolve(itemsEmpty: true, isScanning: false, hasResult: false, hasLog: true)
        #expect(withLog.showEmptyState && !withLog.showResult && withLog.showLog && withLog.usesListContainer)

        let plainEmpty = CleanupListVisibility.resolve(itemsEmpty: true, isScanning: false, hasResult: false, hasLog: false)
        #expect(plainEmpty.showEmptyState && !plainEmpty.showResult && !plainEmpty.showLog && !plainEmpty.usesListContainer)

        let nonEmpty = CleanupListVisibility.resolve(itemsEmpty: false, isScanning: false, hasResult: true, hasLog: true)
        #expect(!nonEmpty.showEmptyState && nonEmpty.showResult && nonEmpty.showLog && nonEmpty.usesListContainer)
    }

    @Test("构建产物：没删干净的提示仍然保留，图标仍是警告")
    func artifactIncompleteStillShown() {
        let result = artifact(2, 0, permanently: true, incomplete: 1)
        let text = ProjectArtifactsView.resultText(result)
        #expect(text.contains("已删除 2 项") && text.contains("其中 1 项没删干净"), "\(text)")
        #expect(ProjectArtifactsView.resultSymbol(result) == "exclamationmark.triangle")
    }
}

@MainActor
@Suite("临时文件：删除的优先级")
struct TempDeletionPriorityTests {
    private func make(_ root: URL, _ name: String) throws {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(count: 2_000).write(to: dir.appendingPathComponent("data.bin"))
        let date = Date().addingTimeInterval(-10 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: dir.appendingPathComponent("data.bin").path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: dir.path)
    }

    /// 回拨 mtime 改不了 ctime，测「旧项」时注入很早的到达时间。
    private func scannerWithOldArrival() -> TempScanner {
        var scanner = TempScanner()
        scanner.arrivalDate = { _ in .distantPast }
        return scanner
    }

    @Test("直接删除按低优先级跑；移到废纸篓只是改名，保持用户发起的优先级")
    func deletionPriority() async throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(tmp.root, "old-build.abc")
        try make(tmp.root, "old-build.def")
        let mutator = PriorityRecordingMutator(trash: trash.root)
        let model = TempFilesModel(access: CleanupCancellationTests.FakeTempAccess(shared: tmp.root),
                                   requestAccess: { _ in false }, mutator: mutator,
                                   scanner: scannerWithOldArrival(),
                                   logStore: DevCleanupLog(url: trash.root.appendingPathComponent("temp-log.json")))
        await model.scan()
        let ids = model.items.filter(\.isSelectable).map(\.id).sorted()
        try #require(ids.count == 2)

        await model.trash(ids: [ids[0]], permanently: true)
        #expect(mutator.permanentPriorities.count == 1)
        #expect(mutator.permanentPriorities.allSatisfy { $0 <= .utility }, "直接删除要在 .utility 或更低")
        #expect(mutator.trashPriorities.isEmpty)

        await model.trash(ids: [ids[1]], permanently: false)
        #expect(mutator.trashPriorities.count == 1)
        #expect(mutator.trashPriorities.allSatisfy { $0 == .userInitiated })
    }

    @Test("裸 git 仓库（HEAD 文件 + objects/ + refs/）：最外层和子目录都认作 repository，不算建议项也不能直接删除")
    func bareGitRepositoryTreatedAsRepository() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let old = Date().addingTimeInterval(-20 * 86_400)
        func makeBare(_ relative: String) throws -> URL {
            let repo = tmp.root.appendingPathComponent(relative, isDirectory: true)
            try FileManager.default.createDirectory(at: repo.appendingPathComponent("objects"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: repo.appendingPathComponent("refs"), withIntermediateDirectories: true)
            let head = repo.appendingPathComponent("HEAD")
            try Data("ref: refs/heads/main\n".utf8).write(to: head)
            for item in [head, repo.appendingPathComponent("objects"), repo.appendingPathComponent("refs"), repo] {
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: item.path)
            }
            return repo
        }
        let outer = try makeBare("bare.git")
        let nested = try makeBare("holder/sub.git")
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: tmp.url("holder").path)

        #expect(TempScanner.searchGitWorktree(outer) == .repository)
        #expect(TempScanner.searchGitWorktree(tmp.url("holder")) == .repository)

        let scanner = scannerWithOldArrival()
        let items = scanner.scan(roots: [.shared: tmp.root], now: Date())
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.relativePath, $0) })
        let outerItem = try #require(byName["bare.git"])
        let holderItem = try #require(byName["holder"])
        #expect(outerItem.hasGitRepository && !outerItem.isPreselected)
        #expect(holderItem.hasGitRepository && !holderItem.isPreselected)

        let blocked = scanner.trash([outerItem, holderItem], roots: [.shared: tmp.root], now: Date(),
                                    mutator: FakeTrashMutator(trash: trash.root), permanently: true)
        #expect(blocked.moved.isEmpty && blocked.skipped == 2)
        #expect(FileManager.default.fileExists(atPath: outer.path))
        #expect(FileManager.default.fileExists(atPath: nested.path))

        let trashed = scanner.trash([outerItem, holderItem], roots: [.shared: tmp.root], now: Date(),
                                    mutator: FakeTrashMutator(trash: trash.root), permanently: false)
        #expect(trashed.moved.count == 2)
    }

    @Test("临时文件模块缓存：每项移走前现查编译器，中途开始编译就跳过剩下的")
    func moduleCacheRechecksCompilerPerItem() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let old = Date().addingTimeInterval(-20 * 86_400)
        for name in ["OLD1", "OLD2"] {
            let dir = tmp.root.appendingPathComponent("clang/ModuleCache/\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("data.pcm")
            try Data(count: 4_096).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)
        }
        var scanner = TempScanner()
        scanner.compilerRunning = { false }
        let items = scanner.scan(roots: [.userCache: tmp.root], now: Date()).sorted { $0.name < $1.name }
        #expect(items.count == 2)

        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var compiling = false
            func start() { lock.withLock { compiling = true } }
            var isCompiling: Bool { lock.withLock { compiling } }
        }
        struct StartCompileMutator: FileSystemMutating {
            let base: FakeTrashMutator
            let onMove: @Sendable () -> Void
            func moveToTrash(_ url: URL) throws -> URL {
                let moved = try base.moveToTrash(url)
                onMove()
                return moved
            }
            func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
            func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
        }

        let flag = Flag()
        scanner.compilerRunning = { flag.isCompiling }
        let result = scanner.trash(items, roots: [.userCache: tmp.root], now: Date(),
                                   mutator: StartCompileMutator(base: FakeTrashMutator(trash: trash.root), onMove: { flag.start() }))
        #expect(result.moved.map(\.item.name) == ["OLD1"])
        #expect(result.skipped == 1)
        #expect(tmp.exists("clang/ModuleCache/OLD2"))
    }

    @Test("临时文件直接删除部分失败且扫描后变大过：按删除前刚量的大小计算腾出并标没删干净")
    func partialPermanentDeleteAfterGrowthReportsActualFreed() throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let dir = tmp.root.appendingPathComponent("grow-dir", isDirectory: true)
        let old = Date().addingTimeInterval(-20 * 86_400)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, count) in [("keep.bin", 32_768), ("drop.bin", 65_536)] {
            let file = dir.appendingPathComponent(name)
            try Data(repeating: 1, count: count).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        }
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)

        let scanner = scannerWithOldArrival()
        let item = try #require(scanner.scan(roots: [.shared: tmp.root], now: Date()).first)
        // 扫描后变大过，保持旧时间戳。
        let extra = dir.appendingPathComponent("grown.bin")
        try Data(repeating: 2, count: 262_144).write(to: extra)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: extra.path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)

        struct HalfwayDropMutator: FileSystemMutating {
            func moveWithoutOverwrite(from: URL, to: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
            func createDirectory(at url: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
            func moveToTrash(_ url: URL) throws -> URL { throw FileSystemMutationError.trashUnavailable }
            func removePermanently(_ url: URL) throws {
                try FileManager.default.removeItem(at: url.appendingPathComponent("drop.bin"))
                throw POSIXError(.EACCES)
            }
        }

        let result = scanner.trash([item], roots: [.shared: tmp.root], now: Date(),
                                   mutator: HalfwayDropMutator(), permanently: true)
        #expect(result.skipped == 0)
        let removal = try #require(result.moved.first)
        #expect(!removal.isComplete)
        #expect(removal.freed >= 65_536 && removal.freed < 131_072, "\(removal.freed)")
    }

    @Test("临时文件：记录写入先失败一次、再成功一次，失败提示消失")
    func clearsLogSaveFailedAfterSubsequentSuccess() async throws {
        let tmp = try TestDirectory(); defer { tmp.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try make(tmp.root, "old-a.abc")
        try make(tmp.root, "old-b.abc")
        let logDir = trash.root.appendingPathComponent("log-dir")
        try Data("not a folder".utf8).write(to: logDir)
        let model = TempFilesModel(
            access: CleanupCancellationTests.FakeTempAccess(shared: tmp.root),
            requestAccess: { _ in false },
            mutator: FakeTrashMutator(trash: trash.root),
            scanner: scannerWithOldArrival(),
            logStore: DevCleanupLog(url: logDir.appendingPathComponent("temp-log.json"))
        )
        await model.scan()
        let ids = model.items.filter(\.isSelectable).map(\.id).sorted()
        try #require(ids.count == 2)

        await model.trash(ids: [ids[0]], permanently: false)
        #expect(model.lastResult?.moved == 1)
        #expect(model.logSaveFailed)

        try FileManager.default.removeItem(at: logDir)
        await model.trash(ids: [ids[1]], permanently: false)
        #expect(model.lastResult?.moved == 1)
        #expect(!model.logSaveFailed, "这一批全部写成功后失败提示必须消失")
        #expect(model.log.count == 1)
    }
}
