import Foundation
import Testing
@testable import TidyMac

@Suite("模拟器：查找与清理脚本")
struct SimulatorCleanupTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let ids = (0..<6).map { String(format: "0000000%d-AAAA-BBBB-CCCC-DDDDDDDDDDDD", $0) }

    private func device(_ home: URL, _ base: String, _ udid: String, name: String?, state: Int = 1,
                        daysAgo: Double? = nil, bytes: Int = 4_000) throws {
        let folder = home.appendingPathComponent(base + "/" + udid)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("data"), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: folder.appendingPathComponent("data/blob"))
        guard let name else { return }
        var info: [String: Any] = ["name": name, "runtime": "com.apple.CoreSimulator.SimRuntime.iOS-27-0", "state": state, "UDID": udid]
        if let daysAgo { info["lastUsedAt"] = Self.now.addingTimeInterval(-daysAgo * 86_400) }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try data.write(to: folder.appendingPathComponent("device.plist"))
    }

    @Test("系统版本名")
    func runtimeNames() {
        #expect(SimulatorScanner.runtimeName("com.apple.CoreSimulator.SimRuntime.iOS-27-0") == "iOS 27.0")
        #expect(SimulatorScanner.runtimeName("com.apple.CoreSimulator.SimRuntime.watchOS-26-5") == "watchOS 26.5")
        #expect(SimulatorScanner.isUDID(Self.ids[0]))
        #expect(!SimulatorScanner.isUDID("x; rm -rf ~"))
        #expect(!SimulatorScanner.isUDID(".DS_Store"))
    }

    @Test("读设备：名字、上次使用、开着的；两周没用的默认勾，开着的、从没用过的不勾；残留文件夹单独标出")
    func scansDevices() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.devicesPath
        try device(home.root, base, Self.ids[0], name: "Old iPhone", daysAgo: 40)
        try device(home.root, base, Self.ids[1], name: "Recent iPhone", daysAgo: 2)
        try device(home.root, base, Self.ids[2], name: "Running iPhone", state: 3, daysAgo: 60)
        try device(home.root, base, Self.ids[3], name: "Never Used")
        try device(home.root, base, Self.ids[4], name: nil)
        try FileManager.default.createDirectory(at: home.root.appendingPathComponent(base + "/not-a-udid"), withIntermediateDirectories: true)

        let found = SimulatorScanner().scan(home: home.root)
        let byID = Dictionary(uniqueKeysWithValues: found.map { ($0.udid, $0) })
        #expect(found.count == 5)
        #expect(byID[Self.ids[0]]?.name == "Old iPhone")
        #expect(byID[Self.ids[0]]?.runtime == "iOS 27.0")
        #expect(byID[Self.ids[0]]?.isPreselected(now: Self.now) == true)
        #expect(byID[Self.ids[1]]?.isPreselected(now: Self.now) == false)
        #expect(byID[Self.ids[2]]?.isBooted == true)
        #expect(byID[Self.ids[2]]?.isPreselected(now: Self.now) == false)
        #expect(byID[Self.ids[3]]?.lastUsedAt == nil)
        #expect(byID[Self.ids[3]]?.isPreselected(now: Self.now) == false)
        #expect(byID[Self.ids[4]]?.isOrphan == true)
        #expect(byID[Self.ids[4]]?.isPreselected(now: Self.now) == true)
    }

    @Test("测试副本：个数、大小、有没有开着的")
    func testClones() throws {
        let home = try TestDirectory(); defer { home.cleanup() }
        let base = SimulatorScanner.testClonesPath
        try device(home.root, base, Self.ids[0], name: "Clone 1", daysAgo: 1)
        try device(home.root, base, Self.ids[1], name: "Clone 2", daysAgo: 1)
        var clones = SimulatorScanner().testClones(home: home.root)
        #expect(clones.count == 2)
        #expect(clones.size > 0)
        #expect(!clones.anyBooted)
        try device(home.root, base, Self.ids[2], name: "Clone 3", state: 3, daysAgo: 0)
        clones = SimulatorScanner().testClones(home: home.root)
        #expect(clones.anyBooted)
    }

    /// 用一个假的 xcrun 真的跑一遍脚本：记录它被怎么调用。
    @Test("真的跑一遍（假的 xcrun）：选中的用 simctl delete 删；开着的跳过；残留文件夹直接删；测试副本有在跑的不删")
    func scriptRunsWithFakeXcrun() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let home = dir.root.appendingPathComponent("home")
        let bin = dir.root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = dir.root.appendingPathComponent("calls.log").path
        // 假的 xcrun：ids[1] 正开着；测试副本里有一个开着。
        let fake = """
        #!/bin/bash
        echo "$@" >> '\(log)'
        case "$*" in
          "simctl help") exit 0 ;;
          "simctl list devices") echo "    Old (\(Self.ids[0])) (Shutdown)"; echo "    Busy (\(Self.ids[1])) (Booted)" ;;
          "simctl --set testing list devices") echo "    Clone (\(Self.ids[5])) (Booted)" ;;
          simctl\\ delete\\ *) exit 0 ;;
        esac
        """
        let fakeURL = bin.appendingPathComponent("xcrun")
        try fake.write(to: fakeURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeURL.path)
        let orphan = home.appendingPathComponent(SimulatorScanner.devicesPath + "/" + Self.ids[2])
        try FileManager.default.createDirectory(at: orphan.appendingPathComponent("data"), withIntermediateDirectories: true)

        let devices = [
            SimulatorDevice(udid: Self.ids[0], name: "Old", runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[1], name: "Busy", runtime: "iOS 27.0", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
            SimulatorDevice(udid: Self.ids[2], name: "", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: true, size: 1),
            SimulatorDevice(udid: Self.ids[3], name: "Known booted", runtime: "", lastUsedAt: nil, isBooted: true, isOrphan: false, size: 1),
            SimulatorDevice(udid: "bad; rm -rf ~", name: "Evil", runtime: "", lastUsedAt: nil, isBooted: false, isOrphan: false, size: 1),
        ]
        let script = SimulatorCleanupScript.make(devices, includeTestClones: true, messages: .init(
            removed: "REMOVED", booted: "BOOTED", failed: "FAILED", clonesRemoved: "CLONES_REMOVED",
            clonesBusy: "CLONES_BUSY", noXcode: "NO_XCODE", done: "DONE"))
        #expect(!script.contains("Evil") && !script.contains("rm -rf ~"))
        #expect(!script.contains(Self.ids[3]))
        let scriptURL = dir.root.appendingPathComponent("sim.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [scriptURL.path]
        process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "HOME": home.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let calls = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""

        #expect(output.contains("Old (iOS 27.0): REMOVED"), "\(output)\n---\n\(calls)")
        #expect(output.contains("Busy (iOS 27.0): BOOTED"))
        #expect(output.contains("\(Self.ids[2]): REMOVED"))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(output.contains("CLONES_BUSY"))
        #expect(calls.contains("simctl delete \(Self.ids[0])"))
        #expect(!calls.contains("simctl delete \(Self.ids[1])"))
        #expect(!calls.contains("--set testing delete all"))
        #expect(output.contains("DONE"))
    }

    @Test("没有 Xcode 命令行工具：什么都不删")
    func noXcode() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let script = SimulatorCleanupScript.make([], includeTestClones: true, messages: .init(
            removed: "R", booted: "B", failed: "F", clonesRemoved: "C", clonesBusy: "CB", noXcode: "NO_XCODE", done: "DONE"))
        let url = dir.root.appendingPathComponent("s.sh")
        try script.write(to: url, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [url.path]
        process.environment = ["PATH": dir.root.path, "HOME": dir.root.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(output.contains("NO_XCODE"))
        #expect(!output.contains("DONE"))
    }
}
