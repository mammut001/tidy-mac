import Darwin
import Foundation
import Testing
@testable import TidyMac

/// 测试用临时目录与被授权目录。
///
/// 所有文件变更测试只在这里创建样本，不对真实个人文件做故障注入。
struct TestDirectory {
    let root: URL
    let grantID: UUID

    init(name: String = UUID().uuidString) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TidyMacTests-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        grantID = UUID()
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    /// 创建普通文件并返回其相对路径。
    @discardableResult
    func writeFile(_ name: String, contents: String = "sample", daysAgo: Int = 30) throws -> String {
        let url = root.appendingPathComponent(name)
        try contents.data(using: .utf8)?.write(to: url)
        if daysAgo > 0 {
            let date = Date().addingTimeInterval(-TimeInterval(daysAgo) * 86_400)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        return name
    }

    func url(_ relative: String) -> URL {
        root.appendingPathComponent(relative)
    }

    func exists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: url(relative).path)
    }

    func contents(of relative: String) -> String? {
        try? String(contentsOf: url(relative), encoding: .utf8)
    }
}

/// 直接使用文件 URL 的访问实现（跳过书签，便于测试）。
struct TemporaryDirectoryAccess: DirectoryAccessing {
    func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
        guard let path = grant.displayPath as String? else {
            throw DirectoryAccessError.denied
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw DirectoryAccessError.rootMissing
        }
        return GrantAccess(rootURL: url) {}
    }
}

/// 可注入失败的 mutator，用于部分失败与中断场景。
final class FlakyMutator: FileSystemMutating, @unchecked Sendable {
    private let base = POSIXFileSystemMutator()
    private let lock = NSLock()
    /// 从第几次移动开始失败（1 表示第一次调用就失败）。
    var failAtCall: Int?
    /// 是否在移动成功后抛错，模拟"文件已移动但结果丢失"。
    var failAfterMove = false
    /// 每次移动前的延迟，用于测试"执行中停止"。
    var delayPerMove: TimeInterval = 0
    /// 每次移动前的可选同步回调（收到从 1 开始的移动序号），用于确定性卡住或通知「第 N 次移动已开始」。
    var beforeMove: (@Sendable (Int) -> Void)?
    var moveCount = 0

    func moveWithoutOverwrite(from: URL, to: URL) throws {
        let (current, hook, delay, failAt, failAfter) = lock.withLock {
            moveCount += 1
            return (moveCount, beforeMove, delayPerMove, failAtCall, failAfterMove)
        }
        hook?(current)
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }

        if let failAt, current == failAt {
            throw FileSystemMutationError.operationRejected(EIO)
        }

        try base.moveWithoutOverwrite(from: from, to: to)

        if failAfter {
            throw FileSystemMutationError.operationRejected(EIO)
        }
    }

    func moveToTrash(_ url: URL) throws -> URL {
        try base.moveToTrash(url)
    }

    func createDirectory(at url: URL) throws {
        try base.createDirectory(at: url)
    }
}

func makeGrant(for directory: TestDirectory, clock: any DateProviding = SystemDateProvider()) -> DirectoryGrant {
    DirectoryGrant(
        id: directory.grantID,
        bookmark: Data(),
        displayPath: directory.root.path,
        rootIdentity: nil,
        createdAt: clock.now,
        lastVerifiedAt: clock.now,
        status: .active
    )
}

/// 等待模型回到空闲；超时直接记失败，避免后续的否定断言「什么都没动」误通过。
@MainActor
@discardableResult
func requireIdle(
    _ model: AppModel,
    timeout: TimeInterval = 10,
    sourceLocation: SourceLocation = #_sourceLocation
) async -> Bool {
    let idle = await model.waitUntilIdle(timeout: timeout)
    if !idle {
        Issue.record(
            "模型在 \(timeout) 秒内没有回到空闲状态（scans=\(model.scansStarted)/\(model.scansCompleted) isScanning=\(model.isScanning) isExecuting=\(model.isExecuting)）",
            sourceLocation: sourceLocation
        )
    }
    return idle
}

/// 线程安全的简单计数器，供测试回调统计调用次数。
final class TestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            storage += 1
            return storage
        }
    }

    var value: Int {
        lock.withLock { storage }
    }
}

/// 当前进程的物理内存占用（字节），读取失败返回 nil。
func currentPhysFootprintBytes() -> Int64? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
        }
    }
    guard result == KERN_SUCCESS else { return nil }
    return Int64(info.phys_footprint)
}

/// 创建稀疏文件（不真正写入整块数据），便于快速测试大文件读取路径。
func makeSparseFile(at url: URL, size: Int64) throws {
    let fd = open(url.path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    guard ftruncate(fd, off_t(size)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
