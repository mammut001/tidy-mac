#if DEV_TOOLS
// 开发／验收探针：只在定义了 DEV_TOOLS 的构建（Debug）里编译，用户用的试用包不含这些代码。
import Foundation
import AppKit

/// M0 技术验证脚本。
///
/// 必须在**已签名并启用 App Sandbox** 的应用进程里运行，
/// 因为要验证的正是沙盒下的书签与废纸篓行为。单元测试进程不沙盒化，
/// 那里的结果不能当作沙盒结论。
///
/// 运行方式：
///   TidyMac.app/Contents/MacOS/TidyMac --tech-spike
///
/// 结果同时打印到 stdout，便于记录到 docs/TECH-SPIKE.md。
enum TechSpike {

    /// 探针使用的访问实现：目录在应用容器内，无需书签。
    struct FileDirectoryAccess: DirectoryAccessing {
        func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
            let url = URL(fileURLWithPath: grant.displayPath, isDirectory: true)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw DirectoryAccessError.rootMissing
            }
            return GrantAccess(rootURL: url) {}
        }
    }

    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard args.contains("--tech-spike")
            || args.contains("--model-probe")
            || args.contains("--maintenance-probe")
            || args.contains("--maintenance-flow")
            || args.contains("--autosort-demo")
            || args.contains("--fm-spike")
        else { return false }
        run()
        return true
    }

    private static func run() {
        print("=== Tidy Mac M0 技术验证 ===")
        print("时间：\(ISO8601DateFormatter().string(from: Date()))")
        print("进程沙盒状态：\(sandboxSummary())")
        print("Bundle ID：\(Bundle.main.bundleIdentifier ?? "unknown")")
        print("系统版本：\(ProcessInfo.processInfo.operatingSystemVersionString)")
        print("")

        // 跨重启废纸篓访问验证需要两个进程阶段。
        if CommandLine.arguments.contains("--phase2") {
            testTrashAcrossRestartPhase2()
            print("")
            print("=== 验证结束 ===")
            return
        }

        if CommandLine.arguments.contains("--phase3") {
            testTrashRestoreEndToEnd()
            print("")
            print("=== 验证结束 ===")
            return
        }

        if CommandLine.arguments.contains("--phase4") {
            testTrashRestoreEndToEndPhase2()
            print("")
            print("=== 验证结束 ===")
            return
        }

        if CommandLine.arguments.contains("--model-probe") {
            ModelProbe.run()
            return
        }

        if CommandLine.arguments.contains("--maintenance-probe") {
            MaintenanceProbe.run()
            return
        }

        if MaintenanceFlow.runIfRequested() {
            return
        }

        if AutoSortDemo.runIfRequested() {
            return
        }

        if FoundationModelSpike.runIfRequested() {
            return
        }

        defer { NSApp.terminate(nil) }
        testBookmarkRoundTrip()
        print("")
        try? testArchiveMove()
        print("")
        let savedTrash = testTrash()
        print("")
        testContainerBoundary()
        print("")
        if let savedTrash {
            persistTrashProbe(savedTrash)
            print("下一次运行请带 --phase2 参数，验证重启后能否访问废纸篓位置。")
            print("")
        }
        print("=== 验证结束 ===")
    }

    // MARK: 跨重启废纸篓验证

    private struct TrashProbe: Codable {
        var path: String
        var bookmark: Data
        var createdAt: Date
    }

    private static var probeURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("trash-probe.json")
    }

    private static func persistTrashProbe(_ probe: TrashProbe) {
        do {
            let data = try JSONEncoder().encode(probe)
            try data.write(to: probeURL)
            print("[5] 已保存废纸篓探针，等待下一次启动验证")
            print("    路径：\(probe.path)")
            print("    书签：\(probe.bookmark.count) 字节")
        } catch {
            print("[5] 保存探针失败：\(error.localizedDescription)")
        }
    }

    /// 端到端：在沙盒里用真实执行器把文件移到废纸篓，重启后经书签恢复。
    ///
    /// 这是"应用内恢复能否成立"的最终判据，直接决定产品文案。
    private static func testTrashRestoreEndToEnd() {
        print("[6] 废纸篓恢复端到端（真实执行器 + 跨重启书签）")
        let probeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trash-restore-probe", isDirectory: true)
        let recordFile = probeDir.appendingPathComponent("record.json")
        let grantFile = probeDir.appendingPathComponent("grant.json")
        let rootDir = probeDir.appendingPathComponent("root", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            let victimName = "restore-test-\(UUID().uuidString).txt"
            let victim = rootDir.appendingPathComponent(victimName)
            try "content-to-restore".data(using: .utf8)?.write(to: victim)

            let grant = DirectoryGrant(
                bookmark: Data(),
                displayPath: rootDir.path,
                createdAt: Date()
            )

            // 使用与生产一致的执行器与仓储，但仓储放在探针目录便于跨进程读取。
            let repoURL = probeDir.appendingPathComponent("state.json")
            let repository = FileBackedRepository(fileURL: repoURL)
            let access = FileDirectoryAccess()
            let executor = OperationExecutor(repository: repository, access: access)

            let version = try FileInspection.version(at: victim)
            let item = OperationItem(
                fileID: UUID(),
                sourceRelativePath: victimName,
                targetRelativePath: nil,
                expectedVersion: version
            )
            let plan = OperationPlan(
                grantID: grant.id,
                action: .trash,
                targetCategoryID: nil,
                items: [item],
                status: .confirmed,
                createdAt: Date(),
                confirmedAt: Date()
            )

            let semaphore = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable {
                var outcome: ExecutionOutcome?
                var error: Error?
                var grant: DirectoryGrant?
                var record: OperationRecord?
            }
            let box = Box()

            Task {
                do {
                    try await repository.upsertGrant(grant)
                    box.outcome = try await executor.execute(plan: plan, grant: grant)
                    let snapshot = await repository.snapshot()
                    box.record = snapshot.records.first
                    box.grant = grant
                } catch {
                    box.error = error
                }
                semaphore.signal()
            }
            semaphore.wait()

            guard let outcome = box.outcome, let record = box.record else {
                print("    执行失败：\(box.error.map(String.init(describing:)) ?? "未知")")
                print("    结果：未通过")
                return
            }

            print("    移至废纸篓：\(outcome.plan.items.first?.status.rawValue ?? "unknown")")
            print("    记录位置：\(record.resultingTrashPath ?? "无")")
            print("    记录书签：\(record.trashBookmark?.count ?? 0) 字节")
            print("    源文件已离开原位：\(!FileManager.default.fileExists(atPath: victim.path))")

            // 保存重启所需数据：书签放在 record 里已经持久化了。
            let grantData = try JSONEncoder().encode(grant)
            try grantData.write(to: grantFile)
            try Data().write(to: recordFile)  // 标记本阶段完成

            print("    请以 --phase4 重新运行，验证重启后能否用记录里的书签恢复。")
            print("    结果：第一阶段通过")
        } catch {
            print("    结果：失败（\(error.localizedDescription)）")
        }
    }

    private static func testTrashRestoreEndToEndPhase2() {
        print("[6] 废纸篓恢复端到端 —— 重启后恢复")
        let probeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trash-restore-probe", isDirectory: true)
        let grantFile = probeDir.appendingPathComponent("grant.json")

        do {
            guard let grantData = try? Data(contentsOf: grantFile),
                  let grant = try? JSONDecoder().decode(DirectoryGrant.self, from: grantData)
            else {
                print("    没有找到第一阶段的数据，请先以 --phase3 运行。")
                print("    结果：未验证")
                return
            }

            let repoURL = probeDir.appendingPathComponent("state.json")
            let repository = FileBackedRepository(fileURL: repoURL)
            let access = FileDirectoryAccess()
            let executor = OperationExecutor(repository: repository, access: access)
            let restoreService = RestoreService(
                repository: repository,
                access: access,
                executor: executor
            )

            let semaphore = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable {
                var candidates: [RestoreCandidate] = []
                var plan: OperationPlan?
                var outcome: ExecutionOutcome?
                var error: String?
            }
            let box = Box()

            Task {
                let candidates = await restoreService.restoreCandidates()
                box.candidates = candidates
                guard let candidate = candidates.first else {
                    box.error = "没有可恢复的记录"
                    semaphore.signal()
                    return
                }
                print("    可恢复候选：\(candidates.count) 项")
                print("    可用性：\(candidate.availability)")

                guard candidate.availability.isAvailable else {
                    box.error = "记录被判为不可恢复"
                    semaphore.signal()
                    return
                }

                do {
                    box.plan = try await restoreService.makeRestorePlan(candidate: candidate, grant: grant)
                    if let plan = box.plan {
                        box.outcome = try await executor.execute(plan: plan, grant: grant)
                    }
                } catch {
                    box.error = String(describing: error)
                }
                semaphore.signal()
            }
            semaphore.wait()

            if let error = box.error {
                print("    失败原因：\(error)")
                print("    结果：未通过 —— 应用内废纸篓恢复不可用，应提供 Finder 指引")
                return
            }

            guard let outcome = box.outcome,
                  let restoredItem = outcome.plan.items.first
            else {
                print("    结果：未通过")
                return
            }

            print("    恢复结果：\(restoredItem.status.rawValue)\(restoredItem.issue.map { "（\($0.rawValue)）" } ?? "")")

            let restoredPath = URL(fileURLWithPath: grant.displayPath)
                .appendingPathComponent(restoredItem.actualRelativePath ?? restoredItem.targetRelativePath ?? "")
            let content = try? String(contentsOf: restoredPath, encoding: .utf8)
            print("    恢复到：\(restoredPath.path)")
            print("    内容一致：\(content == "content-to-restore")")

            if content == "content-to-restore" {
                print("    结果：通过 —— 应用内废纸篓恢复成立（仍需按条件逐项校验）")
            } else {
                print("    结果：未通过 —— 内容不一致或文件未恢复")
            }

            try? FileManager.default.removeItem(at: probeDir)
        } catch {
            print("    结果：失败（\(error.localizedDescription)）")
        }
    }

    /// 关键问题：进程重启后，之前保存的废纸篓路径和书签还能读到文件吗？
    private static func testTrashAcrossRestartPhase2() {
        print("[5] 跨重启访问废纸篓位置")
        guard let data = try? Data(contentsOf: probeURL),
              let probe = try? JSONDecoder().decode(TrashProbe.self, from: data)
        else {
            print("    没有找到上一次运行留下的探针。请先不带 --phase2 运行一次。")
            print("    结果：未验证")
            return
        }

        print("    探针创建于：\(ISO8601DateFormatter().string(from: probe.createdAt))")
        print("    目标路径：\(probe.path)")

        // 路径直接访问（不依赖书签）
        let directAccess = FileManager.default.fileExists(atPath: probe.path)
        print("    直接按路径访问：\(directAccess)")

        // 通过书签解析
        var resolved: URL?
        var isStale = false
        do {
            resolved = try URL(
                resolvingBookmarkData: probe.bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            print("    书签解析失败：\(error.localizedDescription)")
        }

        var bookmarkAccess = false
        var scopeStarted = false
        if let resolved {
            scopeStarted = resolved.startAccessingSecurityScopedResource()
            bookmarkAccess = FileManager.default.fileExists(atPath: resolved.path)
            if scopeStarted { resolved.stopAccessingSecurityScopedResource() }
            print("    书签解析为：\(resolved.path)，isStale：\(isStale)")
        }
        print("    startAccessingSecurityScopedResource：\(scopeStarted)")
        print("    通过书签访问文件：\(bookmarkAccess)")

        // 尝试读内容，确认不只是"存在"检查。
        var contentReadable = false
        if let resolved, bookmarkAccess {
            contentReadable = (try? Data(contentsOf: resolved)) != nil
        } else if directAccess {
            contentReadable = (try? Data(contentsOf: URL(fileURLWithPath: probe.path))) != nil
        }
        print("    实际读取内容：\(contentReadable)")

        if contentReadable {
            print("    结果：通过 —— 沙盒应用可在重启后访问该废纸篓位置")
            print("    说明：可以在应用内提供废纸篓恢复，但仍需按记录逐项校验，不能承诺永久可撤销")
        } else {
            print("    结果：受限 —— 重启后无法读取废纸篓位置")
            print("    说明：按产品设计提供 Finder 手动恢复指引，不宣称应用内恢复")
        }

        try? FileManager.default.removeItem(at: probeURL)
        if let resolved, bookmarkAccess {
            try? FileManager.default.removeItem(at: resolved)
        }
    }

    // MARK: 环境

    private static func sandboxSummary() -> String {
        let container = FileManager.default.homeDirectoryForCurrentUser.path
        // 沙盒应用的 home 会被重定向到容器目录。
        let looksSandboxed = container.contains("/Library/Containers/")
        return looksSandboxed ? "是（home 指向容器 \(container)）" : "否（home=\(container)）"
    }

    private static func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TidyMacSpike-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: 1. 书签往返

    /// 验证：创建 bookmark → 编码保存 → 重新解析（模拟重启）→ 仍可访问。
    ///
    /// 注意：这里的目标目录位于应用容器内，因此能验证书签机制本身；
    /// 它不证明"用户通过目录选择器授予的外部目录"在重启后可用。
    /// 外部目录需要人工在界面里选择一次，见 TECHN-SPIKE.md 的未验证项。
    private static func testBookmarkRoundTrip() {
        print("[1] 书签往返（容器内目录）")
        do {
            let directory = try tempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let probe = directory.appendingPathComponent("probe.txt")
            try "hello".data(using: .utf8)?.write(to: probe)

            let bookmark = try directory.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            print("    书签创建：成功，\(bookmark.count) 字节")

            // 持久化再读回，模拟跨进程重启。
            let stored = bookmark.base64EncodedString()
            guard let restoredData = Data(base64Encoded: stored) else {
                print("    结果：失败（编码往返出错）")
                return
            }

            var isStale = false
            let resolved = try URL(
                resolvingBookmarkData: restoredData,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            print("    书签解析：\(resolved.path)")
            print("    isStale：\(isStale)")

            let started = resolved.startAccessingSecurityScopedResource()
            let readable = FileManager.default.fileExists(
                atPath: resolved.appendingPathComponent("probe.txt").path
            )
            if started { resolved.stopAccessingSecurityScopedResource() }

            print("    startAccessingSecurityScopedResource：\(started)")
            print("    可读：\(readable)")
            print("    结果：\(readable ? "通过" : "未通过")")
        } catch {
            print("    结果：失败（\(error)）")
        }
    }

    // MARK: 2. 归档移动

    private static func testArchiveMove() throws {
        print("[2] 沙盒内归档移动（renameatx_np RENAME_EXCL）")
        do {
            let directory = try tempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }

            let source = directory.appendingPathComponent("invoice.pdf")
            try "invoice".data(using: .utf8)?.write(to: source)

            let targetDir = directory.appendingPathComponent("已归档/票据", isDirectory: true)
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let target = targetDir.appendingPathComponent("invoice.pdf")

            try POSIXFileSystemMutator().moveWithoutOverwrite(from: source, to: target)
            let moved = FileManager.default.fileExists(atPath: target.path)
            print("    归档移动：\(moved ? "成功" : "失败")")

            // 目标已存在时必须失败且不覆盖。
            let second = directory.appendingPathComponent("invoice2.pdf")
            try "second".data(using: .utf8)?.write(to: second)
            var rejected = false
            do {
                try POSIXFileSystemMutator().moveWithoutOverwrite(
                    from: second,
                    to: targetDir.appendingPathComponent("invoice.pdf")
                )
            } catch FileSystemMutationError.targetExists {
                rejected = true
            } catch {
                rejected = false
            }
            let contentIntact = (try? String(contentsOf: target, encoding: .utf8)) == "invoice"
            print("    重名冲突被拒绝：\(rejected)")
            print("    原目标内容未变：\(contentIntact)")
            print("    结果：\(moved && rejected && contentIntact ? "通过" : "未通过")")
        } catch {
            print("    结果：失败（\(error)）")
        }
    }

    // MARK: 3. 废纸篓

    /// 关键问题：沙盒内 trashItem 返回的 URL 之后还能访问吗？
    /// 这决定应用内恢复能否成立。把结果如实记录，不假设。
    private static func testTrash() -> TrashProbe? {
        print("[3] 系统废纸篓（沙盒内）")
        do {
            let directory = try tempDirectory()
            let victim = directory.appendingPathComponent("junk-\(UUID().uuidString).txt")
            try "junk-content-for-restart-test".data(using: .utf8)?.write(to: victim)

            var resulting: NSURL?
            try FileManager.default.trashItem(at: victim, resultingItemURL: &resulting)

            print("    源文件已离开原位：\(!FileManager.default.fileExists(atPath: victim.path))")

            guard let resultingURL = resulting as URL? else {
                print("    系统未返回废纸篓位置")
                print("    结果：未通过（无法记录去向，应用内恢复不可用）")
                try? FileManager.default.removeItem(at: directory)
                return nil
            }

            print("    系统返回位置：\(resultingURL.path)")

            let immediate = FileManager.default.fileExists(atPath: resultingURL.path)
            print("    立即访问：\(immediate)")

            let started = resultingURL.startAccessingSecurityScopedResource()
            let withScope = FileManager.default.fileExists(atPath: resultingURL.path)
            if started { resultingURL.stopAccessingSecurityScopedResource() }
            print("    startAccessingSecurityScopedResource：\(started)，访问：\(withScope)")

            var bookmark: Data?
            if immediate || withScope {
                bookmark = try? resultingURL.bookmarkData(
                    options: [.withSecurityScope],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            }
            print("    可为废纸篓位置创建书签：\(bookmark != nil)")

            if immediate {
                print("    结果：通过（当前进程可读；跨重启另见 [5]）")
            } else {
                print("    结果：受限（保存了路径但当前不可读，需提供 Finder 手动恢复指引）")
            }

            try? FileManager.default.removeItem(at: directory)

            if let bookmark {
                return TrashProbe(path: resultingURL.path, bookmark: bookmark, createdAt: Date())
            }
            return nil
        } catch {
            print("    结果：失败（\(error.localizedDescription)）")
            return nil
        }
    }

    // MARK: 4. 容器边界

    private static func testContainerBoundary() {
        print("[4] 沙盒边界（未授权目录）")
        let probe = URL(fileURLWithPath: "/tmp/TidyMacSandboxProbe.txt")
        do {
            try "probe".data(using: .utf8)?.write(to: probe)
            print("    写入 /tmp：成功（说明未沙盒化或该路径在允许范围内）")
            try? FileManager.default.removeItem(at: probe)
        } catch {
            print("    写入 /tmp：被拒绝（符合沙盒预期）")
        }

        // 用户真实下载目录：未授权时不应可读。
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if let downloads {
            let readable = (try? FileManager.default.contentsOfDirectory(
                at: downloads,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) != nil
            print("    读取真实下载目录（未授权）：\(readable ? "成功（不应发生）" : "被拒绝（符合预期）")")
        }
    }
}

#endif
