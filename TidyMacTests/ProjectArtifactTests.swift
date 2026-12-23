import Foundation
import Testing
@testable import TidyMac

/// 不看这台 Mac 上真的在跑什么：测试本身就是 xcodebuild 拉起来的，默认的检查会当作「正在构建」。
private func quietScanner(cargoLocks: @escaping @Sendable (URL) -> CargoLockHold? = CargoBuildLock.acquire) -> ProjectArtifactScanner {
    var scanner = ProjectArtifactScanner()
    scanner.cargoLocks = cargoLocks
    scanner.buildRunning = { false }
    scanner.runningProcessUsage = { [] }
    return scanner
}

@Suite("项目构建产物：查找与删除")
struct ProjectArtifactTests {
    private static let now = Date()

    /// 建一个文件夹（带一个文件），所有东西的修改时间设成 daysAgo 天前。
    private func make(_ root: URL, _ path: String, daysAgo: Double, file: String = "blob.bin") throws {
        let url = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data(count: 3_000).write(to: url.appendingPathComponent("sub/" + file))
        let date = Self.now.addingTimeInterval(-daysAgo * 86_400)
        for item in [url.appendingPathComponent("sub/" + file), url.appendingPathComponent("sub"), url] {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: item.path)
        }
    }

    private func touch(_ root: URL, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "x".write(to: url, atomically: true, encoding: .utf8)
    }

    /// 一个 git 项目：.git 里有 index、HEAD、logs/HEAD，项目顶层有 package.json 和 requirements.txt；
    /// 所有东西的修改时间都设成 40 天前（没人在动）。返回项目。
    private func makeProject(_ home: URL, _ name: String = "proj") throws -> URL {
        let repo = home.appendingPathComponent("Documents/GitHub/\(name)")
        for file in [".git/index", ".git/HEAD", ".git/logs/HEAD", "package.json", "requirements.txt"] { try touch(repo, file) }
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
        return repo
    }

    /// 把项目的 git 活动文件和顶层文件、文件夹（依赖和输出文件夹除外）的修改时间设成几天前。
    private func calm(_ project: URL, daysAgo: Double = 40, gitDir: URL? = nil) {
        let git = gitDir ?? project.appendingPathComponent(".git")
        for name in ProjectArtifactScanner.gitActivityFiles {
            RustFixture.setTimes(git.appendingPathComponent(name), modified: daysAgo)
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: project.path)) ?? []
        where !ProjectArtifactScanner.skipped.contains(name) {
            RustFixture.setTimes(project.appendingPathComponent(name), modified: daysAgo)
        }
    }

    private func scanArtifacts(_ home: URL) -> [String: ProjectArtifact] {
        Dictionary(uniqueKeysWithValues: quietScanner().scan(home: home, now: Self.now)
            .map { ($0.relativePath, $0) })
    }

    private func setup(_ home: URL) throws -> URL {
        let repo = home.appendingPathComponent("Documents/GitHub/app")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
        // Rust：src-tauri/target 旁边有 Cargo.toml，一个月没构建。
        try touch(repo, "src-tauri/Cargo.toml")
        try make(repo, "src-tauri/target", daysAgo: 30)
        // 前端：web/node_modules 旁边有 package.json，昨天还装过。
        try touch(repo, "web/package.json")
        try make(repo, "web/node_modules", daysAgo: 1)
        // Python：.venv 里有 pyvenv.cfg，20 天前。
        try make(repo, ".venv", daysAgo: 20)
        try touch(repo, ".venv/pyvenv.cfg")
        try FileManager.default.setAttributes([.modificationDate: Self.now.addingTimeInterval(-20 * 86_400)],
                                              ofItemAtPath: repo.appendingPathComponent(".venv/pyvenv.cfg").path)
        try FileManager.default.setAttributes([.modificationDate: Self.now.addingTimeInterval(-20 * 86_400)],
                                              ofItemAtPath: repo.appendingPathComponent(".venv").path)
        // 不该碰的：没有 Cargo.toml 的 target、dist、指向别处的 node_modules 链接、隐藏文件夹里的。
        try make(repo, "docs/target", daysAgo: 60)
        try touch(repo, "package.json")
        try make(repo, "dist", daysAgo: 60)
        try make(home, "shared/node_modules", daysAgo: 60)
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("node_modules"),
                                                   withDestinationURL: home.appendingPathComponent("shared/node_modules"))
        try touch(repo, ".cache/x/package.json")
        try make(repo, ".cache/x/node_modules", daysAgo: 60)
        // 登记的工作树（在仓库外面）：它的 target 一周没构建。
        let worktree = home.appendingPathComponent("Documents/GitHub/app-wt/feature")
        try touch(worktree, "Cargo.toml")
        try make(worktree, "target", daysAgo: 7)
        let admin = repo.appendingPathComponent(".git/worktrees/feature")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try (worktree.path + "/.git\n").write(to: admin.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/feature\n".write(to: admin.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        // .venv 旁边有依赖清单；项目本身没人在动（顶层文件和 git 文件都是很久以前的）。
        try touch(repo, "requirements.txt")
        calm(repo)
        calm(worktree, gitDir: admin)
        return repo
    }

    @Test("只认旁边有项目文件的；链接、dist、隐藏文件夹里的不认；工作树里的也找；三天内的不能选，两周没构建的默认勾")
    func findsArtifacts() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        _ = try setup(home.root)
        let found = quietScanner().scan(home: home.root, now: Self.now)
        let byPath = Dictionary(uniqueKeysWithValues: found.map { ($0.relativePath + "@" + $0.projectName, $0) })
        #expect(Set(byPath.keys) == ["src-tauri/target@app", "web/node_modules@app", ".venv@app", "target@feature"],
                "\(byPath.keys.sorted())")
        #expect(byPath["src-tauri/target@app"]?.kind == .rustTarget)
        #expect(byPath["src-tauri/target@app"]?.isPreselected == true)
        #expect(byPath["web/node_modules@app"]?.isRecent == true)
        #expect(byPath[".venv@app"]?.kind == .pythonVenv)
        #expect(byPath[".venv@app"]?.isPreselected == true)
        #expect(byPath["target@feature"]?.isRecent == false)
        #expect(byPath["target@feature"]?.isPreselected == false)
    }

    @Test("显示路径：个人文件夹里的用 ~ 开头")
    func tildePaths() {
        #expect(ProjectArtifact.tildePath("/Users/me/Documents/GitHub/app", home: "/Users/me") == "~/Documents/GitHub/app")
        #expect(ProjectArtifact.tildePath("/Users/me", home: "/Users/me") == "~")
        #expect(ProjectArtifact.tildePath("/Users/meow/x", home: "/Users/me") == "/Users/meow/x")
    }

    @Test("删除：直接删掉；删之前再核对——三天内的、换成链接的、项目文件没了的都跳过；链接指向的东西不动")
    func removesWithRecheck() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = try setup(home.root)
        let scanner = quietScanner()
        let found = scanner.scan(home: home.root, now: Self.now)
        // 扫描之后：工作树的 Cargo.toml 被删了（不再是 Rust 项目）。
        let worktree = home.root.appendingPathComponent("Documents/GitHub/app-wt/feature")
        try FileManager.default.removeItem(at: worktree.appendingPathComponent("Cargo.toml"))
        let result = scanner.remove(found, home: home.root, now: Self.now, mutator: POSIXFileSystemMutator(),
                                    permanently: true)
        #expect(Set(result.removed.map(\.item.relativePath)) == ["src-tauri/target", ".venv"])
        #expect(result.removed.allSatisfy { $0.trashPath.isEmpty }, "直接删除的没有废纸篓位置")
        #expect(result.skipped == 2)
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("src-tauri/target").path))
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("src-tauri/Cargo.toml").path))
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("web/node_modules").path))
        #expect(FileManager.default.fileExists(atPath: worktree.appendingPathComponent("target").path))
        #expect(FileManager.default.fileExists(atPath: home.root.appendingPathComponent("shared/node_modules/sub/blob.bin").path))
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("dist").path))
    }

    @MainActor
    @Test("项目今天有动静（.git/index 刚更新）：产物很旧也不算建议项，仍可手动选，行里说明可能正在用")
    func activeProjectIsNotSuggested() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = try makeProject(home.root)
        try make(repo, "node_modules", daysAgo: 30)
        try make(repo, ".venv", daysAgo: 30)
        try touch(repo, ".venv/pyvenv.cfg")
        RustFixture.setTimes(repo.appendingPathComponent(".venv/pyvenv.cfg"), modified: 30)
        RustFixture.setTimes(repo.appendingPathComponent(".venv"), modified: 30)
        calm(repo)
        // 对照：项目安静时，两个都是建议项。
        var found = scanArtifacts(home.root)
        #expect(found["node_modules"]?.isPreselected == true)
        #expect(found[".venv"]?.isPreselected == true)
        #expect(found["node_modules"]?.isProjectActive == false)
        // 一次提交或 git status 刷新了 index。
        try "x".write(to: repo.appendingPathComponent(".git/index"), atomically: true, encoding: .utf8)
        found = scanArtifacts(home.root)
        for key in ["node_modules", ".venv"] {
            let item = try #require(found[key])
            #expect(item.isProjectActive, Comment(rawValue: key))
            #expect(!item.isPreselected, Comment(rawValue: key))
            #expect(item.isSelectable, Comment(rawValue: "\(key) 仍可手动选"))
            #expect(item.isRecent == false)
            #expect(ProjectArtifactsView.detail(item).contains("可能正在用"), Comment(rawValue: ProjectArtifactsView.detail(item)))
            #expect(ProjectArtifactsView.isWarning(item))
        }
    }

    @Test("项目顶层文件刚改过（没有提交）也算有动静；依赖文件夹自己的改动不算")
    func topLevelEditsCount() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = try makeProject(home.root)
        try make(repo, "node_modules", daysAgo: 30)
        try touch(repo, "src/main.js")
        calm(repo)
        #expect(scanArtifacts(home.root)["node_modules"]?.isPreselected == true)
        // 项目里的文件夹 src 里加了文件：src 文件夹的修改时间变新。
        try touch(repo, "src/new.js")
        #expect(scanArtifacts(home.root)["node_modules"]?.isPreselected == false)
        calm(repo)
        // 只有依赖文件夹自己变新（安装依赖）：不算项目有动静。
        try "x".write(to: repo.appendingPathComponent("node_modules/extra"), atomically: true, encoding: .utf8)
        RustFixture.setTimes(repo.appendingPathComponent("node_modules/extra"), modified: 30)
        #expect(scanArtifacts(home.root)["node_modules"]?.isProjectActive == false)
    }

    @Test("很久没动的项目：旧产物照旧是建议项")
    func quietProjectStaysSuggested() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = try makeProject(home.root)
        try make(repo, "node_modules", daysAgo: 60)
        calm(repo, daysAgo: 20)
        let item = try #require(scanArtifacts(home.root)["node_modules"])
        #expect(item.isPreselected)
        #expect(!item.isProjectActive)
        #expect(item.projectActivity < Self.now.addingTimeInterval(-19 * 86_400))
    }

    @Test("linked 工作树：读 .git 文件指向的 git 目录里的 index")
    func worktreeActivityUsesGitFile() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = try makeProject(home.root, "main")
        let worktree = home.root.appendingPathComponent("Documents/GitHub/main-wt/feature")
        try touch(worktree, "package.json")
        try make(worktree, "node_modules", daysAgo: 30)
        let admin = repo.appendingPathComponent(".git/worktrees/feature")
        for file in ["gitdir", "HEAD", "index", "logs/HEAD"] { try touch(admin, file) }
        try (worktree.path + "/.git\n").write(to: admin.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        try "gitdir: \(admin.path)\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        calm(repo)
        calm(worktree, gitDir: admin)
        #expect(ProjectArtifactScanner.gitDirectory(of: worktree)?.standardizedFileURL.path == admin.standardizedFileURL.path)
        func item() throws -> ProjectArtifact {
            try #require(quietScanner().scan(home: home.root, now: Self.now)
                .first { $0.projectName == "feature" })
        }
        let quiet = try item()
        #expect(quiet.isPreselected)
        try "x".write(to: admin.appendingPathComponent("index"), atomically: true, encoding: .utf8)
        let busy = try item()
        #expect(busy.isProjectActive)
        #expect(!busy.isPreselected)
    }

    @MainActor
    @Test("Python 虚拟环境：旁边没有依赖清单不算建议项；requirements*.txt、pyproject.toml 和各种锁文件都算有")
    func venvNeedsManifestToBeSuggested() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = try makeProject(home.root)
        try FileManager.default.removeItem(at: repo.appendingPathComponent("requirements.txt"))
        func addVenv() throws {
            try make(repo, ".venv", daysAgo: 30)
            try touch(repo, ".venv/pyvenv.cfg")
            RustFixture.setTimes(repo.appendingPathComponent(".venv/pyvenv.cfg"), modified: 30)
            RustFixture.setTimes(repo.appendingPathComponent(".venv"), modified: 30)
            calm(repo)
        }
        try addVenv()
        var item = try #require(scanArtifacts(home.root)[".venv"])
        #expect(item.lacksDependencyManifest)
        #expect(!item.isPreselected)
        #expect(item.isSelectable)
        #expect(ProjectArtifactsView.detail(item).contains("requirements.txt"), Comment(rawValue: ProjectArtifactsView.detail(item)))
        #expect(ProjectArtifactsView.removeMessage([item]).contains("requirements.txt"))
        for manifest in ["requirements-dev.txt", "pyproject.toml", "Pipfile.lock", "poetry.lock", "uv.lock"] {
            try touch(repo, manifest)
            calm(repo)
            item = try #require(scanArtifacts(home.root)[".venv"])
            #expect(!item.lacksDependencyManifest, Comment(rawValue: manifest))
            #expect(item.isPreselected, Comment(rawValue: manifest))
            try FileManager.default.removeItem(at: repo.appendingPathComponent(manifest))
        }
        // 名字像但不是：requirements 没有 .txt、Pipfile（不是 Pipfile.lock）。
        for fake in ["requirements", "Pipfile", "notes.txt"] { try touch(repo, fake) }
        calm(repo)
        let fakes = try #require(scanArtifacts(home.root)[".venv"])
        #expect(fakes.lacksDependencyManifest)
    }

    @MainActor
    @Test("Python 虚拟环境：src 里有 git 仓库时不建议、不能直接删除（删前及量大小后复核），但可移到废纸篓；普通虚拟环境不受影响")
    func venvWithGitCloneCannotBeDeletedPermanently() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let fm = FileManager.default
        let scanner = quietScanner()

        func makeVenvRepo(_ name: String) throws -> (repo: URL, venv: URL) {
            let repo = try makeProject(home.root, name)
            try make(repo, ".venv", daysAgo: 30)
            try touch(repo, ".venv/pyvenv.cfg")
            RustFixture.setTimes(repo.appendingPathComponent(".venv/pyvenv.cfg"), modified: 30)
            RustFixture.setTimes(repo.appendingPathComponent(".venv"), modified: 30)
            calm(repo)
            return (repo, repo.appendingPathComponent(".venv", isDirectory: true))
        }

        // 1. src/lib/.git 是目录：不建议，可手动选，文案提示只能移到废纸篓。
        let (cloneRepo, cloneVenv) = try makeVenvRepo("with-dir-git")
        try fm.createDirectory(at: cloneVenv.appendingPathComponent("src/lib/.git", isDirectory: true), withIntermediateDirectories: true)
        try touch(cloneVenv, "src/lib/edit.py")
        RustFixture.setTimes(cloneVenv.appendingPathComponent("src/lib"), modified: 30)
        RustFixture.setTimes(cloneVenv.appendingPathComponent("src"), modified: 30)
        RustFixture.setTimes(cloneVenv, modified: 30)
        calm(cloneRepo)

        // 2. src/lib/.git 是普通文件（gitdir 指针）：同样识别。
        let (fileGitRepo, fileGitVenv) = try makeVenvRepo("with-file-git")
        try fm.createDirectory(at: fileGitVenv.appendingPathComponent("src/lib", isDirectory: true), withIntermediateDirectories: true)
        try touch(fileGitVenv, "src/lib/.git")
        RustFixture.setTimes(fileGitVenv.appendingPathComponent("src/lib"), modified: 30)
        RustFixture.setTimes(fileGitVenv.appendingPathComponent("src"), modified: 30)
        RustFixture.setTimes(fileGitVenv, modified: 30)
        calm(fileGitRepo)

        // 3. 普通虚拟环境：src 里没有 .git，不受影响。
        let (normalRepo, normalVenv) = try makeVenvRepo("normal")
        try fm.createDirectory(at: normalVenv.appendingPathComponent("src/plain", isDirectory: true), withIntermediateDirectories: true)
        try touch(normalVenv, "src/plain/mod.py")
        RustFixture.setTimes(normalVenv.appendingPathComponent("src/plain"), modified: 30)
        RustFixture.setTimes(normalVenv.appendingPathComponent("src"), modified: 30)
        RustFixture.setTimes(normalVenv, modified: 30)
        calm(normalRepo)

        // 4. src 是指向外部含 .git 目录的符号链接：不跟随符号链接，不受影响。
        let external = try TestDirectory(); defer { external.cleanup() }
        try fm.createDirectory(at: external.root.appendingPathComponent("ext/.git", isDirectory: true), withIntermediateDirectories: true)
        let (symlinkRepo, symlinkVenv) = try makeVenvRepo("symlink-src")
        try fm.createSymbolicLink(at: symlinkVenv.appendingPathComponent("src"), withDestinationURL: external.root)
        // 不跟随符号链接，只把链接本身的修改时间调回 30 天前，否则 lastBuilt 会把它当成刚构建过。
        RustFixture.setTimes(symlinkVenv.appendingPathComponent("src"), modified: 30)
        RustFixture.setTimes(symlinkVenv, modified: 30)
        calm(symlinkRepo)

        // 5. src 存在但列不出来：按含有 git 仓库保守处理。
        let (unreadableRepo, unreadableVenv) = try makeVenvRepo("unreadable-src")
        let unreadableSrc = unreadableVenv.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: unreadableSrc, withIntermediateDirectories: true)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadableSrc.path) }
        RustFixture.setTimes(unreadableSrc, modified: 30)
        RustFixture.setTimes(unreadableVenv, modified: 30)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableSrc.path)
        let srcReallyUnreadable = (try? fm.contentsOfDirectory(atPath: unreadableSrc.path)) == nil
        calm(unreadableRepo)

        let scanned = scanner.scan(home: home.root, now: Self.now)
        let byProject = Dictionary(uniqueKeysWithValues: scanned.map { ($0.projectName, $0) })

        let cloneItem = try #require(byProject["with-dir-git"])
        #expect(cloneItem.containsGitClone)
        #expect(!cloneItem.isPreselected)
        #expect(cloneItem.isSelectable)
        #expect(ProjectArtifactsView.isWarning(cloneItem))
        #expect(ProjectArtifactsView.detail(cloneItem).contains("git"))
        #expect(ProjectArtifactsView.detail(cloneItem).contains("废纸篓"))
        #expect(ProjectArtifactsView.removeMessage([cloneItem]).contains("git"))
        #expect(ProjectArtifactsView.removeMessage([cloneItem]).contains("废纸篓"))

        let fileGitItem = try #require(byProject["with-file-git"])
        #expect(fileGitItem.containsGitClone)
        #expect(!fileGitItem.isPreselected)

        let normalItem = try #require(byProject["normal"])
        #expect(!normalItem.containsGitClone)
        #expect(normalItem.isPreselected)
        #expect(!ProjectArtifactsView.removeMessage([normalItem]).contains("git 仓库"))

        let symlinkItem = try #require(byProject["symlink-src"])
        #expect(!symlinkItem.containsGitClone)
        #expect(symlinkItem.isPreselected)

        if srcReallyUnreadable {
            let unreadableItem = try #require(byProject["unreadable-src"])
            #expect(unreadableItem.containsGitClone)
            #expect(!unreadableItem.isPreselected)
        }

        // 即使传给 remove 的扫描结果里 containsGitClone 为 false，直接删除前也会重查磁盘并跳过。
        let staleCloneItem = ProjectArtifact(
            project: cloneItem.project, path: cloneItem.path, kind: cloneItem.kind,
            size: cloneItem.size, lastBuilt: cloneItem.lastBuilt, isRecent: false,
            isPreselected: true, projectActivity: cloneItem.projectActivity, containsGitClone: false
        )
        let blockedPerm = scanner.remove([staleCloneItem, fileGitItem], home: home.root, now: Self.now,
                                         mutator: POSIXFileSystemMutator(), permanently: true)
        #expect(blockedPerm.removed.isEmpty)
        #expect(blockedPerm.skipped == 2)
        #expect(blockedPerm.skippedReasons[.containsGitClone] == 2)
        #expect(fm.fileExists(atPath: cloneVenv.path))
        #expect(fm.fileExists(atPath: fileGitVenv.path))
        let resultText = ProjectArtifactsView.resultText((0, 0, 2, true, 0), skipReasons: blockedPerm.skippedReasons)
        #expect(resultText.contains("git 仓库") && resultText.contains("废纸篓"), "\(resultText)")

        // 量大小之后、真正 removePermanently 之前才冒出 .git：同样必须跳过。
        let (lateRepo, lateVenv) = try makeVenvRepo("late-clone")
        var lateScanner = quietScanner()
        lateScanner.sizer = { url, _ in
            if url.standardizedFileURL.path == lateVenv.standardizedFileURL.path {
                try? FileManager.default.createDirectory(at: lateVenv.appendingPathComponent("src/late/.git", isDirectory: true), withIntermediateDirectories: true)
            }
            return 4_096
        }
        let lateItem = ProjectArtifact(
            project: lateRepo.path, path: lateVenv.path, kind: .pythonVenv,
            size: 4_096, lastBuilt: Self.now.addingTimeInterval(-30 * 86_400), isRecent: false,
            isPreselected: true, projectActivity: Self.now.addingTimeInterval(-40 * 86_400), containsGitClone: false
        )
        let blockedLate = lateScanner.remove([lateItem], home: home.root, now: Self.now,
                                             mutator: POSIXFileSystemMutator(), permanently: true)
        #expect(blockedLate.removed.isEmpty)
        #expect(blockedLate.skippedReasons[.containsGitClone] == 1)
        #expect(fm.fileExists(atPath: lateVenv.path))

        // 移到废纸篓仍然允许（可恢复）。
        let trashed = scanner.remove([cloneItem], home: home.root, now: Self.now,
                                     mutator: FakeTrashMutator(trash: trash.root), permanently: false)
        #expect(trashed.removed.count == 1)
        #expect(trashed.skipped == 0)
        #expect(!fm.fileExists(atPath: cloneVenv.path))

        // 普通虚拟环境照常可直接删除。
        let deletedNormal = scanner.remove([normalItem], home: home.root, now: Self.now,
                                           mutator: POSIXFileSystemMutator(), permanently: true)
        #expect(deletedNormal.removed.count == 1)
        #expect(deletedNormal.skipped == 0)
        #expect(!fm.fileExists(atPath: normalVenv.path))
    }

    @Test("删之前再核对：扫描之后项目又有动静就跳过；没动静照删；自己删东西不算动静")
    func removeSkipsWhenProjectBecameActive() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = try makeProject(home.root)
        try make(repo, "web/node_modules", daysAgo: 30)
        try touch(repo, "web/package.json")
        try make(repo, "web/.venv", daysAgo: 30)
        try touch(repo, "web/.venv/pyvenv.cfg")
        try touch(repo, "web/requirements.txt")
        for path in ["web/.venv/pyvenv.cfg", "web/.venv", "web/node_modules"] {
            RustFixture.setTimes(repo.appendingPathComponent(path), modified: 30)
        }
        calm(repo)
        let scanner = quietScanner()
        let found = scanner.scan(home: home.root, now: Self.now)
        #expect(found.count == 2)
        #expect(found.allSatisfy { $0.isPreselected }, Comment(rawValue: "\(found.map { ($0.relativePath, $0.isPreselected) })"))

        // 项目又有人提交了：全部跳过，文件夹原样在。
        try "x".write(to: repo.appendingPathComponent(".git/index"), atomically: true, encoding: .utf8)
        let skippedAll = scanner.remove(found, home: home.root, now: Self.now, mutator: POSIXFileSystemMutator(),
                                        permanently: true)
        #expect(skippedAll.removed.isEmpty)
        #expect(skippedAll.skipped == 2)
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("web/node_modules").path))

        // 安静下来重新扫描：两项都删掉（第一项删掉会改动 web 文件夹的修改时间，不能挡住第二项）。
        calm(repo)
        let again = scanner.scan(home: home.root, now: Self.now)
        let done = scanner.remove(again, home: home.root, now: Self.now, mutator: POSIXFileSystemMutator(),
                                  permanently: true)
        #expect(done.removed.count == 2, Comment(rawValue: "\(done.removed.map { $0.item.relativePath }) skipped \(done.skipped)"))
        #expect(done.skipped == 0)
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("web/node_modules").path))
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("web/.venv").path))
    }

    @Test("扫描时项目已经有动静、用户手动选了：没有新动静就照删（用户看到了「可能正在用」）")
    func removeAllowsChosenActiveItemWhenUnchanged() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = try makeProject(home.root)
        try make(repo, "node_modules", daysAgo: 30)
        calm(repo)
        try "x".write(to: repo.appendingPathComponent(".git/index"), atomically: true, encoding: .utf8)
        let scanner = quietScanner()
        let found = scanner.scan(home: home.root, now: Self.now)
        #expect(found.first?.isProjectActive == true)
        let done = scanner.remove(found, home: home.root, now: Self.now, mutator: POSIXFileSystemMutator(), permanently: true)
        #expect(done.removed.count == 1)
        // 扫描后又有新动静：index 的时间比扫描时记下的新。
        try make(repo, "node_modules", daysAgo: 30)
        calm(repo)
        try "x".write(to: repo.appendingPathComponent(".git/index"), atomically: true, encoding: .utf8)
        let rescanned = scanner.scan(home: home.root, now: Self.now)
        try FileManager.default.setAttributes([.modificationDate: Self.now.addingTimeInterval(60)],
                                              ofItemAtPath: repo.appendingPathComponent(".git/HEAD").path)
        let later = scanner.remove(rescanned, home: home.root, now: Self.now.addingTimeInterval(120),
                                   mutator: POSIXFileSystemMutator(), permanently: true)
        #expect(later.removed.isEmpty)
        #expect(later.skipped == 1)
    }

    @Test("默认移到废纸篓：记下废纸篓位置，文件还在（可以放回原处）")
    func trashesByDefault() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let repo = try setup(home.root)
        let scanner = quietScanner()
        let found = scanner.scan(home: home.root, now: Self.now)
        let mutator = FakeTrashMutator(trash: trash.root)
        let result = scanner.remove(found, home: home.root, now: Self.now, mutator: mutator)
        #expect(Set(mutator.trashed) == ["target", ".venv", "target"])
        #expect(result.removed.allSatisfy { !$0.trashPath.isEmpty })
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("src-tauri/Cargo.toml").path))
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("src-tauri/target").path))
    }

    @MainActor
    @Test("动过什么都记进清理记录：直接删除的标成不能恢复，移到废纸篓的留着位置")
    func logsWhatWasRemoved() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        _ = try setup(home.root)
        let model = ProjectArtifactsModel(
            access: FakeHomeAccess(home: home.root), scanner: quietScanner(),
            mutator: FakeTrashMutator(trash: trash.root),
            logStore: DevCleanupLog(url: trash.root.appendingPathComponent("artifacts-log.json"))
        )
        await model.scan()
        let ids = model.preselectedIDs
        #expect(ids.count == 2, "\(ids)")
        await model.remove(ids: ids, permanently: true)
        #expect(model.log.count == 2)
        #expect(model.log.allSatisfy { $0.isPermanent })
        #expect(model.log.allSatisfy { $0.displayPath.hasPrefix("~/") }, "\(model.log.map(\.displayPath))")
        #expect(model.lastResult?.permanently == true)
        #expect(!model.logSaveFailed)
    }

    @MainActor
    @Test("清理记录写不进去（权限、磁盘满）时要说出来：永久删除不能悄悄没记下")
    func reportsFailedLogWrite() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        _ = try setup(home.root)
        // 记录文件的位置被一个普通文件占着，写不进去。
        let blocked = trash.root.appendingPathComponent("log-dir")
        try Data("not a folder".utf8).write(to: blocked)
        let model = ProjectArtifactsModel(
            access: FakeHomeAccess(home: home.root),
            mutator: FakeTrashMutator(trash: trash.root),
            logStore: DevCleanupLog(url: blocked.appendingPathComponent("artifacts-log.json"))
        )
        await model.scan()
        let ids = model.preselectedIDs
        try #require(!ids.isEmpty)
        await model.remove(ids: ids, permanently: true)
        #expect((model.lastResult?.removed ?? 0) > 0, "删除照常完成")
        #expect(model.log.isEmpty)
        #expect(model.logSaveFailed, "记录没写成必须提示")
    }

    @MainActor
    @Test("项目构建产物：记录写入先失败一次、再成功一次，失败提示消失")
    func clearsLogSaveFailedAfterSubsequentSuccess() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        _ = try setup(home.root)
        let logDir = trash.root.appendingPathComponent("log-dir")
        try Data("not a folder".utf8).write(to: logDir)
        let model = ProjectArtifactsModel(
            access: FakeHomeAccess(home: home.root), scanner: quietScanner(),
            mutator: FakeTrashMutator(trash: trash.root),
            logStore: DevCleanupLog(url: logDir.appendingPathComponent("artifacts-log.json"))
        )
        await model.scan()
        let ids = model.preselectedIDs.sorted()
        try #require(ids.count == 2)

        await model.remove(ids: [ids[0]], permanently: false)
        #expect(model.lastResult?.removed == 1)
        #expect(model.logSaveFailed)

        try FileManager.default.removeItem(at: logDir)
        await model.remove(ids: [ids[1]], permanently: false)
        #expect(model.lastResult?.removed == 1)
        #expect(!model.logSaveFailed, "这一批全部写成功后失败提示必须消失")
        #expect(model.log.count == 1)
    }

    @Test("嵌套仓库：构建产物只列一次、归属最内层仓库，仅内层活跃时不算建议项")
    func nestedCloneListedOnceUnderInnerRepo() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let outer = try makeProject(home.root, "mono")
        let inner = outer.appendingPathComponent("sub", isDirectory: true)
        for file in [".git/index", ".git/HEAD", ".git/logs/HEAD", "package.json"] { try touch(inner, file) }
        try make(inner, "node_modules", daysAgo: 30)
        calm(outer)
        calm(inner)

        // 两层都安静时：只出一行，归属给 sub，是建议项。
        let quiet = quietScanner().scan(home: home.root, now: Self.now)
        #expect(quiet.count == 1)
        #expect(quiet.first?.project == inner.path)
        #expect(quiet.first?.relativePath == "node_modules")
        #expect(quiet.first?.isPreselected == true)

        // 只有内层仓库今天有动静：仍只出一行，归属 sub，且不能被外层带成建议项。
        try "x".write(to: inner.appendingPathComponent(".git/index"), atomically: true, encoding: .utf8)
        let active = quietScanner().scan(home: home.root, now: Self.now)
        #expect(active.count == 1)
        #expect(active.first?.project == inner.path)
        #expect(active.first?.isProjectActive == true)
        #expect(active.first?.isPreselected == false)
    }

    @Test("仓库内的非隐藏工作树：构建产物只列一次、归属工作树，仅工作树活跃时不算建议项")
    func inRepoWorktreeListedOnceUnderWorktree() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let outer = try makeProject(home.root, "mono")
        let worktree = outer.appendingPathComponent("worktrees/feat", isDirectory: true)
        try touch(worktree, "package.json")
        try make(worktree, "node_modules", daysAgo: 30)
        let admin = outer.appendingPathComponent(".git/worktrees/feat", isDirectory: true)
        for file in ["gitdir", "HEAD", "index", "logs/HEAD"] { try touch(admin, file) }
        try (worktree.path + "/.git\n").write(to: admin.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        try "gitdir: \(admin.path)\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        calm(outer)
        calm(worktree, gitDir: admin)

        // 只有工作树今天有动静：只出一行，归属 feat，不算建议项。
        try "x".write(to: admin.appendingPathComponent("index"), atomically: true, encoding: .utf8)
        let found = quietScanner().scan(home: home.root, now: Self.now)
        #expect(found.count == 1)
        #expect(found.first?.project == worktree.path)
        #expect(found.first?.projectName == "feat")
        #expect(found.first?.isProjectActive == true)
        #expect(found.first?.isPreselected == false)
    }

    @Test("子模块（只有 .git 文件、不是独立项目）：它的构建产物仍归在外层仓库名下列出一次")
    func submoduleArtifactRemainsListedUnderOuterRepo() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let outer = try makeProject(home.root, "mono")
        let submod = outer.appendingPathComponent("submod", isDirectory: true)
        try touch(submod, "package.json")
        try make(submod, "node_modules", daysAgo: 30)
        let gitModules = outer.appendingPathComponent(".git/modules/submod", isDirectory: true)
        for file in ["HEAD", "index", "logs/HEAD"] { try touch(gitModules, file) }
        try "gitdir: ../.git/modules/submod\n".write(to: submod.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        calm(outer)
        calm(submod, gitDir: gitModules)

        let found = quietScanner().scan(home: home.root, now: Self.now)
        #expect(found.count == 1)
        #expect(found.first?.project == outer.path)
        #expect(found.first?.relativePath == "submod/node_modules")
        #expect(found.first?.isPreselected == true)
    }
}

