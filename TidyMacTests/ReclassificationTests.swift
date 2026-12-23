import Foundation
import Testing
@testable import TidyMac

@Suite("已归档文件的重评估")
struct ReclassificationTests {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeVersion(seed: UInt64 = 1, modifiedAt: Date? = nil) -> FileVersion {
        FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: seed),
            size: 100,
            modifiedAt: modifiedAt ?? start.addingTimeInterval(-30 * 86_400),
            statusChangedAt: start
        )
    }

    private func makeFiled(
        name: String,
        currentKind: FileKind,
        seed: UInt64 = 1
    ) -> FiledFile {
        FiledFile(
            fileID: UUID(),
            relativePath: "\(currentKind.directoryName)/\(name)",
            displayName: name,
            currentKind: currentKind,
            version: makeVersion(seed: seed)
        )
    }

    // MARK: 核心场景：旧版本误分类能被纠正

    @Test("明文密码导出卡在「文档」时会被改判到安全箱")
    func misplacedPasswordExportIsCorrected() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)

        // 模拟真实情况：安全箱类别上线前，这个文件被归进了「文档」。
        let filed = makeFiled(name: "firefox-passwords-temporary.csv", currentKind: .documents)

        let decision = sorter.reclassification(for: filed, preferenceRules: [])

        #expect(decision != nil)
        #expect(decision?.kind == .safeBox)
        #expect(decision?.shouldMove == true)
        // 依据里要说明是从哪个目录移出，用户才知道为什么被搬动。
        #expect(decision?.reason.contains("文档") == true)
    }

    @Test("私钥卡在「文档」时会被改判到安全箱")
    func misplacedPrivateKeyIsCorrected() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        let filed = makeFiled(name: "id_rsa", currentKind: .documents)

        let decision = sorter.reclassification(for: filed, preferenceRules: [])

        #expect(decision?.kind == .safeBox)
    }

    @Test("靠文件名判断的证件材料，不拿来搬动已经归好类的文件")
    func identityDocumentByNameIsNotMovedOutOfFiledFolder() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        let filed = makeFiled(name: "加拿大签证材料.pdf", currentKind: .documents)

        // 新文件入库时这类名字会进安全箱；但已经在「文档」里的，万一名字判错，
        // 用户会找不到它，所以重评估只采信高置信度信号（私钥、证书、密码导出）。
        #expect(sorter.reclassification(for: filed, preferenceRules: []) == nil)
    }

    @Test("普通 txt／xlsx 和 .gpg／.pgp 已归档后不会被重评估拉进安全箱")
    func looseCredentialNamesAndGpgAreNotReclassifiedOutOfFiledFolders() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        for (name, folder) in [
            ("The Secrets of Success.txt", FileKind.documents),
            ("forgot_password_test_cases.xlsx", FileKind.documents),
            ("密码子优化.xlsx", FileKind.documents),
            ("docker.gpg", FileKind.documents),
            ("backup.tar.gz.gpg", FileKind.archives),
            ("archive.pgp", FileKind.documents),
        ] {
            let filed = makeFiled(name: name, currentKind: folder)
            #expect(sorter.reclassification(for: filed, preferenceRules: []) == nil, "\(name) 不该被从 \(folder.directoryName) 移出")
        }
    }

    @Test("高置信度的敏感文件卡在「文档」时仍会被改判到安全箱")
    func misplacedHighConfidenceFileIsCorrected() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        for name in ["server.pem", "chrome-passwords.csv", "id_ed25519"] {
            let decision = sorter.reclassification(
                for: makeFiled(name: name, currentKind: .documents),
                preferenceRules: []
            )
            #expect(decision?.kind == .safeBox, "\(name) 应当被改判到安全箱")
        }
    }

    // MARK: 不重复搬动

    @Test("已经在安全箱的文件不再移动")
    func alreadyInSafeBoxIsLeftAlone() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        let filed = makeFiled(name: "id_rsa", currentKind: .safeBox)

        #expect(sorter.reclassification(for: filed, preferenceRules: []) == nil)
    }

    @Test("普通文档在「文档」目录不会被搬动")
    func ordinaryDocumentStaysPut() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        let filed = makeFiled(name: "课程报告.pdf", currentKind: .documents)

        #expect(sorter.reclassification(for: filed, preferenceRules: []) == nil)
    }

    @Test("用户手动把 pdf 放进图片目录时不被擅自搬回")
    func manualPlacementIsRespected() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        // pdf 按扩展名应属文档，但用户可能有意放在图片里（例如截图导出的 pdf）。
        let filed = makeFiled(name: "截图.pdf", currentKind: .images)

        // 只纠正敏感文件，其余尊重现状。
        #expect(sorter.reclassification(for: filed, preferenceRules: []) == nil)
    }

    @Test("认不出类型的已归档文件不会被搬动")
    func unsortedIsNeverMoved() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        // 在图片目录里的奇怪扩展名：既不是敏感，也认不出。
        let filed = makeFiled(name: "mystery.qqq999", currentKind: .images)

        #expect(sorter.reclassification(for: filed, preferenceRules: []) == nil)
    }

    // MARK: 用户偏好优先

    @Test("用户明确指定某扩展名归某类时，重评估不去改它")
    func preferenceRuleWinsOverReclassification() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        // 用户规定 .csv 归「文档」，即使文件名像密码导出也应尊重。
        let rule = PreferenceRule(
            condition: .fileExtension("csv"),
            targetCategoryID: FileKind.documents.categoryID,
            createdAt: start
        )
        let filed = makeFiled(name: "firefox-passwords-temporary.csv", currentKind: .documents)

        // 偏好把它解析成文档，与当前位置一致 → 不动。
        #expect(sorter.reclassification(for: filed, preferenceRules: [rule]) == nil)
    }
}

