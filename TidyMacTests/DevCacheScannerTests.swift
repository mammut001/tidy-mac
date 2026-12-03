import Foundation
import Testing
@testable import TidyMac

/// 开发者空间清理的规则（见 DevCleanup.swift 开头）。全部在临时的「假主目录」里进行。
@Suite("开发者空间：找出可以清理的缓存")
struct DevCacheScannerTests {
    // MARK: 假主目录

    private struct FakeHome {
        let dir: TestDirectory
        var url: URL { dir.root }

        init() throws { dir = try TestDirectory() }

        func roots(_ only: [DevRoot] = DevRoot.allCases) -> [DevRoot: URL] {
            var result: [DevRoot: URL] = [:]
            for root in only {
                let url = dir.root.appendingPathComponent(root.homeRelativePath, isDirectory: true)
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                result[root] = url
            }
            return result
        }

        /// 建一个装着一个文件的文件夹，并把文件夹和里面的文件都设成 `daysAgo` 天前。
        @discardableResult
        func folder(_ path: String, daysAgo: Double = 60, bytes: Int = 10) throws -> URL {
            let url = dir.root.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let file = url.appendingPathComponent("data.bin")
            try Data(repeating: 1, count: bytes).write(to: file)
            let date = Date().addingTimeInterval(-daysAgo * 86_400)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            return url
        }
    }

    private func scan(_ home: FakeHome, roots: [DevRoot] = DevRoot.allCases, running: Set<String> = []) -> DevCleanupReport {
        DevCacheScanner().scan(.init(roots: home.roots(roots), runningBundleIDs: running, now: Date()))
    }

    private func candidate(_ report: DevCleanupReport, _ path: String) -> DevCandidate? {
        report.candidates.first { $0.homeRelativePath == path }
    }

    // MARK: 规则 1：只认目录表

