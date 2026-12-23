import AppKit
import Foundation

// MARK: - 位置授权

/// 开发者空间各个位置的访问权。沙盒应用只能访问你在弹窗里亲自选过的文件夹；
/// 选过之后保存书签，下次不用再选。
///
/// 最省事的是一次授权整个个人文件夹（~）：下面所有位置都能访问，不必逐个选。
/// 早先逐个授权的位置照样有效。
protocol DevRootAccessing: Sendable {
    func grantedRoots() -> Set<DevRoot>
    /// 开始访问；返回位置的 URL 和结束访问的闭包。没授权或书签失效时返回 nil。
    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)?
    /// 是否授权了整个个人文件夹。
    var hasHomeAccess: Bool { get }
    /// 开始访问整个个人文件夹（空间分布要用）。没授权时返回 nil。
    func beginHome() -> (url: URL, end: @Sendable () -> Void)?
    /// 授权或移除授权之后清掉验证结果缓存；下一次读取会重新验证书签。
    func invalidateCache()
}

extension DevRootAccessing {
    var hasHomeAccess: Bool { false }
    func beginHome() -> (url: URL, end: @Sendable () -> Void)? { nil }
    func invalidateCache() {}
}

/// 永远没有授权的访问层（隔离测试宿主默认值，避免读到真实书签）。
struct NeverHomeDevRootAccess: DevRootAccessing {
    func grantedRoots() -> Set<DevRoot> { [] }
    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? { nil }
}

/// 用 security-scoped 书签保存授权。
///
/// `UserDefaults` 不是 `Sendable`，但这里只按 key 读写、不加锁也不改内部结构，
/// 与系统其它地方的用法一致，因此显式标注。
struct BookmarkDevRootAccess: DevRootAccessing, @unchecked Sendable {
    static let defaultsKey = "TidyMac.DevRootBookmarks.v1"

    /// 真正的用户主目录（沙盒里 `homeDirectoryForCurrentUser` 指向容器，不能用）。
    static var realHome: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    static let homeDefaultsKey = "TidyMac.HomeBookmark.v1"

    /// 书签验证结果缓存。视图和几个模型都会频繁读它，每次验证都要解析书签、打开卷；
    /// 而结果只在授权、移除授权和重新扫描授权时变。`invalidateCache()` 会清掉它。
    private final class ValidationCache: @unchecked Sendable {
        private let lock = NSLock()
        private var home: Bool?
        private var roots: Set<DevRoot>?

        var homeAccess: Bool? { lock.withLock { home } }
        var grantedRoots: Set<DevRoot>? { lock.withLock { roots } }

        func store(home: Bool) { lock.withLock { self.home = home } }
        func store(roots: Set<DevRoot>) { lock.withLock { self.roots = roots } }
        func clear() { lock.withLock { home = nil; roots = nil } }
    }

    /// 缓存按实例保存：每个模型只持有自己的那一份，测试之间不会互相影响。
    private let validationCache = ValidationCache()

    /// 清掉缓存：授权或移除授权之后调用，下一次读取会重新验证书签。
    func invalidateCache() {
        validationCache.clear()
    }

    /// 测试可换成独立的 UserDefaults 与临时「个人文件夹」；生产代码用标准设置与真实主目录。
    let defaults: UserDefaults
    let home: URL

    init(defaults: UserDefaults = .standard, home: URL = BookmarkDevRootAccess.realHome) {
        self.defaults = defaults
        self.home = home
    }

    func expectedURL(for root: DevRoot) -> URL {
        home.appendingPathComponent(root.homeRelativePath, isDirectory: true)
    }

    /// 静态版本的预期位置（授权面板里用，不能依赖实例）。
    static func expectedLocation(for root: DevRoot, home: URL = realHome) -> URL {
        home.appendingPathComponent(root.homeRelativePath, isDirectory: true)
    }

    /// 个人文件夹里的某个位置：必须是真正的文件夹（不是符号链接，规则 5）。不存在时返回 nil。
    static func location(_ root: DevRoot, inHome home: URL) -> URL? {
        let url = home.appendingPathComponent(root.homeRelativePath, isDirectory: true)
        return (try? FileInspection.fileType(at: url)) == .directory ? url : nil
    }

    private func bookmarks() -> [String: Data] {
        defaults.dictionary(forKey: Self.defaultsKey) as? [String: Data] ?? [:]
    }

