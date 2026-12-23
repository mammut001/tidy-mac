import Foundation
import Testing
@testable import TidyMac

/// 清理规则：每条规矩（见 Cleanup.swift 开头）都有对应的测试。全部在临时目录里进行。
@Suite("清理：找出可以清理的文件")
struct CleanupScannerTests {
    // MARK: 工具

    private func scan(
        _ dir: TestDirectory,
        protected: Set<FileIdentity> = [],
        installed: [String] = [],
        options: CleanupScanner.Options = .init()
    ) -> CleanupReport {
        let scanner = CleanupScanner(options: options)
        return scanner.scan(.init(
            root: dir.root,
            entries: CleanupScanner.listTopLevel(root: dir.root),
            now: Date(),
            protectedIdentities: protected,
            installedAppNames: installed
        ))
    }

    private func candidate(_ report: CleanupReport, _ name: String) -> CleanupCandidate? {
        report.candidates.first { $0.relativePath == name }
    }

    /// 扫描时把名字命中的文件当成 iCloud 还没下载的占位项（真实的占位项只在登录 iCloud 的机器上才有）。
    private func scanCloud(
        _ dir: TestDirectory,
        options: CleanupScanner.Options = .init(),
        placeholders: Set<String>,
        hasher: (@Sendable (URL, @Sendable () -> Bool) -> String?)? = nil
    ) -> CleanupReport {
        var scanner = CleanupScanner(options: options)
        scanner.isCloudPlaceholder = { placeholders.contains($0.lastPathComponent) }
        if let hasher { scanner.hasher = hasher }
        return scanner.scan(.init(
            root: dir.root,
            entries: CleanupScanner.listTopLevel(root: dir.root, isCloudPlaceholder: scanner.isCloudPlaceholder),
            now: Date()
        ))
    }

    @discardableResult
    private func write(_ dir: TestDirectory, _ name: String, _ bytes: [UInt8], daysAgo: Double = 30) throws -> URL {
        let url = dir.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: url)
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    private func write(_ dir: TestDirectory, _ name: String, _ text: String, daysAgo: Double = 30) throws -> URL {
        try write(dir, name, Array(text.utf8), daysAgo: daysAgo)
    }

    // MARK: 规则 3：重复只看内容