// MARK: - Rust target：编译锁、能不能选、精简

/// 建 Rust target 测试用的文件、设访问和修改时间。
private enum RustFixture {
    static let now = Date()

    static func write(_ url: URL, bytes: Int = 12_000) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
    }

    /// 把一个文件或文件夹的访问、修改时间设成几天前（不跟随链接）。
    static func setTimes(_ url: URL, modified: Double, accessed: Double? = nil) {
        func spec(_ days: Double) -> timespec {
            let seconds = now.addingTimeInterval(-days * 86_400).timeIntervalSince1970
            return timespec(tv_sec: Int(seconds), tv_nsec: 0)
        }
        var times = [spec(accessed ?? modified), spec(modified)]
        _ = utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW)
    }

    /// 文件夹里所有东西（含它自己）的时间都设成几天前；先设里面的，再设外面的。
    static func backdate(_ root: URL, days: Double) {
        let all = (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String]) ?? []
        for relative in all.sorted(by: { $0.count > $1.count }) {
            setTimes(root.appendingPathComponent(relative), modified: days)
        }
        setTimes(root, modified: days)
    }

    static func allocated(_ url: URL) -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        return Int64(info.st_blocks) * 512
    }

    static func exists(_ url: URL) -> Bool { (try? FileInspection.fileType(at: url)) != nil }

    /// 指纹按 cargo 的写法：u64 按小端写成 16 位十六进制。
    static func hex(_ print: UInt64) -> String {
        (0..<8).map { String(format: "%02llx", (print >> (8 * UInt64($0))) & 0xff) }.joined()
    }

    /// 在 profile 的 .fingerprint/<包>-<哈希>/ 里写一个单元的记录：指纹文件、json（deps 每项 [包 id, 名字, 是否公开, 指纹]）、
    /// invoked.timestamp、dep-<种类>-<名字>。`print` 为 nil 时只写一个编译输出（编译失败的样子）。返回写的文件。
    @discardableResult
    static func record(_ profile: URL, _ package: String, _ hash: String, target: String, kind: String = "lib",
                       print: UInt64?, deps: [UInt64] = []) throws -> [URL] {
        let dir = profile.appendingPathComponent(".fingerprint/\(package)-\(hash)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let print else {
            let output = dir.appendingPathComponent("output-\(kind)-\(target)")
            try Data("error[E0425]".utf8).write(to: output)
            return [output]
        }
        let name = "\(kind)-\(target)"
        let entries = deps.enumerated().map { "[\(1_000 + $0.offset),\"dep\(String($0.offset))\",false,\($0.element)]" }
        let json = "{\"rustc\":17467972547956852243,\"features\":\"[]\",\"target\":1,\"profile\":2,\"path\":3,"
            + "\"deps\":[\(entries.joined(separator: ","))],\"local\":[],\"rustflags\":[],\"config\":4,\"compile_kind\":0}"
        let files = [dir.appendingPathComponent(name), dir.appendingPathComponent(name + ".json"),
                     dir.appendingPathComponent("invoked.timestamp"), dir.appendingPathComponent("dep-" + name)]
        try Data(hex(print).utf8).write(to: files[0])
        try Data(json.utf8).write(to: files[1])
        try Data("This file has an mtime of when this was started.".utf8).write(to: files[2])
        try Data(repeating: 1, count: 14).write(to: files[3])
        return files
    }

    /// 一个 git 项目 rusty，src-tauri/target 是一个仿真的 Rust target（今天刚编译过），带 cargo 的指纹记录。
    /// 返回 target 和精简应该腾出的字节数。
    @discardableResult
    static func makeTarget(home: URL) throws -> (target: URL, expectedTrim: Int64) {
        let repo = home.appendingPathComponent("Documents/GitHub/rusty")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "[package]\n".write(to: repo.appendingPathComponent("src-tauri/Cargo.toml").creatingParent(), atomically: true, encoding: .utf8)
        let target = repo.appendingPathComponent("src-tauri/target")
        let debug = target.appendingPathComponent("debug")
        let deps = debug.appendingPathComponent("deps")
        let incremental = debug.appendingPathComponent("incremental")
        let nested = target.appendingPathComponent("aarch64-apple-darwin/release")
        let a = "aaaaaaaaaaaaaaaa", b = "bbbbbbbbbbbbbbbb"
        // (路径, 修改几天前, 访问几天前)
        var timed: [(URL, Double, Double?)] = []
        var gone: [URL] = []
        func file(_ url: URL, _ modified: Double, accessed: Double? = nil, bytes: Int = 12_000, trimmed: Bool = false) throws {
            try write(url, bytes: bytes)
            timed.append((url, modified, accessed))
            if trimmed { gone.append(url) }
        }
        /// 一个单元的指纹记录，文件和文件夹都设成几天前。
        func unit(in profile: URL = debug, _ package: String, _ hash: String, target name: String, kind: String = "lib",
                  print: UInt64?, deps: [UInt64] = [], days: Double, trimmed: Bool = false) throws {
            let files = try record(profile, package, hash, target: name, kind: kind, print: print, deps: deps)
            for url in files { timed.append((url, days, nil)) }
            timed.append((files[0].deletingLastPathComponent(), days, nil))
            if trimmed { gone += files }
        }
        let serdeA: UInt64 = 0x1001, serdeB: UInt64 = 0x1002, derive: UInt64 = 0x2001
        let synOld: UInt64 = 12_835_784_458_274_575_237  // 真实 target 里的 syn，小端十六进制 8593ef38f5dd21b2
        let synNew: UInt64 = 0x3002, synOlder: UInt64 = 0x3003, macro2: UInt64 = 0x4001
        let log1: UInt64 = 0x5001, log2: UInt64 = 0x5002, log3: UInt64 = 0x5003
        let hostMacro: UInt64 = 0x6001, x1: UInt64 = 0x7001, x2: UInt64 = 0x7002

        try write(debug.appendingPathComponent(".cargo-lock"), bytes: 0)
        // app：d 今天刚编译（起点），依赖 serde b、log 3、serde_derive；c 昨天用过（起点），还记着一个已经不存在的依赖。
        try file(deps.appendingPathComponent("app-dddddddddddddddd"), 0)
        try unit("app", "dddddddddddddddd", target: "app", kind: "bin", print: 0x9001, deps: [serdeB, log3, derive], days: 0)
        try file(deps.appendingPathComponent("app-cccccccccccccccc"), 1)
        try file(deps.appendingPathComponent("app-cccccccccccccccc.app.1a2b3c4d-cgu.0.rcgu.o"), 1)
        try unit("app", "cccccccccccccccc", target: "app", kind: "bin", print: 0x9002, deps: [0xdead_beef], days: 1)
        // serde：b 五天没碰，但今天的 app 依赖它，保留；a 十天没碰、没人依赖，删。
        try file(deps.appendingPathComponent("libserde-\(a).rlib"), 10)
        try file(deps.appendingPathComponent("libserde-\(a).rmeta"), 10, trimmed: true)
        try file(deps.appendingPathComponent("serde-\(a).d"), 10, trimmed: true)
        try unit("serde", a, target: "serde", print: serdeA, days: 10, trimmed: true)
        try file(deps.appendingPathComponent("libserde-\(b).rlib"), 5)
        try file(deps.appendingPathComponent("serde-\(b).d"), 5)
        try unit("serde", b, target: "serde", print: serdeB, days: 5)
        // a 的 rlib 在 profile 顶层还有一个硬链接：删了 deps 里的也腾不出空间，不能算。
        try FileManager.default.linkItem(at: deps.appendingPathComponent("libserde-\(a).rlib"),
                                         to: debug.appendingPathComponent("libserde.rlib"))
        // a 的 rmeta 在同一组里还有一个硬链接：两个都删，只算一次。
        try FileManager.default.linkItem(at: deps.appendingPathComponent("libserde-\(a).rmeta"),
                                         to: deps.appendingPathComponent("serde-\(a).extra"))
        // 过程宏 serde_derive：六天前编译，今天还被加载过（访问时间）。它的 syn 是旧的、不是最新的那个 syn，
        // 访问时间也旧（只编进了 dylib，平时不会再读），但删了就要连锁重编，必须保留；syn 依赖的 proc_macro2 也一样。
        try file(deps.appendingPathComponent("libserde_derive-eeeeeeeeeeeeeeee.dylib"), 6, accessed: 0.04)
        try unit("serde_derive", "eeeeeeeeeeeeeeee", target: "serde_derive", print: derive, deps: [synOld], days: 6)
        try file(deps.appendingPathComponent("libsyn-5555555555555555.rlib"), 6)
        try file(deps.appendingPathComponent("libsyn-5555555555555555.rmeta"), 6)
        try unit("syn", "5555555555555555", target: "syn", print: synOld, deps: [macro2], days: 6)
        try file(deps.appendingPathComponent("libproc_macro2-8888888888888888.rlib"), 20)
        try unit("proc-macro2", "8888888888888888", target: "proc_macro2", print: macro2, days: 20)
        // 最新的 syn 昨天用过（起点）；更早的一份六天没碰、没人依赖，删。
        try file(deps.appendingPathComponent("libsyn-6666666666666666.rlib"), 1)
        try unit("syn", "6666666666666666", target: "syn", print: synNew, days: 1)
        try file(deps.appendingPathComponent("libsyn-7777777777777777.rlib"), 6, trimmed: true)
        try unit("syn", "7777777777777777", target: "syn", print: synOlder, days: 6, trimmed: true)
        // log：1 修改是 20 天前，但一小时前还被读过（起点）；2 是 20 天没碰、没人依赖，删；3 今天的 app 依赖。
        try file(deps.appendingPathComponent("liblog-1111111111111111.rlib"), 20, accessed: 0.04)
        try unit("log", "1111111111111111", target: "log", print: log1, days: 20)
        try file(deps.appendingPathComponent("liblog-2222222222222222.rlib"), 20, trimmed: true)
        try file(deps.appendingPathComponent("log-2222222222222222.d"), 20, trimmed: true)
        try unit("log", "2222222222222222", target: "log", print: log2, days: 20, trimmed: true)
        try file(deps.appendingPathComponent("liblog-3333333333333333.rlib"), 0)
        try unit("log", "3333333333333333", target: "log", print: log3, days: 0)
        // 拿不准的不删：没有 .fingerprint 的、.fingerprint 里没有 json（编译失败）的。
        try file(deps.appendingPathComponent("liborphan-9a9a9a9a9a9a9a9a.rlib"), 30)
        try file(deps.appendingPathComponent("libbroken-abababababababab.rlib"), 30)
        try unit("broken", "abababababababab", target: "broken", print: nil, days: 30)
        // 对不上名字的不碰。
        try file(deps.appendingPathComponent("random.txt"), 30)
        try file(deps.appendingPathComponent("libfoo.rlib"), 30)
        // 构建脚本的 .fingerprint（哈希不在 deps 里）不碰；build/ 一律不碰，哪怕哈希和要删的一样。
        try unit("serde", "9999999999999999", target: "build-script-build", kind: "run-build-script", print: 0x9999, days: 30)
        try file(debug.appendingPathComponent("build/serde-\(a)/out/generated.rs"), 30)
        // incremental：app 的 1abc 旧（删），2def 最新，3ghi 本身旧但下一层一小时前改过（保留）；serde 只有一份（保留）。
        try file(incremental.appendingPathComponent("app-1abc/s-old/x.o"), 10, trimmed: true)
        try file(incremental.appendingPathComponent("app-2def/s-new/x.o"), 1)
        try file(incremental.appendingPathComponent("app-3ghi/s-mid/x.o"), 10)
        try file(incremental.appendingPathComponent("serde-9xyz/s/x.o"), 30)
        // profile 顶层的东西、bundle/ 不碰。
        try file(debug.appendingPathComponent("app"), 30)
        try file(debug.appendingPathComponent("bundle/macos/App.app/Contents/MacOS/App"), 30)
        // 嵌套的 target/<平台>/<profile>/ 也是 profile。十天没编译：保留它最后那次构建（x 2），
        // 连同它用的、放在 target/debug/ 里的过程宏（交叉编译时宿主的东西在那里）；更早的 x 1 删。
        try write(nested.appendingPathComponent(".cargo-build-lock"), bytes: 0)
        try file(nested.appendingPathComponent("deps/libx-0000000000000001.rlib"), 30, trimmed: true)
        try unit(in: nested, "x", "0000000000000001", target: "x", print: x1, days: 30, trimmed: true)
        try file(nested.appendingPathComponent("deps/libx-0000000000000002.rlib"), 10)
        try unit(in: nested, "x", "0000000000000002", target: "x", print: x2, deps: [hostMacro], days: 10)
        try file(deps.appendingPathComponent("libhost_macro-cdcdcdcdcdcdcdcd.dylib"), 25)
        try unit("host-macro", "cdcdcdcdcdcdcdcd", target: "host_macro", print: hostMacro, days: 25)

        for (url, modified, accessed) in timed { setTimes(url, modified: modified, accessed: accessed) }
        for dir in ["app-1abc/s-old", "app-1abc", "app-2def/s-new", "app-2def", "app-3ghi", "serde-9xyz/s", "serde-9xyz"] {
            setTimes(incremental.appendingPathComponent(dir), modified: dir.hasPrefix("app-2def") ? 1 : dir.hasPrefix("app-1abc") ? 10 : dir.hasPrefix("serde") ? 30 : 10)
        }
        setTimes(incremental.appendingPathComponent("app-3ghi/s-mid"), modified: 0.04)

        let expected = gone.reduce(Int64(0)) { $0 + allocated($1) }
        return (target, expected)
    }
}

