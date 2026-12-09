import Darwin
import Foundation

// Rust 的 target：cargo 是不是正在编译，以及「精简」——只删三天里没有任何构建用到的编译中间文件，
// 三天里用过的构建连同它依赖的每一个 crate 都保留，下次编译照常增量进行（整个删掉的话要全量重编，那种磁盘读写会把电脑拖住）。
//
// 规矩（见 ProjectArtifactTests 里「Rust target」开头的测试）：
// 1. 正在编译 = target 里（target 本身、target/<profile>/、target/<平台>/<profile>/）任何一个
//    .cargo-lock、.cargo-build-lock、.cargo-artifact-lock 被别人锁着：只读打开，flock 试锁（LOCK_EX|LOCK_NB），
//    拿不到就是在编译。只试，绝不等。打不开、不支持加锁的也当作在编译（不确定就不动）。
// 2. 删整个 target 或精简时，先把这些锁全部拿到手，动完马上放：这期间启动的 cargo 会等我们做完，而不是和我们抢。
//    有一个拿不到就什么都不动。
// 3. 精简只碰每个 profile 文件夹里的三处：incremental/<crate>-<hash>/、deps/ 里以 (lib)<crate>-<16 位十六进制> 开头的东西
//    （rlib、rmeta、.d、dylib、可执行文件、<crate>-<hash>.<cgu>.rcgu.o……）、.fingerprint/<crate>-<hash>/。
//    profile 顶层的文件、bundle/、build/ 以及名字对不上的东西一律不碰。
// 4. deps 里哪一组留着，按 cargo 自己记下的依赖关系算，绝不按「同一个 crate 名字下最新的」算：过程宏的 build-dependencies
//    （syn、quote……）只编进过程宏的 dylib，平时的增量编译只加载那个 dylib，不再读它们，访问时间会旧；可删了它们，
//    cargo 就要重编它们、再重编过程宏、再重编所有用到这个过程宏的 crate，几乎等于全量重编。
//    - 每个单元在 .fingerprint/<包>-<哈希>/ 里（哈希和 deps 里那一组相同）：`<种类>-<名字>` 是它自己的指纹
//      （u64，按小端写成 16 位十六进制），`<种类>-<名字>.json` 的 deps 每一项最后一个数是它依赖的单元的指纹。
//      指纹对上就是那个单元。整个 target 的 profile 一起算（交叉编译时过程宏和构建脚本在 target/<profile>/，
//      用它们的在 target/<平台>/<profile>/）。
//    - 起点：deps 里这一组的文件（访问或修改时间）或 .fingerprint 里这个单元的文件（修改时间；dep- 开头的 cargo 才读、
//      我们不读，也看访问时间），离这个 profile 最后一次使用（不晚于现在）不到三天再加一天（访问时间可能晚记一天）。
//      所以三天里用过的全是起点；很久没编的 profile 也留着它最后那次构建。
//    - 从起点顺着依赖走得到的单元全部保留；走不到的那组 deps 才删，连同它的 .fingerprint。
//    - 拿不准就不删：没有 .fingerprint 的、.fingerprint 里没有 json（编译失败或中断）的那组留着；
//      有一个 json 读不懂（格式变了），整个 target 的 deps 一组都不删。
//    - 删 deps 里的一组时，先删对应的 .fingerprint，这样中途失败 cargo 也只会把它当作没编译过、重新编译，
//      不会去链接一个不存在的文件。
//    代价要说清楚：三天没用过的构建配置（很久没跑的 cargo test、别的 feature 组合、别的 profile 里更早的构建）
//    会被精简掉，下次用它时要重新编译。
// 5. incremental 只是增量缓存，删了不会让任何东西重新编译，只是那个 crate 下次改动后编译慢一些：同一个 crate 名字下
//    最新的那份保留，其余三天没用过才删（看文件夹本身和它下一层的修改时间）。
// 6. 能腾出多少只按真正会释放的算：只有一个链接的文件照算；有硬链接的，只有它的链接全部会被删时才算，而且只算一次。
// 7. 精简是直接删除（这些是编译器输出，几十万个文件移到废纸篓腾不出空间）；中途失败就按实际删掉的算。

// MARK: - cargo 的锁