    /// 个人文件夹的授权是否真的能用。
    ///
    /// 以前只检查「书签数据还在」：书签解析不了、指向别的文件夹（迁移到新 Mac、恢复偏好之后）
    /// 时仍然算已授权，于是所有清理页都显示已授权、一个位置也打不开，界面上也没有重新授权的入口。
    /// 现在真的开一次访问会话（再关掉），打不开就当没授权。
    var hasHomeAccess: Bool {
        if let cached = validationCache.homeAccess { return cached }
        let valid = Self.validates(bookmarkData: defaults.data(forKey: Self.homeDefaultsKey), expected: home)
        validationCache.store(home: valid)
        return valid
    }

    func grantedRoots() -> Set<DevRoot> {
        if let cached = validationCache.grantedRoots { return cached }
        let roots: Set<DevRoot>
        if hasHomeAccess {
            roots = Set(DevRoot.allCases)
        } else {
            // 逐个位置的旧书签照样有效，但同样要验证：指向别处的旧书签不能算授权。
            roots = Set(bookmarks().compactMap { key, data -> DevRoot? in
                guard let root = DevRoot(rawValue: key),
                      Self.validates(bookmarkData: data, expected: expectedURL(for: root))
                else { return nil }
                return root
            })
        }
        validationCache.store(roots: roots)
        return roots
    }

    /// 解析并打开一次访问会话，成功就立刻关掉。只用来判断书签还能不能用。
    private static func validates(bookmarkData: Data?, expected: URL) -> Bool {
        guard let bookmarkData, let session = resolve(bookmarkData, expected: expected) else { return false }
        session.end()
        return true
    }

