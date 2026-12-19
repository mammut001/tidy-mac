import Darwin
import Foundation
import Testing
@testable import TidyMac

/// Claude 桌面版 iOS 模拟器的构建缓存（DevCleanup.swift 规则 13）。全部在临时的「假主目录」里进行。
@Suite("开发者空间：Claude iOS 模拟器的构建缓存")
struct ClaudeIOSSimCacheTests {
    private let builds = "Library/Application Support/Claude/simulator-builds"
    private let cache = "Library/Application Support/Claude/simulator-build-cache"
    private let helper = DevTargetCatalog.claudeIOSSimBundleID

    private struct Home {
        let dir: TestDirectory
        var url: URL { dir.root }
        init() throws { dir = try TestDirectory() }

        func roots() -> [DevRoot: URL] {
            let library = dir.root.appendingPathComponent("Library", isDirectory: true)
            try? FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            return [.library: library]
        }

        /// 一个子文件夹：里面有一份构建输出，文件夹和里面的东西都设成 `folderDaysAgo` 天前。
        /// `lastUsedDaysAgo` 不是 nil 时写 `.last-used`（毫秒时间戳，文件的修改时间也设成那个时间）。
        @discardableResult
        func child(_ path: String, folderDaysAgo: Double, lastUsedDaysAgo: Double? = nil, lastUsedText: String? = nil,
                   project: String? = nil) throws -> URL {
            let url = dir.root.appendingPathComponent(path, isDirectory: true)
            let derived = url.appendingPathComponent("DerivedData/Build", isDirectory: true)
            try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 4_096).write(to: derived.appendingPathComponent("obj.o"))
            if let lastUsedDaysAgo {
                let date = Date().addingTimeInterval(-lastUsedDaysAgo * 86_400)
                let text = lastUsedText ?? String(Int64(date.timeIntervalSince1970 * 1_000))
                let file = url.appendingPathComponent(".last-used")
                try Data(text.utf8).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            }
            if let project { try Data(project.utf8).write(to: url.appendingPathComponent(".project")) }
            let old = Date().addingTimeInterval(-folderDaysAgo * 86_400)
            for path in [derived.appendingPathComponent("obj.o").path, derived.path,
                         url.appendingPathComponent("DerivedData").path, url.path]
                + (project == nil ? [] : [url.appendingPathComponent(".project").path]) {
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
            }
            // 子文件夹的修改时间要在写完里面的东西之后再设。
            if let lastUsedDaysAgo {
                let file = url.appendingPathComponent(".last-used")
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-lastUsedDaysAgo * 86_400)],
                                                      ofItemAtPath: file.path)
            }
            return url
        }
    }

    private func scan(_ home: Home, running: Set<String> = []) -> DevCleanupReport {
        DevCacheScanner().scan(.init(roots: home.roots(), runningBundleIDs: running, now: Date()))
    }

    private func candidate(_ report: DevCleanupReport, _ path: String) -> DevCandidate? {
        report.candidates.first { $0.homeRelativePath == path }
    }

    // MARK: 目录表

    @Test("目录表：两项都是 Claude 的、按子文件夹列、不预勾、守 iOS 模拟器小程序而不是 Claude 主程序")
    func catalogEntries() throws {
        for (id, path) in [("claude.iosSim.builds", "Application Support/Claude/simulator-builds"),
                           ("claude.iosSim.cache", "Application Support/Claude/simulator-build-cache")] {
            let target = try #require(DevTargetCatalog.all.first { $0.id == id })
            #expect(target.root == .library)
            #expect(target.path == path)
            #expect(target.layout == .eachChild)
            #expect(target.owner == .claude)
            #expect(target.childActivityFile == ".last-used")
            #expect(target.runningAppBundleIDs == ["com.anthropic.claude.ios-sim"])
            #expect(!target.runningAppBundleIDs.contains(DevTargetCatalog.claudeBundleID), "Claude 主程序一直开着，拿它守卫就永远选不了")
            guard case let .cleanable(preselect, minimumAge) = target.handling else { Issue.record("应该是可清理"); continue }
            #expect(!preselect)
            #expect(minimumAge == 3 * 86_400)
        }
        #expect(DevTargetCatalog.all.first { $0.id == "claude.iosSim.builds" }?.orphanProjectFile == ".project")
        #expect(DevTargetCatalog.all.first { $0.id == "claude.iosSim.cache" }?.orphanProjectFile == nil)
    }

    // MARK: 最近用过

    @Test("1 小时前用过：不能选，也不算「App 正在运行」")
    func usedAnHourAgoIsBlocked() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.child("\(builds)/aaaa", folderDaysAgo: 30, lastUsedDaysAgo: 1.0 / 24)
        let report = scan(home)
        let item = try #require(candidate(report, "\(builds)/aaaa"))
        #expect(item.blockedBy == DevTarget.recentlyUsedBlock)
        #expect(item.isRecentlyUsed)
        #expect(!item.isPreselected)
        #expect(item.size > 0)
        #expect(report.blockedApps.isEmpty, "最近用过的不进「正在运行的 App」那一栏")
        #expect(report.reclaimable.inUse == item.size)
    }

    @Test("4 天前用过：能选，但不预勾")
    func usedFourDaysAgoIsSelectableNotPreselected() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.child("\(builds)/bbbb", folderDaysAgo: 30, lastUsedDaysAgo: 4, project: home.url.path)
        let item = try #require(candidate(scan(home), "\(builds)/bbbb"))
        #expect(item.blockedBy == nil)
        #expect(!item.isPreselected)
        #expect(!item.isOrphan)
        #expect(item.owner == .claude)
    }

    @Test("没有 .last-used：看文件夹的修改时间（1 小时前不能选，4 天前能选）")
    func missingMarkerFallsBackToFolderTime() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.child("\(builds)/fresh", folderDaysAgo: 1.0 / 24)
        try home.child("\(builds)/stale", folderDaysAgo: 4)
        let report = scan(home)
        #expect(candidate(report, "\(builds)/fresh")?.blockedBy == DevTarget.recentlyUsedBlock)
        #expect(candidate(report, "\(builds)/stale")?.blockedBy == nil)
        #expect(candidate(report, "\(builds)/stale")?.isPreselected == false)
    }

    @Test("读不懂的 .last-used 当作没有：看文件夹的修改时间")
    func garbageMarkerFallsBack() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.child("\(builds)/g1", folderDaysAgo: 4, lastUsedDaysAgo: 4, lastUsedText: "not a number")
        try home.child("\(builds)/g2", folderDaysAgo: 4, lastUsedDaysAgo: 4, lastUsedText: "-5")
        try home.child("\(builds)/g3", folderDaysAgo: 1.0 / 24, lastUsedDaysAgo: 4, lastUsedText: "x")
        let report = scan(home)
        #expect(candidate(report, "\(builds)/g1")?.blockedBy == nil)
        #expect(candidate(report, "\(builds)/g2")?.blockedBy == nil)
        // 记录读不懂时，文件夹自己刚改过的也算用过。
        #expect(candidate(report, "\(builds)/g3")?.blockedBy == DevTarget.recentlyUsedBlock)
    }

    @Test(".last-used 说刚用过，但文件夹修改时间很旧：以较晚的为准（更保守）")
    func laterOfMarkerAndFolderWins() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.child("\(builds)/recent", folderDaysAgo: 30, lastUsedDaysAgo: 0.01)
        #expect(candidate(scan(home), "\(builds)/recent")?.isRecentlyUsed == true)
    }

    @Test("共享编译缓存同样按子文件夹、同样看 .last-used")
    func cacheEntryFollowsTheSameRule() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.child("\(cache)/cache-all-1", folderDaysAgo: 30, lastUsedDaysAgo: 5)
        try home.child("\(cache)/cache-all-2", folderDaysAgo: 30, lastUsedDaysAgo: 0.02)
        let report = scan(home)
        let old = try #require(candidate(report, "\(cache)/cache-all-1"))
        #expect(old.targetID == "claude.iosSim.cache")
        #expect(old.blockedBy == nil && !old.isPreselected)
        #expect(candidate(report, "\(cache)/cache-all-2")?.isRecentlyUsed == true)
    }

    // MARK: 在用的 App

    @Test("iOS 模拟器小程序在运行：整批不能选；Claude 主程序在运行：不影响这两项")
    func helperGuardsButMainAppDoesNot() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.child("\(builds)/old", folderDaysAgo: 30, lastUsedDaysAgo: 30)
        try home.child("\(cache)/cache-all-1", folderDaysAgo: 30, lastUsedDaysAgo: 30)
        let helperRunning = scan(home, running: [helper])
        #expect(helperRunning.candidates.count == 2)
        #expect(helperRunning.candidates.allSatisfy { $0.blockedBy == helper && !$0.isPreselected })
        #expect(helperRunning.blockedApps.map(\.bundleID) == [helper])

        let mainRunning = scan(home, running: [DevTargetCatalog.claudeBundleID])
        #expect(mainRunning.candidates.count == 2)
        #expect(mainRunning.candidates.allSatisfy { $0.blockedBy == nil })
    }

    // MARK: 孤儿

    @Test("源项目已经不存在、又三天没用：算建议项；源项目还在、读不懂、不是绝对路径：不算")
    func orphanDetection() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let gone = home.url.appendingPathComponent("no-such-project/Focus.xcodeproj").path
        try home.child("\(builds)/orphan", folderDaysAgo: 30, lastUsedDaysAgo: 30, project: gone + "\n")
        try home.child("\(builds)/live", folderDaysAgo: 30, lastUsedDaysAgo: 30, project: home.url.path)
        try home.child("\(builds)/relative", folderDaysAgo: 30, lastUsedDaysAgo: 30, project: "Focus.xcodeproj")
        try home.child("\(builds)/empty", folderDaysAgo: 30, lastUsedDaysAgo: 30, project: "")
        try home.child("\(builds)/noproject", folderDaysAgo: 30, lastUsedDaysAgo: 30)
        try home.child("\(builds)/orphanRecent", folderDaysAgo: 30, lastUsedDaysAgo: 0.01, project: gone)
        let report = scan(home)
        let orphan = try #require(candidate(report, "\(builds)/orphan"))
        #expect(orphan.isOrphan && orphan.isPreselected && orphan.blockedBy == nil)
        for name in ["live", "relative", "empty", "noproject"] {
            let item = try #require(candidate(report, "\(builds)/\(name)"))
            #expect(!item.isOrphan && !item.isPreselected && item.blockedBy == nil, "\(name)")
        }
        let recent = try #require(candidate(report, "\(builds)/orphanRecent"))
        #expect(recent.isOrphan && !recent.isPreselected && recent.isRecentlyUsed, "孤儿也不能碰刚用过的")
        // 只有「建议项」会被「全选建议项」选中。
        #expect(report.preselectedIDs == [orphan.id])
    }

    @Test("共享编译缓存没有 .project：永远不算孤儿，不预勾")
    func cacheIsNeverOrphan() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        try home.child("\(cache)/cache-all-1", folderDaysAgo: 30, lastUsedDaysAgo: 30, project: "/no/such/project")
        let item = try #require(candidate(scan(home), "\(cache)/cache-all-1"))
        #expect(!item.isOrphan && !item.isPreselected)
    }

    // MARK: 符号链接

    @Test("符号链接不跟随：子文件夹是链接、.last-used 是链接、整个目录是链接")
    func symlinksAreRefused() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let elsewhere = try TestDirectory(); defer { elsewhere.cleanup() }
        let outside = elsewhere.root.appendingPathComponent("important", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4_096).write(to: outside.appendingPathComponent("keep.txt"))

        // 子文件夹是指向别处的链接：不列。
        let base = home.url.appendingPathComponent(builds, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("linked"), withDestinationURL: outside)

        // .last-used 是链接，指向的文件说「刚刚用过」：不跟随，文件夹自己的时间（4 天前）说了算，能选。
        // 链接自己的修改时间也设成 4 天前，免得它自己的时间让文件夹看起来是新的。
        let real = elsewhere.root.appendingPathComponent("recent-last-used")
        try Data(String(Int64(Date().timeIntervalSince1970 * 1_000)).utf8).write(to: real)
        let linkedMarker = try home.child("\(builds)/linkedMarker", folderDaysAgo: 4)
        let marker = linkedMarker.appendingPathComponent(".last-used")
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: real)
        let old = Int(Date().addingTimeInterval(-4 * 86_400).timeIntervalSince1970)
        var times = [timeval(tv_sec: old, tv_usec: 0), timeval(tv_sec: old, tv_usec: 0)]
        #expect(lutimes(marker.path, &times) == 0)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-4 * 86_400)], ofItemAtPath: linkedMarker.path)

        // simulator-build-cache 整个是链接：什么都不列。
        let cacheLink = home.url.appendingPathComponent(cache, isDirectory: true)
        try FileManager.default.createSymbolicLink(at: cacheLink, withDestinationURL: outside)

        let report = scan(home)
        #expect(report.candidates.map(\.homeRelativePath) == ["\(builds)/linkedMarker"])
        #expect(report.candidates.first?.blockedBy == nil)
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("keep.txt").path))
    }

    @Test(".project 是链接：不读，不算孤儿")
    func projectFileSymlinkIgnored() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let elsewhere = try TestDirectory(); defer { elsewhere.cleanup() }
        let real = elsewhere.root.appendingPathComponent("project-file")
        try Data("/no/such/project".utf8).write(to: real)
        let child = try home.child("\(builds)/linkedProject", folderDaysAgo: 30, lastUsedDaysAgo: 30)
        try FileManager.default.createSymbolicLink(at: child.appendingPathComponent(".project"), withDestinationURL: real)
        let item = try #require(candidate(scan(home), "\(builds)/linkedProject"))
        #expect(!item.isOrphan && !item.isPreselected)
    }

    // MARK: 只碰目录表里的位置

    @Test("Claude 的其他数据（登录、存储）和构建输出里面的东西都不单独列出")
    func nothingElseInClaudeFolderIsListed() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let claude = "Library/Application Support/Claude"
        for name in ["Local Storage", "IndexedDB", "Session Storage", "Partitions/x/Local Storage"] {
            let url = home.url.appendingPathComponent("\(claude)/\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 4_096).write(to: url.appendingPathComponent("data"))
        }
        try home.child("\(builds)/abcd", folderDaysAgo: 30, lastUsedDaysAgo: 30)
        let report = scan(home)
        #expect(report.candidates.map(\.homeRelativePath) == ["\(builds)/abcd"])
        #expect(report.notices.isEmpty)
    }

    // MARK: 移动前再核对

    @Test("扫描之后又用起来了：移动前再核对，跳过，什么都不动")
    func trashRechecksRecentUse() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let url = try home.child("\(builds)/abcd", folderDaysAgo: 30, lastUsedDaysAgo: 30)
        let report = scan(home)
        let item = try #require(candidate(report, "\(builds)/abcd"))
        #expect(item.blockedBy == nil)

        // 扫描之后，Claude 又开始用它。
        try Data(String(Int64(Date().timeIntervalSince1970 * 1_000)).utf8).write(to: url.appendingPathComponent(".last-used"))

        let mutator = FakeTrashMutator(trash: trash.root)
        let result = DevCleanupService.trash([item], roots: home.roots(), runningBundleIDs: [], mutator: mutator)
        #expect(result.moved.isEmpty)
        #expect(result.skipped.map { $0.reason } == [.recentlyUsed])
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("三天没用的：移到废纸篓，原位置不再有")
    func trashMovesStaleBuild() throws {
        let home = try Home(); defer { home.dir.cleanup() }
        let trash = try TestDirectory(); defer { trash.cleanup() }
        let url = try home.child("\(builds)/abcd", folderDaysAgo: 30, lastUsedDaysAgo: 30)
        let item = try #require(candidate(scan(home), "\(builds)/abcd"))
        let mutator = FakeTrashMutator(trash: trash.root)
        let result = DevCleanupService.trash([item], roots: home.roots(), runningBundleIDs: [], mutator: mutator)
        #expect(result.moved.count == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // 小程序在运行时同样拒绝。
        let url2 = try home.child("\(builds)/efgh", folderDaysAgo: 30, lastUsedDaysAgo: 30)
        let item2 = try #require(candidate(scan(home), "\(builds)/efgh"))
        let blocked = DevCleanupService.trash([item2], roots: home.roots(), runningBundleIDs: [helper], mutator: mutator)
        #expect(blocked.moved.isEmpty)
        #expect(FileManager.default.fileExists(atPath: url2.path))
    }
}
