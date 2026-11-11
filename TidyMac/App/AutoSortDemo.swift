import Foundation
import AppKit

/// 自动整理的真实验证。
///
/// 在签名沙盒应用里用真实 AppModel + 真实 FSEvents 跑：
/// 造一批各种类型的文件 → 等自动整理 → 检查分类目录。
///
/// 运行：`TidyMac.app/Contents/MacOS/TidyMac --autosort-demo <目录>`
enum AutoSortDemo {

    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--autosort-demo"), index + 1 < args.count else {
            return false
        }
        let url = URL(fileURLWithPath: args[index + 1], isDirectory: true)

        guard FileManager.default.fileExists(atPath: url.path) else {
            print("[autosort-demo] 目录不存在")
            NSApp.terminate(nil)
            return true
        }
        let name = url.lastPathComponent.lowercased()
        let isSafe = url.path.hasPrefix(NSTemporaryDirectory())
            || name.contains("demo") || name.contains("test")
        guard isSafe else {
            print("[autosort-demo] 拒绝在真实个人目录上运行：\(url.path)")
            NSApp.terminate(nil)
            return true
        }

        Task.detached {
            await run(on: url)
            await MainActor.run { NSApp.terminate(nil) }
        }
        return true
    }

    private static func run(on root: URL) async {
        print("=== 自动整理真实验证 ===")
        print("目录：\(root.path)")
        print("")

        // 造各种类型的文件，修改时间设为 30 天前（表示已落定）。
        let samples: [(String, FileKind)] = [
            ("课程报告.pdf", .documents),
            ("成绩表.xlsx", .documents),
            ("笔记.md", .documents),
            ("截图.png", .images),
            ("照片.jpeg", .images),
            ("录屏.mp4", .media),
            ("语音.m4a", .media),
            ("安装包.dmg", .apps),
            ("工具.pkg", .apps),
            ("资料.zip", .archives),
            ("mystery.qqq999", .unsorted),
        ]

        let oldDate = Date().addingTimeInterval(-30 * 86_400)
        for (name, _) in samples {
            let fileURL = root.appendingPathComponent(name)
            try? "sample-\(name)".data(using: .utf8)?.write(to: fileURL)
            try? FileManager.default.setAttributes(
                [.modificationDate: oldDate],
                ofItemAtPath: fileURL.path
            )
        }
        print("[1] 已创建 \(samples.count) 个各种类型的文件（修改时间为 30 天前）")

        let repository = FileBackedRepository(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("autosort-\(UUID().uuidString).json")
        )

        struct LocalAccess: DirectoryAccessing {
            func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
                let u = URL(fileURLWithPath: grant.displayPath, isDirectory: true)
                guard FileManager.default.fileExists(atPath: u.path) else {
                    throw DirectoryAccessError.rootMissing
                }
                return GrantAccess(rootURL: u) {}
            }
        }

        var settings = AppSettings.default
        settings.autoSortEnabled = true

        let model = await MainActor.run {
            AppModel(
                repository: repository,
                access: LocalAccess(),
                thresholds: .default,
                classifier: UnavailableClassifier(),
                extractor: DocumentTextExtractor(),
                settingsStore: InMemorySettingsStore(settings),
                watcher: ManualDirectoryWatcher(),
                loginItems: NoopLoginItems(),
                notifications: SilentNotifications(),
                clock: SystemDateProvider()
            )
        }

        await model.authorize(url: root)
        print("[2] 开始扫描 + 自动整理…")
        await MainActor.run { model.startScan() }

        // 等扫描 + 自动整理完成。
        var waited = 0
        while waited < 15_000 {
            try? await Task.sleep(for: .milliseconds(200))
            waited += 200
            let scanning = await MainActor.run { model.isScanning }
            let summary = await MainActor.run { model.lastAutoSortSummary }
            if !scanning && summary != nil { break }
            if !scanning && waited > 3_000 { break }
        }

        let summary = await MainActor.run { model.lastAutoSortSummary }
        print("[3] 整理结果：\(summary?.movedCount ?? 0) 个文件已归位")
        if let byKind = summary?.byKind {
            for (kind, count) in byKind.sorted(by: { $0.key < $1.key }) {
                print("    \(kind)：\(count) 个")
            }
        }
        print("")

        // 检查实际文件系统。
        print("[4] 目录结构")
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(atPath: root.path).sorted() {
            for entry in entries where !entry.hasPrefix(".") {
                let entryURL = root.appendingPathComponent(entry)
                var isDir: ObjCBool = false
                _ = fm.fileExists(atPath: entryURL.path, isDirectory: &isDir)
                if isDir.boolValue {
                    let children = (try? fm.contentsOfDirectory(atPath: entryURL.path)) ?? []
                    print("    \(entry)/  (\(children.count) 个文件)")
                    for child in children.sorted() {
                        print("      · \(child)")
                    }
                } else {
                    print("    \(entry)   ← 留在顶层")
                }
            }
        }

        print("")
        print("[5] 结论")
        let topLevelFiles = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { name in
                var isDir: ObjCBool = false
                fm.fileExists(
                    atPath: root.appendingPathComponent(name).path,
                    isDirectory: &isDir
                )
                return !isDir.boolValue && !name.hasPrefix(".")
            }
        print("    顶层剩余文件：\(topLevelFiles.count) 个 \(topLevelFiles)")
        print("    认不出的文件应留在顶层：\(topLevelFiles.contains("mystery.qqq999") ? "是" : "否")")

        try? fm.removeItem(at: FileManager.default.temporaryDirectory
            .appendingPathComponent("autosort-\(UUID().uuidString).json"))
    }
}