    /// 解析书签。自动打开位置时不挂载卷、不弹系统界面：位置所在的网络卷不可达时，
    /// 前者会让应用卡到网络超时，后者会反复弹出「连接服务器」。
    private static func resolve(_ data: Data, expected: URL) -> (url: URL, end: @Sendable () -> Void)? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale),
              url.standardizedFileURL.path == expected.standardizedFileURL.path,
              url.startAccessingSecurityScopedResource()
        else { return nil }
        return (url, { url.stopAccessingSecurityScopedResource() })
    }

    func beginHome() -> (url: URL, end: @Sendable () -> Void)? {
        guard let data = defaults.data(forKey: Self.homeDefaultsKey) else { return nil }
        return Self.resolve(data, expected: home)
    }

    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? {
        if let data = bookmarks()[root.rawValue],
           let session = Self.resolve(data, expected: expectedURL(for: root)) {
            return session
        }
        guard let home = beginHome() else { return nil }
        guard let url = Self.location(root, inHome: home.url) else {
            home.end()
            return nil
        }
        return (url, home.end)
    }

    /// 弹出文件夹选择，预先定位到个人文件夹。只接受个人文件夹本身。
    ///
    /// 选错文件夹、书签创建失败都要说出来：以前取消、选错、保存失败都只返回 false，
    /// 面板一关什么都没有，用户不知道是被拒绝了还是没生效。
    @MainActor
    static func requestHome() -> Bool {
        guard let data = presentFolderPanel(
            expected: realHome,
            promptMessage: String(localized: "选择你的个人文件夹（\(realHome.lastPathComponent)）并点「授权」。Tidy Mac 用它来选择或恢复整理目录、分析空间、找出可以清理的缓存；清理前都会让你确认，自动整理只在你开启过的目录里运行。")
        ) else { return false }
        UserDefaults.standard.set(data, forKey: homeDefaultsKey)
        return true
    }

    /// 弹出文件夹选择，预先定位到这个位置。只接受这个位置本身（选了别的文件夹不算）。
    @MainActor
    static func request(_ root: DevRoot) -> Bool {
        guard let data = presentFolderPanel(
            expected: expectedLocation(for: root),
            promptMessage: String(localized: "选择「\(root.displayPath)」并点「授权」。Tidy Mac 只会读取这里目录表列出的缓存，移动前都会让你确认。"),
            showsHiddenFiles: true
        ) else { return false }
        var stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        stored[root.rawValue] = data
        UserDefaults.standard.set(stored, forKey: defaultsKey)
        return true
    }

    /// 三个授权面板共用的流程：取消就安静返回 nil；选错文件夹、书签创建失败要明确告诉用户。
    @MainActor
    static func presentFolderPanel(
        expected: URL,
        promptMessage: String,
        showsHiddenFiles: Bool = false
    ) -> Data? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = showsHiddenFiles
        panel.directoryURL = expected
        panel.prompt = String(localized: "授权")
        panel.message = promptMessage
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return nil }
        switch folderChoice(chosen: panel.url, expected: expected) {
        case .cancelled:
            return nil
        case .wrongFolder:
            presentWrongFolderAlert(expected: expected)
            return nil
        case let .accepted(url):
            guard let data = try? url.bookmarkData(
                options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
            ) else {
                presentBookmarkFailureAlert(expected: expected)
                return nil
            }
            return data
        }
    }

    /// 面板选择的结果。
    ///
    /// 以前取消、选错文件夹、书签保存失败共用一个 `guard`，都只返回 false：面板一关什么提示都没有，
    /// 用户分不清是自己取消了还是选错了。拆开之后，只有取消是安静的。
    enum FolderChoice: Equatable {
        case cancelled
        case wrongFolder
        case accepted(URL)
    }

    static func folderChoice(chosen: URL?, expected: URL) -> FolderChoice {
        guard let chosen else { return .cancelled }
        let chosenPath = chosen.standardizedFileURL.resolvingSymlinksInPath().path
        let expectedPath = expected.standardizedFileURL.resolvingSymlinksInPath().path
        return chosenPath == expectedPath ? .accepted(chosen.standardizedFileURL) : .wrongFolder
    }

    static func revoke(_ root: DevRoot) {
        var stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        stored.removeValue(forKey: root.rawValue)
        UserDefaults.standard.set(stored, forKey: defaultsKey)
    }

    static func revokeHome(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: homeDefaultsKey)
        defaults.removeObject(forKey: defaultsKey)
    }

    /// 用户选了别的文件夹：说明选错了，并说清该选哪个，而不是把面板一关什么都不说。
    @MainActor
    static func presentWrongFolderAlert(expected: URL) {
        let alert = NSAlert()
        alert.messageText = String(localized: "选的不是要授权的文件夹")
        alert.informativeText = String(localized: "请选择「\(expected.path)」本身，而不是它里面的某个文件夹。")
        alert.addButton(withTitle: String(localized: "好", comment: "Alert button"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// 书签创建失败（极少数情况下系统拒绝）：同样要说出来，否则用户以为已经授权了。
    @MainActor
    static func presentBookmarkFailureAlert(expected: URL) {
        let alert = NSAlert()
        alert.messageText = String(localized: "没能保存这个文件夹的访问权限")
        alert.informativeText = String(localized: "系统没有为「\(expected.path)」创建访问书签。请再选一次；仍然不行时请检查这个文件夹是否还在。")
        alert.addButton(withTitle: String(localized: "好", comment: "Alert button"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// MARK: - 记录

/// 清理里动过的东西：开发者缓存、项目构建产物、临时文件。
/// 移到废纸篓的可以在 Finder 的废纸篓里「放回原处」；直接删除的（`trashPath` 为空）不可恢复。
struct DevCleanupLogEntry: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let at: Date
    /// 相对个人文件夹的路径；不在个人文件夹里的（临时文件）记绝对路径。
    let homeRelativePath: String
    let size: Int64
    /// 移到废纸篓时系统给出的位置；直接删除时为空。
    let trashPath: String
    /// 「精简」：只删了 Rust target 里过时的部分，文件夹本身还在（直接删除，不可恢复）。旧记录里没有这一项。
    var trimmed: Bool? = nil
    /// 直接删除中途失败、只删掉了一部分（此时 `size` 是重新量过、实际腾出的大小）。旧记录里没有这一项。
    var isComplete: Bool? = nil

    /// 界面显示用的路径：个人文件夹里的用 ~ 开头。
    var displayPath: String {
        homeRelativePath.hasPrefix("/") ? ProjectArtifact.tildePath(homeRelativePath) : "~/" + homeRelativePath
    }

    /// 直接删除，没有废纸篓位置可恢复。
    var isPermanent: Bool { trashPath.isEmpty }

    /// 是一次「精简」。
    var isTrim: Bool { trimmed == true }
}

/// 记录保存在应用自己的数据目录里。
///
/// 普通情况留 500 条；批量清理一次可能写进上千条（例如上千个孤儿日志文件夹），而这些记录都对应着
/// 废纸篓里还在的东西，不能因为后来的一次清理就把它们挤掉。所以先淘汰「直接删除」的旧记录
/// （这些不可能还在废纸篓里），再淘汰最旧的；还在废纸篓里的记录要等超过硬上限才按最旧的淘汰，
/// 免得一次批量清理把更早的记录全挤掉，概览里「还在废纸篓」的数字也跟着掉。
struct DevCleanupLog: Sendable {
    let url: URL
    /// 普通记录留这么多条。
    static let limit = 500
    /// 硬上限：文件不能无限变大。
    static let hardLimit = 5_000
    /// 损坏备份最多留几份（`<原文件名>.corrupt-<时间>`）。
    static let maxCorruptBackups = 3

    enum LoadState: Sendable {
        case loaded([DevCleanupLogEntry])
        case missing
        case corrupt
        case unreadable
    }

    static var standard: DevCleanupLog { store("dev-cleanup-log.json") }
    /// 项目构建产物（target、node_modules…）。
    static var projectArtifacts: DevCleanupLog { store("project-artifacts-log.json") }
    /// 临时文件（/tmp 与系统临时文件夹）。
    static var tempFiles: DevCleanupLog { store("temp-files-log.json") }

    private static func store(_ name: String) -> DevCleanupLog {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TidyMac", isDirectory: true)
        return DevCleanupLog(url: base.appendingPathComponent(name))
    }

    func loadState() -> LoadState {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            let nsError = error as NSError
            if (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError)
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT)) {
                return .missing
            }
            return .unreadable
        }
        guard let entries = try? JSONDecoder().decode([DevCleanupLogEntry].self, from: data) else {
            return .corrupt
        }
        return .loaded(entries)
    }

    func load() -> [DevCleanupLogEntry] {
        guard case let .loaded(entries) = loadState() else { return [] }
        return entries
    }

    /// 清理在后台线程里逐项写记录，界面线程也会读写同一批文件：读改写要互斥。
    private static let fileLock = NSLock()

    /// 已经在记录里的 id 不会再写一遍：清理时每项先写一次，批量结束后整批再写一次，不会重复。
    /// 原文件存在但无法解码时，先挪到 `<文件名>.corrupt-<时间>` 再写入新记录；
    /// 无法读取、备份失败或写入失败时返回 `false`，不静默覆盖旧记录。
    @discardableResult
    func append(_ new: [DevCleanupLogEntry]) -> Bool {
        guard !new.isEmpty else { return true }
        return Self.fileLock.withLock {
            let previous: [DevCleanupLogEntry]
            switch loadState() {
            case let .loaded(entries):
                previous = entries
            case .missing:
                previous = []
            case .unreadable:
                return false
            case .corrupt:
                guard moveAsideCorruptFile() else { return false }
                previous = []
            }
            let known = Set(previous.map(\.id))
            let fresh = new.filter { !known.contains($0.id) }
            guard !fresh.isEmpty else { return true }
            let entries = Self.trimmed(fresh + previous)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(entries)
                try data.write(to: url, options: .atomic)
                return true
            } catch {
                return false
            }
        }
    }

    /// 按上限保留记录（新的在前）。
    ///
    /// 「直接删除」的记录（不可能还在废纸篓里）最多留 `limit` 条；可能还在废纸篓里的记录不因为一次批量清理被挤掉，
    /// 只在总数超过硬上限时才按最旧的淘汰。所以先有几百条旧记录、再写进 600 条，旧的和这 600 条都还在。
    static func trimmed(_ entries: [DevCleanupLogEntry], limit: Int = limit, hardLimit: Int = hardLimit) -> [DevCleanupLogEntry] {
        var kept: [DevCleanupLogEntry] = []
        kept.reserveCapacity(min(entries.count, hardLimit))
        var permanent = 0
        for entry in entries {
            if entry.isPermanent {
                guard permanent < limit else { continue }
                permanent += 1
            }
            kept.append(entry)
            if kept.count >= hardLimit { break }
        }
        return kept
    }

    private func moveAsideCorruptFile() -> Bool {
        let directory = url.deletingLastPathComponent()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let baseName = "\(url.lastPathComponent).corrupt-\(stamp)"
        var backup = directory.appendingPathComponent(baseName)
        if FileManager.default.fileExists(atPath: backup.path) {
            backup = directory.appendingPathComponent("\(baseName)-\(UUID().uuidString.prefix(8))")
        }
        do {
            try FileManager.default.moveItem(at: url, to: backup)
        } catch {
            return false
        }
        pruneCorruptBackups()
        return true
    }

    private func pruneCorruptBackups() {
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".corrupt-"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let backups = names.filter { $0.hasPrefix(prefix) }.sorted()
        guard backups.count > Self.maxCorruptBackups else { return }
        for old in backups.dropLast(Self.maxCorruptBackups) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(old))
        }
    }
}

