import AppKit
import Foundation

// 「模拟器」清理：Xcode 的模拟器设备、跑测试时复制出来的设备副本、模拟器系统版本。
//
// 规矩（见 SimulatorCleanupTests）：
// 1. 设备从 ~/Library/Developer/CoreSimulator/Devices/<UDID>/device.plist 读：名字、型号、系统版本、上次使用、是否开着。
//    只有 state == 1（Shutdown）才算关着；0 正在创建、2 正在启动、3 开着、4 正在关机、读不出状态，一律当开着
//    （`xcodebuild test`、`simctl boot` 不开「模拟器」App 也会在后台启动设备）。
//    没有 device.plist、或者 device.plist 里 isDeleted == true 的文件夹是残留（模拟器服务已经不认它了），
//    后者标为「已删除设备的残留」。
// 2. Tidy Mac 不直接删模拟器：删除交给「终端」里的 `xcrun simctl delete <UDID>`（Apple 的官方做法，
//    模拟器服务会同步更新自己的登记）。脚本删之前再核对：simctl 显示的不是 Shutdown 就不删；残留只有在 simctl 不认这个 UDID、
//    并且没有 device.plist 或 device.plist 写着 isDeleted 时才删文件夹。
// 3. 建议项不看多久没用：只有残留，和重复的设备（同型号、同系统版本有好几台时，除了最近用过的那台）。
//    开着的、标了「保留」的设备永远不是建议项；标了「保留」的不能勾选，先取消保留才行。多久没用只作参考。
// 4. 测试副本（~/Library/Developer/XCTestDevices）是 Xcode 跑测试时自动复制的，下次跑测试会重新创建：
//    用 `xcrun simctl --set testing delete all` 一次删掉；有副本不是关着的（测试正在跑）就不删。
// 5. UDID 只接受标准格式，脚本里不会出现任何别的字符串。
// 6. 每台设备的大小分六块：缓存和日志（data/Library/Caches、data/var/db/diagnostics）、
//    App 数据（data/Containers）、壁纸数据（data/Library/Application Support/PRBPosterExtensionDataStore）、
//    已下载的系统资源（data/private/var/MobileAsset）、
//    照片和视频（data/Media：导入模拟器的照片库，重建不了，只有抹掉内容能清）、
//    系统资源（其余；不确定能不能清，Tidy Mac 不碰）。
//    照片和视频永远不是建议项，Tidy Mac 也不直接删它。
// 7. 「清掉缓存和日志」由 Tidy Mac 自己（个人文件夹授权）直接删除那两个文件夹里的东西，App 和数据保留；
//    只清关着的设备（device.plist 的 state 是 1），并且「模拟器」App（com.apple.iphonesimulator）没在运行；
//    删之前逐台再核对这两条；不跟随符号链接；每个文件夹记一条清理记录（直接删除，不能恢复）。
// 7b. 「重置壁纸数据」是另一个单独的、按设备的操作，永远不是建议项、不进「清掉缓存和日志」：
//    只清空 PRBPosterExtensionDataStore 里的东西（文件夹本身留着），守卫和规则 7 完全一样（关着、
//    「模拟器」App 没在运行、逐台再核对、不跟随符号链接、每个文件夹记一条直接删除的记录）。
//    墙纸会恢复成默认，下次开机重新生成；App 数据和照片不动。data/Media（用户放进去的测试照片）Tidy Mac 从不自动清，
//    只显示大小；要清空用「抹掉内容」。
// 7c. 「清掉已下载的系统资源」也是单独的、按设备的操作，永远不是建议项、不进「清掉缓存和日志」：
//    守卫和规则 7 完全一样，直接删除整个 data/private/var/MobileAsset 文件夹（而不只是 AssetsV2/*），
//    让 persisted、history、locks 和资源保持一致；模拟器下次启动时由 mobileassetd 重新从 Apple 下载（需要 Mac 联网）。
// 8. 「抹掉内容」交给「终端」里的 `xcrun simctl erase <UDID>`：设备和 UDID 保留，装的 App 和数据清空；
//    脚本运行前再核对设备是关着的（simctl 显示 Shutdown）。永远不是建议项。
// 9. 模拟器系统版本装在 /Library/Developer/CoreSimulator，沙盒读不到也跑不了 simctl：
//    界面只根据 device.plist 的 runtime 列出哪些版本有设备在用；检查和删除交给「终端」里的脚本——
//    只考虑没有任何设备在用、也不是当前 Xcode SDK 的版本，逐个问 [y/N]（默认不删），删之前再核对一次没有设备在用。
//    Tidy Mac 不下载任何东西；删掉的版本要测得在 Xcode 里重新下载。
// 10. 扫描在 .utility 优先级跑，不跟编译抢磁盘。