/// 拿在手里的 cargo 锁；`release()` 或对象释放时放开。
final class CargoLockHold {
    private var descriptors: [Int32]

    init(descriptors: [Int32] = []) { self.descriptors = descriptors }
    deinit { release() }

    func release() {
        for fd in descriptors {
            flock(fd, LOCK_UN)
            close(fd)
        }
        descriptors = []
    }
}

enum CargoBuildLock {
    static let lockNames = [".cargo-lock", ".cargo-build-lock", ".cargo-artifact-lock"]

    /// target 里所有的锁文件：target 本身、往下一层，以及不是 profile 的一层文件夹再往下一层（target/<平台>/<profile>/）。
    static func lockFiles(in target: URL) -> [URL] {
        var folders = [target]
        for child in DevCacheScanner.childDirectories(of: target) {
            folders.append(child)
            if !CargoTargetSweep.isProfile(child) {
                folders += DevCacheScanner.childDirectories(of: child)
            }
        }
        return folders.flatMap { folder in
            lockNames.map { folder.appendingPathComponent($0) }
                .filter { (try? FileInspection.fileType(at: $0)) != nil }
        }
    }

    /// 试锁一个文件。拿到返回文件描述符（调用方负责放开）；被别人锁着、打不开、不支持加锁都返回 nil。
    static func tryLock(_ url: URL) -> Int32? {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// 把 target 里所有锁都拿到手（规矩 1、2）。有一个拿不到（正在编译）就全部放开，返回 nil。
    @Sendable static func acquire(_ target: URL) -> CargoLockHold? {
        var held: [Int32] = []
        for file in lockFiles(in: target) {
            guard let fd = tryLock(file) else {
                CargoLockHold(descriptors: held).release()
                return nil
            }
            held.append(fd)
        }
        return CargoLockHold(descriptors: held)
    }

    /// 正在编译吗：试一下马上放开。
    static func isBuilding(_ target: URL) -> Bool {
        guard let hold = acquire(target) else { return true }
        hold.release()
        return false
    }
}

// MARK: - 精简

/// 一个 Rust target 量出来的大小：整个多大、精简能腾出多少（保守估计，规矩 6）。
struct CargoTargetMeasure: Sendable, Equatable {
    let size: Int64
    let trimmable: Int64
}

/// 一次精简的结果。
struct CargoTrimResult: Sendable, Equatable {
    /// 实际腾出的空间（只算真正释放了的）。
    let freed: Int64
    /// 删掉的单元（deps 里的一组、incremental 里的一个文件夹、一个 .fingerprint 文件夹）。
    let removedUnits: Int
    /// 没删干净的单元。
    let failedUnits: Int
    var isComplete: Bool { failedUnits == 0 }
}

enum CargoTargetSweep {
    /// 这么久没用过才精简掉（规矩 4、5）。
    static let staleAge: TimeInterval = 3 * 86_400
    /// 访问时间可能晚记这么久（系统不是每次读都更新），算 deps 的起点时多给这一段（规矩 4）。
    static let accessLag: TimeInterval = 86_400

    // l10n:data-begin
    /// profile 文件夹里会被精简的三处。
    static let depsName = "deps"
    static let incrementalName = "incremental"
    static let fingerprintName = ".fingerprint"
    /// 这些后缀的文件名前面带 lib（libserde-<hash>.rlib），算 crate 名字时去掉。
    static let libSuffixes: Set<String> = [".rlib", ".rmeta", ".dylib", ".so", ".a"]
    // l10n:data-end

    /// profile 文件夹：里面有 deps、incremental 或 .fingerprint（真的文件夹）。
    static func isProfile(_ url: URL) -> Bool {
        [depsName, incrementalName, fingerprintName].contains {
            (try? FileInspection.fileType(at: url.appendingPathComponent($0))) == .directory
        }
    }

    /// target 里的 profile 文件夹：target/<profile>/ 和 target/<平台>/<profile>/。
    static func profiles(in target: URL) -> [URL] {
        var result: [URL] = []
        for child in DevCacheScanner.childDirectories(of: target) {
            if isProfile(child) {
                result.append(child)
            } else {
                result += DevCacheScanner.childDirectories(of: child).filter(isProfile)
            }
        }
        return result
    }

