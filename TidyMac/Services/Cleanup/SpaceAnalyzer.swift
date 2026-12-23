import Foundation

/// 量个人文件夹里各个大文件夹的大小。只读。
struct SpaceAnalyzer: Sendable {
    /// 系统保护的位置：读它们会弹窗问你要不要允许访问别的 App 的数据，所以不进去量（规则 2）。
    // l10n:data-begin
    static let unmeasuredLibraryChildren: Set<String> = ["Containers", "Group Containers", "Daemon Containers"]
    /// 个人文件夹里不进去量的：废纸篓由系统保护（列不出内容，量出来是 0），
    /// 它的大小由清理记录估计，单独一行（规则 5）。
    static let unmeasuredHomeChildren: Set<String> = [".Trash"]
    /// 拆开量的文件夹（自己不再算一份，规则 3）：大头往往藏在这几个里面。
    static let expandedPaths: Set<String> = ["Library", "Library/Developer", "Library/Application Support", "Library/Caches"]
    // l10n:data-end

    var sizer: FolderSizer = { url, isCancelled in DevCacheScanner.allocatedSize(url, isCancelled: isCancelled) }
    /// 先试着列一下文件夹是否因为没权限而失败（测试可替换）。
    var isPermissionDeniedListing: @Sendable (URL) -> Bool = { url in
        FileInspection.isPermissionDeniedListing(at: url)
    }
    /// 最多同时量几个文件夹（规则 7）：电脑卡往往就是磁盘读写太多，不能再一下子全开。
    var maxParallel = DiskWalk.maxParallel

    /// 要量的位置：个人文件夹的每个子文件夹（含隐藏的）；`expandedPaths` 里的换成它们的子文件夹。
    /// 符号链接、普通文件不算。返回（要量的、没进去量的），都是相对个人文件夹的路径。
    func plan(home: URL) -> (measure: [String], unmeasured: [String]) {
        var measure: [String] = []
        var unmeasured: [String] = []
        func visit(_ relative: String) {
            let url = relative.isEmpty ? home : home.appendingPathComponent(relative, isDirectory: true)
            for name in Self.children(of: url) {
                let path = relative.isEmpty ? name : relative + "/" + name
                if relative == "Library", Self.unmeasuredLibraryChildren.contains(name) {
                    unmeasured.append(path)
                } else if relative.isEmpty, Self.unmeasuredHomeChildren.contains(name) {
                    unmeasured.append(path)
                } else if Self.expandedPaths.contains(path) {
                    visit(path)
                } else {
                    measure.append(path)
                }
            }
        }
        visit("")
        return (measure, unmeasured)
    }

    /// 量。最多同时量 `maxParallel` 个位置；每量完一项回调一次（界面边量边显示）。
    func measure(
        home: URL,
        now: Date,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        progress: @escaping @Sendable (SpaceItem) -> Void = { _ in }
    ) -> SpaceBreakdown {
        let (paths, unmeasured) = plan(home: home)
        let box = SpaceItemsBox()
        let sizer = sizer
        let isPermissionDeniedListing = isPermissionDeniedListing
        // 没权限读的位置单独记：量出来是 0 会让人以为里面没有东西，其实只是没读到（规则 2）。
        let unreadableBox = PathBox()
        BoundedParallel.forEach(count: paths.count, maxConcurrent: maxParallel, isCancelled: isCancelled) { index in
            guard !isCancelled() else { return }
            let url = home.appendingPathComponent(paths[index], isDirectory: true)
            // 先试着列一下：没权限时不要量（量出来是 0），记成「没读到」；关闭占位项自动下载，避免触发云盘拉取目录列表。
            if FileInspection.withoutMaterializingDatalessFiles({ isPermissionDeniedListing(url) }) {
                unreadableBox.append(paths[index])
                return
            }
            let size = sizer(url, isCancelled)
            // 量到一半被取消：这个大小是截断的，不当成结果，也不回调。
            guard !isCancelled() else { return }
            let item = SpaceItem(homeRelativePath: paths[index], size: size)
            box.append(item)
            progress(item)
        }
        return SpaceBreakdown(items: box.items.sorted { $0.size > $1.size },
                              unmeasured: (unmeasured + unreadableBox.values).sorted(), measuredAt: now)
    }