/// 一台设备占的地方分成六块（规则 6）。
struct SimulatorSizeBreakdown: Sendable, Equatable {
    /// data/Library/Caches + data/var/db/diagnostics：可以清掉，模拟器下次启动会重建。
    var cachesAndLogs: Int64
    /// data/Containers：装的 App 和它们的数据。
    var appData: Int64
    /// data/Media：添加到这台模拟器里的照片和视频（照片库和缩略图）。不是缓存，重建不了；
    /// 只有「抹掉内容」能清掉，同时设备里的 App 和数据也一起重置。永远不是建议项，Tidy Mac 不直接删。
    var mediaLibrary: Int64 = 0
    /// 其余系统资源。
    var system: Int64
    /// data/Library/Application Support/PRBPosterExtensionDataStore：渲染过的墙纸纹理，可以用「重置壁纸数据」清掉（规则 7b）。
    var posterData: Int64 = 0
    /// data/private/var/MobileAsset：从 Apple 下载的系统资源（语音、词典、语言模型等），可以单独清理（规则 7c）。
    var mobileAssets: Int64 = 0

    static let empty = SimulatorSizeBreakdown(cachesAndLogs: 0, appData: 0, mediaLibrary: 0, system: 0)

    /// 照片和视频达到这个大小（1 GB）才在界面里提示怎么清。
    static let mediaHintThreshold: Int64 = 1_000_000_000
    var showsMediaHint: Bool { mediaLibrary >= Self.mediaHintThreshold }
}

struct SimulatorDevice: Identifiable, Sendable, Equatable {
    var id: String { udid }
    let udid: String
    let name: String
    /// 「iOS 27.0」；读不出时为空。
    let runtime: String
    /// 「com.apple.CoreSimulator.SimRuntime.iOS-27-0」；读不出时为空。
    var runtimeIdentifier: String = ""
    /// 「com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro」；读不出时为空。
    var deviceType: String = ""
    let lastUsedAt: Date?
    /// 不是关着的：开着，或者正在创建、启动、关机，或者读不出状态（规则 1）。只有 state == 1 才是 false。
    let isBooted: Bool
    /// 没有 device.plist：模拟器服务已经不认它，只剩文件夹。
    let isOrphan: Bool
    /// device.plist 写着 isDeleted：设备已经删过，只剩文件夹。
    var isDeleted: Bool = false
    let size: Int64
    var breakdown: SimulatorSizeBreakdown = .empty

    /// 残留：没有 device.plist，或者已删除设备留下的文件夹（规则 1）。
    var isRemnant: Bool { isOrphan || isDeleted }
}

struct SimulatorTestClones: Sendable, Equatable {
    var count: Int
    var size: Int64
    /// 有副本不是关着的（开着、正在启动或关机）：测试可能正在跑。
    var anyBooted: Bool

    static let empty = SimulatorTestClones(count: 0, size: 0, anyBooted: false)
}

// MARK: - 建议项（规则 3）

enum SimulatorSuggestion: Equatable, Sendable {
    /// 残留文件夹（没有 device.plist，或已删除设备的残留）。
    case remnant
    /// 同型号、同系统版本还有一台更近用过的。
    case duplicate
}

enum SimulatorSuggestions {
    /// 每台被建议的设备和理由。开着的、标了保留的、不占地方的永远不建议。
    static func reasons(for devices: [SimulatorDevice], kept: Set<String>) -> [String: SimulatorSuggestion] {
        var result: [String: SimulatorSuggestion] = [:]
        func eligible(_ device: SimulatorDevice) -> Bool {
            !device.isBooted && !kept.contains(device.udid) && device.size > 0
        }
        for device in devices where device.isRemnant && eligible(device) {
            result[device.udid] = .remnant
        }
        // 重复：同型号 + 同系统版本有好几台，最近用过的那台留着（开着、保留的也参与比较）。
        let live = devices.filter { !$0.isRemnant && !$0.deviceType.isEmpty && !$0.runtimeIdentifier.isEmpty }
        let groups = Dictionary(grouping: live) { $0.deviceType + "\n" + $0.runtimeIdentifier }
        for group in groups.values where group.count > 1 {
            let ordered = group.sorted { a, b in
                switch (a.lastUsedAt, b.lastUsedAt) {
                case let (x?, y?): return x != y ? x > y : a.udid < b.udid
                case (.some, .none): return true
                case (.none, .some): return false
                case (.none, .none): return a.udid < b.udid
                }
            }
            for device in ordered.dropFirst() where eligible(device) {
                result[device.udid] = .duplicate
            }
        }
        return result
    }
}

