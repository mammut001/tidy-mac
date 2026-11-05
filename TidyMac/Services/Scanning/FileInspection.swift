import Foundation
import UniformTypeIdentifiers

enum FileType: Equatable {
    case regular
    case directory
    case symlink
    case other
}

/// 文件系统只读检查。
///
/// 全部使用 `lstat`，不跟随符号链接；读取失败必须显式返回错误，
/// 不能用默认值伪装成"可以处理"。
enum FileInspection {
    static func fileType(at url: URL) throws -> FileType {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .regular
        case S_IFDIR: return .directory
        case S_IFLNK: return .symlink
        default: return .other
        }
    }

    /// 读取身份与版本。失败时抛错，由调用方标记为不可读或跳过。
    static func version(at url: URL) throws -> FileVersion {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let identity = FileIdentity(
            deviceID: UInt64(truncatingIfNeeded: info.st_dev),
            fileID: UInt64(truncatingIfNeeded: info.st_ino)
        )
        return FileVersion(
            identity: identity,
            size: Int64(info.st_size),
            modifiedAt: Date(
                timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                    + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
            ),
            statusChangedAt: Date(
                timeIntervalSince1970: TimeInterval(info.st_ctimespec.tv_sec)
                    + TimeInterval(info.st_ctimespec.tv_nsec) / 1_000_000_000
            )
        )
    }

    /// 文件是否可读（R_OK）。只做轻量检查，不打开文件内容。
    static func isReadable(at url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return access(path, R_OK) == 0
        }
    }

    static func isHidden(at url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix(".")
    }

    static func isPackage(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
    }

    /// 云端占位项：iCloud 未下载。第一版不触发下载。
    static func isCloudPlaceholder(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true
        else { return false }
        switch values.ubiquitousItemDownloadingStatus {
        case .some(.current), .some(.downloaded): return false
        case .some(.notDownloaded): return true
        default: return true // 状态不明时保守地不处理
        }
    }

    static func contentType(at url: URL) -> UTType? {
        (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
    }

    /// 下载临时项：Safari／Chrome 等浏览器在下载中会使用的中间文件名。
    static func isTemporaryDownload(at url: URL) -> Bool {
        let name = url.lastPathComponent
        // 浏览器下载中的扩展名
        if name.hasSuffix(".download") || name.hasSuffix(".crdownload") || name.hasSuffix(".part") {
            return true
        }
        // Safari 的 .download 目录/文件与部分客户端的临时标记
        if name.hasSuffix(".aria2") { return true }
        return false
    }

    /// 体积单位格式化，界面与日志共用。
    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
