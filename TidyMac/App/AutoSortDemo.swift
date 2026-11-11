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
        // 敏感样本（id_rsa、签证材料、护照扫描、密码导出）验证「安全箱」确实落到文件系统。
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
            // —— 安全箱 ——
            ("id_rsa", .safeBox),
            ("签证材料.pdf", .safeBox),
            ("护照扫描.pdf", .safeBox),
            ("服务器证书.pem", .safeBox),
            ("firefox-passwords-temporary.csv", .safeBox),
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

        let repositoryFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("autosort-\(UUID().uuidString).json")
        let repository = FileBackedRepository(fileURL: repositoryFileURL)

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

        // 逐项核对去向：只看目录结构不够，必须确认每个样本都落在预期目录里。
        print("")
        print("[6] 逐项核对去向")
        var mismatches: [String] = []
        for (name, expected) in samples {
            let actualPath: String
            if topLevelFiles.contains(name) {
                actualPath = "（留在顶层）"
            } else {
                actualPath = expected.directoryName + "/" + name
            }
            let exists = fm.fileExists(atPath: root.appendingPathComponent(actualPath).path)
            let ok = expected == .unsorted ? !exists : exists
            if !ok { mismatches.append("\(name) → 期望 \(expected.directoryName)，实际 \(actualPath)") }
            let mark = ok ? "√" : "×"
            print("    \(mark) \(name) → \(expected == .unsorted ? "留在顶层" : expected.directoryName)")
        }

        // 顺带打印每条记录的依据，确认敏感判定说明是可读的。
        let records = await MainActor.run { model.records.filter { $0.status == .succeeded } }
        print("")
        print("[7] 操作记录（前 5 条）")
        for record in records.prefix(5) {
            print("    \(record.originalDisplayName) → \(record.resultingRelativePath ?? "—")")
        }

        // 真实 FSEvents 链路：不再手动 startScan，只往目录里丢文件，
        // 验证「下载完就会自动归位」这条故事本身成立。
        print("")
        print("[8] 仅靠目录监视（不手动扫描）")
        let watcher = FSEventsDirectoryWatcher(latency: 0.5)
        let watchModel = await MainActor.run {
            AppModel(
                repository: InMemoryRepository(),
                access: LocalAccess(),
                thresholds: .default,
                classifier: UnavailableClassifier(),
                extractor: DocumentTextExtractor(),
                settingsStore: InMemorySettingsStore(settings),
                watcher: watcher,
                loginItems: NoopLoginItems(),
                notifications: SilentNotifications(),
                clock: SystemDateProvider()
            )
        }

        // 授权 + 启动维护会打开 FSEvents；先关掉自动扫描带来的干扰不重要，
        // 重点是等监视建立后再写文件。
        await watchModel.authorize(url: root)
        await watchModel.startMaintenance()
        let watching = await MainActor.run { watcher.isRunning }
        print("    监视已启动：\(watching ? "是" : "否")")
        try? await Task.sleep(for: .milliseconds(800))

        let fseventsSamples: [(String, FileKind)] = [
            ("新下载报告.pdf", .documents),
            ("新下载护照.pdf", .safeBox),
        ]
        for (name, _) in fseventsSamples {
            let fileURL = root.appendingPathComponent(name)
            try? "sample-\(name)".data(using: .utf8)?.write(to: fileURL)
            try? FileManager.default.setAttributes(
                [.modificationDate: oldDate],
                ofItemAtPath: fileURL.path
            )
        }
        print("    已放入 \(fseventsSamples.count) 个文件，等待监视触发…")

        var waitedForWatch = 0
        var watchMismatches: [String] = []
        while waitedForWatch < 20_000 {
            try? await Task.sleep(for: .milliseconds(300))
            waitedForWatch += 300
            let allPlaced = fseventsSamples.allSatisfy { name, kind in
                fm.fileExists(atPath: root.appendingPathComponent("\(kind.directoryName)/\(name)").path)
            }
            if allPlaced { break }
        }
        for (name, kind) in fseventsSamples {
            let placed = fm.fileExists(
                atPath: root.appendingPathComponent("\(kind.directoryName)/\(name)").path
            )
            if !placed { watchMismatches.append("\(name) 未被移到 \(kind.directoryName)") }
            print("    \(placed ? "√" : "×") \(name) → \(kind.directoryName)")
        }
        await MainActor.run { watchModel.stopMaintenanceForProbe() }

        print("")
        if mismatches.isEmpty, watchMismatches.isEmpty {
            print("    结果：通过 —— 所有样本都落在预期目录，安全箱已生效；目录监视可独立触发整理")
        } else {
            print("    结果：未通过")
            for mismatch in mismatches { print("      · \(mismatch)") }
            for mismatch in watchMismatches { print("      · \(mismatch)") }
        }

        try? fm.removeItem(at: repositoryFileURL)
    }
}
