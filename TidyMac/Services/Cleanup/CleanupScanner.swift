import CryptoKit
import Foundation

/// 在授权目录顶层找出可以清理的文件。只读：不移动、不删除、不改任何东西。
///
/// 规矩见 `Cleanup.swift` 开头；每条规则一个函数，各自有测试。
struct CleanupScanner: Sendable {
    struct Options: Sendable {
        /// 最近这么久内改动过的文件不列出：可能还在下载或正在使用。
        var recentlyModifiedWindow: TimeInterval = 10 * 60
        /// 下载残余至少这么旧才列出；更旧（`incompletePreselectAge`）才算建议项。
        var incompleteMinimumAge: TimeInterval = 24 * 3600
        var incompletePreselectAge: TimeInterval = 3 * 24 * 3600
        /// 安装包、空文件至少这么旧才算建议项。
        var preselectMinimumAge: TimeInterval = 24 * 3600
        /// 「又大又久」：至少这么大、这么久没改动。
        var largeFileBytes: Int64 = 500 * 1024 * 1024
        var largeFileAge: TimeInterval = 90 * 24 * 3600
        /// 比对内容时单个文件的上限；更大的不算重复（不确定就不动）。
        var maxHashBytes: Int64 = 4 * 1024 * 1024 * 1024
        /// 读来检查敏感内容的纯文本上限。
        var sensitiveContentBytes = 64 * 1024
    }

    /// 顶层的一个条目（来自一次目录列举）。
    struct Entry: Equatable, Sendable {
        let name: String
        let version: FileVersion
        let isDirectory: Bool
    }

    struct Input: Sendable {
        let root: URL
        let entries: [Entry]
        let now: Date
        /// 用户表达过意图的文件身份（保留、稍后提醒、忽略、不要自动整理）。
        var protectedIdentities: Set<FileIdentity> = []
        /// 已知文件的 ID（让记录与历史对得上）；没有的新生成。
        var knownFileIDs: [FileIdentity: UUID] = [:]
        /// 已安装的 App 名（不含 .app），用来认出「已经装好的安装包」。
        var installedAppNames: [String] = []
    }

    var options = Options()

    // MARK: 列举

