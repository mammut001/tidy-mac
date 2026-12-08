import Foundation

// 「模拟器」清理：Xcode 的模拟器设备，以及跑测试时复制出来的设备副本。
//
// 规矩（见 SimulatorCleanupTests）：
// 1. 设备从 ~/Library/Developer/CoreSimulator/Devices/<UDID>/device.plist 读：名字、系统版本、上次使用、是否开着。
//    没有 device.plist 的文件夹是残留（模拟器服务已经不认它了）。
// 2. Tidy Mac 不直接删模拟器：删除交给「终端」里的 `xcrun simctl delete <UDID>`（Apple 的官方做法，
//    模拟器服务会同步更新自己的登记）。脚本删之前再核对：开着的不删。
// 3. 开着的设备不能选；两周没用过的算建议项；从没用过的不算建议项（不占地方，删了只会从 Xcode 的设备列表里消失）。
// 4. 测试副本（~/Library/Developer/XCTestDevices）是 Xcode 跑测试时自动复制的，下次跑测试会重新创建：
//    用 `xcrun simctl --set testing delete all` 一次删掉；有副本开着（测试正在跑）就不删。
// 5. UDID 只接受标准格式，脚本里不会出现任何别的字符串。

struct SimulatorDevice: Identifiable, Sendable, Equatable {
    var id: String { udid }
    let udid: String
    let name: String
    /// 「iOS 27.0」；读不出时为空。
    let runtime: String
    let lastUsedAt: Date?
    let isBooted: Bool
    /// 没有 device.plist：模拟器服务已经不认它，只剩文件夹。
    let isOrphan: Bool
    let size: Int64

    func isStale(now: Date) -> Bool {
        guard !isBooted, let lastUsedAt else { return false }
        return now.timeIntervalSince(lastUsedAt) >= SimulatorScanner.staleAge
    }

    /// 建议项：两周没用过的，或残留文件夹。
    func isPreselected(now: Date) -> Bool {
        !isBooted && size > 0 && (isOrphan || isStale(now: now))
    }
}

struct SimulatorTestClones: Sendable, Equatable {
    var count: Int
    var size: Int64
    /// 有副本开着：测试可能正在跑。
    var anyBooted: Bool

    static let empty = SimulatorTestClones(count: 0, size: 0, anyBooted: false)
}

struct SimulatorScanner: Sendable {
    static let staleAge: TimeInterval = 14 * 86_400
    /// device.plist 里「开着」的状态值。
    static let bootedState = 3

    var sizer: @Sendable (URL) -> Int64 = DevCacheScanner.allocatedSize

    // l10n:data-begin
    static let devicesPath = "Library/Developer/CoreSimulator/Devices"
    static let testClonesPath = "Library/Developer/XCTestDevices"
    // l10n:data-end

    static func isUDID(_ text: String) -> Bool {
        text.range(of: "^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$",
                   options: .regularExpression) != nil
    }

    /// 「com.apple.CoreSimulator.SimRuntime.iOS-27-0」→「iOS 27.0」。
    static func runtimeName(_ identifier: String) -> String {
        guard let last = identifier.split(separator: ".").last else { return "" }
        let parts = last.split(separator: "-")
        guard let platform = parts.first else { return "" }
        let version = parts.dropFirst().joined(separator: ".")
        return version.isEmpty ? String(platform) : "\(platform) \(version)"
    }

    private static func plist(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// 某个设备文件夹的信息（不算大小）。
    static func device(at folder: URL, size: Int64) -> SimulatorDevice? {
        let udid = folder.lastPathComponent
        guard isUDID(udid) else { return nil }
        guard let info = plist(folder.appendingPathComponent("device.plist")) else {
            return SimulatorDevice(udid: udid, name: "", runtime: "", lastUsedAt: nil, isBooted: false,
                                   isOrphan: true, size: size)
        }
        return SimulatorDevice(
            udid: udid,
            name: info["name"] as? String ?? "",
            runtime: runtimeName(info["runtime"] as? String ?? ""),
            lastUsedAt: info["lastUsedAt"] as? Date,
            isBooted: (info["state"] as? Int) == bootedState,
            isOrphan: false,
            size: size
        )
    }

    func scan(home: URL, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [SimulatorDevice] {
        let base = home.appendingPathComponent(Self.devicesPath, isDirectory: true)
        guard DevCacheScanner.isRealDirectoryPath(base, under: home) else { return [] }
        let folders = DevCacheScanner.childDirectories(of: base).filter { Self.isUDID($0.lastPathComponent) }
        let box = SimulatorBox(count: folders.count)
        let sizer = sizer
        DispatchQueue.concurrentPerform(iterations: folders.count) { index in
            guard !isCancelled() else { return }
            if let device = Self.device(at: folders[index], size: sizer(folders[index])) { box.set(index, device) }
        }
        return box.values.compactMap { $0 }
            .filter { !$0.isOrphan || $0.size > 0 }
            .sorted { $0.size > $1.size }
    }

    func testClones(home: URL, isCancelled: @escaping @Sendable () -> Bool = { false }) -> SimulatorTestClones {
        let base = home.appendingPathComponent(Self.testClonesPath, isDirectory: true)
        guard DevCacheScanner.isRealDirectoryPath(base, under: home) else { return .empty }
        let folders = DevCacheScanner.childDirectories(of: base).filter { Self.isUDID($0.lastPathComponent) }
        let box = SimulatorBox(count: folders.count)
        let sizer = sizer
        DispatchQueue.concurrentPerform(iterations: folders.count) { index in
            guard !isCancelled() else { return }
            if let device = Self.device(at: folders[index], size: sizer(folders[index])) { box.set(index, device) }
        }
        let clones = box.values.compactMap { $0 }
        return SimulatorTestClones(count: clones.count, size: clones.reduce(0) { $0 + $1.size },
                                   anyBooted: clones.contains(where: \.isBooted))
    }
}

private final class SimulatorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SimulatorDevice?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: SimulatorDevice) { lock.withLock { storage[index] = value } }
    var values: [SimulatorDevice?] { lock.withLock { storage } }
}

