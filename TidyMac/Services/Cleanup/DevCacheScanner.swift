import Darwin
import Foundation

/// 按目录表扫描开发者缓存。只读：只列举和计算大小，不移动任何东西。
struct DevCacheScanner: Sendable {
    struct Input: Sendable {
        /// 已授权并解析好的位置；没授权的位置不在里面，对应的目录表项直接跳过。
        let roots: [DevRoot: URL]
        let runningBundleIDs: Set<String>
        let now: Date
        var catalog: [DevTarget] = DevTargetCatalog.all
        /// 现在有没有编译器或构建工具在运行（规则 14）；只在有需要守卫的项时才问一次。
        /// 默认读内核进程表，读不出来当作有。测试里替换。
        var buildRunning: @Sendable () -> Bool = { TempScanner.isBuildRunning() }
        /// 内核进程表里的所有进程名（用于按父文件夹名守卫的缓存）；只在需要时问一次。
        /// 返回 nil 表示读不出来，按正在运行处理。测试里替换。
        var runningProcesses: @Sendable () -> [String]? = { TempScanner.runningProcessNames() }
        /// 当前用户正在运行的进程可执行文件路径（用于按目录守卫版本文件夹）；只在需要时问一次。
        /// 返回 nil 表示读不出来，按正在运行处理。测试里替换。
        var runningProcessPaths: @Sendable () -> [String]? = { DevCacheScanner.runningExecutablePaths() }
        /// 当前用户正在运行的进程用到的路径（可执行文件与命令行参数路径）；只在需要时问一次。
        /// 返回 nil 表示读不出来，按正在使用处理。测试里替换。
        var runningProcessUsage: @Sendable () -> [ProcessUsage]? = { DevCacheScanner.runningProcessUsages() }
        /// 已授权的整个个人文件夹（Playwright `.links` 检查边界时用；未授权整目录时传 nil）。
        var homeURL: URL? = nil
    }

    /// 计算文件夹占用（可注入，测试用确定的值）。
    var sizer: FolderSizer = { url, isCancelled in DevCacheScanner.allocatedSize(url, isCancelled: isCancelled) }

    /// 深处活动时间最多看这么多项；看不完当作还在用（规则 14）。测试里调小。
    var deepLimit: Int = TempScanner.deepScanLimit
    /// 取整个文件夹里最新的修改时间；看不完、被取消返回 nil。测试里可换。
    var deepWalker: @Sendable (URL, Int, @Sendable () -> Bool) -> Date? = { url, limit, isCancelled in
        TempScanner.deepLastModified(url, limit: limit, isCancelled: isCancelled)
    }

    /// 扫描。`sizeNotices` 为 false 时，只给建议／受保护的位置先不算大小（交给 `measureNotices`）。
    /// 可清理项的大小并行计算。
    func scan(_ input: Input, sizeNotices: Bool = true, isCancelled: @Sendable () -> Bool = { false }) -> DevCleanupReport {
        struct Work { let target: DevTarget; let root: URL; let url: URL; let relative: String }
        var collected: [Work] = []
        for target in input.catalog {
            guard let root = input.roots[target.root] else { continue }
            let urls: [URL]
            if target.layout == .antigravityScratchDerivedData {
                // 这一种要逐层找 DerivedData、再在每个候选项里查 `.git`（每项最多 5 万项）：算真正的磁盘遍历。
                // 和量大小一样受全进程名额约束（不能绕过上限），取消后立刻停下（返回空，下面的结果会被丢掉）。
                let base = target.path == "." ? root : root.appendingPathComponent(target.path, isDirectory: true)
                var found: [URL] = []
                DiskWalk.withPermit(isCancelled: isCancelled) {
                    guard Self.isRealDirectoryPath(base, under: root) else { return }
                    found = Self.antigravityScratchDerivedData(in: base, under: root, isCancelled: isCancelled)
                }
                urls = found
            } else {
                urls = locations(of: target, root: root, now: input.now)
            }
            for url in urls {
                collected.append(Work(target: target, root: root, url: url, relative: homeRelativePath(url, root: root, target: target)))
            }
        }
        let work = collected
        // 并行算大小：都是读元数据，SSD 上并行能快好几倍。
        let sizes = SizeBox(count: work.count)
        let deepResults = DeepActivityBox(count: work.count)
        // 规则 15：DerivedData 的源项目还在不在（读 info.plist，一个很小的文件）。并行读一次，后面复用。
        let orphanWorkspaces = BoolBox(count: work.count)
        let sizer = sizer
        let deepLimit = deepLimit
        let deepWalker = deepWalker
        let now = input.now
        BoundedParallel.forEach(count: work.count, maxConcurrent: DiskWalk.maxParallel, isCancelled: isCancelled) { index in
            if isCancelled() { return }
            let item = work[index]
            // 规则 15：只看目录表写明要看源项目的项。
            if item.target.orphanWorkspaceMinimumAge != nil {
                orphanWorkspaces.set(index, Self.isOrphanWorkspace(at: item.url))
            }
            if case .cleanable = item.target.handling {
                sizes.set(index, sizer(item.url, isCancelled))
                // 规则 14：只对第一层看起来已经够旧的项往深处看（其余的反正不是建议项），共用的编译缓存不看。
                // 规则 15：源项目已经不在的项门槛更低（1 天），所以这里也要用同一个门槛。
                let minimumAge = item.target.minimumAge(orphanWorkspaceMissing: orphanWorkspaces.get(index)) ?? 0
                if item.target.deepActivityScan, !item.target.sharedCacheChildren.contains(item.url.lastPathComponent),
                   now.timeIntervalSince(Self.latestModification(of: item.url)) >= minimumAge, !isCancelled() {
                    let deep = deepWalker(item.url, deepLimit, isCancelled)
                    // 分不清「被取消」和「文件太多没查完」：取消时按没查完处理，调用方本来就会丢掉被取消的结果。
                    deepResults.set(index, deep, cancelled: deep == nil && isCancelled())
                }
            } else if sizeNotices, item.target.measuresSize {
                sizes.set(index, sizer(item.url, isCancelled))
            }
        }
        // 设备支持文件：每个设备型号最新的那个不算建议项（规则 9）。
        var newestForModel: Set<String> = []
        for target in input.catalog where target.layout == .deviceSupport {
            guard let root = input.roots[target.root] else { continue }
            let base = root.appendingPathComponent(target.path, isDirectory: true)
            guard Self.isRealDirectoryPath(base, under: root) else { continue }
            newestForModel.formUnion(Self.newestDeviceSupportPerModel(in: base).map(\.standardizedFileURL.path))
        }

        var candidates: [DevCandidate] = []
        var notices: [DevNotice] = []
        // 规则 14：有编译器或构建工具在运行（读不出来也算）。只问一次，而且只在有需要守卫的项时问。
        var buildRunningCache: Bool?
        func isBuildRunning() -> Bool {
            if let cached = buildRunningCache { return cached }
            let value = input.buildRunning()
            buildRunningCache = value
            return value
        }
        var processNamesCache: [String]??
        func runningProcessNames() -> [String]? {
            if let cached = processNamesCache { return cached }
            let value = input.runningProcesses()
            processNamesCache = .some(value)
            return value
        }
        var processPathsCache: [String]??
        func runningProcessPaths() -> [String]? {
            if let cached = processPathsCache { return cached }
            let value = input.runningProcessPaths()
            processPathsCache = .some(value)
            return value
        }
        var processUsageCache: [ProcessUsage]??
        func runningProcessUsage() -> [ProcessUsage]? {
            if let cached = processUsageCache { return cached }
            let value = input.runningProcessUsage()
            processUsageCache = .some(value)
            return value
        }
        var playwrightUsageCache: [String: PlaywrightUsage] = [:]
        func playwrightUsage(for target: DevTarget, root: URL) -> PlaywrightUsage {
            let key = "\(target.root.rawValue)/\(target.path)"
            if let cached = playwrightUsageCache[key] { return cached }
            let base = target.path == "." ? root : root.appendingPathComponent(target.path, isDirectory: true)
            let usage = Self.playwrightUsage(in: base, roots: input.roots, homeURL: input.homeURL)
            playwrightUsageCache[key] = usage
            return usage
        }
        for (index, item) in work.enumerated() {
            let target = item.target
            switch target.handling {
            case let .cleanable(preselect, _):
                // Go 构建缓存里有非空 fuzz 语料库（或无法确认 fuzz 目录）时不能整项清理：改为只给建议。
                if target.id == "go.buildCache", Self.hasGoFuzzCorpus(at: item.url) {
                    let size = sizes.get(index)
                    notices.append(DevNotice(
                        targetID: target.id,
                        homeRelativePath: item.relative,
                        owner: target.owner,
                        size: size.flatMap { $0 > 0 ? $0 : nil },
                        isProtected: false,
                        command: Self.goBuildCacheAdvisoryCommand,
                        measuresSize: (size ?? 0) > 0
                    ))
                    continue
                }
                let size = sizes.get(index) ?? 0
                guard size > 0 else { continue }   // 没有可腾的空间就不列
                // 规则 15：DerivedData 的源项目已经不存在时，最短闲置时间从 7 天降到 1 天。
                let orphanWorkspace = orphanWorkspaces.get(index)
                let minimumAge = target.minimumAge(orphanWorkspaceMissing: orphanWorkspace) ?? 0
                var modified = Self.latestModification(of: item.url)
                if let within = target.skipIfModifiedWithin, input.now.timeIntervalSince(modified) < within {
                    continue
                }
                var itemLabel = Self.itemLabel(target: target, url: item.url)
                var deepUnchecked = false
                var blocked = target.guardingApps(forItemNamed: item.url.lastPathComponent)
                    .first { input.runningBundleIDs.contains($0) }
                if blocked == nil, target.layout == .playwrightBrowsers {
                    let usage = playwrightUsage(for: target, root: item.root)
                    if usage.blockAll {
                        blocked = DevTarget.playwrightInUseBlock
                        itemLabel = nil
                    } else if let project = usage.usedBy[item.url.lastPathComponent] {
                        blocked = DevTarget.playwrightInUseBlock
                        itemLabel = project
                    }
                }
                if blocked == nil, target.layout == .antigravityScratchDerivedData,
                   Self.isAntigravityConversationRecent(forScratchDerivedData: item.url, root: item.root, now: input.now) {
                    blocked = DevTarget.recentlyUsedBlock
                }
                if blocked == nil, let within = target.blockIfModifiedWithin,
                   input.now.timeIntervalSince(modified) < within {
                    blocked = DevTarget.recentlyUsedBlock
                }
                let isSharedCache = target.sharedCacheChildren.contains(item.url.lastPathComponent)
                if blocked == nil, target.guardsBuildProcesses, isBuildRunning() {
                    blocked = DevTarget.buildRunningBlock
                }
                if blocked == nil, target.guardsAVDLock,
                   Self.isEmulatorRunning(among: runningProcessNames())
                       || Self.isAVDInUse(at: Self.avdDirectory(ofSnapshot: item.url), now: input.now) {
                    blocked = DevTarget.avdInUseBlock
                }
                if blocked == nil, target.guardsParentProcessName {
                    let parentName = item.url.deletingLastPathComponent().lastPathComponent
                    if input.runningBundleIDs.contains(parentName)
                        || Self.isProcessRunning(named: parentName, among: runningProcessNames()) {
                        blocked = DevTarget.processRunningBlock
                    }
                }
                if blocked == nil, target.guardsProcessExecutablePath,
                   Self.isAnyExecutableInside(item.url, paths: runningProcessPaths()) {
                    blocked = DevTarget.processRunningBlock
                }
                if blocked == nil, target.guardsProcessUsage,
                   Self.isFolderInUse(item.url, project: nil, usages: runningProcessUsage()) != false {
                    blocked = DevTarget.processRunningBlock
                }
                // 规则 14：深处最近有改动：当作还在用；文件太多没查完：可以手动选，但不预勾、写明没查完。
                if let deep = deepResults.get(index) {
                    switch deep {
                    case let .latest(date): modified = max(modified, date)
                    case .unchecked: deepUnchecked = true
                    case .cancelled: if blocked == nil { blocked = DevTarget.recentActivityBlock }
                    }
                }
                // 规则 12：工具自己的使用记录也算活动；写了记录文件却一个都找不到，就看不出来，不算建议项。
                var lastActivity: Date? = modified
                if !target.activityMarkers.isEmpty {
                    lastActivity = Self.latestMarkerModification(target.activityMarkers, root: item.root).map { max($0, modified) }
                }
                // 规则 13：每个子文件夹自己的使用记录；三天内用过的不能选。
                if target.childActivityFile != nil {
                    lastActivity = Self.childLastActivity(target: target, url: item.url)
                    if blocked == nil, Self.isRecentlyUsed(target: target, url: item.url, minimumAge: minimumAge, now: input.now) {
                        blocked = DevTarget.recentlyUsedBlock
                    }
                }
                let isOrphan = (target.orphanProjectFile.map { Self.isOrphanProject(at: item.url, file: $0) } ?? false)
                    || orphanWorkspace
                let oldEnough = lastActivity.map { input.now.timeIntervalSince($0) >= minimumAge } ?? false
                if blocked == nil, case .latest = deepResults.get(index), !oldEnough { blocked = DevTarget.recentActivityBlock }
                let keptForModel = newestForModel.contains(item.url.standardizedFileURL.path)
                candidates.append(DevCandidate(
                    targetID: target.id,
                    root: target.root,
                    homeRelativePath: item.relative,
                    owner: target.owner,
                    size: size,
                    modifiedAt: modified,
                    blockedBy: blocked,
                    isPreselected: (preselect || isOrphan) && blocked == nil && oldEnough && !keptForModel && !isSharedCache
                        && !deepUnchecked,
                    label: itemLabel,
                    isOrphan: isOrphan,
                    trashOnly: target.trashOnly,
                    isSharedCache: isSharedCache,
                    deepCheckIncomplete: deepUnchecked
                ))
            case .advisory:
                notices.append(DevNotice(targetID: target.id, homeRelativePath: item.relative, owner: target.owner,
                                          size: sizes.get(index), isProtected: false,
                                          command: target.advisoryCommand(forItemNamed: item.url.lastPathComponent),
                                          measuresSize: target.measuresSize))
            case .protected:
                notices.append(DevNotice(targetID: target.id, homeRelativePath: item.relative, owner: target.owner,
                                          size: sizes.get(index), isProtected: true, command: nil))
            }
        }
        if isCancelled() { return DevCleanupReport(candidates: [], notices: [], scannedAt: input.now) }
        return DevCleanupReport(candidates: candidates, notices: notices, scannedAt: input.now)
    }

