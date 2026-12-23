import Foundation
import Testing
@testable import TidyMac

@Suite("只读扫描与索引")
struct DirectoryScannerTests {

    private func makeScanner() -> DirectoryScanner {
        DirectoryScanner(
            thresholds: .default,
            clock: SystemDateProvider()
        )
    }

    private func scan(
        _ directory: TestDirectory,
        existing: [FileRecord] = [],
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) throws -> DirectoryScanner.ScanOutput {
        try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: existing,
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true),
            isCancelled: isCancelled
        )
    }

    @Test("只列出顶层普通文件，跳过项都有原因")
    func listsOnlyTopLevelRegularFiles() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }

        try directory.writeFile("a.pdf")
        try directory.writeFile("b.png")
        try directory.writeFile(".hidden")
        try directory.writeFile("download.crdownload")

        // 顶层文件夹
        try FileManager.default.createDirectory(at: directory.url("Folder"), withIntermediateDirectories: true)
        // 子目录中的文件不应被列出（不递归）
        try "nested".data(using: .utf8)?.write(to: directory.url("Folder/nested.txt"))
        // 符号链接
        try FileManager.default.createSymbolicLink(
            at: directory.url("link.txt"),
            withDestinationURL: directory.url("a.pdf")
        )
        // 应用包
        try FileManager.default.createDirectory(at: directory.url("App.app"), withIntermediateDirectories: true)

        let output = try scan(directory)

        let names = Set(output.records.map(\.relativePath))
        #expect(names == ["a.pdf", "b.png"])
        #expect(!output.wasCancelled)

        let skippedReasons = Dictionary(uniqueKeysWithValues: output.skipped.map { ($0.relativePath, $0.reason) })
        #expect(skippedReasons[".hidden"] == .hidden)
        #expect(skippedReasons["download.crdownload"] == .temporaryDownload)
        #expect(skippedReasons["Folder"] == .directory)
        #expect(skippedReasons["link.txt"] == .symbolicLink)
        #expect(skippedReasons["App.app"] == .package)
    }

    @Test("归档目录本身被跳过，不会反复建议")
    func archiveFolderIsSkipped() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("x.pdf")
        try FileManager.default.createDirectory(
            at: directory.url(ArchiveCategories.archiveRootName + "/票据"),
            withIntermediateDirectories: true
        )

        let output = try scan(directory)
        #expect(output.records.map(\.relativePath) == ["x.pdf"])
        #expect(output.skipped.contains { $0.reason == .archiveFolder })
    }

    @Test("firstSeenAt 在重复扫描后保持不变")
    func firstSeenAtIsStable() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("stable.pdf")

        let first = try scan(directory)
        #expect(first.records.count == 1)
        let originalFirstSeen = first.records[0].firstSeenAt

        Thread.sleep(forTimeInterval: 0.05)

        let second = try scan(directory, existing: first.records)
        #expect(second.records.count == 1)
        #expect(second.records[0].firstSeenAt == originalFirstSeen)
        // 记录 ID 也应复用，避免同一文件出现多条历史。
        #expect(second.records[0].id == first.records[0].id)
    }

    @Test("取消后不返回任何记录和文件夹")
    func cancellationReturnsNoRecords() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        for index in 0..<5 {
            try directory.writeFile("file\(index).pdf")
        }
        try FileManager.default.createDirectory(at: directory.url("SubFolder"), withIntermediateDirectories: true)

        let counter = TestCounter()
        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true, wait: { _ in }),
            isCancelled: { counter.increment() > 2 }
        )

        #expect(output.wasCancelled)
        #expect(output.records.isEmpty)
        #expect(output.folders.isEmpty)
    }

    @Test("共享等待期间取消：返回 wasCancelled，且记录与文件夹为空")
    func cancellationDuringSharedWaitReturnsEmptyRecordsAndFolders() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("new.pdf")
        try FileManager.default.createDirectory(at: directory.url("SomeFolder"), withIntermediateDirectories: true)

        let cancelled = StopFlag()
        let waitCalls = TestCounter()
        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true, wait: { _ in
                waitCalls.increment()
                cancelled.set()
            }),
            isCancelled: { cancelled.isSet }
        )

        #expect(waitCalls.value == 1)
        #expect(output.wasCancelled)
        #expect(output.records.isEmpty)
        #expect(output.folders.isEmpty)
    }

    @Test("第二遍复核第一项时取消：返回 wasCancelled，且记录与文件夹为空")
    func cancellationInSecondPassReturnsEmptyRecordsAndFolders() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf")
        try directory.writeFile("b.pdf")
        try FileManager.default.createDirectory(at: directory.url("SomeFolder"), withIntermediateDirectories: true)

        let enteredWait = StopFlag()
        let postWaitChecks = TestCounter()
        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true, wait: { _ in
                enteredWait.set()
            }),
            isCancelled: {
                guard enteredWait.isSet else { return false }
                // 第 1 次检查在 wait 紧接着（线 267），第 2 次才是第二遍循环的第一项。
                return postWaitChecks.increment() >= 2
            }
        )

        #expect(enteredWait.isSet)
        #expect(postWaitChecks.value == 2)
        #expect(output.wasCancelled)
        #expect(output.records.isEmpty)
        #expect(output.folders.isEmpty)
    }

    @Test("扫描中变化的文件被跳过，留待下次检查")
    func unstableFileIsSkipped() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("growing.zip", contents: "start")
        let url = directory.url(name)
        let waitCalls = TestCounter()

        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true, wait: { _ in
                waitCalls.increment()
                let handle = try? FileHandle(forWritingTo: url)
                try? handle?.seekToEnd()
                try? handle?.write(contentsOf: Data(repeating: 0x41, count: 2048))
                try? handle?.close()
            }),
            isCancelled: { false }
        )

        #expect(waitCalls.value == 1)
        #expect(!output.records.contains { $0.relativePath == name })
        #expect(output.skipped.contains { $0.relativePath == name && $0.reason == .unstable })
    }

    @Test("首次扫描时仍在被拷贝的积压文件（修改时间很旧）本次不建档")
    func growingBacklogFileIsSkippedOnFirstScan() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        // 积压文件：修改时间很旧，索引里还没有记录。
        let name = try directory.writeFile("big.zip", contents: "start", daysAgo: 30)
        let url = directory.url(name)
        let oldDate = Date().addingTimeInterval(-30 * 86_400)
        let waitCalls = TestCounter()

        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true, wait: { _ in
                waitCalls.increment()
                // 追加内容并把修改时间按回很旧的那一刻：模拟「拷贝中、却保留了很旧修改时间」。
                let handle = try? FileHandle(forWritingTo: url)
                try? handle?.seekToEnd()
                try? handle?.write(contentsOf: Data(repeating: 0x41, count: 2048))
                try? handle?.close()
                try? FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
            }),
            isCancelled: { false }
        )

        // 以前这种文件没有上次记录、修改时间又很旧，不会被观察，会被直接建档。
        #expect(waitCalls.value == 1)
        #expect(!output.records.contains { $0.relativePath == name })
        #expect(output.skipped.contains { $0.relativePath == name && $0.reason == .unstable })
    }

    @Test("50 个新文件只共用一次稳定性等待")
    func fiftyNewFilesShareSingleWait() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        for index in 0..<50 {
            try directory.writeFile(String(format: "file-%02d.pdf", index), daysAgo: 10)
        }
        let waitCalls = TestCounter()

        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true, wait: { _ in
                waitCalls.increment()
            }),
            isCancelled: { false }
        )

        #expect(waitCalls.value == 1)
        #expect(output.records.count == 50)
        #expect(output.skipped.isEmpty)
    }

    @Test("未变化的已建档文件不等待；稳定新文件只等待一次并建档")
    func waitCountMatchesWhetherObservationIsNeeded() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("known.pdf", contents: "stable", daysAgo: 10)

        let firstWaits = TestCounter()
        let first = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true, wait: { _ in
                firstWaits.increment()
            }),
            isCancelled: { false }
        )
        #expect(firstWaits.value == 1)
        #expect(first.records.map(\.relativePath) == ["known.pdf"])

        // 再次扫描，文件未变化：不等待。
        let unchangedWaits = TestCounter()
        let second = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: first.records,
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true, wait: { _ in
                unchangedWaits.increment()
            }),
            isCancelled: { false }
        )
        #expect(unchangedWaits.value == 0)
        #expect(second.records.map(\.relativePath) == ["known.pdf"])

        // 新增一个稳定文件：等待一次，两个文件都建档。
        try directory.writeFile("fresh.pdf", contents: "ready", daysAgo: 10)
        let newWaits = TestCounter()
        let third = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: second.records,
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true, wait: { _ in
                newWaits.increment()
            }),
            isCancelled: { false }
        )
        #expect(newWaits.value == 1)
        #expect(Set(third.records.map(\.relativePath)) == ["known.pdf", "fresh.pdf"])
    }

    @Test("仓储刷新不重复建档，并记录消失的文件")
    func repositoryRefreshDoesNotDuplicate() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("keep.pdf")
        try directory.writeFile("remove.pdf")

        let repository = InMemoryRepository()
        let firstScan = try scan(directory)
        try await repository.applyScanResult(
            grantID: directory.grantID,
            discovered: firstScan.records,
            vanishedFileIDs: []
        )
        let afterFirst = await repository.snapshot().files
        #expect(afterFirst.count == 2)

        // 删除一个文件后重新扫描。
        try FileManager.default.removeItem(at: directory.url("remove.pdf"))
        let secondScan = try scan(directory, existing: afterFirst)
        let vanished = afterFirst.filter { $0.relativePath == "remove.pdf" }.map(\.id)
        try await repository.applyScanResult(
            grantID: directory.grantID,
            discovered: secondScan.records,
            vanishedFileIDs: vanished
        )

        let afterSecond = await repository.snapshot().files
        #expect(afterSecond.count == 2)  // 不新增重复记录
        #expect(afterSecond.first { $0.relativePath == "remove.pdf" }?.isPresentAtSource == false)
        #expect(afterSecond.first { $0.relativePath == "keep.pdf" }?.isPresentAtSource == true)
    }

    @Test("授权目录消失时抛出明确错误")
    func missingRootThrows() throws {
        let directory = try TestDirectory()
        let root = directory.root
        directory.cleanup()

        #expect(throws: DirectoryAccessError.denied) {
            _ = try makeScanner().scan(
                root: root,
                grantID: UUID(),
                existing: [],
                options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true),
                isCancelled: { false }
            )
        }
    }

    @Test("已占用最终文件名但仍在下载的文件被跳过：0 字节占位文件配任何下载中兄弟项，或非空文件配 .aria2")
    func filesWithInProgressDownloadSiblingAreSkipped() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }

        // Firefox：最终名处的 0 字节占位文件 + 真正写数据的 .part
        try directory.writeFile("obs-studio.dmg", contents: "", daysAgo: 1)
        try directory.writeFile("obs-studio.dmg.part", contents: "partial", daysAgo: 1)
        // aria2／Motrix：数据直接写在最终名里（已预分配、暂停中不再变化）+ 控制文件
        try directory.writeFile("movie.mkv", contents: "preallocated", daysAgo: 1)
        try directory.writeFile("movie.mkv.aria2", contents: "ctl", daysAgo: 1)
        // 0 字节占位文件旁边的 .crdownload 与 .download 包同样按下载中跳过
        try directory.writeFile("report.pdf", contents: "", daysAgo: 1)
        try directory.writeFile("report.pdf.crdownload", daysAgo: 1)
        try directory.writeFile("song.mp3", contents: "", daysAgo: 1)
        try FileManager.default.createDirectory(
            at: directory.url("song.mp3.download"),
            withIntermediateDirectories: true
        )
        // 只是前缀相同、不是「名字 + 后缀」的，不受影响
        try directory.writeFile("done.pdf", daysAgo: 1)
        try directory.writeFile("done.part", daysAgo: 1)

        let output = try scan(directory)

        #expect(output.records.map(\.relativePath) == ["done.pdf"])
        let reasons = Dictionary(uniqueKeysWithValues: output.skipped.map { ($0.relativePath, $0.reason) })
        #expect(reasons["obs-studio.dmg"] == .temporaryDownload)
        #expect(reasons["obs-studio.dmg.part"] == .temporaryDownload)
        #expect(reasons["movie.mkv"] == .temporaryDownload)
        #expect(reasons["movie.mkv.aria2"] == .temporaryDownload)
        #expect(reasons["report.pdf"] == .temporaryDownload)
        #expect(reasons["song.mp3"] == .temporaryDownload)
        #expect(reasons["song.mp3.download"] == .temporaryDownload)
        #expect(reasons["done.part"] == .temporaryDownload)
    }

    @Test("残留的 .part 不隐藏已下完的非空文件；.aria2 与 0 字节占位文件按规则跳过；单独的 0 字节文件照常建档")
    func leftoverSiblingAndZeroByteIndexingRules() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }

        // 非空 a.zip + 残留 a.zip.part → a.zip 照常建档
        try directory.writeFile("a.zip", contents: "finished archive", daysAgo: 1)
        try directory.writeFile("a.zip.part", contents: "old leftover", daysAgo: 1)
        // 非空 b.zip + b.zip.aria2 → 仍在由 aria2 下载，跳过
        try directory.writeFile("b.zip", contents: "preallocated", daysAgo: 1)
        try directory.writeFile("b.zip.aria2", contents: "ctl", daysAgo: 1)
        // 0 字节 c.pdf + c.pdf.part → Firefox 占位文件，跳过
        try directory.writeFile("c.pdf", contents: "", daysAgo: 1)
        try directory.writeFile("c.pdf.part", contents: "partial", daysAgo: 1)
        // 单独的 0 字节 d.txt → 建档，供用户手动处理
        try directory.writeFile("d.txt", contents: "", daysAgo: 1)

        let output = try scan(directory)

        let indexed = Dictionary(uniqueKeysWithValues: output.records.map { ($0.relativePath, $0) })
        #expect(Set(indexed.keys) == ["a.zip", "d.txt"])
        #expect(indexed["a.zip"]?.byteCount ?? 0 > 0)
        #expect(indexed["d.txt"]?.byteCount == 0)

        let reasons = Dictionary(uniqueKeysWithValues: output.skipped.map { ($0.relativePath, $0.reason) })
        #expect(reasons["a.zip"] == nil)
        #expect(reasons["a.zip.part"] == .temporaryDownload)
        #expect(reasons["b.zip"] == .temporaryDownload)
        #expect(reasons["b.zip.aria2"] == .temporaryDownload)
        #expect(reasons["c.pdf"] == .temporaryDownload)
        #expect(reasons["c.pdf.part"] == .temporaryDownload)
        #expect(reasons["d.txt"] == nil)
    }

    @Test("中间文件消失（下载完成）后，同名文件照常建档")
    func fileIsRecordedOnceDownloadSiblingIsGone() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("movie.mkv", contents: "preallocated", daysAgo: 1)
        try directory.writeFile("movie.mkv.aria2", contents: "ctl", daysAgo: 1)

        let during = try scan(directory)
        #expect(during.records.isEmpty)

        // aria2 下载完成时删除控制文件，数据文件原地保留。
        try FileManager.default.removeItem(at: directory.url("movie.mkv.aria2"))
        let after = try scan(directory, existing: during.records)
        #expect(after.records.map(\.relativePath) == ["movie.mkv"])
    }

    @Test("单独的 0 字节文件照常建档，有了内容之后下一次扫描更新记录")
    func zeroByteFilesAreRecordedAndUpdatedWhenFilled() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("empty.pdf", contents: "", daysAgo: 30)
        try directory.writeFile("full.pdf", daysAgo: 30)

        let first = try scan(directory)
        #expect(Set(first.records.map(\.relativePath)) == ["empty.pdf", "full.pdf"])
        #expect(first.records.first { $0.relativePath == "empty.pdf" }?.byteCount == 0)

        try directory.writeFile("empty.pdf", contents: "now has content", daysAgo: 0)
        let second = try scan(directory, existing: first.records)
        #expect(Set(second.records.map(\.relativePath)) == ["empty.pdf", "full.pdf"])
        #expect((second.records.first { $0.relativePath == "empty.pdf" }?.byteCount ?? 0) > 0)
    }

    @Test("带 UF_HIDDEN 标志的文件与 Office「~$」所有者文件按隐藏项跳过")
    func flagHiddenAndOfficeOwnerFilesAreSkipped() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf")
        try directory.writeFile("flagged.pdf")
        // 不带标志的「~$」文件：exFAT／SMB 卷上 Office 只能留下这样的所有者文件。
        try directory.writeFile("~$Deck.pptx")
        let rc = directory.url("flagged.pdf").withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return chflags(path, UInt32(UF_HIDDEN))
        }
        try #require(rc == 0)

        let output = try scan(directory)

        #expect(output.records.map(\.relativePath) == ["a.pdf"])
        let reasons = Dictionary(uniqueKeysWithValues: output.skipped.map { ($0.relativePath, $0.reason) })
        #expect(reasons["flagged.pdf"] == .hidden)
        #expect(reasons["~$Deck.pptx"] == .hidden)
    }

    /// M1 验收项：记录 1,000 个合成文件的扫描耗时。
    ///
    /// 不承诺任意机器上的固定耗时，只记录本次实测值。
    @Test("1,000 个合成文件的扫描耗时")
    func scanThousandFilesRecordsTiming() throws {
        let directory = try TestDirectory(name: "perf-\(UUID().uuidString)")
        defer { directory.cleanup() }

        let count = 1_000
        for index in 0..<count {
            try directory.writeFile("file-\(String(format: "%04d", index)).pdf", daysAgo: 10)
        }

        let startedAt = Date()
        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            // 性能测量使用零间隔，避免把稳定性等待计入。
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true),
            isCancelled: { false }
        )
        let elapsed = Date().timeIntervalSince(startedAt)

        #expect(output.records.count == count)
        #expect(output.skipped.isEmpty)
        print("M1 性能：1,000 个文件元数据扫描耗时 \(String(format: "%.3f", elapsed)) 秒")
    }

    @Test("扫描器收集顶层普通文件夹并标记配套网页文件夹，同时排除应用包、符号链接和「文件夹」归档目录")
    func collectsTopLevelFoldersWithoutTreatingThemAsFiles() throws {
        let directory = try TestDirectory(name: "folders-scan-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try directory.writeFile("saved.html", contents: "<html>")
        try FileManager.default.createDirectory(at: directory.url("saved_files"), withIntermediateDirectories: true)
        try directory.writeFile("saved_files/img.png", contents: "img")

        try FileManager.default.createDirectory(at: directory.url("SYS5170_peer_reviews"), withIntermediateDirectories: true)
        try directory.writeFile("SYS5170_peer_reviews/g1.docx", contents: "1")
        try directory.writeFile("SYS5170_peer_reviews/g2.docx", contents: "2")

        // 「文件夹」自身、应用包、符号链接不应出现在 folders 列表里
        try FileManager.default.createDirectory(at: directory.url(FolderArchive.directoryName), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.url("Demo.app"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: directory.url("LinkDir"),
            withDestinationURL: directory.url("SYS5170_peer_reviews")
        )

        let output = try scan(directory)
        #expect(output.records.map(\.relativePath) == ["saved.html"])
        #expect(output.skipped.contains { $0.relativePath == "SYS5170_peer_reviews" && $0.reason == .directory })
        #expect(output.skipped.contains { $0.relativePath == FolderArchive.directoryName && $0.reason == .archiveFolder })

        let folderNames = output.folders.map(\.displayName)
        #expect(folderNames == ["SYS5170_peer_reviews", "saved_files"])
        let peer = try #require(output.folders.first { $0.displayName == "SYS5170_peer_reviews" })
        #expect(peer.directItemCount == 2)
        #expect(peer.sampleChildren == ["g1.docx", "g2.docx"])
        #expect(!peer.isCompanionWebFolder)

        let companion = try #require(output.folders.first { $0.displayName == "saved_files" })
        #expect(companion.isCompanionWebFolder)
    }

    @Test("顶层文件夹只要数量和最小的六个示例名字，不把整个目录排序一遍")
    func topLevelFolderSamplesAreTheSixSmallest() throws {
        let directory = try TestDirectory(name: "folder-samples-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("BigFolder"), withIntermediateDirectories: true)
        // 倒序写入：前六个最小的名字是 a-00 … a-05。
        for index in stride(from: 599, through: 0, by: -1) {
            try directory.writeFile(String(format: "BigFolder/a-%03d.txt", index), contents: "x")
        }
        try directory.writeFile("BigFolder/.hidden", contents: "x")

        let output = try scan(directory)

        let folder = try #require(output.folders.first { $0.displayName == "BigFolder" })
        #expect(folder.directItemCount == 600)
        #expect(folder.sampleChildren == ["a-000.txt", "a-001.txt", "a-002.txt", "a-003.txt", "a-004.txt", "a-005.txt"])
    }

    @Test("列举顶层文件夹的子项时也能取消：不再等整个大目录数完")
    func cancellationInsideTopLevelFolderEnumeration() throws {
        let directory = try TestDirectory(name: "folder-cancel-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("BigFolder"), withIntermediateDirectories: true)
        for index in 0..<1_600 {
            try directory.writeFile(String(format: "BigFolder/f-%04d.txt", index), contents: "x")
        }

        // 顶层条目 1 次检查 + 子项里每 256 项一次：第 6 次检查落在子项枚举中间。
        let counter = TestCounter()
        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true),
            isCancelled: { counter.increment() > 5 }
        )

        // 以前子项枚举不受取消控制：这里会返回一份「没被取消」的完整结果。
        #expect(output.wasCancelled)
        #expect(output.folders.isEmpty)
        #expect(output.records.isEmpty)
    }
}

@MainActor
@Suite("下载中、空文件与隐藏文件不被整理")
struct NotReadyFilesIntegrationTests {

    @Test("开启自动整理：下载中的同名文件、0 字节文件、「~$」文件留在原地，也不进建议清单")
    func autoSortLeavesNotReadyFilesInPlace() async throws {
        let directory = try TestDirectory(name: "notready-\(UUID().uuidString)")
        defer { directory.cleanup() }

        // 30 天前：早过了等待期；首次授权的积压规则只看修改时间，没有修复时第一轮就会被移走。
        try directory.writeFile("obs-studio.dmg", contents: "", daysAgo: 30)
        try directory.writeFile("obs-studio.dmg.part", contents: "partial", daysAgo: 30)
        try directory.writeFile("movie.mkv", contents: "preallocated", daysAgo: 30)
        try directory.writeFile("movie.mkv.aria2", contents: "ctl", daysAgo: 30)
        try directory.writeFile("empty.pdf", contents: "", daysAgo: 30)
        try directory.writeFile("~$Deck.pptx", daysAgo: 30)
        // 对照：普通文件照常整理
        try directory.writeFile("report.pdf", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            clock: SystemDateProvider()
        )
        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model, timeout: 10)
        #expect(model.scansCompleted >= 1)

        #expect(directory.exists("文档/report.pdf"))

        let notReady = ["obs-studio.dmg", "movie.mkv", "empty.pdf", "~$Deck.pptx"]
        for name in notReady {
            #expect(directory.exists(name), "\(name) 应留在原地")
        }
        #expect(!directory.exists("软件/obs-studio.dmg"))
        #expect(!directory.exists("音视频/movie.mkv"))
        #expect(!directory.exists("文档/empty.pdf"))
        #expect(!directory.exists("文档/~$Deck.pptx"))

        let reviewPaths = Set(model.reviewItems.map(\.file.relativePath))
        #expect(reviewPaths.isDisjoint(with: ["obs-studio.dmg", "movie.mkv", "~$Deck.pptx"]))
        #expect(reviewPaths.contains("empty.pdf"))
    }
}