/// 清理记录的批量写入器：开发者空间、项目构建产物、临时文件三个模型共用。
///
/// 移到废纸篓时，同一批清理最多攒 `batchSize`（默认 50）条或 `flushInterval`（默认 1 秒）写一次，
/// 避免上限提高到 5000 条后每移一项都重写整个记录文件；批量结束或中途取消时必须把剩下的写掉。
/// 「直接删除」（`immediate == true`）每一项仍然立刻落盘，因为它找不回来。
/// 写失败的条目收集起来，在 `finish()` 时补写一次；`DevCleanupLog.append` 按 id 去重，不会重复。
final class DevCleanupLogBatcher: @unchecked Sendable {
    static let defaultBatchSize = 50
    static let defaultFlushInterval: TimeInterval = 1.0

    private let lock = NSLock()
    private let writer: @Sendable ([DevCleanupLogEntry]) -> Bool
    private let immediate: Bool
    private let batchSize: Int
    private let flushInterval: TimeInterval
    private let now: @Sendable () -> TimeInterval

    private var pending: [DevCleanupLogEntry] = []
    private var firstPendingAt: TimeInterval?
    private var unwritten: [DevCleanupLogEntry] = []

    convenience init(
        logStore: DevCleanupLog,
        immediate: Bool,
        batchSize: Int = DevCleanupLogBatcher.defaultBatchSize,
        flushInterval: TimeInterval = DevCleanupLogBatcher.defaultFlushInterval,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.init(
            immediate: immediate,
            batchSize: batchSize,
            flushInterval: flushInterval,
            now: now,
            writer: { logStore.append($0) }
        )
    }

