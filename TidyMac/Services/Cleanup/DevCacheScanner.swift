import Foundation

/// 按目录表扫描开发者缓存。只读：只列举和计算大小，不移动任何东西。
struct DevCacheScanner: Sendable {
    struct Input: Sendable {
        /// 已授权并解析好的位置；没授权的位置不在里面，对应的目录表项直接跳过。
        let roots: [DevRoot: URL]
        let runningBundleIDs: Set<String>
        let now: Date
        var catalog: [DevTarget] = DevTargetCatalog.all
    }

    /// 计算文件夹占用（可注入，测试用确定的值）。
    var sizer: @Sendable (URL) -> Int64 = DevCacheScanner.allocatedSize

    func scan(_ input: Input, isCancelled: @Sendable () -> Bool = { false }) -> DevCleanupReport {
        var candidates: [DevCandidate] = []
        var notices: [DevNotice] = []
        for target in input.catalog {
            if isCancelled() { break }
            guard let root = input.roots[target.root] else { continue }
            for url in locations(of: target, root: root) {
                if isCancelled() { break }
                let relative = homeRelativePath(url, root: root, target: target)
                switch target.handling {
                case let .cleanable(preselect, minimumAge):
                    let size = sizer(url)
                    guard size > 0 else { continue }   // 没有可腾的空间就不列
                    let modified = Self.latestModification(of: url)
                    let blocked = target.runningAppBundleIDs.first { input.runningBundleIDs.contains($0) }
                    let oldEnough = input.now.timeIntervalSince(modified) >= minimumAge
                    candidates.append(DevCandidate(
                        targetID: target.id,
                        root: target.root,
                        homeRelativePath: relative,
                        owner: target.owner,
                        size: size,
                        modifiedAt: modified,
                        blockedBy: blocked,
                        isPreselected: preselect && blocked == nil && oldEnough
                    ))
                case let .advisory(command):
                    notices.append(DevNotice(targetID: target.id, homeRelativePath: relative, owner: target.owner,
                                              size: sizer(url), isProtected: false, command: command))
                case .protected:
                    notices.append(DevNotice(targetID: target.id, homeRelativePath: relative, owner: target.owner,
                                              size: sizer(url), isProtected: true, command: nil))
                }
            }
        }
        return DevCleanupReport(candidates: candidates, notices: notices, scannedAt: input.now)
    }

    // MARK: 位置

    /// 目录表项在磁盘上对应的文件夹。路径上任何一层是符号链接、或目标不是真正的文件夹，都不算（规则 5）。
    func locations(of target: DevTarget, root: URL) -> [URL] {
        let base = target.path == "." ? root : root.appendingPathComponent(target.path, isDirectory: true)
        guard Self.isRealDirectoryPath(base, under: root) else { return [] }
        switch target.layout {
        case .directory:
            return [base]
        case .eachChild:
            return Self.childDirectories(of: base)
        case .deviceSupport:
            return Self.olderDeviceSupport(in: base)
        case let .matchingChildren(prefixes, subpath):
            return Self.childDirectories(of: base)
                .filter { child in prefixes.contains { child.lastPathComponent.hasPrefix($0) } }
                .map { $0.appendingPathComponent(subpath, isDirectory: true) }
                .filter { Self.isRealDirectoryPath($0, under: root) }
        }
    }

    private func homeRelativePath(_ url: URL, root: URL, target: DevTarget) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        let inside = path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : ""
        return inside.isEmpty ? target.root.homeRelativePath : target.root.homeRelativePath + "/" + inside
    }

    /// 从 `root` 到 `url` 的每一层都存在、都是真正的文件夹（不是符号链接）。
    static func isRealDirectoryPath(_ url: URL, under root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path == rootPath || path.hasPrefix(rootPath + "/") else { return false }
        var current = root.standardizedFileURL
        guard (try? FileInspection.fileType(at: current)) == .directory else { return false }
        let rest = path == rootPath ? "" : String(path.dropFirst(rootPath.count + 1))
        for component in rest.split(separator: "/") {
            guard component != "..", component != "." else { return false }
            current.appendPathComponent(String(component), isDirectory: true)
            guard (try? FileInspection.fileType(at: current)) == .directory else { return false }
        }
        return true
    }

    static func childDirectories(of url: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.sorted()
            .filter { !$0.hasPrefix(".") }
            .map { url.appendingPathComponent($0, isDirectory: true) }
            .filter { (try? FileInspection.fileType(at: $0)) == .directory }
    }

    // MARK: 设备支持文件

    /// 「iPhone15,2 18.1 (22B83)」「17.4 (21E213)」里的系统版本。认不出版本的返回 nil。
    static func deviceSupportVersion(_ name: String) -> [Int]? {
        guard let match = name.range(of: #"(?<![\d,])\d+\.\d+(\.\d+)?(?=\s*\()"#, options: .regularExpression)
            ?? name.range(of: #"(?<![\d,])\d+\.\d+(\.\d+)?"#, options: .regularExpression)
        else { return nil }
        return name[match].split(separator: ".").compactMap { Int($0) }
    }

    /// 除了最新版本之外的设备支持文件。认不出版本的一律保留（不确定就不动）。
    static func olderDeviceSupport(in url: URL) -> [URL] {
        let children = childDirectories(of: url)
        let versions = children.compactMap { child in deviceSupportVersion(child.lastPathComponent).map { (child, $0) } }
        guard let newest = versions.map(\.1).max(by: { $0.lexicographicallyPrecedes($1) }) else { return [] }
        return versions.filter { $0.1.lexicographicallyPrecedes(newest) }.map(\.0)
    }

    // MARK: 时间与大小

    /// 文件夹自身与第一层内容里最新的修改时间：粗略代表「最近有没有在用」。
    static func latestModification(of url: URL) -> Date {
        var latest = (try? FileInspection.version(at: url).modifiedAt) ?? .distantPast
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        for name in names.prefix(2_000) {
            if let date = try? FileManager.default.attributesOfItem(atPath: url.appendingPathComponent(name).path)[.modificationDate] as? Date,
               date > latest {
                latest = date
            }
        }
        return latest
    }

    /// 实际占用的磁盘空间（不跟随符号链接）。
    static func allocatedSize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true
            else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }
}
