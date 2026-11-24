#if DEV_TOOLS
// 开发／验收探针：只在定义了 DEV_TOOLS 的构建（Debug）里编译，用户用的试用包不含这些代码。
import Foundation
import AppKit

/// M5 真实运行验证。
///
/// FSEvents 与登录项都是系统 API，单元测试里的 fake 不能证明它们真的工作。
/// 这里在签名沙盒应用里真实触发目录变化，确认监视器收到事件。
///
/// 运行：`TidyMac.app/Contents/MacOS/TidyMac --maintenance-probe`
enum MaintenanceProbe {

    static func run() {
        print("=== M5 持续维护真实验证 ===")
        print("时间：\(ISO8601DateFormatter().string(from: Date()))")
        print("沙盒：\(FileManager.default.homeDirectoryForCurrentUser.path.contains("/Library/Containers/") ? "是" : "否")")
        print("")

        Task.detached {
            await probe()
            await MainActor.run { NSApp.terminate(nil) }
        }
    }

    private static func probe() async {
        // 用容器内目录，确保沙盒允许写入。
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-probe-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        print("[1] 监视目录：\(root.path)")

        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [WatchEvent] = []
            func append(_ event: WatchEvent) { lock.withLock { events.append(event) } }
            var all: [WatchEvent] { lock.withLock { events } }
        }
        let collector = Collector()

        let watcher = FSEventsDirectoryWatcher(latency: 0.15)
        watcher.start(root: root) { event in
            collector.append(event)
        }

        // FSEvents 需要 run loop 存活才能投递事件。
        print("[2] 监视器已启动：\(watcher.isRunning)")
        guard watcher.isRunning else {
            print("    结果：未启动，跳过后续验证")
            return
        }

        // 真实制造文件变化。
        print("[3] 制造目录变化")
        try? "probe".data(using: .utf8)?.write(to: root.appendingPathComponent("a.txt"))
        try? await Task.sleep(for: .milliseconds(300))

        let archiveDir = root.appendingPathComponent("\(ArchiveCategories.archiveRootName)/票据", isDirectory: true)
        try? FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try? "archived".data(using: .utf8)?.write(to: archiveDir.appendingPathComponent("b.txt"))
        try? await Task.sleep(for: .milliseconds(300))

        // 等待事件投递。
        // 监视器已改用 FSEventStreamSetDispatchQueue，事件投递不依赖主 run loop，
        // 因此这里只需异步等待即可。
        var waited = 0
        while collector.all.isEmpty, waited < 5_000 {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 100
        }

        let events = collector.all
        print("[4] 收到事件：\(events.count) 个")
        for event in events.prefix(5) {
            print("    变化 \(event.changedPaths.count) 条，"
                + "需补扫：\(event.requiresFullRescan)，"
                + "仅归档目录：\(event.isOwnArchiveChange)")
            for path in event.changedPaths.prefix(3) {
                print("      · \(path)")
            }
        }

        let sawOwnArchive = events.contains { $0.isOwnArchiveChange }
        let sawTopLevel = events.contains { !$0.isOwnArchiveChange && !$0.changedPaths.isEmpty }

        watcher.stop()
        print("[5] 监视器已停止：\(!watcher.isRunning)")

        print("")
        print("[6] 结果")
        print("    能收到事件：\(events.isEmpty ? "否" : "是")")
        print("    能识别顶层变化：\(sawTopLevel ? "是" : "否")")
        print("    能识别自己的归档变化：\(sawOwnArchive ? "是" : "否")")

        if events.isEmpty {
            print("    结论：未通过 —— FSEvents 未投递事件，目录监视不可用")
        } else if sawOwnArchive {
            print("    结论：通过 —— 事件可投递，且能区分自身归档操作")
        } else {
            print("    结论：部分通过 —— 能收到事件，但未观测到归档目录判定")
        }

        // 登录项状态（只读，不修改用户设置）
        print("")
        let loginItems = SystemLoginItemManager()
        print("[7] 登录项当前状态：\(loginItems.isEnabled ? "已启用" : "未启用")")
        print("    说明：这里只读取，不替用户注册登录项")
    }
}

#endif