    // MARK: 名字

    /// deps 里的条目 → (crate 名字, 16 位哈希)。对不上 `(lib)<name>-<16 hex>[.…]` 的返回 nil（规矩 3）。
    static func depsUnit(_ name: String) -> (crate: String, hash: String)? {
        let bytes = Array(name.utf8)
        guard bytes.count >= 18 else { return nil }
        var index = 1
        while index + 17 <= bytes.count {
            if bytes[index] == UInt8(ascii: "-"),
               bytes[(index + 1)..<(index + 17)].allSatisfy(isLowerHex),
               index + 17 == bytes.count || bytes[index + 17] == UInt8(ascii: ".") {
                let prefix = bytes[0..<index]
                guard prefix.allSatisfy(isNameByte) else { return nil }
                var crate = String(decoding: prefix, as: UTF8.self)
                let hash = String(decoding: bytes[(index + 1)..<(index + 17)], as: UTF8.self)
                let suffix = String(decoding: bytes[(index + 17)...], as: UTF8.self)
                if libSuffixes.contains(suffix), crate.hasPrefix("lib"), crate.count > 3 { crate.removeFirst(3) }
                return (crate, hash)
            }
            index += 1
        }
        return nil
    }

    /// incremental 里的文件夹 `<crate>-<hash>` → crate 名字。
    static func incrementalCrate(_ name: String) -> String? {
        guard let dash = name.lastIndex(of: "-"), dash != name.startIndex else { return nil }
        let hash = name[name.index(after: dash)...]
        guard !hash.isEmpty, hash.utf8.allSatisfy({ isLowerHex($0) || ($0 >= 0x61 && $0 <= 0x7A) }) else { return nil }
        return String(name[..<dash])
    }

    /// .fingerprint 里的文件夹 `<package>-<16 hex>` → 哈希。
    static func fingerprintHash(_ name: String) -> String? {
        let bytes = Array(name.utf8)
        guard bytes.count >= 18, bytes[bytes.count - 17] == UInt8(ascii: "-") else { return nil }
        let hash = bytes[(bytes.count - 16)...]
        guard hash.allSatisfy(isLowerHex) else { return nil }
        return String(decoding: hash, as: UTF8.self)
    }

    /// .fingerprint 里 `<种类>-<名字>` 文件的内容 → 指纹：16 位十六进制，小端（规矩 4）。别的样子返回 nil。
    static func fingerprintValue(_ text: String) -> UInt64? {
        let bytes = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard bytes.count == 16, bytes.allSatisfy(isLowerHex) else { return nil }
        var value: UInt64 = 0
        for index in 0..<8 {
            guard let byte = UInt8(String(decoding: bytes[(index * 2)..<(index * 2 + 2)], as: UTF8.self), radix: 16) else { return nil }
            value |= UInt64(byte) << (8 * UInt64(index))
        }
        return value
    }

    /// `<种类>-<名字>.json` → 它依赖的单元的指纹（deps 每一项的最后一个数）。读不懂返回 nil（规矩 4：那就一组都不删）。
    static func fingerprintDependencies(_ data: Data) -> [UInt64]? {
        (try? JSONDecoder().decode(FingerprintRecord.self, from: data))?.deps.map(\.fingerprint)
    }

    private static func isLowerHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
            || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
    }

    // MARK: 量

    /// 走一遍整个 target：总大小（硬链接只算一次、不算挂进来的别的磁盘）和精简能腾出多少。只走一遍。
    static func measure(_ target: URL, now: Date, isCancelled: @escaping @Sendable () -> Bool = { false }) -> CargoTargetMeasure {
        let walk = SweepWalk(target: target, measureAll: true, isCancelled: isCancelled)
        walk.run()
        let trimmed = walk.decide(now: now)
        return CargoTargetMeasure(size: walk.total, trimmable: walk.trimmableBytes(trimmed))
    }

