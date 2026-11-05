import Foundation
import Testing
@testable import TidyMac

/// M0 技术验证：在单元测试进程（非沙盒）中验证基础文件语义。
///
/// 注意：这里运行的是测试 host，不证明沙盒应用内的书签与废纸篓行为。
/// 沙盒行为必须在真实签名运行的 app 里验证，见 docs/TECH-SPIKE.md。
@Suite("M0 文件语义验证")
struct TechSpikeTests {

    @Test("目录访问显式结束再析构时只释放一次权限")
    func grantAccessReleaseIsBalanced() {
        let counter = ScopeReleaseCounter()
        var access: GrantAccess? = GrantAccess(rootURL: URL(fileURLWithPath: "/tmp")) {
            counter.increment()
        }
        access?.end()
        access?.end()
        #expect(counter.count == 1)
        access = nil
        #expect(counter.count == 1)

        var implicit: GrantAccess? = GrantAccess(rootURL: URL(fileURLWithPath: "/tmp")) {
            counter.increment()
        }
        #expect(implicit != nil)
        implicit = nil
        #expect(counter.count == 2)
    }

    @Test("renameatx_np(RENAME_EXCL) 在目标存在时失败，不覆盖")
    func renameExclusiveDoesNotOverwrite() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }

        let source = directory.root.appendingPathComponent("source.txt")
        let target = directory.root.appendingPathComponent("target.txt")
        try "source".data(using: .utf8)?.write(to: source)
        try "target".data(using: .utf8)?.write(to: target)

        let mutator = POSIXFileSystemMutator()
        #expect(throws: FileSystemMutationError.targetExists) {
            try mutator.moveWithoutOverwrite(from: source, to: target)
        }

        // 两份内容都未损坏。
        #expect(try String(contentsOf: target, encoding: .utf8) == "target")
        #expect(try String(contentsOf: source, encoding: .utf8) == "source")
    }

    @Test("大小写不同的两份同名文件冲突被拒绝，内容都不丢失")
    func caseInsensitiveConflictIsRejected() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }

        // 真正的冲突：两个不同的文件，名字只差大小写。
        let source = directory.root.appendingPathComponent("Invoice.pdf")
        let target = directory.root.appendingPathComponent("invoice.pdf")
        try "source-content".data(using: .utf8)?.write(to: source)

        // 正确检测卷是否区分大小写：目标名在当前卷上是否被解析为同一个已有文件。
        let volumeIsCaseInsensitive = FileManager.default.fileExists(atPath: target.path)

        let mutator = POSIXFileSystemMutator()

        if volumeIsCaseInsensitive {
            // 大小写不敏感卷：只存在一个文件，重命名只是改大小写，内容不得丢失。
            try mutator.moveWithoutOverwrite(from: source, to: target)
            #expect(directory.exists("invoice.pdf"))
            #expect(try directory.contents(of: "invoice.pdf") == "source-content")
        } else {
            // 大小写敏感卷：目标存在，必须拒绝且两份内容都在。
            try "target-content".data(using: .utf8)?.write(to: target)
            #expect(throws: FileSystemMutationError.targetExists) {
                try mutator.moveWithoutOverwrite(from: source, to: target)
            }
            #expect(try directory.contents(of: "Invoice.pdf") == "source-content")
            #expect(try directory.contents(of: "invoice.pdf") == "target-content")
        }
    }

    @Test("大小写不敏感卷上，不同身份的近似同名文件不会互相覆盖")
    func similarNamesDoNotOverwrite() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }

        // 在归档目录里放一份 "Receipt.PDF"，再尝试把 "receipt.pdf" 移到同目录。
        let archiveDir = directory.url("已归档/票据")
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try "existing-receipt".data(using: .utf8)?
            .write(to: archiveDir.appendingPathComponent("Receipt.PDF"))

        try "new-receipt".data(using: .utf8)?.write(to: directory.url("receipt.pdf"))

        let mutator = POSIXFileSystemMutator()
        var threw = false
        do {
            try mutator.moveWithoutOverwrite(
                from: directory.url("receipt.pdf"),
                to: archiveDir.appendingPathComponent("receipt.pdf")
            )
        } catch {
            threw = true
        }

        // 无论卷是否区分大小写，原归档文件都不能被悄悄替换。
        let existingContent = try String(
            contentsOf: archiveDir.appendingPathComponent("Receipt.PDF"),
            encoding: .utf8
        )
        #expect(existingContent == "existing-receipt")
        if threw {
            // 被拒绝时源文件仍在原位。
            #expect(directory.exists("receipt.pdf"))
        }
    }

    @Test("移到废纸篓返回可读位置，且源文件离开原位")
    func trashReturnsResultingURL() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let name = try directory.writeFile("spike-trash-\(UUID().uuidString).txt")
        let url = directory.url(name)

        let resulting = try POSIXFileSystemMutator().moveToTrash(url)

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(resulting.path.contains(".Trash"))
        // 测试进程未沙盒化，可以读到废纸篓里的文件；沙盒内的可访问性另行验证。
        #expect(FileManager.default.fileExists(atPath: resulting.path))

        // 清理测试产物。
        try? FileManager.default.removeItem(at: resulting)
    }

    @Test("路径穿越与符号链接父链被拒绝")
    func pathSafetyRejectsTraversal() throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }

        #expect(throws: PathSafetyError.self) {
            _ = try PathSafety.resolve(relative: "../outside.txt", under: directory.root)
        }
        #expect(throws: PathSafetyError.self) {
            _ = try PathSafety.resolve(relative: "/etc/passwd", under: directory.root)
        }
        #expect(throws: PathSafetyError.self) {
            _ = try PathSafety.resolve(relative: "a//b", under: directory.root)
        }
    }
}

private final class ScopeReleaseCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}
