import Darwin
import Foundation
import Testing
@testable import TidyMac

/// 模拟器清理的每条规矩（见 SimulatorCleanup.swift 开头）都有对应的测试。全部在临时目录里，用假的 xcrun。
@Suite("模拟器：查找与清理脚本")
struct SimulatorCleanupTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let ids = (0..<8).map { String(format: "0000000%d-AAAA-BBBB-CCCC-DDDDDDDDDDDD", $0) }
    private static let iPhone = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
    private static let iPad = "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB"
    private static let iOS27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"

    /// 在假的个人文件夹里放一台设备：data/blob 是「系统资源」，其余按参数放。
    @discardableResult
    private func device(_ home: URL, _ base: String, _ udid: String, name: String?, state: Int? = 1,
                        daysAgo: Double? = nil, bytes: Int = 4_000, deviceType: String = Self.iPhone,
                        runtime: String = Self.iOS27, isDeleted: Bool = false,
                        caches: Int = 0, diagnostics: Int = 0, containers: Int = 0,
                        poster: Int = 0, media: Int = 0, mobileAssets: Int = 0) throws -> URL {
        let folder = home.appendingPathComponent(base + "/" + udid)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("data"), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: folder.appendingPathComponent("data/blob"))
        for (relative, size) in [("data/Library/Caches/com.apple.coresymbolicationd", caches),
                                 ("data/var/db/diagnostics/Persist", diagnostics),
                                 ("data/Containers/Data", containers),
                                 ("data/Library/Application Support/PRBPosterExtensionDataStore/Extensions/com.apple.MercuryPoster", poster),
                                 ("data/Media/DCIM/100APPLE", media),
                                 ("data/private/var/MobileAsset/AssetsV2/com_apple_MobileAsset_Voice", mobileAssets)] where size > 0 {
            let dir = folder.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(count: size).write(to: dir.appendingPathComponent("blob"))
        }
        guard let name else { return folder }
        var info: [String: Any] = ["name": name, "runtime": runtime, "deviceType": deviceType,
                                   "UDID": udid, "isDeleted": isDeleted]
        if let state { info["state"] = state }
        if let daysAgo { info["lastUsedAt"] = Self.now.addingTimeInterval(-daysAgo * 86_400) }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try data.write(to: folder.appendingPathComponent("device.plist"))
        return folder
    }

    @Test("系统版本名、UDID 格式（规则 5）")
    func runtimeNames() {
        #expect(SimulatorScanner.runtimeName("com.apple.CoreSimulator.SimRuntime.iOS-27-0") == "iOS 27.0")
        #expect(SimulatorScanner.runtimeName("com.apple.CoreSimulator.SimRuntime.watchOS-26-5") == "watchOS 26.5")
        #expect(SimulatorScanner.isUDID(Self.ids[0]))
        #expect(!SimulatorScanner.isUDID("x; rm -rf ~"))
        #expect(!SimulatorScanner.isUDID(".DS_Store"))
    }

    @Test("读设备：名字、型号、系统版本、开着的；没有 device.plist 和 isDeleted 的都是残留（规则 1）")
    func scansDevices() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        try device(home.root, base, Self.ids[0], name: "Old iPhone", daysAgo: 40)
        try device(home.root, base, Self.ids[1], name: "Running iPhone", state: 3, daysAgo: 60, deviceType: Self.iPad)
        try device(home.root, base, Self.ids[2], name: nil)
        try device(home.root, base, Self.ids[3], name: "Gone Watch", daysAgo: 1, isDeleted: true)
        try FileManager.default.createDirectory(at: home.root.appendingPathComponent(base + "/not-a-udid"), withIntermediateDirectories: true)

        let found = SimulatorScanner().scan(home: home.root)
        let byID = Dictionary(uniqueKeysWithValues: found.map { ($0.udid, $0) })
        #expect(found.count == 4)
        #expect(byID[Self.ids[0]]?.name == "Old iPhone")
        #expect(byID[Self.ids[0]]?.runtime == "iOS 27.0")
        #expect(byID[Self.ids[0]]?.runtimeIdentifier == Self.iOS27)
        #expect(byID[Self.ids[0]]?.deviceType == Self.iPhone)
        #expect(byID[Self.ids[0]]?.isRemnant == false)
        #expect(byID[Self.ids[1]]?.isBooted == true)
        #expect(byID[Self.ids[2]]?.isOrphan == true)
        #expect(byID[Self.ids[2]]?.isRemnant == true)
        #expect(byID[Self.ids[3]]?.isDeleted == true)
        #expect(byID[Self.ids[3]]?.isRemnant == true)
        #expect(SimulatorsView.title(try #require(byID[Self.ids[3]])) == "已删除设备的残留")
    }

    @Test("只有 state == 1（Shutdown）才算关着：正在创建、启动、关机、读不出状态的都当开着（规则 1）")
    func onlyShutdownCountsAsOff() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        // 0 创建中、1 关着、2 启动中、3 开着、4 关机中、没有 state、state 是乱的。
        let states: [Int?] = [0, 1, 2, 3, 4, nil, 99]
        for (index, state) in states.enumerated() {
            try device(home.root, base, Self.ids[index], name: "D\(index)", state: state, daysAgo: 1)
        }
        let found = SimulatorScanner().scan(home: home.root)
        let byID = Dictionary(uniqueKeysWithValues: found.map { ($0.udid, $0) })
        #expect(found.count == states.count)
        for (index, state) in states.enumerated() {
            #expect(byID[Self.ids[index]]?.isBooted == (state != 1), "state \(String(describing: state))")
        }
    }

    @Test("建议项不看年龄：只有残留和重复的设备；开着的、标了保留的永远不建议（规则 3）")
    func suggestionsAreRemnantsAndDuplicates() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        // 一台很久没用的独苗：不建议。
        try device(home.root, base, Self.ids[0], name: "iPad", daysAgo: 400, deviceType: Self.iPad)
        // 三台同型号同系统：最近用过的留着，另外两台建议；其中一台标了保留就不建议。
        try device(home.root, base, Self.ids[1], name: "iPhone A", daysAgo: 1)
        try device(home.root, base, Self.ids[2], name: "iPhone B", daysAgo: 30)
        try device(home.root, base, Self.ids[3], name: "iPhone C", daysAgo: 60)
        // 同型号但开着：不建议。
        try device(home.root, base, Self.ids[4], name: "iPhone D", state: 3, daysAgo: 90)
        // 残留：建议。
        try device(home.root, base, Self.ids[5], name: nil)
        try device(home.root, base, Self.ids[6], name: "Gone", daysAgo: 0, isDeleted: true)

        let found = SimulatorScanner().scan(home: home.root)
        let reasons = SimulatorSuggestions.reasons(for: found, kept: [])
        #expect(reasons[Self.ids[0]] == nil, "不能只因为久没用就建议")
        #expect(reasons[Self.ids[1]] == nil, "最近用过的那台留着")
        #expect(reasons[Self.ids[2]] == .duplicate)
        #expect(reasons[Self.ids[3]] == .duplicate)
        #expect(reasons[Self.ids[4]] == nil, "开着的永远不建议")
        #expect(reasons[Self.ids[5]] == .remnant)
        #expect(reasons[Self.ids[6]] == .remnant)

        let withKept = SimulatorSuggestions.reasons(for: found, kept: [Self.ids[3], Self.ids[6]])
        #expect(withKept[Self.ids[3]] == nil, "标了保留的永远不建议")
        #expect(withKept[Self.ids[6]] == nil)
        #expect(withKept[Self.ids[2]] == .duplicate)
    }

    @Test("用户的 5 台常用设备（不同型号）一台都不会被建议")
    func standingDevicesAreNeverSuggested() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        let types = ["iPhone-18-Pro", "iPhone-18-Pro-Max", "iPad-Pro-13-inch-M5-12GB", "iPhone-Duo", "Apple-Watch-Series-12-46mm"]
        for (index, type) in types.enumerated() {
            try device(home.root, base, Self.ids[index], name: type, daysAgo: Double(30 + index * 20),
                       deviceType: "com.apple.CoreSimulator.SimDeviceType." + type)
        }
        let found = SimulatorScanner().scan(home: home.root)
        #expect(found.count == 5)
        #expect(SimulatorSuggestions.reasons(for: found, kept: []).isEmpty)
    }

    @Test("「保留」标记按 UDID 存在 UserDefaults 里；不是 UDID 的不存（规则 3）")
    func keepListPersists() throws {
        let suite = "TidyMacTests.simulators.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let list = SimulatorKeepList(defaults: defaults)
        list.set(Self.ids[0], kept: true)
        list.set("bad; rm -rf ~", kept: true)
        #expect(SimulatorKeepList(defaults: defaults).load() == [Self.ids[0]])
        list.set(Self.ids[0], kept: false)
        #expect(SimulatorKeepList(defaults: defaults).load().isEmpty)
    }

    @Test("每台设备的大小分六块：缓存和日志、App 数据、壁纸数据、已下载的系统资源、照片和媒体、系统资源（规则 6）")
    func sizeBreakdown() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                   bytes: 400_000, caches: 300_000, diagnostics: 200_000, containers: 100_000,
                   poster: 700_000, media: 900_000, mobileAssets: 600_000)
        let found = try #require(SimulatorScanner().scan(home: home.root).first)
        let b = found.breakdown
        #expect(b.cachesAndLogs >= 500_000 && b.cachesAndLogs < 600_000)
        #expect(b.appData >= 100_000 && b.appData < 200_000)
        #expect(b.posterData >= 700_000 && b.posterData < 800_000, "壁纸数据单独算，不再混进系统资源")
        #expect(b.mediaLibrary >= 900_000 && b.mediaLibrary < 1_000_000, "照片和媒体单独算，不再混进系统资源")
        #expect(b.mobileAssets >= 600_000 && b.mobileAssets < 700_000, "已下载的系统资源单独算，不再混进系统资源")
        #expect(b.system >= 400_000 && b.system < 600_000, "系统资源只剩其余的")
        #expect(b.cachesAndLogs + b.appData + b.posterData + b.mediaLibrary + b.mobileAssets + b.system == found.size)
    }

    @Test("壁纸数据、照片和已下载的系统资源是符号链接时不量（不算进大小，也不跟随）")
    func breakdownIgnoresSymlinkedBuckets() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let outside = home.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(count: 500_000).write(to: outside.appendingPathComponent("big"))
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("data/Library/Application Support"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("data/private/var"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent(SimulatorScanner.posterDataPath), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent(SimulatorScanner.mediaLibraryPath), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent(SimulatorScanner.mobileAssetsPath), withDestinationURL: outside)
        let b = try #require(SimulatorScanner().scan(home: home.root).first).breakdown
        #expect(b.posterData == 0)
        #expect(b.mediaLibrary == 0)
        #expect(b.mobileAssets == 0)
    }

    @Test("照片和视频（data/Media）单独成一块，不算进系统资源；达到 1 GB 才提示（规则 6）")
    func mediaLibraryIsItsOwnBucket() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                   bytes: 4_000, containers: 100_000, media: 700_000)
        let found = try #require(SimulatorScanner().scan(home: home.root).first)
        let b = found.breakdown
        #expect(b.mediaLibrary >= 700_000 && b.mediaLibrary < 800_000)
        #expect(b.system < 100_000, "照片不能再被算成系统资源")
        #expect(b.cachesAndLogs + b.appData + b.mediaLibrary + b.system == found.size)
        #expect(!b.showsMediaHint)
        #expect(SimulatorSizeBreakdown(cachesAndLogs: 0, appData: 0, mediaLibrary: 1_000_000_000, system: 0).showsMediaHint)
        #expect(!SimulatorSizeBreakdown(cachesAndLogs: 0, appData: 0, mediaLibrary: 999_999_999, system: 0).showsMediaHint)
    }

    @Test("data/Media 是符号链接时算 0，不跟随；照片库永远不是建议项，也不被清缓存碰")
    func symlinkedMediaCountsZeroAndIsNeverTouched() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                caches: 10_000)
        let outside = home.root.appendingPathComponent("elsewhere/Media")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(count: 500_000).write(to: outside.appendingPathComponent("photo"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("data/Media"), withDestinationURL: outside)
        let found = try #require(SimulatorScanner().scan(home: home.root).first)
        #expect(found.breakdown.mediaLibrary == 0)
        #expect(SimulatorSuggestions.reasons(for: [found], kept: []).isEmpty)

        let withPhotos = try TestDirectory(); defer { withPhotos.cleanup() }
        let photoFolder = try device(withPhotos.root, SimulatorScanner.devicesPath, Self.ids[1], name: "iPhone", daysAgo: 1,
                                     caches: 10_000, media: 50_000)
        _ = SimulatorCacheCleaner.clear([Self.ids[1]], home: withPhotos.root, isSimulatorAppRunning: { false },
                                        mutator: POSIXFileSystemMutator(), now: Self.now)
        #expect(FileManager.default.fileExists(atPath: photoFolder.appendingPathComponent("data/Media/DCIM/100APPLE/blob").path),
                "清缓存和日志不能碰照片库")
    }

    @Test("有设备在用的系统版本：按 device.plist 的 runtime 统计，残留不算（规则 9）")
    func runtimesInUse() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        try device(home.root, base, Self.ids[0], name: "A", daysAgo: 1)
        try device(home.root, base, Self.ids[1], name: "B", daysAgo: 1, deviceType: Self.iPad)
        try device(home.root, base, Self.ids[2], name: "W", daysAgo: 1, runtime: "com.apple.CoreSimulator.SimRuntime.watchOS-27-0")
        try device(home.root, base, Self.ids[3], name: "Gone", daysAgo: 1, runtime: "com.apple.CoreSimulator.SimRuntime.watchOS-26-5", isDeleted: true)
        let usage = SimulatorScanner.runtimesInUse(SimulatorScanner().scan(home: home.root))
        #expect(usage.map(\.runtime) == ["iOS 27.0", "watchOS 27.0"])
        #expect(usage.first?.devices == 2)
    }

    @Test("测试副本：个数、大小、有没有开着的（规则 4）")
    func testClones() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.testClonesPath
        try device(home.root, base, Self.ids[0], name: "Clone 1", daysAgo: 1)
        try device(home.root, base, Self.ids[1], name: "Clone 2", daysAgo: 1)
        var clones = SimulatorScanner().testClones(home: home.root)
        #expect(clones.count == 2)
        #expect(clones.size > 0)
        #expect(!clones.anyBooted)
        // 正在启动的副本也算（测试刚开始跑）。
        try device(home.root, base, Self.ids[2], name: "Clone 3", state: 2, daysAgo: 0)
        clones = SimulatorScanner().testClones(home: home.root)
        #expect(clones.anyBooted)
    }

    // MARK: 清掉缓存和日志（规则 7）

    @Test("清缓存和日志：只删 Caches 和 diagnostics 里的东西，App 数据、系统资源、文件夹本身都留着；记一条直接删除的记录")
    func clearsCachesOnly() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                caches: 300_000, diagnostics: 200_000, containers: 100_000)
        let result = SimulatorCacheCleaner.clear([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                 mutator: POSIXFileSystemMutator(), now: Self.now)
        let fm = FileManager.default
        #expect(result.cleanedDevices == 1)
        #expect(result.skipped.isEmpty)
        #expect(result.freedSize >= 500_000)
        #expect((try fm.contentsOfDirectory(atPath: folder.appendingPathComponent("data/Library/Caches").path)).isEmpty)
        #expect((try fm.contentsOfDirectory(atPath: folder.appendingPathComponent("data/var/db/diagnostics").path)).isEmpty)
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/Containers/Data/blob").path), "App 数据不能动")
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/blob").path), "系统资源不能动")
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("device.plist").path))
        #expect(result.removed.count == 2)
        #expect(result.removed.allSatisfy { $0.isPermanent })
        #expect(result.removed.map(\.homeRelativePath).sorted() == [
            "Library/Developer/CoreSimulator/Devices/\(Self.ids[0])/data/Library/Caches",
            "Library/Developer/CoreSimulator/Devices/\(Self.ids[0])/data/var/db/diagnostics",
        ])
    }

    @Test("清缓存和日志：开着的设备、「模拟器」App 在运行时、残留，一个字节都不删")
    func neverClearsBootedOrWhileSimulatorRuns() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        let booted = try device(home.root, base, Self.ids[0], name: "Booted", state: 3, daysAgo: 0, caches: 10_000)
        let idle = try device(home.root, base, Self.ids[1], name: "Idle", daysAgo: 1, caches: 10_000)
        let gone = try device(home.root, base, Self.ids[2], name: "Gone", daysAgo: 1, isDeleted: true, caches: 10_000)
        let blob = "data/Library/Caches/com.apple.coresymbolicationd/blob"

        let running = SimulatorCacheCleaner.clear([Self.ids[1]], home: home.root, isSimulatorAppRunning: { true },
                                                  mutator: POSIXFileSystemMutator())
        #expect(running.removed.isEmpty)
        #expect(running.skipped.map(\.reason) == [.simulatorAppRunning])
        #expect(FileManager.default.fileExists(atPath: idle.appendingPathComponent(blob).path))

        let result = SimulatorCacheCleaner.clear([Self.ids[0], Self.ids[2], "bad; rm -rf ~"], home: home.root,
                                                 isSimulatorAppRunning: { false }, mutator: POSIXFileSystemMutator())
        #expect(result.removed.isEmpty)
        #expect(result.skipped.map(\.reason) == [.booted, .notEligible, .notEligible])
        #expect(FileManager.default.fileExists(atPath: booted.appendingPathComponent(blob).path))
        #expect(FileManager.default.fileExists(atPath: gone.appendingPathComponent(blob).path))
    }

    @Test("清缓存和日志：正在启动（xcodebuild test 在后台开机，不开「模拟器」App）、正在关机、正在创建、读不出状态的设备也不删")
    func neverClearsBootingOrShuttingDown() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        let blob = "data/Library/Caches/com.apple.coresymbolicationd/blob"
        let busy: [(Int?, URL)] = try [(2, 0), (4, 1), (0, 2), (nil, 3)].map { state, index in
            (state, try device(home.root, base, Self.ids[index], name: "Busy \(index)", state: state, daysAgo: 0,
                               caches: 10_000, diagnostics: 10_000))
        }
        let idle = try device(home.root, base, Self.ids[4], name: "Idle", daysAgo: 1, caches: 10_000)
        let result = SimulatorCacheCleaner.clear(Array(Self.ids[0...4]), home: home.root, isSimulatorAppRunning: { false },
                                                 mutator: POSIXFileSystemMutator())
        #expect(result.skipped.map(\.udid) == Array(Self.ids[0...3]))
        #expect(result.skipped.allSatisfy { $0.reason == .booted })
        for (state, folder) in busy {
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(blob).path), "state \(String(describing: state))")
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("data/var/db/diagnostics/Persist/blob").path))
        }
        #expect(result.cleanedDevices == 1)
        #expect(!FileManager.default.fileExists(atPath: idle.appendingPathComponent(blob).path))
    }

    @Test("清缓存和日志：扫描后才开机的设备也不删（删之前重新读 device.plist）")
    @MainActor
    func rechecksStateRightBeforeDeleting() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1, caches: 10_000)
        let suite = "TidyMacTests.simulators.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                          logStore: DevCleanupLog(url: home.root.appendingPathComponent("log.json")),
                                          isSimulatorAppRunning: { false })
        await model.scan()
        #expect(model.devices.first?.isBooted == false)
        // 扫描之后设备开始启动了（还没到 Booted）。
        try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", state: 2, daysAgo: 0)
        await model.clearCaches(udids: [Self.ids[0]])
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("data/Library/Caches/com.apple.coresymbolicationd/blob").path))
        #expect(model.log.isEmpty)
        #expect(!model.logSaveFailed, "什么都没删，不该提示记录保存失败")
    }

    @Test("清缓存和日志：清理记录写不进去（权限、磁盘满）时要说出来，不能悄悄没记下")
    @MainActor
    func reportsFailedLogWrite() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1, caches: 10_000)
        let suite = "TidyMacTests.simulators.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // 记录文件的位置被一个普通文件占着，写不进去。
        let blocked = home.root.appendingPathComponent("log-dir")
        try Data("not a folder".utf8).write(to: blocked)
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                    logStore: DevCleanupLog(url: blocked.appendingPathComponent("log.json")),
                                    isSimulatorAppRunning: { false })
        await model.scan()
        await model.clearCaches(udids: [Self.ids[0]])
        #expect(model.lastCacheResult?.devices == 1, "缓存照常清掉了")
        #expect(model.log.isEmpty)
        #expect(model.logSaveFailed, "记录没写成必须提示")
    }

    @Test("清缓存和日志：从 userInitiated 的主线程任务发起，清理工作仍在 utility 里跑")
    @MainActor
    func clearCachesRunsAtUtility() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1, caches: 10_000)
        let suite = "TidyMacTests.simulators.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = PriorityProbe()
        let armed = StopFlag()
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                    logStore: DevCleanupLog(url: home.root.appendingPathComponent("log.json")),
                                    isSimulatorAppRunning: { if armed.isSet { probe.record() }; return false })
        await model.scan()
        armed.set()
        await Task(priority: .userInitiated) { @MainActor in
            await model.clearCaches(udids: [Self.ids[0]])
        }.value
        #expect(model.lastCacheResult?.devices == 1)
        #expect(probe.allAtMost(.utility), "\(probe.summary)")
    }

    @Test("清缓存和日志：不跟随符号链接——链接指向的外面的文件不动")
    func neverFollowsSymlinks() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        let outside = home.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(count: 1_000).write(to: outside.appendingPathComponent("precious"))

        // 设备 A：Caches 里有一个指向外面的链接。
        let a = try device(home.root, base, Self.ids[0], name: "A", daysAgo: 1, caches: 1_000)
        try FileManager.default.createSymbolicLink(at: a.appendingPathComponent("data/Library/Caches/link"), withDestinationURL: outside)
        // 设备 B：Caches 本身就是指向外面的链接。
        let b = try device(home.root, base, Self.ids[1], name: "B", daysAgo: 1)
        try FileManager.default.createDirectory(at: b.appendingPathComponent("data/Library"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: b.appendingPathComponent("data/Library/Caches"), withDestinationURL: outside)

        _ = SimulatorCacheCleaner.clear([Self.ids[0], Self.ids[1]], home: home.root, isSimulatorAppRunning: { false },
                                        mutator: POSIXFileSystemMutator())
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("precious").path))
        #expect((try? FileInspection.fileType(at: a.appendingPathComponent("data/Library/Caches/link"))) == nil, "链接本身删掉")
        #expect((try? FileInspection.fileType(at: b.appendingPathComponent("data/Library/Caches"))) == .symlink, "是链接的 Caches 不碰")
    }

    /// 对指定名字的文件抛错（权限不够、被锁定），其余照常删。
    private final class FailingMutator: FileSystemMutating, @unchecked Sendable {
        let failing: Set<String>
        private let base = POSIXFileSystemMutator()
        init(failing: Set<String>) { self.failing = failing }
        func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
        func moveToTrash(_ url: URL) throws -> URL { try base.moveToTrash(url) }
        func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
        func removePermanently(_ url: URL) throws {
            if failing.contains(url.lastPathComponent) { throw POSIXError(.EACCES) }
            try base.removePermanently(url)
        }
    }

    @Test("清缓存和日志：全都删不掉时不记录、不算清掉，设备记为「没清干净」")
    func clearFailureIsNotReportedAsCleaned() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                caches: 300_000, diagnostics: 200_000)
        let mutator = FailingMutator(failing: ["com.apple.coresymbolicationd", "Persist"])
        let result = SimulatorCacheCleaner.clear([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                 mutator: mutator, now: Self.now)
        #expect(result.cleanedDevices == 0)
        #expect(result.removed.isEmpty)
        #expect(result.freedSize == 0)
        #expect(result.skipped.map(\.udid) == [Self.ids[0]])
        #expect(result.skipped.map(\.reason) == [.removalFailed])
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("data/Library/Caches/com.apple.coresymbolicationd/blob").path))
    }

    @Test("清缓存和日志：一部分删不掉时只记删掉的那部分，并报告没清干净")
    func clearPartialFailureLogsOnlyWhatWasRemoved() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                caches: 300_000, diagnostics: 200_000)
        // 日志那条路径完全删不掉；Caches 里一个删得掉、一个删不掉。
        let caches = folder.appendingPathComponent("data/Library/Caches")
        try Data(count: 100_000).write(to: caches.appendingPathComponent("locked"))
        let mutator = FailingMutator(failing: ["Persist", "locked"])
        let result = SimulatorCacheCleaner.clear([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                 mutator: mutator, now: Self.now)
        #expect(result.cleanedDevices == 1)
        #expect(result.removed.count == 1, "只记真的删掉了东西的那条路径")
        #expect(result.removed.first?.homeRelativePath.hasSuffix("data/Library/Caches") == true)
        // 腾出的只算删掉的 300_000，不含删不掉的 locked。
        let freed = result.freedSize
        #expect(freed >= 300_000 && freed < 400_000)
        #expect(result.skipped.map(\.reason) == [.removalFailed])
        #expect(!FileManager.default.fileExists(atPath: caches.appendingPathComponent("com.apple.coresymbolicationd").path))
        #expect(FileManager.default.fileExists(atPath: caches.appendingPathComponent("locked").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("data/var/db/diagnostics/Persist/blob").path))
    }

    @Test("模型：清缓存全部失败时不报成功、不写记录")
    @MainActor
    func modelDoesNotClaimSuccessOnFailure() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1, caches: 50_000)
        let suite = "TidyMacTests.simulators.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                    logStore: DevCleanupLog(url: home.root.appendingPathComponent("log.json")),
                                    mutator: FailingMutator(failing: ["com.apple.coresymbolicationd"]),
                                    isSimulatorAppRunning: { false })
        await model.scan()
        await model.clearCaches(udids: [Self.ids[0]])
        let result = try #require(model.lastCacheResult)
        #expect(result.devices == 0)
        #expect(result.freed == 0)
        #expect(result.failed == 1)
        #expect(result.skipped == 0)
        #expect(model.log.isEmpty)
        #expect((model.devices.first?.breakdown.cachesAndLogs ?? 0) > 0, "东西还在")
    }

    // MARK: 重置壁纸数据（规则 7b）

    private static let posterFile = SimulatorScanner.posterDataPath + "/Extensions/com.apple.MercuryPoster/blob"

    @Test("重置壁纸数据：只清空 PRBPosterExtensionDataStore；Caches、App 数据、照片、系统资源、文件夹本身都留着；记一条直接删除的记录")
    func resetsPosterDataOnly() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                caches: 30_000, diagnostics: 20_000, containers: 100_000, poster: 300_000, media: 200_000)
        let result = SimulatorCacheCleaner.resetPosterData([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                           mutator: POSIXFileSystemMutator(), now: Self.now)
        let fm = FileManager.default
        #expect(result.cleanedDevices == 1)
        #expect(result.skipped.isEmpty)
        #expect(result.freedSize >= 300_000)
        let store = folder.appendingPathComponent(SimulatorScanner.posterDataPath)
        #expect((try fm.contentsOfDirectory(atPath: store.path)).isEmpty, "壁纸数据清空，文件夹留着")
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/Library/Caches/com.apple.coresymbolicationd/blob").path), "缓存不归这个操作管")
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/var/db/diagnostics/Persist/blob").path))
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/Containers/Data/blob").path), "App 数据不能动")
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/Media/DCIM/100APPLE/blob").path), "照片和媒体不能动")
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/blob").path), "系统资源不能动")
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("device.plist").path))
        #expect(result.removed.count == 1)
        #expect(result.removed.allSatisfy { $0.isPermanent })
        #expect(result.removed.map(\.homeRelativePath) == [
            "Library/Developer/CoreSimulator/Devices/\(Self.ids[0])/" + SimulatorScanner.posterDataPath,
        ])
    }

    @Test("清缓存和日志不碰壁纸数据和照片")
    func clearCachesLeavesPosterAndMedia() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                caches: 30_000, poster: 300_000, media: 200_000)
        _ = SimulatorCacheCleaner.clear([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                        mutator: POSIXFileSystemMutator(), now: Self.now)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.posterFile).path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("data/Media/DCIM/100APPLE/blob").path))
    }

    @Test("重置壁纸数据：开着的、正在启动的设备、「模拟器」App 在运行时、残留、乱写的 UDID，一个字节都不删")
    func posterResetSkipsBootedAndRunning() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        let booted = try device(home.root, base, Self.ids[0], name: "Booted", state: 3, daysAgo: 0, poster: 10_000)
        let booting = try device(home.root, base, Self.ids[1], name: "Booting", state: 2, daysAgo: 0, poster: 10_000)
        let gone = try device(home.root, base, Self.ids[2], name: "Gone", daysAgo: 1, isDeleted: true, poster: 10_000)
        let idle = try device(home.root, base, Self.ids[3], name: "Idle", daysAgo: 1, poster: 10_000)

        let running = SimulatorCacheCleaner.resetPosterData([Self.ids[3]], home: home.root, isSimulatorAppRunning: { true },
                                                            mutator: POSIXFileSystemMutator())
        #expect(running.removed.isEmpty)
        #expect(running.skipped.map(\.reason) == [.simulatorAppRunning])
        #expect(FileManager.default.fileExists(atPath: idle.appendingPathComponent(Self.posterFile).path))

        let result = SimulatorCacheCleaner.resetPosterData([Self.ids[0], Self.ids[1], Self.ids[2], "bad; rm -rf ~"],
                                                           home: home.root, isSimulatorAppRunning: { false },
                                                           mutator: POSIXFileSystemMutator())
        #expect(result.removed.isEmpty)
        #expect(result.skipped.map(\.reason) == [.booted, .booted, .notEligible, .notEligible])
        for folder in [booted, booting, gone] {
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.posterFile).path))
        }
    }

    @Test("重置壁纸数据：不跟随符号链接——壁纸文件夹本身是链接就不碰；里面的链接只删链接")
    func posterResetNeverFollowsSymlinks() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        let outside = home.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(count: 1_000).write(to: outside.appendingPathComponent("precious"))

        // 设备 A：壁纸文件夹里有一个指向外面的链接。
        let a = try device(home.root, base, Self.ids[0], name: "A", daysAgo: 1, poster: 1_000)
        try FileManager.default.createSymbolicLink(
            at: a.appendingPathComponent(SimulatorScanner.posterDataPath + "/link"), withDestinationURL: outside)
        // 设备 B：壁纸文件夹本身就是指向外面的链接。
        let b = try device(home.root, base, Self.ids[1], name: "B", daysAgo: 1)
        try FileManager.default.createDirectory(at: b.appendingPathComponent("data/Library/Application Support"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: b.appendingPathComponent(SimulatorScanner.posterDataPath), withDestinationURL: outside)
        // 设备 C：上一级（Application Support）是指向外面的链接。
        let c = try device(home.root, base, Self.ids[2], name: "C", daysAgo: 1)
        try FileManager.default.createDirectory(at: c.appendingPathComponent("data/Library"), withIntermediateDirectories: true)
        let outsideSupport = home.root.appendingPathComponent("outside-support")
        try FileManager.default.createDirectory(
            at: outsideSupport.appendingPathComponent("PRBPosterExtensionDataStore"), withIntermediateDirectories: true)
        try Data(count: 1_000).write(to: outsideSupport.appendingPathComponent("PRBPosterExtensionDataStore/precious2"))
        try FileManager.default.createSymbolicLink(
            at: c.appendingPathComponent("data/Library/Application Support"), withDestinationURL: outsideSupport)

        let result = SimulatorCacheCleaner.resetPosterData(Array(Self.ids[0...2]), home: home.root,
                                                           isSimulatorAppRunning: { false }, mutator: POSIXFileSystemMutator())
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("precious").path))
        #expect(FileManager.default.fileExists(atPath: outsideSupport.appendingPathComponent("PRBPosterExtensionDataStore/precious2").path))
        #expect((try? FileInspection.fileType(at: a.appendingPathComponent(SimulatorScanner.posterDataPath + "/link"))) == nil, "链接本身删掉")
        #expect((try? FileInspection.fileType(at: b.appendingPathComponent(SimulatorScanner.posterDataPath))) == .symlink, "是链接的壁纸文件夹不碰")
        #expect(result.removed.count == 1, "只有设备 A 清了")
    }

    @Test("模型：重置壁纸数据后写记录、重新检查，壁纸数据归零，照片和缓存不变；不是建议项")
    @MainActor
    func modelResetsPosterData() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                   caches: 50_000, poster: 300_000, media: 200_000)
        let suite = "TidyMacTests.simulators.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                    logStore: DevCleanupLog(url: home.root.appendingPathComponent("log.json")),
                                    isSimulatorAppRunning: { false })
        await model.scan()
        let before = try #require(model.devices.first).breakdown
        #expect(before.posterData >= 300_000)
        #expect(model.suggestedIDs.isEmpty, "壁纸数据永远不是建议项")
        #expect(model.preselectedSize() == 0)
        #expect(model.clearableCacheSize < 100_000, "「清缓存和日志」可清的大小不含壁纸数据")

        await model.resetPosterData(udids: [Self.ids[0]])
        let after = try #require(model.devices.first).breakdown
        #expect(model.lastPosterResult?.devices == 1)
        #expect(model.lastCacheResult == nil)
        #expect(model.log.count == 1)
        #expect(after.posterData == 0)
        #expect(after.mediaLibrary == before.mediaLibrary)
        #expect(after.cachesAndLogs == before.cachesAndLogs)
    }

    @Test("模型：设备扫描后才开始启动，重置壁纸数据也不删（删之前重新读 device.plist）")
    @MainActor
    func posterResetRechecksState() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1, poster: 10_000)
        let suite = "TidyMacTests.simulators.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                    logStore: DevCleanupLog(url: home.root.appendingPathComponent("log.json")),
                                    isSimulatorAppRunning: { false })
        await model.scan()
        try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", state: 2, daysAgo: 0)
        await model.resetPosterData(udids: [Self.ids[0]])
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.posterFile).path))
        #expect(model.log.isEmpty)
    }

    @Test("重置壁纸数据的确认文案：说清楚壁纸恢复默认、不能撤销、App 数据和照片不动")
    func posterResetConfirmationText() {
        let action = SimulatorsView.PendingAction.resetPoster(ids: [Self.ids[0]], size: 1_000_000)
        let message = SimulatorsView.message(action)
        #expect(message.contains("默认"))
        #expect(message.contains("不能撤销"))
        #expect(message.contains("不经过废纸篓"))
        #expect(message.contains("App 数据和照片都不动"))
        #expect(SimulatorsView.title(action).contains("壁纸数据"))
    }

    // MARK: 已下载的系统资源（规则 7c）

    private static let mobileAssetFile = SimulatorScanner.mobileAssetsPath + "/AssetsV2/com_apple_MobileAsset_Voice/blob"

    @Test("清掉已下载的系统资源：删除整个 MobileAsset 文件夹（含 persisted、history、locks），其他数据不动，记一条直接删除的记录")
    func clearsMobileAssetsWholeDirectory() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                caches: 30_000, diagnostics: 20_000, containers: 100_000, poster: 300_000, media: 200_000,
                                mobileAssets: 400_000)
        let assetsDir = folder.appendingPathComponent(SimulatorScanner.mobileAssetsPath)
        for sub in ["persisted", "history", "locks", "staging"] {
            let dir = assetsDir.appendingPathComponent(sub)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(count: 100).write(to: dir.appendingPathComponent("state"))
        }
        let result = SimulatorCacheCleaner.clearMobileAssets([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                             mutator: POSIXFileSystemMutator(), now: Self.now)
        let fm = FileManager.default
        #expect(result.cleanedDevices == 1)
        #expect(result.skipped.isEmpty)
        #expect(result.freedSize >= 400_000)
        #expect((try? FileInspection.fileType(at: assetsDir)) == nil, "整个 MobileAsset 文件夹一起删掉")
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/Library/Caches/com.apple.coresymbolicationd/blob").path))
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/var/db/diagnostics/Persist/blob").path))
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/Containers/Data/blob").path))
        #expect(fm.fileExists(atPath: folder.appendingPathComponent(Self.posterFile).path))
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/Media/DCIM/100APPLE/blob").path))
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("data/blob").path))
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("device.plist").path))
        #expect(result.removed.count == 1)
        #expect(result.removed.allSatisfy { $0.isPermanent })
        #expect(result.removed.map(\.homeRelativePath) == [
            "Library/Developer/CoreSimulator/Devices/\(Self.ids[0])/" + SimulatorScanner.mobileAssetsPath,
        ])
    }

    @Test("清缓存和日志不碰已下载的系统资源")
    func clearCachesLeavesMobileAssets() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                caches: 30_000, mobileAssets: 400_000)
        _ = SimulatorCacheCleaner.clear([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                        mutator: POSIXFileSystemMutator(), now: Self.now)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.mobileAssetFile).path))
    }

    @Test("清掉已下载的系统资源：开着的、正在启动的设备、「模拟器」App 在运行时、残留、乱写的 UDID，一个字节都不删")
    func mobileAssetsSkipsBootedAndRunning() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        let booted = try device(home.root, base, Self.ids[0], name: "Booted", state: 3, daysAgo: 0, mobileAssets: 10_000)
        let booting = try device(home.root, base, Self.ids[1], name: "Booting", state: 2, daysAgo: 0, mobileAssets: 10_000)
        let gone = try device(home.root, base, Self.ids[2], name: "Gone", daysAgo: 1, isDeleted: true, mobileAssets: 10_000)
        let idle = try device(home.root, base, Self.ids[3], name: "Idle", daysAgo: 1, mobileAssets: 10_000)

        let running = SimulatorCacheCleaner.clearMobileAssets([Self.ids[3]], home: home.root, isSimulatorAppRunning: { true },
                                                              mutator: POSIXFileSystemMutator())
        #expect(running.removed.isEmpty)
        #expect(running.skipped.map(\.reason) == [.simulatorAppRunning])
        #expect(FileManager.default.fileExists(atPath: idle.appendingPathComponent(Self.mobileAssetFile).path))

        let result = SimulatorCacheCleaner.clearMobileAssets([Self.ids[0], Self.ids[1], Self.ids[2], "bad; rm -rf ~"],
                                                             home: home.root, isSimulatorAppRunning: { false },
                                                             mutator: POSIXFileSystemMutator())
        #expect(result.removed.isEmpty)
        #expect(result.skipped.map(\.reason) == [.booted, .booted, .notEligible, .notEligible])
        for folder in [booted, booting, gone] {
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.mobileAssetFile).path))
        }
    }

    @Test("清掉已下载的系统资源：不跟随符号链接——MobileAsset 或上一级是链接都不碰，里面的链接只删链接")
    func mobileAssetsNeverFollowsSymlinks() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        let outside = home.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(count: 1_000).write(to: outside.appendingPathComponent("precious"))

        // 设备 A：MobileAsset 里有一个指向外面的链接。
        let a = try device(home.root, base, Self.ids[0], name: "A", daysAgo: 1, mobileAssets: 1_000)
        try FileManager.default.createSymbolicLink(
            at: a.appendingPathComponent(SimulatorScanner.mobileAssetsPath + "/link"), withDestinationURL: outside)
        // 设备 B：MobileAsset 本身是指向外面的链接。
        let b = try device(home.root, base, Self.ids[1], name: "B", daysAgo: 1)
        try FileManager.default.createDirectory(at: b.appendingPathComponent("data/private/var"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: b.appendingPathComponent(SimulatorScanner.mobileAssetsPath), withDestinationURL: outside)
        // 设备 C：上一级（data/private/var）是指向外面的链接。
        let c = try device(home.root, base, Self.ids[2], name: "C", daysAgo: 1)
        try FileManager.default.createDirectory(at: c.appendingPathComponent("data/private"), withIntermediateDirectories: true)
        let outsideVar = home.root.appendingPathComponent("outside-var")
        try FileManager.default.createDirectory(at: outsideVar.appendingPathComponent("MobileAsset"), withIntermediateDirectories: true)
        try Data(count: 1_000).write(to: outsideVar.appendingPathComponent("MobileAsset/precious2"))
        try FileManager.default.createSymbolicLink(at: c.appendingPathComponent("data/private/var"), withDestinationURL: outsideVar)

        let result = SimulatorCacheCleaner.clearMobileAssets(Array(Self.ids[0...2]), home: home.root,
                                                             isSimulatorAppRunning: { false }, mutator: POSIXFileSystemMutator())
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("precious").path))
        #expect(FileManager.default.fileExists(atPath: outsideVar.appendingPathComponent("MobileAsset/precious2").path))
        #expect((try? FileInspection.fileType(at: a.appendingPathComponent(SimulatorScanner.mobileAssetsPath))) == nil)
        #expect((try? FileInspection.fileType(at: b.appendingPathComponent(SimulatorScanner.mobileAssetsPath))) == .symlink)
        #expect(result.removed.count == 1, "只有设备 A 清了")
    }

    @Test("清掉已下载的系统资源：删除失败时不记录、不算清掉")
    func mobileAssetsFailureIsNotReportedAsCleaned() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1, mobileAssets: 50_000)
        let result = SimulatorCacheCleaner.clearMobileAssets([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                             mutator: FailingMutator(failing: ["MobileAsset"]), now: Self.now)
        #expect(result.cleanedDevices == 0)
        #expect(result.removed.isEmpty)
        #expect(result.freedSize == 0)
        #expect(result.skipped.map(\.reason) == [.removalFailed])
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.mobileAssetFile).path))
    }

    @Test("模型：清掉已下载的系统资源后写记录、重新检查，归零且不影响缓存和照片；不是建议项")
    @MainActor
    func modelClearsMobileAssets() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                   caches: 50_000, poster: 200_000, media: 150_000, mobileAssets: 400_000)
        let suite = "TidyMacTests.simulators.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                    logStore: DevCleanupLog(url: home.root.appendingPathComponent("log.json")),
                                    isSimulatorAppRunning: { false })
        await model.scan()
        let before = try #require(model.devices.first).breakdown
        #expect(before.mobileAssets >= 400_000)
        #expect(model.suggestedIDs.isEmpty, "已下载的系统资源永远不是建议项")
        #expect(model.preselectedSize() == 0)
        #expect(model.clearableCacheSize < 100_000, "「清缓存和日志」可清的大小不含已下载的系统资源")

        await model.clearMobileAssets(udids: [Self.ids[0]])
        let after = try #require(model.devices.first).breakdown
        #expect(model.lastMobileAssetsResult?.devices == 1)
        #expect(model.lastCacheResult == nil)
        #expect(model.lastPosterResult == nil)
        #expect(model.log.count == 1)
        #expect(after.mobileAssets == 0)
        #expect(after.cachesAndLogs == before.cachesAndLogs)
        #expect(after.posterData == before.posterData)
        #expect(after.mediaLibrary == before.mediaLibrary)
    }

    @Test("已下载系统资源的确认文案：说清楚来自 Apple、需联网重新下载、不能撤销、App 数据和照片不动")
    func mobileAssetsConfirmationText() {
        let action = SimulatorsView.PendingAction.clearMobileAssets(ids: [Self.ids[0]], size: 1_000_000)
        let message = SimulatorsView.message(action)
        #expect(message.contains("Apple"))
        #expect(message.contains("联网"))
        #expect(message.contains("MobileAsset"))
        #expect(message.contains("不经过废纸篓"))
        #expect(message.contains("不能撤销"))
        #expect(message.contains("App 数据和照片都不动"))
        #expect(SimulatorsView.title(action).contains("已下载系统资源"))
    }

    @Test("模型：保留的设备不是建议项；清缓存后写记录并重新检查")
    @MainActor
    func modelKeepAndClear() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        try device(home.root, base, Self.ids[0], name: "iPhone new", daysAgo: 1, caches: 50_000)
        try device(home.root, base, Self.ids[1], name: "iPhone old", daysAgo: 9, caches: 50_000)
        let suite = "TidyMacTests.simulators.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                    logStore: DevCleanupLog(url: home.root.appendingPathComponent("log.json")),
                                    isSimulatorAppRunning: { false })
        await model.scan()
        #expect(model.suggestedIDs == [Self.ids[1]])
        #expect(model.preselectedSize() > 0)
        model.setKept(Self.ids[1], true)
        #expect(model.suggestedIDs.isEmpty)
        #expect(model.preselectedSize() == 0)
        #expect(SimulatorKeepList(defaults: defaults).load() == [Self.ids[1]])

        #expect(model.clearableCacheSize >= 100_000)
        await model.clearCaches(udids: [Self.ids[0], Self.ids[1]])
        #expect(model.lastCacheResult?.devices == 2)
        #expect(model.log.count == 2)
        #expect(model.devices.allSatisfy { $0.breakdown.cachesAndLogs == 0 })
    }

    @Test("模拟器：终端提示和自动重查机会保存在模型里，清空结果时一并清掉")
    @MainActor
    func terminalNoteAndRescanStatePersistAndClear() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let suite = "TidyMacTests.simulators.rescan.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                    logStore: DevCleanupLog(url: home.root.appendingPathComponent("log.json")),
                                    isSimulatorAppRunning: { false })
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

    @Test("模拟器：第一次返回重查保留终端提示，第二次用完机会重查后收起；手动重置后重查也收起")
    @MainActor
    func terminalNoteClearsAfterRescanStateDisarms() async throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let suite = "TidyMacTests.simulators.noteClear.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SimulatorsModel(access: FakeHomeAccess(home: home.root), defaults: defaults,
                                    logStore: DevCleanupLog(url: home.root.appendingPathComponent("log.json")),
                                    isSimulatorAppRunning: { false })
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

    // MARK: 终端脚本（规则 2、4、5、8、9）

    /// 假的 xcrun：记录被怎么调用，按 `cases` 回答。
    private func fakeXcrun(in dir: URL, cases: String) throws -> (bin: URL, log: String) {
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("calls.log").path
        let fake = """
        #!/bin/bash
        echo "$@" >> '\(log)'
        case "$*" in
        \(cases)
          *) exit 1 ;;
        esac
        """
        let url = bin.appendingPathComponent("xcrun")
        try fake.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return (bin, log)
    }

    /// 像「终端」那样运行：把 TerminalLauncher 生成的那一行命令交给 zsh。
    private func runInline(_ script: String, bin: URL, home: URL, input: String = "", extraPath: String = ":/usr/bin:/bin") throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", TerminalLauncher.inlineCommand(for: script)]
        process.environment = ["PATH": bin.path + extraPath, "HOME": home.path]
        let pipe = Pipe()
        let stdin = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = stdin
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output
    }

    @Test("删除（假的 xcrun）：选中的用 simctl delete；开着的跳过；残留只在 simctl 不认、没有 device.plist 或 isDeleted 时才删")
    func scriptRunsWithFakeXcrun() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let home = dir.root.appendingPathComponent("home")
        // 假的 xcrun：ids[1] 正开着；测试副本里有一个开着。
        let (bin, log) = try fakeXcrun(in: dir.root, cases: """
          "simctl help") exit 0 ;;
          "simctl list devices") echo "    Old (\(Self.ids[0])) (Shutdown)"; echo "    Busy (\(Self.ids[1])) (Booted)"; echo "    Starting (\(Self.ids[4])) (Booting)" ;;
          "simctl --set testing list devices") echo "-- iOS 27.0 --"; echo "    Clone 1 (\(Self.ids[3])) (Shutdown)"; echo "    Clone 2 (\(Self.ids[5])) (Shutting Down)" ;;
          simctl\\ delete\\ *) exit 0 ;;
        """)
        let base = SimulatorScanner.devicesPath
        let orphan = home.appendingPathComponent(base + "/" + Self.ids[2])
        try FileManager.default.createDirectory(at: orphan.appendingPathComponent("data"), withIntermediateDirectories: true)
        let ghost = try device(home, base, Self.ids[6], name: "Ghost", daysAgo: 1, isDeleted: true)
        // 扫描时以为是残留，但 device.plist 并没有写 isDeleted：不删。
        let alive = try device(home, base, Self.ids[7], name: "Alive", daysAgo: 1)

        let devices = [
            SimulatorDevice(udid: Self.ids[0], name: "Old", runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[1], name: "Busy", runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[2], name: "", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: true, size: 1),
            SimulatorDevice(udid: Self.ids[3], name: "Known booted", runtime: "", lastUsedAt: nil, isBooted: true, isOrphan: false, size: 1),
            SimulatorDevice(udid: "bad; rm -rf ~", name: "Evil", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[4], name: "Starting", runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[6], name: "Ghost", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: false, isDeleted: true, size: 1),
            SimulatorDevice(udid: Self.ids[7], name: "Alive", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: false, isDeleted: true, size: 1),
        ]
        let script = SimulatorCleanupScript.make(devices, includeTestClones: true, messages: .init(
            removed: "REMOVED", booted: "BOOTED", failed: "FAILED", clonesRemoved: "CLONES_REMOVED",
            clonesBusy: "CLONES_BUSY", noXcode: "NO_XCODE", done: "DONE"))
        #expect(!script.contains("Evil") && !script.contains("rm -rf ~"))
        #expect(!script.contains(Self.ids[3]))
        #expect(script.contains("'(Booted)'"), "删之前要核对开着的")
        #expect(script.contains("plutil -extract isDeleted"), "残留要核对 isDeleted")

        let output = try runInline(script, bin: bin, home: home)
        let calls = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        #expect(output.contains("Old (iOS 27.0): REMOVED"), "\(output)\n---\n\(calls)")
        #expect(output.contains("Busy (iOS 27.0): BOOTED"))
        #expect(output.contains("Starting (iOS 27.0): BOOTED"), "正在启动的也不删")
        #expect(output.contains("\(Self.ids[2]): REMOVED"))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(output.contains("Ghost (\(Self.ids[6])): REMOVED"))
        #expect(!FileManager.default.fileExists(atPath: ghost.path))
        #expect(output.contains("Alive (\(Self.ids[7])): FAILED"))
        #expect(FileManager.default.fileExists(atPath: alive.appendingPathComponent("device.plist").path))
        #expect(output.contains("CLONES_BUSY"))
        #expect(calls.contains("simctl delete \(Self.ids[0])"))
        #expect(!calls.contains("simctl delete \(Self.ids[1])"))
        #expect(!calls.contains("simctl delete \(Self.ids[4])"))
        #expect(!calls.contains("--set testing delete all"))
        #expect(output.contains("DONE"))
    }

    @Test("测试副本（假的 xcrun）：全部关着才 delete all；有一个正在启动或关机就不删（规则 4）")
    func testClonesScript() throws {
        for (status, expectDelete) in [("Shutdown", true), ("Booting", false), ("Shutting Down", false), ("Booted", false)] {
            let dir = try TestDirectory(); defer { dir.cleanup() }
            let (bin, log) = try fakeXcrun(in: dir.root, cases: """
              "simctl help") exit 0 ;;
              "simctl --set testing list devices") echo "== Devices =="; echo "-- iOS 27.0 --"; echo "    Clone 1 of iPhone (\(Self.ids[0])) (Shutdown)"; echo "    Clone 2 of iPhone (\(Self.ids[1])) (\(status))" ;;
              "simctl --set testing delete all") exit 0 ;;
            """)
            let script = SimulatorCleanupScript.make([], includeTestClones: true, messages: .init(
                removed: "R", booted: "B", failed: "F", clonesRemoved: "CLONES_REMOVED", clonesBusy: "CLONES_BUSY",
                noXcode: "NO_XCODE", done: "DONE"))
            let output = try runInline(script, bin: bin, home: dir.root)
            let calls = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            #expect(calls.contains("--set testing delete all") == expectDelete, "\(status)\n\(output)")
            #expect(output.contains(expectDelete ? "CLONES_REMOVED" : "CLONES_BUSY"), "\(status)\n\(output)")
        }
    }

    @Test("没有 Xcode 命令行工具：什么都不删")
    func noXcode() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let script = SimulatorCleanupScript.make([], includeTestClones: true, messages: .init(
            removed: "R", booted: "B", failed: "F", clonesRemoved: "C", clonesBusy: "CB", noXcode: "NO_XCODE", done: "DONE"))
        // PATH 里没有 xcrun（不能让真的 xcrun 跑起来）。
        let output = try runInline(script, bin: dir.root, home: dir.root, extraPath: "")
        #expect(output.contains("NO_XCODE"))
        #expect(!output.contains("DONE"))
    }

    @Test("抹掉内容（假的 xcrun）：只抹关着的；开着的、模拟器服务不认的跳过；残留和开着的不进脚本（规则 8）")
    func eraseScript() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (bin, log) = try fakeXcrun(in: dir.root, cases: """
          "simctl help") exit 0 ;;
          "simctl list devices") echo "    Idle (\(Self.ids[0])) (Shutdown)"; echo "    Busy (\(Self.ids[1])) (Booted)"; echo "    Starting (\(Self.ids[4])) (Booting)" ;;
          simctl\\ erase\\ *) exit 0 ;;
        """)
        let devices = [
            SimulatorDevice(udid: Self.ids[0], name: "Idle", runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[1], name: "Busy", runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[2], name: "Missing", runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[3], name: "Known booted", runtime: "", lastUsedAt: nil, isBooted: true, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[4], name: "Starting", runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[5], name: "", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: true, size: 1),
        ]
        let script = SimulatorCleanupScript.makeErase(devices, messages: .init(
            erased: "ERASED", booted: "BOOTED", missing: "MISSING", failed: "FAILED", noXcode: "NO_XCODE", done: "DONE"))
        #expect(script.contains("'(Booted)'"), "抹掉前要核对开着的")
        #expect(!script.contains(Self.ids[3]))
        #expect(!script.contains(Self.ids[5]))
        #expect(!script.contains("simctl delete"))

        let output = try runInline(script, bin: bin, home: dir.root)
        let calls = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        #expect(output.contains("Idle (iOS 27.0): ERASED"), "\(output)\n---\n\(calls)")
        #expect(output.contains("Busy (iOS 27.0): BOOTED"))
        #expect(output.contains("Starting (iOS 27.0): BOOTED"))
        #expect(output.contains("Missing (iOS 27.0): MISSING"))
        #expect(calls.contains("simctl erase \(Self.ids[0])"))
        #expect(!calls.contains("simctl erase \(Self.ids[1])"))
        #expect(!calls.contains("simctl erase \(Self.ids[4])"))
        #expect(!calls.contains("simctl erase \(Self.ids[2])"))
        #expect(output.contains("DONE"))
    }

    private static let runtimeMessages = SimulatorRuntimeScript.Messages(
        intro: "INTRO", ask: "ASK \(SimulatorRuntimeScript.labelToken) \(SimulatorRuntimeScript.sizeToken)",
        deleted: "DELETED", kept: "KEPT", inUse: "IN_USE", currentSDK: "SDK", failed: "FAILED", none: "NONE",
        noXcode: "NO_XCODE", noJQ: "NO_JQ", done: "DONE")

    private static let runtimesJSON = """
    {
      "11111111-0000-0000-0000-000000000001": {"identifier": "11111111-0000-0000-0000-000000000001", "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-0", "version": "27.0", "sizeBytes": 8067000161, "platformIdentifier": "com.apple.platform.iphonesimulator", "deletable": true},
      "11111111-0000-0000-0000-000000000002": {"identifier": "11111111-0000-0000-0000-000000000002", "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-5", "version": "26.5", "sizeBytes": 8494282293, "platformIdentifier": "com.apple.platform.iphonesimulator", "deletable": true},
      "11111111-0000-0000-0000-000000000003": {"identifier": "11111111-0000-0000-0000-000000000003", "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.watchOS-26-5", "version": "26.5", "sizeBytes": 3935033546, "platformIdentifier": "com.apple.platform.watchsimulator", "deletable": true},
      "11111111-0000-0000-0000-000000000004": {"identifier": "11111111-0000-0000-0000-000000000004", "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-1", "version": "27.1", "sizeBytes": 7874596193, "platformIdentifier": "com.apple.platform.iphonesimulator", "deletable": true},
      "11111111-0000-0000-0000-000000000005": {"identifier": "11111111-0000-0000-0000-000000000005", "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.tvOS-26-0", "version": "26.0", "sizeBytes": 3000000000, "platformIdentifier": "com.apple.platform.appletvsimulator", "deletable": false},
      "11111111-0000-0000-0000-000000000006": {"identifier": "11111111-0000-0000-0000-000000000006", "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.xrOS-26-0", "version": "26.0", "sizeBytes": 9000000000, "platformIdentifier": "com.apple.platform.xrsimulator", "deletable": true}
    }
    """

    /// 设备列表：iOS 27.0 有设备；第二次起（删之前再核对）xrOS 26.0 也有设备了。
    private func runtimeFake(in dir: URL, devicesFails: Bool = false) throws -> (bin: URL, log: String) {
        let runtimes = dir.appendingPathComponent("runtimes.json")
        try Self.runtimesJSON.write(to: runtimes, atomically: true, encoding: .utf8)
        let first = dir.appendingPathComponent("devices1.json")
        let later = dir.appendingPathComponent("devices2.json")
        try #"{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-0": [{"udid": "X", "state": "Shutdown"}], "com.apple.CoreSimulator.SimRuntime.iOS-26-5": []}}"#
            .write(to: first, atomically: true, encoding: .utf8)
        try #"{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-0": [{"udid": "X"}], "com.apple.CoreSimulator.SimRuntime.xrOS-26-0": [{"udid": "Y"}]}}"#
            .write(to: later, atomically: true, encoding: .utf8)
        let counter = dir.appendingPathComponent("count").path
        let devicesCase = devicesFails
            ? #""simctl list devices -j") exit 1 ;;"#
            : """
              "simctl list devices -j") n=$(cat '\(counter)' 2>/dev/null || echo 0); echo $((n+1)) > '\(counter)'; if [ "$n" = 0 ]; then cat '\(first.path)'; else cat '\(later.path)'; fi ;;
            """
        return try fakeXcrun(in: dir, cases: """
          "simctl help") exit 0 ;;
          \(devicesCase)
          "simctl runtime list -j") cat '\(runtimes.path)' ;;
          "--sdk iphonesimulator --show-sdk-version") echo 27.1 ;;
          simctl\\ runtime\\ delete\\ *) exit 0 ;;
        """)
    }

    @Test("系统版本（假的 xcrun）：只问没设备在用、不是当前 SDK 的；默认不删，回答 y 才删；删前再核对（规则 9）")
    func runtimeScript() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (bin, log) = try runtimeFake(in: dir.root)
        let script = SimulatorRuntimeScript.make(messages: Self.runtimeMessages)
        #expect(script.contains("[y/N]"))
        #expect(!script.contains("download"), "Tidy Mac 不下载任何东西")
        // 问的顺序：iOS 26.5、watchOS 26.5、xrOS 26.0。回答：y、（回车）、y。
        let output = try runInline(script, bin: bin, home: dir.root, input: "y\n\ny\n")
        let calls = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        #expect(output.contains("INTRO"), "\(output)\n---\n\(calls)")
        #expect(output.contains("ASK iOS 26.5 8.5 GB [y/N]"))
        #expect(output.contains("iOS 26.5: DELETED"))
        #expect(output.contains("watchOS 26.5: KEPT"))
        #expect(output.contains("iOS 27.1: SDK"))
        #expect(output.contains("xrOS 26.0: IN_USE"), "\(output)\n---\n\(calls)")
        #expect(!output.contains("iOS 27.0"), "有设备在用的不列出")
        #expect(!output.contains("tvOS"), "不能删的不列出")
        #expect(calls.contains("simctl runtime delete 11111111-0000-0000-0000-000000000002"))
        #expect(!calls.contains("runtime delete 11111111-0000-0000-0000-000000000001"))
        #expect(!calls.contains("runtime delete 11111111-0000-0000-0000-000000000003"))
        #expect(!calls.contains("runtime delete 11111111-0000-0000-0000-000000000004"))
        #expect(!calls.contains("runtime delete 11111111-0000-0000-0000-000000000006"))
        #expect(output.contains("DONE"))
    }

    @Test("系统版本：没有输入（直接结束）就一个都不删；读不出设备列表就整个停下")
    func runtimeScriptDefaultsToNo() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (bin, log) = try runtimeFake(in: dir.root)
        let output = try runInline(SimulatorRuntimeScript.make(messages: Self.runtimeMessages), bin: bin, home: dir.root)
        let calls = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        #expect(output.contains("iOS 26.5: KEPT"), "\(output)")
        #expect(!calls.contains("runtime delete"))

        let failing = try TestDirectory(); defer { failing.cleanup() }
        let (bin2, log2) = try runtimeFake(in: failing.root, devicesFails: true)
        let output2 = try runInline(SimulatorRuntimeScript.make(messages: Self.runtimeMessages), bin: bin2, home: failing.root, input: "y\ny\ny\n")
        let calls2 = (try? String(contentsOfFile: log2, encoding: .utf8)) ?? ""
        #expect(output2.contains("FAILED"), "\(output2)")
        #expect(!calls2.contains("runtime delete"))
        #expect(!output2.contains("DONE"))
    }

    @Test("系统版本：没有 jq 就什么都不删")
    func runtimeScriptWithoutJQ() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let (bin, log) = try runtimeFake(in: dir.root)
        // PATH 里只有假的 xcrun：找不到 jq。
        let output = try runInline(SimulatorRuntimeScript.make(messages: Self.runtimeMessages), bin: bin, home: dir.root,
                                   input: "y\ny\ny\n", extraPath: "")
        let calls = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        #expect(output.contains("NO_JQ"), "\(output)")
        #expect(!calls.contains("runtime delete"))
    }

    @Test("一次遍历量出整体和各块：和单独量每块一致，不是真文件夹的块算 0，同名但层级不对的不算")
    func allocatedSizesMatchesSeparateWalks() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                bytes: 40_000, caches: 30_000, diagnostics: 20_000, containers: 10_000)
        // 别处同名的路径不能算进「data/Containers」「data/Media」。
        let decoy = folder.appendingPathComponent("other/data/Containers")
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        try Data(count: 50_000).write(to: decoy.appendingPathComponent("blob"))
        // data/Media 是普通文件、不是文件夹：算 0。
        try Data(count: 60_000).write(to: folder.appendingPathComponent("data/Media"))
        // data/var/db/diagnostics 里的硬链接只算一次。
        let diagnostics = folder.appendingPathComponent("data/var/db/diagnostics/Persist")
        try FileManager.default.linkItem(at: diagnostics.appendingPathComponent("blob"),
                                         to: diagnostics.appendingPathComponent("blob-link"))

        let prefixes = SimulatorScanner.breakdownPaths
        let combined = DevCacheScanner.allocatedSizes(folder, prefixes: prefixes, isCancelled: { false })
        #expect(combined.total == DevCacheScanner.allocatedSize(folder))
        for (prefix, size) in zip(prefixes, combined.perPrefix) {
            let url = folder.appendingPathComponent(prefix, isDirectory: true)
            let separate = DevCacheScanner.isRealDirectoryPath(url, under: folder) ? DevCacheScanner.allocatedSize(url) : 0
            #expect(size == separate, "\(prefix)：\(size) 对 \(separate)")
        }
        #expect(combined.perPrefix[3] == 0, "data/Media 是普通文件，不算照片库")
        #expect(combined.perPrefix[2] >= 10_000 && combined.perPrefix[2] < 50_000, "other/data/Containers 不能算进来")
        #expect(DevCacheScanner.allocatedSizes(folder, prefixes: [], isCancelled: { false }).perPrefix.isEmpty)
    }

    @Test("allocatedSizes：遍历期间在当前线程关闭占位项自动下载，结束后恢复原策略")
    func allocatedSizesDisablesDatalessMaterializationDuringWalk() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try Data(repeating: 1, count: 4_096).write(to: dir.url("sample.bin"))

        let original = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        defer {
            if original >= 0 {
                _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, original)
            }
        }
        #expect(setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_ON) == 0)

        var observed: [Int32] = []
        _ = DevCacheScanner.allocatedSizes(dir.root, prefixes: [], isCancelled: {
            observed.append(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD))
            return false
        })
        let after = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)

        #expect(!observed.isEmpty)
        #expect(observed.allSatisfy { $0 == IOPOL_MATERIALIZE_DATALESS_FILES_OFF })
        #expect(after == IOPOL_MATERIALIZE_DATALESS_FILES_ON)
    }

    @Test("清缓存、重置壁纸、清系统资源：量大小期间设备变成已开机或模拟器 App 启动，跳过删除")
    func rechecksBootStateAfterSizing() throws {
        enum Action: CaseIterable { case caches, poster, assets }
        for action in Action.allCases {
            let home = try TestDirectory(); defer { home.cleanup() }
            let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1,
                                    caches: 20_000, poster: 20_000, mobileAssets: 20_000)
            let sizer: @Sendable (URL) -> Int64 = { url in
                // 模拟量大小期间设备被 xcodebuild 启动了。
                try? self.device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", state: 3, daysAgo: 0)
                return DevCacheScanner.allocatedSize(url)
            }
            let result: SimulatorCacheCleaner.Result
            switch action {
            case .caches:
                result = SimulatorCacheCleaner.clear([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                     mutator: POSIXFileSystemMutator(), now: Self.now, sizer: sizer)
            case .poster:
                result = SimulatorCacheCleaner.resetPosterData([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                               mutator: POSIXFileSystemMutator(), now: Self.now, sizer: sizer)
            case .assets:
                result = SimulatorCacheCleaner.clearMobileAssets([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                                 mutator: POSIXFileSystemMutator(), now: Self.now, sizer: sizer)
            }
            #expect(result.removed.isEmpty, "\(action)")
            #expect(result.cleanedDevices == 0, "\(action)")
            #expect(result.skipped.map(\.reason) == [.booted], "\(action)")
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("data/Library/Caches/com.apple.coresymbolicationd/blob").path))
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.posterFile).path))
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(SimulatorScanner.mobileAssetsPath).path))
        }
    }

    @Test("清缓存：子文件夹里先删掉一部分再报错，也要按实际腾出写记录并标没删干净")
    func singleTopLevelPartialFailureLogsIncomplete() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1)
        let sub = folder.appendingPathComponent("data/Library/Caches/single-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 5, count: 200_000).write(to: sub.appendingPathComponent("drop.bin"))
        try Data(repeating: 7, count: 100_000).write(to: sub.appendingPathComponent("keep.bin"))

        struct PartialSubdirMutator: FileSystemMutating {
            let base = POSIXFileSystemMutator()
            func moveWithoutOverwrite(from: URL, to: URL) throws { try base.moveWithoutOverwrite(from: from, to: to) }
            func moveToTrash(_ url: URL) throws -> URL { try base.moveToTrash(url) }
            func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
            func removePermanently(_ url: URL) throws {
                try FileManager.default.removeItem(at: url.appendingPathComponent("drop.bin"))
                throw POSIXError(.EACCES)
            }
        }

        let result = SimulatorCacheCleaner.clear([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                 mutator: PartialSubdirMutator(), now: Self.now)
        #expect(result.cleanedDevices == 1)
        let entry = try #require(result.removed.first)
        #expect(entry.isComplete == false)
        #expect(entry.size >= 200_000 && entry.size < 300_000, "\(entry.size)")
        #expect(result.skipped.map(\.reason) == [.removalFailed])
        #expect(!FileManager.default.fileExists(atPath: sub.appendingPathComponent("drop.bin").path))
        #expect(FileManager.default.fileExists(atPath: sub.appendingPathComponent("keep.bin").path))
    }

    @Test("清缓存：文件夹存在但列不出来时算失败，进 failed 计数")
    func unreadableCacheDirectoryCountsAsFailed() throws {
        guard geteuid() != 0 else { return }
        let home = try TestDirectory(); defer { home.cleanup() }
        let folder = try device(home.root, SimulatorScanner.devicesPath, Self.ids[0], name: "iPhone", daysAgo: 1, caches: 20_000)
        let caches = folder.appendingPathComponent("data/Library/Caches", isDirectory: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: caches.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: caches.path) }

        let result = SimulatorCacheCleaner.clear([Self.ids[0]], home: home.root, isSimulatorAppRunning: { false },
                                                 mutator: POSIXFileSystemMutator(), now: Self.now)
        #expect(result.cleanedDevices == 0)
        #expect(result.removed.isEmpty)
        #expect(result.skipped.map(\.reason) == [.removalFailed])
    }
}
