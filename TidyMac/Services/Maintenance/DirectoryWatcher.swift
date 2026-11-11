import Foundation
import CoreServices

/// 目录变化线索。
///
/// FSEvents 的职责**只是报告文件系统变化**，不判断文件是否被阅读、
/// 也不作为任何文件操作的依据。收到事件后的正确动作是"重新核对索引"。
protocol DirectoryWatching: AnyObject, Sendable {
    /// 开始监视。重复调用应先停止旧的。
    func start(
        root: URL,
        handler: @escaping @Sendable (WatchEvent) -> Void
    )
    func stop()
    var isRunning: Bool { get }
}

struct WatchEvent: Sendable, Equatable {
    /// 是否需要完整补扫（事件丢失或目录整体变化）。
    var requiresFullRescan: Bool
    /// 是否只涉及 Tidy Mac 自己的归档目录（自己的操作不该造成建议循环）。
    var isOwnArchiveChange: Bool
    var changedPaths: [String]
}

/// 基于 FSEvents 的实现。
///
/// 使用 `kFSEventStreamCreateFlagFileEvents` 获取具体路径，
/// 用延迟合并短时间内的连续事件，避免批量下载时频繁触发。
///
/// 使用 `FSEventStreamSetDispatchQueue` 而非已废弃的
/// `FSEventStreamScheduleWithRunLoop`：前者不依赖主 run loop 是否在转，
/// 在菜单栏应用的后台场景下更可靠。
final class FSEventsDirectoryWatcher: DirectoryWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var rootPath: String?
    private let latency: CFTimeInterval
    /// 专用串行队列：事件投递不占用主线程，也不依赖界面刷新。
    private let queue = DispatchQueue(label: "com.example.TidyMac.fsevents")

    init(latency: CFTimeInterval = 1.0) {
        self.latency = latency
    }

    var isRunning: Bool {
        lock.withLock { stream != nil }
    }

    func start(root: URL, handler: @escaping @Sendable (WatchEvent) -> Void) {
        stop()

        // 必须解析符号链接：/var → /private/var、/tmp → /private/tmp。
        // FSEvents 回调返回的是真实路径，若用未解析的路径构造相对路径会全部不匹配。
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        let path = resolved.path
        let context = WatchContext(rootPath: path, handler: handler)

        // 通过 Unmanaged 传递上下文，由 stream 持有；stop() 时释放。
        let contextPointer = Unmanaged.passRetained(context).toOpaque()

        var streamContext = FSEventStreamContext(
            version: 0,
            info: contextPointer,
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let context = Unmanaged<WatchContext>.fromOpaque(info).takeUnretainedValue()
            // Swift 6 下 CFArray 形式的路径需要重新绑定类型。
            let paths = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            context.handle(count: count, paths: paths, flags: eventFlags)
        }

        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &streamContext,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        ) else {
            Unmanaged<WatchContext>.fromOpaque(contextPointer).release()
            return
        }

        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
        lock.withLock {
            stream = created
            rootPath = path
        }
    }

    func stop() {
        let existing: FSEventStreamRef? = lock.withLock {
            let value = stream
            stream = nil
            rootPath = nil
            return value
        }
        guard let existing else { return }

        FSEventStreamStop(existing)
        FSEventStreamInvalidate(existing)
        FSEventStreamRelease(existing)
    }

    deinit {
        stop()
    }
}

/// FSEvents 回调上下文。
final class WatchContext: @unchecked Sendable {
    private let rootPath: String
    private let handler: @Sendable (WatchEvent) -> Void
    /// 归档目录相对名，用于识别"自己的操作"。
    private let archiveComponent = ArchiveCategories.archiveRootName

    init(rootPath: String, handler: @escaping @Sendable (WatchEvent) -> Void) {
        self.rootPath = rootPath
        self.handler = handler
    }

    func handle(
        count: Int,
        paths: UnsafeMutablePointer<UnsafePointer<CChar>?>,
        flags: UnsafePointer<FSEventStreamEventFlags>
    ) {
        var changed: [String] = []
        var requiresFullRescan = false
        var allInArchive = true

        for index in 0..<count {
            guard let rawPath = paths[index] else { continue }
            let path = String(cString: rawPath)
            let flag = flags[index]

            // 事件丢失或根目录本身变化：需要完整补扫。
            if flag & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0
                || flag & UInt32(kFSEventStreamEventFlagUserDropped) != 0
                || flag & UInt32(kFSEventStreamEventFlagKernelDropped) != 0
                || flag & UInt32(kFSEventStreamEventFlagRootChanged) != 0 {
                requiresFullRescan = true
            }

            let relative = Self.relativePath(of: path, under: rootPath)
            changed.append(relative)

            // 是否落在归档目录内。
            let first = relative.split(separator: "/").first.map(String.init) ?? ""
            let isArchivePath = first == archiveComponent
                || FileKindClassifier.allDirectoryNames.contains(first)
            if !isArchivePath { allInArchive = false }
        }

        let event = WatchEvent(
            requiresFullRescan: requiresFullRescan,
            // 全部变化都在归档目录内时，视为应用自己的操作，不触发建议重算。
            isOwnArchiveChange: allInArchive && !changed.isEmpty,
            changedPaths: changed
        )
        handler(event)
    }

    /// 把绝对路径转成相对授权根的路径。
    static func relativePath(of absolute: String, under root: String) -> String {
        let normalizedRoot = root.hasSuffix("/") ? root : root + "/"
        if absolute.hasPrefix(normalizedRoot) {
            return String(absolute.dropFirst(normalizedRoot.count))
        }
        if absolute == root { return "" }
        return absolute
    }
}

/// 测试用：可手动触发事件的监视器。
final class ManualDirectoryWatcher: DirectoryWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (WatchEvent) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0

    var isRunning: Bool {
        lock.withLock { handler != nil }
    }

    func start(root: URL, handler: @escaping @Sendable (WatchEvent) -> Void) {
        lock.withLock {
            self.handler = handler
            startCount += 1
        }
    }

    func stop() {
        lock.withLock {
            if handler != nil { stopCount += 1 }
            handler = nil
        }
    }

    /// 模拟目录变化。
    func emit(_ event: WatchEvent) {
        let current = lock.withLock { handler }
        current?(event)
    }
}