/// 「保留」标记：按 UDID 存在 UserDefaults 里（规则 3）。
struct SimulatorKeepList {
    static let defaultsKey = "simulators.keptUDIDs"
    let defaults: UserDefaults

    func load() -> Set<String> {
        Set((defaults.stringArray(forKey: Self.defaultsKey) ?? []).filter(SimulatorScanner.isUDID))
    }

    func set(_ udid: String, kept: Bool) {
        guard SimulatorScanner.isUDID(udid) else { return }
        var current = load()
        if kept { current.insert(udid) } else { current.remove(udid) }
        defaults.set(current.sorted(), forKey: Self.defaultsKey)
    }
}

// MARK: - 扫描

struct SimulatorScanner: Sendable {
    /// device.plist 里「关着」的状态值（0 创建中、1 关着、2 启动中、3 开着、4 关机中）。只有它能清（规则 1、7）。
    static let shutdownState = 1

    /// 量一整个文件夹（测试副本用）。
    var sizer: FolderSizer = { url, isCancelled in DevCacheScanner.allocatedSize(url, isCancelled: isCancelled) }
    /// 量一台设备：整台的大小，加上里面几块（`prefixes`，相对设备文件夹）各自的大小，只走一遍磁盘。
    var deviceSizer: DeviceSizer = { url, prefixes, isCancelled in
        DevCacheScanner.allocatedSizes(url, prefixes: prefixes, isCancelled: isCancelled)
    }

    // l10n:data-begin
    static let devicesPath = "Library/Developer/CoreSimulator/Devices"
    static let testClonesPath = "Library/Developer/XCTestDevices"
    /// 设备里的缓存和日志（规则 6、7）。
    static let cachePaths = ["data/Library/Caches", "data/var/db/diagnostics"]
    /// 设备里装的 App 和数据。
    static let appDataPath = "data/Containers"
    /// 设备里的照片和视频（照片库）。只统计大小，不清理（规则 6）。
    static let mediaLibraryPath = "data/Media"
    /// 墙纸渲染缓存（规则 7b）。
    static let posterDataPath = "data/Library/Application Support/PRBPosterExtensionDataStore"
    /// 从 Apple 下载的系统资源（规则 7c）。
    static let mobileAssetsPath = "data/private/var/MobileAsset"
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

    /// 某个设备文件夹的信息（大小由调用方给）。
    static func device(at folder: URL, size: Int64, breakdown: SimulatorSizeBreakdown = .empty) -> SimulatorDevice? {
        let udid = folder.lastPathComponent
        guard isUDID(udid) else { return nil }
        guard let info = plist(folder.appendingPathComponent("device.plist")) else {
            return SimulatorDevice(udid: udid, name: "", runtime: "", lastUsedAt: nil, isBooted: false,
                                   isOrphan: true, size: size)
        }
        let runtimeIdentifier = info["runtime"] as? String ?? ""
        return SimulatorDevice(
            udid: udid,
            name: info["name"] as? String ?? "",
            runtime: runtimeName(runtimeIdentifier),
            runtimeIdentifier: runtimeIdentifier,
            deviceType: info["deviceType"] as? String ?? "",
            lastUsedAt: info["lastUsedAt"] as? Date,
            isBooted: (info["state"] as? Int) != shutdownState,
            isOrphan: false,
            isDeleted: info["isDeleted"] as? Bool ?? false,
            size: size,
            breakdown: breakdown
        )
    }

    /// 六块大小要量的子文件夹，顺序固定：缓存、日志、App 数据、照片库、壁纸数据、已下载的系统资源（规则 6）。
    static let breakdownPaths = cachePaths + [appDataPath, mediaLibraryPath, posterDataPath, mobileAssetsPath]

    /// 量一台设备：整台和六块在同一次遍历里算出来（以前整台一遍、各块各一遍，
    /// 照片库那样的大头要读两次）。各块不是真文件夹（不存在、是符号链接）就算 0。
    func measure(_ folder: URL, isCancelled: @Sendable () -> Bool = { false }) -> (total: Int64, breakdown: SimulatorSizeBreakdown) {
        let (total, parts) = deviceSizer(folder, Self.breakdownPaths, isCancelled)
        guard parts.count == Self.breakdownPaths.count else { return (total, .empty) }
        let cacheCount = Self.cachePaths.count
        let caches = parts.prefix(cacheCount).reduce(0, +)
        let apps = parts[cacheCount], media = parts[cacheCount + 1], poster = parts[cacheCount + 2], assets = parts[cacheCount + 3]
        return (total, SimulatorSizeBreakdown(cachesAndLogs: caches, appData: apps, mediaLibrary: media,
                                              system: max(0, total - caches - apps - media - poster - assets),
                                              posterData: poster, mobileAssets: assets))
    }

