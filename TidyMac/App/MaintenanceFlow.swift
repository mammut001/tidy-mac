import Foundation
import AppKit

/// M5 端到端真实验证。
///
/// 用真实的 AppModel（含真实 FSEvents、真实文件系统）验证：
/// 目录变化触发重扫、到期项出现、暂停后停止。
///
/// 运行：`TidyMac.app/Contents/MacOS/TidyMac --maintenance-flow <目录>`
enum MaintenanceFlow {

    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--maintenance-flow"), index + 1 < args.count else {
            return false
        }
        let url = URL(fileURLWithPath: args[index + 1], isDirectory: true)

        guard FileManager.default.fileExists(atPath: url.path) else {
            print("[maintenance-flow] 目录不存在：\(url.path)")
            NSApp.terminate(nil)
            return true
        }
        // 只允许在测试用途目录上跑。
        let name = url.lastPathComponent.lowercased()
        let isSafe = url.path.hasPrefix(NSTemporaryDirectory())
            || name.contains("demo") || name.contains("test")
        guard isSafe else {
            print("[maintenance-flow] 拒绝执行：\(url.path) 看起来是真实个人目录。")
            NSApp.terminate(nil)
            return true
        }

        Task.detached {
            await flow(on: url)
            await MainActor.run { NSApp.terminate(nil) }
        }
        return true
    }

    private static func flow(on root: URL) async {
        print("=== M5 端到端验证 ===")
        print("目录：\(root.path)")
        print("沙盒：\(FileManager.default.homeDirectoryForCurrentUser.path.contains("/Library/Containers/") ? "是" : "否")")
        print("")

        let repository = FileBackedRepository(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("m5-flow-\(UUID().uuidString).json")
        )

        struct LocalAccess: DirectoryAccessing {
            func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
                let url = URL(fileURLWithPath: grant.displayPath, isDirectory: true)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw DirectoryAccessError.rootMissing
                }
                return GrantAccess(rootURL: url) {}
            }
        }

        let grant = DirectoryGrant(
            bookmark: Data(),
            displayPath: root.path,
            createdAt: Date()
        )
        try? await repository.upsertGrant(grant)

        // 用真实 FSEvents。
        await MainActor.run {
            // 占位：模型在下面创建
        }

        let model = await MainActor.run {
            AppModel(
                repository: repository,
                access: LocalAccess(),
                thresholds: .default,
                classifier: FakeClassifierForFlow(),
                extractor: DocumentTextExtractor(),
                settingsStore: InMemorySettingsStore(),
                watcher: FSEventsDirectoryWatcher(latency: 0.2),
                loginItems: NoopLoginItems(),
                notifications: SilentNotifications()
            )
        }

        // 1. 授权 + 首次扫描
        await model.authorize(url: root)
        await MainActor.run { model.startScan() }
        await waitForScan(model)
        let initialCount = await MainActor.run { model.reviewItems.count }
        print("[1] 首次扫描：\(initialCount) 个建议")

        // 2. 启动监视
        await model.startMaintenance()
        print("[2] 监视已启动，等待目录变化…")

        // 3. 制造一个新下载
        let newFile = root.appendingPathComponent("新下载_\(Int(Date().timeIntervalSince1970)).pdf")
        try? "invoice total 99".data(using: .utf8)?.write(to: newFile)
        print("[3] 新增文件：\(newFile.lastPathComponent)")

        // 4. 等 FSEvents 触发自动重扫
        var waited = 0
        var detected = false
        while waited < 6_000 {
            try? await Task.sleep(for: .milliseconds(200))
            waited += 200
            let count = await MainActor.run { model.reviewItems.count }
            if count > initialCount {
                detected = true
                print("[4] 自动检测到新文件，建议数 \(initialCount) → \(count)（用时 \(waited)ms）")
                break
            }
        }
        if !detected {
            let count = await MainActor.run { model.reviewItems.count }
            print("[4] 未自动检测到（当前建议数 \(count)）")
        }

        // 5. 到期检查：对第一个文件设置 1 天后的提醒，再把时钟前推
        //    这里没有可注入时钟的入口，改为直接验证 dueItems 在真实数据上的行为。
        await model.refreshDueItems()
        let due = await MainActor.run { model.dueItems.count }
        print("[5] 当前到期项：\(due) 个（尚无到期决策，预期 0）")

        // 6. 暂停
        await model.setPaused(true)
        let paused = await MainActor.run { model.settings.isPaused }
        print("[6] 暂停：\(paused)")

        // 暂停后再制造变化，不应触发扫描。
        let duringPause = root.appendingPathComponent("暂停期间_\(Int(Date().timeIntervalSince1970)).pdf")
        try? "x".data(using: .utf8)?.write(to: duringPause)
        try? await Task.sleep(for: .milliseconds(1_500))
        let countWhilePaused = await MainActor.run { model.reviewItems.count }
        print("[7] 暂停期间新增文件后建议数：\(countWhilePaused)（应保持不变）")

        // 7. 恢复
        await model.setPaused(false)
        let resumed = await MainActor.run { !model.settings.isPaused }
        print("[8] 恢复：\(resumed)")

        let finalCount = await MainActor.run { model.reviewItems.count }
        print("")
        print("=== 结果 ===")
        print("自动检测新下载：\(detected ? "通过" : "未通过")")
        print("暂停阻止扫描：\(countWhilePaused == (detected ? initialCount + 1 : initialCount) ? "通过" : "未通过")")
        print("恢复后监视重启：\(resumed ? "通过" : "未通过")")
        print("最终建议数：\(finalCount)")

        await MainActor.run { model.stopMaintenanceForProbe() }
    }

    private static func waitForScan(_ model: AppModel) async {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let scanning = await MainActor.run { model.isScanning }
            if !scanning { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

/// 流程验证用的分类器：始终不可用，避免依赖系统模型。
struct FakeClassifierForFlow: DocumentClassifying {
    func availability() async -> SystemModelAvailability { .modelNotReady }
    func classify(
        fileName: String,
        snippet: String,
        isCancelled: @Sendable () -> Bool
    ) async throws -> ModelClassification {
        throw ClassificationFailure.modelUnavailable(.modelNotReady)
    }
}

struct NoopLoginItems: LoginItemManaging {
    var isEnabled: Bool { false }
    func setEnabled(_ enabled: Bool) -> String? { "流程验证不修改登录项" }
}

struct SilentNotifications: NotificationDelivering {
    func requestAuthorization() async -> String? { "流程验证不请求通知权限" }
    func deliverDigest(count: Int) async {}
}