    /// 补算建议／受保护位置的大小（并行）。返回 ID → 大小。
    func measureNotices(_ notices: [DevNotice], home: [DevRoot: URL], isCancelled: @Sendable () -> Bool = { false }) -> [String: Int64] {
        let urls: [(String, URL?)] = notices.map { notice in
            guard notice.measuresSize else { return (notice.id, nil) }   // 规则 10
            let rootKey = DevRoot.allCases.first { notice.homeRelativePath == $0.homeRelativePath
                || notice.homeRelativePath.hasPrefix($0.homeRelativePath + "/") }
            guard let rootKey, let root = home[rootKey] else { return (notice.id, nil) }
            let inside = String(notice.homeRelativePath.dropFirst(rootKey.homeRelativePath.count)).trimmingCharacters(in: ["/"])
            return (notice.id, inside.isEmpty ? root : root.appendingPathComponent(inside, isDirectory: true))
        }
        let sizes = SizeBox(count: urls.count)
        let sizer = sizer
        BoundedParallel.forEach(count: urls.count, maxConcurrent: DiskWalk.maxParallel, isCancelled: isCancelled) { index in
            guard !isCancelled(), let url = urls[index].1 else { return }
            let size = sizer(url, isCancelled)
            // 量到一半被取消的大小是截断的，不记。
            if !isCancelled() { sizes.set(index, size) }
        }
        var result: [String: Int64] = [:]
        if isCancelled() { return result }
        for (index, entry) in urls.enumerated() {
            if let size = sizes.get(index) { result[entry.0] = size }
        }
        return result
    }

    // MARK: 位置