    /// 真正的子文件夹（不是符号链接）。按名字排序。
    static func children(of url: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.sorted().filter {
            (try? FileInspection.fileType(at: url.appendingPathComponent($0, isDirectory: true))) == .directory
        }
    }
}

/// 上次的空间分布存在应用数据目录里：打开概览时先显示上次的，再在后台更新。
struct SpaceBreakdownStore: Sendable {
    let url: URL

    static var standard: SpaceBreakdownStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TidyMac", isDirectory: true)
        return SpaceBreakdownStore(url: base.appendingPathComponent("space-breakdown.json"))
    }

    func load() -> SpaceBreakdown? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SpaceBreakdown.self, from: data)
    }

    func save(_ breakdown: SpaceBreakdown) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(breakdown) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

private final class SpaceItemsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SpaceItem] = []
    func append(_ item: SpaceItem) { lock.withLock { storage.append(item) } }
    var items: [SpaceItem] { lock.withLock { storage } }
}

/// 并行写入的路径表（没权限读的位置）。
private final class PathBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ path: String) { lock.withLock { storage.append(path) } }
    var values: [String] { lock.withLock { storage } }
}

/// 磁盘遍历的并行上限（全项目唯一一处）。机器可能已经被磁盘 I/O 拖慢，
/// 不要一次把所有位置都打开；新的扫描器一律走 `BoundedParallel`，不要直接用 `concurrentPerform`。
/// 内部用全进程共用的计数信号量限制「所有扫描器加起来」的同时遍历数，按单项取还，避免死锁。
enum DiskWalk {
    static let maxParallel = 3
    private static let limiter = PermitLimiter(limit: maxParallel)

    /// 占用一个全进程共用的名额执行 `body`；结束或提前返回时一定归还。
    /// 等待期间若已取消则直接返回 `false`，不拿名额也不阻塞。
    @discardableResult
    static func withPermit(isCancelled: () -> Bool = { false }, _ body: () -> Void) -> Bool {
        guard limiter.acquire(isCancelled: isCancelled) else { return false }
        defer { limiter.release() }
        body()
        return true
    }
}

/// 全进程共用的计数信号量（NSCondition）：同时最多允许 `limit` 项磁盘遍历。
private final class PermitLimiter: @unchecked Sendable {
    private let condition = NSCondition()
    private var available: Int

    init(limit: Int) {
        available = max(1, limit)
    }

    func acquire(isCancelled: () -> Bool) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while available == 0 {
            if isCancelled() { return false }
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.02))
        }
        if isCancelled() { return false }
        available -= 1
        return true
    }

    func release() {
        condition.lock()
        available += 1
        condition.broadcast()
        condition.unlock()
    }
}

/// 最多同时跑 `maxConcurrent` 个的并行循环（各自从同一个计数器里取下一项），
/// 并受 `DiskWalk` 全进程上限约束。
/// 跑在调用者的优先级上：在 .utility／.background 里调用，读磁盘也跟着降级。
enum BoundedParallel {
    static func forEach(
        count: Int,
        maxConcurrent: Int,
        isCancelled: @Sendable () -> Bool = { false },
        _ body: @Sendable (Int) -> Void
    ) {
        guard count > 0, !isCancelled() else { return }
        let workers = max(1, min(maxConcurrent, count))
        let next = IndexCounter()
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while !isCancelled(), let index = next.take(below: count) {
                // 每处理完一项就回收自动释放对象，避免单个工作线程连续跑多项时内存一直累积。
                if !DiskWalk.withPermit(isCancelled: isCancelled, { autoreleasepool { body(index) } }) {
                    break
                }
            }
        }
    }
}

private final class IndexCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func take(below limit: Int) -> Int? {
        lock.withLock {
            guard value < limit else { return nil }
            defer { value += 1 }
            return value
        }
    }
}
