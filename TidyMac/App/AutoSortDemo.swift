#if DEV_TOOLS
// 开发／验收探针：只在定义了 DEV_TOOLS 的构建（Debug）里编译，用户用的试用包不含这些代码。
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
        guard DevDriver.isSafeDemoTarget(url) else {
            print("[autosort-demo] 拒绝运行：\(url.path) 不在临时目录内")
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

        // [9] 重评估：模拟"安全箱类别上线前被误分类"的文件。
        // 这是真实发生过的场景：firefox-passwords-temporary.csv 曾经卡在「文档」里。
        print("")
        print("[9] 已有错误分类的纠正（重评估）")
        var reclassifyMismatches: [String] = []

        // 只纠正高置信度的敏感文件（私钥、证书、凭证、密码导出）。
        let misplaced: [(String, String)] = [
            ("误放-密码导出.csv", "文档"),
            ("误放-id_ed25519", "音视频"),
        ]
        // 靠文件名判断的证件材料，不拿来搬动已经归好类的文件：万一名字判错，用户会找不到它。
        let staysPutName = "误放-旧版护照.pdf"
        for (name, folder) in misplaced {
            let directory = root.appendingPathComponent(folder, isDirectory: true)
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let fileURL = directory.appendingPathComponent(name)
            try? "sample-\(name)".data(using: .utf8)?.write(to: fileURL)
            try? fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: fileURL.path)
        }
        do {
            let directory = root.appendingPathComponent("文档", isDirectory: true)
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let fileURL = directory.appendingPathComponent(staysPutName)
            try? "sample-\(staysPutName)".data(using: .utf8)?.write(to: fileURL)
            try? fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: fileURL.path)
        }
        print("    已把 \(misplaced.count) 个高置信度敏感文件放进错误目录（另有 1 个证件材料，应保持不动）")

        let reclassifyModel = await MainActor.run {
            AppModel(
                repository: InMemoryRepository(),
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
        await reclassifyModel.authorize(url: root)
        await MainActor.run { reclassifyModel.startScan() }

        // 等扫描 + 重评估完成。
        var waitedForReclass = 0
        while waitedForReclass < 20_000 {
            try? await Task.sleep(for: .milliseconds(300))
            waitedForReclass += 300
            let allMoved = misplaced.allSatisfy { name, _ in
                fm.fileExists(atPath: root.appendingPathComponent("安全箱/\(name)").path)
            }
            if allMoved { break }
        }

        for (name, folder) in misplaced {
            let inSafeBox = fm.fileExists(
                atPath: root.appendingPathComponent("安全箱/\(name)").path
            )
            let stillInOld = fm.fileExists(
                atPath: root.appendingPathComponent("\(folder)/\(name)").path
            )
            if !inSafeBox || stillInOld {
                reclassifyMismatches.append("\(name) 仍留在 \(folder)")
            }
            print("    \(inSafeBox && !stillInOld ? "√" : "×") \(name)（原在 \(folder)）→ 安全箱")
        }

        // 再跑一次，确认不会反复搬动。
        await MainActor.run { reclassifyModel.startScan() }
        try? await Task.sleep(for: .milliseconds(1_500))
        for (name, _) in misplaced {
            if !fm.fileExists(atPath: root.appendingPathComponent("安全箱/\(name)").path) {
                reclassifyMismatches.append("\(name) 第二次扫描后位置不稳定")
            }
        }
        print("    第二次扫描后位置稳定：\(reclassifyMismatches.isEmpty ? "是" : "否")")

        // 证件材料（靠文件名判断）必须原样留在「文档」里。
        let passportStayed = fm.fileExists(atPath: root.appendingPathComponent("文档/\(staysPutName)").path)
            && !fm.fileExists(atPath: root.appendingPathComponent("安全箱/\(staysPutName)").path)
        print("    \(passportStayed ? "√" : "×") \(staysPutName) 留在「文档」，没有被擅自搬走")
        if !passportStayed { reclassifyMismatches.append("\(staysPutName) 被擅自搬走") }

        print("")
        if mismatches.isEmpty, watchMismatches.isEmpty, reclassifyMismatches.isEmpty {
            print("    结果：通过 —— 所有样本都落在预期目录，安全箱已生效；目录监视可独立触发整理；已有错误分类可被纠正")
        } else {
            print("    结果：未通过")
            for mismatch in mismatches { print("      · \(mismatch)") }
            for mismatch in watchMismatches { print("      · \(mismatch)") }
            for mismatch in reclassifyMismatches { print("      · [重评估] \(mismatch)") }
        }

        try? fm.removeItem(at: repositoryFileURL)
    }
}

#endif