    /// 目录表项在磁盘上对应的文件夹。路径上任何一层是符号链接、或目标不是真正的文件夹，都不算（规则 5）。
    func locations(of target: DevTarget, root: URL, now: Date = Date()) -> [URL] {
        let base = target.path == "." ? root : root.appendingPathComponent(target.path, isDirectory: true)
        guard Self.isRealDirectoryPath(base, under: root) else { return [] }
        switch target.layout {
        case .directory:
            return [base]
        case .eachChild:
            return Self.childDirectories(of: base)
        case .deviceSupport:
            return Self.olderDeviceSupport(in: base)
        case let .matchingChildren(prefixes, subpath):
            return Self.childDirectories(of: base)
                .filter { child in prefixes.contains { child.lastPathComponent.hasPrefix($0) } }
                .map { $0.appendingPathComponent(subpath, isDirectory: true) }
                .filter { Self.isRealDirectoryPath($0, under: root) }
        case let .childrenWithSuffix(suffix):
            return Self.childDirectories(of: base).filter {
                $0.lastPathComponent.hasSuffix(suffix) && $0.lastPathComponent.count > suffix.count
            }
        case let .childrenWithSuffixSubpath(suffix, subpath):
            return Self.childDirectories(of: base)
                .filter { $0.lastPathComponent.hasSuffix(suffix) && $0.lastPathComponent.count > suffix.count }
                .map { $0.appendingPathComponent(subpath, isDirectory: true) }
                .filter { Self.isRealDirectoryPath($0, under: root) }
        case let .childrenNotIn(deviceSets):
            guard let known = Self.knownDeviceUDIDs(in: deviceSets, under: root) else { return [] }
            return Self.childDirectories(of: base).filter { child in
                let name = child.lastPathComponent
                return SimulatorScanner.isUDID(name) && !known.contains(name.uppercased())
            }
        case let .grandchildNamed(name, excludingPrefixes):
            return Self.childDirectories(of: base)
                .filter { child in !excludingPrefixes.contains { child.lastPathComponent.hasPrefix($0) } }
                .map { $0.appendingPathComponent(name, isDirectory: true) }
                .filter { Self.isRealDirectoryPath($0, under: root) }
        case let .namedChildren(names):
            return names.sorted().compactMap { name in
                guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("..") else { return nil }
                let file = base.appendingPathComponent(name, isDirectory: false)
                return Self.isRealRegularFilePath(file, under: root) ? file : nil
            }
        case let .versionedDirsExcludingSymlinkTargets(symlinks, includeHiddenOlderThan):
            guard let active = Self.activeVersionDirNames(in: base, root: root, symlinks: symlinks),
                  !active.isEmpty else { return [] }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
            return names.sorted().compactMap { name in
                if active.contains(name) { return nil }
                let child = base.appendingPathComponent(name, isDirectory: true)
                guard (try? FileInspection.fileType(at: child)) == .directory else { return nil }
                if name.hasPrefix(".") {
                    guard now.timeIntervalSince(Self.latestModification(of: child)) >= includeHiddenOlderThan else { return nil }
                }
                return child
            }
        case .playwrightBrowsers:
            return Self.childDirectories(of: base).filter { Self.isPlaywrightBrowserDirectoryName($0.lastPathComponent) }
        case .antigravityScratchDerivedData:
            return Self.antigravityScratchDerivedData(in: base, under: root)
        case .eachChildExceptNewest:
            return Self.allButNewest(Self.childDirectories(of: base))
        case let .childrenMatching(pattern):
            return Self.childDirectories(of: base).filter {
                $0.lastPathComponent.range(of: pattern, options: .regularExpression) != nil
            }
        case .electronCaches:
            // 规则 7：只认写明的缓存子目录；Partitions 下每个分区同样只认这几个。
            let partitions = base.appendingPathComponent("Partitions", isDirectory: true)
            let owners = [base] + (Self.isRealDirectoryPath(partitions, under: root) ? Self.childDirectories(of: partitions) : [])
            return owners.flatMap { owner in
                DevTarget.electronCacheSubpaths.map { owner.appendingPathComponent($0, isDirectory: true) }
            }
            .filter { Self.isRealDirectoryPath($0, under: root) }
        }
    }

    /// 比文件夹名更好认的名字：npx 的文件夹名是哈希，包名在它的 package.json 里。
    static func itemLabel(target: DevTarget, url: URL) -> String? {
        guard target.id == "npm.npx" else { return nil }
        let file = url.appendingPathComponent("package.json")
        guard (try? FileInspection.fileType(at: file)) == .regular,
              let data = try? Data(contentsOf: file), data.count < 256 * 1024,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dependencies = json["dependencies"] as? [String: Any], !dependencies.isEmpty
        else { return nil }
        return dependencies.keys.sorted().joined(separator: ", ")
    }

    /// 读若干设备目录里的文件夹名（大写 UDID），不解析 plist。
    /// 某个目录不存在（ENOENT）当作空；存在却是符号链接、不是文件夹或读不了内容则返回 nil（不确定就不动）。
    static func knownDeviceUDIDs(in relativePaths: [String], under root: URL) -> Set<String>? {
        var known: Set<String> = []
        for relative in relativePaths {
            let dir = root.appendingPathComponent(relative, isDirectory: true)
            guard isRealOrMissingDirectoryPath(dir, under: root) else { return nil }
            guard (try? FileInspection.fileType(at: dir)) == .directory else { continue }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
            for name in names where SimulatorScanner.isUDID(name) {
                known.insert(name.uppercased())
            }
        }
        return known
    }

    private static func isRealOrMissingDirectoryPath(_ url: URL, under root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path == rootPath || path.hasPrefix(rootPath + "/") else { return false }
        var current = root.standardizedFileURL
        guard (try? FileInspection.fileType(at: current)) == .directory else { return false }
        let rest = path == rootPath ? "" : String(path.dropFirst(rootPath.count + 1))
        for component in rest.split(separator: "/") {
            guard component != "..", component != "." else { return false }
            current.appendPathComponent(String(component), isDirectory: true)
            do {
                guard try FileInspection.fileType(at: current) == .directory else { return false }
            } catch let error as POSIXError where error.code == .ENOENT {
                return true
            } catch {
                return false
            }
        }
        return true
    }

    // l10n:data
    static let goBuildCacheAdvisoryCommand = "go clean -cache"