private extension URL {
    func creatingParent() throws -> URL {
        try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
        return self
    }
}

/// 模拟 cargo：另开一个文件描述符锁住锁文件，`stop()` 时放开。
private final class FakeCargo {
    private var fd: Int32
    init?(_ lockFile: URL, shared: Bool = false) {
        fd = open(lockFile.path, O_RDONLY)
        guard fd >= 0, flock(fd, shared ? LOCK_SH : LOCK_EX) == 0 else { return nil }
    }
    func stop() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
    deinit { stop() }
}

/// 删的时候看一眼：cargo 的锁是不是被我们拿着（别的描述符试锁拿不到）。
private final class LockCheckingMutator: FileSystemMutating, @unchecked Sendable {
    let lockFile: URL
    private(set) var lockHeldWhileRemoving: [Bool] = []
    init(lockFile: URL) { self.lockFile = lockFile }

    func moveWithoutOverwrite(from: URL, to: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
    func createDirectory(at url: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
    func moveToTrash(_ url: URL) throws -> URL { throw FileSystemMutationError.trashUnavailable }
    func removePermanently(_ url: URL) throws {
        let fd = open(lockFile.path, O_RDONLY)
        let free = fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0
        if fd >= 0 { flock(fd, LOCK_UN); close(fd) }
        lockHeldWhileRemoving.append(!free)
        try FileManager.default.removeItem(at: url)
    }
}

@Suite("项目构建产物：Rust target 与 Xcode 构建数据")
struct RustTargetArtifactTests {
    private let now = RustFixture.now

    @Test("Rust target 规矩 1：锁被别人拿着（独占或共享、包括 target/<平台>/<profile>/ 里的）就是正在编译；只试不等")
    func lockProbe() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let target = dir.root.appendingPathComponent("target")
        let lock = target.appendingPathComponent("debug/.cargo-lock")
        let nested = target.appendingPathComponent("x86_64-apple-darwin/release/.cargo-artifact-lock")
        try RustFixture.write(lock, bytes: 0)
        try RustFixture.write(nested, bytes: 0)
        try FileManager.default.createDirectory(at: target.appendingPathComponent("debug/deps"), withIntermediateDirectories: true)
        #expect(Set(CargoBuildLock.lockFiles(in: target).map(\.lastPathComponent)) == [".cargo-lock", ".cargo-artifact-lock"])
        #expect(!CargoBuildLock.isBuilding(target))
        let exclusive = try #require(FakeCargo(lock))
        withExtendedLifetime(exclusive) {
            #expect(CargoBuildLock.isBuilding(target))
            #expect(CargoBuildLock.acquire(target) == nil)
        }
        exclusive.stop()
        let shared = try #require(FakeCargo(nested, shared: true))
        withExtendedLifetime(shared) {
            #expect(CargoBuildLock.isBuilding(target), "共享锁也算在编译")
        }
        shared.stop()
        #expect(!CargoBuildLock.isBuilding(target))
        // 没有锁文件的 target（老版本或者没编译过）：不算在编译。
        let empty = dir.root.appendingPathComponent("empty-target")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(!CargoBuildLock.isBuilding(empty))
    }

    @Test("Rust target 规矩 2：拿住锁期间新来的 cargo 拿不到（会等），放开后就能拿")
    func holdsLocks() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let target = dir.root.appendingPathComponent("target")
        let lock = target.appendingPathComponent("debug/.cargo-lock")
        try RustFixture.write(lock, bytes: 0)
        let hold = try #require(CargoBuildLock.acquire(target))
        let probe = open(lock.path, O_RDONLY); defer { close(probe) }
        #expect(flock(probe, LOCK_EX | LOCK_NB) != 0)
        hold.release()
        #expect(flock(probe, LOCK_EX | LOCK_NB) == 0)
        flock(probe, LOCK_UN)
    }

