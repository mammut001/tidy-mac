import Foundation
import Testing
@testable import TidyMac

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
        return repo
    }

    @Test("只认旁边有项目文件的；链接、dist、隐藏文件夹里的不认；工作树里的也找；三天内的不能选，两周没构建的默认勾")
    func findsArtifacts() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        _ = try setup(home.root)
        let found = ProjectArtifactScanner().scan(home: home.root, now: Self.now)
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
        let scanner = ProjectArtifactScanner()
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

    @Test("默认移到废纸篓：记下废纸篓位置，文件还在（可以放回原处）")
    func trashesByDefault() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let repo = try setup(home.root)
        let scanner = ProjectArtifactScanner()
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
            access: FakeHomeAccess(home: home.root),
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