    /// Go 构建缓存（`Caches/go-build`）里是否存在非空的真实 `fuzz` 目录，或无法安全读取。
    /// `go test -fuzz` 生成的语料库不会重新生成；读不出、`fuzz` 不是真目录（如符号链接）时保守返回 true。
    static func hasGoFuzzCorpus(at url: URL) -> Bool {
        let fuzzURL = url.appendingPathComponent("fuzz", isDirectory: false) // l10n:data
        var info = stat()
        errno = 0
        let rc = fuzzURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return lstat(path, &info)
        }
        if rc != 0 {
            return errno != ENOENT
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return true }
        let fd = fuzzURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { return true }
        guard let dir = fdopendir(fd) else {
            close(fd)
            return true
        }
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                // errno != 0 说明读取出错：保守当作有语料库。
                return errno != 0
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            if name != "." && name != ".." {
                return true
            }
        }
    }

    // l10n:data-begin
    static let avdLockFile = "multiinstance.lock"
    static let avdHardwareINI = "hardware-qemu.ini"
    // l10n:data-end
    /// Android 模拟器锁文件或硬件配置在一小时内改过，保守地当作正在使用。
    static let avdRecentActivityWindow: TimeInterval = 3_600

    /// `<名字>.avd/snapshots/default_boot` → `<名字>.avd`。
    static func avdDirectory(ofSnapshot url: URL) -> URL {
        url.deletingLastPathComponent().deletingLastPathComponent()
    }

    /// 有没有 Android 模拟器的进程（qemu-system-…）；进程表读不出来当作有。
    static func isEmulatorRunning(among names: [String]?) -> Bool {
        names?.contains { $0.hasPrefix("qemu-system") } ?? true // l10n:data
    }

    /// Android 模拟器是否正在使用（或无法确认没有在用）：
    /// 1. `multiinstance.lock` 和 `hardware-qemu.ini` 任一是符号链接、异常或一小时内改过（`lstat`，不跟随链接）；
    /// 2. 对 `multiinstance.lock` 试加非阻塞排他锁 `flock(LOCK_EX | LOCK_NB)`，打不开、不是普通文件或拿不到锁都当作在用。
    static func isAVDInUse(at avdDirectory: URL, now: Date) -> Bool {
        let lockURL = avdDirectory.appendingPathComponent(avdLockFile)
        if isAVDFileRecentOrSuspicious(lockURL, required: true, now: now) {
            return true
        }
        if isAVDFileRecentOrSuspicious(avdDirectory.appendingPathComponent(avdHardwareINI), required: false, now: now) {
            return true
        }
        let fd = lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return true }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return true }
        _ = flock(fd, LOCK_UN)
        return false
    }

    private static func isAVDFileRecentOrSuspicious(_ url: URL, required: Bool, now: Date) -> Bool {
        var info = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        if rc != 0 {
            if !required, errno == ENOENT { return false }
            return true
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return true }
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        return now.timeIntervalSince(modified) < avdRecentActivityWindow
    }

    /// 进程名列表里有没有和 `processName` 匹配的（内核 `p_comm` 最多保留 `MAXCOMLEN` 字节，超长的按前缀比对）。
    /// `names` 为 nil（进程表读不出来）时返回 true（保守：当作在运行）。
    static func isProcessRunning(named processName: String, among names: [String]?) -> Bool {
        guard let names else { return true }
        return names.contains { name in
            name == processName
                || (name.utf8.count >= Int(MAXCOMLEN) && processName.hasPrefix(name))
        }
    }

    /// 读取当前用户所有正在运行进程的可执行文件路径（`sysctl` + `proc_pidpath`）。
    /// 进程表读不出、或连自身进程的路径都读不出（如被沙盒拦截）时返回 nil（保守：当作在用）。
    static func runningExecutablePaths() -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var capacity = size + size / 4 + MemoryLayout<kinfo_proc>.stride * 16
        var buffer = [UInt8](repeating: 0, count: capacity)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &capacity, nil, 0) == 0 else { return nil }
        let count = capacity / MemoryLayout<kinfo_proc>.stride
        guard count > 0 else { return nil }
        let myUID = getuid()
        let myPID = getpid()
        var sawSelf = false
        var denied = false
        var paths: [String] = []
        buffer.withUnsafeBytes { raw in
            for index in 0..<count {
                let info = raw.loadUnaligned(fromByteOffset: index * MemoryLayout<kinfo_proc>.stride, as: kinfo_proc.self)
                guard info.kp_eproc.e_ucred.cr_uid == myUID else { continue }
                let pid = info.kp_proc.p_pid
                if pid <= 0 { continue }
                var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
                errno = 0
                let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
                if length > 0 {
                    let path = pathBuffer.withUnsafeBufferPointer { ptr -> String in
                        String(cString: ptr.baseAddress!)
                    }
                    if pid == myPID { sawSelf = true }
                    paths.append(URL(fileURLWithPath: path).standardizedFileURL.path)
                } else if errno == EPERM || errno == EACCES {
                    denied = true
                }
            }
        }
        // 有进程不让看（沙盒）：不知道它从哪里运行，不能说「没在用」。已经退出的（ESRCH）不算。
        guard sawSelf, !denied else { return nil }
        return paths
    }

    /// 任一正在运行进程的可执行文件路径是否落在 `directory` 里。`paths` 为 nil 时保守返回 true。
    static func isAnyExecutableInside(_ directory: URL, paths: [String]?) -> Bool {
        guard let paths else { return true }
        let prefixes = pathAliases(for: directory)
        return paths.contains { raw in
            let path = URL(fileURLWithPath: raw).standardizedFileURL.path
            return prefixes.contains { prefix in path == prefix || path.hasPrefix(prefix + "/") }
        }
    }

    // MARK: 进程用到的路径（.venv、node_modules 的在用判断）

    /// 一个正在运行的进程用到的路径：可执行文件、命令行参数里的路径、工作目录。
    ///
    /// 光看可执行文件路径不够：`.venv/bin/python` 默认是指向外面解释器的符号链接，`node` 也在 node_modules 外面，
    /// 所以「这个虚拟环境／依赖文件夹正在被用」只能靠参数和工作目录看出来。
    struct ProcessUsage: Sendable, Equatable {
        let executable: String
        let argumentPaths: [String]
        let workingDirectory: String?

        var executableName: String { (executable as NSString).lastPathComponent }
    }

    /// `KERN_PROCARGS2` 缓冲区里读出来的可执行文件路径和参数。
    struct ProcessArguments: Sendable, Equatable {
        let executable: String
        let arguments: [String]
    }

    /// 解析 `KERN_PROCARGS2` 的缓冲区：先是 `Int32` 的 argc，然后是可执行文件路径，再正好是 argc 个参数；
    /// 参数后面是环境变量。这里只读到最后一个参数为止，环境变量绝不读取、保存或打印。
    ///
    /// 只在可执行文件路径之后跳过填充的空字节；从第一个参数开始，每个参数严格到下一个空字节为止，
    /// 空字符串也算一个参数，避免中间的空参数导致整体错位读进环境变量。
    /// 若可执行文件路径后有多个空字节，仅靠字节流无法区分填充与空的 `argv[0]`；
    /// 此时保守地去掉末尾形如 `NAME=VALUE` 的环境变量条目，宁可少读，也绝不把环境变量当成参数。
    /// 缓冲区截断、argc 不合理（≤ 0 或比缓冲区还大）时返回 nil。
    static func parseArguments(_ buffer: [UInt8]) -> ProcessArguments? {
        guard buffer.count > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: Int32.self) }
        guard argc > 0, Int(argc) <= buffer.count else { return nil }
        var index = MemoryLayout<Int32>.size
        // 可执行文件路径：前面可能有空字节。
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        guard index < buffer.count, let execEnd = buffer[index...].firstIndex(of: 0) else { return nil }
        let executable = String(decoding: buffer[index..<execEnd], as: UTF8.self)
        guard !executable.isEmpty else { return nil }
        // 只在可执行文件路径之后跳过结尾空字节和填充的空字节。
        index = execEnd
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        let paddingNulCount = index - execEnd
        var arguments: [String] = []
        arguments.reserveCapacity(Int(argc))
        for _ in 0..<Int(argc) {
            // 从第一个参数起严格到下一个空字节为止，空字符串也算一个参数，不跳过连续空字节。
            guard index < buffer.count, let end = buffer[index...].firstIndex(of: 0) else { return nil }
            arguments.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        // 有多余的空字节时，填充与空的 argv[0] 无法区分：保守去掉末尾形如环境变量（NAME=VALUE）的条目。
        if paddingNulCount > 1 {
            while let last = arguments.last, isEnvironmentEntry(last) {
                arguments.removeLast()
            }
        }
        return ProcessArguments(executable: executable, arguments: arguments)
    }

    /// 是否形如 POSIX 环境变量条目（`NAME=VALUE`，名称以 ASCII 字母或下划线开头，只含字母、数字、下划线）。
    /// `--flag=/path` 以 `-` 开头，不会被误判。
    private static func isEnvironmentEntry(_ value: String) -> Bool {
        guard let equals = value.firstIndex(of: "=") else { return false }
        let name = value[..<equals]
        guard let first = name.utf8.first, isASCIIAlpha(first) || first == 95 else { return false }
        return name.utf8.allSatisfy { isASCIIAlpha($0) || ($0 >= 48 && $0 <= 57) || $0 == 95 }
    }

    private static func isASCIIAlpha(_ byte: UInt8) -> Bool {
        (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
    }

    /// 参数里像是路径的那些：`--flag=/path` 取等号后面；以 `/` 开头的原样；
    /// 带 `/` 的相对路径用进程的工作目录补全。其余（子命令、开关、不含 `/` 的名字）不算路径。
    static func argumentPaths(_ arguments: [String], workingDirectory: String?) -> [String] {
        var paths: [String] = []
        for argument in arguments {
            var value = argument
            if value.hasPrefix("-"), let equals = value.firstIndex(of: "=") {
                value = String(value[value.index(after: equals)...])
            }
            guard !value.isEmpty, !value.hasPrefix("-") else { continue }
            if value.hasPrefix("/") {
                paths.append(URL(fileURLWithPath: value).standardizedFileURL.path)
            } else if value.contains("/"), let workingDirectory, workingDirectory.hasPrefix("/") {
                let base = URL(fileURLWithPath: workingDirectory, isDirectory: true)
                paths.append(URL(fileURLWithPath: value, relativeTo: base).standardizedFileURL.path)
            }
        }
        return paths
    }

    /// 读取当前用户所有进程用到的路径（`proc_pidpath` + `KERN_PROCARGS2` + `PROC_PIDVNODEPATHINFO`）。
    /// 进程表读不出来、或某个进程的可执行文件路径不让看（如被沙盒拦截）时返回 nil（保守：当作在用）。
    /// 单个进程的参数读不出来只当作「没有证据」，不影响其他进程。
    static func runningProcessUsages() -> [ProcessUsage]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var capacity = size + size / 4 + MemoryLayout<kinfo_proc>.stride * 16
        var buffer = [UInt8](repeating: 0, count: capacity)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &capacity, nil, 0) == 0 else { return nil }
        let count = capacity / MemoryLayout<kinfo_proc>.stride
        guard count > 0 else { return nil }
        let myUID = getuid()
        let myPID = getpid()
        var sawSelf = false
        var denied = false
        var usages: [ProcessUsage] = []
        buffer.withUnsafeBytes { raw in
            for index in 0..<count {
                let info = raw.loadUnaligned(fromByteOffset: index * MemoryLayout<kinfo_proc>.stride, as: kinfo_proc.self)
                guard info.kp_eproc.e_ucred.cr_uid == myUID else { continue }
                let pid = info.kp_proc.p_pid
                if pid <= 0 { continue }
                var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
                errno = 0
                let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
                guard length > 0 else {
                    if errno == EPERM || errno == EACCES { denied = true }
                    continue
                }
                let executable = pathBuffer.withUnsafeBufferPointer { ptr in String(cString: ptr.baseAddress!) }
                if pid == myPID { sawSelf = true }
                let workingDirectory = processWorkingDirectory(pid: pid)
                let arguments = processArguments(pid: pid)?.arguments ?? []
                usages.append(ProcessUsage(
                    executable: URL(fileURLWithPath: executable).standardizedFileURL.path,
                    argumentPaths: argumentPaths(arguments, workingDirectory: workingDirectory),
                    workingDirectory: workingDirectory
                ))
            }
        }
        // 有进程不让看：不知道它从哪里运行，不能说「没在用」。
        guard sawSelf, !denied else { return nil }
        return usages
    }

    /// 一个进程的参数（`KERN_PROCARGS2`）；读不出来返回 nil（只当作没有证据）。
    private static func processArguments(pid: pid_t) -> ProcessArguments? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        var length = size
        guard sysctl(&mib, UInt32(mib.count), &buffer, &length, nil, 0) == 0, length > 0 else { return nil }
        return parseArguments(Array(buffer[0..<min(length, size)]))
    }

    /// 一个进程的工作目录（`PROC_PIDVNODEPATHINFO`）；读不出来返回 nil。
    private static func processWorkingDirectory(pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw -> String in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: base)
        }
        return path.isEmpty ? nil : path
    }

    /// `.venv`、`node_modules` 是否正在被某个进程用到：可执行文件、参数里的路径落在文件夹里，
    /// 或者某个 python/node/bun/deno 进程的工作目录在项目里。`usages` 为 nil（进程表读不出来）时返回 nil（不能确认）。
    static func isFolderInUse(_ folder: URL, project: URL?, usages: [ProcessUsage]?) -> Bool? {
        guard let usages else { return nil }
        let folderAliases = folderPathAliases(folder)
        let projectAliases = project.map(folderPathAliases) ?? []
        func inside(_ path: String, _ aliases: [String]) -> Bool {
            aliases.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        for usage in usages {
            if inside(URL(fileURLWithPath: usage.executable).standardizedFileURL.path, folderAliases) { return true }
            if usage.argumentPaths.contains(where: { inside($0, folderAliases) }) { return true }
            // 解释器本身在文件夹外（`.venv/bin/python` 是符号链接、node 在 node_modules 外）：
            // 看它是不是从这个项目里启动的。
            guard isInterpreterName(usage.executableName), let workingDirectory = usage.workingDirectory,
                  !projectAliases.isEmpty else { continue }
            if inside(URL(fileURLWithPath: workingDirectory).standardizedFileURL.path, projectAliases) { return true }
        }
        return false
    }

    /// python、Python3.12、node、bun、deno（大小写不敏感，框架版 Python.app 的可执行文件叫 `Python`；`node-gyp` 之类不算）。
    static func isInterpreterName(_ name: String) -> Bool {
        let lower = name.lowercased()
        for base in interpreterNames {
            if lower == base { return true }
            guard lower.hasPrefix(base) else { continue }
            let rest = lower.dropFirst(base.count)
            if base == "python", !rest.isEmpty, rest.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) { return true }
        }
        return false
    }

    // l10n:data
    private static let interpreterNames = ["python", "node", "bun", "deno"]

    /// 目录的别名：标准路径、解析符号链接后的路径，以及 `/private` 的写法（测试临时目录常见）。
    /// 只解析文件夹本身，不解析里面的东西（`.venv/bin/python` 那个链接不能跟）。
    private static func folderPathAliases(_ url: URL) -> [String] {
        var aliases = pathAliases(for: url)
        for alias in pathAliases(for: url.resolvingSymlinksInPath()) where !aliases.contains(alias) {
            aliases.append(alias)
        }
        return aliases
    }

    /// 同时考虑 `/var` 与 `/private/var`（测试临时目录常见），不跟随 `directory` 本身的链接。
    private static func pathAliases(for url: URL) -> [String] {
        let std = url.standardizedFileURL.path
        var aliases = [std]
        if std.hasPrefix("/private/") {
            aliases.append(String(std.dropFirst("/private".count)))
        } else if std.hasPrefix("/var/") || std.hasPrefix("/tmp/") {
            aliases.append("/private" + std)
        }
        return aliases
    }

    /// 从指定的符号链接（相对 `root`）单跳 `readlink` 解析出正在使用的版本目录名集合。
    /// 任一存在的符号链接读失败或指向 `versions` 之外，或一个有效链接都没有时，返回 nil（保守不猜最新）。
    static func activeVersionDirNames(in versions: URL, root: URL, symlinks: [String]) -> Set<String>? {
        let versionPrefixes = pathAliases(for: versions)
        var active: Set<String> = []
        for rel in symlinks {
            let linkURL = root.appendingPathComponent(rel)
            var info = stat()
            guard lstat(linkURL.path, &info) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { continue }
                return nil
            }
            guard (info.st_mode & S_IFMT) == S_IFLNK else { return nil }
            guard let target = readlinkSingleHop(at: linkURL.path), !target.isEmpty else { return nil }
            let resolved: String
            if target.hasPrefix("/") {
                resolved = URL(fileURLWithPath: target).standardizedFileURL.path
            } else {
                resolved = URL(fileURLWithPath: target, relativeTo: linkURL.deletingLastPathComponent()).standardizedFileURL.path
            }
            guard let matchPrefix = versionPrefixes.first(where: { resolved.hasPrefix($0 + "/") }) else {
                return nil
            }
            let rest = resolved.dropFirst(matchPrefix.count + 1)
            guard let first = rest.split(separator: "/").first, !first.isEmpty, first != ".", first != ".." else {
                return nil
            }
            active.insert(String(first))
        }
        return active.isEmpty ? nil : active
    }

    private static func readlinkSingleHop(at path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink(path, &buffer, Int(PATH_MAX))
        guard length > 0, length <= Int(PATH_MAX) else { return nil }
        buffer[length] = 0
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    // MARK: Playwright 浏览器修订版

    static func isPlaywrightBrowserDirectoryName(_ name: String) -> Bool {
        name.range(of: #"^(chromium|chromium_headless_shell|ffmpeg|webkit)-[0-9]+$"#, options: .regularExpression) != nil
    }

    struct PlaywrightUsage: Sendable, Equatable {
        /// 任一链接不可读、格式错误、无法核对或位于授权目录外时为 true：保守地全部当作在用。
        let blockAll: Bool
        /// 「浏览器目录名 → 使用它的项目名」。
        let usedBy: [String: String]
    }

    static func playwrightUsage(in base: URL, roots: [DevRoot: URL], homeURL: URL?) -> PlaywrightUsage {
        let linksDir = base.appendingPathComponent(".links", isDirectory: true)
        guard isRealDirectoryPath(linksDir, under: base) else {
            return PlaywrightUsage(blockAll: true, usedBy: [:])
        }
        guard let linkNames = try? FileManager.default.contentsOfDirectory(atPath: linksDir.path) else {
            return PlaywrightUsage(blockAll: true, usedBy: [:])
        }
        var grantedPrefixes: [String] = []
        if let homeURL {
            grantedPrefixes.append(contentsOf: pathAliases(for: homeURL))
        } else {
            for rootURL in roots.values {
                grantedPrefixes.append(contentsOf: pathAliases(for: rootURL))
            }
        }
        var usedBy: [String: String] = [:]
        for linkName in linkNames.sorted() {
            let linkFile = linksDir.appendingPathComponent(linkName)
            guard (try? FileInspection.fileType(at: linkFile)) == .regular,
                  let text = readSmallRegularFile(linkFile, limit: 4_096) else {
                return PlaywrightUsage(blockAll: true, usedBy: [:])
            }
            let targetPath = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard targetPath.hasPrefix("/"), targetPath.count > 1,
                  !targetPath.contains("\0"), !targetPath.contains("\n") else {
                return PlaywrightUsage(blockAll: true, usedBy: [:])
            }
            var info = stat()
            if lstat(targetPath, &info) != 0 {
                if errno == ENOENT || errno == ENOTDIR { continue }
                return PlaywrightUsage(blockAll: true, usedBy: [:])
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                return PlaywrightUsage(blockAll: true, usedBy: [:])
            }
            let normalizedTarget = URL(fileURLWithPath: targetPath).standardizedFileURL.path
            guard grantedPrefixes.contains(where: { normalizedTarget == $0 || normalizedTarget.hasPrefix($0 + "/") }) else {
                return PlaywrightUsage(blockAll: true, usedBy: [:])
            }
            let browsersFile = URL(fileURLWithPath: normalizedTarget, isDirectory: true)
                .appendingPathComponent("browsers.json")
            guard (try? FileInspection.fileType(at: browsersFile)) == .regular,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: browsersFile.path),
                  let fileSize = attrs[.size] as? NSNumber, fileSize.intValue <= 256 * 1024,
                  let data = try? Data(contentsOf: browsersFile),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let browsers = json["browsers"] as? [[String: Any]] else {
                return PlaywrightUsage(blockAll: true, usedBy: [:])
            }
            let project = playwrightProjectName(forPackagePath: normalizedTarget)
            for entry in browsers {
                guard let name = entry["name"] as? String, !name.isEmpty,
                      let revision = entry["revision"] as? String, !revision.isEmpty else {
                    return PlaywrightUsage(blockAll: true, usedBy: [:])
                }
                let dirName = name.replacingOccurrences(of: "-", with: "_") + "-" + revision
                if usedBy[dirName] == nil {
                    usedBy[dirName] = project
                }
            }
        }
        return PlaywrightUsage(blockAll: false, usedBy: usedBy)
    }

    private static func playwrightProjectName(forPackagePath path: String) -> String {
        let components = path.split(separator: "/").map(String.init)
        if let index = components.firstIndex(of: "node_modules"), index > 0 {
            return components[index - 1]
        }
        return components.last ?? path
    }

    // MARK: Antigravity brain/*/scratch 中的 Xcode DerivedData

    /// 所属对话数据库在这么久内改过就认为对话仍活跃，不让清理。
    static let antigravityConversationActiveWindow: TimeInterval = 3_600

    static func antigravityScratchDerivedData(in geminiRoot: URL, under root: URL,
                                              isCancelled: @Sendable () -> Bool = { false }) -> [URL] {
        var found: [URL] = []
        for toolDir in childDirectories(of: geminiRoot)
        where toolDir.lastPathComponent.hasPrefix("antigravity") {
            if isCancelled() { return [] }
            let brain = toolDir.appendingPathComponent("brain", isDirectory: true)
            guard isRealDirectoryPath(brain, under: root) else { continue }
            for session in childDirectories(of: brain) {
                if isCancelled() { return [] }
                let scratch = session.appendingPathComponent("scratch", isDirectory: true)
                guard isRealDirectoryPath(scratch, under: root) else { continue }
                for child in childDirectories(of: scratch) {
                    if isCancelled() { return [] }
                    if ProjectArtifactScanner.isXcodeDerivedData(child, project: scratch) {
                        if !containsGitEntry(child, isCancelled: isCancelled) { found.append(child) }
                    } else {
                        for grand in childDirectories(of: child) {
                            if isCancelled() { return [] }
                            if ProjectArtifactScanner.isXcodeDerivedData(grand, project: scratch),
                               !containsGitEntry(grand, isCancelled: isCancelled) {
                                found.append(grand)
                            }
                        }
                    }
                }
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// 单个候选项是否仍然符合 Antigravity scratch DerivedData 的条件（清理前逐项核对用）。
    ///
    /// 不能再调 `antigravityScratchDerivedData(in:under:)`：那会把每一份 scratch 下的 DerivedData 都重走一遍，
    /// 选 K 项、总共有 N 个文件夹时就是 K×N 次整树遍历。这里只看这一个路径：
    /// `<root>/<antigravity*>/brain/<id>/scratch[/<中间一层>]/<DerivedData>`，每一层都是真正的文件夹，
    /// 结构像 Xcode 的 DerivedData，而且里面没有 `.git`。
    static func isAntigravityScratchDerivedDataCandidate(_ url: URL, root: URL,
                                                        isCancelled: @Sendable () -> Bool = { false }) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { return false }
        let parts = path.dropFirst(rootPath.count + 1).split(separator: "/").map(String.init)
        // <antigravity*>/brain/<id>/scratch/<项> 或 <antigravity*>/brain/<id>/scratch/<中间一层>/<项>
        guard parts.count == 5 || parts.count == 6,
              parts[0].hasPrefix("antigravity"), parts[1] == "brain", parts[3] == "scratch" else { return false }
        guard isRealDirectoryPath(url, under: root) else { return false }
        let scratch = root.appendingPathComponent(parts[0], isDirectory: true)
            .appendingPathComponent(parts[1], isDirectory: true)
            .appendingPathComponent(parts[2], isDirectory: true)
            .appendingPathComponent(parts[3], isDirectory: true)
        guard ProjectArtifactScanner.isXcodeDerivedData(url, project: scratch) else { return false }
        if parts.count == 6 {
            // 多出来的一层也必须是真正的文件夹（不是符号链接），否则这条路径其实不在 scratch 下面。
            guard isRealDirectoryPath(url.deletingLastPathComponent(), under: root) else { return false }
        }
        return !containsGitEntry(url, isCancelled: isCancelled)
    }

    /// 检查目录内是否包含任何 `.git` 文件或文件夹；走不完、出错或中途被取消时保守返回 true（跳过）。
    static func containsGitEntry(_ directory: URL, limit: Int = TempScanner.deepScanLimit,
                                 isCancelled: @Sendable () -> Bool = { false }) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.nameKey],
            options: [],
            errorHandler: { _, _ in false }
        ) else { return true }
        var seen = 0
        for case let url as URL in enumerator {
            if isCancelled() { return true }
            seen += 1
            if seen > limit { return true }
            if url.lastPathComponent == ".git" { return true }
        }
        return false
    }

    /// 从 `.../<antigravity*>/brain/<uuid>/scratch/...` 找到所属 `<antigravity*>/conversations/<uuid>.db`（含 `-wal`、`-shm`），
    /// 若任一在一小时内改过或为符号链接，返回 true（保守当作对话仍活跃）。
    static func isAntigravityConversationRecent(forScratchDerivedData url: URL, root: URL, now: Date) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { return true }
        let parts = path.dropFirst(rootPath.count + 1).split(separator: "/").map(String.init)
        guard parts.count >= 5, parts[0].hasPrefix("antigravity"), parts[1] == "brain", parts[3] == "scratch" else {
            return true
        }
        let conversations = root.appendingPathComponent(parts[0], isDirectory: true)
            .appendingPathComponent("conversations", isDirectory: true)
        var convStat = stat()
        if lstat(conversations.path, &convStat) != 0 {
            return !(errno == ENOENT || errno == ENOTDIR)
        }
        guard (convStat.st_mode & S_IFMT) == S_IFDIR else { return true }
        let sessionID = parts[2]
        for suffix in [".db", ".db-wal", ".db-shm"] {
            let dbFile = conversations.appendingPathComponent(sessionID + suffix)
            var info = stat()
            if lstat(dbFile.path, &info) != 0 {
                if errno == ENOENT || errno == ENOTDIR { continue }
                return true
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else { return true }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            if now.timeIntervalSince(modified) < antigravityConversationActiveWindow { return true }
        }
        return false
    }

    /// 去掉最近改动的那个（同样新的都保留）。只有一个时什么都不剩（规则 8）。
    static func allButNewest(_ children: [URL]) -> [URL] {
        let dated = children.map { ($0, latestModification(of: $0)) }
        guard let newest = dated.map(\.1).max() else { return [] }
        return dated.filter { $0.1 < newest }.map(\.0)
    }

    private func homeRelativePath(_ url: URL, root: URL, target: DevTarget) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        let inside = path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : ""
        return inside.isEmpty ? target.root.homeRelativePath : target.root.homeRelativePath + "/" + inside
    }

    /// 从 `root` 到 `url` 的每一层都存在、都是真正的文件夹（不是符号链接）。
    static func isRealDirectoryPath(_ url: URL, under root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path == rootPath || path.hasPrefix(rootPath + "/") else { return false }
        var current = root.standardizedFileURL
        guard (try? FileInspection.fileType(at: current)) == .directory else { return false }
        let rest = path == rootPath ? "" : String(path.dropFirst(rootPath.count + 1))
        for component in rest.split(separator: "/") {
            guard component != "..", component != "." else { return false }
            current.appendPathComponent(String(component), isDirectory: true)
            guard (try? FileInspection.fileType(at: current)) == .directory else { return false }
        }
        return true
    }

    /// 从 `root` 到父目录的每一层都是真正的文件夹，且目标本身是真正的普通文件（不是符号链接）。
    static func isRealRegularFilePath(_ url: URL, under root: URL) -> Bool {
        let parent = url.deletingLastPathComponent()
        guard isRealDirectoryPath(parent, under: root) else { return false }
        return (try? FileInspection.fileType(at: url)) == .regular
    }

    static func childDirectories(of url: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.sorted()
            .filter { !$0.hasPrefix(".") }
            .map { url.appendingPathComponent($0, isDirectory: true) }
            .filter { (try? FileInspection.fileType(at: $0)) == .directory }
    }

    // MARK: 设备支持文件

    /// 「iPhone15,2 18.1 (22B83)」「17.4 (21E213)」里的系统版本。认不出版本的返回 nil。
    static func deviceSupportVersion(_ name: String) -> [Int]? {
        guard let match = name.range(of: #"(?<![\d,])\d+\.\d+(\.\d+)?(?=\s*\()"#, options: .regularExpression)
            ?? name.range(of: #"(?<![\d,])\d+\.\d+(\.\d+)?"#, options: .regularExpression)
        else { return nil }
        return name[match].split(separator: ".").compactMap { Int($0) }
    }

    /// 设备型号：名字里第一个空格前的部分（「iPhone18,2 26.6 (23G80)」→「iPhone18,2」）。
    /// 老版本 Xcode 的文件夹没有型号（「17.4 (21E213)」），这些算作同一组「」。
    static func deviceSupportModel(_ name: String) -> String {
        let first = name.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        return first.contains(where: \.isLetter) ? first : ""
    }

    /// 除了最新系统版本之外的设备支持文件（不分型号，规则 9）。认不出版本的一律保留（不确定就不动）。
    static func olderDeviceSupport(in url: URL) -> [URL] {
        let children = childDirectories(of: url)
        let versions = children.compactMap { child in deviceSupportVersion(child.lastPathComponent).map { (child, $0) } }
        guard let newest = versions.map(\.1).max(by: { $0.lexicographicallyPrecedes($1) }) else { return [] }
        return versions.filter { $0.1.lexicographicallyPrecedes(newest) }.map(\.0)
    }

    /// 每个设备型号最新版本的设备支持文件：这台设备下次连上调试还要用，不算建议项（规则 9）。
    static func newestDeviceSupportPerModel(in url: URL) -> [URL] {
        let versions = childDirectories(of: url).compactMap { child in
            deviceSupportVersion(child.lastPathComponent).map { (url: child, version: $0, model: deviceSupportModel(child.lastPathComponent)) }
        }
        return Dictionary(grouping: versions, by: \.model).values.flatMap { group -> [URL] in
            guard let newest = group.map(\.version).max(by: { $0.lexicographicallyPrecedes($1) }) else { return [] }
            return group.filter { $0.version == newest }.map(\.url)
        }
    }

    // MARK: 时间与大小

    /// 文件夹自身与第一层内容里最新的修改时间：粗略代表「最近有没有在用」。
    static func latestModification(of url: URL) -> Date {
        var latest = (try? FileInspection.version(at: url).modifiedAt) ?? .distantPast
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        for name in names.prefix(2_000) {
            if let date = try? FileManager.default.attributesOfItem(atPath: url.appendingPathComponent(name).path)[.modificationDate] as? Date,
               date > latest {
                latest = date
            }
        }
        return latest
    }

    /// 子文件夹自己的最近使用时间（规则 13）：`.last-used` 的毫秒时间戳与文件夹最近修改时间里较晚的那个
    /// （更保守）；记录读不出来就只看文件夹的修改时间。
    static func childLastActivity(target: DevTarget, url: URL) -> Date {
        let modified = latestModification(of: url)
        guard let file = target.childActivityFile, let recorded = readEpochMilliseconds(url.appendingPathComponent(file)) else { return modified }
        return max(recorded, modified)
    }

    /// 子文件夹最近 `minimumAge` 内用过。读不出任何时间也算用过（不确定就不动）。
    static func isRecentlyUsed(target: DevTarget, url: URL, minimumAge: TimeInterval, now: Date) -> Bool {
        guard target.childActivityFile != nil else { return false }
        let last = childLastActivity(target: target, url: url)
        guard last > .distantPast else { return true }
        return now.timeIntervalSince(last) < minimumAge
    }

    /// 文件里只有一个毫秒时间戳。只认真正的小文件（不跟随符号链接，规则 5）；格式不对返回 nil。
    static func readEpochMilliseconds(_ file: URL) -> Date? {
        guard let text = readSmallRegularFile(file, limit: 64),
              let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite, value > 0, value < 1e14 else { return nil }
        return Date(timeIntervalSince1970: value / 1_000)
    }

    /// `.project` 里记的源项目路径已经不存在（lstat 明确返回 ENOENT）。读不出、不是绝对路径、
    /// 被沙盒拒绝访问（EPERM／EACCES）都不算孤儿：不确定就不动（规则 13）。
    static func isOrphanProject(at url: URL, file: String) -> Bool {
        guard let text = readSmallRegularFile(url.appendingPathComponent(file), limit: 4_096) else { return false }
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/"), path.count > 1, !path.contains("\0"), !path.contains("\n") else { return false }
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT
    }

    // l10n:data
    /// DerivedData 的 info.plist 里记着源项目路径的键。
    static let derivedDataWorkspaceKey = "WorkspacePath"
    /// 读 info.plist 的上限：真实的文件只有几 KB。
    static let derivedDataInfoPlistLimit = 64 * 1024

    // l10n:data-begin
    /// 常见工程根目录的标志文件／文件夹：用来识别「生成出来的工程（如 XcodeGen／Tuist／Expo）暂时不在，但项目还在」。
    static let projectRootMarkers: [String] = [
        ".git", "project.yml", "Project.swift", "Workspace.swift",
        "Package.swift", "package.json", "pubspec.yaml", "Podfile",
    ]
    // l10n:data-end

    /// 规则 15：DerivedData 的源项目已经不在了。读 `<DerivedData>/info.plist` 里的 `WorkspacePath`，
    /// 只有那个路径（以及它的每一层上级）都能正常查看、并且明确不存在时才算。
    ///
    /// 保守的地方（任何一条不满足都当作「还在」）：
    /// - 没有 info.plist、不是普通文件、太大、读不出来、解析不了、没有这个键；
    /// - 值不是绝对路径；
    /// - 路径上任何一层 `lstat` 失败但不是 ENOENT（EPERM／EACCES：沙盒里看不到，例如没授权 ~/Documents）；
    /// - 第一个不存在的层级所在的那个上级文件夹自己列不出来（同样可能是没权限）；
    /// - `/Volumes/<名字>` 的卷没有挂载：外接盘可能只是暂时拔掉了；
    /// - 离缺失路径最近的那一个已存在目录直接含有常见工程标志（`.git`、`project.yml`、`package.json` 等）：
    ///   工程文件可能是 gitignore 的生成物（如 XcodeGen／Tuist／Expo），切分支或 `git clean` 后暂时不在。
    static func isOrphanWorkspace(at derivedData: URL) -> Bool {
        guard let path = derivedDataWorkspacePath(at: derivedData) else { return false }
        guard workspaceIsMissing(path) else { return false }
        // 只检查路径向上最近的那一个已存在目录：不往上递归，避免 repo/.claude/worktrees/ 里删掉的工作树不再算孤儿。
        if let ancestor = nearestExistingAncestorDirectory(of: path), directoryContainsProjectMarker(ancestor) {
            return false
        }
        return true
    }

    /// 离缺失路径最近的一个已存在真实目录（不跟随符号链接）。
    private static func nearestExistingAncestorDirectory(of path: String) -> String? {
        var candidate = (path as NSString).deletingLastPathComponent
        while !candidate.isEmpty, candidate != "/" {
            var info = stat()
            if lstat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
                return candidate
            }
            let parent = (candidate as NSString).deletingLastPathComponent
            if parent == candidate { break }
            candidate = parent
        }
        return nil
    }

    /// 目录里是否直接包含常见工程根目录标志（不跟随符号链接）。
    private static func directoryContainsProjectMarker(_ directory: String) -> Bool {
        let base = URL(fileURLWithPath: directory, isDirectory: true)
        return projectRootMarkers.contains { marker in
            var info = stat()
            let child = base.appendingPathComponent(marker).path
            return child.withCString { lstat($0, &info) } == 0
        }
    }

    /// 读 DerivedData 的 `info.plist` 里记的源项目路径（不跟随符号链接）。读不出来返回 nil。
    static func derivedDataWorkspacePath(at derivedData: URL) -> String? {
        let file = derivedData.appendingPathComponent("info.plist")
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes?[.type] as? FileAttributeType == .typeRegular,
              let size = attributes?[.size] as? NSNumber, size.intValue > 0,
              size.intValue <= derivedDataInfoPlistLimit,
              let data = try? Data(contentsOf: file),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any],
              let raw = dictionary[derivedDataWorkspaceKey] as? String
        else { return nil }
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/"), path.count > 1, !path.contains("\0"), !path.contains("\n") else { return nil }
        return path
    }

    /// 供测试注入的 `lstat` 结果。
    enum PathStatResult: Equatable {
        case exists(mode_t)
        case failed(Int32)
    }

    /// 路径确实不存在：从根开始一层层 `lstat`，只有「第一个不存在的那一层之上都存在、并且它明确返回 ENOENT」才算。
    /// 其他任何失败（EPERM／EACCES 等）都当作「不确定」，返回 false。
    ///
    /// 还要确认那个 ENOENT 可信：macOS 对没授权的「文稿」「桌面」这类 TCC 保护的文件夹，连里面**存在**的东西
    /// 也会报 ENOENT（沙盒里实测），直接信它会把还在用的项目当成孤儿。所以放它的那个文件夹必须真的能列出来；
    /// 列不出来时只有系统临时目录（沙盒允许在那里查元数据、只挡读取内容）才信——relay 的一次性工作目录正是那种地方。
    static func workspaceIsMissing(
        _ path: String,
        lstatMode: (String) -> PathStatResult = Self.lstatMode,
        canListDirectory: (String) -> Bool = Self.canListDirectory
    ) -> Bool {
        // 外接盘：卷没挂载时整个路径当然「不存在」，但那不代表项目没了。
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else { return false }
        if components.first == "Volumes", components.count >= 2 {
            guard case let .exists(mode) = lstatMode("/Volumes/" + components[1]),
                  (mode & S_IFMT) == S_IFDIR else { return false }
        }
        var current = ""
        for component in components {
            guard component != ".", component != ".." else { return false }
            current += "/" + component
            switch lstatMode(current) {
            case .exists:
                continue
            case let .failed(code):
                // 只有明确「不存在」才算：没权限（EPERM／EACCES）、链接环、I/O 错误都不确定。
                guard code == ENOENT else { return false }
                return canTrustMissingEntry(
                    in: (current as NSString).deletingLastPathComponent,
                    canListDirectory: canListDirectory
                )
            }
        }
        return false   // 整条路径都在：源项目还在
    }

    /// 供测试注入的 `lstat` 封装：成功返回 `st_mode`，失败返回 `errno`。
    static func lstatMode(_ path: String) -> PathStatResult {
        var info = stat()
        let result = path.withCString { lstat($0, &info) }
        return result == 0 ? .exists(info.st_mode) : .failed(errno)
    }

    /// 供测试注入的目录列举检查。
    static func canListDirectory(_ path: String) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil
    }

    /// 「这一层明确不存在」可不可信：文件夹能列出来就信；列不出来时只有系统临时目录才信。
    private static func canTrustMissingEntry(
        in directory: String,
        canListDirectory: (String) -> Bool
    ) -> Bool {
        guard !directory.isEmpty, directory != "/" else { return false }
        if canListDirectory(directory) { return true }
        return isSystemTemporaryPath(directory)
    }

    // l10n:data
    /// 系统临时目录（relay、agent 的一次性工作目录都在这里）。
    static let systemTemporaryPrefixes = ["/var/folders/", "/private/var/folders/", "/tmp", "/private/tmp"]

    static func isSystemTemporaryPath(_ path: String) -> Bool {
        systemTemporaryPrefixes.contains { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }

    private static func readSmallRegularFile(_ file: URL, limit: Int) -> String? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes?[.type] as? FileAttributeType == .typeRegular,
              let size = attributes?[.size] as? NSNumber, size.intValue <= limit,
              let data = try? Data(contentsOf: file) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 工具使用记录文件里最新的修改时间；一个都不存在时为 nil（规则 12）。
    /// 只认真正的文件（不跟随符号链接，规则 5 的精神）。
    static func latestMarkerModification(_ markers: [String], root: URL) -> Date? {
        markers.compactMap { marker -> Date? in
            let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(marker).path)
            guard attributes?[.type] as? FileAttributeType == .typeRegular else { return nil }
            return attributes?[.modificationDate] as? Date
        }.max()
    }

    /// 实际占用的磁盘空间（不跟随符号链接）。
    /// 只算这块磁盘上的：挂在里面的别的文件系统（如 CoreDevice 的 DeviceFS、磁盘映像）不算，
    /// 它们不占这块磁盘，算进来会凭空多出几十 GB。
    /// 硬链接（同一个文件出现在好几处，Rust 的 target 里很多）只算一次。
    static func allocatedSize(_ url: URL) -> Int64 {
        allocatedSize(url, isCancelled: { false })
    }

    static func allocatedSize(_ url: URL, isCancelled: () -> Bool) -> Int64 {
        allocatedSizes(url, prefixes: [], isCancelled: isCancelled).total
    }

    /// 走一遍同时算出整体大小和几个子文件夹各自的大小（规则同 `allocatedSize`：不跟随符号链接、
    /// 只算这块磁盘、硬链接只算一次）。`prefixes` 是相对 `url` 的子文件夹路径（互不包含），
    /// 返回的 `perPrefix` 与它一一对应；`total` 包含这些子文件夹。
    /// 子路径不是真正的文件夹（不存在、是符号链接或普通文件）就是 0；一个硬链接文件只记在先遇到的那一处。
    /// 这样一台设备只读一遍磁盘，而不是整台量一次、再把里面的几块各量一次。
    static func allocatedSizes(_ url: URL, prefixes: [String], isCancelled: () -> Bool)
        -> (total: Int64, perPrefix: [Int64]) {
        // 遍历期间在当前线程关闭占位项自动下载，避免触发云盘拉取目录列表；结束时恢复原策略。
        FileInspection.withoutMaterializingDatalessFiles {
            let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey,
                                          .isDirectoryKey, .isVolumeKey, .linkCountKey]
            var perPrefix = Array(repeating: Int64(0), count: prefixes.count)
            var seenLinked: Set<FileID> = []
            var rootStat = stat()
            guard lstat(url.path, &rootStat) == 0 else { return (0, perPrefix) }
            if (rootStat.st_flags & UInt32(SF_DATALESS)) != 0 { return (0, perPrefix) }
            if (rootStat.st_mode & S_IFMT) == S_IFREG {
                // 单个普通文件（例如 Cowork 镜像）：用实际占用块数（稀疏文件不算表观大小）。
                return (Int64(rootStat.st_blocks) * 512, perPrefix)
            }
            guard (rootStat.st_mode & S_IFMT) == S_IFDIR else { return (0, perPrefix) }
            if (try? url.resourceValues(forKeys: [.isVolumeKey]))?.isVolume == true { return (0, perPrefix) }
            guard let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: keys,
                options: [],
                errorHandler: { _, _ in true }
            ) else { return (0, perPrefix) }
            let splitPrefixes = prefixes.map { $0.split(separator: "/").map(String.init) }
            let deepest = splitPrefixes.map(\.count).max() ?? 0
            // 深度优先：每一层当前所在的子文件夹编号（nil = 不在任何一个里面），下一层直接沿用。
            var bucketAtLevel: [Int?] = [nil]
            var total: Int64 = 0
            for case let file as URL in enumerator {
                guard !isCancelled() else { break }
                guard let values = try? file.resourceValues(forKeys: Set(keys)) else { continue }
                if values.isVolume == true { enumerator.skipDescendants(); continue }
                if values.isDirectory == true {
                    var dirStat = stat()
                    if lstat(file.path, &dirStat) == 0,
                       (dirStat.st_mode & S_IFMT) == S_IFDIR,
                       (dirStat.st_flags & UInt32(SF_DATALESS)) != 0 {
                        enumerator.skipDescendants()
                        continue
                    }
                }
                var bucket: Int?
                if !splitPrefixes.isEmpty {
                    let level = enumerator.level
                    if bucketAtLevel.count <= level {
                        bucketAtLevel += Array(repeating: nil, count: level + 1 - bucketAtLevel.count)
                    }
                    bucket = bucketAtLevel[level - 1]
                    if bucket == nil, level <= deepest, values.isDirectory == true {
                        let relative = file.path.split(separator: "/").suffix(level).map(String.init)
                        bucket = splitPrefixes.firstIndex(of: relative)
                    }
                    bucketAtLevel[level] = bucket
                }
                guard values.isRegularFile == true else { continue }
                if (values.linkCount ?? 1) > 1 {
                    var info = stat()
                    guard lstat(file.path, &info) == 0, seenLinked.insert(FileID(device: info.st_dev, inode: info.st_ino)).inserted
                    else { continue }
                }
                let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
                total += size
                if let bucket { perPrefix[bucket] += size }
            }
            return (total, perPrefix)
        }
    }
}