// MARK: - 端到端

@MainActor
@Suite("重评估端到端")
struct ReclassificationIntegrationTests {

    private func makeModel(
        in directory: TestDirectory,
        settings: AppSettings,
        clock: any DateProviding = SystemDateProvider(),
        mutator: any FileSystemMutating = POSIXFileSystemMutator()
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
            clock: clock,
            mutator: mutator
        )
    }

    /// 等待扫描与重评估完成。
    ///
    /// 注意不能只等"isScanning 先变 true 再变 false"：启动流程可能已经
    /// 完成过一轮扫描，此时再等就只会空等到超时（表现为每个用例固定 15 秒）。
    /// 改成"等到扫描静止"：不再扫描即可认为这一轮结束。
    private func waitForScan(_ model: AppModel, timeout: TimeInterval = 15) async throws {
        await requireIdle(model, timeout: timeout)
        model.startScan()
        // 「空闲」包含扫描后的自动整理与重评估，不需要再靠固定睡眠等它落盘。
        // 暂停状态下 startScan 不会启动任何扫描，此时直接就是空闲。
        await requireIdle(model, timeout: timeout)
    }

    @Test("误放在「文档」的密码导出会被搬到安全箱")
    func misplacedFileIsMovedToSafeBox() async throws {
        let directory = try TestDirectory(name: "reclass-\(UUID().uuidString)")
        defer { directory.cleanup() }

        // 预先存在「文档」目录，里面放一份密码导出（模拟旧版本的错误分类）。
        try FileManager.default.createDirectory(
            at: directory.url("文档"),
            withIntermediateDirectories: true
        )
        let passwordFile = directory.url("文档/firefox-passwords-temporary.csv")
        try "\"url\",\"username\",\"password\"\n\"https://a\",\"me\",\"pw\""
            .data(using: .utf8)?
            .write(to: passwordFile)
        // 修改时间设为 30 天前，确保不被缓冲期挡住。
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30 * 86_400)],
            ofItemAtPath: passwordFile.path
        )

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.waitUntilIdle()
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle()

        // 关键断言：文件被搬到安全箱，原位置已空。
        #expect(directory.exists("安全箱/firefox-passwords-temporary.csv"))
        #expect(!directory.exists("文档/firefox-passwords-temporary.csv"))
        #expect(model.executionProgress.done == 1)
        #expect(model.executionProgress.total == 1)
    }

    @Test("纠正失败后，记录里立刻能看到失败，且「刚刚搬去了哪」没有变化")
    func failedReclassificationRefreshesRecordsWithoutPublishingMoves() async throws {
        let directory = try TestDirectory(name: "reclassfail-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try FileManager.default.createDirectory(
            at: directory.url("文档"),
            withIntermediateDirectories: true
        )
        let passwordFile = directory.url("文档/firefox-passwords-temporary.csv")
        try "\"url\",\"username\",\"password\"\n\"https://a\",\"me\",\"pw\""
            .data(using: .utf8)?
            .write(to: passwordFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30 * 86_400)],
            ofItemAtPath: passwordFile.path
        )

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let mutator = FlakyMutator()
        mutator.failAtCall = 1
        let model = makeModel(in: directory, settings: settings, mutator: mutator)
        var moveCallbacks = 0
        model.onMovesCompleted = { _ in moveCallbacks += 1 }
        await model.waitUntilIdle()
        await model.authorize(url: directory.root)
        let previousBatch = model.lastMoveBatch
        model.startScan()
        await model.waitUntilIdle()

        #expect(mutator.moveCount == 1)
        #expect(directory.exists("文档/firefox-passwords-temporary.csv"))
        #expect(!directory.exists("安全箱/firefox-passwords-temporary.csv"))
        #expect(model.records.contains {
            $0.originalRelativePath == "文档/firefox-passwords-temporary.csv" && $0.status == .failed
        })
        #expect(model.lastMoveBatch == previousBatch)
        #expect(moveCallbacks == 0)
    }

    @Test("已在正确目录的文件不会被反复搬动")
    func correctlyFiledFileIsStable() async throws {
        let directory = try TestDirectory(name: "stable-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try FileManager.default.createDirectory(
            at: directory.url("安全箱"),
            withIntermediateDirectories: true
        )
        let keyFile = directory.url("安全箱/id_rsa")
        try "private".data(using: .utf8)?.write(to: keyFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30 * 86_400)],
            ofItemAtPath: keyFile.path
        )

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        // 再扫一次，确认没有来回搬动。
        model.startScan()
        try await waitForScan(model)

        #expect(directory.exists("安全箱/id_rsa"))
    }

    @Test("自动整理关闭时不纠正已有分类")
    func disabledDoesNotReclassify() async throws {
        let directory = try TestDirectory(name: "reclassoff-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try FileManager.default.createDirectory(
            at: directory.url("文档"),
            withIntermediateDirectories: true
        )
        let passwordFile = directory.url("文档/firefox-passwords-temporary.csv")
        try "pw".data(using: .utf8)?.write(to: passwordFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30 * 86_400)],
            ofItemAtPath: passwordFile.path
        )

        var settings = AppSettings.default
        settings.autoSortEnabled = false

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        // 开关关闭：文件留在原处。
        #expect(directory.exists("文档/firefox-passwords-temporary.csv"))
        #expect(!directory.exists("安全箱/firefox-passwords-temporary.csv"))
    }

    @Test("暂停时不纠正已有分类")
    func pausedDoesNotReclassify() async throws {
        let directory = try TestDirectory(name: "reclasspause-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try FileManager.default.createDirectory(
            at: directory.url("文档"),
            withIntermediateDirectories: true
        )
        let passwordFile = directory.url("文档/firefox-passwords-temporary.csv")
        try "pw".data(using: .utf8)?.write(to: passwordFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30 * 86_400)],
            ofItemAtPath: passwordFile.path
        )

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        settings.isPaused = true

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        #expect(directory.exists("文档/firefox-passwords-temporary.csv"))
    }

    @Test("用户在整理窗口亲手把密码导出归档进「文档」：之后的扫描不再把它搬进安全箱")
    func manuallyArchivedSensitiveFileStaysPut() async throws {
        let directory = try TestDirectory(name: "manual-archive-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("passwords.csv", contents: "url,username,password", daysAgo: 30)

        let model = makeModel(in: directory, settings: .default)
        await model.authorize(url: directory.root)
        await model.waitUntilIdle()
        model.startScan()
        await model.waitUntilIdle()

        // 用户在整理窗口里选「文档」并确认归档：这是明确的意图。
        let item = try #require(model.reviewItems.first { $0.file.displayName == "passwords.csv" })
        let plan = try model.makePlan(
            action: .archive,
            selectedIDs: [item.id],
            categoryOverrides: [item.id: FileKind.documents.categoryID]
        )
        _ = await model.execute(plan)
        await model.waitUntilIdle()
        #expect(directory.exists("文档/passwords.csv"))
        #expect(model.records.contains { $0.origin == .manual && $0.resultingRelativePath == "文档/passwords.csv" })

        // 打开自动整理，再扫两次：文件名看起来敏感，但用户已经亲手决定放「文档」。
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        model.startScan()
        await model.waitUntilIdle()
        model.startScan()
        await model.waitUntilIdle()

        #expect(directory.exists("文档/passwords.csv"))
        #expect(!directory.exists("安全箱/passwords.csv"))
    }

    @Test("同一轮里自动整理和纠正都搬动了文件：合并成一批发布，提示和「刚刚搬去了哪」不丢前一步")
    func autoSortAndReclassificationPublishSingleCombinedBatch() async throws {
        let directory = try TestDirectory(name: "combined-batch-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", contents: "new doc", daysAgo: 30)
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/firefox-passwords-temporary.csv", contents: "url,username,password", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        var publishedBatches: [MoveBatch] = []
        model.onMovesCompleted = { publishedBatches.append($0) }

        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle()

        #expect(directory.exists("文档/report.pdf"))
        #expect(directory.exists("安全箱/firefox-passwords-temporary.csv"))
        #expect(publishedBatches.count == 1)
        let batch = try #require(model.lastMoveBatch)
        let names = Set(batch.moves.map(\.displayName))
        #expect(names == ["report.pdf", "firefox-passwords-temporary.csv"])
    }

    @Test("顶层没有可整理文件时，纠正遇到 ENOTSUP 也停下并提示一次，预览不再报可纠正")
    func reclassificationStopsOnUnsupportedVolumeWithoutTopLevelFiles() async throws {
        let directory = try TestDirectory(name: "reclass-notsup-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/firefox-passwords-temporary.csv", contents: "url,username,password", daysAgo: 30)

        struct UnsupportedVolumeMutator: FileSystemMutating {
            let base = POSIXFileSystemMutator()
            func moveWithoutOverwrite(from: URL, to: URL) throws {
                throw FileSystemMutationError.operationRejected(ENOTSUP)
            }
            func moveToTrash(_ url: URL) throws -> URL { try base.moveToTrash(url) }
            func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
        }

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings, mutator: UnsupportedVolumeMutator())
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle()

        #expect(model.records.count == 1)
        #expect(model.records.first?.issue == .volumeUnsupported)
        #expect(model.banner?.text.contains("这个磁盘不支持安全的移动方式") == true)
        #expect(directory.exists("文档/firefox-passwords-temporary.csv"))

        let preview = await model.computeAutoSortPreview(includeReclassification: true)
        #expect(preview.reclassifiedCount == 0)

        // 再扫一次：不再重试、不再新增失败记录。
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.records.count == 1)
    }

    @Test("纠正失败后记住版本：顶层整理不会清掉它的失败记忆，下次扫描不重复记失败")
    func failedReclassificationIsRememberedAcrossScansAndTopLevelSorts() async throws {
        let directory = try TestDirectory(name: "reclass-retry-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/firefox-passwords-temporary.csv", contents: "url,username,password", daysAgo: 30)

        final class ReclassFailingMutator: FileSystemMutating, @unchecked Sendable {
            let base = POSIXFileSystemMutator()
            private let lock = NSLock()
            private(set) var blockedAttempts = 0
            func moveWithoutOverwrite(from: URL, to: URL) throws {
                if from.lastPathComponent == "firefox-passwords-temporary.csv" {
                    lock.withLock { blockedAttempts += 1 }
                    throw FileSystemMutationError.operationRejected(EACCES)
                }
                try base.moveWithoutOverwrite(from: from, to: to)
            }
            func moveToTrash(_ url: URL) throws -> URL { try base.moveToTrash(url) }
            func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
        }

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let mutator = ReclassFailingMutator()
        let model = makeModel(in: directory, settings: settings, mutator: mutator)
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle()

        #expect(mutator.blockedAttempts == 1)
        #expect(model.records.filter { $0.status == .failed }.count == 1)
        let previewAfterFailure = await model.computeAutoSortPreview(includeReclassification: true)
        #expect(previewAfterFailure.reclassifiedCount == 0)

        // 在顶层新增一个普通文件并再扫一次：顶层文件正常整理，但失败过的纠正文件不会被顺手清掉记忆而重试。
        try directory.writeFile("new-doc.pdf", contents: "ok", daysAgo: 30)
        model.startScan()
        await model.waitUntilIdle()

        #expect(directory.exists("文档/new-doc.pdf"))
        #expect(mutator.blockedAttempts == 1)
        #expect(model.records.filter { $0.status == .failed }.count == 1)
    }
}