    @Test("目录表外的文件夹不碰，哪怕叫 Caches")
    func onlyCatalogedLocations() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Caches/SomeRandomApp")
        try home.folder("Library/Caches/Homebrew")
        let report = scan(home)
        #expect(report.candidates.map(\.homeRelativePath) == ["Library/Caches/Homebrew"])
    }

    @Test("模型、Playwright 浏览器、Xcode 归档受保护：只列出，永远不能选")
    func protectedLocationsAreNeverCandidates() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".cache/huggingface/hub")
        try home.folder("Library/Caches/ms-playwright/chromium-1")
        try home.folder("Library/Developer/Xcode/Archives/2026-01-01")
        let report = scan(home)
        #expect(report.candidates.isEmpty)
        #expect(Set(report.notices.filter(\.isProtected).map(\.targetID))
                == ["huggingface.models", "playwright.browsers", "xcode.archives"])
    }

    /// 可清理的规则会不会选中受保护的位置（或它里面的东西）。按布局判断，不只比路径前缀。
    static func couldSelect(_ target: DevTarget, protectedPath p: String) -> Bool {
        let base = target.path == "." ? target.root.homeRelativePath : target.root.homeRelativePath + "/" + target.path
        if p == base || base.hasPrefix(p + "/") { return true }   // 就是它，或在受保护位置里面
        guard p.hasPrefix(base + "/") else { return false }
        let rest = p.dropFirst(base.count + 1).split(separator: "/").map(String.init)
        switch target.layout {
        case .directory, .eachChild, .deviceSupport:
            return true
        case let .childrenWithSuffix(suffix):
            return rest[0].hasSuffix(suffix)
        case let .matchingChildren(prefixes, subpath):
            guard prefixes.contains(where: { rest[0].hasPrefix($0) }) else { return false }
            return rest.count == 1 || rest[1] == subpath
        }
    }

    @Test("目录表本身：可清理的规则选不到受保护的位置；ID 不重复")
    func catalogNeverOverlapsProtectedPaths() {
        let cleanable = DevTargetCatalog.all.filter { if case .cleanable = $0.handling { true } else { false } }
        let guarded = DevTargetCatalog.all.filter { if case .cleanable = $0.handling { false } else { true } }
        for a in cleanable {
            for b in guarded {
                let pb = b.root.homeRelativePath + "/" + b.path
                #expect(!Self.couldSelect(a, protectedPath: pb), "\(a.id) 可能选中 \(b.id)")
            }
        }
        #expect(Set(DevTargetCatalog.all.map(\.id)).count == DevTargetCatalog.all.count, "目录表 ID 重复")
    }

    @Test("重叠判断本身能发现问题")
    func overlapCheckCatchesProblems() {
        let sweep = DevTarget(id: "t", root: .library, path: "Caches", layout: .eachChild, owner: .yarn,
                              handling: .cleanable(preselect: true, minimumAge: 0))
        #expect(Self.couldSelect(sweep, protectedPath: "Library/Caches/ms-playwright"))
        let suffix = DevTarget(id: "t", root: .library, path: "Caches", layout: .childrenWithSuffix("-updater"), owner: .appUpdates,
                               handling: .cleanable(preselect: true, minimumAge: 0))
        #expect(!Self.couldSelect(suffix, protectedPath: "Library/Caches/ms-playwright"))
        #expect(Self.couldSelect(suffix, protectedPath: "Library/Caches/foo-updater"))
    }

    // MARK: 其他 App

    @Test("App 更新下载：一天以上的默认勾选；ShipIt 对应的 App 在运行时不能选；不相干的文件夹不碰")
    func appUpdateDownloads() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Caches/manus-updater", daysAgo: 3)
        try home.folder("Library/Caches/orca-updater", daysAgo: 0.5)
        try home.folder("Library/Caches/com.anthropic.claudefordesktop.ShipIt", daysAgo: 3)
        try home.folder("Library/Caches/tm", daysAgo: 30)
        try home.folder("Library/Caches/-updater", daysAgo: 30)   // 只有后缀、没有名字：不算
        let report = scan(home, running: ["com.anthropic.claudefordesktop"])
        #expect(candidate(report, "Library/Caches/manus-updater")?.isPreselected == true)
        #expect(candidate(report, "Library/Caches/orca-updater")?.isPreselected == false, "刚下载的更新可能正等着安装")
        let shipit = try #require(candidate(report, "Library/Caches/com.anthropic.claudefordesktop.ShipIt"))
        #expect(shipit.blockedBy == "com.anthropic.claudefordesktop")
        #expect(candidate(report, "Library/Caches/tm") == nil)
        #expect(candidate(report, "Library/Caches/-updater") == nil)
    }

    @Test("浏览器：只碰磁盘缓存子目录；浏览器在运行时不能选")
    func browserCaches() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Caches/Google/Chrome/Default/Cache", daysAgo: 2)
        try home.folder("Library/Caches/Google/Chrome/Default/Code Cache", daysAgo: 2)
        try home.folder("Library/Caches/Google/Chrome/Default/Storage", daysAgo: 2)
        try home.folder("Library/Caches/Google/Chrome/Profile 1/Cache", daysAgo: 2)
        try home.folder("Library/Caches/Firefox/Profiles/abc.default-release/cache2", daysAgo: 2)
        try home.folder("Library/Caches/Firefox/Profiles/abc.default-release/startupCache", daysAgo: 2)
        let paths = Set(scan(home).candidates.map(\.homeRelativePath))
        #expect(paths == [
            "Library/Caches/Google/Chrome/Default/Cache",
            "Library/Caches/Google/Chrome/Default/Code Cache",
            "Library/Caches/Google/Chrome/Profile 1/Cache",
            "Library/Caches/Firefox/Profiles/abc.default-release/cache2",
        ])
        let running = scan(home, running: ["com.google.Chrome"])
        #expect(running.candidates.filter { $0.owner == .chrome }.allSatisfy { $0.blockedBy == "com.google.Chrome" })
        #expect(candidate(running, "Library/Caches/Firefox/Profiles/abc.default-release/cache2")?.blockedBy == nil)
    }

    @Test("Codex 内置浏览器受保护；SwiftPM 缓存可清理")
    func codexBrowserProtectedSwiftPMCleanable() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Caches/Codex/codex-browser-app", daysAgo: 30)
        try home.folder("Library/Caches/org.swift.swiftpm", daysAgo: 3)
        let report = scan(home)
        #expect(report.candidates.map(\.homeRelativePath) == ["Library/Caches/org.swift.swiftpm"])
        #expect(report.notices.contains { $0.targetID == "codex.browser" && $0.isProtected })
    }

    // MARK: 2：只给建议

    @Test("模拟器设备与测试设备副本只给官方命令，不能选")
    func simulatorsAreAdvisoryOnly() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Developer/CoreSimulator/Devices/UDID-1")
        try home.folder("Library/Developer/XCTestDevices/UDID-2")
        try home.folder(".codex/sessions/2026")
        let report = scan(home)
        #expect(report.candidates.isEmpty)
        let commands = Dictionary(uniqueKeysWithValues: report.notices.map { ($0.targetID, $0.command) })
        #expect(commands["simulator.devices"] == "xcrun simctl delete unavailable")
        #expect(commands["simulator.testDevices"] == "xcrun simctl --set testing delete all")
        #expect(commands["codex.sessions"] == .some(nil))
        #expect(report.notices.first { $0.targetID == "codex.sessions" }?.appBundleID == "com.lanshuagent.kanjo")
    }

    // MARK: Xcode

    @Test("DerivedData：每个项目一项；一周没动的默认勾选，最近用过的只列出")
    func derivedDataPerProject() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Developer/Xcode/DerivedData/Old-abc", daysAgo: 10)
        try home.folder("Library/Developer/Xcode/DerivedData/New-def", daysAgo: 1)
        let report = scan(home)
        #expect(candidate(report, "Library/Developer/Xcode/DerivedData/Old-abc")?.isPreselected == true)
        #expect(candidate(report, "Library/Developer/Xcode/DerivedData/New-def")?.isPreselected == false)
    }

    @Test("Xcode 正在运行：它的缓存都不能选（规则 4）")
    func runningAppBlocksItsCaches() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Developer/Xcode/DerivedData/Old-abc", daysAgo: 10)
        try home.folder("Library/Caches/com.apple.dt.Xcode", daysAgo: 10)
        try home.folder("Library/Application Support/Claude/Cache", daysAgo: 10)
        let report = scan(home, running: ["com.apple.dt.Xcode"])
        let derived = try #require(candidate(report, "Library/Developer/Xcode/DerivedData/Old-abc"))
        #expect(derived.blockedBy == "com.apple.dt.Xcode")
        #expect(!derived.isPreselected)
        #expect(candidate(report, "Library/Caches/com.apple.dt.Xcode")?.blockedBy == "com.apple.dt.Xcode")
        // 别的 App 的缓存不受影响。
        #expect(candidate(report, "Library/Application Support/Claude/Cache")?.blockedBy == nil)

        let claudeRunning = scan(home, running: ["com.anthropic.claudefordesktop"])
        #expect(candidate(claudeRunning, "Library/Application Support/Claude/Cache")?.blockedBy == "com.anthropic.claudefordesktop")
    }

    @Test("设备支持文件：保留每个平台最新的版本，认不出版本的也保留")
    func deviceSupportKeepsNewest() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let base = "Library/Developer/Xcode/iOS DeviceSupport"
        try home.folder("\(base)/iPhone15,2 17.4 (21E213)", daysAgo: 90)
        try home.folder("\(base)/iPhone16,1 18.1 (22B83)", daysAgo: 90)
        try home.folder("\(base)/iPhone15,2 18.1 (22B83)", daysAgo: 90)
        try home.folder("\(base)/Mystery", daysAgo: 90)
        let report = scan(home)
        #expect(report.candidates.map(\.homeRelativePath) == ["\(base)/iPhone15,2 17.4 (21E213)"])
        #expect(report.candidates.first?.isPreselected == true)
    }

    @Test func deviceSupportVersionParsing() {
        #expect(DevCacheScanner.deviceSupportVersion("iPhone15,2 18.1 (22B83)") == [18, 1])
        #expect(DevCacheScanner.deviceSupportVersion("17.4 (21E213)") == [17, 4])
        #expect(DevCacheScanner.deviceSupportVersion("iPhone15,2 18.1.1 (22B91)") == [18, 1, 1])
        #expect(DevCacheScanner.deviceSupportVersion("Mystery") == nil)
    }

    // MARK: 5：符号链接

    @Test("路径上有符号链接的一律不碰")
    func symlinksAreNeverFollowed() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let elsewhere = try TestDirectory(); defer { elsewhere.cleanup() }
        let outside = elsewhere.root.appendingPathComponent("important")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: outside.appendingPathComponent("keep.txt"))
        _ = home.roots()
        let caches = home.url.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: caches.appendingPathComponent("Homebrew"), withDestinationURL: outside)
        #expect(scan(home).candidates.isEmpty)
    }

    // MARK: 其他

    @Test("uv 只列出；没授权的位置跳过；空文件夹不列")
    func miscRules() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".cache/uv/wheels", daysAgo: 10)
        try home.folder(".npm/_cacache", daysAgo: 10)
        try FileManager.default.createDirectory(at: home.url.appendingPathComponent("Library/Caches/pip"), withIntermediateDirectories: true)
        let report = scan(home)
        #expect(candidate(report, ".cache/uv")?.isPreselected == false)
        #expect(candidate(report, ".npm/_cacache")?.isPreselected == true)
        #expect(candidate(report, "Library/Caches/pip") == nil, "空文件夹没有可腾的空间")
        // 只授权了 .npm：其他位置即使存在也不看。
        #expect(scan(home, roots: [.npm]).candidates.map(\.homeRelativePath) == [".npm/_cacache"])
    }

    @Test("Antigravity 各个目录下的 cache 都能找到")
    func antigravityCaches() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".gemini/antigravity/cache", daysAgo: 3)
        try home.folder(".gemini/antigravity-cli/cache", daysAgo: 3)
        try home.folder(".gemini/other-tool/cache", daysAgo: 3)
        let paths = Set(scan(home).candidates.map(\.homeRelativePath))
        #expect(paths == [".gemini/antigravity/cache", ".gemini/antigravity-cli/cache"])
    }
}
