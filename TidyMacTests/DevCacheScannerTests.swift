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

        /// 建一个空文件（工具的使用记录），修改时间设成 `daysAgo` 天前。
        @discardableResult
        func marker(_ path: String, daysAgo: Double) throws -> URL {
            let url = dir.root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)],
                                                  ofItemAtPath: url.path)
            return url
        }
    }

    private func scan(_ home: FakeHome, roots: [DevRoot] = DevRoot.allCases, running: Set<String> = [],
                      processes: [String]? = [],
                      processUsages: [DevCacheScanner.ProcessUsage]? = []) -> DevCleanupReport {
        // 也不看这台 Mac 上有没有程序从构建缓存里运行（DerivedData 的守卫，规则 15、16）。
        DevCacheScanner().scan(.init(roots: home.roots(roots), runningBundleIDs: running, now: Date(),
                                     buildRunning: { false }, runningProcesses: { processes },
                                     runningProcessPaths: { [] }, runningProcessUsage: { processUsages }))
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

    @Test("模型、Xcode 归档受保护：只列出，永远不能选；Playwright 浏览器无 .links 时保守阻止")
    func protectedLocationsAreNeverCandidates() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".cache/huggingface/hub")
        try home.folder("Library/Caches/ms-playwright/chromium-1")
        try home.folder("Library/Developer/Xcode/Archives/2026-01-01")
        let report = scan(home)
        // Playwright 浏览器已改为按 .links 判定孤儿修订版；缺少 .links 时保守阻止，仍不能选。
        #expect(report.candidates.count == 1)
        let pw = try #require(report.candidates.first)
        #expect(pw.targetID == "playwright.browsers" && pw.isPlaywrightInUse && !pw.isPreselected)
        #expect(Set(report.notices.filter(\.isProtected).map(\.targetID))
                == ["huggingface.models", "xcode.archives"])
    }

    /// 可清理的规则会不会选中受保护的位置（或它里面的东西）。按布局判断，不只比路径前缀。
    static func couldSelect(_ target: DevTarget, protectedPath p: String) -> Bool {
        let base = target.path == "." ? target.root.homeRelativePath : target.root.homeRelativePath + "/" + target.path
        if p == base || base.hasPrefix(p + "/") { return true }   // 就是它，或在受保护位置里面
        guard p.hasPrefix(base + "/") else { return false }
        let rest = p.dropFirst(base.count + 1).split(separator: "/").map(String.init)
        switch target.layout {
        case .directory, .eachChild, .deviceSupport, .eachChildExceptNewest:
            return true
        case let .childrenWithSuffix(suffix):
            return rest[0].hasSuffix(suffix)
        case let .childrenWithSuffixSubpath(suffix, subpath):
            guard rest[0].hasSuffix(suffix) && rest[0].count > suffix.count else { return false }
            return rest.count == 1 || rest[1] == subpath
        case .childrenNotIn:
            return SimulatorScanner.isUDID(rest[0])
        case let .childrenMatching(pattern):
            return rest[0].range(of: pattern, options: .regularExpression) != nil
        case let .namedChildren(names):
            return names.contains(rest[0])
        case .versionedDirsExcludingSymlinkTargets:
            return true
        case .playwrightBrowsers:
            return DevCacheScanner.isPlaywrightBrowserDirectoryName(rest[0])
        case .antigravityScratchDerivedData:
            return rest[0].hasPrefix("antigravity") && (rest.count < 2 || rest[1] == "brain")
                && (rest.count < 4 || rest[3] == "scratch")
        case .electronCaches:
            func hits(_ inner: [String]) -> Bool {
                let joined = inner.joined(separator: "/")
                return DevTarget.electronCacheSubpaths.contains { sub in
                    joined == sub || joined.hasPrefix(sub + "/") || sub.hasPrefix(joined + "/")
                }
            }
            if rest[0] == "Partitions" { return rest.count <= 2 || hits(Array(rest.dropFirst(2))) }
            return hits(rest)
        case let .matchingChildren(prefixes, subpath):
            guard prefixes.contains(where: { rest[0].hasPrefix($0) }) else { return false }
            return rest.count == 1 || rest[1] == subpath
        case let .grandchildNamed(name, excludingPrefixes):
            guard !excludingPrefixes.contains(where: { rest[0].hasPrefix($0) }) else { return false }
            return rest.count == 1 || rest[1] == name
        }
    }

    @Test("目录表本身：可清理的规则选不到受保护的位置；ID 不重复")
    func catalogNeverOverlapsProtectedPaths() {
        let cleanable = DevTargetCatalog.all.filter { if case .cleanable = $0.handling { true } else { false } }
        let guarded = DevTargetCatalog.all.filter { if case .cleanable = $0.handling { false } else { true } }
        for a in cleanable {
            for b in guarded {
                // 唯一的例外：每台 Android 模拟器只给命令，但它里面的 snapshots/default_boot 可以单独清。
                if a.id == "android.avdSnapshots", b.id == "android.avd" { continue }
                let pb = b.root.homeRelativePath + "/" + b.path
                #expect(!Self.couldSelect(a, protectedPath: pb), "\(a.id) 可能选中 \(b.id)")
            }
        }
        #expect(Set(DevTargetCatalog.all.map(\.id)).count == DevTargetCatalog.all.count, "目录表 ID 重复")
    }

    @Test("重叠判断本身能发现问题")
    func overlapCheckCatchesProblems() {
        let electron = DevTarget(id: "t", root: .library, path: "Application Support/X", layout: .electronCaches, owner: .claude,
                                 handling: .cleanable(preselect: true, minimumAge: 0))
        #expect(Self.couldSelect(electron, protectedPath: "Library/Application Support/X/Partitions/p/Code Cache/js"))
        #expect(Self.couldSelect(electron, protectedPath: "Library/Application Support/X/Service Worker"))
        #expect(!Self.couldSelect(electron, protectedPath: "Library/Application Support/X/Local Storage"))
        #expect(!Self.couldSelect(electron, protectedPath: "Library/Application Support/X/Partitions/p/IndexedDB"))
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

    @Test("Codex：Caches/Codex 里只列 Chromium 缓存子目录；Application Support/Codex 和其他东西永远不列")
    func codexChromiumCachesOnly() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let base = "Library/Caches/Codex"
        for sub in ["Default/Cache", "Default/Code Cache", "Default/Partitions/codex-browser-app/Cache",
                    "Default/Partitions/codex-browser-app/Code Cache", "Default/Partitions/p2/Service Worker/CacheStorage",
                    "codex-browser-app/Cache", "codex-browser-app/Code Cache"] {
            try home.folder("\(base)/\(sub)", daysAgo: 2)
        }
        // 缓存目录里的存储类数据、没见过的文件夹：不碰。
        for sub in ["Default/Local Storage", "Default/IndexedDB", "Default/Partitions/codex-browser-app/IndexedDB",
                    "Default/Partitions/codex-browser-app/Local Storage", "codex-browser-app/Local Storage",
                    "Other", "Other/Cache", "bin"] {
            try home.folder("\(base)/\(sub)", daysAgo: 2)
        }
        // 真正的 App 数据在 Application Support。
        try home.folder("Library/Application Support/Codex/Cache", daysAgo: 2)
        try home.folder("Library/Application Support/Codex/Local Storage", daysAgo: 2)
        let report = scan(home)
        let codex = report.candidates.filter { $0.owner == .codex }
        #expect(Set(codex.map(\.homeRelativePath)) == Set([
            "Default/Cache", "Default/Code Cache", "Default/Partitions/codex-browser-app/Cache",
            "Default/Partitions/codex-browser-app/Code Cache", "Default/Partitions/p2/Service Worker/CacheStorage",
            "codex-browser-app/Cache", "codex-browser-app/Code Cache",
        ].map { "\(base)/\($0)" }))
        #expect(!report.candidates.contains { $0.homeRelativePath.contains("Application Support/Codex") })
        #expect(report.notices.allSatisfy { $0.owner != .codex || $0.targetID == "codex.sessions" })
        #expect(codex.allSatisfy { $0.isPreselected })
        // Codex 在运行：全部不能选。
        let running = scan(home, running: [DevTargetCatalog.codexBundleID])
        #expect(running.candidates.filter { $0.owner == .codex }.allSatisfy { $0.blockedBy == "com.openai.codex" && !$0.isPreselected })
        // 刚用过的（不满 1 小时）不算建议项。
        let fresh = try FakeHome(); defer { fresh.dir.cleanup() }
        try fresh.folder("\(base)/Default/Cache", daysAgo: 0.001)
        #expect(candidate(scan(fresh), "\(base)/Default/Cache")?.isPreselected == false)
    }

    @Test("Codex：符号链接的 Cache 和符号链接的 Default 都跳过")
    func codexSymlinksAreSkipped() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let outside = try home.folder("Elsewhere/precious", daysAgo: 30)
        let base = home.url.appendingPathComponent("Library/Caches/Codex", isDirectory: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Default"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("Default/Cache"), withDestinationURL: outside)
        try home.folder("Library/Caches/Codex/Default/Code Cache", daysAgo: 2)
        // codex-browser-app 整个是符号链接。
        try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("codex-browser-app"), withDestinationURL: outside)
        let paths = Set(scan(home).candidates.map(\.homeRelativePath))
        #expect(paths == ["Library/Caches/Codex/Default/Code Cache"])
    }

    @Test("Codex 缓存的目录表项：都由 Codex 的 bundle ID 守着，不在受保护项里")
    func codexCatalogEntries() throws {
        let entries = DevTargetCatalog.all.filter { $0.id.hasPrefix("codex.electronCache") }
        #expect(Set(entries.map(\.path)) == ["Caches/Codex/Default", "Caches/Codex/codex-browser-app"])
        for entry in entries {
            #expect(entry.layout == .electronCaches)
            #expect(entry.runningAppBundleIDs == ["com.openai.codex"])
            #expect(entry.handling == .cleanable(preselect: true, minimumAge: 3_600))
        }
        #expect(!DevTargetCatalog.all.contains { $0.id == "codex.browser" })
        #expect(!DevTargetCatalog.all.contains { $0.root == .library && $0.path.hasPrefix("Application Support/Codex") })
    }

    @Test("SwiftPM 缓存可清理")
    func swiftPMCleanable() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Caches/org.swift.swiftpm", daysAgo: 3)
        let report = scan(home)
        #expect(report.candidates.map(\.homeRelativePath) == ["Library/Caches/org.swift.swiftpm"])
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
        // 规则 10：那条命令腾不出整个文件夹的空间，所以模拟器设备不算大小；测试副本由「模拟器」页量，这里也不量。
        let devices = try #require(report.notices.first { $0.targetID == "simulator.devices" })
        #expect(devices.size == nil && !devices.measuresSize)
        let testDevices = try #require(report.notices.first { $0.targetID == "simulator.testDevices" })
        #expect(testDevices.size == nil && !testDevices.measuresSize)
        #expect(report.reclaimable.advisory
                == report.notices.filter(\.measuresSize).reduce(Int64(0)) { $0 + ($1.size ?? 0) })
        #expect(DevCacheScanner().measureNotices(report.notices, home: home.roots())[devices.id] == nil)
        #expect(commands["simulator.testDevices"] == "xcrun simctl --set testing delete all")
        #expect(commands["codex.sessions"] == .some(nil))
    }

    @Test("Codex 会话记录指向本 App 的「AI 会话」页，不再指给别的 App")
    @MainActor func codexSessionsRouteToAISessionsPage() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".codex/sessions/2026")
        let report = scan(home)
        let notice = try #require(report.notices.first { $0.targetID == "codex.sessions" })
        #expect(notice.command == nil && !notice.isProtected)
        #expect(DeveloperCleanupView.noticeRoute("codex.sessions") == .aiSessions)
        #expect(DeveloperCleanupView.noticeRoute("simulator.devices") == nil)
        #expect(DeveloperCleanupView.noticeRoute("xcode.archives") == nil)
        let text = DeveloperCleanupView.noticeExplanation("codex.sessions")
        #expect(!text.contains("Kanjo"))
        #expect(text.contains("AI 会话"))
        // 按钮名也不能提别的 App。
        #expect(!String(localized: "前往「AI 会话」").contains("Kanjo"))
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

    @Test("设备支持文件：最新的系统版本保留，认不出版本的也保留")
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

    @Test("设备支持文件（规则 9）：旧的都能选，但只有「这台设备型号已经有更新版本」的算建议项；不看修改时间")
    func deviceSupportSuggestsPerModel() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let base = "Library/Developer/Xcode/iOS DeviceSupport"
        // 2026-12 真实磁盘上的情形（修改时间都很新：那是复制符号的时间）。
        for name in ["iPad8,1 26.5.2 (23F80)", "iPhone11,2 18.7.7 (22H300)", "iPhone16,1 18.6.2 (22G100)",
                     "iPhone16,1 26.5.2 (23F80)", "iPhone18,2 26.4.1 (23E254)", "iPhone18,2 26.6 (23G80)",
                     "iPhone18,2 26.6.1 (23G93)"] {
            try home.folder("\(base)/\(name)", daysAgo: 1)
        }
        let report = scan(home)
        let listed = Set(report.candidates.map { ($0.homeRelativePath as NSString).lastPathComponent })
        #expect(!listed.contains("iPhone18,2 26.6.1 (23G93)"), "最新的系统版本永远不列")
        #expect(listed.count == 6)
        let suggested = Set(report.candidates.filter(\.isPreselected).map { ($0.homeRelativePath as NSString).lastPathComponent })
        #expect(suggested == ["iPhone16,1 18.6.2 (22G100)", "iPhone18,2 26.4.1 (23E254)", "iPhone18,2 26.6 (23G80)"])
        // 每台设备自己最新的（iPad8,1、iPhone11,2 的最后一个系统、iPhone16,1 26.5.2）能选，但不算建议项。
        #expect(candidate(report, "\(base)/iPad8,1 26.5.2 (23F80)")?.isPreselected == false)
        #expect(DevCacheScanner.deviceSupportModel("iPhone18,2 26.6 (23G80)") == "iPhone18,2")
        #expect(DevCacheScanner.deviceSupportModel("17.4 (21E213)") == "")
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

    @Test("Antigravity 各个目录下的 cache 保存了 CLI 状态，不再列入可清理项")
    func antigravityCaches() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".gemini/antigravity/cache", daysAgo: 3)
        try home.folder(".gemini/antigravity-cli/cache", daysAgo: 3)
        try home.folder(".gemini/other-tool/cache", daysAgo: 3)
        let paths = Set(scan(home).candidates.map(\.homeRelativePath))
        #expect(!paths.contains(".gemini/antigravity/cache"))
        #expect(!paths.contains(".gemini/antigravity-cli/cache"))
        #expect(!paths.contains(".gemini/other-tool/cache"))
        #expect(!DevTargetCatalog.all.contains { $0.id == "antigravity.cache" })
    }

    @Test("npx 和 uv 缓存：有进程参数路径指向里面时不能选并跳过清理；指向外面时不挡；读不到进程表时保守阻止")
    func npxAndUvProcessUsageGuard() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let npxInUse = try home.folder(".npm/_npx/aaaa1111", daysAgo: 30)
        let npxIdle = try home.folder(".npm/_npx/bbbb2222", daysAgo: 30)
        let uvCache = try home.folder(".cache/uv", daysAgo: 30)
        let other = try home.folder("elsewhere/tool", daysAgo: 30)

        let mcpPath = npxInUse.appendingPathComponent("node_modules/.bin/firebase").path
        let uvPath = uvCache.appendingPathComponent("archive-v0/env/bin/tool").path
        let outsidePath = other.appendingPathComponent("bin/server").path
        let mcpUsage = DevCacheScanner.ProcessUsage(executable: "/opt/homebrew/bin/node",
                                                    argumentPaths: [mcpPath], workingDirectory: nil)
        let uvUsage = DevCacheScanner.ProcessUsage(executable: "/opt/homebrew/bin/python3",
                                                   argumentPaths: [uvPath], workingDirectory: nil)
        let outsideUsage = DevCacheScanner.ProcessUsage(executable: "/opt/homebrew/bin/node",
                                                        argumentPaths: [outsidePath], workingDirectory: nil)

        // 扫描时只问一次 runningProcessUsage（懒读取、复用结果）。
        let countBox = UsageCallCounter()
        let roots = home.roots()
        let scanned = DevCacheScanner().scan(.init(
            roots: roots, runningBundleIDs: [], now: Date(),
            buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] },
            runningProcessUsage: { countBox.increment(); return [mcpUsage] }
        ))
        #expect(countBox.value == 1, "多个受守卫的项应共用一次进程读取")
        #expect(candidate(scanned, ".npm/_npx/aaaa1111")?.isProcessRunning == true)
        #expect(candidate(scanned, ".npm/_npx/aaaa1111")?.isPreselected == false)
        #expect(candidate(scanned, ".npm/_npx/bbbb2222")?.blockedBy == nil)
        #expect(candidate(scanned, ".cache/uv")?.blockedBy == nil)

        // uv 缓存被进程参数用到时同样阻止。
        let uvBlocked = scan(home, processUsages: [uvUsage])
        #expect(candidate(uvBlocked, ".cache/uv")?.isProcessRunning == true)
        #expect(candidate(uvBlocked, ".npm/_npx/aaaa1111")?.blockedBy == nil)

        // 参数路径在文件夹外面：不挡。
        let unblocked = scan(home, processUsages: [outsideUsage])
        #expect(candidate(unblocked, ".npm/_npx/aaaa1111")?.blockedBy == nil)
        #expect(candidate(unblocked, ".npm/_npx/bbbb2222")?.blockedBy == nil)
        #expect(candidate(unblocked, ".cache/uv")?.blockedBy == nil)

        // 进程表读不出来（nil）：保守地全部当作在用。
        let unknown = scan(home, processUsages: nil)
        #expect(candidate(unknown, ".npm/_npx/aaaa1111")?.isProcessRunning == true)
        #expect(candidate(unknown, ".npm/_npx/bbbb2222")?.isProcessRunning == true)
        #expect(candidate(unknown, ".cache/uv")?.isProcessRunning == true)

        // 清理前每项现查一次：在用或读不到时跳过（.processRunning），不在用时放行。
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let mutator = FakeTrashMutator(trash: trashDir.root)
        let npxCandidate = try #require(candidate(unblocked, ".npm/_npx/aaaa1111"))
        let uvCandidate = try #require(candidate(unblocked, ".cache/uv"))

        let trashCalls = UsageCallCounter()
        let skippedInUse = DevCleanupService.trash([npxCandidate, uvCandidate], roots: roots, runningBundleIDs: [],
                                                   mutator: mutator,
                                                   runningProcessUsage: {
                                                       trashCalls.increment()
                                                       return [mcpUsage, uvUsage]
                                                   })
        #expect(trashCalls.value == 2, "清理前每一项都要现查一次进程占用")
        #expect(skippedInUse.moved.isEmpty)
        #expect(skippedInUse.skipped.map(\.reason) == [.processRunning, .processRunning])
        #expect(home.dir.exists(".npm/_npx/aaaa1111") && home.dir.exists(".cache/uv"))

        let skippedNil = DevCleanupService.trash([npxCandidate], roots: roots, runningBundleIDs: [],
                                                 mutator: mutator, runningProcessUsage: { nil })
        #expect(skippedNil.moved.isEmpty && skippedNil.skipped.map(\.reason) == [.processRunning])
        #expect(home.dir.exists(".npm/_npx/aaaa1111"))

        let moved = DevCleanupService.trash([npxCandidate], roots: roots, runningBundleIDs: [],
                                            mutator: mutator, runningProcessUsage: { [outsideUsage] })
        #expect(moved.moved.count == 1)
        #expect(!home.dir.exists(".npm/_npx/aaaa1111"))
        #expect(home.dir.exists(".npm/_npx/bbbb2222"))
        #expect(npxIdle.lastPathComponent == "bbbb2222")
    }

    private final class UsageCallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @Test("Codex 日志改看 ~/Library/Logs/com.openai.codex：不自动建议、往深处检查近期写入、不碰 ~/.codex/logs 和 sqlite")
    @MainActor
    func codexLogsUsesLibraryPathAndDeepActivity() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let logBase = home.url.appendingPathComponent("Library/Logs/com.openai.codex", isDirectory: true)
        let oldLogDir = logBase.appendingPathComponent("2026/12/01", isDirectory: true)
        try FileManager.default.createDirectory(at: oldLogDir, withIntermediateDirectories: true)
        let oldLogFile = oldLogDir.appendingPathComponent("codex.log")
        try Data(repeating: 1, count: 64).write(to: oldLogFile)
        let oldDate = Date().addingTimeInterval(-10 * 86_400)
        for path in [oldLogFile.path, oldLogDir.path,
                     oldLogDir.deletingLastPathComponent().path,
                     logBase.appendingPathComponent("2026").path,
                     logBase.path] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: path)
        }
        // 旧路径与 sqlite 不应被列出。
        try home.folder(".codex/logs", daysAgo: 10)
        try home.marker(".codex/logs_2.sqlite", daysAgo: 10)

        let oldReport = scan(home)
        let item = try #require(candidate(oldReport, "Library/Logs/com.openai.codex"))
        #expect(item.targetID == "codex.logs")
        #expect(!item.isPreselected, "日志删掉不会重建，不自动建议")
        #expect(item.blockedBy == nil)
        #expect(candidate(oldReport, ".codex/logs") == nil)
        #expect(candidate(oldReport, ".codex/logs_2.sqlite") == nil)
        #expect(DeveloperCleanupView.notRebuiltTargetIDs.contains("codex.logs"))

        // Codex 正在运行时不能选。
        let running = scan(home, running: [DevTargetCatalog.codexBundleID])
        #expect(candidate(running, "Library/Logs/com.openai.codex")?.blockedBy == DevTargetCatalog.codexBundleID)

        // 深层 YYYY/MM/DD 下有今天刚写的日志，而顶层目录时间戳仍是旧的：必须识别为近期活跃并阻止。
        let freshLogDir = logBase.appendingPathComponent("2026/12/23", isDirectory: true)
        try FileManager.default.createDirectory(at: freshLogDir, withIntermediateDirectories: true)
        let freshLogFile = freshLogDir.appendingPathComponent("codex.log")
        try Data(repeating: 2, count: 64).write(to: freshLogFile)
        for path in [freshLogDir.deletingLastPathComponent().path,
                     logBase.appendingPathComponent("2026").path,
                     logBase.path] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: path)
        }
        let activeReport = scan(home)
        let activeItem = try #require(candidate(activeReport, "Library/Logs/com.openai.codex"))
        #expect(activeItem.isRecentlyActive, "深层 YYYY/MM/DD 里的近期写入应算作还在使用")
        #expect(!activeItem.isPreselected)
    }

    // MARK: 包管理器与工具链

    @Test("npx：每个包一项、显示包名；从不算建议项（MCP 服务器从这里运行时不改动文件，看不出在不在用）；_npx 外的不碰")
    func npxPackages() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let old = try home.folder(".npm/_npx/aaaa1111", daysAgo: 30)
        try #"{"dependencies":{"@playwright/mcp":"^1"}}"#.write(to: old.appendingPathComponent("package.json"),
                                                               atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30 * 86_400)],
                                              ofItemAtPath: old.appendingPathComponent("package.json").path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30 * 86_400)], ofItemAtPath: old.path)
        try home.folder(".npm/_npx/bbbb2222", daysAgo: 2)
        try home.folder(".npm/_logs", daysAgo: 30)
        let report = scan(home)
        let first = try #require(candidate(report, ".npm/_npx/aaaa1111"))
        #expect(!first.isPreselected, "一个月没改过也可能正被 MCP 服务器运行")
        #expect(first.label == "@playwright/mcp")
        #expect(candidate(report, ".npm/_npx/bbbb2222")?.isPreselected == false, "最近用过：可能有 MCP 服务器正在从这里运行")
        #expect(candidate(report, ".npm/_npx") == nil)
        #expect(candidate(report, ".npm/_logs") == nil)
    }

    @Test("Cargo：registry/src 算建议项，registry/cache 只列出，git/checkouts 能清理；registry/index 和 git/db 不碰")
    func cargoCaches() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        // 文件夹本身的修改时间也要是几天前：最后一层直接建成目标位置。
        try home.folder(".cargo/registry/src", daysAgo: 5)
        try home.folder(".cargo/registry/cache", daysAgo: 5)
        try home.folder(".cargo/registry/index", daysAgo: 5)
        try home.folder(".cargo/git/checkouts", daysAgo: 5)
        try home.folder(".cargo/git/db", daysAgo: 5)
        try home.folder(".cargo/bin", daysAgo: 5)
        try home.marker(".cargo/.global-cache", daysAgo: 5)
        let report = scan(home)
        #expect(Set(report.candidates.map(\.homeRelativePath))
                == [".cargo/registry/src", ".cargo/registry/cache", ".cargo/git/checkouts"])
        #expect(candidate(report, ".cargo/registry/src")?.isPreselected == true)
        #expect(candidate(report, ".cargo/registry/cache")?.isPreselected == false, "删了要重新下载")
        #expect(candidate(report, ".cargo/git/checkouts")?.isPreselected == true)
        // 刚构建过（一天内）：可能正在用，不算建议项。
        try home.folder(".cargo/registry/src/index.crates.io-1949cf8c6b5b557f", daysAgo: 0)
        #expect(candidate(scan(home), ".cargo/registry/src")?.isPreselected == false)
    }

    // MARK: 规则 12：只读不写的缓存看工具自己的使用记录

    @Test("Cargo 今天用过（.global-cache 刚改过）：registry/src 和 git/checkouts 哪怕好几天没改也不算建议项，但照样能选")
    func cargoRecentUseBlocksSuggestion() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        // 真实磁盘上的样子：构建只读已解压的包，文件夹几天没改，使用记录今天刚写过。
        try home.folder(".cargo/registry/src/index.crates.io-1949cf8c6b5b557f", daysAgo: 5)
        try home.folder(".cargo/registry/src", daysAgo: 5)
        try home.folder(".cargo/git/checkouts", daysAgo: 5)
        try home.marker(".cargo/.global-cache", daysAgo: 0.05)
        let report = scan(home)
        let src = try #require(candidate(report, ".cargo/registry/src"))
        let checkouts = try #require(candidate(report, ".cargo/git/checkouts"))
        #expect(src.isPreselected == false, "构建可能正在读这些源码")
        #expect(checkouts.isPreselected == false)
        #expect(src.blockedBy == nil, "只是不算建议项，你仍然可以手动选")
        // 使用记录也旧了：才算建议项。
        try home.marker(".cargo/.global-cache", daysAgo: 3)
        #expect(candidate(scan(home), ".cargo/registry/src")?.isPreselected == true)
        #expect(candidate(scan(home), ".cargo/git/checkouts")?.isPreselected == true)
    }

    @Test("没有 Cargo 的使用记录（老版本 Cargo）：看不出最近有没有在用，不算建议项")
    func cargoWithoutActivityRecordIsNotSuggested() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".cargo/registry/src", daysAgo: 30)
        try home.folder(".cargo/git/checkouts", daysAgo: 30)
        let report = scan(home)
        #expect(candidate(report, ".cargo/registry/src")?.isPreselected == false)
        #expect(candidate(report, ".cargo/git/checkouts")?.isPreselected == false)
        #expect(report.candidates.count == 2, "照样列出，能手动选")
    }

    @Test("使用记录是符号链接时不算数（规则 5），一样不算建议项")
    func cargoActivityMarkerSymlinkIgnored() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".cargo/registry/src", daysAgo: 30)
        let real = try home.marker("elsewhere/global-cache", daysAgo: 30)
        _ = home.roots()
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent(".cargo/.global-cache"), withDestinationURL: real)
        #expect(candidate(scan(home), ".cargo/registry/src")?.isPreselected == false)
    }

    @Test("Gradle：按版本的缓存和 modules-2 只列出，守护进程日志算建议项；别的缓存、wrapper、jars 不碰")
    func gradleCaches() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".gradle/caches/8.9", daysAgo: 30)
        try home.folder(".gradle/caches/8.14.3", daysAgo: 30)
        try home.folder(".gradle/caches/modules-2", daysAgo: 30)
        try home.folder(".gradle/caches/jars-9", daysAgo: 30)
        try home.folder(".gradle/caches/journal-1", daysAgo: 30)
        try home.folder(".gradle/daemon/8.9", daysAgo: 30)
        try home.folder(".gradle/wrapper/dists/gradle-8.9-bin", daysAgo: 30)
        let report = scan(home)
        #expect(Set(report.candidates.map(\.homeRelativePath)) == [
            ".gradle/caches/8.9", ".gradle/caches/8.14.3", ".gradle/caches/modules-2", ".gradle/daemon/8.9",
        ])
        #expect(Set(report.candidates.filter(\.isPreselected).map(\.homeRelativePath)) == [".gradle/daemon/8.9"])
    }

    @Test("Android 模拟器：每台只给建议、显示大小和它自己的删除命令；不能选；终端不替你运行")
    func androidVirtualDevices() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".android/avd/Medium_Phone.avd", bytes: 4_096)
        try home.folder(".android/avd/Bad Name.avd")
        try home.folder(".android/cache", daysAgo: 30)
        let report = scan(home)
        #expect(report.candidates.isEmpty)
        let avds = report.notices.filter { $0.targetID == "android.avd" }
        #expect(avds.count == 2)
        let phone = try #require(avds.first { $0.name == "Medium_Phone.avd" })
        #expect(phone.command == "avdmanager delete avd -n Medium_Phone")
        #expect((phone.size ?? 0) > 0)
        #expect(!phone.isProtected)
        #expect(avds.first { $0.name == "Bad Name.avd" }?.command == nil, "名字不安全就不生成命令")
        #expect(!TerminalLauncher.isAllowed("avdmanager delete avd -n Medium_Phone"))
    }

    @Test("后来加的位置（.cargo、.gradle、.android）只通过整个个人文件夹访问：不多出授权按钮，没授权就不看")
    func newRootsNeedHomeAccess() throws {
        #expect(DevRoot.individuallyGrantable == [.library, .npm, .dotCache, .codex, .gemini])
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".cargo/registry/src/x", daysAgo: 5)
        try home.folder(".npm/_cacache", daysAgo: 5)
        let report = scan(home, roots: DevRoot.individuallyGrantable)
        #expect(report.candidates.map(\.homeRelativePath) == [".npm/_cacache"])
    }

    // MARK: Electron／Chromium App（规则 7）

    @Test("Electron App：只列根目录和 Partitions 下的磁盘缓存；Local Storage、IndexedDB、Cookies、Session Storage 永远不列")
    func electronCaches() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let app = "Library/Application Support/Antigravity"
        for sub in ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "Service Worker/CacheStorage",
                    "Service Worker/Database", "Local Storage", "IndexedDB", "Session Storage", "Cookies", "User"] {
            try home.folder("\(app)/\(sub)", daysAgo: 2)
        }
        for sub in ["Cache", "Code Cache", "Local Storage", "IndexedDB", "Session Storage", "WebStorage"] {
            try home.folder("\(app)/Partitions/hub-browser-55d7c036/\(sub)", daysAgo: 2)
        }
        let report = scan(home)
        #expect(Set(report.candidates.map(\.homeRelativePath)) == Set([
            "Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "Service Worker/CacheStorage",
            "Partitions/hub-browser-55d7c036/Cache", "Partitions/hub-browser-55d7c036/Code Cache",
        ].map { "\(app)/\($0)" }))
        #expect(report.candidates.allSatisfy { $0.isPreselected && $0.owner == .antigravity })
        // App 在运行：全部不能选，汇总成一条「退出后重新检查」。
        let running = scan(home, running: [DevTargetCatalog.antigravityBundleID])
        #expect(running.candidates.allSatisfy { $0.blockedBy == DevTargetCatalog.antigravityBundleID && !$0.isPreselected })
        #expect(running.blockedApps.map(\.bundleID) == [DevTargetCatalog.antigravityBundleID])
        #expect(running.blockedApps.first?.count == 8)
    }

    @Test("Electron App 的守卫用各自真正的 bundle ID（从 Info.plist 核对过），一个 App 运行不挡别的 App")
    func electronAppsAreGuardedByTheirOwnBundleIDs() throws {
        let expected: [String: (folder: String, bundleID: String)] = [
            "claude.electronCache": ("Claude", "com.anthropic.claudefordesktop"),
            "antigravity.electronCache": ("Antigravity", "com.google.antigravity"),
            "cursor.electronCache": ("Cursor", "com.todesktop.230313mzl4w4u92"),
            "manus.electronCache": ("Manus", "im.manus.desktop"),
            "grok.electronCache": ("Grok Bot", "com.anysphere.sand"),
        ]
        for (id, entry) in expected {
            let target = try #require(DevTargetCatalog.all.first { $0.id == id })
            #expect(target.layout == .electronCaches)
            #expect(target.path == "Application Support/" + entry.folder)
            #expect(target.runningAppBundleIDs == [entry.bundleID])
        }
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Application Support/Cursor/Cache", daysAgo: 2)
        try home.folder("Library/Application Support/Manus/Code Cache", daysAgo: 2)
        let report = scan(home, running: ["com.todesktop.230313mzl4w4u92"])
        #expect(candidate(report, "Library/Application Support/Cursor/Cache")?.blockedBy == "com.todesktop.230313mzl4w4u92")
        #expect(candidate(report, "Library/Application Support/Manus/Code Cache")?.blockedBy == nil)
    }

    @Test("Cursor CachedData：每个版本一项，最新的那个永远不列；旧的算建议项")
    func cursorCachedDataKeepsNewest() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let base = "Library/Application Support/Cursor/CachedData"
        try home.folder("\(base)/0c32194e", daysAgo: 90)
        try home.folder("\(base)/25b52e7d", daysAgo: 30)
        try home.folder("\(base)/f0df777c", daysAgo: 0.1)
        let report = scan(home, running: [DevTargetCatalog.cursorBundleID])
        let listed = report.candidates.filter { $0.targetID == "cursor.cachedData" }
        #expect(Set(listed.map(\.homeRelativePath)) == ["\(base)/0c32194e", "\(base)/25b52e7d"])
        #expect(candidate(report, "\(base)/f0df777c") == nil, "最新的正在用")
        #expect(listed.allSatisfy { $0.isPreselected && $0.blockedBy == nil }, "旧版本的缓存跟 Cursor 运行与否无关")
        // 只剩一个版本：什么都不列。
        let single = try FakeHome(); defer { single.dir.cleanup() }
        try single.folder("\(base)/only", daysAgo: 90)
        #expect(scan(single).candidates.isEmpty)
    }

    @Test("Lark 下载好的更新：整个 update 文件夹算一项（安装任务和包一起走），只列出不建议；Lark 运行时不能选；Lark 别的数据不碰")
    func larkPendingUpdate() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let base = "Library/Application Support/LarkShell"
        try home.folder("\(base)/update/update.noindex", daysAgo: 140)
        try home.folder("\(base)/update/update_downloading", daysAgo: 3)
        try Data([1]).write(to: home.url.appendingPathComponent("\(base)/update/darwin-updater"))
        try home.folder("\(base)/sdk_storage", daysAgo: 140)
        let report = scan(home)
        #expect(report.candidates.map(\.homeRelativePath) == ["\(base)/update"])
        #expect(candidate(report, "\(base)/update")?.isPreselected == false)
        let running = scan(home, running: [DevTargetCatalog.larkBundleID])
        #expect(running.candidates.allSatisfy { $0.blockedBy == "com.electron.lark" })
    }

    @Test("Antigravity 的 Caches 文件夹（运行时不能选）、Python 字节码缓存（建议项）")
    func antigravityAppCacheAndPython() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Caches/com.google.antigravity", daysAgo: 3)
        try home.folder("Library/Caches/com.apple.python", daysAgo: 3)
        try home.folder("Library/Caches/com.apple.Safari", daysAgo: 3)
        let report = scan(home, running: ["com.google.antigravity"])
        #expect(candidate(report, "Library/Caches/com.google.antigravity")?.blockedBy == "com.google.antigravity")
        #expect(candidate(report, "Library/Caches/com.apple.python")?.isPreselected == true)
        #expect(candidate(report, "Library/Caches/com.apple.Safari") == nil)
    }

    // MARK: 补充规则：Claude Cache.noindex、NuGet/Dart/pnpm store、e5rt、更新残留、Trae CN、Android Studio

    @Test("Claude：Cache 指向 Cache.noindex 符号链接时只列 Cache.noindex 一次，支持 GraphiteDawnCache，且受运行状态守卫")
    func claudeCacheNoindexAndGraphiteDawnCache() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let app = "Library/Application Support/Claude"
        let noindex = try home.folder("\(app)/Cache.noindex", daysAgo: 2, bytes: 4_096)
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent("\(app)/Cache"),
            withDestinationURL: noindex
        )
        try home.folder("\(app)/GraphiteDawnCache", daysAgo: 2, bytes: 4_096)
        for forbidden in ["Local Storage", "IndexedDB", "Cookies"] {
            try home.folder("\(app)/\(forbidden)", daysAgo: 2)
        }
        let report = scan(home)
        #expect(Set(report.candidates.map(\.homeRelativePath)) == [
            "\(app)/Cache.noindex",
            "\(app)/GraphiteDawnCache",
        ])
        #expect(report.candidates.count == 2)
        #expect(report.candidates.allSatisfy { $0.isPreselected && $0.owner == .claude })

        let running = scan(home, running: [DevTargetCatalog.claudeBundleID])
        #expect(running.candidates.allSatisfy { $0.blockedBy == DevTargetCatalog.claudeBundleID && !$0.isPreselected })

        // 普通的真实 Cache 目录仍然照常列出。
        let plain = try FakeHome(); defer { plain.dir.cleanup() }
        try plain.folder("\(app)/Cache", daysAgo: 2)
        #expect(scan(plain).candidates.map(\.homeRelativePath) == ["\(app)/Cache"])
    }

    @Test("pnpm 缓存：列 v<数字> 和旧版 metadata-*-v* 目录，dlx 下载的安装和 lockfile 记录不碰")
    func pnpmCacheOnlyVersionFolders() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder("Library/Caches/pnpm/v11", daysAgo: 2, bytes: 4_096)
        try home.folder("Library/Caches/pnpm/v12", daysAgo: 2, bytes: 2_048)
        // pnpm 10 及更早版本的元数据缓存目录。
        try home.folder("Library/Caches/pnpm/metadata-v1.3", daysAgo: 2, bytes: 1_024)
        try home.folder("Library/Caches/pnpm/metadata-full-v1.3", daysAgo: 2, bytes: 1_024)
        try home.folder("Library/Caches/pnpm/metadata-ff-v1.3", daysAgo: 2, bytes: 1_024)
        // `pnpm dlx` 下载的安装：MCP 服务器可能正从里面运行，复用时不改动文件，看不出在用。
        try home.folder("Library/Caches/pnpm/dlx/1bfa21f3edfd75976880f3f3c789eadb", daysAgo: 2, bytes: 1_024)
        try home.marker("Library/Caches/pnpm/lockfile-verified.jsonl", daysAgo: 2)
        let expected = [
            "Library/Caches/pnpm/metadata-ff-v1.3",
            "Library/Caches/pnpm/metadata-full-v1.3",
            "Library/Caches/pnpm/metadata-v1.3",
            "Library/Caches/pnpm/v11",
            "Library/Caches/pnpm/v12",
        ]
        let report = scan(home)
        let pnpm = report.candidates.filter { $0.targetID == "pnpm.cache" }.map(\.homeRelativePath).sorted()
        #expect(pnpm == expected, "\(pnpm)")
        #expect(report.candidates.filter { $0.targetID == "pnpm.cache" }.allSatisfy { $0.isPreselected })
        #expect(!report.candidates.contains { $0.homeRelativePath.contains("dlx") })
        #expect(!report.candidates.contains { $0.homeRelativePath.hasSuffix("lockfile-verified.jsonl") })

        // 清理前核对也只认版本和元数据缓存目录：dlx 里的东西再旧也不会被这一项带走。
        let target = try #require(DevTargetCatalog.all.first { $0.id == "pnpm.cache" })
        let root = try #require(home.roots()[.library])
        let locations = Set(DevCacheScanner().locations(of: target, root: root).map { $0.standardizedFileURL.path })
        #expect(locations == Set(expected.map { home.url.appendingPathComponent($0).standardizedFileURL.path }))
        #expect(FileManager.default.fileExists(atPath: home.url.appendingPathComponent("Library/Caches/pnpm/dlx").path))
    }

    @Test("NuGet、Dart pub 只列出不建议且需整目录授权；pnpm store 只给建议与官方命令")
    func nugetDartAndPnpmStore() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        try home.folder(".nuget/packages/pkg-a", daysAgo: 30, bytes: 4_096)
        try home.folder(".nuget/other", daysAgo: 30)
        try home.folder(".local/share/NuGet/http-cache/v3", daysAgo: 30, bytes: 4_096)
        try home.folder(".local/share/other", daysAgo: 30)
        try home.folder(".pub-cache/hosted/pub.dev", daysAgo: 30, bytes: 4_096)
        try home.folder(".pub-cache/active_roots", daysAgo: 30)
        try home.folder("Library/pnpm/store/v11/files", daysAgo: 30, bytes: 4_096)
        try home.folder("Library/pnpm/store/not-a-version", daysAgo: 30)

        // 只授权单个目录时看不到 .nuget、.local、.pub-cache，只能看到 Library 下的 pnpm store。
        let partial = scan(home, roots: DevRoot.individuallyGrantable)
        #expect(partial.candidates.isEmpty)
        #expect(partial.notices.map(\.targetID) == ["pnpm.store"])

        // 授权整个个人文件夹后全部可见。
        let report = scan(home)
        #expect(Set(report.candidates.map(\.homeRelativePath)) == [
            ".nuget/packages",
            ".local/share/NuGet/http-cache",
            ".pub-cache/hosted",
        ])
        #expect(report.candidates.allSatisfy { !$0.isPreselected && $0.size > 0 })
        #expect(candidate(report, ".nuget/packages")?.owner == .nuget)
        #expect(candidate(report, ".local/share/NuGet/http-cache")?.owner == .nuget)
        #expect(candidate(report, ".pub-cache/hosted")?.owner == .dart)

        // pnpm store 只给建议、不直接清理、计算大小、并给出官方命令。
        let store = try #require(report.notices.first { $0.targetID == "pnpm.store" })
        #expect(store.homeRelativePath == "Library/pnpm/store/v11")
        #expect(store.command == "pnpm store prune")
        #expect((store.size ?? 0) > 0 && !store.isProtected && store.measuresSize)
        #expect(report.notices.filter { $0.targetID == "pnpm.store" }.count == 1)

        // 符号链接的根目录/目标一律跳过。
        let linked = try FakeHome(); defer { linked.dir.cleanup() }
        let outside = try linked.folder("elsewhere/real-pkgs", daysAgo: 30, bytes: 4_096)
        let nugetDir = linked.url.appendingPathComponent(".nuget", isDirectory: true)
        try FileManager.default.createDirectory(at: nugetDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: nugetDir.appendingPathComponent("packages"), withDestinationURL: outside)
        #expect(scan(linked).candidates.isEmpty)
    }

    @Test("e5rt 编译模型缓存：忽略 com.apple.*、符号链接和空目录；不预勾；对应进程运行或无法读取时阻止")
    func e5rtBundleCache() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let probePath = "Library/Caches/probe/com.apple.e5rt.e5bundlecache"
        try home.folder("\(probePath)/26A428/hash-1", daysAgo: 5, bytes: 4_096)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-5 * 86_400)],
            ofItemAtPath: home.url.appendingPathComponent(probePath).path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-5 * 86_400)],
            ofItemAtPath: home.url.appendingPathComponent("\(probePath)/26A428").path
        )
        // 系统进程忽略。
        try home.folder("Library/Caches/com.apple.intelligenceflow.intelligenceflowd/com.apple.e5rt.e5bundlecache/26A428/h",
                        daysAgo: 5, bytes: 4_096)
        // 空目录不列。
        let empty = home.url.appendingPathComponent("Library/Caches/emptytool/com.apple.e5rt.e5bundlecache", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        // 符号链接的缓存目录跳过。
        let outside = try home.folder("elsewhere/e5", daysAgo: 5, bytes: 4_096)
        let linkedParent = home.url.appendingPathComponent("Library/Caches/linkedtool", isDirectory: true)
        try FileManager.default.createDirectory(at: linkedParent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: linkedParent.appendingPathComponent("com.apple.e5rt.e5bundlecache"),
            withDestinationURL: outside
        )

        let report = scan(home, processes: ["other"])
        #expect(report.candidates.map(\.homeRelativePath) == [probePath])
        let item = try #require(candidate(report, probePath))
        #expect(!item.isPreselected && item.blockedBy == nil && item.owner == .appleML)

        // 对应进程正在运行 -> 不能选。
        let active = scan(home, processes: ["probe"])
        let blocked = try #require(candidate(active, probePath))
        #expect(blocked.blockedBy == DevTarget.processRunningBlock && blocked.isProcessRunning && blocked.isInUseBlock)

        // 进程表读不出（nil）-> 保守地当作正在运行。
        let unknown = scan(home, processes: nil)
        #expect(candidate(unknown, probePath)?.blockedBy == DevTarget.processRunningBlock)

        // 清理前再核对一次：扫描后进程启动了也要跳过。
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let mutator = FakeTrashMutator(trash: trashDir.root)
        let result = DevCleanupService.trash(
            [item],
            roots: home.roots(),
            runningBundleIDs: [],
            mutator: mutator,
            buildRunning: { false },
            runningProcesses: { ["probe"] }
        )
        #expect(result.moved.isEmpty)
        #expect(result.skipped.map(\.reason) == [.processRunning])
    }

    @Test("应用更新残留：BundleMigration 仅顶层匹配、不预勾且守卫运行中 App；GoogleUpdater crx_cache 一小时内活跃时跳过")
    func updaterLeftoversBundleMigrationAndGoogleUpdater() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let wb = "Library/Caches/com.workbuddy.workbuddy-ai.BundleMigration"
        try home.folder(wb, daysAgo: 10, bytes: 4_096)
        // 嵌套的 .BundleMigration 不能匹配。
        try home.folder("Library/Caches/Nested/foo.BundleMigration", daysAgo: 10, bytes: 4_096)
        // 符号链接跳过。
        let outside = try home.folder("elsewhere/real.BundleMigration", daysAgo: 10, bytes: 4_096)
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent("Library/Caches/com.example.linked.BundleMigration"),
            withDestinationURL: outside
        )
        // GoogleUpdater crx_cache 及其同级文件。
        let crx = "Library/Application Support/Google/GoogleUpdater/crx_cache"
        try home.folder(crx, daysAgo: 2, bytes: 4_096)
        try home.folder("Library/Application Support/Google/GoogleUpdater/160.0.8193.0", daysAgo: 20, bytes: 4_096)
        try home.marker("Library/Application Support/Google/GoogleUpdater/updater.log", daysAgo: 0.01)

        let report = scan(home)
        #expect(Set(report.candidates.map(\.homeRelativePath)) == [wb, crx])
        #expect(candidate(report, wb)?.isPreselected == false)
        #expect(candidate(report, crx)?.isPreselected == false)

        // WorkBuddy 运行时阻止清理 BundleMigration。
        let running = scan(home, running: ["com.workbuddy.workbuddy-ai"])
        #expect(candidate(running, wb)?.blockedBy == "com.workbuddy.workbuddy-ai")

        // crx_cache 一小时内有改动 -> 直接跳过不列出；清理前再查也跳过。
        let fresh = try FakeHome(); defer { fresh.dir.cleanup() }
        try fresh.folder(crx, daysAgo: 0.01, bytes: 4_096)
        #expect(scan(fresh).candidates.isEmpty)
        let staleCandidate = try #require(candidate(report, crx))
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let mutator = FakeTrashMutator(trash: trashDir.root)
        let activeResult = DevCleanupService.trash(
            [staleCandidate],
            roots: fresh.roots(),
            runningBundleIDs: [],
            mutator: mutator,
            buildRunning: { false },
            runningProcesses: { [] }
        )
        #expect(activeResult.moved.isEmpty)
        #expect(activeResult.skipped.map(\.reason) == [.recentlyUsed])
    }

    @Test("Trae CN 更新缓存：够旧时默认建议；刚改动时不建议；运行时阻止；符号链接跳过")
    func traeCNUpdaterCache() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let path = "Library/Caches/Trae CN"
        try home.folder("\(path)/pending", daysAgo: 3, bytes: 4_096)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3 * 86_400)],
            ofItemAtPath: home.url.appendingPathComponent(path).path
        )
        try home.folder("Library/Caches/OtherApp", daysAgo: 10, bytes: 4_096)

        let report = scan(home)
        #expect(report.candidates.map(\.homeRelativePath) == [path])
        #expect(candidate(report, path)?.isPreselected == true)
        #expect(scan(home, running: [DevTargetCatalog.traeCNBundleID]).candidates.first?.blockedBy == DevTargetCatalog.traeCNBundleID)

        // 刚下载不到一天：不算建议项。
        let fresh = try FakeHome(); defer { fresh.dir.cleanup() }
        try fresh.folder(path, daysAgo: 0.2, bytes: 4_096)
        #expect(candidate(scan(fresh), path)?.isPreselected == false)

        // 符号链接跳过。
        let linked = try FakeHome(); defer { linked.dir.cleanup() }
        let outside = try linked.folder("elsewhere/trae", daysAgo: 3, bytes: 4_096)
        let caches = linked.url.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: caches.appendingPathComponent("Trae CN"), withDestinationURL: outside)
        #expect(scan(linked).candidates.isEmpty)
    }

    @Test("Android Studio：只匹配 index，绝不列 caches、LocalHistory、plugins、gmaven.index 或 Chrome；运行时阻止")
    func androidStudioIdeCaches() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let base = "Library/Caches/Google/AndroidStudio2026.1.2"
        try home.folder("\(base)/index", daysAgo: 3, bytes: 4_096)
        try home.folder("\(base)/caches", daysAgo: 3, bytes: 4_096)
        try home.folder("\(base)/LocalHistory", daysAgo: 3, bytes: 4_096)
        try home.folder("\(base)/plugins", daysAgo: 3, bytes: 4_096)
        try home.folder("\(base)/gmaven.index", daysAgo: 3, bytes: 4_096)
        // Chrome 的同名子目录不能被 Android Studio 规则误匹配。
        try home.folder("Library/Caches/Google/Chrome/index", daysAgo: 3, bytes: 4_096)
        try home.folder("Library/Caches/Google/Chrome/caches", daysAgo: 3, bytes: 4_096)
        // 符号链接的 AndroidStudio 目录跳过。
        let outside = try home.folder("elsewhere/as/index", daysAgo: 3, bytes: 4_096)
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent("Library/Caches/Google/AndroidStudioLinked"),
            withDestinationURL: outside.deletingLastPathComponent()
        )

        let report = scan(home)
        #expect(report.candidates.map(\.homeRelativePath) == ["\(base)/index"])
        #expect(!report.candidates.contains { $0.homeRelativePath.hasSuffix("/caches") || $0.homeRelativePath.hasSuffix("/LocalHistory") })
        #expect(!report.notices.contains { $0.homeRelativePath.hasSuffix("/caches") || $0.homeRelativePath.hasSuffix("/LocalHistory") })
        #expect(report.candidates.allSatisfy { $0.isPreselected && $0.owner == .androidStudio })

        let running = scan(home, running: [DevTargetCatalog.androidStudioBundleID])
        #expect(running.candidates.allSatisfy { $0.blockedBy == DevTargetCatalog.androidStudioBundleID && !$0.isPreselected })
    }

    @Test("Go 构建缓存：无 fuzz 或空 fuzz 目录可清理；含非空 fuzz、符号链接、普通文件或不可读时改为只给建议，清理前也会再核对")
    @MainActor func goBuildCacheFuzzCorpusProtection() throws {
        let goPath = "Library/Caches/go-build"
        let fm = FileManager.default

        // 没有 fuzz 目录：照常建议清理。
        let cleanHome = try FakeHome(); defer { cleanHome.dir.cleanup() }
        try cleanHome.folder("\(goPath)/aa", daysAgo: 3, bytes: 4_096)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 86_400)],
                             ofItemAtPath: cleanHome.url.appendingPathComponent(goPath).path)
        let cleanReport = scan(cleanHome)
        let cleanCandidate = try #require(candidate(cleanReport, goPath))
        #expect(cleanCandidate.isPreselected && cleanCandidate.owner == .go)
        #expect(cleanReport.notices.filter { $0.targetID == "go.buildCache" }.isEmpty)

        // 空的真实 fuzz 目录：不挡清理。
        let emptyFuzzHome = try FakeHome(); defer { emptyFuzzHome.dir.cleanup() }
        try emptyFuzzHome.folder("\(goPath)/aa", daysAgo: 3, bytes: 4_096)
        let emptyFuzz = emptyFuzzHome.url.appendingPathComponent("\(goPath)/fuzz", isDirectory: true)
        try fm.createDirectory(at: emptyFuzz, withIntermediateDirectories: true)
        // 把新建的空 fuzz 目录和上层 go-build 的修改时间都调回 3 天前，避免触发「一小时内用过不预选」。
        let threeDaysAgo = Date().addingTimeInterval(-3 * 86_400)
        try fm.setAttributes([.modificationDate: threeDaysAgo], ofItemAtPath: emptyFuzz.path)
        try fm.setAttributes([.modificationDate: threeDaysAgo],
                             ofItemAtPath: emptyFuzzHome.url.appendingPathComponent(goPath).path)
        let emptyReport = scan(emptyFuzzHome)
        #expect(candidate(emptyReport, goPath)?.isPreselected == true)
        #expect(emptyReport.notices.filter { $0.targetID == "go.buildCache" }.isEmpty)

        // 非空真实 fuzz 目录：不列为可清理，改为只给建议并附 go clean -cache。
        let fuzzHome = try FakeHome(); defer { fuzzHome.dir.cleanup() }
        try fuzzHome.folder("\(goPath)/aa", daysAgo: 3, bytes: 4_096)
        try fuzzHome.folder("\(goPath)/fuzz/example.com/FuzzParse", daysAgo: 3, bytes: 256)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 86_400)],
                             ofItemAtPath: fuzzHome.url.appendingPathComponent(goPath).path)
        let fuzzReport = scan(fuzzHome)
        #expect(fuzzReport.candidates.isEmpty)
        let fuzzNotice = try #require(fuzzReport.notices.first { $0.targetID == "go.buildCache" })
        #expect(fuzzNotice.homeRelativePath == goPath)
        #expect(!fuzzNotice.isProtected)
        #expect(fuzzNotice.command == "go clean -cache")
        #expect(fuzzNotice.owner == .go)
        #expect((fuzzNotice.size ?? 0) > 0)
        #expect(fuzzNotice.measuresSize)
        #expect(DeveloperCleanupView.noticeTitle(fuzzNotice) == "Go 构建缓存（可能含 fuzz 语料）")
        #expect(DeveloperCleanupView.noticeExplanation("go.buildCache").contains("go clean -cache"))

        // fuzz 是符号链接：保守改为只给建议，不列为可清理。
        let linkHome = try FakeHome(); defer { linkHome.dir.cleanup() }
        try linkHome.folder("\(goPath)/aa", daysAgo: 3, bytes: 4_096)
        let elsewhere = try linkHome.folder("elsewhere/fuzz-corpus", daysAgo: 3, bytes: 256)
        try fm.createSymbolicLink(at: linkHome.url.appendingPathComponent("\(goPath)/fuzz"), withDestinationURL: elsewhere)
        let linkReport = scan(linkHome)
        #expect(linkReport.candidates.isEmpty)
        #expect(linkReport.notices.first { $0.targetID == "go.buildCache" }?.command == "go clean -cache")

        // fuzz 是普通文件：保守改为只给建议，不列为可清理。
        let fileHome = try FakeHome(); defer { fileHome.dir.cleanup() }
        try fileHome.folder("\(goPath)/aa", daysAgo: 3, bytes: 4_096)
        try fileHome.marker("\(goPath)/fuzz", daysAgo: 3)
        let fileReport = scan(fileHome)
        #expect(fileReport.candidates.isEmpty)
        #expect(fileReport.notices.first { $0.targetID == "go.buildCache" }?.command == "go clean -cache")

        // fuzz 目录不可读（非 root 下）：保守改为只给建议，不列为可清理。
        if getuid() != 0 {
            let lockedHome = try FakeHome(); defer { lockedHome.dir.cleanup() }
            try lockedHome.folder("\(goPath)/aa", daysAgo: 3, bytes: 4_096)
            let lockedFuzz = lockedHome.url.appendingPathComponent("\(goPath)/fuzz", isDirectory: true)
            try fm.createDirectory(at: lockedFuzz, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedFuzz.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedFuzz.path) }
            let lockedReport = scan(lockedHome)
            #expect(lockedReport.candidates.isEmpty)
            #expect(lockedReport.notices.first { $0.targetID == "go.buildCache" }?.command == "go clean -cache")
        }

        // 清理前再核对：扫描时没有 fuzz，动手前突然出现非空 fuzz -> 必须跳过（废纸篓与直接删除都跳过）。
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let mutator = FakeTrashMutator(trash: trashDir.root)
        try cleanHome.folder("\(goPath)/fuzz/example.com/FuzzLate", daysAgo: 3, bytes: 128)
        // 建完 fuzz 后把 go-build、fuzz 及其下各级的修改时间都调到 3 天前，避免先被「最近用过」挡住，确保测到 .noLongerEligible。
        for path in [
            "\(goPath)/fuzz/example.com/FuzzLate/data.bin",
            "\(goPath)/fuzz/example.com/FuzzLate",
            "\(goPath)/fuzz/example.com",
            "\(goPath)/fuzz",
            goPath,
        ] {
            try fm.setAttributes([.modificationDate: threeDaysAgo],
                                 ofItemAtPath: cleanHome.url.appendingPathComponent(path).path)
        }
        let trashResult = DevCleanupService.trash(
            [cleanCandidate],
            roots: cleanHome.roots(),
            runningBundleIDs: [],
            mutator: mutator,
            buildRunning: { false },
            runningProcesses: { [] }
        )
        #expect(trashResult.moved.isEmpty)
        #expect(trashResult.skipped.map(\.reason) == [.noLongerEligible])
        #expect(cleanHome.dir.exists("\(goPath)/fuzz/example.com/FuzzLate"))

        let permResult = DevCleanupService.trash(
            [cleanCandidate],
            permanently: true,
            roots: cleanHome.roots(),
            runningBundleIDs: [],
            mutator: mutator,
            buildRunning: { false },
            runningProcesses: { [] }
        )
        #expect(permResult.moved.isEmpty)
        #expect(permResult.skipped.map(\.reason) == [.noLongerEligible])
        #expect(cleanHome.dir.exists("\(goPath)/fuzz/example.com/FuzzLate"))
    }

    // MARK: 模拟器孤儿日志（Logs/CoreSimulator）

    @Test("模拟器孤儿日志：只列不在 Devices/XCTestDevices 里的 UUID 文件夹；忽略顶层日志和非 UUID；3 天内不可选、7 天以上才建议；拒绝符号链接")
    func coreSimulatorOrphanLogs() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let liveID = "11111111-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
        let cloneID = "22222222-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
        let oldOrphanID = "33333333-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
        let midOrphanID = "44444444-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
        let freshOrphanID = "55555555-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
        let linkedOrphanID = "66666666-AAAA-BBBB-CCCC-DDDDDDDDDDDD"

        try home.folder("Library/Developer/CoreSimulator/Devices/\(liveID)", daysAgo: 30)
        try home.folder("Library/Developer/XCTestDevices/\(cloneID)", daysAgo: 30)

        let logs = "Library/Logs/CoreSimulator"
        // 大小写不同也算在用设备（不误删）。
        try home.folder("\(logs)/\(liveID.lowercased())", daysAgo: 30, bytes: 1_024)
        try home.folder("\(logs)/\(cloneID)", daysAgo: 30, bytes: 1_024)
        try home.folder("\(logs)/\(oldOrphanID)", daysAgo: 10, bytes: 2_048)
        try home.folder("\(logs)/\(midOrphanID)", daysAgo: 4, bytes: 2_048)
        try home.folder("\(logs)/\(freshOrphanID)", daysAgo: 1, bytes: 2_048)
        try home.folder("\(logs)/not-a-uuid", daysAgo: 30, bytes: 2_048)
        try home.marker("\(logs)/CoreSimulator.log", daysAgo: 30)
        try home.marker("\(logs)/CoreSimulator.prev.log", daysAgo: 30)
        try home.marker("\(logs)/MyApp.log", daysAgo: 30)
        // 符号链接的孤儿日志文件夹跳过。
        let outside = try home.folder("elsewhere/orphan-log", daysAgo: 30, bytes: 2_048)
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent("\(logs)/\(linkedOrphanID)"),
            withDestinationURL: outside
        )

        let report = scan(home)
        let orphans = report.candidates.filter { $0.targetID == "simulator.orphanLogs" }
        #expect(Set(orphans.map(\.name)) == [oldOrphanID, midOrphanID, freshOrphanID])

        let old = try #require(candidate(report, "\(logs)/\(oldOrphanID)"))
        #expect(old.isPreselected && old.blockedBy == nil)

        let mid = try #require(candidate(report, "\(logs)/\(midOrphanID)"))
        #expect(!mid.isPreselected && mid.blockedBy == nil)

        let fresh = try #require(candidate(report, "\(logs)/\(freshOrphanID)"))
        #expect(!fresh.isPreselected && fresh.blockedBy == DevTarget.recentlyUsedBlock && fresh.isRecentlyUsed)

        // Simulator 或 Xcode 运行时全部不能选。
        let simRunning = scan(home, running: Set(DevTargetCatalog.simulatorBundleIDs))
        for item in simRunning.candidates where item.targetID == "simulator.orphanLogs" {
            #expect(item.blockedBy == "com.apple.iphonesimulator" && !item.isPreselected)
        }
        let xcodeRunning = scan(home, running: Set(DevTargetCatalog.xcodeBundleIDs))
        for item in xcodeRunning.candidates where item.targetID == "simulator.orphanLogs" {
            #expect(item.blockedBy == "com.apple.dt.Xcode" && !item.isPreselected)
        }

        // 清理前再核对：Devices 里突然多了这个 UDID，或日志刚刚被改动，都要跳过。
        try home.folder("Library/Developer/CoreSimulator/Devices/\(oldOrphanID)", daysAgo: 0)
        try home.folder("\(logs)/\(midOrphanID)", daysAgo: 0.1)
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let res = DevCleanupService.trash([old, mid], roots: home.roots(), runningBundleIDs: [],
                                          mutator: FakeTrashMutator(trash: trashDir.root),
                                          buildRunning: { false }, runningProcesses: { [] })
        #expect(res.moved.isEmpty)
        #expect(res.skipped.map(\.reason) == [.noLongerEligible, .recentlyUsed])
    }

    @Test("模拟器孤儿日志：Devices 目录是符号链接时保守返回空（不误判全部日志为孤儿）")
    func coreSimulatorOrphanLogsSymlinkedDevicesFailsClosed() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let orphanID = "77777777-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
        try home.folder("Library/Logs/CoreSimulator/\(orphanID)", daysAgo: 30, bytes: 2_048)
        let outsideDevices = try home.folder("elsewhere/Devices", daysAgo: 30)
        let coreSim = home.url.appendingPathComponent("Library/Developer/CoreSimulator", isDirectory: true)
        try FileManager.default.createDirectory(at: coreSim, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: coreSim.appendingPathComponent("Devices"),
            withDestinationURL: outsideDevices
        )
        #expect(scan(home).candidates.filter { $0.targetID == "simulator.orphanLogs" }.isEmpty)
    }

    // MARK: Android AVD 快速启动快照

    @Test("Android AVD 快照：只列 default_boot 且不预勾，用户自己存的快照不列；不碰 userdata/sdcard；保留 android.avd 建议项；锁住、缺锁、近期活跃、符号链接都拒绝")
    func androidAVDSnapshots() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let avd = ".android/avd/Medium_Phone.avd"
        try home.folder("\(avd)/snapshots/default_boot", daysAgo: 5, bytes: 8_192)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-5 * 86_400)],
            ofItemAtPath: home.url.appendingPathComponent("\(avd)/snapshots/default_boot").path
        )
        try home.folder("\(avd)/snapshots/before-upgrade", daysAgo: 5, bytes: 8_192)   // 用户自己存的快照：不列出
        try home.marker("\(avd)/multiinstance.lock", daysAgo: 5)
        try home.marker("\(avd)/hardware-qemu.ini", daysAgo: 5)
        try home.marker("\(avd)/userdata-qemu.img.qcow2", daysAgo: 5)
        try home.marker("\(avd)/sdcard.img", daysAgo: 5)

        // 符号链接的 snapshots 文件夹忽略。
        let linkedAVD = ".android/avd/Linked.avd"
        try home.marker("\(linkedAVD)/multiinstance.lock", daysAgo: 5)
        let outside = try home.folder("elsewhere/snapshots", daysAgo: 5, bytes: 4_096)
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent("\(linkedAVD)/snapshots"),
            withDestinationURL: outside
        )

        // 缺锁文件的 AVD：保守当作正在使用，不能选。
        let noLockAVD = ".android/avd/NoLock.avd"
        try home.folder("\(noLockAVD)/snapshots/default_boot", daysAgo: 5, bytes: 4_096)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-5 * 86_400)],
            ofItemAtPath: home.url.appendingPathComponent("\(noLockAVD)/snapshots/default_boot").path
        )

        // 最近一小时改过 hardware-qemu.ini 的 AVD：不能选。
        let recentAVD = ".android/avd/Recent.avd"
        try home.folder("\(recentAVD)/snapshots/default_boot", daysAgo: 5, bytes: 4_096)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-5 * 86_400)],
            ofItemAtPath: home.url.appendingPathComponent("\(recentAVD)/snapshots/default_boot").path
        )
        try home.marker("\(recentAVD)/multiinstance.lock", daysAgo: 5)
        try home.marker("\(recentAVD)/hardware-qemu.ini", daysAgo: 0.01)

        // multiinstance.lock 是符号链接：保守当作正在使用，不能选。
        let symlinkLockAVD = ".android/avd/SymlinkLock.avd"
        try home.folder("\(symlinkLockAVD)/snapshots/default_boot", daysAgo: 5, bytes: 4_096)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-5 * 86_400)],
            ofItemAtPath: home.url.appendingPathComponent("\(symlinkLockAVD)/snapshots/default_boot").path
        )
        let outsideLock = try home.marker("elsewhere/real.lock", daysAgo: 5)
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent("\(symlinkLockAVD)/multiinstance.lock"),
            withDestinationURL: outsideLock
        )

        let report = scan(home)
        let snaps = report.candidates.filter { $0.targetID == "android.avdSnapshots" }
        #expect(Set(snaps.map(\.homeRelativePath)) == [
            "\(avd)/snapshots/default_boot",
            "\(noLockAVD)/snapshots/default_boot",
            "\(recentAVD)/snapshots/default_boot",
            "\(symlinkLockAVD)/snapshots/default_boot",
        ])
        #expect(!report.candidates.contains { $0.homeRelativePath.contains("userdata") || $0.homeRelativePath.contains("sdcard") })
        #expect(report.notices.contains { $0.targetID == "android.avd" && $0.name == "Medium_Phone.avd" })

        let good = try #require(candidate(report, "\(avd)/snapshots/default_boot"))
        #expect(!good.isPreselected && good.blockedBy == nil && good.size >= 8_192)
        #expect(candidate(report, "\(noLockAVD)/snapshots/default_boot")?.isAVDInUse == true)
        #expect(candidate(scan(home, processes: ["qemu-system-aarch64"]), "\(avd)/snapshots/default_boot")?.isAVDInUse == true, "有模拟器进程")
        #expect(candidate(report, "\(recentAVD)/snapshots/default_boot")?.isAVDInUse == true)
        #expect(candidate(report, "\(symlinkLockAVD)/snapshots/default_boot")?.isAVDInUse == true)

        // 真实持有 flock(LOCK_EX)：扫描标记为正在用，清理前复核也会跳过。
        let lockPath = home.url.appendingPathComponent("\(avd)/multiinstance.lock").path
        let fd = open(lockPath, O_RDONLY)
        try #require(fd >= 0)
        defer { flock(fd, LOCK_UN); close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)

        let lockedReport = scan(home)
        let lockedSnap = try #require(candidate(lockedReport, "\(avd)/snapshots/default_boot"))
        #expect(lockedSnap.blockedBy == DevTarget.avdInUseBlock && lockedSnap.isAVDInUse && lockedSnap.isInUseBlock)

        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let result = DevCleanupService.trash([good], roots: home.roots(), runningBundleIDs: [],
                                             mutator: FakeTrashMutator(trash: trashDir.root),
                                             buildRunning: { false }, runningProcesses: { [] })
        #expect(result.moved.isEmpty)
        #expect(result.skipped.map(\.reason) == [.avdInUse])
    }

    // MARK: Claude Cowork 虚拟机镜像

    @Test("Claude Cowork VM 镜像：只列 5 个命名文件、不预勾、仅废纸篓；保留文件与 .origin 绝不列；运行时阻止；符号链接跳过")
    func claudeCoworkVMBundle() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let bundle = "Library/Application Support/Claude/vm_bundles/claudevm.bundle"
        let bundleURL = home.url.appendingPathComponent(bundle, isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-10 * 86_400)
        func writeFile(_ name: String, bytes: Int) throws -> Int64 {
            let url = bundleURL.appendingPathComponent(name)
            try Data(repeating: 3, count: bytes).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            var info = stat()
            #expect(lstat(url.path, &info) == 0)
            return Int64(info.st_blocks) * 512
        }
        let imageNames = ["rootfs.img", "rootfs.img.zst", "initrd", "initrd-micro", "vmlinuz"]
        var expectedTotal: Int64 = 0
        for name in imageNames { expectedTotal += try writeFile(name, bytes: 4_096) }
        for keep in ["sessiondata.img", "machineIdentifier", "gvisorMacAddress", "vmIP", ".cowork-adopted",
                     ".rootfs.img.origin", ".rootfs.img.zst.origin", ".initrd.origin", ".vmlinuz.origin", "extra.dat"] {
            _ = try writeFile(keep, bytes: 1_024)
        }

        let scanner = DevCacheScanner()
        let report = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                        buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        let items = report.candidates.filter { $0.targetID == "claude.coworkVM" }
        #expect(Set(items.map(\.name)) == Set(imageNames))
        #expect(items.allSatisfy { !$0.isPreselected && $0.trashOnly && $0.blockedBy == nil })
        #expect(items.reduce(Int64(0)) { $0 + $1.size } == expectedTotal)

        // Claude 运行时全部阻止。
        let running = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [DevTargetCatalog.claudeBundleID], now: Date(),
                                         buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        let blocked = running.candidates.filter { $0.targetID == "claude.coworkVM" }
        #expect(blocked.count == imageNames.count)
        #expect(blocked.allSatisfy { $0.blockedBy == DevTargetCatalog.claudeBundleID && !$0.isPreselected })

        // 拒绝永久删除，允许移到废纸篓；保留文件原封不动。
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let mutator = FakeTrashMutator(trash: trashDir.root)
        let first = try #require(items.first)
        let deniedPermanent = DevCleanupService.trash([first], permanently: true, roots: home.roots(),
                                                      runningBundleIDs: [], mutator: mutator,
                                                      buildRunning: { false }, runningProcesses: { [] },
                                                      runningProcessPaths: { [] })
        #expect(deniedPermanent.moved.isEmpty)
        #expect(deniedPermanent.skipped.map(\.reason) == [.noLongerEligible])

        let moved = DevCleanupService.trash([first], permanently: false, roots: home.roots(),
                                            runningBundleIDs: [], mutator: mutator,
                                            buildRunning: { false }, runningProcesses: { [] },
                                            runningProcessPaths: { [] })
        #expect(moved.moved.count == 1)
        #expect(FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("sessiondata.img").path))
        #expect(FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent(".rootfs.img.zst.origin").path))

        // vm_bundles 是符号链接：跳过。
        let linked = try FakeHome(); defer { linked.dir.cleanup() }
        let outside = try linked.folder("elsewhere/claudevm.bundle", daysAgo: 20, bytes: 4_096)
        try Data(repeating: 1, count: 4_096).write(to: outside.appendingPathComponent("rootfs.img"))
        let claudeDir = linked.url.appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: claudeDir.appendingPathComponent("vm_bundles"),
                                                   withDestinationURL: outside.deletingLastPathComponent())
        let linkedReport = scanner.scan(.init(roots: linked.roots(), runningBundleIDs: [], now: Date(),
                                              buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        #expect(linkedReport.candidates.filter { $0.targetID == "claude.coworkVM" }.isEmpty)
    }

    // MARK: Claude 桌面版 claude-code / claude-code-vm 版本目录

    @Test("Claude Code 与 VM 版本目录：忽略文件，保留最新，不预勾；Claude 或目录内进程运行时阻止")
    func claudeCodeVersions() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let codeBase = "Library/Application Support/Claude/claude-code"
        let vmBase = "Library/Application Support/Claude/claude-code-vm"
        try home.folder("\(codeBase)/2.1.345", daysAgo: 20, bytes: 4_096)
        try home.folder("\(codeBase)/2.1.347", daysAgo: 10, bytes: 4_096)
        try home.folder("\(codeBase)/2.1.353", daysAgo: 1, bytes: 4_096)
        try home.marker("\(codeBase)/predownload-version", daysAgo: 30)
        try home.folder("\(vmBase)/2.1.347", daysAgo: 10, bytes: 4_096)
        try home.folder("\(vmBase)/2.1.353", daysAgo: 1, bytes: 4_096)
        try home.marker("\(vmBase)/.sdk-version", daysAgo: 30)

        let scanner = DevCacheScanner()
        let report = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                        buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        let codeItems = report.candidates.filter { $0.targetID == "claude.code" }
        #expect(Set(codeItems.map(\.name)) == ["2.1.345", "2.1.347"])
        #expect(codeItems.allSatisfy { !$0.isPreselected && $0.blockedBy == nil })
        let vmItems = report.candidates.filter { $0.targetID == "claude.codeVM" }
        #expect(vmItems.map(\.name) == ["2.1.347"])
        #expect(vmItems.allSatisfy { !$0.isPreselected && $0.blockedBy == nil })

        // Claude.app 在运行 -> 全部阻止。
        let appRunning = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [DevTargetCatalog.claudeBundleID], now: Date(),
                                            buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        #expect(appRunning.candidates.filter { $0.targetID == "claude.code" || $0.targetID == "claude.codeVM" }
            .allSatisfy { $0.blockedBy == DevTargetCatalog.claudeBundleID && !$0.isPreselected })

        // 桌面 App 没开，但有独立进程从 2.1.347 运行 -> 只阻止 2.1.347，不阻止 2.1.345。
        let livePath = home.url.appendingPathComponent("\(codeBase)/2.1.347/claude.app/Contents/MacOS/claude").path
        let procRunning = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                             buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [livePath] }))
        #expect(candidate(procRunning, "\(codeBase)/2.1.347")?.isProcessRunning == true)
        #expect(candidate(procRunning, "\(codeBase)/2.1.345")?.blockedBy == nil)

        // 进程路径读不出（nil）-> 保守地全部阻止。
        let unknown = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                         buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { nil }))
        #expect(unknown.candidates.filter { $0.targetID == "claude.code" || $0.targetID == "claude.codeVM" }
            .allSatisfy { $0.isProcessRunning })
    }

    // MARK: cursor-agent 旧版本

    @Test("cursor-agent 旧版本：按 bin 符号链接保留当前版本；隐藏半成品满 7 天才列；缺链接返回空；符号链接目录跳过；运行中阻止")
    func cursorAgentOldVersions() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let versions = ".local/share/cursor-agent/versions"
        try home.folder("\(versions)/2026.12.04-old", daysAgo: 20, bytes: 4_096)
        try home.folder("\(versions)/2026.12.10-mid", daysAgo: 16, bytes: 4_096)
        let activeDir = try home.folder("\(versions)/2026.12.15-live", daysAgo: 30, bytes: 4_096)
        try home.folder("\(versions)/.2026.11.17-partial-old", daysAgo: 10, bytes: 4_096)
        try home.folder("\(versions)/.2026.12.20-partial-new", daysAgo: 2, bytes: 4_096)

        // 符号链接的版本目录跳过。
        let outside = try home.folder("elsewhere/fake-ver", daysAgo: 30, bytes: 4_096)
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent("\(versions)/2026.11.01-linked"),
            withDestinationURL: outside
        )

        let bin = home.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let scanner = DevCacheScanner()

        // 缺少符号链接：保守返回空，不猜最新。
        let noLink = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                        buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        #expect(noLink.candidates.filter { $0.targetID == "cursor.agentVersions" }.isEmpty)

        // 建立 ~/.local/bin/cursor-agent -> live 版本（哪怕 live 修改时间比旧版本还早，也以链接为准）。
        let targetExec = activeDir.appendingPathComponent("cursor-agent")
        try Data("#!/bin/sh\n".utf8).write(to: targetExec)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("cursor-agent"),
                                                   withDestinationURL: targetExec)

        let report = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                        buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        let items = report.candidates.filter { $0.targetID == "cursor.agentVersions" }
        #expect(Set(items.map(\.name)) == ["2026.12.04-old", "2026.12.10-mid", ".2026.11.17-partial-old"])
        #expect(items.allSatisfy { !$0.isPreselected && $0.blockedBy == nil })

        // 有进程从旧版本目录内执行 -> 只阻止那个目录。
        let runningExec = home.url.appendingPathComponent("\(versions)/2026.12.10-mid/cursor-agent").path
        let procReport = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                            buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [runningExec] }))
        #expect(candidate(procReport, "\(versions)/2026.12.10-mid")?.isProcessRunning == true)
        #expect(candidate(procReport, "\(versions)/2026.12.04-old")?.blockedBy == nil)

        // 符号链接指向 versions 目录之外 -> 保守返回空。
        let badLinkHome = try FakeHome(); defer { badLinkHome.dir.cleanup() }
        try badLinkHome.folder("\(versions)/2026.12.04-old", daysAgo: 20, bytes: 4_096)
        let badBin = badLinkHome.url.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: badBin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: badBin.appendingPathComponent("cursor-agent"),
                                                   withDestinationURL: outside)
        let badReport = scanner.scan(.init(roots: badLinkHome.roots(), runningBundleIDs: [], now: Date(),
                                           buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        #expect(badReport.candidates.filter { $0.targetID == "cursor.agentVersions" }.isEmpty)
    }

    // MARK: Playwright 孤儿浏览器修订版

    @Test("Playwright 浏览器：按 .links/browsers.json 判定孤儿修订版；忽略失效链接；未知目录与 .links 不列；不可读或超界则全部阻止")
    func playwrightOrphanRevisions() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let pw = "Library/Caches/ms-playwright"
        for dir in ["chromium-1223", "chromium-1234", "chromium-1248",
                    "chromium_headless_shell-1223", "chromium_headless_shell-1234",
                    "webkit-2370", "ffmpeg-1011", "custom-stuff"] {
            try home.folder("\(pw)/\(dir)", daysAgo: 30, bytes: 4_096)
        }
        let outsideBrowser = try home.folder("elsewhere/chromium-9999", daysAgo: 30, bytes: 4_096)
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent("\(pw)/chromium-9999"),
            withDestinationURL: outsideBrowser
        )

        let links = home.url.appendingPathComponent("\(pw)/.links", isDirectory: true)
        try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)

        func makeProject(_ name: String, browsers: [[String: String]]) throws -> URL {
            let pkg = home.url.appendingPathComponent("Projects/\(name)/node_modules/playwright-core", isDirectory: true)
            try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: ["browsers": browsers])
            try data.write(to: pkg.appendingPathComponent("browsers.json"))
            return pkg
        }

        let projA = try makeProject("Resume-Generator", browsers: [
            ["name": "chromium", "revision": "1223"],
            ["name": "chromium-headless-shell", "revision": "1223"],
            ["name": "ffmpeg", "revision": "1011"],
        ])
        let projB = try makeProject("Conveyor", browsers: [
            ["name": "chromium", "revision": "1248"],
            ["name": "webkit", "revision": "2370"],
        ])
        let dead = home.url.appendingPathComponent("Projects/deleted-worktree/node_modules/playwright-core").path

        try Data(projA.path.utf8).write(to: links.appendingPathComponent("link-a"))
        try Data((projB.path + "\n").utf8).write(to: links.appendingPathComponent("link-b"))
        try Data(dead.utf8).write(to: links.appendingPathComponent("link-dead"))

        let scanner = DevCacheScanner()
        let report = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                        buildRunning: { false }, runningProcesses: { [] },
                                        runningProcessPaths: { [] }, homeURL: home.url))
        let items = report.candidates.filter { $0.targetID == "playwright.browsers" }
        #expect(Set(items.map(\.name)) == [
            "chromium-1223", "chromium-1234", "chromium-1248",
            "chromium_headless_shell-1223", "chromium_headless_shell-1234",
            "webkit-2370", "ffmpeg-1011",
        ])
        #expect(items.allSatisfy { !$0.isPreselected && $0.trashOnly })
        // 1234 无任何活链接引用：可选（不预勾）。
        #expect(candidate(report, "\(pw)/chromium-1234")?.blockedBy == nil)
        #expect(candidate(report, "\(pw)/chromium_headless_shell-1234")?.blockedBy == nil)
        // 1223、1248、2370、1011 被活链接引用：阻止并带上项目名。
        let used1223 = try #require(candidate(report, "\(pw)/chromium-1223"))
        #expect(used1223.isPlaywrightInUse && used1223.label == "Resume-Generator")
        let usedHeadless = try #require(candidate(report, "\(pw)/chromium_headless_shell-1223"))
        #expect(usedHeadless.isPlaywrightInUse && usedHeadless.label == "Resume-Generator")
        let used1248 = try #require(candidate(report, "\(pw)/chromium-1248"))
        #expect(used1248.isPlaywrightInUse && used1248.label == "Conveyor")
        #expect(candidate(report, "\(pw)/webkit-2370")?.isPlaywrightInUse == true)
        #expect(candidate(report, "\(pw)/ffmpeg-1011")?.isPlaywrightInUse == true)

        // 拒绝直接删除。
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let orphan = try #require(candidate(report, "\(pw)/chromium-1234"))
        let noPerm = DevCleanupService.trash([orphan], permanently: true, roots: home.roots(),
                                             runningBundleIDs: [], mutator: FakeTrashMutator(trash: trashDir.root),
                                             homeURL: home.url)
        #expect(noPerm.moved.isEmpty && noPerm.skipped.map(\.reason) == [.noLongerEligible])

        // 损坏的 browsers.json -> 保守地全部阻止。
        try Data("{broken".utf8).write(to: projB.appendingPathComponent("browsers.json"))
        let brokenReport = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                              buildRunning: { false }, runningProcesses: { [] },
                                              runningProcessPaths: { [] }, homeURL: home.url))
        #expect(brokenReport.candidates.filter { $0.targetID == "playwright.browsers" }.allSatisfy { $0.isPlaywrightInUse })

        // 没有 homeURL 授权且链接在授权根之外 -> 保守地全部阻止。
        let noHomeReport = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                              buildRunning: { false }, runningProcesses: { [] },
                                              runningProcessPaths: { [] }, homeURL: nil))
        #expect(noHomeReport.candidates.filter { $0.targetID == "playwright.browsers" }.allSatisfy { $0.isPlaywrightInUse })
    }

    // MARK: Antigravity brain/*/scratch 中的 Xcode DerivedData

    @Test("Playwright 浏览器：有进程正从这个文件夹里运行（浏览器、MCP 服务器）时不能选、也不能移走；进程表读不出同样不动")
    func playwrightBlocksRunningProcesses() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let pw = "Library/Caches/ms-playwright"
        let orphan = try home.folder("\(pw)/chromium-1234", daysAgo: 30, bytes: 4_096)
        let links = home.url.appendingPathComponent("\(pw)/.links", isDirectory: true)
        try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
        // `.links` 里只剩失效链接（临时工作树被删掉了）：没有活链接引用 1234，但浏览器可能正被别的项目跑着。
        try Data(home.url.appendingPathComponent("Projects/gone/node_modules/playwright-core").path.utf8)
            .write(to: links.appendingPathComponent("link-dead"))

        let scanner = DevCacheScanner()
        func report(paths: [String]?) -> DevCleanupReport {
            scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                               buildRunning: { false }, runningProcesses: { [] },
                               runningProcessPaths: { paths }, homeURL: home.url))
        }

        // 没有进程从这个文件夹里运行：照旧可选。
        #expect(candidate(report(paths: []), "\(pw)/chromium-1234")?.blockedBy == nil)

        // 有进程的可执行文件在浏览器文件夹里（Playwright 的 Chromium 就在这儿）：不能选。
        let running = try #require(candidate(report(paths: [orphan.appendingPathComponent("chrome-mac/Chromium.app/Contents/MacOS/Chromium").path]),
                                             "\(pw)/chromium-1234"))
        #expect(running.isProcessRunning && running.blockedBy == DevTarget.processRunningBlock)

        // 进程表读不出来（nil）：保守地当作在用。
        #expect(candidate(report(paths: nil), "\(pw)/chromium-1234")?.isProcessRunning == true)

        // 清理前也要再查一次：扫描之后启动的浏览器同样挡得住。
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let mutator = FakeTrashMutator(trash: trashDir.root)
        let chromiumPath = orphan.appendingPathComponent("chrome-mac/Chromium.app/Contents/MacOS/Chromium").path
        let blocked = DevCleanupService.trash([running], roots: home.roots(), runningBundleIDs: [],
                                              mutator: mutator, runningProcessPaths: { [chromiumPath] },
                                              homeURL: home.url)
        #expect(blocked.moved.isEmpty && blocked.skipped.map(\.reason) == [.processRunning])
        #expect(mutator.trashed.isEmpty && home.dir.exists("\(pw)/chromium-1234"))

        let unknown = DevCleanupService.trash([running], roots: home.roots(), runningBundleIDs: [],
                                              mutator: mutator, runningProcessPaths: { nil },
                                              homeURL: home.url)
        #expect(unknown.moved.isEmpty && unknown.skipped.map(\.reason) == [.processRunning])
        #expect(home.dir.exists("\(pw)/chromium-1234"))
    }

    @Test("Antigravity scratch DerivedData：只认 DerivedData 结构；忽略普通 scratch 与含 .git 的；所属对话 1 小时内活跃则阻止；仅废纸篓")
    func antigravityScratchDerivedData() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let brain = ".gemini/antigravity/brain"
        let convs = ".gemini/antigravity/conversations"
        let idleID = "11111111-1111-1111-1111-111111111111"
        let activeID = "22222222-2222-2222-2222-222222222222"

        func makeDD(_ path: String, withGit: Bool = false) throws {
            let url = home.url.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Build/Intermediates.noindex"), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 4_096).write(to: url.appendingPathComponent("info.plist"))
            if withGit {
                try Data("gitdir: /somewhere\n".utf8).write(to: url.appendingPathComponent(".git"))
            }
        }

        try makeDD("\(brain)/\(idleID)/scratch/ios-dev-dd")
        try makeDD("\(brain)/\(idleID)/scratch/nested/ios-sim-dd")
        try makeDD("\(brain)/\(idleID)/scratch/with-git-dd", withGit: true)
        try home.folder("\(brain)/\(idleID)/scratch/scripts", daysAgo: 30, bytes: 4_096)
        try home.marker("\(convs)/\(idleID).db", daysAgo: 2)

        try makeDD("\(brain)/\(activeID)/scratch/active-dd")
        try home.marker("\(convs)/\(activeID).db", daysAgo: 0.01)

        // .system_generated 和 brain 下非 scratch 的内容绝不碰。
        try makeDD("\(brain)/\(idleID)/.system_generated/dd")
        try makeDD("\(brain)/\(idleID)/browser_sandbox/dd")

        let scanner = DevCacheScanner()
        let report = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                        buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        let items = report.candidates.filter { $0.targetID == "antigravity.scratchDerivedData" }
        #expect(Set(items.map(\.homeRelativePath)) == [
            "\(brain)/\(idleID)/scratch/ios-dev-dd",
            "\(brain)/\(idleID)/scratch/nested/ios-sim-dd",
            "\(brain)/\(activeID)/scratch/active-dd",
        ])
        #expect(items.allSatisfy { !$0.isPreselected && $0.trashOnly })
        #expect(candidate(report, "\(brain)/\(idleID)/scratch/ios-dev-dd")?.blockedBy == nil)
        #expect(candidate(report, "\(brain)/\(idleID)/scratch/nested/ios-sim-dd")?.blockedBy == nil)
        #expect(candidate(report, "\(brain)/\(activeID)/scratch/active-dd")?.isRecentlyUsed == true)

        // 构建进程在运行时阻止。
        let building = scanner.scan(.init(roots: home.roots(), runningBundleIDs: [], now: Date(),
                                          buildRunning: { true }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        #expect(candidate(building, "\(brain)/\(idleID)/scratch/ios-dev-dd")?.isBuildRunning == true)

        // 拒绝直接删除。
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let dd = try #require(candidate(report, "\(brain)/\(idleID)/scratch/ios-dev-dd"))
        let noPerm = DevCleanupService.trash([dd], permanently: true, roots: home.roots(),
                                             runningBundleIDs: [], mutator: FakeTrashMutator(trash: trashDir.root),
                                             buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] })
        #expect(noPerm.moved.isEmpty && noPerm.skipped.map(\.reason) == [.noLongerEligible])
    }

    @Test("Antigravity scratch DerivedData：清理前只核对这一条路径（形状、每一层是真文件夹、DerivedData 结构、没有 .git），不重走所有 scratch")
    func antigravityCandidateCheckIsSinglePath() throws {
        let home = try FakeHome(); defer { home.dir.cleanup() }
        let brain = ".gemini/antigravity/brain"
        let idleID = "11111111-1111-1111-1111-111111111111"
        let otherID = "33333333-3333-3333-3333-333333333333"

        func makeDD(_ path: String, withGit: Bool = false) throws -> URL {
            let url = home.url.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Build/Intermediates.noindex"), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 4_096).write(to: url.appendingPathComponent("info.plist"))
            if withGit {
                try Data("gitdir: /somewhere\n".utf8).write(to: url.appendingPathComponent(".git"))
            }
            return url
        }

        let direct = try makeDD("\(brain)/\(idleID)/scratch/ios-dev-dd")
        let nested = try makeDD("\(brain)/\(idleID)/scratch/nested/ios-sim-dd")
        let withGit = try makeDD("\(brain)/\(idleID)/scratch/with-git-dd", withGit: true)
        try makeDD("\(brain)/\(otherID)/scratch/other-dd")   // 同一份 scratch 下的别的项：核对这一项时不该碰它

        let roots = home.roots()
        let root = try #require(roots[.gemini])
        #expect(DevCacheScanner.isAntigravityScratchDerivedDataCandidate(direct, root: root))
        #expect(DevCacheScanner.isAntigravityScratchDerivedDataCandidate(nested, root: root))
        #expect(!DevCacheScanner.isAntigravityScratchDerivedDataCandidate(withGit, root: root), "含 .git 的跳过")
        // 太浅或太深的路径、不是 scratch 的路径都不算。
        #expect(!DevCacheScanner.isAntigravityScratchDerivedDataCandidate(home.url.appendingPathComponent("\(brain)/\(idleID)/scratch"),
                                                                        root: root))
        let deep = try makeDD("\(brain)/\(idleID)/scratch/a/b/deep-dd")
        #expect(!DevCacheScanner.isAntigravityScratchDerivedDataCandidate(deep, root: root))
        #expect(!DevCacheScanner.isAntigravityScratchDerivedDataCandidate(home.url.appendingPathComponent("Library/Caches/Homebrew"),
                                                                        root: root))
        // 被取消：保守地当作还在用（false），不继续走。
        let cancelled = StopFlag()
        cancelled.set()
        let whileCancelled = DevCacheScanner.isAntigravityScratchDerivedDataCandidate(direct, root: root,
                                                                                    isCancelled: { cancelled.isSet })
        #expect(!whileCancelled)
        // 中间一层是符号链接：路径其实不在 scratch 下面，不算。
        let escapedLink = home.url.appendingPathComponent("\(brain)/\(otherID)/scratch/escape")
        try FileManager.default.createSymbolicLink(
            at: escapedLink,
            withDestinationURL: home.url.appendingPathComponent("\(brain)/\(idleID)/scratch/nested"))
        let escaped = escapedLink.appendingPathComponent("ios-sim-dd")
        #expect(!DevCacheScanner.isAntigravityScratchDerivedDataCandidate(escaped, root: root))

        // 真的清理一项：只看这一条路径也能核对通过，别的项不受影响。
        let scanner = DevCacheScanner()
        let report = scanner.scan(.init(roots: roots, runningBundleIDs: [], now: Date(),
                                        buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] }))
        let target = try #require(candidate(report, "\(brain)/\(idleID)/scratch/ios-dev-dd"))
        let trashDir = try TestDirectory(); defer { trashDir.cleanup() }
        let result = DevCleanupService.trash([target], roots: roots, runningBundleIDs: [],
                                             mutator: FakeTrashMutator(trash: trashDir.root),
                                             buildRunning: { false }, runningProcesses: { [] }, runningProcessPaths: { [] })
        #expect(result.moved.count == 1)
        #expect(!home.dir.exists("\(brain)/\(idleID)/scratch/ios-dev-dd"))
        #expect(home.dir.exists("\(brain)/\(idleID)/scratch/nested/ios-sim-dd"))
        #expect(home.dir.exists("\(brain)/\(otherID)/scratch/other-dd"))
    }
}