    @Test("Rust target 规矩 3：deps 里的名字按 (lib)<crate>-<16 位十六进制> 认，别的不认")
    func depsNames() {
        func parse(_ name: String) -> String? { CargoTargetSweep.depsUnit(name).map { "\($0.crate)@\($0.hash)" } }
        let h = "0123456789abcdef"
        #expect(parse("libserde-\(h).rlib") == "serde@\(h)")
        #expect(parse("libserde-\(h).rmeta") == "serde@\(h)")
        #expect(parse("serde-\(h).d") == "serde@\(h)")
        #expect(parse("libserde_derive-\(h).dylib") == "serde_derive@\(h)")
        #expect(parse("liblibc-\(h).rlib") == "libc@\(h)")
        #expect(parse("libc-\(h).d") == "libc@\(h)")
        #expect(parse("pipishrimp_cli-\(h)") == "pipishrimp_cli@\(h)")
        #expect(parse("app-\(h).app.1a2b3c4d5e6f7a8b-cgu.0.rcgu.o") == "app@\(h)")
        #expect(parse("pipi-shrimp-agent-\(h)") == "pipi-shrimp-agent@\(h)")
        #expect(parse("libfoo.rlib") == nil)
        #expect(parse("random.txt") == nil)
        #expect(parse("x-0123456789ABCDEF") == nil)
        #expect(parse("x-0123456789abcdefg") == nil)
        #expect(CargoTargetSweep.incrementalCrate("browser_live_actions-0yii8ds1h6ojw") == "browser_live_actions")
        #expect(CargoTargetSweep.fingerprintHash("serde-untagged-60eb1c534b5bd691") == "60eb1c534b5bd691")
        #expect(CargoTargetSweep.fingerprintHash("serde-1abc") == nil)
    }

    @Test("Rust target 规矩 4、5、6：三天里用过的构建和它依赖的都留着，走不到的 deps 连同 .fingerprint 删掉；拿不准的、顶层、bundle、build、对不上名字的不碰；硬链接按真正释放的算")
    func trimsStaleParts() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let (target, expected) = try RustFixture.makeTarget(home: home.root)
        #expect(expected > 0)
        let measured = CargoTargetSweep.measure(target, now: now)
        #expect(measured.trimmable == expected, "\(measured.trimmable) vs \(expected)")
        #expect(measured.size > measured.trimmable)
        // 量的时候读了 json，不能把它们读成「刚用过」：再量一次还是一样多。
        #expect(CargoTargetSweep.measure(target, now: now).trimmable == expected)

        let scanner = quietScanner()
        let item = try #require(scanner.scan(home: home.root, now: now).first { $0.kind == .rustTarget })
        #expect(item.trimmableSize == expected)
        #expect(item.canTrim)
        let outcome = scanner.trim(item, home: home.root, now: now)
        #expect(outcome == .trimmed(freed: expected, complete: true), "\(outcome)")