/// 文件的身份（设备 + inode）：认出同一个文件的多个硬链接。
private struct FileID: Hashable {
    let device: dev_t
    let inode: ino_t
}

/// 并行写入的深处活动时间表（规则 14）。
private enum DeepActivity: Sendable {
    case latest(Date)
    /// 文件太多，没查完：可以手动选，但不预勾，行里写明没查完。
    case unchecked
    /// 扫描被取消：当作还在用（被取消的扫描结果本来就会被丢掉）。
    case cancelled
}

private final class DeepActivityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [DeepActivity?]

    init(count: Int) { values = Array(repeating: nil, count: count) }

    func set(_ index: Int, _ date: Date?, cancelled: Bool) {
        lock.withLock { values[index] = date.map(DeepActivity.latest) ?? (cancelled ? .cancelled : .unchecked) }
    }
    func get(_ index: Int) -> DeepActivity? { lock.withLock { values[index] } }
}

/// 并行写入的大小表。
private final class SizeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int64?]

    init(count: Int) { values = Array(repeating: nil, count: count) }

    func set(_ index: Int, _ value: Int64) { lock.withLock { values[index] = value } }
    func get(_ index: Int) -> Int64? { lock.withLock { values[index] } }
}

/// 并行写入的布尔表（规则 15：DerivedData 的源项目在不在）。
private final class BoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool]

    init(count: Int) { values = Array(repeating: false, count: count) }

    func set(_ index: Int, _ value: Bool) { lock.withLock { values[index] = value } }
    func get(_ index: Int) -> Bool { lock.withLock { values[index] } }
}