    func scan(home: URL, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [SimulatorDevice] {
        let base = home.appendingPathComponent(Self.devicesPath, isDirectory: true)
        guard DevCacheScanner.isRealDirectoryPath(base, under: home) else { return [] }
        let folders = DevCacheScanner.childDirectories(of: base).filter { Self.isUDID($0.lastPathComponent) }
        let box = SimulatorBox(count: folders.count)
        let scanner = self
        BoundedParallel.forEach(count: folders.count, maxConcurrent: DiskWalk.maxParallel, isCancelled: isCancelled) { index in
            guard !isCancelled() else { return }
            let folder = folders[index]
            let (total, breakdown) = scanner.measure(folder, isCancelled: isCancelled)
            guard !isCancelled() else { return }   // 量到一半被取消：大小是截断的，不记
            if let device = Self.device(at: folder, size: total, breakdown: breakdown) {
                box.set(index, device)
            }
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
        BoundedParallel.forEach(count: folders.count, maxConcurrent: DiskWalk.maxParallel, isCancelled: isCancelled) { index in
            guard !isCancelled() else { return }
            let size = sizer(folders[index], isCancelled)
            guard !isCancelled() else { return }   // 量到一半被取消：大小是截断的，不记
            if let device = Self.device(at: folders[index], size: size) { box.set(index, device) }
        }
        let clones = box.values.compactMap { $0 }
        return SimulatorTestClones(count: clones.count, size: clones.reduce(0) { $0 + $1.size },
                                   anyBooted: clones.contains(where: \.isBooted))
    }

    /// 有设备在用的系统版本（不算残留），按设备数从多到少（规则 9）。
    static func runtimesInUse(_ devices: [SimulatorDevice]) -> [SimulatorRuntimeUsage] {
        let live = devices.filter { !$0.isRemnant && !$0.runtimeIdentifier.isEmpty }
        return Dictionary(grouping: live, by: \.runtimeIdentifier)
            .map { SimulatorRuntimeUsage(identifier: $0.key, runtime: runtimeName($0.key), devices: $0.value.count) }
            .sorted { $0.devices != $1.devices ? $0.devices > $1.devices : $0.runtime < $1.runtime }
    }
}

/// 一个有设备在用的模拟器系统版本。
struct SimulatorRuntimeUsage: Identifiable, Sendable, Equatable {
    var id: String { identifier }
    /// 「com.apple.CoreSimulator.SimRuntime.iOS-27-0」。
    let identifier: String
    /// 「iOS 27.0」。
    let runtime: String
    let devices: Int
}

private final class SimulatorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SimulatorDevice?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: SimulatorDevice) { lock.withLock { storage[index] = value } }
    var values: [SimulatorDevice?] { lock.withLock { storage } }
}

// MARK: - 清掉缓存和日志（规则 7）

enum SimulatorCacheCleaner {
    static let simulatorAppBundleID = "com.apple.iphonesimulator"

    enum SkipReason: Equatable, Sendable {
        /// 「模拟器」App 正在运行。
        case simulatorAppRunning
        /// 设备不是关着的（开着、正在启动、正在关机、正在创建或读不出状态）。
        case booted
        /// 已经不是一台能清的设备（文件夹没了、成了残留或符号链接）。
        case notEligible
        /// 有文件删不掉（权限不够、文件被锁定或正在使用）；其余已删掉的不受影响。
        case removalFailed
    }

    struct Result: Sendable {
        var removed: [DevCleanupLogEntry] = []
        var cleanedDevices: Int = 0
        var skipped: [(udid: String, reason: SkipReason)] = []
        var freedSize: Int64 { removed.reduce(0) { $0 + $1.size } }
    }