    @Test("内容逐字节相同才算重复；同样大小、差一个字节的不算")
    func duplicatesRequireIdenticalBytes() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "报告.pdf", "季度报告 v1")
        try write(dir, "报告 (1).pdf", "季度报告 v1")
        try write(dir, "批注.pdf", "季度报告 v1 A")
        try write(dir, "批注 (1).pdf", "季度报告 v1 B")   // 同样大小、内容不同

        let report = scan(dir)
        let dup = try #require(candidate(report, "报告 (1).pdf"))
        #expect(dup.reason == .duplicate(keeper: "报告.pdf"))
        #expect(dup.isPreselected)
        #expect(candidate(report, "报告.pdf") == nil, "保留的那份不能出现在清理列表里")
        #expect(candidate(report, "批注.pdf") == nil)
        #expect(candidate(report, "批注 (1).pdf") == nil)
    }

    @Test("保留原名那份，即使副本更早；名字完全不同但内容相同也认得出")
    func keeperPrefersOriginalName() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "合同 (2).pdf", "同一份合同", daysAgo: 40)
        try write(dir, "合同.pdf", "同一份合同", daysAgo: 10)
        try write(dir, "scan.pdf", "同一份合同", daysAgo: 5)

        let report = scan(dir)
        #expect(candidate(report, "合同 (2).pdf")?.reason == .duplicate(keeper: "合同.pdf"))
        #expect(candidate(report, "scan.pdf")?.reason == .duplicate(keeper: "合同.pdf"))
        #expect(candidate(report, "合同.pdf") == nil)
    }

    @Test("同一个文件的硬链接不是副本")
    func hardLinksAreNotDuplicates() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let original = try write(dir, "a.bin", [1, 2, 3, 4])
        try FileManager.default.linkItem(at: original, to: dir.root.appendingPathComponent("a (1).bin"))
        #expect(scan(dir).candidates.isEmpty)
    }

    // MARK: 规则 4、5：用户意图与正在使用

    @Test("用户保留过的文件不列出，但可以当作「保留的那份」")
    func protectedFilesAreNeverListed() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "照片.jpg", "same")
        let copy = try write(dir, "照片 (1).jpg", "same")
        let identity = try FileInspection.version(at: copy).identity
        let report = scan(dir, protected: [identity])
        #expect(report.candidates.isEmpty)

        // 反过来：受保护的是原名那份，副本照样能找出来。
        let originalIdentity = try FileInspection.version(at: dir.root.appendingPathComponent("照片.jpg")).identity
        #expect(candidate(scan(dir, protected: [originalIdentity]), "照片 (1).jpg")?.reason == .duplicate(keeper: "照片.jpg"))
    }

    @Test("最近 10 分钟内改动过的文件不列出：可能还在下载或正在使用")
    func recentlyModifiedFilesAreSkipped() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "新.pdf", "x", daysAgo: 0)
        try write(dir, "新 (1).pdf", "x", daysAgo: 0)
        try write(dir, "空.txt", [], daysAgo: 0)
        try write(dir, "App.dmg", "dmg", daysAgo: 0)
        #expect(scan(dir, installed: ["App"]).candidates.isEmpty)
    }

    // MARK: 规则 6：敏感

    @Test("敏感文件单独一组、永不默认勾选；文本内容也在本机检查")
    func sensitiveFilesAreNeverPreselected() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "护照扫描.pdf", "passport")
        try write(dir, "护照扫描 (1).pdf", "passport")
        try write(dir, "notes.txt", "aws key AKIAABCDEFGHIJKLMNOP here")
        try write(dir, "notes (1).txt", "aws key AKIAABCDEFGHIJKLMNOP here")

        let report = scan(dir)
        let passport = try #require(candidate(report, "护照扫描 (1).pdf"))
        #expect(passport.isSensitive)
        #expect(!passport.isPreselected)
        #expect(passport.group == .sensitive)
        let notes = try #require(candidate(report, "notes (1).txt"))
        #expect(notes.isSensitive, "内容里的密钥应被识别")
        #expect(!notes.isPreselected)
        #expect(!report.preselectedIDs.contains("notes (1).txt"))
    }

    // MARK: 安装包

    @Test("已装好的 App 的安装包默认勾选；没装的只列出")
    func installersMatchInstalledApps() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "OBS-Studio-31.0.2-macOS-Apple.dmg", "a")
        try write(dir, "Unknown-Tool-1.0.pkg", "bb")
        try write(dir, "Go.dmg", "ccc")   // 太短的 App 名不参与匹配

        let report = scan(dir, installed: ["OBS Studio", "Go", "Visual Studio Code"])
        #expect(candidate(report, "OBS-Studio-31.0.2-macOS-Apple.dmg")?.reason == .installer(installedApp: "OBS Studio"))
        #expect(candidate(report, "OBS-Studio-31.0.2-macOS-Apple.dmg")?.isPreselected == true)
        #expect(candidate(report, "Unknown-Tool-1.0.pkg")?.reason == .installer(installedApp: nil))
        #expect(candidate(report, "Unknown-Tool-1.0.pkg")?.isPreselected == false)
        #expect(candidate(report, "Go.dmg")?.reason == .installer(installedApp: nil))
    }

    @Test("名字以 App 名开头的其他东西不能认成那个 App 的安装包", arguments: [
        ("Firefox 133.0.dmg", "Firefox"),
        ("googlechrome.dmg", "Google Chrome"),
        ("Google Chrome.dmg", "Google Chrome"),
        ("VSCode-darwin-universal.zip", nil),
        ("Visual-Studio-Code-1.95-arm64.dmg", "Visual Studio Code"),
        ("Xcode-Helper-2.1.dmg", nil),
        ("Safari-Ext.pkg", nil),
        ("SafariExtensionBuilder.pkg", nil),
        ("Notes-Exporter-v2.dmg", nil),
        ("Slack-4.41.105-macOS.dmg", "Slack"),
        ("Docker.dmg", "Docker"),
    ] as [(String, String?)])
    func installedAppMatchingIsStrict(file: String, expected: String?) {
        let apps = ["Firefox", "Google Chrome", "Visual Studio Code", "Xcode", "Safari", "Notes", "Slack", "Docker"]
        #expect(CleanupScanner.matchingInstalledApp(forFileName: file, installedApps: apps) == expected)
    }

    @Test("zip 只有里面装着 App 或安装包才算安装包")
    func zipCountsAsInstallerOnlyWithAppInside() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "Tool.zip", TestZip.make([("Tool.app/Contents/Info.plist", Array("plist".utf8))]), daysAgo: 30)
        try write(dir, "资料.zip", TestZip.make([("notes.txt", Array("hi".utf8))]), daysAgo: 30)

        let report = scan(dir, installed: ["Tool"])
        #expect(candidate(report, "Tool.zip")?.reason == .installer(installedApp: "Tool"))
        #expect(candidate(report, "资料.zip") == nil)
    }

    // MARK: 已解压的压缩包

    @Test("旁边的文件夹里已有全部内容（带或不带外层目录）才算已解压", arguments: [true, false])
    func extractedArchivesNeedEveryFile(prefixed: Bool) throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let p = prefixed ? "资料/" : ""
        try write(dir, "资料.zip", TestZip.make((prefixed ? [("资料/", [])] : []) + [
            ("\(p)a.txt", Array("alpha".utf8)),
            ("\(p)sub/b.txt", Array("beta!".utf8)),
            ("__MACOSX/._a.txt", [0]),
        ]))
        try write(dir, "资料/a.txt", "alpha")
        try write(dir, "资料/sub/b.txt", "beta!")
        #expect(candidate(scan(dir), "资料.zip")?.reason == .extractedArchive(folder: "资料"))
        #expect(candidate(scan(dir), "资料.zip")?.isPreselected == true)

        // 文件夹里少了一个文件、或者大小不一样：不算已解压。
        try FileManager.default.removeItem(at: dir.root.appendingPathComponent("资料/sub/b.txt"))
        #expect(candidate(scan(dir), "资料.zip") == nil)
        try write(dir, "资料/sub/b.txt", "beta!!")
        #expect(candidate(scan(dir), "资料.zip") == nil)
    }

    // MARK: 下载残余与空文件

    @Test("中断的下载：一天以上才列出，三天以上才默认勾选；数据文件还在的 .aria2 不算")
    func incompleteDownloads() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "movie.mp4.crdownload", "partial", daysAgo: 5)
        try write(dir, "song.mp3.part", "partial", daysAgo: 2)
        try write(dir, "today.zip.part", "partial", daysAgo: 0.5)
        try write(dir, "big.iso.aria2", "ctl", daysAgo: 5)
        try write(dir, "big.iso", "data", daysAgo: 5)
        try write(dir, "gone.mkv.aria2", "ctl", daysAgo: 5)

        let report = scan(dir)
        #expect(candidate(report, "movie.mp4.crdownload")?.isPreselected == true)
        #expect(candidate(report, "song.mp3.part")?.reason == .incompleteDownload)
        #expect(candidate(report, "song.mp3.part")?.isPreselected == false)
        #expect(candidate(report, "today.zip.part") == nil, "可能还在下载：任何规则都不能列出，内容与别的残余相同也不行")
        #expect(candidate(report, "big.iso.aria2") == nil)
        #expect(candidate(report, "big.iso") == nil, "aria2 还在写的数据文件不能当安装包列出")
        #expect(candidate(report, "gone.mkv.aria2")?.reason == .incompleteDownload)
    }

    @Test("空文件默认勾选；Firefox 下载时的 0 字节占位文件不算")
    func emptyFiles() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "空白.txt", [], daysAgo: 3)
        try write(dir, "setup.zip", [], daysAgo: 3)
        try write(dir, "setup.zip.part", "downloading", daysAgo: 0)

        let report = scan(dir)
        #expect(candidate(report, "空白.txt")?.reason == .emptyFile)
        #expect(candidate(report, "空白.txt")?.isPreselected == true)
        #expect(candidate(report, "setup.zip") == nil)
    }

    @Test("又大又久：只列出，不默认勾选")
    func largeAndOldIsNeverPreselected() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "旧录像.mov", [UInt8](repeating: 7, count: 64), daysAgo: 200)
        try write(dir, "新录像.mov", [UInt8](repeating: 8, count: 64), daysAgo: 20)
        var options = CleanupScanner.Options()
        options.largeFileBytes = 32
        let report = scan(dir, options: options)
        #expect(candidate(report, "旧录像.mov")?.reason == .largeAndOld)
        #expect(candidate(report, "旧录像.mov")?.isPreselected == false)
        #expect(candidate(report, "新录像.mov") == nil)
    }

    // MARK: iCloud 没下载的占位项

    @Test("iCloud 没下载的占位项不列出（大小是云端的，删了腾不出空间），旁边没下完的 .aria2 也不算残余")
    func cloudPlaceholdersAreNeverListed() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        // 云端 5 GB 的老视频，本地其实没有数据。
        try write(dir, "旧录像.mov", [UInt8](repeating: 7, count: 64), daysAgo: 200)
        // 还没下完的电影：数据文件本身是占位项，旁边的 .aria2 不能当成「孤儿残余」。
        try write(dir, "movie.mkv", [UInt8](repeating: 8, count: 64), daysAgo: 200)
        try write(dir, "movie.mkv.aria2", "ctl", daysAgo: 200)
        // 对照：同样大小的本地文件照旧列出。
        try write(dir, "本地录像.mov", [UInt8](repeating: 9, count: 64), daysAgo: 200)

        var options = CleanupScanner.Options()
        options.largeFileBytes = 32
        let report = scanCloud(dir, options: options, placeholders: ["旧录像.mov", "movie.mkv"])
        #expect(candidate(report, "旧录像.mov") == nil, "云端的大小不是本地能腾出的空间")
        #expect(candidate(report, "movie.mkv") == nil)
        #expect(candidate(report, "movie.mkv.aria2") == nil, "数据文件还在（只是没下载），不是残余")
        #expect(candidate(report, "本地录像.mov")?.reason == .largeAndOld)

        // 对照：数据文件真的不在时，.aria2 才是残余（名字里带占位项的名字也不影响别的项）。
        try write(dir, "gone.mkv.aria2", "ctl", daysAgo: 200)
        let orphan = scanCloud(dir, options: options, placeholders: ["旧录像.mov", "movie.mkv"])
        #expect(candidate(orphan, "gone.mkv.aria2")?.reason == .incompleteDownload)
    }

    @Test("iCloud 占位项不参与重复比对：不当副本，也不当「保留的那份」，更不读它的内容")
    func cloudPlaceholdersAreExcludedFromDuplicates() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "报告.pdf", "季度报告 v1")
        try write(dir, "报告 (1).pdf", "季度报告 v1")
        try write(dir, "云端 (1).pdf", "季度报告 v1")

        // 对照：都是本地文件时，副本照常列出。
        let local = scanCloud(dir, placeholders: [])
        #expect(candidate(local, "报告 (1).pdf")?.reason == .duplicate(keeper: "报告.pdf"))

        let reads = TestCounter()
        let report = scanCloud(dir, placeholders: ["报告 (1).pdf", "云端 (1).pdf"]) { url, isCancelled in
            if url.lastPathComponent.hasSuffix("(1).pdf") { reads.increment() }
            return CleanupScanner.sha256(of: url, isCancelled: isCancelled)
        }
        #expect(candidate(report, "报告 (1).pdf") == nil, "占位项不能列成副本")
        #expect(candidate(report, "云端 (1).pdf") == nil)
        #expect(candidate(report, "报告.pdf") == nil, "它没被当成副本")
        #expect(reads.value == 0, "占位项的内容一个字节都不该读（读会让 macOS 下载它）")
    }

    @Test("核对时：候选是占位项、或者副本的「保留的那份」是占位项，都不动，也不做哈希")
    func verifyDropsCloudPlaceholders() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "照片.jpg", "pixels")
        try write(dir, "照片 (1).jpg", "pixels")
        let report = scan(dir)
        let copy = try #require(candidate(report, "照片 (1).jpg"))

        let reads = TestCounter()
        func scanner(_ placeholders: Set<String>) -> CleanupScanner {
            var scanner = CleanupScanner()
            scanner.isCloudPlaceholder = { placeholders.contains($0.lastPathComponent) }
            scanner.hasher = { url, isCancelled in
                reads.increment()
                return CleanupScanner.sha256(of: url, isCancelled: isCancelled)
            }
            return scanner
        }

        // 对照：都不是占位项时通过（副本和原件各哈希一次）。
        let plain = CleanupService.verify([copy], root: dir.root, scanner: scanner([]))
        #expect(plain.kept.map(\.relativePath) == ["照片 (1).jpg"])
        #expect(reads.value == 2)

        // 候选自己是占位项：不移动。
        let selfPlaceholder = CleanupService.verify([copy], root: dir.root, scanner: scanner(["照片 (1).jpg"]))
        #expect(selfPlaceholder.kept.isEmpty)
        #expect(selfPlaceholder.dropped.map(\.relativePath) == ["照片 (1).jpg"])
        #expect(reads.value == 2, "占位项不该被读（只算前面那次对照的两个）")

        // 「保留的那份」是占位项：没有可比对的本地内容，副本不动。
        let keeperPlaceholder = CleanupService.verify([copy], root: dir.root, scanner: scanner(["照片.jpg"]))
        #expect(keeperPlaceholder.kept.isEmpty)
        #expect(keeperPlaceholder.dropped.map(\.relativePath) == ["照片 (1).jpg"])
        #expect(reads.value == 2, "保留的那份是占位项时也不该读")
        #expect(dir.exists("照片 (1).jpg") && dir.exists("照片.jpg"))
    }

    // MARK: 副本和它「保留的那份」不能一起被移走

    @Test("原件已装好、副本也在：建议项只含其中一个，两份不会都被勾上")
    func keeperAndCopyAreNeverBothPreselected() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "Foo.dmg", "installer bytes", daysAgo: 3)
        try write(dir, "Foo (1).dmg", "installer bytes", daysAgo: 3)

        let report = scan(dir, installed: ["Foo"])
        #expect(candidate(report, "Foo.dmg")?.reason == .installer(installedApp: "Foo"))
        #expect(candidate(report, "Foo (1).dmg")?.reason == .duplicate(keeper: "Foo.dmg"))
        #expect(candidate(report, "Foo.dmg")?.isPreselected == true)
        #expect(candidate(report, "Foo (1).dmg")?.isPreselected == false)
        #expect(report.preselectedIDs == ["Foo.dmg"])
        #expect(report.keeperIsAlsoListed(try #require(candidate(report, "Foo (1).dmg"))))
        #expect(!report.keeperIsAlsoListed(try #require(candidate(report, "Foo.dmg"))))
    }

    @Test("原件只是「又大又久」（不是建议项）：副本仍然是建议项")
    func copyStaysPreselectedWhenKeeperIsNot() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "资料.bin", "same bytes")
        try write(dir, "资料 (1).bin", "same bytes")
        let report = scan(dir, options: .init(largeFileBytes: 1, largeFileAge: 86_400))
        #expect(candidate(report, "资料.bin")?.reason == .largeAndOld)
        #expect(report.preselectedIDs == ["资料 (1).bin"])
    }

    @Test("核对时：副本和它的原件在同一批里，只动原件，副本留下")
    func verifyKeepsExactlyOneOfPair() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "Foo.dmg", "installer bytes", daysAgo: 3)
        try write(dir, "Foo (1).dmg", "installer bytes", daysAgo: 3)
        let report = scan(dir, installed: ["Foo"])

        // 手动把两份都勾上。
        let both = report.candidates
        #expect(both.count == 2)
        let result = CleanupService.verify(both, root: dir.root)
        #expect(result.kept.map(\.relativePath) == ["Foo.dmg"])
        #expect(result.dropped.map(\.relativePath) == ["Foo (1).dmg"])

        // 只选副本：原件不在这一批里，照常核对通过。
        let copyOnly = CleanupService.verify(both.filter { $0.relativePath == "Foo (1).dmg" }, root: dir.root)
        #expect(copyOnly.kept.map(\.relativePath) == ["Foo (1).dmg"])
        #expect(copyOnly.dropped.isEmpty)
    }

    // MARK: 核对（verify）：扫描之后世界变了，宁可不动

    @Test("核对时：原件大小不变、内容变了，副本不再删（逐字节比较是最后一道防线）")
    func verifyDropsCopyWhenKeeperBytesChangedButSizeSame() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "照片.jpg", "pixels")
        try write(dir, "照片 (1).jpg", "pixels")
        let report = scan(dir)
        let copy = try #require(candidate(report, "照片 (1).jpg"))
        #expect(CleanupService.verify([copy], root: dir.root).kept.map(\.relativePath) == ["照片 (1).jpg"], "对照：没变时通过")

        // 同样 6 个字节、不同内容，修改时间也还原成原来的。
        let keeperURL = dir.root.appendingPathComponent("照片.jpg")
        let oldDate = try #require(try FileManager.default.attributesOfItem(atPath: keeperURL.path)[.modificationDate] as? Date)
        try Data("PIXELS".utf8).write(to: keeperURL)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: keeperURL.path)

        let result = CleanupService.verify([copy], root: dir.root)
        #expect(result.kept.isEmpty)
        #expect(result.dropped.map(\.relativePath) == ["照片 (1).jpg"])
        #expect(dir.exists("照片 (1).jpg") && dir.exists("照片.jpg"))
    }

    @Test("核对时：原件被换成文件夹或符号链接，副本不再删")
    func verifyDropsCopyWhenKeeperReplacedByDirectoryOrSymlink() throws {
        for useSymlink in [false, true] {
            let dir = try TestDirectory(); defer { dir.cleanup() }
            try write(dir, "照片.jpg", "pixels")
            try write(dir, "照片 (1).jpg", "pixels")
            let report = scan(dir)
            let copy = try #require(candidate(report, "照片 (1).jpg"))

            let keeperURL = dir.root.appendingPathComponent("照片.jpg")
            let backup = dir.root.appendingPathComponent("别处的内容.bin")
            if useSymlink {
                // 符号链接指向一份内容相同的文件：跟随链接的话哈希会一样，所以必须按类型拒绝。
                try Data("pixels".utf8).write(to: backup)
                try FileManager.default.removeItem(at: keeperURL)
                try FileManager.default.createSymbolicLink(at: keeperURL, withDestinationURL: backup)
            } else {
                try FileManager.default.removeItem(at: keeperURL)
                try FileManager.default.createDirectory(at: keeperURL, withIntermediateDirectories: false)
            }

            let result = CleanupService.verify([copy], root: dir.root)
            #expect(result.kept.isEmpty, "symlink=\(useSymlink)")
            #expect(result.dropped.map(\.relativePath) == ["照片 (1).jpg"], "symlink=\(useSymlink)")
            #expect(dir.exists("照片 (1).jpg"))
        }
    }

    @Test("核对时：候选本身被换成符号链接或文件夹，不再移动")
    func verifyDropsCandidateReplacedBySymlinkOrDirectory() throws {
        for useSymlink in [false, true] {
            let dir = try TestDirectory(); defer { dir.cleanup() }
            try write(dir, "照片.jpg", "pixels")
            try write(dir, "照片 (1).jpg", "pixels")
            let report = scan(dir)
            let copy = try #require(candidate(report, "照片 (1).jpg"))

            let copyURL = dir.root.appendingPathComponent("照片 (1).jpg")
            try FileManager.default.removeItem(at: copyURL)
            if useSymlink {
                try FileManager.default.createSymbolicLink(at: copyURL, withDestinationURL: dir.root.appendingPathComponent("照片.jpg"))
            } else {
                try FileManager.default.createDirectory(at: copyURL, withIntermediateDirectories: false)
            }

            let result = CleanupService.verify([copy], root: dir.root)
            #expect(result.kept.isEmpty, "symlink=\(useSymlink)")
            #expect(result.dropped.map(\.relativePath) == ["照片 (1).jpg"], "symlink=\(useSymlink)")
            #expect(dir.exists("照片.jpg"), "原件不受影响")
        }
    }

    @Test("核对时：已解压的文件夹少了文件或被截短，压缩包不再删（可能是唯一的一份）")
    func verifyDropsZipWhenExtractedFolderBroken() throws {
        func makeFixture() throws -> (TestDirectory, CleanupCandidate) {
            let dir = try TestDirectory()
            try write(dir, "资料.zip", TestZip.make([
                ("资料/a.txt", Array("alpha".utf8)),
                ("资料/sub/b.txt", Array("beta!".utf8)),
            ]))
            try write(dir, "资料/a.txt", "alpha")
            try write(dir, "资料/sub/b.txt", "beta!")
            let zip = try #require(candidate(scan(dir), "资料.zip"))
            #expect(zip.reason == .extractedArchive(folder: "资料"))
            return (dir, zip)
        }

        // 对照：文件夹完整时通过。
        do {
            let (dir, zip) = try makeFixture(); defer { dir.cleanup() }
            let result = CleanupService.verify([zip], root: dir.root)
            #expect(result.kept.map(\.relativePath) == ["资料.zip"])
            #expect(result.dropped.isEmpty)
        }
        // 少了一个文件。
        do {
            let (dir, zip) = try makeFixture(); defer { dir.cleanup() }
            try FileManager.default.removeItem(at: dir.root.appendingPathComponent("资料/sub/b.txt"))
            let result = CleanupService.verify([zip], root: dir.root)
            #expect(result.kept.isEmpty)
            #expect(result.dropped.map(\.relativePath) == ["资料.zip"])
            #expect(dir.exists("资料.zip"))
        }
        // 被截短（大小对不上）。
        do {
            let (dir, zip) = try makeFixture(); defer { dir.cleanup() }
            try write(dir, "资料/a.txt", "alp")
            let result = CleanupService.verify([zip], root: dir.root)
            #expect(result.kept.isEmpty)
            #expect(result.dropped.map(\.relativePath) == ["资料.zip"])
            #expect(dir.exists("资料.zip"))
        }
        // 文件被换成符号链接（大小可能一样，但不是普通文件）。
        do {
            let (dir, zip) = try makeFixture(); defer { dir.cleanup() }
            let fileURL = dir.root.appendingPathComponent("资料/a.txt")
            let other = dir.root.appendingPathComponent("别处.txt")
            try Data("alpha".utf8).write(to: other)
            try FileManager.default.removeItem(at: fileURL)
            try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: other)
            let result = CleanupService.verify([zip], root: dir.root)
            #expect(result.kept.isEmpty)
            #expect(result.dropped.map(\.relativePath) == ["资料.zip"])
        }
        // 整个文件夹没了。
        do {
            let (dir, zip) = try makeFixture(); defer { dir.cleanup() }
            try FileManager.default.removeItem(at: dir.root.appendingPathComponent("资料"))
            let result = CleanupService.verify([zip], root: dir.root)
            #expect(result.kept.isEmpty)
            #expect(result.dropped.map(\.relativePath) == ["资料.zip"])
            #expect(dir.exists("资料.zip"))
        }
    }

    // MARK: 规则 1：只看顶层普通文件

    @Test("文件夹、符号链接、包、隐藏文件、子目录里的文件都不列出")
    func onlyTopLevelRegularFiles() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "文件夹/内部.txt", [])
        try write(dir, ".hidden", [])
        try write(dir, "Some.app/Contents/Info.plist", "x")
        try write(dir, "target.txt", "t")
        try FileManager.default.createSymbolicLink(at: dir.root.appendingPathComponent("link.txt"),
                                                   withDestinationURL: dir.root.appendingPathComponent("target.txt"))
        let entries = CleanupScanner.listTopLevel(root: dir.root)
        #expect(Set(entries.map(\.name)) == ["文件夹", "target.txt"])
        #expect(scan(dir).candidates.isEmpty)
    }

    @Test func copySuffixPatterns() {
        for name in ["报告 (1).pdf", "报告(2).pdf", "报告（3）.pdf", "报告 copy.pdf", "报告 副本.pdf", "报告 copy 2.pdf"] {
            #expect(CleanupScanner.hasCopySuffix(name), "\(name)")
        }
        for name in ["报告.pdf", "2026 (draft) 报告.pdf", "copyright.pdf"] {
            #expect(!CleanupScanner.hasCopySuffix(name), "\(name)")
        }
    }

    @MainActor
    @Test("下载目录页头徽章只统计建议项，不把又大又久和敏感文件算进可腾出")
    func headerBadgeCountsOnlySuggestedItems() {
        let now = Date()
        func candidate(_ name: String, fileID: UInt64, size: Int64, reason: CleanupCandidate.Reason,
                       sensitive: Bool = false, preselected: Bool) -> CleanupCandidate {
            CleanupCandidate(
                fileID: UUID(),
                relativePath: name,
                version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: fileID),
                                     size: size, modifiedAt: now, statusChangedAt: now),
                reason: reason,
                isSensitive: sensitive,
                isPreselected: preselected
            )
        }
        let dup = candidate("报告 (1).pdf", fileID: 1, size: 1_024, reason: .duplicate(keeper: "报告.pdf"), preselected: true)
        let big = candidate("旧视频.mp4", fileID: 2, size: 600_000_000, reason: .largeAndOld, preselected: false)
        let sensitive = candidate("身份证.jpg", fileID: 3, size: 2_000_000, reason: .largeAndOld, sensitive: true, preselected: false)

        let report = CleanupReport(candidates: [dup, big, sensitive], scannedAt: now)
        #expect(report.suggestedSummary?.count == 1)
        #expect(report.suggestedSummary?.size == 1_024)
        let badge = CleanupWindow.headerBadge(for: report)
        #expect(badge == "建议项 1 个 · \(FileInspection.formatBytes(1_024))", "\(badge ?? "nil")")
        #expect(badge?.contains("可腾出") != true)

        let onlyNonSuggested = CleanupReport(candidates: [big, sensitive], scannedAt: now)
        #expect(onlyNonSuggested.suggestedSummary == nil)
        #expect(CleanupWindow.headerBadge(for: onlyNonSuggested) == nil)
    }

    // MARK: 哈希缓存、局部指纹与 verify 核对次数

    private final class HashCallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]

        func record(_ name: String) {
            lock.withLock { counts[name, default: 0] += 1 }
        }

        func count(_ name: String) -> Int {
            lock.withLock { counts[name, default: 0] }
        }

        var total: Int {
            lock.withLock { counts.values.reduce(0, +) }
        }

        func reset() {
            lock.withLock { counts.removeAll() }
        }
    }

    @Test("重复文件扫描：未变动的文件复用缓存不重算哈希，改过的文件会重新算")
    func duplicatesMemoizeUnchangedAndRehashChanged() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        // 比头尾两段加起来还大：只改中间时，头尾看不出来，必须重算整个文件。
        let content = String(repeating: "x", count: 200 * 1024)
        try write(dir, "a.bin", content)
        try write(dir, "a (1).bin", content)

        let cache = CleanupHashCache()
        let counter = HashCallCounter()
        var scanner = CleanupScanner()
        scanner.hasher = { url, isCancelled in
            counter.record(url.lastPathComponent)
            return CleanupScanner.sha256(of: url, isCancelled: isCancelled)
        }

        func run() -> CleanupReport {
            scanner.scan(.init(
                root: dir.root,
                entries: CleanupScanner.listTopLevel(root: dir.root),
                now: Date(),
                hashCache: cache
            ))
        }

        let first = run()
        #expect(candidate(first, "a (1).bin")?.reason == .duplicate(keeper: "a.bin"))
        #expect(counter.count("a.bin") == 1)
        #expect(counter.count("a (1).bin") == 1)

        // 第二次扫描：两个文件都没变，一次全文件哈希都不应该再算。
        counter.reset()
        let second = run()
        #expect(candidate(second, "a (1).bin")?.reason == .duplicate(keeper: "a.bin"))
        #expect(counter.total == 0)

        // 改掉副本的内容（同样大小，连修改时间也还原），只有被改过的那个会重算。
        let copyURL = dir.root.appendingPathComponent("a (1).bin")
        let oldDate = try #require(try FileManager.default.attributesOfItem(atPath: copyURL.path)[.modificationDate] as? Date)
        var changed = Data(content.utf8)
        changed[changed.count / 2] = 0x79
        try changed.write(to: copyURL)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: copyURL.path)

        counter.reset()
        let third = run()
        #expect(candidate(third, "a (1).bin") == nil)
        #expect(counter.count("a (1).bin") == 1)
        #expect(counter.count("a.bin") == 0)
    }

    @Test("重复文件扫描：开头或结尾 64 KB 不同的同大小文件不会做全文件哈希，只有中间不同时才会")
    func sameSizeFilesDifferingInPrefixOrSuffixAreNotFullyHashed() throws {
        let size = 200 * 1024
        let counter = HashCallCounter()
        var scanner = CleanupScanner()
        scanner.hasher = { url, isCancelled in
            counter.record(url.lastPathComponent)
            return CleanupScanner.sha256(of: url, isCancelled: isCancelled)
        }

        // 开头 64 KB 不同：不该触发全文件哈希。
        do {
            let dir = try TestDirectory(); defer { dir.cleanup() }
            var first = [UInt8](repeating: 0, count: size)
            var second = [UInt8](repeating: 0, count: size)
            first[0] = 1
            second[0] = 2
            try write(dir, "prefix1.bin", first)
            try write(dir, "prefix2.bin", second)
            counter.reset()
            let report = scanner.scan(.init(root: dir.root, entries: CleanupScanner.listTopLevel(root: dir.root), now: Date()))
            #expect(report.candidates.isEmpty)
            #expect(counter.total == 0)
        }

        // 结尾 64 KB 不同：也不该触发全文件哈希。
        do {
            let dir = try TestDirectory(); defer { dir.cleanup() }
            var first = [UInt8](repeating: 0, count: size)
            var second = [UInt8](repeating: 0, count: size)
            first[size - 1] = 1
            second[size - 1] = 2
            try write(dir, "suffix1.bin", first)
            try write(dir, "suffix2.bin", second)
            counter.reset()
            let report = scanner.scan(.init(root: dir.root, entries: CleanupScanner.listTopLevel(root: dir.root), now: Date()))
            #expect(report.candidates.isEmpty)
            #expect(counter.total == 0)
        }

        // 开头和结尾都相同、中间不同：必须做全文件哈希并认出它们不是重复。
        do {
            let dir = try TestDirectory(); defer { dir.cleanup() }
            var first = [UInt8](repeating: 0, count: size)
            var second = [UInt8](repeating: 0, count: size)
            first[100 * 1024] = 1
            second[100 * 1024] = 2
            try write(dir, "mid1.bin", first)
            try write(dir, "mid2.bin", second)
            counter.reset()
            let report = scanner.scan(.init(root: dir.root, entries: CleanupScanner.listTopLevel(root: dir.root), now: Date()))
            #expect(report.candidates.isEmpty)
            #expect(counter.count("mid1.bin") == 1)
            #expect(counter.count("mid2.bin") == 1)
        }
    }

    @Test("核对时：三份副本指向同一原件，这次核对里原件只算一次哈希，且不复用跨扫描缓存")
    func verifyHashesKeeperOncePerCallAndStaysFresh() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "keeper.bin", "payload")
        try write(dir, "keeper (1).bin", "payload")
        try write(dir, "keeper (2).bin", "payload")
        try write(dir, "keeper (3).bin", "payload")

        let cache = CleanupHashCache()
        let report = CleanupScanner().scan(.init(
            root: dir.root,
            entries: CleanupScanner.listTopLevel(root: dir.root),
            now: Date(),
            hashCache: cache
        ))
        #expect(report.candidates.count == 3)

        let counter = HashCallCounter()
        var verifyScanner = CleanupScanner()
        verifyScanner.hasher = { url, isCancelled in
            counter.record(url.lastPathComponent)
            return CleanupScanner.sha256(of: url, isCancelled: isCancelled)
        }

        let firstVerify = CleanupService.verify(report.candidates, root: dir.root, scanner: verifyScanner)
        #expect(firstVerify.kept.count == 3)
        #expect(firstVerify.dropped.isEmpty)
        #expect(counter.count("keeper.bin") == 1)
        #expect(counter.count("keeper (1).bin") == 1)
        #expect(counter.count("keeper (2).bin") == 1)
        #expect(counter.count("keeper (3).bin") == 1)

        // 再调用一次 verify：不能复用上一次核对或扫描缓存，必须重新读盘。
        counter.reset()
        let secondVerify = CleanupService.verify(report.candidates, root: dir.root, scanner: verifyScanner)
        #expect(secondVerify.kept.count == 3)
        #expect(counter.count("keeper.bin") == 1)
        #expect(counter.count("keeper (1).bin") == 1)
    }

    @Test("未索引文件扫描两次：== 因随机 fileID 不等，但确认内容比对相等；内容改动后不等")
    func unindexedCandidateMatchesConfirmedAcrossRescans() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        try write(dir, "download.part", "partial")
        let now = Date()

        func scanOnce() -> CleanupReport {
            CleanupScanner().scan(.init(
                root: dir.root,
                entries: CleanupScanner.listTopLevel(root: dir.root),
                now: now
            ))
        }

        let first = try #require(candidate(scanOnce(), "download.part"))
        let second = try #require(candidate(scanOnce(), "download.part"))
        #expect(first != second)
        #expect(first.matchesConfirmed(second))

        // 内容改过之后（大小与修改时间变了），确认内容比对必须判为不等。
        try write(dir, "download.part", "partial-modified")
        let modified = try #require(candidate(scanOnce(), "download.part"))
        #expect(!first.matchesConfirmed(modified))
    }

    @Test("全文件哈希：读取数百 MB 稀疏文件时内存占用不会随文件大小暴涨，取消返回 nil")
    func sha256OfLargeSparseFileKeepsMemoryBounded() throws {
        let dir = try TestDirectory(); defer { dir.cleanup() }
        let url = dir.url("large-sparse.iso")
        let fileSize: Int64 = 256 * 1024 * 1024
        try makeSparseFile(at: url, size: fileSize)

        let (digest, growth) = try autoreleasepool { () -> (String?, Int64) in
            let before = try #require(currentPhysFootprintBytes())
            let hash = CleanupScanner.sha256(of: url, isCancelled: { false })
            let after = try #require(currentPhysFootprintBytes())
            return (hash, after - before)
        }
        #expect(digest?.count == 64)
        #expect(digest == CleanupScanner.sha256(of: url, isCancelled: { false }))
        #expect(growth < 64 * 1024 * 1024, "计算 256 MB 稀疏文件哈希后内存增长了 \(growth) 字节")
        #expect(CleanupScanner.sha256(of: url, isCancelled: { true }) == nil)
    }
}

/// 测试里拼一个 zip（stored，不压缩）。
enum TestZip {
    static func make(_ files: [(String, [UInt8])]) -> [UInt8] {
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16(v >> 16) }
        var body: [UInt8] = [], central: [UInt8] = []
        for (name, data) in files {
            let nameBytes = Array(name.utf8)
            let offset = body.count
            body += le32(0x0403_4B50) + le16(20) + le16(0) + le16(0) + le32(0) + le32(0)
                + le32(data.count) + le32(data.count) + le16(nameBytes.count) + le16(0) + nameBytes + data
            central += le32(0x0201_4B50) + le16(20) + le16(20) + le16(0) + le16(0) + le32(0) + le32(0)
                + le32(data.count) + le32(data.count) + le16(nameBytes.count) + le16(0) + le16(0)
                + le16(0) + le16(0) + le32(0) + le32(offset) + nameBytes
        }
        let eocd = le32(0x0605_4B50) + le16(0) + le16(0) + le16(files.count) + le16(files.count)
            + le32(central.count) + le32(body.count) + le16(0)
        return body + central + eocd
    }
}
