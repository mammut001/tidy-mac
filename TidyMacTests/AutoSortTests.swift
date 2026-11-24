import Foundation
import Testing
@testable import TidyMac

@Suite("自动分类判断")
struct AutoSorterTests {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeFile(
        name: String,
        grantID: UUID,
        firstSeenAt: Date,
        id: UUID = UUID(),
        seed: UInt64 = 1,
        modifiedAt: Date? = nil
    ) -> FileRecord {
        let version = FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: seed),
            size: 100,
            // 默认按"30 天前修改"，表示文件已经落定。
            modifiedAt: modifiedAt ?? start.addingTimeInterval(-30 * 86_400),
            statusChangedAt: start
        )
        return FileRecord(
            id: id,
            grantID: grantID,
            relativePath: name,
            displayName: name,
            version: version,
            contentTypeIdentifier: nil,
            byteCount: 100,
            firstSeenAt: firstSeenAt,
            lastSeenAt: start,
            archivedRelativePath: nil,
            isPresentAtSource: true
        )
    }

    // MARK: 扩展名判定

    @Test("常见类型判定正确")
    func kindDetection() {
        #expect(FileKindClassifier.kind(forFileName: "a.pdf") == .documents)
        #expect(FileKindClassifier.kind(forFileName: "a.docx") == .documents)
        #expect(FileKindClassifier.kind(forFileName: "a.xlsx") == .documents)
        #expect(FileKindClassifier.kind(forFileName: "a.md") == .documents)

        #expect(FileKindClassifier.kind(forFileName: "a.dmg") == .apps)
        #expect(FileKindClassifier.kind(forFileName: "a.pkg") == .apps)

        #expect(FileKindClassifier.kind(forFileName: "a.png") == .images)
        #expect(FileKindClassifier.kind(forFileName: "a.heic") == .images)

        #expect(FileKindClassifier.kind(forFileName: "a.mp4") == .media)
        #expect(FileKindClassifier.kind(forFileName: "a.mp3") == .media)

        #expect(FileKindClassifier.kind(forFileName: "a.zip") == .archives)
        #expect(FileKindClassifier.kind(forFileName: "a.tar") == .archives)

        // 大写照常识别
        #expect(FileKindClassifier.kind(forFileName: "A.PDF") == .documents)
        #expect(FileKindClassifier.kind(forFileName: "A.DMG") == .apps)
    }

    @Test("认不出的类型不被猜测")
    func unknownIsUnsorted() {
        #expect(FileKindClassifier.kind(forFileName: "noext") == .unsorted)
        #expect(FileKindClassifier.kind(forFileName: "weird.xyz123") == .unsorted)
        #expect(FileKindClassifier.kind(forFileName: ".hidden") == .unsorted)
    }

    @Test("dmg 归入软件而非压缩包")
    func dmgIsApp() {
        // 用户直觉：dmg 是"一个软件"，不是"一个压缩包"。
        #expect(FileKindClassifier.kind(forFileName: "TencentMeeting.dmg") == .apps)
    }

    // MARK: 只移动确定项

    @Test("过了缓冲期的确定文件会被移动")
    func oldKnownFileMoves() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let file = makeFile(
            name: "report.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400)
        )

        let decisions = sorter.evaluate(
            files: [file],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )

        #expect(decisions.count == 1)
        #expect(decisions[0].shouldMove)
        #expect(decisions[0].kind == .documents)
    }

    @Test("刚下载的文件不立即移动")
    func freshFileStaysPut() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        // 10 分钟前修改并发现，未过默认的 60 分钟等待。
        let file = makeFile(
            name: "just-downloaded.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-600),
            modifiedAt: start.addingTimeInterval(-600)
        )

        let decisions = sorter.evaluate(
            files: [file],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )

        #expect(!decisions[0].shouldMove)
        #expect(decisions[0].reason.contains("刚下载"))
    }

    @Test("认不出的文件留在原地")
    func unknownFileStaysPut() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let file = makeFile(
            name: "mystery.xyz123",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400)
        )

        let decisions = sorter.evaluate(
            files: [file],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )

        #expect(!decisions[0].shouldMove)
        #expect(decisions[0].kind == .unsorted)
        #expect(decisions[0].reason.contains("等你判断"))
    }

    // MARK: 安全箱

    @Test("私钥与证件类文件名改判到安全箱，并给出具体依据")
    func sensitiveNamesRouteToSafeBox() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let names = [
            "id_rsa",
            "服务器证书.pem",
            "签证材料.pdf",
            "护照扫描.pdf",
            "行程单.pdf",
            "firefox-passwords-temporary.csv",
        ]

        for name in names {
            let file = makeFile(
                name: name,
                grantID: grantID,
                firstSeenAt: start.addingTimeInterval(-10 * 86_400)
            )
            let decisions = sorter.evaluate(
                files: [file],
                decisions: [],
                preferenceRules: [],
                autoSortEnabled: true
            )
            #expect(decisions[0].kind == .safeBox, "\(name) 应归入安全箱")
            #expect(decisions[0].shouldMove, "\(name) 应可自动移动")
            #expect(decisions[0].reason.contains("安全箱"), "\(name) 的依据应说明去向")
        }
    }

    @Test("普通文档不会被误判进安全箱")
    func ordinaryDocumentsAreNotSensitive() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let names = ["课程报告.pdf", "成绩表.xlsx", "笔记.md", "截图.png", "资料.zip"]

        for name in names {
            let file = makeFile(
                name: name,
                grantID: grantID,
                firstSeenAt: start.addingTimeInterval(-10 * 86_400)
            )
            let decisions = sorter.evaluate(
                files: [file],
                decisions: [],
                preferenceRules: [],
                autoSortEnabled: true
            )
            #expect(decisions[0].kind != .safeBox, "\(name) 不应归入安全箱")
        }
    }

    @Test("安全箱目录名参与扫描跳过集合")
    func safeBoxDirectoryIsSkipped() {
        #expect(FileKindClassifier.allDirectoryNames.contains("安全箱"))
        #expect(FileKind.safeBox.isAutoMovable)
        #expect(FileKind.safeBox.directoryName == "安全箱")
    }

    @Test("用户保留过的文件不会被自动移动")
    func userDecisionWins() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let file = makeFile(
            name: "keep-me.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400)
        )

        let decision = UserDecision(
            fileID: file.id,
            fileVersion: file.version,
            kind: .keep,
            expiresAt: start.addingTimeInterval(7 * 86_400),
            createdAt: start
        )

        let results = sorter.evaluate(
            files: [file],
            decisions: [decision],
            preferenceRules: [],
            autoSortEnabled: true
        )

        #expect(!results[0].shouldMove)
        #expect(results[0].reason.contains("保留"))
    }

    @Test("忽略过的文件不会被自动移动")
    func ignoredFileStaysPut() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let file = makeFile(
            name: "ignored.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400)
        )

        let decision = UserDecision(
            fileID: file.id,
            fileVersion: file.version,
            kind: .ignore,
            expiresAt: nil,
            createdAt: start
        )

        let results = sorter.evaluate(
            files: [file],
            decisions: [decision],
            preferenceRules: [],
            autoSortEnabled: true
        )

        #expect(!results[0].shouldMove)
    }

    @Test("自动整理关闭时不移动任何文件")
    func disabledMovesNothing() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let file = makeFile(
            name: "a.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400)
        )

        let results = sorter.evaluate(
            files: [file],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: false
        )

        #expect(!results[0].shouldMove)
        #expect(results[0].reason.contains("已关闭"))
    }

    @Test("用户偏好规则优先于扩展名判断")
    func preferenceOverridesExtension() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let file = makeFile(
            name: "design.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400)
        )

        // 用户指定 .pdf 归入图片（虽然不常见，但用户说了算）。
        let rule = PreferenceRule(
            condition: .fileExtension("pdf"),
            targetCategoryID: FileKind.images.categoryID,
            createdAt: start
        )

        let results = sorter.evaluate(
            files: [file],
            decisions: [],
            preferenceRules: [rule],
            autoSortEnabled: true
        )

        #expect(results[0].shouldMove)
        #expect(results[0].kind == .images)
    }

    @Test("已在分类目录中的文件不重复处理")
    func alreadySortedStaysPut() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let file = makeFile(
            name: "文档/a.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400)
        )

        let results = sorter.evaluate(
            files: [file],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )

        // 带目录的路径不能走"按名拼接目标"这条路径，
        // 否则会生成「文档/文档/a.pdf」。已归档文件由重评估入口单独处理。
        #expect(!results[0].shouldMove)
        #expect(results[0].reason == "已在分类目录中")
    }

    @Test("已归档文件的纠正由独立入口负责，不从 evaluate 混进来")
    func filedFileGoesThroughReclassificationEntry() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)

        let filed = FiledFile(
            fileID: UUID(),
            relativePath: "文档/firefox-passwords-temporary.csv",
            displayName: "firefox-passwords-temporary.csv",
            currentKind: .documents,
            version: FileVersion(
                identity: FileIdentity(deviceID: 1, fileID: 1),
                size: 100,
                modifiedAt: start.addingTimeInterval(-30 * 86_400),
                statusChangedAt: start
            )
        )

        // 重评估入口认得出它是敏感文件、放错了目录。
        let decision = sorter.reclassification(for: filed, preferenceRules: [])
        #expect(decision?.kind == .safeBox)
        #expect(decision?.shouldMove == true)
    }
}