    /// 精简：调用方必须已经拿住 cargo 的锁（规矩 2）。
    static func trim(_ target: URL, now: Date) -> CargoTrimResult {
        let walk = SweepWalk(target: target, measureAll: false, isCancelled: { false })
        walk.run()
        let trimmed = walk.decide(now: now)
        var remover = TreeRemover()
        var removed = 0
        var failed = 0
        for (index, profile) in walk.profiles.enumerated() {
            let units = trimmed.filter { walk.units[$0].profile == index }.map { walk.units[$0] }
            guard !units.isEmpty else { continue }
            let fingerprintDir = profile + "/" + fingerprintName
            let depsDir = profile + "/" + depsName
            // 先删 .fingerprint：删不干净的那一组 deps 就不动（规矩 4）。
            var fingerprintFailed: Set<String> = []
            for unit in units {
                guard case let .fingerprint(hash) = unit.kind else { continue }
                if remover.removeTree(fingerprintDir + "/" + unit.entry) { removed += 1 } else {
                    failed += 1
                    fingerprintFailed.insert(hash)
                }
            }
            // deps：再读一遍文件夹名字，删掉要删的那几组（不在读的同时删）。
            var depsGroups: [String: Bool] = [:]
            for unit in units {
                if case let .deps(_, hash) = unit.kind { depsGroups[hash] = !fingerprintFailed.contains(hash) }
            }
            if !depsGroups.isEmpty {
                var groupOK: [String: Bool] = [:]
                for name in directoryNames(depsDir) {
                    guard let parsed = depsUnit(name), depsGroups[parsed.hash] == true else { continue }
                    let ok = remover.removeTree(depsDir + "/" + name)
                    groupOK[parsed.hash] = (groupOK[parsed.hash] ?? true) && ok
                }
                for (hash, allowed) in depsGroups {
                    if allowed && groupOK[hash] ?? true { removed += 1 } else { failed += 1 }
                }
            }
            for unit in units {
                guard case .incremental = unit.kind else { continue }
                if remover.removeTree(profile + "/" + incrementalName + "/" + unit.entry) { removed += 1 } else { failed += 1 }
            }
        }
        return CargoTrimResult(freed: remover.freed, removedUnits: removed, failedUnits: failed)
    }

    /// 一个文件夹里的名字（不含 . 和 ..），先全部读出来再动。
    static func directoryNames(_ path: String) -> [String] {
        guard let dir = opendir(path) else { return [] }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = entryName(entry)
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    fileprivate static func entryName(_ entry: UnsafeMutablePointer<dirent>) -> String {
        withUnsafePointer(to: &entry.pointee.d_name) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
        }
    }
}

/// cargo 的 fingerprint json 里我们用到的部分：deps 是 [[包 id 哈希, 名字, 是否公开, 指纹], …]，只要每项最后的那个数。
private struct FingerprintRecord: Decodable {
    let deps: [Dependency]

    struct Dependency: Decodable {
        let fingerprint: UInt64

        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var last: UInt64?
            while !container.isAtEnd {
                if let number = try? container.decode(UInt64.self) {
                    last = number
                } else if (try? container.decode(String.self)) != nil || (try? container.decode(Bool.self)) != nil {
                    last = nil
                } else {
                    throw DecodingError.dataCorruptedError(in: container, debugDescription: "unexpected dependency field")
                }
            }
            guard let last else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "dependency without fingerprint")
            }
            fingerprint = last
        }
    }
}

// MARK: - 走一遍

private struct LinkedFile: Hashable {
    let device: dev_t
    let inode: ino_t
}

/// 精简的单元：deps 里的一组、incremental 里的一个文件夹、一个 .fingerprint 文件夹。
private struct SweepUnit {
    enum Kind: Equatable {
        case deps(crate: String, hash: String)
        case incremental(crate: String)
        case fingerprint(hash: String)
    }

    let profile: Int
    let kind: Kind
    /// 在父文件夹里的名字（incremental、.fingerprint 用；deps 一组有好几个名字，删的时候再读）。
    let entry: String
    var lastUsed: TimeInterval = -.infinity
    /// .fingerprint 单元：自己的指纹（同一个文件夹里可能有 lib、bin 好几个）、依赖的单元的指纹、读到 json 没有（规矩 4）。
    var ownPrints: [UInt64] = []
    var dependencyPrints: [UInt64] = []
    var hasRecord = false
    /// 只有一个链接的文件的大小。
    var singleBytes: Int64 = 0
    /// 有硬链接的文件：(文件, 链接数, 大小)。
    var linked: [(file: LinkedFile, links: Int, bytes: Int64)] = []
}

