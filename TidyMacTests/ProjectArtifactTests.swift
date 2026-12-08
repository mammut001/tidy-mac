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

    /// 一个 git 项目 rusty，src-tauri/target 是一个仿真的 Rust target（今天刚编译过）。返回 target 和精简应该腾出的字节数。
    @discardableResult
    static func makeTarget(home: URL) throws -> (target: URL, expectedTrim: Int64) {
        let repo = home.appendingPathComponent("Documents/GitHub/rusty")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "[package]\n".write(to: repo.appendingPathComponent("src-tauri/Cargo.toml").creatingParent(), atomically: true, encoding: .utf8)
        let target = repo.appendingPathComponent("src-tauri/target")
        let debug = target.appendingPathComponent("debug")
        let deps = debug.appendingPathComponent("deps")
        let fingerprint = debug.appendingPathComponent(".fingerprint")
        let incremental = debug.appendingPathComponent("incremental")
        let a = "aaaaaaaaaaaaaaaa", b = "bbbbbbbbbbbbbbbb"
        // (路径, 修改几天前, 访问几天前)
        var timed: [(URL, Double, Double?)] = []
        func file(_ url: URL, _ modified: Double, accessed: Double? = nil, bytes: Int = 12_000) throws {
            try write(url, bytes: bytes)
            timed.append((url, modified, accessed))
        }
        try write(debug.appendingPathComponent(".cargo-lock"), bytes: 0)
        // serde：a 是旧的（10 天），b 是最新的（5 天，虽然也不新，但它是最新的那份，永远保留）。
        try file(deps.appendingPathComponent("libserde-\(a).rlib"), 10)
        try file(deps.appendingPathComponent("libserde-\(a).rmeta"), 10)
        try file(deps.appendingPathComponent("serde-\(a).d"), 10)
        try file(deps.appendingPathComponent("libserde-\(b).rlib"), 5)
        try file(deps.appendingPathComponent("serde-\(b).d"), 5)
        // a 的 rlib 在 profile 顶层还有一个硬链接：删了 deps 里的也腾不出空间，不能算。
        try FileManager.default.linkItem(at: deps.appendingPathComponent("libserde-\(a).rlib"),
                                         to: debug.appendingPathComponent("libserde.rlib"))
        // a 的 rmeta 在同一组里还有一个硬链接：两个都删，只算一次。
        try FileManager.default.linkItem(at: deps.appendingPathComponent("libserde-\(a).rmeta"),
                                         to: deps.appendingPathComponent("serde-\(a).extra"))
        // app：c 不是最新的，但昨天还用过，保留；d 是最新的。
        try file(deps.appendingPathComponent("app-cccccccccccccccc"), 1)
        try file(deps.appendingPathComponent("app-cccccccccccccccc.app.1a2b3c4d-cgu.0.rcgu.o"), 1)
        try file(deps.appendingPathComponent("app-dddddddddddddddd"), 0)
        // log：1 修改是 20 天前，但一小时前还被读过（访问时间），保留；2 是 20 天没碰，删；3 最新。
        try file(deps.appendingPathComponent("liblog-1111111111111111.rlib"), 20, accessed: 0.04)
        try file(deps.appendingPathComponent("liblog-2222222222222222.rlib"), 20)
        try file(deps.appendingPathComponent("log-2222222222222222.d"), 20)
        try file(deps.appendingPathComponent("liblog-3333333333333333.rlib"), 0)
        // 对不上名字的不碰。
        try file(deps.appendingPathComponent("random.txt"), 30)
        try file(deps.appendingPathComponent("libfoo.rlib"), 30)
        // .fingerprint：跟着删掉的组一起删；构建脚本的（哈希不在 deps 里）不碰。
        try file(fingerprint.appendingPathComponent("serde-\(a)/lib-serde"), 10, bytes: 100)
        try file(fingerprint.appendingPathComponent("serde-\(b)/lib-serde"), 5, bytes: 100)
        try file(fingerprint.appendingPathComponent("log-2222222222222222/lib-log"), 20, bytes: 100)
        try file(fingerprint.appendingPathComponent("serde-9999999999999999/run-build-script"), 30, bytes: 100)
        // build/ 一律不碰，哪怕哈希和要删的一样。
        try file(debug.appendingPathComponent("build/serde-\(a)/out/generated.rs"), 30)
        // incremental：app 的 1abc 旧（删），2def 最新，3ghi 本身旧但下一层一小时前改过（保留）；serde 只有一份（保留）。
        try file(incremental.appendingPathComponent("app-1abc/s-old/x.o"), 10)
        try file(incremental.appendingPathComponent("app-2def/s-new/x.o"), 1)
        try file(incremental.appendingPathComponent("app-3ghi/s-mid/x.o"), 10)
        try file(incremental.appendingPathComponent("serde-9xyz/s/x.o"), 30)
        // profile 顶层的东西、bundle/ 不碰。
        try file(debug.appendingPathComponent("app"), 30)
        try file(debug.appendingPathComponent("bundle/macos/App.app/Contents/MacOS/App"), 30)
        // 嵌套的 target/<平台>/<profile>/ 也是 profile。
        let nested = target.appendingPathComponent("aarch64-apple-darwin/release")
        try write(nested.appendingPathComponent(".cargo-build-lock"), bytes: 0)
        try file(nested.appendingPathComponent("deps/libx-0000000000000001.rlib"), 30)
        try file(nested.appendingPathComponent("deps/libx-0000000000000002.rlib"), 10)

        for (url, modified, accessed) in timed { setTimes(url, modified: modified, accessed: accessed) }
        for dir in ["app-1abc/s-old", "app-1abc", "app-2def/s-new", "app-2def", "app-3ghi", "serde-9xyz/s", "serde-9xyz"] {
            setTimes(incremental.appendingPathComponent(dir), modified: dir.hasPrefix("app-2def") ? 1 : dir.hasPrefix("app-1abc") ? 10 : dir.hasPrefix("serde") ? 30 : 10)
        }
        setTimes(incremental.appendingPathComponent("app-3ghi/s-mid"), modified: 0.04)

        let expected = [
            deps.appendingPathComponent("libserde-\(a).rmeta"), deps.appendingPathComponent("serde-\(a).d"),
            deps.appendingPathComponent("liblog-2222222222222222.rlib"), deps.appendingPathComponent("log-2222222222222222.d"),
            fingerprint.appendingPathComponent("serde-\(a)/lib-serde"),
            fingerprint.appendingPathComponent("log-2222222222222222/lib-log"),
            incremental.appendingPathComponent("app-1abc/s-old/x.o"),
            nested.appendingPathComponent("deps/libx-0000000000000001.rlib"),
        ].reduce(Int64(0)) { $0 + allocated($1) }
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

    @Test("Rust target 规矩 4、5：最新的保留，三天没用过的旧版本连同 .fingerprint 删掉；顶层、bundle、build、对不上名字的不碰；硬链接按真正释放的算")
    func trimsStaleParts() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let (target, expected) = try RustFixture.makeTarget(home: home.root)
        #expect(expected > 0)
        let measured = CargoTargetSweep.measure(target, now: now)
        #expect(measured.trimmable == expected, "\(measured.trimmable) vs \(expected)")
        #expect(measured.size > measured.trimmable)

        let scanner = ProjectArtifactScanner()
        let item = try #require(scanner.scan(home: home.root, now: now).first { $0.kind == .rustTarget })
        #expect(item.trimmableSize == expected)
        #expect(item.canTrim)
        let outcome = scanner.trim(item, home: home.root, now: now)
        #expect(outcome == .trimmed(freed: expected, complete: true), "\(outcome)")

        let debug = target.appendingPathComponent("debug")
        func has(_ path: String) -> Bool { RustFixture.exists(debug.appendingPathComponent(path)) }
        let a = "aaaaaaaaaaaaaaaa", b = "bbbbbbbbbbbbbbbb"
        // 删掉的：
        for gone in ["deps/libserde-\(a).rlib", "deps/libserde-\(a).rmeta", "deps/serde-\(a).d", "deps/serde-\(a).extra",
                     "deps/liblog-2222222222222222.rlib", "deps/log-2222222222222222.d",
                     ".fingerprint/serde-\(a)", ".fingerprint/log-2222222222222222", "incremental/app-1abc"] {
            #expect(!has(gone), "应该删掉：\(gone)")
        }
        #expect(!RustFixture.exists(target.appendingPathComponent("aarch64-apple-darwin/release/deps/libx-0000000000000001.rlib")))
        // 留着的：
        for kept in ["deps/libserde-\(b).rlib", "deps/serde-\(b).d", "deps/app-cccccccccccccccc",
                     "deps/app-cccccccccccccccc.app.1a2b3c4d-cgu.0.rcgu.o", "deps/app-dddddddddddddddd",
                     "deps/liblog-1111111111111111.rlib", "deps/liblog-3333333333333333.rlib",
                     "deps/random.txt", "deps/libfoo.rlib",
                     ".fingerprint/serde-\(b)", ".fingerprint/serde-9999999999999999",
                     "build/serde-\(a)/out/generated.rs",
                     "incremental/app-2def", "incremental/app-3ghi", "incremental/serde-9xyz",
                     "app", "libserde.rlib", "bundle/macos/App.app/Contents/MacOS/App", ".cargo-lock"] {
            #expect(has(kept), "应该留着：\(kept)")
        }
        #expect(RustFixture.exists(target.appendingPathComponent("aarch64-apple-darwin/release/deps/libx-0000000000000002.rlib")))
        // 再量一次：已经没有能精简的了。
        #expect(CargoTargetSweep.measure(target, now: now).trimmable == 0)
    }

    @Test("Rust target 规矩 6：删到一半失败就按实际删掉的算；删不掉的那组 deps 先删了 .fingerprint，cargo 只会重新编译它")
    func partialTrimReportsActualFreed() throws {
        let home = try TestDirectory()
        let (target, expected) = try RustFixture.makeTarget(home: home.root)
        let deps = target.appendingPathComponent("debug/deps")
        chmod(deps.path, 0o555)
        defer { chmod(deps.path, 0o755); home.cleanup() }
        let scanner = ProjectArtifactScanner()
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

        let found = ProjectArtifactScanner().scan(home: home.root, now: now)
        let rust = try #require(found.first { $0.kind == .rustTarget })
        #expect(rust.isRecent && rust.isSelectable && !rust.isPreselected && !rust.isBuilding)
        let node = try #require(found.first { $0.kind == .nodeModules })
        #expect(node.isRecent && !node.isSelectable)

        // 一个月没编译的 Rust target 是建议项。
        RustFixture.backdate(target, days: 30)
        #expect(ProjectArtifactScanner().scan(home: home.root, now: now).first { $0.kind == .rustTarget }?.isPreselected == true)

        // 正在编译（真的有人锁着）：不能选、不能精简、不是建议项。
        let cargo = try #require(FakeCargo(target.appendingPathComponent("debug/.cargo-lock")))
        let building = try #require(ProjectArtifactScanner().scan(home: home.root, now: now).first { $0.kind == .rustTarget })
        #expect(building.isBuilding && !building.isSelectable && !building.canTrim && !building.isPreselected)
        #expect(ProjectArtifactScanner().trim(rust, home: home.root, now: now) == .building)
        cargo.stop()
        // 换成注入的探针也一样。
        let probe = ProjectArtifactScanner(cargoLocks: { _ in nil })
        #expect(probe.scan(home: home.root, now: now).first { $0.kind == .rustTarget }?.isBuilding == true)
    }

    @Test("Rust target 删除时再核对：扫描之后开始编译的跳过；没在编译的今天编译过也能删，删的时候拿着 cargo 的锁")
    func removeRechecksBuildLock() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let (target, _) = try RustFixture.makeTarget(home: home.root)
        let lock = target.appendingPathComponent("debug/.cargo-lock")
        let item = try #require(ProjectArtifactScanner().scan(home: home.root, now: now).first { $0.kind == .rustTarget })
        #expect(item.isSelectable)

        // 扫描之后 cargo 开始编译了：跳过。
        let cargo = try #require(FakeCargo(lock))
        let blocked = ProjectArtifactScanner().remove([item], home: home.root, now: now, mutator: POSIXFileSystemMutator(),
                                                      permanently: true)
        #expect(blocked.removed.isEmpty && blocked.skipped == 1)
        cargo.stop()
        #expect(RustFixture.exists(target))
        let probe = ProjectArtifactScanner(cargoLocks: { _ in nil })
        #expect(probe.remove([item], home: home.root, now: now, mutator: POSIXFileSystemMutator(), permanently: true).skipped == 1)
        #expect(RustFixture.exists(target))

        // 没在编译：删掉，删的时候锁在我们手里，删完就放了。
        let mutator = LockCheckingMutator(lockFile: lock)
        let result = ProjectArtifactScanner().remove([item], home: home.root, now: now, mutator: mutator, permanently: true)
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
        let scanner = ProjectArtifactScanner()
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
        let scanner = ProjectArtifactScanner()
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
            access: FakeHomeAccess(home: home.root),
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
        let scanner = ProjectArtifactScanner()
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