@MainActor
@Suite("自动整理端到端")
struct AutoSortIntegrationTests {

    private func makeModel(
        in directory: TestDirectory,
        settings: AppSettings,
        clock: any DateProviding = SystemDateProvider()
    ) -> AppModel {
        AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            clock: clock
        )
    }

    /// 等到启动完成、所有扫描（含扫描后的自动整理）都结束。
    /// 不再靠「观察到 isScanning 变 true」：扫描很快时轮询根本看不到它，会白等到超时。
    private func waitForScan(_ model: AppModel, timeout: TimeInterval = 10) async throws {
        await model.waitUntilIdle(timeout: timeout)
    }

    @Test("开启自动整理后，旧文件按类型移入分类目录")
    func filesAreSortedIntoFolders() async throws {
        let directory = try TestDirectory(name: "autosort-\(UUID().uuidString)")
        defer { directory.cleanup() }

        // 造 30 天前的文件，确保过了缓冲期。
        try directory.writeFile("report.pdf", daysAgo: 30)
        try directory.writeFile("photo.png", daysAgo: 30)
        try directory.writeFile("installer.dmg", daysAgo: 30)
        try directory.writeFile("clip.mp4", daysAgo: 30)
        try directory.writeFile("bundle.zip", daysAgo: 30)
        try directory.writeFile("mystery.xyz123", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        // 等自动整理完成
        try await Task.sleep(for: .milliseconds(600))

        #expect(directory.exists("文档/report.pdf"))
        #expect(directory.exists("图片/photo.png"))
        #expect(directory.exists("软件/installer.dmg"))
        #expect(directory.exists("音视频/clip.mp4"))
        #expect(directory.exists("压缩包/bundle.zip"))

        // 认不出的仍在顶层。
        #expect(directory.exists("mystery.xyz123"))

        // 原位置已空。
        #expect(!directory.exists("report.pdf"))
        #expect(!directory.exists("photo.png"))

        // 有操作记录可撤销。
        #expect(model.records.count >= 5)
    }

    @Test("自动整理关闭时文件保持在顶层")
    func disabledKeepsFilesInPlace() async throws {
        let directory = try TestDirectory(name: "nosort-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = false

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        try await Task.sleep(for: .milliseconds(400))

        #expect(directory.exists("report.pdf"))
        #expect(!directory.exists("文档"))
    }

    @Test("刚下载的文件不被立即移动")
    func freshFilesAreNotMoved() async throws {
        let directory = try TestDirectory(name: "fresh-\(UUID().uuidString)")
        defer { directory.cleanup() }
        // 刚创建，firstSeenAt 是现在。
        try directory.writeFile("brand-new.pdf", daysAgo: 0)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        try await Task.sleep(for: .milliseconds(400))

        #expect(directory.exists("brand-new.pdf"))
        #expect(!directory.exists("文档"))
    }

    @Test("暂停时不自动移动")
    func pausedDoesNotSort() async throws {
        let directory = try TestDirectory(name: "paused-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("old.pdf", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.isPaused = true

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        try await Task.sleep(for: .milliseconds(400))

        #expect(directory.exists("old.pdf"))
        #expect(!directory.exists("文档"))
    }

    @Test("分类目录不被当成待整理文件")
    func sortFoldersAreSkipped() async throws {
        let directory = try TestDirectory(name: "skipdirs-\(UUID().uuidString)")
        defer { directory.cleanup() }

        // 预先存在分类目录（模拟已整理过）。
        try FileManager.default.createDirectory(
            at: directory.url("文档"),
            withIntermediateDirectories: true
        )
        try directory.writeFile("文档/already.pdf", daysAgo: 30)
        try directory.writeFile("new.pdf", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        try await Task.sleep(for: .milliseconds(500))

        // 扫描不应把「文档」目录本身列为待处理项。
        #expect(!model.reviewItems.contains { $0.file.displayName == "文档" })
        // 新文件被移入，已有文件原地不动。
        #expect(directory.exists("文档/new.pdf"))
        #expect(directory.exists("文档/already.pdf"))
    }

    @Test("目标同名时不覆盖，新文件加后缀归位，两份内容都在")
    func nameConflictDoesNotOverwrite() async throws {
        let directory = try TestDirectory(name: "conflict-\(UUID().uuidString)")
        defer { directory.cleanup() }

        // 文档目录里已有一份同名但内容不同的文件。
        try FileManager.default.createDirectory(
            at: directory.url("文档"),
            withIntermediateDirectories: true
        )
        try "existing".data(using: .utf8)?.write(to: directory.url("文档/report.pdf"))
        try directory.writeFile("report.pdf", contents: "new-content", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        try await Task.sleep(for: .milliseconds(500))

        // 已有文件内容不被覆盖。
        #expect(directory.contents(of: "文档/report.pdf") == "existing")
        // 新文件不再因为重名永远卡在顶层：加「 (2)」后归位，两份内容都在。
        #expect(!directory.exists("report.pdf"))
        #expect(directory.contents(of: "文档/report (2).pdf") == "new-content")
    }

    @Test("敏感文件被移入安全箱目录")
    func sensitiveFilesLandInSafeBox() async throws {
        let directory = try TestDirectory(name: "safebox-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try directory.writeFile("id_rsa", daysAgo: 30)
        try directory.writeFile("签证材料.pdf", daysAgo: 30)
        try directory.writeFile("护照扫描.pdf", daysAgo: 30)
        try directory.writeFile("课程报告.pdf", daysAgo: 30)
        try directory.writeFile("截图.png", daysAgo: 30)
        try directory.writeFile("mystery.qqq999", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        try await Task.sleep(for: .milliseconds(600))

        #expect(directory.exists("安全箱/id_rsa"))
        #expect(directory.exists("安全箱/签证材料.pdf"))
        #expect(directory.exists("安全箱/护照扫描.pdf"))
        #expect(directory.exists("文档/课程报告.pdf"))
        #expect(directory.exists("图片/截图.png"))
        // 认不出的仍留在顶层。
        #expect(directory.exists("mystery.qqq999"))

        // 原位置已空。
        #expect(!directory.exists("id_rsa"))
        #expect(!directory.exists("签证材料.pdf"))

        // 整理结果里应能看到安全箱这一类。
        #expect(model.lastAutoSortSummary?.byKind["安全箱"] == 3)
    }

    @Test("安全箱目录不会被当成待整理文件夹")
    func safeBoxDirectoryIsSkippedDuringScan() async throws {
        let directory = try TestDirectory(name: "safebox-skip-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try FileManager.default.createDirectory(
            at: directory.url("安全箱"),
            withIntermediateDirectories: true
        )
        try directory.writeFile("安全箱/already-id_rsa", daysAgo: 30)
        try directory.writeFile("report.pdf", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        try await Task.sleep(for: .milliseconds(500))

        #expect(!model.reviewItems.contains { $0.file.displayName == "安全箱" })
        #expect(directory.exists("安全箱/already-id_rsa"))
        #expect(directory.exists("文档/report.pdf"))
    }
}