        let debug = target.appendingPathComponent("debug")
        let nested = target.appendingPathComponent("aarch64-apple-darwin/release")
        func has(_ path: String) -> Bool { RustFixture.exists(debug.appendingPathComponent(path)) }
        let a = "aaaaaaaaaaaaaaaa", b = "bbbbbbbbbbbbbbbb"
        // 删掉的：没人依赖、三天没用过的。
        for gone in ["deps/libserde-\(a).rlib", "deps/libserde-\(a).rmeta", "deps/serde-\(a).d", "deps/serde-\(a).extra",
                     "deps/liblog-2222222222222222.rlib", "deps/log-2222222222222222.d",
                     "deps/libsyn-7777777777777777.rlib",
                     ".fingerprint/serde-\(a)", ".fingerprint/log-2222222222222222", ".fingerprint/syn-7777777777777777",
                     "incremental/app-1abc"] {
            #expect(!has(gone), "应该删掉：\(gone)")
        }
        #expect(!RustFixture.exists(nested.appendingPathComponent("deps/libx-0000000000000001.rlib")))
        #expect(!RustFixture.exists(nested.appendingPathComponent(".fingerprint/x-0000000000000001")))
        // 留着的：
        for kept in ["deps/libserde-\(b).rlib", "deps/serde-\(b).d", "deps/app-cccccccccccccccc",
                     "deps/app-cccccccccccccccc.app.1a2b3c4d-cgu.0.rcgu.o", "deps/app-dddddddddddddddd",
                     "deps/libserde_derive-eeeeeeeeeeeeeeee.dylib",
                     "deps/libsyn-5555555555555555.rlib", "deps/libsyn-5555555555555555.rmeta",
                     "deps/libproc_macro2-8888888888888888.rlib", "deps/libsyn-6666666666666666.rlib",
                     "deps/liblog-1111111111111111.rlib", "deps/liblog-3333333333333333.rlib",
                     "deps/liborphan-9a9a9a9a9a9a9a9a.rlib", "deps/libbroken-abababababababab.rlib",
                     "deps/libhost_macro-cdcdcdcdcdcdcdcd.dylib",
                     "deps/random.txt", "deps/libfoo.rlib",
                     ".fingerprint/serde-\(b)", ".fingerprint/syn-5555555555555555", ".fingerprint/proc-macro2-8888888888888888",
                     ".fingerprint/serde-9999999999999999", ".fingerprint/broken-abababababababab",
                     ".fingerprint/host-macro-cdcdcdcdcdcdcdcd",
                     "build/serde-\(a)/out/generated.rs",
                     "incremental/app-2def", "incremental/app-3ghi", "incremental/serde-9xyz",
                     "app", "libserde.rlib", "bundle/macos/App.app/Contents/MacOS/App", ".cargo-lock"] {
            #expect(has(kept), "应该留着：\(kept)")
        }
        #expect(RustFixture.exists(nested.appendingPathComponent("deps/libx-0000000000000002.rlib")))
        // 再量一次：已经没有能精简的了。
        #expect(CargoTargetSweep.measure(target, now: now).trimmable == 0)
    }

    @Test("Rust target 规矩 4：今天还在用的过程宏，它依赖的旧 syn（访问时间旧、也不是最新的 syn）绝不删；没人依赖的旧 syn 才删")
    func keepsDependenciesOfRecentProcMacro() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let debug = dir.root.appendingPathComponent("target/debug")
        let deps = debug.appendingPathComponent("deps")
        let synOld: UInt64 = 12_835_784_458_274_575_237
        // serde_derive 六天前编译，今天被加载过；它用的 syn 0b68… 六天没碰；最新的 syn 昨天用过；还有一份更旧的 syn 没人用。
        let parts: [(name: String, hash: String, target: String, print: UInt64, deps: [UInt64], days: Double, accessed: Double?)] = [
            ("serde_derive", "2bd5e5820390e4a5", "serde_derive", 0x2001, [synOld], 6, 0.04),
            ("syn", "0b68ba983293cd26", "syn", synOld, [], 6, nil),
            ("syn", "767f768515619ad7", "syn", 0x3002, [], 1, nil),
            ("syn", "f478882d1f73c4c6", "syn", 0x3003, [], 8, nil),
        ]
        var unusedBytes: Int64 = 0
        for part in parts {
            let lib = deps.appendingPathComponent(part.name == "serde_derive" ? "libserde_derive-\(part.hash).dylib" : "libsyn-\(part.hash).rlib")
            try RustFixture.write(lib)
            RustFixture.setTimes(lib, modified: part.days, accessed: part.accessed)
            let files = try RustFixture.record(debug, part.name, part.hash, target: part.target, print: part.print, deps: part.deps)
            for url in files + [files[0].deletingLastPathComponent()] { RustFixture.setTimes(url, modified: part.days) }
            if part.hash == "f478882d1f73c4c6" { unusedBytes = (files + [lib]).reduce(0) { $0 + RustFixture.allocated($1) } }
        }
        #expect(CargoTargetSweep.measure(debug.deletingLastPathComponent(), now: now).trimmable == unusedBytes)
        let result = CargoTargetSweep.trim(debug.deletingLastPathComponent(), now: now)
        #expect(result.isComplete && result.freed == unusedBytes)
        #expect(RustFixture.exists(deps.appendingPathComponent("libsyn-0b68ba983293cd26.rlib")), "过程宏用的 syn 必须留着")
        #expect(RustFixture.exists(debug.appendingPathComponent(".fingerprint/syn-0b68ba983293cd26/lib-syn")))
        #expect(RustFixture.exists(deps.appendingPathComponent("libserde_derive-2bd5e5820390e4a5.dylib")))
        #expect(RustFixture.exists(deps.appendingPathComponent("libsyn-767f768515619ad7.rlib")))
        #expect(!RustFixture.exists(deps.appendingPathComponent("libsyn-f478882d1f73c4c6.rlib")))
        #expect(!RustFixture.exists(debug.appendingPathComponent(".fingerprint/syn-f478882d1f73c4c6")))
    }

    @Test("Rust target 规矩 4：有一个 fingerprint json 读不懂，deps 一组都不删，只精简 incremental")
    func unreadableRecordKeepsAllDeps() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let (target, _) = try RustFixture.makeTarget(home: home.root)
        let debug = target.appendingPathComponent("debug")
        let broken = debug.appendingPathComponent(".fingerprint/log-3333333333333333/lib-log.json")
        try Data("{\"deps\":[[1,\"x\",false,-5]]}".utf8).write(to: broken)
        RustFixture.setTimes(broken, modified: 0)
        let incremental = RustFixture.allocated(debug.appendingPathComponent("incremental/app-1abc/s-old/x.o"))
        #expect(CargoTargetSweep.measure(target, now: now).trimmable == incremental)
        let result = CargoTargetSweep.trim(target, now: now)
        #expect(result.isComplete && result.freed == incremental)
        #expect(RustFixture.exists(debug.appendingPathComponent("deps/liblog-2222222222222222.rlib")))
        #expect(RustFixture.exists(debug.appendingPathComponent(".fingerprint/serde-aaaaaaaaaaaaaaaa")))
        #expect(!RustFixture.exists(debug.appendingPathComponent("incremental/app-1abc")))
    }

    @Test("Rust target 规矩 4：指纹按小端十六进制读；json 的 deps 取每项最后一个数，读不懂返回 nil")
    func parsesFingerprints() {
        #expect(CargoTargetSweep.fingerprintValue("8593ef38f5dd21b2") == 12_835_784_458_274_575_237)
        #expect(CargoTargetSweep.fingerprintValue("8593ef38f5dd21b2\n") == 12_835_784_458_274_575_237)
        #expect(RustFixture.hex(12_835_784_458_274_575_237) == "8593ef38f5dd21b2")
        #expect(CargoTargetSweep.fingerprintValue("") == nil)
        #expect(CargoTargetSweep.fingerprintValue("8593EF38F5DD21B2") == nil)
        #expect(CargoTargetSweep.fingerprintValue("8593ef38f5dd21") == nil)
        let real = """
        {"rustc":17467972547956852243,"features":"[\\"default\\"]","target":13076129734743110817,"profile":3033921117576893,\
        "deps":[[4289358735036141001,"proc_macro2",false,13961680275539085079],[10420560437213941093,"syn",false,12835784458274575237]],\
        "local":[{"CheckDepInfo":{"dep_info":"debug/.fingerprint/x/dep-lib-x","checksum":false}}],"rustflags":[],"config":1,"compile_kind":0}
        """
        #expect(CargoTargetSweep.fingerprintDependencies(Data(real.utf8)) == [13_961_680_275_539_085_079, 12_835_784_458_274_575_237])
        #expect(CargoTargetSweep.fingerprintDependencies(Data(#"{"deps":[]}"#.utf8)) == [])
        #expect(CargoTargetSweep.fingerprintDependencies(Data(#"{"deps":[["serde 1.0","serde",7]]}"#.utf8)) == [7])
        #expect(CargoTargetSweep.fingerprintDependencies(Data(#"{"deps":[[1,"x",false,-5]]}"#.utf8)) == nil)
        #expect(CargoTargetSweep.fingerprintDependencies(Data(#"{"deps":[[1,"x"]]}"#.utf8)) == nil)
        #expect(CargoTargetSweep.fingerprintDependencies(Data(#"{"rustc":1}"#.utf8)) == nil)
        #expect(CargoTargetSweep.fingerprintDependencies(Data("not json".utf8)) == nil)
    }

    @Test("Rust target 规矩 7：删到一半失败就按实际删掉的算；删不掉的那组 deps 先删了 .fingerprint，cargo 只会重新编译它")
    func partialTrimReportsActualFreed() throws {
        let home = try TestDirectory()
        let (target, expected) = try RustFixture.makeTarget(home: home.root)
        let deps = target.appendingPathComponent("debug/deps")
        chmod(deps.path, 0o555)
        defer { chmod(deps.path, 0o755); home.cleanup() }
        let scanner = quietScanner()
        let item = try #require(scanner.scan(home: home.root, now: now).first { $0.kind == .rustTarget })
        guard case let .trimmed(freed, complete) = scanner.trim(item, home: home.root, now: now) else {
            Issue.record("应该精简了一部分"); return
        }
        #expect(!complete)
        #expect(freed > 0 && freed < expected, "\(freed) vs \(expected)")
        #expect(RustFixture.exists(deps.appendingPathComponent("liblog-2222222222222222.rlib")))
        #expect(!RustFixture.exists(target.appendingPathComponent("debug/.fingerprint/log-2222222222222222")))
        #expect(!RustFixture.exists(target.appendingPathComponent("debug/incremental/app-1abc")))
    }

    @Test("Rust target 不看三天：今天编译过也能选（但不算建议项）；正在编译时不能选、不能精简；node_modules 还是三天内不能选")
    func recentRustIsSelectableUnlessBuilding() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let (target, _) = try RustFixture.makeTarget(home: home.root)
        let repo = target.deletingLastPathComponent().deletingLastPathComponent()
        try "{}".write(to: repo.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try RustFixture.write(repo.appendingPathComponent("node_modules/x/index.js"))

        let found = quietScanner().scan(home: home.root, now: now)
        let rust = try #require(found.first { $0.kind == .rustTarget })
        #expect(rust.isRecent && rust.isSelectable && !rust.isPreselected && !rust.isBuilding)
        let node = try #require(found.first { $0.kind == .nodeModules })
        #expect(node.isRecent && !node.isSelectable)

        // 一个月没编译的 Rust target 是建议项。
        RustFixture.backdate(target, days: 30)
        #expect(quietScanner().scan(home: home.root, now: now).first { $0.kind == .rustTarget }?.isPreselected == true)

        // 正在编译（真的有人锁着）：不能选、不能精简、不是建议项。
        let cargo = try #require(FakeCargo(target.appendingPathComponent("debug/.cargo-lock")))
        let building = try #require(quietScanner().scan(home: home.root, now: now).first { $0.kind == .rustTarget })
        #expect(building.isBuilding && !building.isSelectable && !building.canTrim && !building.isPreselected)
        #expect(quietScanner().trim(rust, home: home.root, now: now) == .building)
        cargo.stop()
        // 换成注入的探针也一样。
        let probe = quietScanner(cargoLocks: { _ in nil })
        #expect(probe.scan(home: home.root, now: now).first { $0.kind == .rustTarget }?.isBuilding == true)
    }

    @Test("Rust target 删除时再核对：扫描之后开始编译的跳过；没在编译的今天编译过也能删，删的时候拿着 cargo 的锁")
    func removeRechecksBuildLock() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let (target, _) = try RustFixture.makeTarget(home: home.root)
        let lock = target.appendingPathComponent("debug/.cargo-lock")
        let item = try #require(quietScanner().scan(home: home.root, now: now).first { $0.kind == .rustTarget })
        #expect(item.isSelectable)

        // 扫描之后 cargo 开始编译了：跳过。
        let cargo = try #require(FakeCargo(lock))
        let blocked = quietScanner().remove([item], home: home.root, now: now, mutator: POSIXFileSystemMutator(),
                                                      permanently: true)
        #expect(blocked.removed.isEmpty && blocked.skipped == 1)
        cargo.stop()
        #expect(RustFixture.exists(target))
        let probe = quietScanner(cargoLocks: { _ in nil })
        #expect(probe.remove([item], home: home.root, now: now, mutator: POSIXFileSystemMutator(), permanently: true).skipped == 1)
        #expect(RustFixture.exists(target))

        // 没在编译：删掉，删的时候锁在我们手里，删完就放了。
        let mutator = LockCheckingMutator(lockFile: lock)
        let result = quietScanner().remove([item], home: home.root, now: now, mutator: mutator, permanently: true)
        #expect(result.removed.count == 1)
        #expect(mutator.lockHeldWhileRemoving == [true])
        #expect(!RustFixture.exists(target))
        #expect(RustFixture.exists(target.deletingLastPathComponent().appendingPathComponent("Cargo.toml")))
    }

    @Test("Xcode 构建数据规矩 7：build、dist、…DerivedData 里按内容认；装着它的 build/ 绝不认，旁边的 .app、.dmg 删完还在")
    func findsXcodeDerivedData() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = home.root.appendingPathComponent("Documents/mac")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        func derivedData(_ path: String, extra: String = "info.plist") throws {
            let url = repo.appendingPathComponent(path)
            try RustFixture.write(url.appendingPathComponent("Build/Intermediates.noindex/App.build/x.o"))
            if extra.hasSuffix(".plist") {
                try RustFixture.write(url.appendingPathComponent(extra), bytes: 100)
            } else {
                try FileManager.default.createDirectory(at: url.appendingPathComponent(extra), withIntermediateDirectories: true)
            }
        }
        try derivedData("build/TestDerivedData")
        try derivedData("dist/build", extra: "ModuleCache.noindex")       // dist 里叫 build 的也算
        try derivedData("DerivedData", extra: "Logs")                     // 容器本身就是
        try derivedData("build/agents/app")                               // 往下两层
        try derivedData("build/a/b/too-deep")                             // 三层：不找
        try derivedData("out/DD")                                         // 不在 build、dist 里：不找
        try RustFixture.write(repo.appendingPathComponent("build/rel/Build/Products/Debug/App"))  // 没有 Intermediates：不认
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("build/half/Build/Intermediates.noindex"),
                                                withIntermediateDirectories: true)                 // 只有一半签名：不认
        // 项目里的 build/ 本身也有签名（-derivedDataPath build）：它自己绝不认。
        try RustFixture.write(repo.appendingPathComponent("build/Build/Intermediates.noindex/y.o"))
        try RustFixture.write(repo.appendingPathComponent("build/info.plist"), bytes: 100)
        // 旁边要留着的东西、指向构建数据的链接。
        try RustFixture.write(repo.appendingPathComponent("build/Kanjo.app/Contents/MacOS/Kanjo"))
        try RustFixture.write(repo.appendingPathComponent("build/Kanjo-0.5.0-macos.dmg"))
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("build/link"),
                                                   withDestinationURL: repo.appendingPathComponent("build/TestDerivedData"))
        RustFixture.backdate(repo, days: 30)

        #expect(!ProjectArtifactScanner.isXcodeDerivedData(repo.appendingPathComponent("build"), project: repo))
        let scanner = quietScanner()
        let found = scanner.scan(home: home.root, now: now).filter { $0.kind == .xcodeDerivedData }
        #expect(Set(found.map(\.relativePath)) == ["build/TestDerivedData", "dist/build", "DerivedData", "build/agents/app"],
                "\(found.map(\.relativePath).sorted())")
        #expect(found.allSatisfy { $0.isSelectable && $0.isPreselected })

        let result = scanner.remove(found, home: home.root, now: now, mutator: POSIXFileSystemMutator(), permanently: true)
        #expect(result.removed.count == 4)
        for kept in ["build", "build/Kanjo.app/Contents/MacOS/Kanjo", "build/Kanjo-0.5.0-macos.dmg", "build/rel",
                     "build/Build/Intermediates.noindex/y.o", "dist", "build/a/b/too-deep", "out/DD"] {
            #expect(RustFixture.exists(repo.appendingPathComponent(kept)), "应该留着：\(kept)")
        }
    }

    @Test("Xcode 构建数据：三天内构建过的不能选，删之前再核对签名")
    func recentXcodeDerivedDataIsBlocked() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = home.root.appendingPathComponent("Documents/mac")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let dd = repo.appendingPathComponent("build/DevDerivedData")
        try RustFixture.write(dd.appendingPathComponent("Build/Intermediates.noindex/x.o"))
        try RustFixture.write(dd.appendingPathComponent("info.plist"), bytes: 100)
        let scanner = quietScanner()
        let fresh = try #require(scanner.scan(home: home.root, now: now).first { $0.kind == .xcodeDerivedData })
        #expect(fresh.isRecent && !fresh.isSelectable)

        RustFixture.backdate(repo, days: 10)
        let old = try #require(scanner.scan(home: home.root, now: now).first { $0.kind == .xcodeDerivedData })
        #expect(old.isSelectable && !old.isPreselected)
        // 扫描之后签名没了（被换成了别的东西）：跳过。
        try FileManager.default.removeItem(at: dd.appendingPathComponent("Build"))
        let result = scanner.remove([old], home: home.root, now: now, mutator: POSIXFileSystemMutator(), permanently: true)
        #expect(result.skipped == 1 && RustFixture.exists(dd))
    }

    @MainActor
    @Test("精简记进清理记录（标成精简、记实际腾出的）；概览用的三个数：能选的、能精简的、暂时动不了的")
    func modelTrimsAndReportsSizes() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let (target, expected) = try RustFixture.makeTarget(home: home.root)
        let repo = target.deletingLastPathComponent().deletingLastPathComponent()
        try "{}".write(to: repo.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try RustFixture.write(repo.appendingPathComponent("node_modules/x/index.js"))
        let model = ProjectArtifactsModel(
            access: FakeHomeAccess(home: home.root), scanner: quietScanner(),
            mutator: FakeTrashMutator(trash: trash.root),
            logStore: DevCleanupLog(url: trash.root.appendingPathComponent("artifacts-log.json"))
        )
        await model.scan()
        let rust = try #require(model.items.first { $0.kind == .rustTarget })
        let node = try #require(model.items.first { $0.kind == .nodeModules })
        #expect(model.selectableSize == rust.size)
        #expect(model.trimmableSize == expected)
        #expect(model.blockedSize == node.size)
        #expect(model.preselectedIDs.isEmpty, "默认零选中，今天编译过的 Rust target 也不是建议项")

        await model.trim(id: rust.id)
        #expect(model.lastTrim?.outcome == .trimmed(freed: expected, complete: true))
        let entry = try #require(model.log.first)
        #expect(entry.isTrim && entry.isPermanent && entry.size == expected)
        #expect(entry.displayPath == "~/Documents/GitHub/rusty/src-tauri/target")
        #expect(RustFixture.exists(target))
        #expect(model.items.first { $0.kind == .rustTarget }?.trimmableSize == 0)
    }

    @Test("直接删除到一半失败：重新量一遍，按实际删掉的记，不算跳过")
    func partialRemoveReportsActualFreed() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let (target, _) = try RustFixture.makeTarget(home: home.root)
        RustFixture.backdate(target, days: 30)
        let scanner = quietScanner()
        let item = try #require(scanner.scan(home: home.root, now: now).first { $0.kind == .rustTarget })
        let result = scanner.remove([item], home: home.root, now: now, mutator: HalfwayMutator(), permanently: true)
        #expect(result.skipped == 0)
        let removal = try #require(result.removed.first)
        #expect(!removal.isComplete)
        #expect(removal.freed > 0 && removal.freed < item.size, "\(removal.freed) vs \(item.size)")
        #expect(RustFixture.exists(target))
    }
}