    static func isSimulatorAppRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: simulatorAppBundleID).isEmpty
    }

    /// 逐台再核对后，直接删除缓存和日志文件夹里的东西（文件夹本身留着）。
    /// 调用方负责在调用期间保持个人文件夹的访问权。
    static func clear(
        _ udids: [String],
        home: URL,
        isSimulatorAppRunning: @Sendable () -> Bool,
        mutator: any FileSystemMutating,
        now: Date = Date(),
        sizer: @Sendable (URL) -> Int64 = DevCacheScanner.allocatedSize
    ) -> Result {
        clear(udids, paths: SimulatorScanner.cachePaths, home: home, isSimulatorAppRunning: isSimulatorAppRunning,
              mutator: mutator, now: now, sizer: sizer)
    }

    /// 重置壁纸数据（规则 7b）：守卫和 `clear` 完全一样，只清空 PRBPosterExtensionDataStore 里的东西。
    static func resetPosterData(
        _ udids: [String],
        home: URL,
        isSimulatorAppRunning: @Sendable () -> Bool,
        mutator: any FileSystemMutating,
        now: Date = Date(),
        sizer: @Sendable (URL) -> Int64 = DevCacheScanner.allocatedSize
    ) -> Result {
        clear(udids, paths: [SimulatorScanner.posterDataPath], home: home, isSimulatorAppRunning: isSimulatorAppRunning,
              mutator: mutator, now: now, sizer: sizer)
    }

    /// 清理已下载的系统资源（规则 7c）：守卫和 `clear` 完全一样，直接删除整个 MobileAsset 文件夹，
    /// 让 persisted、history、locks 和资源保持一致；模拟器下次启动时由 mobileassetd 重新创建。
    static func clearMobileAssets(
        _ udids: [String],
        home: URL,
        isSimulatorAppRunning: @Sendable () -> Bool,
        mutator: any FileSystemMutating,
        now: Date = Date(),
        sizer: @Sendable (URL) -> Int64 = DevCacheScanner.allocatedSize
    ) -> Result {
        clear(udids, paths: [SimulatorScanner.mobileAssetsPath], removeDirectory: true, home: home,
              isSimulatorAppRunning: isSimulatorAppRunning, mutator: mutator, now: now, sizer: sizer)
    }

    private static func clear(
        _ udids: [String],
        paths: [String],
        removeDirectory: Bool = false,
        home: URL,
        isSimulatorAppRunning: @Sendable () -> Bool,
        mutator: any FileSystemMutating,
        now: Date = Date(),
        sizer: @Sendable (URL) -> Int64 = DevCacheScanner.allocatedSize
    ) -> Result {
        var result = Result()
        let base = home.appendingPathComponent(SimulatorScanner.devicesPath, isDirectory: true)
        for udid in udids {
            guard SimulatorScanner.isUDID(udid) else { result.skipped.append((udid, .notEligible)); continue }
            let folder = base.appendingPathComponent(udid, isDirectory: true)
            func recheckDevice() -> SkipReason? {
                // 现在再读一遍 device.plist，而不是相信扫描时的结果。
                guard DevCacheScanner.isRealDirectoryPath(folder, under: home),
                      let device = SimulatorScanner.device(at: folder, size: 0), !device.isRemnant else {
                    return .notEligible
                }
                guard !device.isBooted else { return .booted }
                guard !isSimulatorAppRunning() else { return .simulatorAppRunning }
                return nil
            }
            if let reason = recheckDevice() {
                result.skipped.append((udid, reason)); continue
            }
            var cleaned = false
            var deviceFailed = false
            for relative in paths {
                let directory = folder.appendingPathComponent(relative, isDirectory: true)
                // 每一级都必须是真的文件夹：路径上有符号链接就不碰。
                guard DevCacheScanner.isRealDirectoryPath(directory, under: home) else { continue }
                let names: [String]
                do {
                    names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                } catch {
                    // 文件夹存在却列不出来：不能悄悄略过，算作失败。
                    if (try? FileInspection.fileType(at: directory)) != nil { deviceFailed = true }
                    continue
                }
                guard !names.isEmpty else { continue }
                let before = sizer(directory)
                // sizer 走完之后、真正删除之前，再读一次设备状态和「模拟器」App 是否在运行。
                if let reason = recheckDevice() {
                    result.skipped.append((udid, reason))
                    break
                }
                guard DevCacheScanner.isRealDirectoryPath(directory, under: home) else {
                    result.skipped.append((udid, .notEligible))
                    break
                }
                if removeDirectory {
                    // 整目录删除（MobileAsset）：不跟随符号链接，删除后状态和资源一起清空。
                    var failed = false
                    do {
                        try mutator.removePermanently(directory)
                    } catch {
                        if (try? FileInspection.fileType(at: directory)) == nil { continue }
                        failed = true
                        deviceFailed = true
                    }
                    let freed = failed ? max(0, before - sizer(directory)) : before
                    if failed && freed == 0 { continue }
                    cleaned = true
                    result.removed.append(DevCleanupLogEntry(
                        id: UUID(), at: now,
                        homeRelativePath: SimulatorScanner.devicesPath + "/" + udid + "/" + relative,
                        size: freed, trashPath: "", isComplete: failed ? false : nil))
                    continue
                }
                var removedAny = false
                var failedAny = false
                var stoppedReason: SkipReason?
                for name in names {
                    if let reason = recheckDevice() {
                        stoppedReason = reason
                        break
                    }
                    let item = directory.appendingPathComponent(name)
                    // 符号链接只删链接本身（removeItem 不跟随链接）。
                    do {
                        try mutator.removePermanently(item)
                        removedAny = true
                    } catch {
                        // 删的时候它已经不在了（别的进程先清掉了）不算失败，也不算我们删的。
                        if (try? FileInspection.fileType(at: item)) == nil { continue }
                        failedAny = true
                    }
                }
                if failedAny { deviceFailed = true }
                // 子文件夹里可能先删了一部分再报错，或中途因设备开机停下：重新量一遍，腾出大于 0 就记并标没删干净。
                let incomplete = failedAny || stoppedReason != nil
                let freed: Int64?
                if failedAny || (stoppedReason != nil && removedAny) {
                    let delta = max(0, before - sizer(directory))
                    freed = delta > 0 ? delta : nil
                } else if removedAny {
                    // 全删掉了就不用再走一遍文件夹量大小（Caches 可能有好几个 G）。
                    freed = before
                } else {
                    freed = nil
                }
                if let freed {
                    cleaned = true
                    result.removed.append(DevCleanupLogEntry(
                        id: UUID(), at: now,
                        homeRelativePath: SimulatorScanner.devicesPath + "/" + udid + "/" + relative,
                        size: freed, trashPath: "", isComplete: incomplete ? false : nil))
                }
                if let stoppedReason {
                    result.skipped.append((udid, stoppedReason))
                    break
                }
            }
            if cleaned { result.cleanedDevices += 1 }
            if deviceFailed { result.skipped.append((udid, .removalFailed)) }
        }
        return result
    }
}

