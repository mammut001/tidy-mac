import Foundation
import Darwin

/// 文件系统变更能力抽象。
///
/// 生产实现直接调用 POSIX API；测试实现可以注入失败，
/// 用来验证部分失败、逐项结果与中断核对。
protocol FileSystemMutating: Sendable {
    /// 归档移动：目标已存在时必须失败，绝不覆盖。
    func moveWithoutOverwrite(from: URL, to: URL) throws
    /// 归档移动，但目标最后一级名字按 `leafName` 的 UTF-8 原样传给系统。
    ///
    /// `URL.appendingPathComponent` 会把文件名转成文件系统表示（NFC 变成 NFD），
    /// 于是磁盘上的名字被悄悄改写：`한é.pdf` 变成分解的 jamo／重音，拷到 Windows／Linux
    /// 或上传到别的系统后名字对不上。源路径与父目录仍用文件系统表示，只把最后一级按原字节传。
    func moveWithoutOverwrite(from: URL, toParent parent: URL, leafName: String) throws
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
    /// 默认实现：退回按 URL 拼接的目标。真实实现会覆盖它，以保留文件名的原始字节。
    func moveWithoutOverwrite(from: URL, toParent parent: URL, leafName: String) throws {
        try moveWithoutOverwrite(from: from, to: parent.appendingPathComponent(leafName, isDirectory: false))
    }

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

    func moveWithoutOverwrite(from: URL, toParent parent: URL, leafName: String) throws {
        // 只把最后一级名字换成原样字节：`appendingPathComponent` 会把它转成文件系统表示，
        // 磁盘上的 NFC 名字就变成 NFD 了。父目录与源路径仍用文件系统表示。
        let leaf = Array(leafName.utf8) + [0]
        var failureCode: Int32 = 0
        let result = from.withUnsafeFileSystemRepresentation { source -> Int32 in
            guard let source else { return -1 }
            return parent.withUnsafeFileSystemRepresentation { parentPath -> Int32 in
                guard let parentPath else { return -1 }
                return leaf.withUnsafeBufferPointer { name -> Int32 in
                    guard let name = name.baseAddress else { return -1 }
                    let parentFD = open(parentPath, O_RDONLY | O_DIRECTORY)
                    guard parentFD >= 0 else { return -1 }
                    // 仍然是不覆盖的原子改名；exFAT 等卷会返回 ENOTSUP，由上层说明原因。
                    let renamed = renameatx_np(AT_FDCWD, source, parentFD, name, UInt32(RENAME_EXCL))
                    // 立刻取 errno：随后的 close 可能把它改掉。
                    if renamed != 0 { failureCode = errno }
                    close(parentFD)
                    return renamed
                }
            }
        }

        guard result == 0 else {
            let code = failureCode != 0 ? failureCode : errno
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