    init(
        immediate: Bool,
        batchSize: Int = DevCleanupLogBatcher.defaultBatchSize,
        flushInterval: TimeInterval = DevCleanupLogBatcher.defaultFlushInterval,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        writer: @escaping @Sendable ([DevCleanupLogEntry]) -> Bool
    ) {
        self.writer = writer
        self.immediate = immediate
        self.batchSize = max(1, batchSize)
        self.flushInterval = max(0, flushInterval)
        self.now = now
    }

    /// 记下一条已动过的记录。直接删除时立刻写；移到废纸篓时攒够条数或超时才写。
    func append(_ entry: DevCleanupLogEntry) {
        lock.withLock {
            if immediate {
                if !writer([entry]) {
                    unwritten.append(entry)
                }
                return
            }
            let timestamp = now()
            pending.append(entry)
            if firstPendingAt == nil {
                firstPendingAt = timestamp
            }
            if pending.count >= batchSize || timestamp - (firstPendingAt ?? timestamp) >= flushInterval {
                flushPendingLocked()
            }
        }
    }

    /// 立即把缓冲区里还没写掉的记录落盘（供 `defer` 或中途取消时使用）。
    /// 写失败的条目转入 `unwritten`，留待 `finish()` 补写。
    func flushPending() {
        lock.withLock {
            flushPendingLocked()
        }
    }

    /// 批量结束时调用：写掉剩下的缓冲条目，并把之前写失败的条目补写一次。
    /// 返回是否全部落盘成功（没有任何条目待写或全部写成功时为 `true`）。
    @discardableResult
    func finish() -> Bool {
        lock.withLock {
            guard !pending.isEmpty || !unwritten.isEmpty else { return true }
            let toWrite = unwritten + pending
            pending.removeAll()
            firstPendingAt = nil
            // `DevCleanupLog.append` 期望新的在前，而这里按发生顺序收集，所以倒序传入。
            if writer(toWrite.reversed()) {
                unwritten.removeAll()
                return true
            } else {
                unwritten = toWrite
                return false
            }
        }
    }

    private func flushPendingLocked() {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll()
        firstPendingAt = nil
        // `DevCleanupLog.append` 期望新的在前，而这里按发生顺序收集，所以倒序传入。
        if !writer(batch.reversed()) {
            unwritten.append(contentsOf: batch)
        }
    }
}

// MARK: - 执行

enum DevCleanupService {
    enum SkipReason: Equatable, Sendable {
        case notAuthorized
        /// 已经不在目录表的范围里（被移走、换成了符号链接、或者成了最新的设备支持文件）。
        case noLongerEligible
        case appRunning(String)
        /// 最近用过（Claude iOS 模拟器的构建缓存，规则 13）。
        case recentlyUsed
        /// 现在有编译器或构建工具（xcodebuild 等）在运行，或里面最近有改动／没查完（DerivedData，规则 14）。
        case buildRunning
        /// 对应的进程正在运行（或无法读取进程表）。
        case processRunning
        /// Android 模拟器可能正在运行（或无法确认锁状态）。
        case avdInUse
        /// Playwright 浏览器仍被项目引用（或无法确认 `.links`）。
        case playwrightInUse
        case trashFailed
    }

    struct Result: Sendable {
        var moved: [DevCleanupLogEntry] = []
        var skipped: [(candidate: DevCandidate, reason: SkipReason)] = []
        var freedSize: Int64 { moved.reduce(0) { $0 + $1.size } }
        var incomplete: Int { moved.filter { $0.isComplete == false }.count }
    }

