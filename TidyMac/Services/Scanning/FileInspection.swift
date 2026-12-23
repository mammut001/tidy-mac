import Darwin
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

    /// 列出文件夹失败时的错误：只用来分辨「没权限」和「不存在」。能列出来返回 nil。
    ///
    /// 沙盒里没授权的文件夹（例如只授权了 ~ 却拒绝 macOS 问的「文稿」）列举会失败，
    /// 但 `lstat` 还能成功——只看「列不出来」分不清是空文件夹还是没权限，所以要看错误码。
    static func listingError(at url: URL) -> POSIXErrorCode? {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: url.path)
            return nil
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoPermissionError {
                return .EACCES
            }
            if nsError.domain == NSPOSIXErrorDomain {
                return POSIXErrorCode(rawValue: Int32(nsError.code))
            }
            return nil
        }
    }

    /// 是不是「没权限」（EPERM／EACCES）。
    static func isPermissionDenied(_ code: POSIXErrorCode?) -> Bool {
        code == .EPERM || code == .EACCES
    }

    /// 列这个文件夹是不是因为没权限失败的。不存在的（ENOENT）不算：那是文件夹没了，不是没权限。
    static func isPermissionDeniedListing(at url: URL) -> Bool {
        isPermissionDenied(listingError(at: url))
    }

    /// 这一层里因为没权限而列不出来的子文件夹（相对 `directory` 的路径，按名字排序）。
    ///
    /// 只报告这一层：macOS 的「文稿」「桌面」「下载」这类授权是按顶层文件夹问的，
    /// 提示「没读到哪个文件夹」时也应该说顶层那一个。不存在的文件夹不报告。
    /// 默认与 `WorktreeScanner.discoverRepositories` 同一口径，跳过 `.Trash` 等不会进去找仓库的文件夹。
    static func unreadableChildren(
        of directory: URL,
        including: (String) -> Bool = WorktreeScanner.shouldEnterDirectory(named:)
    ) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted().compactMap { name in
            guard including(name) else { return nil }
            let url = directory.appendingPathComponent(name, isDirectory: true)
            guard (try? fileType(at: url)) == .directory else { return nil }
            return isPermissionDeniedListing(at: url) ? name : nil
        }
    }

    /// 隐藏项：以「.」开头、带 UF_HIDDEN 标志（Finder 不显示），或以「~$」开头的文件。
    ///
    /// Office 打开文稿时会在旁边建「~$文稿名.pptx」所有者文件，在 APFS 上它只靠 UF_HIDDEN 隐藏，
    /// 名字不以「.」开头；在 exFAT／SMB 等不支持该标志的卷上只能靠「~$」前缀认出来。
    /// 标志用 `lstat` 读取，不跟随符号链接；读取失败按「不隐藏」处理，由后面的类型检查报告不可读。
    static func isHidden(at url: URL) -> Bool {
        let name = url.lastPathComponent
        if name.hasPrefix(".") || name.hasPrefix("~$") { return true }
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard result == 0 else { return false }
        return info.st_flags & UInt32(UF_HIDDEN) != 0
    }

    static func isPackage(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
    }

    /// 文件是否被锁定（Finder「显示简介 › 已锁定」，即 `UF_IMMUTABLE`／`SF_IMMUTABLE`）。
    ///
    /// 锁定的文件改名会以 EPERM 失败。自动整理与重评估据此先把它们排除在计划之外，
    /// 否则每次扫描都会提交一次、写一条「未知错误」的失败记录，文件却一直留在原处。
    /// 与 `isHidden` 一样用 `lstat` 读取，不跟随符号链接；读不到时按「没锁定」处理，
    /// 由后面的类型检查报告真正的原因。
    static func isLocked(at url: URL) -> Bool {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard result == 0 else { return false }
        return info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0
    }

    /// 在当前线程上暂时关闭「访问占位项时自动下载」（`IOPOL_MATERIALIZE_DATALESS_FILES_OFF`），
    /// 避免列举云盘目录时让系统去拉目录列表或文件内容。只影响当前线程，结束后恢复原值。
    static func withoutMaterializingDatalessFiles<T>(_ body: () throws -> T) rethrows -> T {
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        let changed = previous >= 0
            && previous != IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            && setiopolicy_np(
                IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                IOPOL_SCOPE_THREAD,
                IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            ) == 0
        defer {
            if changed {
                _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }
        return try body()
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

    /// 卷的持久 UUID（`volumeUUIDString`）。
    ///
    /// 同一块盘重新挂载后 `st_dev` 可能变，卷 UUID 不变，因此认出「还是同一块盘」要靠它。
    /// 卷没有 UUID（某些网络卷）或读不出来时返回 nil，调用方据此不做任何设备号换算。
    static func volumeUUID(at url: URL) -> String? {
        guard let value = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
              !value.isEmpty
        else { return nil }
        return value
    }

    /// 下载中的中间文件后缀：Safari「.download」包、Chrome／Edge「.crdownload」、
    /// Firefox「.part」、aria2／Motrix 的「.aria2」控制文件。
    static let inProgressDownloadSuffixes = [".download", ".crdownload", ".part", ".aria2"]

    /// 下载临时项：Safari／Chrome 等浏览器在下载中会使用的中间文件名。
    static func isTemporaryDownload(at url: URL) -> Bool {
        let name = url.lastPathComponent
        return inProgressDownloadSuffixes.contains { name.hasSuffix($0) }
    }

    /// 已经用上最终文件名、其实还在下载的文件：同一目录里有「<名字> + 下载中后缀」的兄弟项。
    ///
    /// - Firefox 先在最终名处放一个 0 字节占位文件，数据写进「<名字>.part」，下完才改名覆盖占位文件。
    /// - aria2／Motrix 把数据直接写进最终名（常常预先分配好完整大小），旁边放「<名字>.aria2」控制文件；
    ///   暂停时数据文件既不变大也不变时间，两次元数据观察拦不住。
    /// - 非空文件旁边的 `.part`／`.crdownload`／`.download` 只可能是以前中断下载留下的残余
    ///   （Chrome／Safari 下完前不会创建最终名，Firefox 占位文件是 0 字节），不能因为残留把已下完的同名文件永久藏起来。
    ///
    /// `siblingNames` 来自同一次目录列举：不额外读目录，也不逐个 stat。
    static func hasInProgressDownloadSibling(
        name: String,
        size: Int64 = 0,
        siblingNames: Set<String>
    ) -> Bool {
        if size == 0 {
            return inProgressDownloadSuffixes.contains { siblingNames.contains(name + $0) }
        }
        return siblingNames.contains(name + ".aria2")
    }

    /// 体积单位格式化，界面与日志共用。
    static func formatBytes(_ bytes: Int64) -> String {
        if bytes == 0 { return String(localized: "0 字节", comment: "file size of an empty file") }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