/// 删到一半失败：只删掉 debug/deps 就报错。
private struct HalfwayMutator: FileSystemMutating {
    func moveWithoutOverwrite(from: URL, to: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
    func createDirectory(at url: URL) throws { throw FileSystemMutationError.operationRejected(EPERM) }
    func moveToTrash(_ url: URL) throws -> URL { throw FileSystemMutationError.trashUnavailable }
    func removePermanently(_ url: URL) throws {
        try FileManager.default.removeItem(at: url.appendingPathComponent("debug/deps"))
        throw FileSystemMutationError.operationRejected(EACCES)
    }
}

@Suite("占用大小")
struct AllocatedSizeTests {
    @Test("同一个文件的硬链接只算一次（Rust 的 target 里很多）")
    func hardLinksCountedOnce() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let folder = dir.root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("deps"), withIntermediateDirectories: true)
        let original = folder.appendingPathComponent("deps/lib.rlib")
        try Data(repeating: 1, count: 200_000).write(to: original)
        let single = DevCacheScanner.allocatedSize(folder)
        try FileManager.default.linkItem(at: original, to: folder.appendingPathComponent("lib.rlib"))
        try FileManager.default.linkItem(at: original, to: folder.appendingPathComponent("deps/lib-copy.rlib"))
        #expect(single > 0)
        #expect(DevCacheScanner.allocatedSize(folder) == single)
    }
}

// MARK: - 删除和精简在 utility 里跑，不被主线程的等待提级

/// 记下删除时的任务优先级，其余照常移到测试用的「废纸篓」。
private final class TaskPriorityRecordingMutator: FileSystemMutating, @unchecked Sendable {
    let probe: PriorityProbe
    private let base: FakeTrashMutator
    init(trash: URL, probe: PriorityProbe) { self.base = FakeTrashMutator(trash: trash); self.probe = probe }
    func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func moveToTrash(_ url: URL) throws -> URL { probe.record(); return try base.moveToTrash(url) }
    func removePermanently(_ url: URL) throws { probe.record(); try FileManager.default.removeItem(at: url) }
}