private final class SweepWalk {
    let profiles: [String]
    private let target: String
    private let measureAll: Bool
    private let isCancelled: @Sendable () -> Bool
    private let profileIndex: [String: Int]
    /// 装着 profile 的一层文件夹（target/<平台>/）。
    private let profileParents: Set<String>
    private var device: dev_t = 0
    private(set) var total: Int64 = 0
    private var seenLinked: Set<LinkedFile> = []
    private(set) var units: [SweepUnit] = []
    private var unitIndex: [String: Int] = [:]
    /// 有 fingerprint json 读不懂：deps 一组都不删（规矩 4）。
    private(set) var unreadableRecord = false

    private enum Context {
        case top, plain, profile(Int), deps(Int), incremental(Int), fingerprint(Int)
        /// .fingerprint/<包>-<哈希>/ 的下一层：记修改时间、读 json。
        case record(Int)
        /// 某个单元里面；`direct` 时这一层的修改时间也算进「上次用」（incremental 的下一层）。
        case unit(Int, direct: Bool)
    }

    init(target: URL, measureAll: Bool, isCancelled: @escaping @Sendable () -> Bool) {
        self.target = target.path
        self.measureAll = measureAll
        self.isCancelled = isCancelled
        let found = CargoTargetSweep.profiles(in: target).map(\.path)
        profiles = found
        profileIndex = Dictionary(found.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        profileParents = Set(found.map { ($0 as NSString).deletingLastPathComponent })
    }

    func run() {
        var info = stat()
        guard lstat(target, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
        device = info.st_dev
        walk(target, .top)
    }

    private func walk(_ path: String, _ context: Context) {
        guard !isCancelled(), let dir = opendir(path) else { return }
        defer { closedir(dir) }
        let fd = dirfd(dir)
        while let entry = readdir(dir) {
            let name = CargoTargetSweep.entryName(entry)
            guard name != ".", name != ".." else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == device else { continue }
            let type = info.st_mode & S_IFMT
            let isDir = type == S_IFDIR
            let bytes = Int64(info.st_blocks) * 512
            if type == S_IFREG, measureAll { count(info, bytes) }
            let child = path + "/" + name
            switch context {
            case .top, .plain:
                guard isDir else { continue }
                if let index = profileIndex[child] {
                    walk(child, .profile(index))
                } else if measureAll || profileParents.contains(child) {
                    walk(child, .plain)
                }
            case let .profile(index):
                guard isDir else { continue }
                switch name {
                case CargoTargetSweep.depsName: walk(child, .deps(index))
                case CargoTargetSweep.incrementalName: walk(child, .incremental(index))
                case CargoTargetSweep.fingerprintName: walk(child, .fingerprint(index))
                default: if measureAll { walk(child, .plain) }
                }
            case let .deps(index):
                guard let parsed = CargoTargetSweep.depsUnit(name) else {
                    if isDir, measureAll { walk(child, .plain) }
                    continue
                }
                let unit = unit(index, .deps(crate: parsed.crate, hash: parsed.hash), entry: name,
                                key: "d|\(parsed.crate)|\(parsed.hash)")
                units[unit].lastUsed = max(units[unit].lastUsed, Self.time(info.st_atimespec), Self.time(info.st_mtimespec))
                add(info, bytes, to: unit)
                if isDir { walk(child, .unit(unit, direct: false)) }
            case let .incremental(index):
                guard isDir, let crate = CargoTargetSweep.incrementalCrate(name) else {
                    if isDir, measureAll { walk(child, .plain) }
                    continue
                }
                let unit = unit(index, .incremental(crate: crate), entry: name, key: "i|\(name)")
                units[unit].lastUsed = max(units[unit].lastUsed, Self.time(info.st_mtimespec))
                walk(child, .unit(unit, direct: true))
            case let .fingerprint(index):
                guard isDir, let hash = CargoTargetSweep.fingerprintHash(name) else {
                    if isDir, measureAll { walk(child, .plain) }
                    continue
                }
                let unit = unit(index, .fingerprint(hash: hash), entry: name, key: "f|\(name)")
                units[unit].lastUsed = max(units[unit].lastUsed, Self.time(info.st_mtimespec))
                walk(child, .record(unit))
            case let .record(unit):
                // json 和指纹文件我们自己要读，读了访问时间就变了，所以只看修改时间；dep- 开头的只有 cargo 读，看访问时间。
                var used = Self.time(info.st_mtimespec)
                if name.hasPrefix("dep-") { used = max(used, Self.time(info.st_atimespec)) }
                units[unit].lastUsed = max(units[unit].lastUsed, used)
                add(info, bytes, to: unit)
                if isDir {
                    walk(child, .unit(unit, direct: false))
                } else if type == S_IFREG, name.hasSuffix(".json") {
                    readRecord(child, into: unit)
                }
            case let .unit(unit, direct):
                if direct { units[unit].lastUsed = max(units[unit].lastUsed, Self.time(info.st_mtimespec)) }
                add(info, bytes, to: unit)
                if isDir { walk(child, .unit(unit, direct: false)) }
            }
        }
    }

    /// 读一个 `<种类>-<名字>.json` 和旁边的 `<种类>-<名字>`（规矩 4）。json 读不懂就记下来，deps 一组都不删。
    private func readRecord(_ path: String, into unit: Int) {
        guard let data = FileManager.default.contents(atPath: path),
              let dependencies = CargoTargetSweep.fingerprintDependencies(data) else {
            unreadableRecord = true
            return
        }
        units[unit].hasRecord = true
        units[unit].dependencyPrints += dependencies
        // 指纹文件可能是空的（cargo 编译前先清空，编译失败就一直空着）：这时只是没人能按指纹找到它。
        if let text = FileManager.default.contents(atPath: String(path.dropLast(5))).map({ String(decoding: $0, as: UTF8.self) }),
           let value = CargoTargetSweep.fingerprintValue(text) {
            units[unit].ownPrints.append(value)
        }
    }

    private static func time(_ spec: timespec) -> TimeInterval {
        TimeInterval(spec.tv_sec) + TimeInterval(spec.tv_nsec) / 1_000_000_000
    }

    /// 总大小：硬链接只算一次。
    private func count(_ info: stat, _ bytes: Int64) {
        if info.st_nlink > 1, !seenLinked.insert(LinkedFile(device: info.st_dev, inode: info.st_ino)).inserted { return }
        total += bytes
    }

    private func add(_ info: stat, _ bytes: Int64, to unit: Int) {
        guard info.st_mode & S_IFMT == S_IFREG else { return }
        if info.st_nlink <= 1 {
            units[unit].singleBytes += bytes
        } else {
            units[unit].linked.append((LinkedFile(device: info.st_dev, inode: info.st_ino), Int(info.st_nlink), bytes))
        }
    }

    private func unit(_ profile: Int, _ kind: SweepUnit.Kind, entry: String, key: String) -> Int {
        let fullKey = "\(profile)|\(key)"
        if let index = unitIndex[fullKey] { return index }
        units.append(SweepUnit(profile: profile, kind: kind, entry: entry))
        unitIndex[fullKey] = units.count - 1
        return units.count - 1
    }

    /// 要精简掉的单元：从三天里用过的单元顺着 cargo 记下的依赖走不到的那几组 deps 和它们的 .fingerprint（规矩 4），
    /// 再加上不是最新、三天没用过的 incremental（规矩 5）。
    func decide(now: Date) -> [Int] {
        let nowTime = now.timeIntervalSince1970
        var result = decideDeps(now: nowTime)
        // incremental（规矩 5）：同一个 profile、同一个 crate 名字下不是最新的，而且三天没用过。
        let cutoff = nowTime - CargoTargetSweep.staleAge
        var newest: [String: TimeInterval] = [:]
        for unit in units {
            guard case let .incremental(crate) = unit.kind else { continue }
            let key = "\(unit.profile)|\(crate)"
            newest[key] = max(newest[key] ?? -.infinity, unit.lastUsed)
        }
        for (index, unit) in units.enumerated() {
            guard case let .incremental(crate) = unit.kind, let top = newest["\(unit.profile)|\(crate)"],
                  unit.lastUsed < top, unit.lastUsed <= cutoff else { continue }
            result.append(index)
        }
        return result
    }

    /// deps 和 .fingerprint（规矩 4）。deps 一组和它的 .fingerprint 用「profile|哈希」配对。
    private func decideDeps(now: TimeInterval) -> [Int] {
        guard !unreadableRecord else { return [] }
        func pair(_ unit: SweepUnit) -> String? {
            switch unit.kind {
            case let .deps(_, hash), let .fingerprint(hash): "\(unit.profile)|\(hash)"
            case .incremental: nil
            }
        }
        var record: [String: Int] = [:]
        var byPrint: [UInt64: [Int]] = [:]
        var pairUsed: [String: (profile: Int, used: TimeInterval)] = [:]
        var profileNewest: [Int: TimeInterval] = [:]
        for (index, unit) in units.enumerated() {
            guard let key = pair(unit) else { continue }
            if case .fingerprint = unit.kind {
                record[key] = index
                for print in unit.ownPrints { byPrint[print, default: []].append(index) }
            }
            pairUsed[key] = (unit.profile, max(pairUsed[key]?.used ?? -.infinity, unit.lastUsed))
            profileNewest[unit.profile] = max(profileNewest[unit.profile] ?? -.infinity, unit.lastUsed)
        }
        // 起点：离这个 profile 最后一次使用（不晚于现在）不到三天再加一天。
        let window = CargoTargetSweep.staleAge + CargoTargetSweep.accessLag
        var kept: Set<String> = []
        var queue: [Int] = []
        var visited: Set<Int> = []
        for (key, value) in pairUsed {
            let latest = min(profileNewest[value.profile] ?? now, now)
            guard value.used > latest - window else { continue }
            kept.insert(key)
            if let index = record[key], visited.insert(index).inserted { queue.append(index) }
        }
        // 顺着依赖走：走得到的都留着（过程宏的 build-dependencies 也在这里面）。
        while let index = queue.popLast() {
            for print in units[index].dependencyPrints {
                for next in byPrint[print] ?? [] where visited.insert(next).inserted {
                    queue.append(next)
                    if let key = pair(units[next]) { kept.insert(key) }
                }
            }
        }
        // 走不到、而且读到了 .fingerprint 的那几组 deps 才删；没有 .fingerprint 或没有 json 的留着。
        var trimmedPairs: Set<String> = []
        var result: [Int] = []
        for (index, unit) in units.enumerated() {
            guard case .deps = unit.kind, let key = pair(unit), !kept.contains(key),
                  let recordIndex = record[key], units[recordIndex].hasRecord else { continue }
            result.append(index)
            trimmedPairs.insert(key)
        }
        for (index, unit) in units.enumerated() {
            if case .fingerprint = unit.kind, let key = pair(unit), trimmedPairs.contains(key) { result.append(index) }
        }
        return result
    }

    /// 这些单元删掉能真正腾出的空间（规矩 6）。
    func trimmableBytes(_ trimmed: [Int]) -> Int64 {
        var total: Int64 = 0
        var linked: [LinkedFile: (seen: Int, links: Int, bytes: Int64)] = [:]
        for index in trimmed {
            total += units[index].singleBytes
            for file in units[index].linked {
                let current = linked[file.file] ?? (0, file.links, file.bytes)
                linked[file.file] = (current.seen + 1, current.links, current.bytes)
            }
        }
        for value in linked.values where value.seen >= value.links { total += value.bytes }
        return total
    }
}

/// 一个一个删，按真正释放的空间计数：删之前链接数是 1 的文件才算（规矩 6、7）。
private struct TreeRemover {
    private(set) var freed: Int64 = 0

    /// 删掉一个文件或整个文件夹（不跟随链接）。全部删干净返回 true。
    mutating func removeTree(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            guard unlink(path) == 0 else { return false }
            if info.st_mode & S_IFMT == S_IFREG, info.st_nlink <= 1 { freed += Int64(info.st_blocks) * 512 }
            return true
        }
        var ok = true
        for name in CargoTargetSweep.directoryNames(path) {
            ok = removeTree(path + "/" + name) && ok
        }
        guard ok else { return false }
        return rmdir(path) == 0
    }
}
