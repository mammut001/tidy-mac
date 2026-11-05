import Foundation
import AppKit

/// 开发／验收用的流程驱动。
///
/// 只在显式传参 `--dev-flow <目录>` 时运行，且必须给出目录路径。
/// 目的是让完整流程（扫描 → 建议 → 归档 → 记录 → 恢复）在**真实沙盒进程**里
/// 跑一遍，核对沙盒下的行为与单元测试一致。
///
/// 它不经过 `NSOpenPanel`，因此不会写入用户的真实授权记录；
/// 使用独立的临时仓储，不影响应用的实际数据。
enum DevDriver {

    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--dev-flow"), index + 1 < args.count else {
            return false
        }
        let path = args[index + 1]
        let url = URL(fileURLWithPath: path, isDirectory: true)

        guard FileManager.default.fileExists(atPath: url.path) else {
            print("[dev-flow] 目录不存在：\(path)")
            NSApp.terminate(nil)
            return true
        }

        // 安全检查：拒绝在真实个人目录上跑写入流程。
        guard isSafeDemoTarget(url) else {
            print("[dev-flow] 拒绝执行：\(url.path) 看起来是真实个人目录。")
            print("           请传入自建的演示目录（例如 ~/Documents/TidyMacDemo）。")
            NSApp.terminate(nil)
            return true
        }

        MainActor.assumeIsolated {
            run(on: url)
        }
        return true
    }

    /// 只允许运行在明显是测试用途的目录上。
    ///
    /// 这条检查存在的原因：开发验收不应把真实 Downloads 当作故障注入目标。
    private static func isSafeDemoTarget(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        let path = url.standardizedFileURL.path

        let forbidden = ["Downloads", "Documents", "Desktop", "Library", "Movies", "Music", "Pictures", "Public"]
        if forbidden.contains(name) { return false }
        if path == FileManager.default.homeDirectoryForCurrentUser.path { return false }

        if path.hasPrefix(NSTemporaryDirectory()) { return true }
        if path.contains("/Library/Containers/") { return true }
        let lowered = name.lowercased()
        if lowered.contains("demo") || lowered.contains("test") { return true }

        return false
    }

    @MainActor
    private static func run(on root: URL) {
        print("=== Tidy Mac 沙盒流程验证 ===")
        print("目录：\(root.path)")
        let sandboxed = FileManager.default.homeDirectoryForCurrentUser.path.contains("/Library/Containers/")
        print("沙盒：\(sandboxed ? "是" : "否")")
        print("")

        // 注意：不能用 semaphore 阻塞主线程——流程里包含 MainActor 工作，
        // 阻塞后会自死锁。改为异步执行，完成后主动退出进程。
        Task {
            let repoURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("dev-flow-\(UUID().uuidString).json")
            let repository = FileBackedRepository(fileURL: repoURL)
            let grant = DirectoryGrant(
                bookmark: Data(),
                displayPath: root.path,
                createdAt: Date()
            )
            try? await repository.upsertGrant(grant)

            let model = await DevModel(
                repository: repository,
                root: root,
                grant: grant
            )
            await model.run()

            try? FileManager.default.removeItem(at: repoURL)
            NSApp.terminate(nil)
        }
    }

    struct TempAccess: DirectoryAccessing {
        func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
            let url = URL(fileURLWithPath: grant.displayPath, isDirectory: true)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw DirectoryAccessError.rootMissing
            }
            return GrantAccess(rootURL: url) {}
        }
    }

    /// 在 MainActor 上串联完整流程，复用生产代码。
    @MainActor
    final class DevModel {
        private let repository: any Repository
        private let root: URL
        private let grant: DirectoryGrant
        private let access = TempAccess()

        init(repository: any Repository, root: URL, grant: DirectoryGrant) {
            self.repository = repository
            self.root = root
            self.grant = grant
        }

        func run() async {
            let scanner = DirectoryScanner(thresholds: .default)
            let suggester = RuleBasedSuggester()
            let executor = OperationExecutor(repository: repository, access: access)
            let restoreService = RestoreService(
                repository: repository,
                access: access,
                executor: executor
            )

            // 1. 扫描
            let output: DirectoryScanner.ScanOutput
            do {
                output = try scanner.scan(
                    root: root,
                    grantID: grant.id,
                    existing: [],
                    options: ScanOptions(
                        stabilityInterval: .milliseconds(60),
                        detectTemporaryDownloads: true
                    ),
                    isCancelled: { false }
                )
            } catch {
                print("[1] 扫描失败：\(error)")
                return
            }
            print("[1] 扫描：列出 \(output.listedFiles) 个普通文件，跳过 \(output.skipped.count) 项")
            for item in output.skipped {
                print("    跳过 \(item.relativePath)：\(item.reason.localizedDescription)")
            }

            try? await repository.applyScanResult(
                grantID: grant.id,
                discovered: output.records,
                vanishedFileIDs: []
            )

            // 2. 建议
            var suggestions: [Suggestion] = []
            for record in output.records {
                if let suggestion = suggester.suggestion(
                    for: RuleBasedSuggester.Context(file: record, preferenceRules: [])
                ) {
                    suggestions.append(suggestion)
                }
            }
            try? await repository.saveSuggestions(suggestions)

            let snapshot = await repository.snapshot()
            let items = ReviewComposer().compose(
                files: snapshot.files,
                suggestions: snapshot.suggestions,
                decisions: [],
                grantID: grant.id
            )
            print("[2] 建议：\(items.count) 条，初始选中 \(items.filter(\.isSelected).count) 条")
            for item in items {
                let target: String
                switch item.suggestion.kind {
                case let .archive(categoryID):
                    target = "归档到「\(ArchiveCategories.category(id: categoryID)?.displayName ?? categoryID)」"
                case .reviewTemporary:
                    target = "检查是否保留"
                case .needsReview:
                    target = "需要你判断"
                }
                print("    \(item.file.displayName) → \(target)｜\(item.suggestion.rationale)")
            }

            // 3. 归档一张图片
            guard let imageItem = items.first(where: {
                $0.suggestion.kind.categoryID == ArchiveCategories.images.id
            }) else {
                print("[3] 没有可归档的图片项，跳过归档验证")
                return
            }

            let plan = OperationPlan(
                grantID: grant.id,
                action: .archive,
                targetCategoryID: ArchiveCategories.images.id,
                items: [
                    OperationItem(
                        fileID: imageItem.file.id,
                        sourceRelativePath: imageItem.file.relativePath,
                        targetRelativePath: "已归档/图片/\(imageItem.file.displayName)",
                        expectedVersion: imageItem.file.version
                    )
                ],
                status: .confirmed,
                createdAt: Date(),
                confirmedAt: Date()
            )

            let outcome: ExecutionOutcome
            do {
                outcome = try await executor.execute(plan: plan, grant: grant)
            } catch {
                print("[3] 归档失败：\(error)")
                return
            }
            let archivedPath = root.appendingPathComponent("已归档/图片/\(imageItem.file.displayName)")
            print("[3] 归档：\(outcome.plan.items.first?.status.rawValue ?? "nil")")
            print("    源已离开原位：\(!FileManager.default.fileExists(atPath: root.appendingPathComponent(imageItem.file.displayName).path))")
            print("    归档位置存在：\(FileManager.default.fileExists(atPath: archivedPath.path))")

            // 4. 记录
            let records = await repository.snapshot().records
            print("[4] 记录：\(records.count) 条")
            for record in records {
                print("    \(record.originalDisplayName) → \(record.resultingRelativePath ?? "nil")（\(record.status.rawValue)）")
            }

            // 5. 恢复
            let candidates = await restoreService.restoreCandidates()
            print("[5] 恢复候选：\(candidates.count) 项")
            guard let candidate = candidates.first, candidate.availability.isAvailable else {
                if case let .unavailable(reason) = candidates.first?.availability {
                    print("    不可恢复：\(reason)")
                } else {
                    print("    没有候选")
                }
                return
            }

            do {
                guard let restorePlan = try await restoreService.makeRestorePlan(
                    candidate: candidate,
                    grant: grant
                ) else {
                    print("    无法构造恢复计划")
                    return
                }
                let restoreOutcome = try await executor.execute(plan: restorePlan, grant: grant)
                print("    恢复结果：\(restoreOutcome.plan.items.first?.status.rawValue ?? "nil")")
                let backHome = root.appendingPathComponent(candidate.originalRelativePath)
                print("    文件回到原位：\(FileManager.default.fileExists(atPath: backHome.path))")
            } catch {
                print("    恢复失败：\(error)")
            }

            print("")
            print("=== 流程验证结束 ===")
        }
    }
}