    /// 移动前再核对每一项，然后移到废纸篓（`permanently` 时直接删除，马上腾出空间）。
    /// `runningBundleIDs` 接收闭包，每一项移动前现查；调用方负责在调用期间保持各位置的访问权。
    static func trash(
        _ candidates: [DevCandidate],
        permanently: Bool = false,
        roots: [DevRoot: URL],
        runningBundleIDs: @Sendable () -> Set<String>,
        mutator: any FileSystemMutating,
        now: Date = Date(),
        scanner: DevCacheScanner = DevCacheScanner(),
        catalog: [DevTarget] = DevTargetCatalog.all,
        buildRunning: @Sendable () -> Bool = { TempScanner.isBuildRunning() },
        runningProcesses: @Sendable () -> [String]? = { TempScanner.runningProcessNames() },
        runningProcessPaths: @Sendable () -> [String]? = { DevCacheScanner.runningExecutablePaths() },
        runningProcessUsage: @Sendable () -> [DevCacheScanner.ProcessUsage]? = { DevCacheScanner.runningProcessUsages() },
        homeURL: URL? = nil,
        isCancelled: @Sendable () -> Bool = { false },
        onItem: (@Sendable (DevCleanupLogEntry) -> Void)? = nil
    ) -> Result {
        var result = Result()
        var playwrightUsageCache: [String: DevCacheScanner.PlaywrightUsage] = [:]
        // 规则 14：每一项移动前都现查一次，扫描之后才开始的构建也挡得住（每项一次，因为一批可能要清理很久）。
        for candidate in candidates {
            // 用户点了「停止」：手上这一项已经处理完，后面的不再开始（已经动过的照常记录）。
            if isCancelled() { break }
            guard let root = roots[candidate.root] else {
                result.skipped.append((candidate, .notAuthorized)); continue
            }
            guard let target = catalog.first(where: { $0.id == candidate.targetID }),
                  case .cleanable = target.handling else {
                result.skipped.append((candidate, .noLongerEligible)); continue
            }
            if permanently && target.trashOnly {
                result.skipped.append((candidate, .noLongerEligible)); continue
            }
            let currentRunning = runningBundleIDs()
            if let running = target.guardingApps(forItemNamed: (candidate.homeRelativePath as NSString).lastPathComponent)
                .first(where: currentRunning.contains) {
                result.skipped.append((candidate, .appRunning(running))); continue
            }
            // 现在还在目录表给出的位置里（重新推一遍，而不是相信扫描时的结果）。
            let prefix = candidate.root.homeRelativePath + "/"
            let inside = candidate.homeRelativePath.hasPrefix(prefix)
                ? String(candidate.homeRelativePath.dropFirst(prefix.count)) : ""
            let isNamedFile: Bool
            if case .namedChildren = target.layout { isNamedFile = true } else { isNamedFile = false }
            let url = root.appendingPathComponent(inside, isDirectory: !isNamedFile)
            let existsOK = isNamedFile
                ? DevCacheScanner.isRealRegularFilePath(url, under: root)
                : DevCacheScanner.isRealDirectoryPath(url, under: root)
            guard !inside.isEmpty, existsOK else {
                result.skipped.append((candidate, .noLongerEligible)); continue
            }
            if case let .childrenNotIn(deviceSets) = target.layout {
                // 逐个核对时只重读设备目录（几项），避免为上千个孤儿日志文件夹反复枚举 Logs/CoreSimulator。
                let base = target.path == "." ? root : root.appendingPathComponent(target.path, isDirectory: true)
                guard url.deletingLastPathComponent().standardizedFileURL.path == base.standardizedFileURL.path,
                      SimulatorScanner.isUDID(url.lastPathComponent),
                      let known = DevCacheScanner.knownDeviceUDIDs(in: deviceSets, under: root),
                      !known.contains(url.lastPathComponent.uppercased()) else {
                    result.skipped.append((candidate, .noLongerEligible)); continue
                }
            } else if target.layout == .antigravityScratchDerivedData {
                // 只核对这一条路径：调 locations(of:) 会把每份 scratch 下的 DerivedData 全部重走一遍，
                // 选 K 项、共 N 个文件夹时就是 K×N 次整树遍历（每项最多 5 万项）。
                guard DevCacheScanner.isAntigravityScratchDerivedDataCandidate(url, root: root, isCancelled: isCancelled) else {
                    result.skipped.append((candidate, .noLongerEligible)); continue
                }
            } else {
                let current = Set(scanner.locations(of: target, root: root, now: now).map { $0.standardizedFileURL.path })
                guard current.contains(url.standardizedFileURL.path) else {
                    result.skipped.append((candidate, .noLongerEligible)); continue
                }
            }
            if target.layout == .playwrightBrowsers {
                let key = "\(target.root.rawValue)/\(target.path)"
                let usage: DevCacheScanner.PlaywrightUsage
                if let cached = playwrightUsageCache[key] {
                    usage = cached
                } else {
                    let base = target.path == "." ? root : root.appendingPathComponent(target.path, isDirectory: true)
                    let fresh = DevCacheScanner.playwrightUsage(in: base, roots: roots, homeURL: homeURL)
                    playwrightUsageCache[key] = fresh
                    usage = fresh
                }
                if usage.blockAll || usage.usedBy[url.lastPathComponent] != nil {
                    result.skipped.append((candidate, .playwrightInUse)); continue
                }
            }
            if target.layout == .antigravityScratchDerivedData,
               DevCacheScanner.isAntigravityConversationRecent(forScratchDerivedData: url, root: root, now: now) {
                result.skipped.append((candidate, .recentlyUsed)); continue
            }
            // 规则 13：扫描之后可能又开始用了，移动前再看一遍。
            // 规则 15：DerivedData 的源项目在这里重新读一次（源项目又出现了就回到 7 天，不能拿扫描时的结论）。
            let orphanWorkspaceMissing = target.orphanWorkspaceMinimumAge != nil
                && DevCacheScanner.isOrphanWorkspace(at: url)
            let minimumAge = target.minimumAge(orphanWorkspaceMissing: orphanWorkspaceMissing) ?? 0
            if case .cleanable = target.handling {
                if DevCacheScanner.isRecentlyUsed(target: target, url: url, minimumAge: minimumAge, now: now) {
                    result.skipped.append((candidate, .recentlyUsed)); continue
                }
                // 建议项在删除前重新核对修改时间与工具使用记录（例如 Cargo 的 .global-cache），
                // 避免扫描后 CLI 开始构建却仍删掉缓存；用户手动勾选的较新项不在此拦截。
                if candidate.isPreselected, target.childActivityFile == nil {
                    let modified = DevCacheScanner.latestModification(of: url)
                    let lastActivity: Date?
                    if !target.activityMarkers.isEmpty {
                        lastActivity = DevCacheScanner.latestMarkerModification(target.activityMarkers, root: root)
                            .map { max($0, modified) }
                    } else {
                        lastActivity = modified
                    }
                    guard let lastActivity, now.timeIntervalSince(lastActivity) >= minimumAge else {
                        result.skipped.append((candidate, .recentlyUsed)); continue
                    }
                }
            }
            if let within = target.skipIfModifiedWithin,
               now.timeIntervalSince(DevCacheScanner.latestModification(of: url)) < within {
                result.skipped.append((candidate, .recentlyUsed)); continue
            }
            if let within = target.blockIfModifiedWithin,
               now.timeIntervalSince(DevCacheScanner.latestModification(of: url)) < within {
                result.skipped.append((candidate, .recentlyUsed)); continue
            }
            if target.guardsAVDLock,
               DevCacheScanner.isEmulatorRunning(among: runningProcesses())
                   || DevCacheScanner.isAVDInUse(at: DevCacheScanner.avdDirectory(ofSnapshot: url), now: now) {
                result.skipped.append((candidate, .avdInUse)); continue
            }
            if target.guardsParentProcessName {
                let parentName = url.deletingLastPathComponent().lastPathComponent
                if runningBundleIDs().contains(parentName)
                    || DevCacheScanner.isProcessRunning(named: parentName, among: runningProcesses()) {
                    result.skipped.append((candidate, .processRunning)); continue
                }
            }
            if target.guardsProcessExecutablePath,
               DevCacheScanner.isAnyExecutableInside(url, paths: runningProcessPaths()) {
                result.skipped.append((candidate, .processRunning)); continue
            }
            if target.guardsProcessUsage,
               DevCacheScanner.isFolderInUse(url, project: nil, usages: runningProcessUsage()) != false {
                result.skipped.append((candidate, .processRunning)); continue
            }
            // 规则 14：现在有编译器或构建工具在运行（读不出来也算），或里面最近有改动／没查完：不动。
            if target.guardsBuildProcesses, buildRunning() {
                result.skipped.append((candidate, .buildRunning)); continue
            }
            // 与扫描一致：第一层看起来够旧的才往深处看；用户明确选了的较新项目照旧（有构建在跑时上面已经挡住）。
            if target.deepActivityScan, !target.sharedCacheChildren.contains(url.lastPathComponent),
               now.timeIntervalSince(DevCacheScanner.latestModification(of: url)) >= minimumAge {
                if let deep = scanner.deepWalker(url, scanner.deepLimit, isCancelled) {
                    guard now.timeIntervalSince(deep) >= minimumAge else {
                        result.skipped.append((candidate, .buildRunning)); continue
                    }
                } else if isCancelled() {
                    // 复核被打断：什么都不知道，不动。
                    result.skipped.append((candidate, .buildRunning)); continue
                } else if candidate.isPreselected {
                    // 建议项没查完：宁可不动，等下次能查完再说。
                    result.skipped.append((candidate, .buildRunning)); continue
                }
                // 用户亲手勾选、又只是文件太多没查完的：照常往下走（构建、App 的守卫上面都已经查过）。
            }
            // 失败时要按删除前刚量的大小算腾出多少，避免扫描后变大过导致部分删除算成 0。
            let sizeBeforeDelete = permanently ? scanner.sizer(url, isCancelled) : candidate.size
            // 耗时量完大小之后再确认一次目标 App 没刚打开。
            let latestRunning = runningBundleIDs()
            if let running = target.guardingApps(forItemNamed: (candidate.homeRelativePath as NSString).lastPathComponent)
                .first(where: latestRunning.contains) {
                result.skipped.append((candidate, .appRunning(running))); continue
            }
            if target.guardsParentProcessName, latestRunning.contains(url.deletingLastPathComponent().lastPathComponent) {
                result.skipped.append((candidate, .processRunning)); continue
            }
            // Go 构建缓存：移动或删除前再核对一次是否出现了非空 fuzz 目录或变得无法读取。
            if target.id == "go.buildCache", DevCacheScanner.hasGoFuzzCorpus(at: url) {
                result.skipped.append((candidate, .noLongerEligible)); continue
            }
            do {
                // 直接删除时不留废纸篓位置（记录里为空）。
                let trashPath: String
                if permanently {
                    try mutator.removePermanently(url)
                    trashPath = ""
                } else {
                    trashPath = try mutator.moveToTrash(url).path
                }
                let entry = DevCleanupLogEntry(id: UUID(), at: now, homeRelativePath: candidate.homeRelativePath,
                                               size: candidate.size, trashPath: trashPath)
                result.moved.append(entry)
                onItem?(entry)
            } catch {
                if permanently {
                    // 删到一半失败：重新量一遍剩下的，按实际删掉的记。
                    let left = (try? FileInspection.fileType(at: url)) == nil ? 0 : scanner.sizer(url, isCancelled)
                    let freed = max(0, sizeBeforeDelete - left)
                    if freed > 0 {
                        let entry = DevCleanupLogEntry(id: UUID(), at: now, homeRelativePath: candidate.homeRelativePath,
                                                       size: freed, trashPath: "", isComplete: false)
                        result.moved.append(entry)
                        onItem?(entry)
                        continue
                    }
                }
                result.skipped.append((candidate, .trashFailed))
            }
        }
        return result
    }