extension DevCleanupLog {
    /// 模拟器里清掉的缓存和日志。
    static var simulators: DevCleanupLog {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TidyMac", isDirectory: true)
        return DevCleanupLog(url: base.appendingPathComponent("simulator-cleanup-log.json"))
    }
}

// MARK: - 终端脚本

/// 生成在「终端」里运行的模拟器清理脚本（规则 2、4、5、8）。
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

    struct EraseMessages {
        var erased: String
        var booted: String
        var missing: String
        var failed: String
        var noXcode: String
        var done: String

        static var localized: EraseMessages {
            EraseMessages(
                erased: String(localized: "已抹掉内容"),
                booted: String(localized: "跳过：正开着"),
                missing: String(localized: "跳过：模拟器服务里没有这台设备"),
                failed: String(localized: "没能抹掉"),
                noXcode: String(localized: "没找到 Xcode 的命令行工具（xcrun simctl），什么都没动。"),
                done: String(localized: "完成。回到 Tidy Mac 会自动重新检查。")
            )
        }
    }

    private static func label(_ device: SimulatorDevice) -> String {
        if device.isOrphan { return device.udid }
        if device.isDeleted { return "\(device.name) (\(device.udid))" }
        return "\(device.name) (\(device.runtime))"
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
            "  local udid=\"$1\" name=\"$2\" remnant=\"$3\" line",
            "  if [ \"$remnant\" = 1 ]; then",
            // 残留：模拟器服务不认它，并且没有 device.plist 或 device.plist 写着 isDeleted，才删文件夹。
            "    if xcrun simctl list devices 2>/dev/null | grep -qF \"$udid\"; then echo \"– $name: $M_FAILED\"; return; fi",
            "    if [ -e \"$DEVICES/$udid/device.plist\" ] && [ \"$(plutil -extract isDeleted raw -o - \"$DEVICES/$udid/device.plist\" 2>/dev/null)\" != true ]; then echo \"– $name: $M_FAILED\"; return; fi",
            "    if [ -d \"$DEVICES/$udid\" ] && [ ! -L \"$DEVICES/$udid\" ] && rm -rf \"$DEVICES/$udid\"; then echo \"✓ $name: $M_REMOVED\"; else echo \"– $name: $M_FAILED\"; fi",
            "    return",
            "  fi",
            "  line=\"$(xcrun simctl list devices 2>/dev/null | grep -F \"($udid)\")\"",
            "  if printf '%s\\n' \"$line\" | grep -q '(Booted)'; then echo \"– $name: $M_BOOTED\"; return; fi",
            // 只删关着的：正在启动、正在关机的也跳过。
            "  if [ -n \"$line\" ] && ! printf '%s\\n' \"$line\" | grep -q '(Shutdown)'; then echo \"– $name: $M_BOOTED\"; return; fi",
            "  if xcrun simctl delete \"$udid\" 2>/dev/null; then echo \"✓ $name: $M_REMOVED\"; else echo \"– $name: $M_FAILED\"; fi",
            "}",
        ]
        for device in devices where SimulatorScanner.isUDID(device.udid) && !device.isBooted {
            lines.append("tidy_delete \(device.udid) \(quote(label(device))) \(device.isRemnant ? 1 : 0)")
        }
        if includeTestClones {
            // 有任何一个副本不是关着的（开着、正在启动或关机）：测试可能正在跑，不删。
            lines.append("if xcrun simctl --set testing list devices 2>/dev/null | grep -E '\\([0-9A-Fa-f-]{36}\\)' | grep -vq '(Shutdown)'; then echo \(quote("– " + messages.clonesBusy))")
            lines.append("elif xcrun simctl --set testing delete all; then echo \(quote("✓ " + messages.clonesRemoved))")
            lines.append("else echo \(quote("– " + messages.failed)); fi")
        }
        lines.append("echo")
        lines.append("echo \(quote(messages.done))")
        return lines.joined(separator: "\n") + "\n"
    }

    /// 抹掉内容（规则 8）：`xcrun simctl erase`，设备和 UDID 保留。残留、开着的设备不会出现在脚本里，
    /// 脚本运行时再核对一次：模拟器服务里有这台设备，并且是关着的。
    static func makeErase(_ devices: [SimulatorDevice], messages: EraseMessages = .localized) -> String {
        let quote = WorktreeCleanupScript.quote
        var lines = [
            "#!/bin/bash",
            "set -u",
            "M_ERASED=\(quote(messages.erased))",
            "M_BOOTED=\(quote(messages.booted))",
            "M_MISSING=\(quote(messages.missing))",
            "M_FAILED=\(quote(messages.failed))",
            "if ! xcrun simctl help >/dev/null 2>&1; then echo \(quote(messages.noXcode)); exit 1; fi",
            "tidy_erase() {",
            "  local udid=\"$1\" name=\"$2\" line",
            "  line=\"$(xcrun simctl list devices 2>/dev/null | grep -F \"($udid)\")\"",
            "  if [ -z \"$line\" ]; then echo \"– $name: $M_MISSING\"; return; fi",
            "  if printf '%s\\n' \"$line\" | grep -q '(Booted)'; then echo \"– $name: $M_BOOTED\"; return; fi",
            // 只抹关着的：正在开机、正在关机的也跳过。
            "  if ! printf '%s\\n' \"$line\" | grep -q '(Shutdown)'; then echo \"– $name: $M_BOOTED\"; return; fi",
            "  if xcrun simctl erase \"$udid\" 2>/dev/null; then echo \"✓ $name: $M_ERASED\"; else echo \"– $name: $M_FAILED\"; fi",
            "}",
        ]
        for device in devices where SimulatorScanner.isUDID(device.udid) && !device.isBooted && !device.isRemnant {
            lines.append("tidy_erase \(device.udid) \(quote(label(device)))")
        }
        lines.append("echo")
        lines.append("echo \(quote(messages.done))")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// 检查没用的模拟器系统版本的终端脚本（规则 9）。
enum SimulatorRuntimeScript {
    // l10n:data-begin
    /// 提问句里的占位，由脚本换成版本名和大小。
    static let labelToken = "@@LABEL@@"
    static let sizeToken = "@@SIZE@@"
    // l10n:data-end

    struct Messages {
        var intro: String
        /// 含 `labelToken` 和 `sizeToken`。
        var ask: String
        var deleted: String
        var kept: String
        var inUse: String
        var currentSDK: String
        var failed: String
        var none: String
        var noXcode: String
        var noJQ: String
        var done: String

        static var localized: Messages {
            let label = SimulatorRuntimeScript.labelToken
            let size = SimulatorRuntimeScript.sizeToken
            return Messages(
                intro: String(localized: "下面是没有任何模拟器在用的系统版本。删掉后要再测这个系统版本，得在 Xcode › 设置 › 组件 里重新下载（每个几 GB）。直接回车就是不删，输入 y 才删。"),
                ask: String(localized: "删除 \(label)（\(size)）？"),
                deleted: String(localized: "已删除"),
                kept: String(localized: "保留"),
                inUse: String(localized: "跳过：现在有设备在用"),
                currentSDK: String(localized: "跳过：当前 Xcode 用的就是这个版本"),
                failed: String(localized: "没能删除"),
                none: String(localized: "没有找到没在用的系统版本，什么都没删。"),
                noXcode: String(localized: "没找到 Xcode 的命令行工具（xcrun simctl），什么都没删。"),
                noJQ: String(localized: "没找到 jq，读不了 simctl 的输出，什么都没删。"),
                done: String(localized: "完成。")
            )
        }
    }

    static func make(messages: Messages = .localized) -> String {
        let quote = WorktreeCleanupScript.quote
        let lines = [
            "#!/bin/bash",
            "set -u",
            "M_ASK=\(quote(messages.ask))",
            "M_DELETED=\(quote(messages.deleted))",
            "M_KEPT=\(quote(messages.kept))",
            "M_INUSE=\(quote(messages.inUse))",
            "M_SDK=\(quote(messages.currentSDK))",
            "M_FAILED=\(quote(messages.failed))",
            "if ! xcrun simctl help >/dev/null 2>&1; then echo \(quote(messages.noXcode)); exit 1; fi",
            "if ! command -v jq >/dev/null 2>&1; then echo \(quote(messages.noJQ)); exit 1; fi",
            // 有设备在用的系统版本；读不出来就整个停下（宁可不删）。
            "tidy_used() {",
            "  local json",
            "  json=\"$(xcrun simctl list devices -j 2>/dev/null)\" || return 1",
            "  printf '%s' \"$json\" | jq -e '.devices | type == \"object\"' >/dev/null 2>&1 || return 1",
            "  printf '%s' \"$json\" | jq -r '.devices | to_entries[] | select((.value | length) > 0) | .key'",
            "}",
            "if ! USED=\"$(tidy_used)\"; then echo \"$M_FAILED\"; exit 1; fi",
            "RUNTIMES=\"$(xcrun simctl runtime list -j 2>/dev/null)\" || RUNTIMES=''",
            "ROWS=\"$(printf '%s' \"$RUNTIMES\" | jq -r 'to_entries[] | .value | select(.deletable != false) | [(.identifier // \"-\"), (.runtimeIdentifier // \"-\"), (.version // \"-\"), ((.sizeBytes // 0) | tostring), (.platformIdentifier // \"-\")] | map(if . == \"\" then \"-\" else . end) | @tsv' 2>/dev/null)\" || { echo \"$M_FAILED\"; exit 1; }",
            "echo \(quote(messages.intro))",
            "echo",
            "found=0",
            // 先把每一行放进数组再逐个问：问答读的是终端（标准输入），不和列表抢同一个输入。
            "ROWLIST=()",
            "if [ -n \"$ROWS\" ]; then IFS=$'\\n'; set -f; ROWLIST=($ROWS); set +f; unset IFS; fi",
            "i=0",
            "while [ \"$i\" -lt \"${#ROWLIST[@]}\" ]; do",
            "  row=\"${ROWLIST[$i]}\"; i=$((i + 1))",
            "  IFS=$'\\t' read -r id rid version bytes platform <<< \"$row\"",
            "  [ -n \"$id\" ] || continue",
            "  [[ \"$id\" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]] || continue",
            "  [ -n \"$rid\" ] && [ \"$rid\" != - ] || continue",
            // 有设备在用：不列出。
            "  if printf '%s\\n' \"$USED\" | grep -qxF \"$rid\"; then continue; fi",
            "  name=\"${rid##*.}\"; name=\"${name%%-*}\"; label=\"$name $version\"",
            // 当前 Xcode SDK 对应的版本：不列出删除。
            "  sdk=\"${platform##*.}\"",
            "  if [ -n \"$sdk\" ] && [ -n \"$version\" ] && [ \"$(xcrun --sdk \"$sdk\" --show-sdk-version 2>/dev/null)\" = \"$version\" ]; then echo \"– $label: $M_SDK\"; continue; fi",
            "  found=1",
            "  human=\"$(awk -v b=\"$bytes\" 'BEGIN { printf \"%.1f GB\", b / 1000000000 }')\"",
            "  ask=\"${M_ASK//\(labelToken)/$label}\"; ask=\"${ask//\(sizeToken)/$human}\"",
            "  printf '%s [y/N] ' \"$ask\"",
            "  answer=''",
            "  read -r answer || answer=''",
            "  case \"$answer\" in",
            "    y|Y|yes|Yes|YES) ;;",
            "    *) echo \"– $label: $M_KEPT\"; continue ;;",
            "  esac",
            // 删之前再核对一次：这期间有没有设备开始用它。
            "  if ! NOW_USED=\"$(tidy_used)\"; then echo \"– $label: $M_FAILED\"; continue; fi",
            "  if printf '%s\\n' \"$NOW_USED\" | grep -qxF \"$rid\"; then echo \"– $label: $M_INUSE\"; continue; fi",
            "  if xcrun simctl runtime delete \"$id\"; then echo \"✓ $label: $M_DELETED\"; else echo \"– $label: $M_FAILED\"; fi",
            "done",
            "if [ \"$found\" = 0 ]; then echo \(quote(messages.none)); fi",
            "echo",
            "echo \(quote(messages.done))",
        ]
        return lines.joined(separator: "\n") + "\n"
    }
}
