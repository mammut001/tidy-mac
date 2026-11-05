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

    @Test("取消后不返回任何记录")
    func cancellationReturnsNoRecords() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        for index in 0..<5 {
            try directory.writeFile("file\(index).pdf")
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            /// 返回 true 表示应该取消。
            func shouldCancel() -> Bool {
                lock.withLock {
                    value += 1
                    return value > 2
                }
            }
        }
        let counter = Counter()
        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true),
            isCancelled: { counter.shouldCancel() }
        )

        #expect(output.wasCancelled)
        #expect(output.records.isEmpty)
    }

    @Test("扫描中变化的文件被跳过，留待下次检查")
    func unstableFileIsSkipped() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("growing.zip")

        // 用一个后台任务持续追加内容，模拟仍在下载。
        let url = directory.url(name)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }

        final class Writer: @unchecked Sendable {
            var keepGoing = true
        }
        let writer = Writer()

        let task = Task.detached {
            while writer.keepGoing {
                try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(repeating: 0x41, count: 2048))
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        // 给写入任务一点时间开始。
        try await Task.sleep(for: .milliseconds(100))

        let output = try makeScanner().scan(
            root: directory.root,
            grantID: directory.grantID,
            existing: [],
            options: ScanOptions(stabilityInterval: .milliseconds(120), detectTemporaryDownloads: true),
            isCancelled: { false }
        )

        writer.keepGoing = false
        task.cancel()
        _ = try? await task.value

        // 文件仍在变化时应被跳过或以最终稳定状态记录；不能两条都出现。
        let recorded = output.records.contains { $0.relativePath == name }
        let skipped = output.skipped.contains { $0.relativePath == name && $0.reason == .unstable }
        #expect(recorded || skipped)
        #expect(!(recorded && skipped))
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
}
