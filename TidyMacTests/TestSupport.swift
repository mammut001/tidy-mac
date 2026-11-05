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
    var moveCount = 0

    func moveWithoutOverwrite(from: URL, to: URL) throws {
        if delayPerMove > 0 {
            Thread.sleep(forTimeInterval: delayPerMove)
        }
        lock.withLock { moveCount += 1 }
        let current = lock.withLock { moveCount }

        if let failAtCall, current == failAtCall {
            throw FileSystemMutationError.operationRejected(EIO)
        }

        try base.moveWithoutOverwrite(from: from, to: to)

        if failAfterMove {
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