/// 生成在「终端」里运行的模拟器清理脚本（规则 2、4、5）。
enum SimulatorCleanupScript {
    struct Messages {
        var removed: String
        var booted: String
        var failed: String
        var clonesRemoved: String
        var clonesBusy: String
        var noXcode: String
        var done: String

        static var localized: Messages {
            Messages(
                removed: String(localized: "已删除"),
                booted: String(localized: "跳过：正开着"),
                failed: String(localized: "没能删除"),
                clonesRemoved: String(localized: "已删除全部测试用的设备副本"),
                clonesBusy: String(localized: "跳过测试副本：有测试正在跑"),
                noXcode: String(localized: "没找到 Xcode 的命令行工具（xcrun simctl），什么都没删。"),
                done: String(localized: "完成。回到 Tidy Mac 会自动重新检查。")
            )
        }
    }

    static func make(_ devices: [SimulatorDevice], includeTestClones: Bool, messages: Messages = .localized) -> String {
        let quote = WorktreeCleanupScript.quote
        var lines = [
            "#!/bin/bash",
            "set -u",
            "M_REMOVED=\(quote(messages.removed))",
            "M_BOOTED=\(quote(messages.booted))",
            "M_FAILED=\(quote(messages.failed))",
            "if ! xcrun simctl help >/dev/null 2>&1; then echo \(quote(messages.noXcode)); exit 1; fi",
            "DEVICES=\"$HOME/\(SimulatorScanner.devicesPath)\"",
            "tidy_delete() {",
            "  local udid=\"$1\" name=\"$2\" orphan=\"$3\"",
            "  if [ \"$orphan\" = 1 ]; then",
            // 残留：模拟器服务不认它、也没有 device.plist，才删文件夹。
            "    if xcrun simctl list devices 2>/dev/null | grep -q \"$udid\" || [ -e \"$DEVICES/$udid/device.plist\" ]; then echo \"– $name: $M_FAILED\"; return; fi",
            "    if [ -d \"$DEVICES/$udid\" ] && [ ! -L \"$DEVICES/$udid\" ] && rm -rf \"$DEVICES/$udid\"; then echo \"✓ $name: $M_REMOVED\"; else echo \"– $name: $M_FAILED\"; fi",
            "    return",
            "  fi",
            "  if xcrun simctl list devices 2>/dev/null | grep -F \"($udid)\" | grep -q '(Booted)'; then echo \"– $name: $M_BOOTED\"; return; fi",
            "  if xcrun simctl delete \"$udid\" 2>/dev/null; then echo \"✓ $name: $M_REMOVED\"; else echo \"– $name: $M_FAILED\"; fi",
            "}",
        ]
        for device in devices where SimulatorScanner.isUDID(device.udid) && !device.isBooted {
            let label = device.isOrphan ? device.udid : "\(device.name) (\(device.runtime))"
            lines.append("tidy_delete \(device.udid) \(quote(label)) \(device.isOrphan ? 1 : 0)")
        }
        if includeTestClones {
            lines.append("if xcrun simctl --set testing list devices 2>/dev/null | grep -q '(Booted)'; then echo \(quote("– " + messages.clonesBusy))")
            lines.append("elif xcrun simctl --set testing delete all; then echo \(quote("✓ " + messages.clonesRemoved))")
            lines.append("else echo \(quote("– " + messages.failed)); fi")
        }
        lines.append("echo")
        lines.append("echo \(quote(messages.done))")
        return lines.joined(separator: "\n") + "\n"
    }
}