    /// 兼容旧调用方的便利重载：传入固定的运行中 App 集合。
    static func trash(
        _ candidates: [DevCandidate],
        permanently: Bool = false,
        roots: [DevRoot: URL],
        runningBundleIDs: Set<String>,
        mutator: any FileSystemMutating,
        now: Date = Date(),
        scanner: DevCacheScanner = DevCacheScanner(),
        catalog: [DevTarget] = DevTargetCatalog.all,
        buildRunning: @Sendable () -> Bool = { TempScanner.isBuildRunning() },
        runningProcesses: @Sendable () -> [String]? = { TempScanner.runningProcessNames() },
        runningProcessPaths: @Sendable () -> [String]? = { DevCacheScanner.runningExecutablePaths() },
        runningProcessUsage: @Sendable () -> [DevCacheScanner.ProcessUsage]? = { DevCacheScanner.runningProcessUsages() },
        homeURL: URL? = nil,
        isCancelled: @Sendable () -> Bool = { false },
        onItem: (@Sendable (DevCleanupLogEntry) -> Void)? = nil
    ) -> Result {
        trash(candidates, permanently: permanently, roots: roots, runningBundleIDs: { runningBundleIDs },
              mutator: mutator, now: now, scanner: scanner, catalog: catalog, buildRunning: buildRunning,
              runningProcesses: runningProcesses, runningProcessPaths: runningProcessPaths,
              runningProcessUsage: runningProcessUsage,
              homeURL: homeURL, isCancelled: isCancelled, onItem: onItem)
    }

    static func runningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }
}
