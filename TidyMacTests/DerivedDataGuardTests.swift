import Foundation
import Testing
@testable import TidyMac

/// DerivedData 的「在用」信号（开发者空间规则 14）：文件夹自己和第一层的修改时间看不出构建，
/// 要往深处看，并且挡住有编译器或 xcodebuild 在运行的时候。全部在临时的「假主目录」里进行。
@Suite("开发者空间：DerivedData 在用信号")
struct DerivedDataGuardTests {
    private let derived = "Library/Developer/Xcode/DerivedData"

    private struct Home {
        let dir: TestDirectory
        var url: URL { dir.root }
        init() throws { dir = try TestDirectory() }

        func roots() -> [DevRoot: URL] {
            var result: [DevRoot: URL] = [:]
            for root in DevRoot.allCases {
                let url = dir.root.appendingPathComponent(root.homeRelativePath, isDirectory: true)
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                result[root] = url
            }
            return result
        }

        func setDate(_ url: URL, daysAgo: Double) throws {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)],
                                                  ofItemAtPath: url.path)
        }

        /// 项目文件夹：文件夹和第一层都是 `daysAgo` 天前；`deepDaysAgo` 不为空时，在 Logs/Package/ 下
        /// （第三层）放一个这么多天前的文件，它的上级文件夹的修改时间保持 `daysAgo`。
        @discardableResult
        func project(_ path: String, daysAgo: Double = 8, deepDaysAgo: Double? = nil, extraFiles: Int = 0) throws -> URL {
            let url = dir.root.appendingPathComponent(path, isDirectory: true)
            let fm = FileManager.default
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 64).write(to: url.appendingPathComponent("info.plist"))
            try setDate(url.appendingPathComponent("info.plist"), daysAgo: daysAgo)
            var deepFolders: [URL] = []
            if let deepDaysAgo {
                let logs = url.appendingPathComponent("Logs", isDirectory: true)
                let package = logs.appendingPathComponent("Package", isDirectory: true)
                try fm.createDirectory(at: package, withIntermediateDirectories: true)
                let log = package.appendingPathComponent("build.xcactivitylog")
                try Data(repeating: 2, count: 64).write(to: log)
                try setDate(log, daysAgo: deepDaysAgo)
                deepFolders = [package, logs]
            }
            for index in 0..<extraFiles {
                let file = url.appendingPathComponent("extra-\(index).bin")
                try Data(repeating: 3, count: 8).write(to: file)
                try setDate(file, daysAgo: daysAgo)
            }
            for folder in deepFolders { try setDate(folder, daysAgo: daysAgo) }
            try setDate(url, daysAgo: daysAgo)
            return url
        }
    }

    private func scan(_ home: Home, buildRunning: Bool = false, running: Set<String> = [],
                      scanner: DevCacheScanner = DevCacheScanner()) -> DevCleanupReport {
        // 不看这台 Mac 上真的在跑什么：DerivedData 现在也按「有没有程序从里面运行」守卫。
        scanner.scan(.init(roots: home.roots(), runningBundleIDs: running, now: Date(), buildRunning: { buildRunning },
                           runningProcessPaths: { [] }))
    }

    private func candidate(_ report: DevCleanupReport, _ path: String) -> DevCandidate? {
        report.candidates.first { $0.homeRelativePath == path }
    }

    // MARK: 往深处看

    @Test("第一层看起来 8 天没动，但第三层有 1 天前的文件：不是建议项，也不能选")
    func deepRecentFileBlocks() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.project("\(derived)/Busy-abc", daysAgo: 8, deepDaysAgo: 1)
        try home.project("\(derived)/Idle-def", daysAgo: 8)
        let report = scan(home)
        let busy = try #require(candidate(report, "\(derived)/Busy-abc"))
        #expect(!busy.isPreselected)
        #expect(busy.blockedBy == DevTarget.recentActivityBlock)
        #expect(busy.isRecentlyActive && busy.isInUseBlock)
        #expect(busy.modifiedAt.timeIntervalSinceNow > -2 * 86_400, "最后改动时间取深处最新的")
        // 对照：真的一直没动的照旧是建议项。
        let idle = try #require(candidate(report, "\(derived)/Idle-def"))
        #expect(idle.isPreselected && idle.blockedBy == nil)
        #expect(!report.preselectedIDs.contains(busy.id))
        // 不算「某个 App 在运行」。
        #expect(report.blockedApps.isEmpty)
    }

    @Test("深处的文件也是 8 天前：照旧是建议项")
    func deepOldFileStaysSuggested() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.project("\(derived)/Idle-abc", daysAgo: 8, deepDaysAgo: 9)
        let item = try #require(candidate(scan(home), "\(derived)/Idle-abc"))
        #expect(item.isPreselected && item.blockedBy == nil)
    }

    @Test("深处的文件太多没查完：可以手动选，但绝不自动勾选，行里写明没查完")
    func walkOverLimitStaysSelectable() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.project("\(derived)/Big-abc", daysAgo: 8, extraFiles: 12)
        var scanner = DevCacheScanner()
        scanner.deepLimit = 5
        let big = try #require(candidate(scan(home, scanner: scanner), "\(derived)/Big-abc"))
        // 没查完不等于「正在用」：可以选，但不预勾，也不算建议项。
        #expect(big.blockedBy == nil && !big.isPreselected)
        #expect(big.deepCheckIncomplete && !big.isRecentlyActive)
        #expect(DeveloperCleanupView.detail(for: big).contains("文件太多"))
        #expect(!DeveloperCleanupView.detail(for: big).contains("过几天"))
        // 上限够用时没问题。
        scanner.deepLimit = 100
        let ok = try #require(candidate(scan(home, scanner: scanner), "\(derived)/Big-abc"))
        #expect(ok.blockedBy == nil && ok.isPreselected && !ok.deepCheckIncomplete)
    }

    @Test("Xcode 缓存文件夹也往深处看")
    func xcodeCacheLooksDeep() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.project("Library/Caches/com.apple.dt.Xcode", daysAgo: 2, deepDaysAgo: 0.01)
        let item = try #require(candidate(scan(home), "Library/Caches/com.apple.dt.Xcode"))
        #expect(!item.isPreselected)
        #expect(item.blockedBy == DevTarget.recentActivityBlock)
    }

    // MARK: 构建进程

    @Test("有编译器或 xcodebuild 在运行：DerivedData 每一项都不能选，写明原因；别的缓存不受影响")
    func buildRunningBlocksDerivedData() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.project("\(derived)/Idle-abc", daysAgo: 30)
        try home.project("\(derived)/SDKExplicitPrecompiledModules", daysAgo: 30)
        try home.project("Library/Caches/Homebrew", daysAgo: 30)
        let report = scan(home, buildRunning: true)
        for path in ["\(derived)/Idle-abc", "\(derived)/SDKExplicitPrecompiledModules"] {
            let item = try #require(candidate(report, path))
            #expect(item.blockedBy == DevTarget.buildRunningBlock && item.isBuildRunning && item.isInUseBlock)
            #expect(!item.isPreselected)
        }
        #expect(report.blockedApps.isEmpty, "不是某个 App 在运行，不并进「正在运行的 App」")
        #expect(candidate(report, "Library/Caches/Homebrew")?.isPreselected == true)
        // 没有构建在跑：恢复。
        #expect(candidate(scan(home, buildRunning: false), "\(derived)/Idle-abc")?.isPreselected == true)
    }

    @Test("没有需要守卫的项时不去读进程表")
    func processTableOnlyReadWhenNeeded() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.project("Library/Caches/Homebrew", daysAgo: 30)
        final class Counter: @unchecked Sendable { var count = 0 }
        let counter = Counter()
        _ = DevCacheScanner().scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                         buildRunning: { counter.count += 1; return false }))
        #expect(counter.count == 0)
        try home.project("\(derived)/A-abc", daysAgo: 30)
        try home.project("\(derived)/B-abc", daysAgo: 30)
        _ = DevCacheScanner().scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                         buildRunning: { counter.count += 1; return false }))
        #expect(counter.count == 1, "整次扫描只问一次")
    }

    @Test("进程名：xcodebuild、XCBBuildService、SWBBuildService 和编译器算在构建；swift-plugin-server 不算；读不出进程表当作有")
    func processNames() {
        #expect(TempScanner.isBuildRunning(among: ["launchd", "xcodebuild"]))
        #expect(TempScanner.isBuildRunning(among: ["XCBBuildService"]))
        #expect(TempScanner.isBuildRunning(among: ["SWBBuildService"]))
        #expect(TempScanner.isBuildRunning(among: ["swift-frontend"]))
        #expect(TempScanner.isBuildRunning(among: ["clang-17"]))
        #expect(!TempScanner.isBuildRunning(among: ["launchd", "swift-plugin-server", "Finder"]))
        #expect(!TempScanner.isBuildRunning(among: []))
        #expect(TempScanner.isBuildRunning(among: nil), "进程表读不出来：当作有构建在运行")
        // 临时文件页的模块缓存规则不受影响：常驻的 XCBBuildService 不算编译器。
        #expect(!TempScanner.isCompilerName("XCBBuildService") && !TempScanner.isCompilerName("xcodebuild"))
        #expect(TempScanner.runningProcessNames()?.isEmpty == false)
    }

    // MARK: 共用的编译缓存

    @Test("SDKExplicitPrecompiledModules、ModuleCache.noindex、CompilationCache.noindex：永远不是建议项，也不往深处看；项目照旧")
    func sharedCachesNeverPreselected() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let shared = ["SDKExplicitPrecompiledModules", "ModuleCache.noindex", "CompilationCache.noindex"]
        for name in shared { try home.project("\(derived)/\(name)", daysAgo: 60, extraFiles: 12) }
        try home.project("\(derived)/Idle-abc", daysAgo: 60)
        var scanner = DevCacheScanner()
        scanner.deepLimit = 5   // 共用缓存里文件很多，看深处会「没查完」：它们不靠这个，靠不预勾和构建进程守卫
        let report = scan(home, scanner: scanner)
        for name in shared {
            let item = try #require(candidate(report, "\(derived)/\(name)"))
            #expect(item.isSharedCache)
            #expect(!item.isPreselected)
            #expect(item.blockedBy == nil, "没有构建在跑时可以手动选")
        }
        #expect(candidate(report, "\(derived)/Idle-abc")?.isPreselected == true)
        #expect(candidate(report, "\(derived)/Idle-abc")?.isSharedCache == false)
        #expect(report.preselectedIDs == ["\(derived)/Idle-abc"])
    }

    // MARK: 清理前再核对

    @Test("扫描之后才开始构建：清理跳过，原因是 buildRunning，什么都没动")
    func cleanSkipsWhenBuildStartsAfterScan() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let url = try home.project("\(derived)/Idle-abc", daysAgo: 30)
        let item = try #require(candidate(scan(home), "\(derived)/Idle-abc"))
        #expect(item.isPreselected)
        let mutator = FakeTrashMutator(trash: trash.root)
        for permanently in [false, true] {
            let result = DevCleanupService.trash([item], permanently: permanently, roots: home.roots(), runningBundleIDs: [],
                                                 mutator: mutator, buildRunning: { true }, runningProcessPaths: { [] })
            #expect(result.moved.isEmpty)
            #expect(result.skipped.map { $0.reason } == [.buildRunning])
        }
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(mutator.trashed.isEmpty)
        // 构建结束：照常移到废纸篓。
        let ok = DevCleanupService.trash([item], roots: home.roots(), runningBundleIDs: [], mutator: mutator,
                                         buildRunning: { false }, runningProcessPaths: { [] })
        #expect(ok.moved.count == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("扫描之后深处有了新写入：清理跳过")
    func cleanSkipsWhenDeepFileChangesAfterScan() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let url = try home.project("\(derived)/Idle-abc", daysAgo: 30, deepDaysAgo: 30)
        let item = try #require(candidate(scan(home), "\(derived)/Idle-abc"))
        #expect(item.isPreselected)
        // 扫描之后，一次构建写了深处的日志，而第一层、Logs 文件夹的修改时间都不变。
        let log = url.appendingPathComponent("Logs/Package/build.xcactivitylog")
        try Data(repeating: 9, count: 128).write(to: log)
        try home.setDate(url, daysAgo: 30)
        try home.setDate(url.appendingPathComponent("Logs/Package"), daysAgo: 30)
        let mutator = FakeTrashMutator(trash: trash.root)
        let result = DevCleanupService.trash([item], roots: home.roots(), runningBundleIDs: [], mutator: mutator,
                                             buildRunning: { false }, runningProcessPaths: { [] })
        #expect(result.moved.isEmpty)
        #expect(result.skipped.map { $0.reason } == [.buildRunning])
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("清理时深处文件太多没查完：建议项照旧跳过；用户亲手勾选的照常清理，但真发现近期改动仍跳过")
    func cleanWithIncompleteWalk() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let url = try home.project("\(derived)/Big-abc", daysAgo: 30, extraFiles: 12)
        let item = try #require(candidate(scan(home), "\(derived)/Big-abc"))
        var scanner = DevCacheScanner()
        scanner.deepLimit = 5
        let mutator = FakeTrashMutator(trash: trash.root)

        // 建议项没查完：不动。
        let preselected = DevCandidate(targetID: item.targetID, root: item.root, homeRelativePath: item.homeRelativePath,
                                       owner: item.owner, size: item.size, modifiedAt: item.modifiedAt,
                                       blockedBy: nil, isPreselected: true)
        let skipped = DevCleanupService.trash([preselected], roots: home.roots(), runningBundleIDs: [],
                                              mutator: mutator, scanner: scanner, buildRunning: { false }, runningProcessPaths: { [] })
        #expect(skipped.moved.isEmpty)
        #expect(skipped.skipped.map { $0.reason } == [.buildRunning])
        #expect(FileManager.default.fileExists(atPath: url.path))

        // 用户亲手勾选的（没查完）：照常移到废纸篓。
        let chosen = DevCandidate(targetID: item.targetID, root: item.root, homeRelativePath: item.homeRelativePath,
                                  owner: item.owner, size: item.size, modifiedAt: item.modifiedAt,
                                  blockedBy: nil, isPreselected: false)
        let moved = DevCleanupService.trash([chosen], roots: home.roots(), runningBundleIDs: [],
                                            mutator: mutator, scanner: scanner, buildRunning: { false }, runningProcessPaths: { [] })
        #expect(moved.moved.count == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("清理时深处真的有了新改动：用户亲手勾选的也照旧跳过")
    func cleanSkipsHandTickedWhenDeepChanged() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let url = try home.project("\(derived)/Big-abc", daysAgo: 30, deepDaysAgo: 0.01)
        let item = try #require(candidate(scan(home), "\(derived)/Big-abc"))
        // 深处能查完（上限够用），查到的是 0.01 天前的文件：不是建议项，但用户可以手动勾。
        let chosen = DevCandidate(targetID: item.targetID, root: item.root, homeRelativePath: item.homeRelativePath,
                                  owner: item.owner, size: item.size, modifiedAt: item.modifiedAt,
                                  blockedBy: nil, isPreselected: false)
        let result = DevCleanupService.trash([chosen], roots: home.roots(), runningBundleIDs: [],
                                             mutator: FakeTrashMutator(trash: trash.root),
                                             buildRunning: { false }, runningProcessPaths: { [] })
        #expect(result.moved.isEmpty)
        #expect(result.skipped.map { $0.reason } == [.buildRunning])
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("别的缓存清理时不查进程表")
    func otherTargetsIgnoreBuildGuard() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        try home.project("Library/Caches/Homebrew", daysAgo: 30)
        let item = try #require(candidate(scan(home), "Library/Caches/Homebrew"))
        let result = DevCleanupService.trash([item], roots: home.roots(), runningBundleIDs: [],
                                             mutator: FakeTrashMutator(trash: trash.root), buildRunning: { true },
                                             runningProcessPaths: { [] })
        #expect(result.moved.count == 1)
    }

    // MARK: 源项目已经不存在（规则 15）

    /// 给 DerivedData 文件夹写一份 info.plist（Xcode 记源项目路径用的就是这一项）。
    /// 写文件会改动文件夹自己的修改时间，写完再把它拨回去（`home.project` 设成的那一天）。
    private func writeWorkspace(_ folder: URL, _ workspace: String, folderDaysAgo: Double = 2) throws {
        let plist: [String: Any] = ["WorkspacePath": workspace, "LastUpgradeCheck": "1600"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let file = folder.appendingPathComponent("info.plist")
        try data.write(to: file)
        let date = Date().addingTimeInterval(-folderDaysAgo * 86_400)
        for url in [file, folder] {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
    }

    @Test("源项目已经不存在的 DerivedData：两天没用过就是建议项；源项目还在的仍要等一周")
    func orphanWorkspaceIsSuggestedAfterOneDay() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let gone = home.url.appendingPathComponent("Documents/Gone/App.xcodeproj").path
        let live = home.url.appendingPathComponent("Documents/GitHub/app/App.xcodeproj")
        try FileManager.default.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: live)
        let orphan = try home.project("\(derived)/Gone-abc", daysAgo: 2)
        try writeWorkspace(orphan, gone)
        let kept = try home.project("\(derived)/Live-def", daysAgo: 2)
        try writeWorkspace(kept, live.path)

        let report = scan(home)
        let orphanItem = try #require(candidate(report, "\(derived)/Gone-abc"))
        #expect(orphanItem.isOrphan)
        #expect(orphanItem.isPreselected && orphanItem.blockedBy == nil)
        #expect(DeveloperCleanupView.detail(for: orphanItem).contains("源项目已经不存在"))
        // 源项目还在：两天不够，照旧要等一周。
        let keptItem = try #require(candidate(report, "\(derived)/Live-def"))
        #expect(!keptItem.isOrphan)
        #expect(!keptItem.isPreselected)
        #expect(!DeveloperCleanupView.detail(for: keptItem).contains("源项目已经不存在"))
        // 深处一天内有改动：照样当作还在用。
        let busy = try home.project("\(derived)/Busy-ghi", daysAgo: 2, deepDaysAgo: 0.5)
        try writeWorkspace(busy, gone)
        let busyItem = try #require(candidate(scan(home), "\(derived)/Busy-ghi"))
        #expect(!busyItem.isPreselected && busyItem.blockedBy == DevTarget.recentActivityBlock)
    }

    @Test("源项目不存在要保守：没 plist、读不出、相对路径、外接盘没挂载、没有权限都按还在处理")
    func orphanWorkspaceIsConservative() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let gone = home.url.appendingPathComponent("Documents/Gone/App.xcodeproj").path
        // 没有 info.plist。
        let noPlist = try home.project("\(derived)/NoPlist-abc", daysAgo: 2)
        try FileManager.default.removeItem(at: noPlist.appendingPathComponent("info.plist"))
        #expect(!DevCacheScanner.isOrphanWorkspace(at: noPlist))
        // plist 读不出来（不是合法的属性列表）。
        let garbage = try home.project("\(derived)/Garbage-abc", daysAgo: 2)
        try Data(repeating: 1, count: 64).write(to: garbage.appendingPathComponent("info.plist"))
        #expect(!DevCacheScanner.isOrphanWorkspace(at: garbage))
        // 相对路径。
        let relative = try home.project("\(derived)/Relative-abc", daysAgo: 2)
        try writeWorkspace(relative, "App.xcodeproj")
        #expect(!DevCacheScanner.isOrphanWorkspace(at: relative))
        // 外接盘：卷没挂载时整条路径当然「不存在」，但那不代表项目没了。
        let volume = try home.project("\(derived)/Volume-abc", daysAgo: 2)
        try writeWorkspace(volume, "/Volumes/TidyMacNoSuchDisk/App/App.xcodeproj")
        #expect(!DevCacheScanner.isOrphanWorkspace(at: volume))
        // 路径还在。
        let live = home.url.appendingPathComponent("Documents/GitHub/app/App.xcodeproj")
        try FileManager.default.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: live)
        let existing = try home.project("\(derived)/Existing-abc", daysAgo: 2)
        try writeWorkspace(existing, live.path)
        #expect(!DevCacheScanner.isOrphanWorkspace(at: existing))
        // 目录能读、里面明确不存在。
        let orphan = try home.project("\(derived)/Gone-abc", daysAgo: 2)
        try writeWorkspace(orphan, gone)
        #expect(DevCacheScanner.isOrphanWorkspace(at: orphan))
        // 没有权限看上级（沙盒里没授权的文件夹）：EPERM／EACCES 不算孤儿。
        let lockedParent = home.url.appendingPathComponent("Locked")
        try FileManager.default.createDirectory(at: lockedParent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedParent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedParent.path) }
        let locked = try home.project("\(derived)/Locked-abc", daysAgo: 2)
        try writeWorkspace(locked, lockedParent.appendingPathComponent("App.xcodeproj").path)
        #expect(!DevCacheScanner.isOrphanWorkspace(at: locked), "上级看不到时不能断定项目没了")
    }

    @Test("生成出来的工程暂时不在但工程根目录标志还在时不算孤儿；删掉的工作树仍算孤儿")
    func generatedProjectIsNotOrphanButDeletedWorktreeIs() throws {
        let home = try Home(); defer { home.dir.cleanup() }

        // XcodeGen 项目：.xcodeproj 暂时不在，但同级目录里有 .git 和 project.yml。
        let xcodegenRoot = home.url.appendingPathComponent("Code/xcodegen-app")
        try FileManager.default.createDirectory(at: xcodegenRoot.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("name: App\n".utf8).write(to: xcodegenRoot.appendingPathComponent("project.yml"))
        let xcodegenDD = try home.project("\(derived)/XcodeGen-abc", daysAgo: 2)
        try writeWorkspace(xcodegenDD, xcodegenRoot.appendingPathComponent("App.xcodeproj").path)
        #expect(!DevCacheScanner.isOrphanWorkspace(at: xcodegenDD), "生成出来的工程目录暂时不在但 .git／project.yml 还在")

        // Expo 项目：ios/ 目录暂时不在，但上层 expo-app 里有 package.json。
        let expoRoot = home.url.appendingPathComponent("Code/expo-app")
        try FileManager.default.createDirectory(at: expoRoot, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: expoRoot.appendingPathComponent("package.json"))
        let expoDD = try home.project("\(derived)/Expo-abc", daysAgo: 2)
        try writeWorkspace(expoDD, expoRoot.appendingPathComponent("ios/App.xcworkspace").path)
        #expect(!DevCacheScanner.isOrphanWorkspace(at: expoDD), "ios/ 被 clean 掉但 package.json 还在")

        // 已删除的工作树：最近的已存在目录是 repo/.claude/worktrees（本身没有工程标志），不能往上找到 repo/.git。
        let repoRoot = home.url.appendingPathComponent("Code/repo")
        try FileManager.default.createDirectory(at: repoRoot.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let worktreesDir = repoRoot.appendingPathComponent(".claude/worktrees")
        try FileManager.default.createDirectory(at: worktreesDir, withIntermediateDirectories: true)
        let worktreeDD = try home.project("\(derived)/Worktree-abc", daysAgo: 2)
        try writeWorkspace(worktreeDD, worktreesDir.appendingPathComponent("wt-1/App.xcodeproj").path)
        #expect(DevCacheScanner.isOrphanWorkspace(at: worktreeDD), "已删除的工作树仍应判定为孤儿")
    }

    @Test("清理前再读一次源项目：又出现了就回到一周的规矩，这次不动")
    func cleanRechecksOrphanWorkspace() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let workspace = home.url.appendingPathComponent("Documents/GitHub/app/App.xcodeproj")
        let folder = try home.project("\(derived)/Gone-abc", daysAgo: 2)
        try writeWorkspace(folder, workspace.path)
        let item = try #require(candidate(scan(home), "\(derived)/Gone-abc"))
        #expect(item.isPreselected)

        // 扫描之后源项目又出现了（relay 用同一个路径重新检出）：不再是孤儿，两天不够旧。
        try FileManager.default.createDirectory(at: workspace.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: workspace)
        let result = DevCleanupService.trash([item], roots: home.roots(), runningBundleIDs: [],
                                             mutator: FakeTrashMutator(trash: trash.root),
                                             buildRunning: { false }, runningProcessPaths: { [] })
        #expect(result.moved.isEmpty)
        #expect(result.skipped.map { $0.reason } == [.recentlyUsed])
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    // MARK: 文案

    @Test("界面：不能选的原因各有一句话，共用缓存写明会重新生成；没查完有自己的说明")
    @MainActor
    func detailTexts() throws {
        func make(blocked: String?, shared: Bool = false, incomplete: Bool = false) -> DevCandidate {
            DevCandidate(targetID: "xcode.derivedData", root: .library, homeRelativePath: "\(derived)/X", owner: .xcode,
                         size: 10, modifiedAt: Date(), blockedBy: blocked, isPreselected: false, isSharedCache: shared,
                         deepCheckIncomplete: incomplete)
        }
        let running = DeveloperCleanupView.detail(for: make(blocked: DevTarget.buildRunningBlock))
        let active = DeveloperCleanupView.detail(for: make(blocked: DevTarget.recentActivityBlock))
        let shared = DeveloperCleanupView.detail(for: make(blocked: nil, shared: true))
        let incomplete = DeveloperCleanupView.detail(for: make(blocked: nil, incomplete: true))
        #expect(running.contains("正在构建"))
        #expect(active.contains("最近有改动") && !active.contains("文件太多"))
        #expect(incomplete.contains("文件太多") && !incomplete.contains("过几天"))
        #expect(shared.contains("共享编译缓存") && shared.contains("重新生成") && shared.contains("不能恢复"))
        #expect(DeveloperCleanupView.title(for: make(blocked: nil, shared: true)).hasPrefix("共享编译缓存"))
    }
}