    /// 列出顶层的普通文件与普通文件夹。隐藏项、符号链接、包（.app、.download…）不列。
    static func listTopLevel(root: URL) -> [Entry] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return [] }
        return urls.compactMap { url in
            guard let type = try? FileInspection.fileType(at: url) else { return nil }
            switch type {
            case .regular:
                guard let version = try? FileInspection.version(at: url) else { return nil }
                return Entry(name: url.lastPathComponent, version: version, isDirectory: false)
            case .directory:
                guard !FileInspection.isPackage(at: url),
                      let version = try? FileInspection.version(at: url) else { return nil }
                return Entry(name: url.lastPathComponent, version: version, isDirectory: true)
            default:
                return nil
            }
        }
    }

    // MARK: 扫描

    func scan(_ input: Input, isCancelled: @Sendable () -> Bool = { false }) -> CleanupReport {
        let files = input.entries.filter { !$0.isDirectory }
        let folders = Set(input.entries.filter(\.isDirectory).map(\.name))
        let siblingNames = Set(input.entries.map(\.name))

        // 规则 4、5：用户表达过意图的、刚改动过的，一开始就排除，后面任何规则都看不到它们。
        // 下载中间文件（.part／.crdownload／.aria2…）只可能因为「中断的下载」被列出；
        // 不够旧的可能还在下载，任何规则都不能碰（它们的内容恰好相同，也不能当成重复）。
        let eligible = files.filter { entry in
            !input.protectedIdentities.contains(entry.version.identity)
                && input.now.timeIntervalSince(entry.version.modifiedAt) >= options.recentlyModifiedWindow
                && (!Self.isDownloadIntermediate(entry.name)
                    || incompleteDownloadReason(entry, siblings: siblingNames, now: input.now) != nil)
                // 旁边还有下载器控制文件（aria2）或 Firefox 的 .part：数据文件本身还没下完。
                && !FileInspection.hasInProgressDownloadSibling(
                    name: entry.name, size: entry.version.size, siblingNames: siblingNames)
        }

        var reasons: [String: CleanupCandidate.Reason] = [:]
        // 优先级：下载残余 > 空文件 > 重复 > 已解压 > 安装包 > 又大又久。一个文件只给一个理由。
        for entry in eligible where reasons[entry.name] == nil {
            if let reason = incompleteDownloadReason(entry, siblings: siblingNames, now: input.now) {
                reasons[entry.name] = reason
            } else if emptyFileReason(entry, siblings: siblingNames) {
                reasons[entry.name] = .emptyFile
            }
        }
        if isCancelled() { return CleanupReport(candidates: [], scannedAt: input.now) }

        // 重复：在全部顶层文件里找（包括受保护的——受保护的文件可以当「保留的那份」，但自己不会被列出）。
        // 下载中间文件不参与：不完整的数据既不能当副本，也不能当「保留的那份」。
        let duplicateMap = duplicates(
            among: files.filter { $0.version.size > 0 && !Self.isDownloadIntermediate($0.name) },
            root: input.root,
            isCancelled: isCancelled
        )
        for entry in eligible where reasons[entry.name] == nil {
            if let keeper = duplicateMap[entry.name] { reasons[entry.name] = .duplicate(keeper: keeper) }
        }
        if isCancelled() { return CleanupReport(candidates: [], scannedAt: input.now) }

        for entry in eligible where reasons[entry.name] == nil {
            if let folder = extractedArchiveFolder(entry, root: input.root, folders: folders) {
                reasons[entry.name] = .extractedArchive(folder: folder)
            } else if let installer = installerReason(entry, root: input.root, installedApps: input.installedAppNames) {
                reasons[entry.name] = installer
            } else if isLargeAndOld(entry, now: input.now) {
                reasons[entry.name] = .largeAndOld
            }
        }

        let candidates = eligible.compactMap { entry -> CleanupCandidate? in
            guard let reason = reasons[entry.name] else { return nil }
            let sensitive = isSensitive(entry, root: input.root)
            return CleanupCandidate(
                fileID: input.knownFileIDs[entry.version.identity] ?? UUID(),
                relativePath: entry.name,
                version: entry.version,
                reason: reason,
                isSensitive: sensitive,
                // 规则 6：敏感文件永远不算建议项。
                isPreselected: !sensitive && isPreselected(reason, entry: entry, now: input.now)
            )
        }
        // 副本的原件也是建议项时，副本不算建议项：否则「选中建议项」会把两份都移走，一个不剩。
        let preselected = candidates.filter(\.isPreselected)
        let unpaired = CleanupCandidate.copiesWithKeeperAlsoIn(preselected)
        let adjusted = candidates.map { candidate in
            guard unpaired.contains(candidate.id) else { return candidate }
            return CleanupCandidate(
                fileID: candidate.fileID, relativePath: candidate.relativePath, version: candidate.version,
                reason: candidate.reason, isSensitive: candidate.isSensitive, isPreselected: false)
        }
        return CleanupReport(candidates: adjusted, scannedAt: input.now)
    }

    // MARK: 规则 7：建议项

    func isPreselected(_ reason: CleanupCandidate.Reason, entry: Entry, now: Date) -> Bool {
        let age = now.timeIntervalSince(entry.version.modifiedAt)
        switch reason {
        case .duplicate, .extractedArchive:
            return true
        case .installer(let installedApp):
            return installedApp != nil && age >= options.preselectMinimumAge
        case .incompleteDownload:
            return age >= options.incompletePreselectAge
        case .emptyFile:
            return age >= options.preselectMinimumAge
        case .largeAndOld:
            return false
        }
    }

    // MARK: 下载残余

    /// `.crdownload`／`.part` 是中断下载留下的数据；`.aria2` 只有在数据文件已经不在时才是残余。
    /// 至少一天没动过才算「中断」，否则可能还在下。Safari 的 `.download` 是包，列举时已排除。
    func incompleteDownloadReason(_ entry: Entry, siblings: Set<String>, now: Date) -> CleanupCandidate.Reason? {
        guard now.timeIntervalSince(entry.version.modifiedAt) >= options.incompleteMinimumAge else { return nil }
        let name = entry.name
        if name.hasSuffix(".crdownload") || name.hasSuffix(".part") {
            return .incompleteDownload
        }
        if name.hasSuffix(".aria2") {
            let dataFile = String(name.dropLast(".aria2".count))
            return siblings.contains(dataFile) ? nil : .incompleteDownload
        }
        return nil
    }

    /// 浏览器／下载器的中间文件名。
    static func isDownloadIntermediate(_ name: String) -> Bool {
        FileInspection.inProgressDownloadSuffixes.contains { name.hasSuffix($0) }
    }

    // MARK: 空文件

    /// 0 字节文件。Firefox 下载时会先放一个 0 字节占位文件（旁边有 `.part`），那不是空文件。
    func emptyFileReason(_ entry: Entry, siblings: Set<String>) -> Bool {
        entry.version.size == 0
            && !FileInspection.hasInProgressDownloadSibling(name: entry.name, size: 0, siblingNames: siblings)
            && !FileInspection.inProgressDownloadSuffixes.contains { entry.name.hasSuffix($0) }
    }

    // MARK: 规则 3：重复

    /// 内容逐字节相同的文件：返回「副本名 → 保留的那份」。
    ///
    /// 先按大小分组（不同大小不可能相同），再算 SHA-256；同组里保留没有「 (1)」这类后缀、最早的那份。
    /// 超过 `maxHashBytes` 的不比对。读不了的文件不参与（不确定就不动）。
    func duplicates(among files: [Entry], root: URL, isCancelled: @Sendable () -> Bool) -> [String: String] {
        var result: [String: String] = [:]
        let bySize = Dictionary(grouping: files.filter { $0.version.size <= options.maxHashBytes }, by: \.version.size)
        for (_, group) in bySize where group.count > 1 {
            // 同一个文件的硬链接不是副本。
            let distinct = Dictionary(grouping: group, by: \.version.identity).compactMap(\.value.first)
            guard distinct.count > 1 else { continue }
            var byHash: [String: [Entry]] = [:]
            for entry in distinct {
                if isCancelled() { return [:] }
                guard let digest = Self.sha256(of: root.appendingPathComponent(entry.name), isCancelled: isCancelled) else { continue }
                byHash[digest, default: []].append(entry)
            }
            for (_, same) in byHash where same.count > 1 {
                let keeper = same.min(by: Self.keeperOrder)!
                for entry in same where entry.name != keeper.name {
                    result[entry.name] = keeper.name
                }
            }
        }
        return result
    }

    /// 保留哪一份：名字不带副本后缀的优先，其次最早修改的，再其次名字短的。
    static func keeperOrder(_ a: Entry, _ b: Entry) -> Bool {
        let ac = hasCopySuffix(a.name), bc = hasCopySuffix(b.name)
        if ac != bc { return !ac }
        if a.version.modifiedAt != b.version.modifiedAt { return a.version.modifiedAt < b.version.modifiedAt }
        if a.name.count != b.name.count { return a.name.count < b.name.count }
        return a.name < b.name
    }

    /// 「报告 (1).pdf」「报告（2）.pdf」「报告 copy.pdf」「报告 副本.pdf」这类浏览器／Finder 生成的副本名。
    static func hasCopySuffix(_ name: String) -> Bool {
        let stem = (name as NSString).deletingPathExtension
        let patterns = [#" ?\(\d+\)$"#, #" ?（\d+）$"#, #" copy( \d+)?$"#, #" 副本( ?\d+)?$"#, #"-\d$"#]  // l10n:data
        return patterns.contains { stem.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// 流式计算 SHA-256（每次 1 MB），可取消。
    static func sha256(of url: URL, isCancelled: @Sendable () -> Bool) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if isCancelled() { return nil }
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 1 << 20)
            } catch {
                return nil   // 读失败：不确定就不算重复
            }
            // 读到结尾时返回 nil 或空数据。
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 已解压的压缩包

    /// zip 旁边有同名文件夹，且压缩包里的每个文件都在文件夹里、大小一致。
    ///
    /// 压缩包里可能自带一层同名目录（「资料/a.txt」），也可能没有（「a.txt」），两种都认。
    /// 读不了、是 zip64、或文件夹里缺任何一个文件，都不算（不确定就不动）。
    func extractedArchiveFolder(_ entry: Entry, root: URL, folders: Set<String>) -> String? {
        guard (entry.name as NSString).pathExtension.lowercased() == "zip" else { return nil }
        let stem = (entry.name as NSString).deletingPathExtension
        guard folders.contains(stem),
              let zip = try? ZipArchive(data: Data(contentsOf: root.appendingPathComponent(entry.name), options: .alwaysMapped))
        else { return nil }
        let files = zip.entries.filter { !$0.isDirectory && !Self.isZipMetadata($0.name) }
        guard !files.isEmpty else { return nil }
        let prefix = stem + "/"
        let allPrefixed = files.allSatisfy { $0.name.hasPrefix(prefix) }
        let folder = root.appendingPathComponent(stem, isDirectory: true)
        for file in files {
            let relative = allPrefixed ? String(file.name.dropFirst(prefix.count)) : file.name
            guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
            let url = folder.appendingPathComponent(relative)
            guard (try? FileInspection.fileType(at: url)) == .regular,
                  let size = try? FileInspection.version(at: url).size,
                  size == Int64(file.uncompressedSize)
            else { return nil }
        }
        return stem
    }

    static func isZipMetadata(_ name: String) -> Bool {
        name.hasPrefix("__MACOSX/") || name.hasSuffix(".DS_Store") || name.contains("/__MACOSX/")
    }

    // MARK: 安装包

    static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg", "iso", "xip"]

    /// 安装包：dmg／pkg／mpkg／iso／xip；zip 只有在里面装着 App 或安装包时才算（不是见 zip 就算）。
    func installerReason(_ entry: Entry, root: URL, installedApps: [String]) -> CleanupCandidate.Reason? {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        let isInstaller: Bool
        if Self.installerExtensions.contains(ext) {
            isInstaller = true
        } else if ext == "zip" {
            isInstaller = Self.zipContainsInstaller(root.appendingPathComponent(entry.name))
        } else {
            isInstaller = false
        }
        guard isInstaller else { return nil }
        return .installer(installedApp: Self.matchingInstalledApp(forFileName: entry.name, installedApps: installedApps))
    }

    static func zipContainsInstaller(_ url: URL) -> Bool {
        guard let zip = try? ZipArchive(data: Data(contentsOf: url, options: .alwaysMapped)) else { return false }
        return zip.entries.contains { entry in
            let components = entry.name.split(separator: "/")
            // 只看前两层，与常见的「App.app/…」「Folder/App.app/…」一致。
            return components.prefix(2).contains { part in
                let ext = (String(part) as NSString).pathExtension.lowercased()
                return ext == "app" || installerExtensions.contains(ext)
            }
        }
    }

    /// 文件名是不是某个已安装 App 的安装包：按词比，App 名之后只能结束，或者跟着版本号、平台这类词。
    ///
    /// 「Firefox 133.0.dmg」「googlechrome.dmg」「OBS-Studio-31.0-macOS.dmg」算；
    /// 「Xcode-Helper-2.1.dmg」「Safari-Ext.pkg」不算（那是另一个东西，只是名字以 App 名开头）。
    /// 宁可漏认（只是不默认勾选），也不能错认。少于 3 个字母数字的 App 名不参与。
    static func matchingInstalledApp(forFileName name: String, installedApps: [String]) -> String? {
        let stemTokens = tokens((name as NSString).deletingPathExtension)
        var best: (app: String, length: Int)?
        for app in installedApps {
            let appKey = normalize(app)
            guard appKey.count >= 3 else { continue }
            // 前 k 个词连起来恰好等于 App 名（兼容「Google Chrome」与「googlechrome」两种写法）。
            var joined = ""
            for (k, token) in stemTokens.enumerated() {
                joined += token
                if joined == appKey {
                    let rest = stemTokens.dropFirst(k + 1)
                    if rest.allSatisfy(isInstallerSuffixToken), appKey.count > (best?.length ?? 0) {
                        best = (app, appKey.count)
                    }
                    break
                }
                if joined.count >= appKey.count || !appKey.hasPrefix(joined) { break }
            }
        }
        return best?.app
    }

    /// 安装包文件名里 App 名之后常见的词：版本号与平台、架构、渠道。
    static let installerSuffixWords: Set<String> = [
        "mac", "macos", "osx", "darwin", "apple", "universal", "arm", "arm64", "aarch64", "x64", "x86",
        "intel", "silicon", "setup", "installer", "install", "latest", "stable", "beta", "release", "build", "dmg",
    ]

    static func isInstallerSuffixToken(_ token: String) -> Bool {
        if installerSuffixWords.contains(token) { return true }
        // 版本号：以数字开头（133、2、0b2），或 v 加数字（v1）。
        if let first = token.first, first.isNumber { return true }
        return token.hasPrefix("v") && token.dropFirst().first?.isNumber == true
    }

    /// 按空格、连字符、下划线、点等切成小写的字母数字词。
    static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
    }

    static func normalize(_ text: String) -> String {
        tokens(text).joined()
    }

    /// 已安装的 App 名：/Applications 与 ~/Applications 顶层（沙盒里读不到就返回空，只是少了「已安装」标记）。
    static func installedApplicationNames() -> [String] {
        let fm = FileManager.default
        let dirs = [URL(fileURLWithPath: "/Applications"),
                    fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        return dirs.flatMap { dir in
            ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasSuffix(".app") }
                .map { String($0.dropLast(4)) }
        }
    }

    // MARK: 又大又久

    func isLargeAndOld(_ entry: Entry, now: Date) -> Bool {
        entry.version.size >= options.largeFileBytes
            && now.timeIntervalSince(entry.version.modifiedAt) >= options.largeFileAge
    }

    // MARK: 规则 6：敏感（只在本机判断）

    /// 文件名，以及小的纯文本文件的开头，交给本机的敏感信息检测器。不联网，也不调用任何远程服务。
    func isSensitive(_ entry: Entry, root: URL) -> Bool {
        var content: String?
        let ext = (entry.name as NSString).pathExtension.lowercased()
        if ["txt", "md", "csv", "json", "env", "ini", "conf", "yaml", "yml"].contains(ext),
           let handle = try? FileHandle(forReadingFrom: root.appendingPathComponent(entry.name)) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: options.sensitiveContentBytes) {
                content = DocumentTextExtractor.decodeUTF8(data)
            }
        }
        return SensitiveContentDetector.detect(fileName: entry.name, content: content).isSensitive
    }
}
