import Foundation

/// 基于 security-scoped bookmark 的真实实现。
///
/// App Sandbox 下用户选择目录后，必须保存 bookmark 才能在下次启动恢复访问。
/// 解析失败或目录消失都要显式上报，不静默降级。
struct BookmarkDirectoryAccess: DirectoryAccessing {
    func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
        var isStale = false
        let url: URL
        do {
            // 自动打开位置时不挂载卷、不弹系统界面：整理目录在不可达的网络卷上时，
            // 前者会让菜单栏应用卡到网络超时，后者会反复弹出「连接服务器」。
            // 明确选择目录（NSOpenPanel）那条路径不受影响。
            url = try URL(
                resolvingBookmarkData: grant.bookmark,
                options: [.withSecurityScope, .withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw DirectoryAccessError.bookmarkResolutionFailed
        }

        guard !isStale else {
            // 书签过期：需要用户重新选择目录。这里不自动续期，
            // 因为续期可能悄悄扩大或改变授权范围。
            throw DirectoryAccessError.bookmarkStale
        }

        guard url.startAccessingSecurityScopedResource() else {
            throw DirectoryAccessError.denied
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            url.stopAccessingSecurityScopedResource()
            throw DirectoryAccessError.rootMissing
        }
        guard isDirectory.boolValue else {
            url.stopAccessingSecurityScopedResource()
            throw DirectoryAccessError.rootNotDirectory
        }

        let captured = url
        return GrantAccess(rootURL: captured) {
            captured.stopAccessingSecurityScopedResource()
        }
    }

    /// 从用户选择的目录创建授权记录。
    func makeGrant(for url: URL, clock: any DateProviding) throws -> DirectoryGrant {
        let bookmark = try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let identity = try? FileInspection.version(at: url).identity
        return DirectoryGrant(
            bookmark: bookmark,
            displayPath: url.path,
            rootIdentity: identity,
            createdAt: clock.now,
            lastVerifiedAt: clock.now,
            status: .active,
            // 记下卷 UUID：设备号（st_dev）在重新挂载后可能变，卷 UUID 不会变。
            volumeUUID: FileInspection.volumeUUID(at: url)
        )
    }
}