@MainActor
@Suite("项目构建产物：删除和精简不被提级")
struct ProjectArtifactsPriorityTests {
    @Test("删除：从 userInitiated 的主线程任务发起，删除工作仍在 utility 里跑")
    func removeRunsAtUtility() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try RustFixture.makeTarget(home: home.root)
        let probe = PriorityProbe()
        let model = ProjectArtifactsModel(
            access: FakeHomeAccess(home: home.root), scanner: quietScanner(),
            mutator: TaskPriorityRecordingMutator(trash: trash.root, probe: probe),
            logStore: DevCleanupLog(url: trash.root.appendingPathComponent("artifacts-log.json"))
        )
        await model.scan()
        let rust = try #require(model.items.first { $0.kind == .rustTarget })
        await Task(priority: .userInitiated) { @MainActor in
            await model.remove(ids: [rust.id])
        }.value
        #expect(model.lastResult?.removed == 1)
        #expect(probe.allAtMost(.utility), "\(probe.summary)")
    }

    @Test("精简：从 userInitiated 的主线程任务发起，精简工作仍在 utility 里跑")
    func trimRunsAtUtility() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let (_, expected) = try RustFixture.makeTarget(home: home.root)
        let probe = PriorityProbe()
        let armed = StopFlag()
        var scanner = quietScanner()
        // 扫描时也会拿 cargo 锁；只记精简那一次（精简之后的重新扫描不算）。
        scanner.cargoLocks = { url in
            if armed.isSet, probe.count == 0 { probe.record() }
            return CargoBuildLock.acquire(url)
        }
        let model = ProjectArtifactsModel(
            access: FakeHomeAccess(home: home.root), scanner: scanner,
            mutator: FakeTrashMutator(trash: trash.root),
            logStore: DevCleanupLog(url: trash.root.appendingPathComponent("artifacts-log.json"))
        )
        await model.scan()
        let rust = try #require(model.items.first { $0.kind == .rustTarget && $0.canTrim })
        armed.set()
        await Task(priority: .userInitiated) { @MainActor in
            await model.trim(id: rust.id)
        }.value
        #expect(model.lastTrim?.outcome == .trimmed(freed: expected, complete: true))
        #expect(probe.allAtMost(.utility), "\(probe.summary)")
    }

    @Test("构建产物在用检查：构建中跳过 Xcode/Swift，进程可执行文件在内跳过 .venv/node_modules，读不出进程路径时不建议但不挡住")
    func inUseChecksForBuildAndProcessPaths() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let now = Date()
        let old = now.addingTimeInterval(-30 * 86_400)
        func ageAll(_ url: URL) {
            if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) {
                for case let item as URL in enumerator {
                    try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: item.path)
                }
            }
            try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        let repo = home.root.appendingPathComponent("Documents/GitHub/app", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/logs"), withIntermediateDirectories: true)
        for file in [".git/index", ".git/HEAD", ".git/logs/HEAD", "Package.swift", "package.json", "requirements.txt"] {
            let u = repo.appendingPathComponent(file)
            try Data("x".utf8).write(to: u)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: u.path)
        }
        // SwiftPM .build
        let swiftBuild = repo.appendingPathComponent(".build", isDirectory: true)
        try FileManager.default.createDirectory(at: swiftBuild, withIntermediateDirectories: true)
        try Data(count: 4_096).write(to: swiftBuild.appendingPathComponent("cache.bin"))
        // Xcode DerivedData
        let derived = repo.appendingPathComponent("build/DerivedData", isDirectory: true)
        try FileManager.default.createDirectory(at: derived.appendingPathComponent("Build/Intermediates.noindex"), withIntermediateDirectories: true)
        try Data("plist".utf8).write(to: derived.appendingPathComponent("info.plist"))
        // .venv
        let venv = repo.appendingPathComponent(".venv", isDirectory: true)
        try FileManager.default.createDirectory(at: venv.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Data("home = /usr/bin".utf8).write(to: venv.appendingPathComponent("pyvenv.cfg"))
        let py = venv.appendingPathComponent("bin/python")
        try Data(count: 4_096).write(to: py)
        // node_modules
        let nodeModules = repo.appendingPathComponent("node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)
        try Data(count: 4_096).write(to: nodeModules.appendingPathComponent("pkg.js"))
        ageAll(repo)

        // 1. 构建中：Xcode、Swift 跳过，原因明确。
        var buildingScanner = quietScanner()
        buildingScanner.buildRunning = { true }
        buildingScanner.runningProcessUsage = { [] }
        let items = buildingScanner.scan(home: home.root, now: now)
        let byKind = Dictionary(uniqueKeysWithValues: items.map { ($0.kind, $0) })
        let swiftItem = try #require(byKind[.swiftBuild])
        let xcodeItem = try #require(byKind[.xcodeDerivedData])
        let venvItem = try #require(byKind[.pythonVenv])
        let nodeItem = try #require(byKind[.nodeModules])
        #expect(venvItem.isPreselected && nodeItem.isPreselected)

        let buildBlocked = buildingScanner.remove([swiftItem, xcodeItem], home: home.root, now: now,
                                                  mutator: FakeTrashMutator(trash: trash.root))
        #expect(buildBlocked.removed.isEmpty)
        #expect(buildBlocked.skipped == 2)
        #expect(buildBlocked.skippedReasons[.buildRunning] == 2)
        let buildText = ProjectArtifactsView.resultText((0, 0, 2, false, 0), skipReasons: buildBlocked.skippedReasons)
        #expect(buildText.contains("编译器") || buildText.contains("构建工具"), "\(buildText)")

        // 2. 进程路径读不出（nil）：.venv、node_modules 不作为建议项，但不挡住手动删除。
        var unknownProcScanner = quietScanner()
        unknownProcScanner.buildRunning = { false }
        unknownProcScanner.runningProcessUsage = { nil }
        let unknownItems = unknownProcScanner.scan(home: home.root, now: now)
        let unknownVenv = try #require(unknownItems.first { $0.kind == .pythonVenv })
        let unknownNode = try #require(unknownItems.first { $0.kind == .nodeModules })
        #expect(!unknownVenv.isPreselected && unknownVenv.isSelectable)
        #expect(!unknownNode.isPreselected && unknownNode.isSelectable)

        // 3. 有进程可执行文件在 .venv 内：跳过并给出说明；确认框始终提示停掉服务。
        var busyProcScanner = quietScanner()
        busyProcScanner.buildRunning = { false }
        busyProcScanner.runningProcessUsage = {
            [DevCacheScanner.ProcessUsage(executable: py.path, argumentPaths: [], workingDirectory: nil)]
        }
        let busyRemoved = busyProcScanner.remove([venvItem], home: home.root, now: now,
                                                 mutator: FakeTrashMutator(trash: trash.root))
        #expect(busyRemoved.removed.isEmpty)
        #expect(busyRemoved.skippedReasons[.processRunning] == 1)
        let procText = ProjectArtifactsView.resultText((0, 0, 1, false, 0), skipReasons: busyRemoved.skippedReasons)
        #expect(procText.contains("正在运行的程序在用这个文件夹或它所在的项目"), "\(procText)")
        #expect(ProjectArtifactsView.removeMessage([venvItem]).contains("停掉"))
        #expect(ProjectArtifactsView.removeMessage([nodeItem]).contains("停掉"))

        // 进程路径为 nil 时删除不被挡住。
        let allowed = unknownProcScanner.remove([unknownNode], home: home.root, now: now,
                                                mutator: FakeTrashMutator(trash: trash.root))
        #expect(allowed.removed.count == 1)
    }

    @Test("构建产物直接删除部分失败且扫描后变大过：按删除前刚量的大小计算腾出并标没删干净")
    func partialRemoveAfterGrowthReportsActualFreed() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let now = Date()
        let (target, _) = try RustFixture.makeTarget(home: home.root)
        RustFixture.backdate(target, days: 30)
        let scanner = quietScanner()
        let item = try #require(scanner.scan(home: home.root, now: now).first { $0.kind == .rustTarget })

        // 扫描后 target 里多出一个比原来还大的旧文件。
        let extra = target.appendingPathComponent("grown.bin")
        try Data(repeating: 9, count: Int(item.size) + 200_000).write(to: extra)
        RustFixture.setTimes(extra, modified: 30)

        let result = scanner.remove([item], home: home.root, now: now, mutator: HalfwayMutator(), permanently: true)
        #expect(result.skipped == 0)
        let removal = try #require(result.removed.first)
        #expect(!removal.isComplete)
        #expect(removal.freed > 0)
    }

    @Test("构建产物历史记录：直接删除只删掉一部分时保留 isComplete = false 标记")
    func modelLogsIncompleteFlag() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let (target, _) = try RustFixture.makeTarget(home: home.root)
        RustFixture.backdate(target, days: 30)
        let model = ProjectArtifactsModel(
            access: FakeHomeAccess(home: home.root), scanner: quietScanner(),
            mutator: HalfwayMutator(),
            logStore: DevCleanupLog(url: trash.root.appendingPathComponent("artifacts-log.json"))
        )
        await model.scan()
        let rust = try #require(model.items.first { $0.kind == .rustTarget })
        await model.remove(ids: [rust.id], permanently: true)
        #expect(model.lastResult?.incomplete == 1)
        let entry = try #require(model.log.first)
        #expect(entry.isComplete == false)
    }

    // MARK: 进程参数（.venv、node_modules 的在用判断）

    /// 拼一个 `KERN_PROCARGS2` 缓冲区：argc、可执行文件路径、参数、然后是环境变量。
    private func procargs(_ executable: String, _ arguments: [String], environment: [String] = ["HOME=/Users/me"]) -> [UInt8] {
        var bytes = withUnsafeBytes(of: Int32(arguments.count)) { Array($0) }
        bytes += Array(executable.utf8) + [0]
        bytes += [0]   // 路径和参数之间可能有空字节
        for argument in arguments { bytes += Array(argument.utf8) + [0] }
        for entry in environment { bytes += Array(entry.utf8) + [0] }
        return bytes
    }

    @Test("进程参数解析：正常、参数里有空格、--flag=路径、缓冲区截断、argc 异常；不读环境变量")
    func parsesProcessArguments() throws {
        let normal = procargs("/usr/bin/python3", ["app.py", "--port", "8080"])
        let parsed = try #require(DevCacheScanner.parseArguments(normal))
        #expect(parsed.executable == "/usr/bin/python3")
        #expect(parsed.arguments == ["app.py", "--port", "8080"])

        // 参数里有空格。
        let spaced = procargs("/opt/homebrew/bin/node", ["server with space.js", "-c", "a b"])
        #expect(DevCacheScanner.parseArguments(spaced)?.arguments == ["server with space.js", "-c", "a b"])

        // --flag=路径：等号后面的才算路径。
        let flagged = procargs("/usr/bin/python3", ["--config=/Users/me/proj/.venv/pyvenv.cfg", "run"])
        #expect(DevCacheScanner.parseArguments(flagged)?.arguments.first == "--config=/Users/me/proj/.venv/pyvenv.cfg")

        // 缓冲区截断（最后一个参数没写完）：返回 nil，不猜。
        var truncated = procargs("/usr/bin/python3", ["app.py", "a-long-argument"], environment: [])
        truncated.removeLast(6)
        #expect(DevCacheScanner.parseArguments(truncated) == nil)

        // argc 异常：0、负数、比缓冲区还大。
        var zero = procargs("/usr/bin/python3", [], environment: [])
        zero.replaceSubrange(0..<4, with: withUnsafeBytes(of: Int32(0)) { Array($0) })
        #expect(DevCacheScanner.parseArguments(zero) == nil)
        var negative = zero
        negative.replaceSubrange(0..<4, with: withUnsafeBytes(of: Int32(-1)) { Array($0) })
        #expect(DevCacheScanner.parseArguments(negative) == nil)
        var tooLarge = procargs("/usr/bin/python3", ["a"], environment: [])
        tooLarge.replaceSubrange(0..<4, with: withUnsafeBytes(of: Int32(9_999)) { Array($0) })
        #expect(DevCacheScanner.parseArguments(tooLarge) == nil)

        // 后面跟着环境变量：只取 argc 个参数，环境变量不进结果。
        let withEnvironment = procargs("/usr/bin/python3", ["app.py"], environment: ["SECRET_TOKEN=abc", "PATH=/usr/bin"])
        let limited = DevCacheScanner.parseArguments(withEnvironment)
        #expect(limited?.arguments == ["app.py"])
        #expect(limited?.arguments.contains { $0.contains("SECRET_TOKEN") } == false)

        // 空缓冲区、只有 argc：nil。
        #expect(DevCacheScanner.parseArguments([]) == nil)
        #expect(DevCacheScanner.parseArguments([1, 0, 0, 0]) == nil)
    }

    @Test("进程参数解析：中间有空参数不读取环境变量；argv[0] 为空时也不出现环境变量")
    func parsesEmptyArgumentsWithoutReadingEnvironment() throws {
        let withEmptyMiddle = procargs("/usr/bin/node", ["node", "", "server.js"],
                                       environment: ["SECRET=/x/.venv/bin"])
        let parsed = try #require(DevCacheScanner.parseArguments(withEmptyMiddle))
        #expect(parsed.arguments == ["node", "", "server.js"])
        #expect(!parsed.arguments.contains { $0.contains("SECRET") })

        let emptyArgv0 = procargs("/usr/bin/node", ["", "node", "server.js"],
                                  environment: ["SECRET=/x/.venv/bin"])
        let parsedEmpty0 = try #require(DevCacheScanner.parseArguments(emptyArgv0))
        #expect(!parsedEmpty0.arguments.contains { $0.contains("SECRET") })

        let doubleEmptyArgv0 = procargs("/usr/bin/node", ["", "", "server.js"],
                                        environment: ["HOME=/Users/me", "SECRET=/x/.venv/bin"])
        let parsedDoubleEmpty = try #require(DevCacheScanner.parseArguments(doubleEmptyArgv0))
        #expect(!parsedDoubleEmpty.arguments.contains { $0.contains("HOME") || $0.contains("SECRET") })

        let onlyEmptyArg = procargs("/usr/bin/node", [""],
                                    environment: ["SECRET=/x/.venv/bin"])
        let parsedOnlyEmpty = try #require(DevCacheScanner.parseArguments(onlyEmptyArg))
        #expect(!parsedOnlyEmpty.arguments.contains { $0.contains("SECRET") })
    }

    @Test("参数里的路径：绝对路径原样，带斜杠的相对路径用工作目录补全，开关和名字不算")
    func resolvesArgumentPaths() {
        let paths = DevCacheScanner.argumentPaths(
            ["scripts/serve.py", "--port", "8080", "--root=/Users/me/proj", "-m", "uvicorn", "/opt/data.json"],
            workingDirectory: "/Users/me/proj"
        )
        #expect(paths == ["/Users/me/proj/scripts/serve.py", "/Users/me/proj", "/opt/data.json"])
        // 不带斜杠的名字（子命令、脚本名）不算路径，工作目录读不出来时也不猜。
        #expect(DevCacheScanner.argumentPaths(["app.py", "run"], workingDirectory: "/Users/me/proj").isEmpty)
        #expect(DevCacheScanner.argumentPaths(["scripts/serve.py"], workingDirectory: nil).isEmpty)
        #expect(DevCacheScanner.isInterpreterName("python3.12") && DevCacheScanner.isInterpreterName("node")
                && DevCacheScanner.isInterpreterName("bun") && DevCacheScanner.isInterpreterName("deno"))
        #expect(DevCacheScanner.isInterpreterName("Python") && DevCacheScanner.isInterpreterName("Python3.12")
                && DevCacheScanner.isInterpreterName("PYTHON"))
        #expect(!DevCacheScanner.isInterpreterName("node-gyp") && !DevCacheScanner.isInterpreterName("python-config")
                && !DevCacheScanner.isInterpreterName("Python3.12-config"))
    }

    @Test("在用的判断：解释器在 .venv 外，但参数或工作目录落在项目里；符号链接别名和 /private 写法都算")
    func detectsVenvInUseThroughArguments() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = home.root.appendingPathComponent("Documents/GitHub/app", isDirectory: true)
        let venv = repo.appendingPathComponent(".venv", isDirectory: true)
        let nodeModules = repo.appendingPathComponent("node_modules", isDirectory: true)
        for folder in [venv, nodeModules] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try Data(count: 64).write(to: folder.appendingPathComponent("sub/blob.bin"))
        }
        let realVenv = venv.resolvingSymlinksInPath()

        // 解释器在 .venv 外（Homebrew），脚本路径在 .venv 里。
        let byScript = DevCacheScanner.ProcessUsage(
            executable: "/opt/homebrew/bin/python3.12",
            argumentPaths: [venv.appendingPathComponent("bin/app.py").path],
            workingDirectory: "/Users/me/elsewhere"
        )
        #expect(DevCacheScanner.isFolderInUse(venv, project: repo, usages: [byScript]) == true)

        // 脚本用相对路径：靠工作目录补全成 .venv 里的路径。
        let relative = DevCacheScanner.ProcessUsage(
            executable: "/opt/homebrew/bin/python3.12",
            argumentPaths: DevCacheScanner.argumentPaths(["bin/app.py"], workingDirectory: venv.path),
            workingDirectory: venv.path
        )
        #expect(DevCacheScanner.isFolderInUse(venv, project: repo, usages: [relative]) == true)

        // node 在 node_modules 外，但工作目录是项目根：算在用。
        let nodeInProject = DevCacheScanner.ProcessUsage(
            executable: "/opt/homebrew/bin/node", argumentPaths: [], workingDirectory: repo.path)
        #expect(DevCacheScanner.isFolderInUse(nodeModules, project: repo, usages: [nodeInProject]) == true)
        #expect(DevCacheScanner.isFolderInUse(venv, project: repo, usages: [nodeInProject]) == true)

        // 别的项目里的 python 不算。
        let otherProject = DevCacheScanner.ProcessUsage(
            executable: "/opt/homebrew/bin/node", argumentPaths: [], workingDirectory: "/Users/me/Other")
        #expect(DevCacheScanner.isFolderInUse(nodeModules, project: repo, usages: [otherProject]) == false)

        // /private 写法与符号链接别名都算。
        let privateStylePath = venv.path.hasPrefix("/private/")
            ? String(venv.path.dropFirst("/private".count)) : "/private" + venv.path
        let privateStyle = DevCacheScanner.ProcessUsage(
            executable: "/opt/homebrew/bin/node",
            argumentPaths: [privateStylePath + "/bin/app.py"],
            workingDirectory: nil
        )
        #expect(DevCacheScanner.isFolderInUse(venv, project: repo, usages: [privateStyle]) == true)
        let viaSymlink = DevCacheScanner.ProcessUsage(
            executable: "/opt/homebrew/bin/node", argumentPaths: [realVenv.path + "/bin/app.js"], workingDirectory: nil)
        #expect(DevCacheScanner.isFolderInUse(venv, project: repo, usages: [viaSymlink]) == true)

        // 进程表读不出来：不能确认（nil），不是「没用」。
        #expect(DevCacheScanner.isFolderInUse(venv, project: repo, usages: nil) == nil)
    }

    @Test("Homebrew 框架版 Python.app（首字母大写 Python）：参数无路径、工作目录在项目里也算 .venv 在用")
    func detectsFrameworkPythonAppInUse() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let repo = home.root.appendingPathComponent("Documents/GitHub/app", isDirectory: true)
        let venv = repo.appendingPathComponent(".venv", isDirectory: true)
        try FileManager.default.createDirectory(at: venv, withIntermediateDirectories: true)

        let frameworkPython = DevCacheScanner.ProcessUsage(
            executable: "/opt/homebrew/Cellar/python@3.12/3.12.7/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python",
            argumentPaths: [],
            workingDirectory: repo.path
        )
        #expect(DevCacheScanner.isFolderInUse(venv, project: repo, usages: [frameworkPython]) == true)

        let otherRepo = home.root.appendingPathComponent("Documents/GitHub/other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRepo, withIntermediateDirectories: true)
        #expect(DevCacheScanner.isFolderInUse(venv, project: otherRepo, usages: [frameworkPython]) == false)
    }

    @Test("扫描和删除前复核都用进程参数：.venv 里有服务在跑时不建议、不删")
    func venvInUseIsNotSuggestedAndNotRemoved() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let now = Date()
        let old = now.addingTimeInterval(-30 * 86_400)
        let repo = home.root.appendingPathComponent("Documents/GitHub/app", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/logs"), withIntermediateDirectories: true)
        for file in [".git/index", ".git/HEAD", ".git/logs/HEAD", "requirements.txt"] {
            let url = repo.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        let venv = repo.appendingPathComponent(".venv", isDirectory: true)
        try FileManager.default.createDirectory(at: venv.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Data("home = /usr/bin".utf8).write(to: venv.appendingPathComponent("pyvenv.cfg"))
        try Data(count: 4_096).write(to: venv.appendingPathComponent("bin/app.py"))
        for url in [venv.appendingPathComponent("bin/app.py"), venv.appendingPathComponent("bin"),
                    venv.appendingPathComponent("pyvenv.cfg"), venv] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }

        // 正在跑的 python 在 .venv 外，脚本路径在 .venv 里。
        var busy = quietScanner()
        busy.runningProcessUsage = {
            [DevCacheScanner.ProcessUsage(executable: "/opt/homebrew/bin/python3.12",
                                          argumentPaths: [venv.appendingPathComponent("bin/app.py").path],
                                          workingDirectory: venv.path)]
        }
        let items = busy.scan(home: home.root, now: now)
        let venvItem = try #require(items.first { $0.kind == .pythonVenv })
        #expect(!venvItem.isPreselected && venvItem.isSelectable)
        let blocked = busy.remove([venvItem], home: home.root, now: now, mutator: FakeTrashMutator(trash: trash.root))
        #expect(blocked.removed.isEmpty)
        #expect(blocked.skippedReasons[.processRunning] == 1)
        #expect(FileManager.default.fileExists(atPath: venv.path))

        // 没有进程在用它：照常建议、照常删。
        var idle = quietScanner()
        idle.runningProcessUsage = { [] }
        let idleItems = idle.scan(home: home.root, now: now)
        let idleVenv = try #require(idleItems.first { $0.kind == .pythonVenv })
        #expect(idleVenv.isPreselected)
        let removed = idle.remove([idleVenv], home: home.root, now: now, mutator: FakeTrashMutator(trash: trash.root))
        #expect(removed.removed.count == 1)
        #expect(!FileManager.default.fileExists(atPath: venv.path))
    }

    @Test("删除项目构建产物：逐项重读进程列表，第一项后启动的 .venv 服务必须跳过第二项")
    func rechecksProcessUsageBeforeEachRemovedItem() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let now = Date()
        let old = now.addingTimeInterval(-30 * 86_400)
        func makeVenvRepo(_ name: String) throws -> URL {
            let repo = home.root.appendingPathComponent("Documents/GitHub/\(name)", isDirectory: true)
            for file in [".git/index", ".git/HEAD", ".git/logs/HEAD", "requirements.txt"] {
                let url = repo.appendingPathComponent(file)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("x".utf8).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
            let venv = repo.appendingPathComponent(".venv", isDirectory: true)
            try FileManager.default.createDirectory(at: venv.appendingPathComponent("bin"), withIntermediateDirectories: true)
            try Data("home = /usr/bin".utf8).write(to: venv.appendingPathComponent("pyvenv.cfg"))
            try Data(count: 4_096).write(to: venv.appendingPathComponent("bin/app.py"))
            for url in [venv.appendingPathComponent("bin/app.py"), venv.appendingPathComponent("bin"),
                        venv.appendingPathComponent("pyvenv.cfg"), venv] {
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
            return venv
        }

        let venvA = try makeVenvRepo("app-a")
        let venvB = try makeVenvRepo("app-b")
        let secondStarted = StopFlag()

        final class FlippingMutator: FileSystemMutating, @unchecked Sendable {
            let base: FakeTrashMutator
            let flag: StopFlag
            init(trash: URL, flag: StopFlag) {
                self.base = FakeTrashMutator(trash: trash)
                self.flag = flag
            }
            func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
            func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
            func moveToTrash(_ url: URL) throws -> URL {
                let moved = try base.moveToTrash(url)
                flag.set()
                return moved
            }
            func removePermanently(_ url: URL) throws {
                try base.removePermanently(url)
                flag.set()
            }
        }

        var scanner = quietScanner()
        scanner.runningProcessUsage = {
            if secondStarted.isSet {
                return [DevCacheScanner.ProcessUsage(
                    executable: "/opt/homebrew/bin/python3.12",
                    argumentPaths: [venvB.appendingPathComponent("bin/app.py").path],
                    workingDirectory: venvB.path
                )]
            }
            return []
        }

        let scanned = scanner.scan(home: home.root, now: now)
        let first = try #require(scanned.first { $0.path == venvA.path })
        let second = try #require(scanned.first { $0.path == venvB.path })

        let mutator = FlippingMutator(trash: trash.root, flag: secondStarted)
        let result = scanner.remove([first, second], home: home.root, now: now, mutator: mutator)
        #expect(result.removed.count == 1)
        #expect(result.removed.first?.item.path == venvA.path)
        #expect(result.skipped == 1)
        #expect(result.skippedReasons[.processRunning] == 1)
        #expect(!FileManager.default.fileExists(atPath: venvA.path))
        #expect(FileManager.default.fileExists(atPath: venvB.path))
    }

    @Test("有程序正从构建产物里运行：不建议、可以手动选；删的时候跳过；项目里别的 node 进程不挡住 Rust、.build 和 Xcode 构建数据")
    func runningProgramFromBuildOutputIsNotSuggested() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let now = Date()
        let old = now.addingTimeInterval(-30 * 86_400)
        let repo = home.root.appendingPathComponent("Documents/GitHub/app", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees"), withIntermediateDirectories: true)
        for file in [".git/index", ".git/HEAD", "Cargo.toml", "Package.swift", "package.json"] {
            let url = repo.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        func makeFolder(_ relative: String, _ bytes: Int = 4_096) throws -> URL {
            let url = repo.appendingPathComponent(relative, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(count: bytes).write(to: url.appendingPathComponent("blob.bin"))
            return url
        }
        let target = try makeFolder("target")
        let swiftBuild = try makeFolder(".build")
        let nodeModules = try makeFolder("node_modules")
        let nextBuild = try makeFolder(".next")
        let derived = repo.appendingPathComponent("build/DerivedData", isDirectory: true)
        try FileManager.default.createDirectory(at: derived.appendingPathComponent("Build/Intermediates.noindex"), withIntermediateDirectories: true)
        try Data("plist".utf8).write(to: derived.appendingPathComponent("info.plist"))
        try Data(count: 4_096).write(to: derived.appendingPathComponent("Build/Intermediates.noindex/x.o"))
        func ageAll(_ url: URL) {
            if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) {
                for case let item as URL in enumerator {
                    try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: item.path)
                }
            }
            try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        ageAll(repo)

        // 对照：没有任何进程在用，全是建议项。
        let idle = quietScanner().scan(home: home.root, now: now)
        #expect(idle.count == 5 && idle.allSatisfy { $0.isPreselected }, "\(idle.map { ($0.kind, $0.isPreselected) })")

        // 每种构建产物里都有一个程序正在运行（可执行文件就在里面）。
        let running: [ProjectArtifact.Kind: String] = [
            .rustTarget: target.appendingPathComponent("release/tool").path,
            .swiftBuild: swiftBuild.appendingPathComponent("release/tool").path,
            .nodeModules: nodeModules.appendingPathComponent(".bin/tsc").path,
            .nextBuild: nextBuild.appendingPathComponent("server.js").path,
            .xcodeDerivedData: derived.appendingPathComponent("Build/Products/Debug/App.app/Contents/MacOS/App").path,
        ]
        var busy = quietScanner()
        busy.runningProcessUsage = {
            running.map { DevCacheScanner.ProcessUsage(executable: $0.value, argumentPaths: [], workingDirectory: nil) }
        }
        let busyItems = busy.scan(home: home.root, now: now)
        for item in busyItems {
            #expect(!item.isPreselected, "\(item.kind) 里有程序在运行，不能当建议项")
            #expect(item.isSelectable, "\(item.kind) 仍然可以手动选")
        }
        // 删的时候每一项都跳过，什么都没动。
        let blocked = busy.remove(busyItems, home: home.root, now: now, mutator: FakeTrashMutator(trash: trash.root))
        #expect(blocked.removed.isEmpty)
        #expect(blocked.skipped == busyItems.count)
        #expect(blocked.skippedReasons[.processRunning] == busyItems.count)
        for url in [target, swiftBuild, nodeModules, nextBuild, derived] {
            #expect(RustFixture.exists(url))
        }

        // 项目里有个 node 进程（工作目录在项目里）：挡住 .venv／node_modules／.next，但不挡住 Rust、.build 和 Xcode 构建数据。
        var nodeInProject = quietScanner()
        nodeInProject.runningProcessUsage = {
            [DevCacheScanner.ProcessUsage(executable: "/opt/homebrew/bin/node", argumentPaths: [],
                                          workingDirectory: repo.path)]
        }
        let mixed = Dictionary(uniqueKeysWithValues: nodeInProject.scan(home: home.root, now: now).map { ($0.kind, $0) })
        #expect(mixed[.nodeModules]?.isPreselected == false)
        #expect(mixed[.nextBuild]?.isPreselected == false)
        #expect(mixed[.rustTarget]?.isPreselected == true)
        #expect(mixed[.swiftBuild]?.isPreselected == true)
        #expect(mixed[.xcodeDerivedData]?.isPreselected == true)

        // 进程表读不出来：哪一种都不建议，但都不挡住手动选。
        var unknown = quietScanner()
        unknown.runningProcessUsage = { nil }
        let unknownItems = unknown.scan(home: home.root, now: now)
        #expect(unknownItems.count == 5)
        #expect(unknownItems.allSatisfy { !$0.isPreselected && $0.isSelectable })
    }

    @Test("Xcode 只是开着（常驻的 XCBBuildService）：项目 .build 和构建数据照常清理；真的在编译或 xcodebuild 在跑时照旧挡住")
    func xcodeResidentServicesDoNotBlockProjectArtifacts() throws {
        #expect(!TempScanner.isProjectBuildRunning(among: ["Xcode", "XCBBuildService", "SWBBuildService"]))
        #expect(TempScanner.isProjectBuildRunning(among: ["xcodebuild"]))
        #expect(TempScanner.isProjectBuildRunning(among: ["swift-frontend"]))
        #expect(TempScanner.isProjectBuildRunning(among: nil), "进程表读不出来：当作有")
        // 开发者空间的判断不变：常驻的构建服务仍算在构建。
        #expect(TempScanner.isBuildRunning(among: ["XCBBuildService"]))
        #expect(TempScanner.isBuildRunning(among: ["SWBBuildService"]))
    }

    @Test("单独扫描项目构建产物：跳过没权限的 .Trash 和普通隐藏文件夹，只报告会进去找仓库的顶层文件夹（与概览一致）")
    @MainActor
    func standaloneScanSkipsUnreadableTrashAndHiddenFolders() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let store = try TestDirectory(); defer { store.cleanup() }
        let trashDir = home.root.appendingPathComponent(".Trash", isDirectory: true)
        let hiddenDir = home.root.appendingPathComponent(".secret", isDirectory: true)
        let documentsDir = home.root.appendingPathComponent("Documents", isDirectory: true)
        for dir in [trashDir, hiddenDir, documentsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        }
        defer {
            for dir in [trashDir, hiddenDir, documentsDir] {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            }
        }

        let model = ProjectArtifactsModel(
            access: FakeHomeAccess(home: home.root),
            scanner: quietScanner(),
            mutator: FakeTrashMutator(trash: store.root),
            logStore: DevCleanupLog(url: store.url("artifacts-log.json"))
        )
        await model.scan()
        let discovery = WorktreeScanner().discoverRepositories(home: home.root)
        #expect(FileInspection.unreadableChildren(of: home.root) == ["Documents"])
        #expect(model.unreadableFolders == ["Documents"])
        #expect(model.unreadableFolders == discovery.unreadableFolders)
    }
}
