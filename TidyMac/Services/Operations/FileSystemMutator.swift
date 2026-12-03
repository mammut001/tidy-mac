import Foundation
import Darwin

/// 文件系统变更能力抽象。
///
/// 生产实现直接调用 POSIX API；测试实现可以注入失败，
/// 用来验证部分失败、逐项结果与中断核对。
protocol FileSystemMutating: Sendable {
    /// 归档移动：目标已存在时必须失败，绝不覆盖。
    func moveWithoutOverwrite(from: URL, to: URL) throws
    /// 移到系统废纸篓，返回系统给出的新位置（可能之后不可访问）。
    func moveToTrash(_ url: URL) throws -> URL
    /// 直接删除（不经过废纸篓）。只用于工具会自己重建的缓存，且调用方已经让你确认。
    func removePermanently(_ url: URL) throws
    /// 创建目录（含中间目录）。
    func createDirectory(at url: URL) throws
}

enum FileSystemMutationError: Error, Equatable {
    /// 目标已存在（包括大小写不敏感冲突）。
    case targetExists
    /// 源与目标在同一卷内，但底层操作被拒绝。
    case operationRejected(Int32)
    case trashUnavailable
}

extension FileSystemMutating {
    func removePermanently(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }
}

/// POSIX 实现。
struct POSIXFileSystemMutator: FileSystemMutating {
    func moveWithoutOverwrite(from: URL, to: URL) throws {
        // renameatx_np(RENAME_EXCL) 在目标存在时原子失败，包括大小写不敏感卷上的同名冲突。
        // 仅做 fileExists 预检查不足以保证不覆盖。
        let result = from.withUnsafeFileSystemRepresentation { source -> Int32 in
            guard let source else { return -1 }
            return to.withUnsafeFileSystemRepresentation { destination -> Int32 in
                guard let destination else { return -1 }
                // RENAME_EXCL 在目标已存在时返回 EEXIST，且不会替换目标。
                return renameatx_np(AT_FDCWD, source, AT_FDCWD, destination, UInt32(RENAME_EXCL))
            }
        }

        guard result == 0 else {
            let code = errno
            if code == EEXIST {
                throw FileSystemMutationError.targetExists
            }
            throw FileSystemMutationError.operationRejected(code)
        }
    }

    func moveToTrash(_ url: URL) throws -> URL {
        var resulting: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        } catch {
            throw FileSystemMutationError.trashUnavailable
        }
        guard let resulting else {
            throw FileSystemMutationError.trashUnavailable
        }
        return resulting as URL
    }

    func createDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}
