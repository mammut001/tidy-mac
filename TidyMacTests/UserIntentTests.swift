import Foundation
import Testing
@testable import TidyMac

/// 2026-11-24 全量排查后的修复：自动整理的同意按目录生效、停止／暂停真正停下、
/// 用户意图（恢复、拿回、保留、忽略、改名）在自动整理与「纠正」里都被尊重，
/// 以及授权选择、访问恢复、状态文件只读保护。
@MainActor
@Suite("用户意图与授权边界")
struct UserIntentTests {
    private func settings(enabled: Bool, decided: Bool = true, delay: Int = 60) -> AppSettings {
        var value = AppSettings.default
        value.autoSortEnabled = enabled
        value.autoSortDecided = decided
        value.autoSortDelayMinutes = delay
        return value
    }

    private func makeModel(
        settings: AppSettings,
        repository: InMemoryRepository = InMemoryRepository(),
        watcher: ManualDirectoryWatcher = ManualDirectoryWatcher(),
        mutator: (any FileSystemMutating)? = nil,
        startupNotice: String? = nil,
        scanWait: (@Sendable (Duration) -> Void)? = nil
    ) -> AppModel {
        AppModel(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: UnavailableClassifier(),
            extractor: DocumentTextExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: watcher,
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            startupNotice: startupNotice,
            automaticallyBootstrap: false,
            mutator: mutator,
            scanWait: scanWait
        )
    }

    private func scan(_ model: AppModel) async {
        model.startScan()
        await requireIdle(model)
    }

    /// 一次性线程闸门：让第 1 次文件移动停在门前，测试确认进入后再中断并放行。
    private final class MoveGate: @unchecked Sendable {
        let entered = StopFlag()
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var released = false

        func waitIfFirst(_ index: Int) {
            guard index == 1 else { return }
            entered.set()
            let alreadyReleased = lock.withLock { released }
            guard !alreadyReleased else { return }
            _ = semaphore.wait(timeout: .now() + 10)
        }

        func release() {
            let shouldSignal = lock.withLock { () -> Bool in
                guard !released else { return false }
                released = true
                return true
            }
            if shouldSignal { semaphore.signal() }
        }
    }

    private func files(in directory: TestDirectory, folder: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.url(folder).path))?
            .filter { !$0.hasPrefix(".") } ?? []
    }

    // MARK: 同意只对一个目录有效

    @Test("换到另一个目录：不沿用旧目录的同意，新目录的积压不会在没有预览的情况下被搬走")
    func switchingDirectoriesAsksAgain() async throws {
        let first = try TestDirectory(name: "consent-a-\(UUID().uuidString)")
        let second = try TestDirectory(name: "consent-b-\(UUID().uuidString)")
        defer { first.cleanup(); second.cleanup() }
        try first.writeFile("a.pdf", daysAgo: 30)
        try second.writeFile("b.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: first.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(first.exists("文档/a.pdf"))

        await model.authorize(url: second.root)
        await scan(model)

        #expect(second.exists("b.pdf"))
        #expect(!second.exists("文档/b.pdf"))
        #expect(model.needsAutoSortChoice)
        #expect(!model.isAutoSortActive)
    }

    @Test("移除授权后重新添加：先重新询问；之前的「始终忽略」仍然有效")
    func removeAndReAddKeepsIgnoreAndAsksAgain() async throws {
        let directory = try TestDirectory(name: "readd-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("keep-me.pdf", daysAgo: 30)
        try directory.writeFile("other.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        let originalID = try #require(model.grant?.id)
        await model.chooseAutoSort(false)
        await scan(model)
        let keep = try #require(model.reviewItems.first { $0.file.displayName == "keep-me.pdf" })
        await model.applyDecision(.ignore, to: keep)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(directory.exists("文档/other.pdf"))
        #expect(directory.exists("keep-me.pdf"))

        await model.removeGrant()
        #expect(model.grant == nil)
        #expect(!model.isAutoSortActive)
        #expect(model.hasRetiredGrants)
        #expect(model.records.isEmpty)
        #expect(model.restoreCandidates.isEmpty)
        #expect(model.banner?.text.contains("重新选择") == true)

        try directory.writeFile("new.pdf", daysAgo: 30)
        await model.authorize(url: directory.root)
        #expect(model.grant?.id == originalID)
        #expect(!model.hasRetiredGrants)
        await scan(model)
        #expect(!model.records.isEmpty)
        // 重新添加之后、做出选择之前，什么都不动。
        #expect(model.needsAutoSortChoice)
        #expect(directory.exists("new.pdf"))

        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(directory.exists("文档/new.pdf"))
        // 授权 ID 沿用，「始终忽略」接得上。
        #expect(directory.exists("keep-me.pdf"))
    }

    @Test("移除授权确认状态：未确认前不触发，取消后不会误触发")
    func removeGrantRequiresConfirmation() {
        var prompt = GrantRemovalPrompt()
        #expect(!prompt.isPresented)
        #expect(!prompt.confirm())

        prompt.request()
        #expect(prompt.isPresented)
        prompt.cancel()
        #expect(!prompt.isPresented)
        #expect(!prompt.confirm())

        prompt.request()
        #expect(prompt.confirm())
        #expect(!prompt.isPresented)
        #expect(!prompt.confirm())
    }

    @Test("还没选目录就打开开关：等授权了具体目录再问，不会直接整理")
    func toggleBeforeAuthorizingDoesNotConsent() async throws {
        let directory = try TestDirectory(name: "early-toggle-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.setAutoSortEnabled(true)
        await model.authorize(url: directory.root)
        await scan(model)

        #expect(directory.exists("a.pdf"))
        #expect(model.needsAutoSortChoice)
    }

    @Test("旧版本默认开启、从没问过的设置：解码为「还没选择」")
    func legacyDefaultOnIsNotAChoice() throws {
        let legacy = #"{"contentAnalysisEnabled":false,"notificationsEnabled":false,"launchAtLoginEnabled":false,"isPaused":false,"autoSortEnabled":true,"autoSortDelayHours":24,"notifiedFileIDs":[]}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacy.utf8))
        #expect(decoded.autoSortDecided == false)
        #expect(decoded.autoSortConsentPath == nil)
    }

    @Test("状态文件丢失后启动：自动整理的同意作废，要重新询问")
    func lostStateRevokesConsent() async throws {
        let directory = try TestDirectory(name: "lost-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let repository = InMemoryRepository()
        try await repository.upsertGrant(makeGrant(for: directory))
        var stored = settings(enabled: true)
        stored.autoSortConsentPath = directory.root.path
        let model = makeModel(settings: stored, repository: repository, startupNotice: "整理记录文件无法读取")

        await model.bootstrap()
        await model.waitUntilIdle()

        #expect(directory.exists("a.pdf"))
        #expect(model.needsAutoSortChoice)
    }

    // MARK: 预览基于完成的扫描

    @Test("刚授权、还没扫描就打开预览：预览先等扫描完成，如实列出会移动的文件")
    func previewWaitsForFirstScan() async throws {
        let directory = try TestDirectory(name: "preview-first-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        try directory.writeFile("b.png", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await model.prepareAutoSortPreview()

        #expect(model.autoSortPreview.movableNowCount == 2)
        // 预览期间什么都没动。
        #expect(directory.exists("a.pdf"))
        #expect(directory.exists("b.png"))
    }

    // MARK: 停止与暂停

    @Test("自动整理进行中按「暂停」：当前文件之后就停，后面的类别批次不再开始")
    func pauseStopsRemainingBatches() async throws {
        let directory = try TestDirectory(name: "pause-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...3 {
            try directory.writeFile("doc\(index).pdf", daysAgo: 30)
            try directory.writeFile("pic\(index).png", daysAgo: 30)
            try directory.writeFile("song\(index).mp3", daysAgo: 30)
        }
        let mutator = FlakyMutator()
        let gate = MoveGate()
        mutator.beforeMove = { gate.waitIfFirst($0) }
        defer { gate.release() }
        let model = makeModel(settings: .default, mutator: mutator)

        await model.authorize(url: directory.root)
        await scan(model)
        let running = Task { await model.chooseAutoSort(true) }
        try await awaitCondition("第 1 次移动进入") { gate.entered.isSet }
        await model.setPaused(true)
        #expect(mutator.moveCount == 1)
        gate.release()
        await running.value
        await requireIdle(model, timeout: 15)

        let moved = files(in: directory, folder: "文档").count
            + files(in: directory, folder: "图片").count
            + files(in: directory, folder: "音视频").count
        #expect(moved == 1)
        // 至少有两个类别一个文件都没动：后面的批次没有开始。
        let untouched = ["文档", "图片", "音视频"].filter { files(in: directory, folder: $0).isEmpty }
        #expect(untouched.count == 2)
    }

    // MARK: 「纠正」尊重用户意图

    @Test("被纠正进安全箱的文件，恢复回「文档」后不会再被搬回去")
    func restoredCorrectionSticks() async throws {
        let directory = try TestDirectory(name: "correct-restore-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/Chrome Passwords.csv", contents: "url,user", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(directory.exists("安全箱/Chrome Passwords.csv"))

        await model.refreshFromRepository()
        let candidate = try #require(model.restoreCandidates.first { $0.availability.isAvailable })
        await model.restore(candidate)
        await model.waitUntilIdle()
        await scan(model)
        await scan(model)

        #expect(directory.exists("文档/Chrome Passwords.csv"))
        #expect(!directory.exists("安全箱/Chrome Passwords.csv"))
    }

    @Test("用户自己把文件从安全箱拖回「文档」：之后的扫描不再把它搬回去")
    func userMoveOutOfSafeBoxSticks() async throws {
        let directory = try TestDirectory(name: "correct-drag-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/Chrome Passwords.csv", contents: "url,user", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(directory.exists("安全箱/Chrome Passwords.csv"))

        try FileManager.default.moveItem(
            at: directory.url("安全箱/Chrome Passwords.csv"),
            to: directory.url("文档/Chrome Passwords.csv")
        )
        await scan(model)
        await scan(model)

        #expect(directory.exists("文档/Chrome Passwords.csv"))
        #expect(!directory.exists("安全箱/Chrome Passwords.csv"))
    }

    // MARK: 保留、忽略与改名

    @Test("「这次保留」不会因为打开、打标签或改权限（只改 ctime）而失效")
    func keepSurvivesMetadataChange() async throws {
        let directory = try TestDirectory(name: "keep-ctime-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await model.chooseAutoSort(false)
        await scan(model)
        let item = try #require(model.reviewItems.first { $0.file.displayName == "report.pdf" })
        await model.applyDecision(.keep, to: item)

        try await Task.sleep(for: .milliseconds(30))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: directory.url("report.pdf").path)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()

        #expect(directory.exists("report.pdf"))
        #expect(!directory.exists("文档/report.pdf"))
    }

    @Test("「始终忽略」的文件改名后仍被忽略；撤销后按规则整理")
    func ignoreFollowsRenameAndCanBeUndone() async throws {
        let directory = try TestDirectory(name: "ignore-rename-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("notes.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await model.chooseAutoSort(false)
        await scan(model)
        let item = try #require(model.reviewItems.first { $0.file.displayName == "notes.pdf" })
        await model.applyDecision(.ignore, to: item)

        try FileManager.default.moveItem(at: directory.url("notes.pdf"), to: directory.url("notes-final.pdf"))
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(directory.exists("notes-final.pdf"))

        let renamed = try #require(model.reviewItems.first { $0.file.displayName == "notes-final.pdf" })
        #expect(renamed.suppression == .ignore)

        await model.clearDecision(for: renamed)
        await model.waitUntilIdle()
        #expect(directory.exists("文档/notes-final.pdf"))
    }

    @Test("被自动整理走的文件改了名再拿回顶层：认得出是同一个文件，不再搬走")
    func returnedUnderNewNameIsIgnored() async throws {
        let directory = try TestDirectory(name: "return-rename-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", contents: "mine", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(directory.exists("文档/report.pdf"))

        try FileManager.default.moveItem(at: directory.url("文档/report.pdf"), to: directory.url("report-final.pdf"))
        await scan(model)
        await scan(model)

        #expect(directory.contents(of: "report-final.pdf") == "mine")
        #expect(!directory.exists("文档/report-final.pdf"))
        let item = model.reviewItems.first { $0.file.displayName == "report-final.pdf" }
        #expect(item?.suppression == nil)
        #expect(item?.isNoAutoSort == true)
    }

    @Test("自动整理关着时恢复的文件，之后打开自动整理也不会被搬走")
    func restoreWhileOffIsRemembered() async throws {
        let directory = try TestDirectory(name: "restore-off-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", contents: "mine", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(directory.exists("文档/a.pdf"))

        await model.setAutoSortEnabled(false)
        let candidate = try #require(model.restoreCandidates.first { $0.availability.isAvailable })
        await model.restore(candidate)
        await model.waitUntilIdle()
        await model.setAutoSortEnabled(true)
        await scan(model)

        #expect(directory.contents(of: "a.pdf") == "mine")
        #expect(!directory.exists("文档/a.pdf"))
    }

    // MARK: 其他自动整理细节

    @Test("另存的网页（page.html + page_files/）留在原地，不把页面拆开")
    func savedWebPageStaysWithItsFolder() async throws {
        let directory = try TestDirectory(name: "webpage-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("page.html", contents: "<html></html>", daysAgo: 30)
        try FileManager.default.createDirectory(at: directory.url("page_files"), withIntermediateDirectories: true)
        try directory.writeFile("lonely.html", contents: "<html></html>", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()

        #expect(directory.exists("page.html"))
        #expect(directory.exists("page_files"))
        #expect(!directory.exists("lonely.html"))
        #expect(model.topLevelFolderNames.contains("page_files"))
    }

    @Test("分类文件夹的名字被普通文件占着：这一类跳过并提示，不会每次扫描都记一堆「跳过」")
    func occupiedCategoryNameIsSkippedQuietly() async throws {
        let directory = try TestDirectory(name: "occupied-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("文档", contents: "a plain file", daysAgo: 30)
        try directory.writeFile("report.pdf", daysAgo: 30)
        try directory.writeFile("photo.png", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        await scan(model)
        await scan(model)

        #expect(directory.contents(of: "文档") == "a plain file")
        #expect(directory.exists("report.pdf"))
        #expect(directory.exists("图片/photo.png"))
        #expect(model.unusableCategoryFolders == ["文档"])
        #expect(model.records.filter { $0.status == .skipped }.isEmpty)
    }

    @Test("把等待时间调短：已经到点的文件立刻整理，不用等半小时一次的补扫")
    func shorterDelayAppliesImmediately() async throws {
        let directory = try TestDirectory(name: "delay-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("half-hour.pdf", daysAgo: 0)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30 * 60)],
            ofItemAtPath: directory.url("half-hour.pdf").path
        )
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(directory.exists("half-hour.pdf"))

        await model.setAutoSortDelay(minutes: 10)
        await model.waitUntilIdle()
        #expect(directory.exists("文档/half-hour.pdf"))
    }

    @Test("「最早几点到点」不是今天时带上日期")
    func dueTextShowsDayWhenNotToday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)   // 2027-01-15 08:00 UTC
        let laterToday = now.addingTimeInterval(3_600)
        let tomorrow = now.addingTimeInterval(20 * 3_600)
        let nextWeek = now.addingTimeInterval(6 * 86_400)
        #expect(!MenuBarPanel.dueText(laterToday, now: now, calendar: calendar).contains("明天"))
        #expect(MenuBarPanel.dueText(tomorrow, now: now, calendar: calendar).hasPrefix("明天"))
        #expect(!MenuBarPanel.dueText(nextWeek, now: now, calendar: calendar).hasPrefix("明天"))
    }

    // MARK: 授权选择与访问恢复

    @Test("重启后回到最近一次授权的目录（A → B → 再选 A），已移除的授权不会被选中")
    func bootstrapPicksMostRecentlyAuthorized() async throws {
        let first = try TestDirectory(name: "boot-a-\(UUID().uuidString)")
        let second = try TestDirectory(name: "boot-b-\(UUID().uuidString)")
        let removed = try TestDirectory(name: "boot-removed-\(UUID().uuidString)")
        defer { first.cleanup(); second.cleanup(); removed.cleanup() }
        let base = Date().addingTimeInterval(-86_400)
        let repository = InMemoryRepository()
        // A 最早创建，但最近一次授权的是 A。
        try await repository.upsertGrant(DirectoryGrant(
            bookmark: Data(), displayPath: first.root.path, rootIdentity: nil,
            createdAt: base, lastVerifiedAt: base.addingTimeInterval(300), status: .active
        ))
        try await repository.upsertGrant(DirectoryGrant(
            bookmark: Data(), displayPath: second.root.path, rootIdentity: nil,
            createdAt: base.addingTimeInterval(100), lastVerifiedAt: base.addingTimeInterval(200), status: .active
        ))
        try await repository.upsertGrant(DirectoryGrant(
            bookmark: Data(), displayPath: removed.root.path, rootIdentity: nil,
            createdAt: base.addingTimeInterval(400), lastVerifiedAt: base.addingTimeInterval(500), status: .removed
        ))
        let model = makeModel(settings: .default, repository: repository)

        await model.bootstrap()
        await model.waitUntilIdle()

        #expect(model.grant?.displayPath == first.root.path)
    }

    @Test("访问失败过的目录：下次启动能访问就恢复，不永久停用")
    func deniedGrantRecoversWhenAccessible() async throws {
        let directory = try TestDirectory(name: "recover-\(UUID().uuidString)")
        defer { directory.cleanup() }
        var grant = makeGrant(for: directory)
        grant.status = .denied
        let repository = InMemoryRepository()
        try await repository.upsertGrant(grant)
        let model = makeModel(settings: .default, repository: repository)

        await model.bootstrap()
        await model.waitUntilIdle()

        #expect(model.grant?.status == .active)
        let stored = await repository.snapshot().grants.first { $0.id == grant.id }
        #expect(stored?.status == .active)
    }

    // MARK: 状态文件只读保护

    @Test("状态文件读不出、也没能备份：只读运行，绝不用空白状态覆盖它")
    func unreadableStateWithoutBackupIsReadOnly() async throws {
        let directory = try TestDirectory(name: "readonly-\(UUID().uuidString)")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.root.path)
            directory.cleanup()
        }
        let stateURL = directory.url("state.json")
        try Data("{ not json".utf8).write(to: stateURL)
        // 目录不可写：备份必然失败。
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.root.path)

        let repository = FileBackedRepository(fileURL: stateURL)
        #expect(repository.isReadOnly)
        #expect(repository.loadNotice != nil)
        await #expect(throws: (any Error).self) {
            try await repository.upsertGrant(makeGrant(for: directory))
        }
        #expect(try Data(contentsOf: stateURL) == Data("{ not json".utf8))
    }

    @Test("状态文件读不出但备份成功：可以从空白状态继续，旧文件留在备份里")
    func unreadableStateWithBackupContinues() async throws {
        let directory = try TestDirectory(name: "backup-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let stateURL = directory.url("state.json")
        try Data("{ not json".utf8).write(to: stateURL)

        let repository = FileBackedRepository(fileURL: stateURL)
        #expect(!repository.isReadOnly)
        let backups = try FileManager.default.contentsOfDirectory(atPath: directory.root.path)
            .filter { $0.hasPrefix("state-unreadable-") }
        #expect(backups.count == 1)
        try await repository.upsertGrant(makeGrant(for: directory))
    }

    // MARK: 预览就绪、停止与手动批次隔离（第 4 轮排查）

    @Test("暂停状态下准备自动整理预览：直接返回 .paused，不扫描也不记录同意")
    func preparePreviewWhilePausedReturnsPaused() async throws {
        let directory = try TestDirectory(name: "preview-paused-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.setPaused(true)
        await model.authorize(url: directory.root)
        let readiness = await model.prepareAutoSortPreview()

        #expect(readiness == .paused)
        #expect(model.lastCompletedScanGrantID == nil)
        #expect(model.autoSortPreview.movableNowCount == 0)
        #expect(!model.isAutoSortActive)
        #expect(model.needsAutoSortChoice)
        #expect(!model.settings.autoSortDecided)
        #expect(!model.settings.autoSortEnabled)
        #expect(directory.exists("a.pdf"))
    }

    @Test("切换目录 A → B：B 完成扫描前预览不处于 .ready；B 扫描完成后才就绪并反映 B 的文件")
    func preparePreviewRequiresCompletedScanOfCurrentGrant() async throws {
        let first = try TestDirectory(name: "preview-a-\(UUID().uuidString)")
        let second = try TestDirectory(name: "preview-b-\(UUID().uuidString)")
        defer { first.cleanup(); second.cleanup() }
        try first.writeFile("a.pdf", daysAgo: 30)
        try second.writeFile("b.pdf", daysAgo: 30)
        try second.writeFile("c.png", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: first.root)
        let firstGrantID = try #require(model.grant?.id)
        await scan(model)
        #expect(model.lastCompletedScanGrantID == firstGrantID)
        #expect(await model.prepareAutoSortPreview() == .ready)
        #expect(model.autoSortPreview.movableNowCount == 1)

        // 切换到 B：即使上一轮扫描留下了 lastScanFinishedAt，B 自身还没有完成过扫描。
        await model.authorize(url: second.root)
        let secondGrantID = try #require(model.grant?.id)
        #expect(model.lastScanFinishedAt != nil)
        #expect(model.lastCompletedScanGrantID == nil)

        // B 尚未完成扫描时（例如维护暂停，或扫描因目录不可访问而未能完成），就绪状态不能是 .ready。
        await model.setPaused(true)
        #expect(await model.prepareAutoSortPreview() == .paused)
        await model.setPaused(false)
        model.cancelScan()
        await model.waitUntilIdle()

        let movedAside = second.root.deletingLastPathComponent()
            .appendingPathComponent("TidyMacTests-aside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.moveItem(at: second.root, to: movedAside)
        #expect(await model.prepareAutoSortPreview() == .scanIncomplete)
        try FileManager.default.moveItem(at: movedAside, to: second.root)

        // B 恢复可访问后完成扫描，预览就绪并如实列出 B 的 2 个文件。
        await model.authorize(url: second.root)
        #expect(model.grant?.id == secondGrantID)
        await scan(model)
        #expect(model.lastCompletedScanGrantID == secondGrantID)
        #expect(await model.prepareAutoSortPreview() == .ready)
        #expect(model.autoSortPreview.movableNowCount == 2)
    }

    @Test("旧设置只有无目录的已开启记录且启动时无授权：清掉旧同意，之后首次授权目录先询问而不直接移动文件")
    func legacyConsentWithoutGrantAtBootstrapIsReset() async throws {
        let directory = try TestDirectory(name: "legacy-nogrant-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("old.pdf", daysAgo: 30)
        var legacy = settings(enabled: true, decided: true)
        legacy.autoSortConsentPath = nil
        let model = makeModel(settings: legacy)

        await model.bootstrap()
        await model.waitUntilIdle()
        #expect(!model.settings.autoSortEnabled)
        #expect(!model.settings.autoSortDecided)
        #expect(model.settings.autoSortConsentPath == nil)

        await model.authorize(url: directory.root)
        await scan(model)

        #expect(!model.isAutoSortActive)
        #expect(model.needsAutoSortChoice)
        #expect(directory.exists("old.pdf"))
        #expect(!directory.exists("文档/old.pdf"))
    }

    @Test("自动整理进行中按「停止后续项」：关闭自动整理，紧接着的重评估与补扫都不再搬动剩余文件")
    func stopDuringAutoSortTurnsOffAutoSortAndHoldsRemainingFiles() async throws {
        let directory = try TestDirectory(name: "stop-autosort-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...3 {
            try directory.writeFile("doc\(index).pdf", daysAgo: 30)
            try directory.writeFile("pic\(index).png", daysAgo: 30)
            try directory.writeFile("song\(index).mp3", daysAgo: 30)
        }
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/Chrome Passwords.csv", contents: "url,username,password", daysAgo: 30)

        let mutator = FlakyMutator()
        let gate = MoveGate()
        mutator.beforeMove = { gate.waitIfFirst($0) }
        defer { gate.release() }
        let watcher = ManualDirectoryWatcher()
        let model = makeModel(settings: .default, watcher: watcher, mutator: mutator)

        await model.authorize(url: directory.root)
        await scan(model)
        let running = Task { await model.chooseAutoSort(true) }
        try await awaitCondition("第 1 次移动进入") { gate.entered.isSet }
        // 模拟批次运行期间收到目录事件（触发 rescanRequested）。
        watcher.emit(WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["song3.mp3"]))
        model.stopExecution()
        #expect(mutator.moveCount == 1)
        gate.release()
        await running.value
        await requireIdle(model, timeout: 15)

        #expect(model.settings.autoSortEnabled == false)
        #expect(model.settings.autoSortDecided == true)
        #expect(model.settings.autoSortConsentPath == directory.root.path)
        #expect(!model.isAutoSortActive)
        #expect(model.banner?.text == "已停止。自动整理已关闭，剩下的文件留在原处；需要时可以重新开启。")

        // 紧跟在自动整理后面的安全箱重评估不得越过停止标志搬文件。
        #expect(directory.exists("文档/Chrome Passwords.csv"))
        #expect(!directory.exists("安全箱/Chrome Passwords.csv"))

        let movedAfterStop = files(in: directory, folder: "文档")
            .filter { $0.hasPrefix("doc") }.count
            + files(in: directory, folder: "图片").count
            + files(in: directory, folder: "音视频").count
        #expect(movedAfterStop >= 1)
        #expect(movedAfterStop < 9)

        // 即使再次强制扫描，剩下的文件也留在原处。
        await scan(model)
        let movedAfterRescan = files(in: directory, folder: "文档")
            .filter { $0.hasPrefix("doc") }.count
            + files(in: directory, folder: "图片").count
            + files(in: directory, folder: "音视频").count
        #expect(movedAfterRescan == movedAfterStop)
        #expect(directory.exists("文档/Chrome Passwords.csv"))
        #expect(!directory.exists("安全箱/Chrome Passwords.csv"))
    }

    @Test("手动归档批次执行期间关闭自动整理：已确认的手动批次全部完成，不被半途掐断")
    func disablingAutoSortDuringManualBatchLetsItFinish() async throws {
        let directory = try TestDirectory(name: "manual-disable-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...4 {
            // 刚创建的文件处于自动整理等待期，不会在开启自动整理时被自动搬走，可由用户手动勾选归档。
            try directory.writeFile("doc\(index).pdf", daysAgo: 0)
        }
        let mutator = FlakyMutator()
        let gate = MoveGate()
        mutator.beforeMove = { gate.waitIfFirst($0) }
        defer { gate.release() }
        let model = makeModel(settings: .default, mutator: mutator)

        await model.authorize(url: directory.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await requireIdle(model)

        let selectedIDs = Set(model.reviewItems.map(\.id))
        #expect(selectedIDs.count == 4)
        let overrides = Dictionary(uniqueKeysWithValues: selectedIDs.map { ($0, FileKind.documents.categoryID) })
        let plan = try model.makePlan(action: .archive, selectedIDs: selectedIDs, categoryOverrides: overrides)

        let running = Task { await model.execute(plan) }
        try await awaitCondition("第 1 次移动进入") { gate.entered.isSet }
        await model.setAutoSortEnabled(false)
        #expect(mutator.moveCount >= 1)
        #expect(mutator.moveCount < 4)
        gate.release()
        let outcome = await running.value
        await requireIdle(model, timeout: 15)

        #expect(outcome?.plan.succeededCount == 4)
        #expect(outcome?.plan.skippedCount == 0)
        for index in 1...4 {
            #expect(directory.exists("文档/doc\(index).pdf"))
        }
    }

    @Test("手动归档批次执行期间暂停持续维护：已确认的手动批次全部完成")
    func pausingDuringManualBatchLetsItFinish() async throws {
        let directory = try TestDirectory(name: "manual-pause-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...4 {
            try directory.writeFile("doc\(index).pdf", daysAgo: 0)
        }
        let mutator = FlakyMutator()
        let gate = MoveGate()
        mutator.beforeMove = { gate.waitIfFirst($0) }
        defer { gate.release() }
        let model = makeModel(settings: .default, mutator: mutator)

        await model.authorize(url: directory.root)
        await scan(model)

        let selectedIDs = Set(model.reviewItems.map(\.id))
        #expect(selectedIDs.count == 4)
        let overrides = Dictionary(uniqueKeysWithValues: selectedIDs.map { ($0, FileKind.documents.categoryID) })
        let plan = try model.makePlan(action: .archive, selectedIDs: selectedIDs, categoryOverrides: overrides)

        let running = Task { await model.execute(plan) }
        try await awaitCondition("第 1 次移动进入") { gate.entered.isSet }
        await model.setPaused(true)
        #expect(mutator.moveCount >= 1)
        #expect(mutator.moveCount < 4)
        gate.release()
        let outcome = await running.value
        await requireIdle(model, timeout: 15)

        #expect(outcome?.plan.succeededCount == 4)
        #expect(outcome?.plan.skippedCount == 0)
        for index in 1...4 {
            #expect(directory.exists("文档/doc\(index).pdf"))
        }
    }

    @Test("自动整理进行中移除目录授权：重评估不会在等待期间把敏感文件搬进安全箱")
    func removeGrantDuringAutoSortDoesNotMoveMisfiledSensitiveFile() async throws {
        let directory = try TestDirectory(name: "remove-during-sort-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...3 {
            try directory.writeFile("doc\(index).pdf", daysAgo: 30)
            try directory.writeFile("pic\(index).png", daysAgo: 30)
        }
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/Chrome Passwords.csv", contents: "url,username,password", daysAgo: 30)

        let mutator = FlakyMutator()
        let gate = MoveGate()
        mutator.beforeMove = { gate.waitIfFirst($0) }
        defer { gate.release() }
        let model = makeModel(settings: .default, mutator: mutator)

        await model.authorize(url: directory.root)
        await scan(model)
        let running = Task { await model.chooseAutoSort(true) }
        try await awaitCondition("第 1 次移动进入") { gate.entered.isSet }
        // removeGrant 会等待当前在途链路退出，所以放行前先启动它并确认进入过渡状态。
        let removing = Task { await model.removeGrant() }
        try await awaitCondition("removeGrant 发起过渡") { !(await model.settings.autoSortEnabled) }
        #expect(mutator.moveCount == 1)
        gate.release()
        await running.value
        await removing.value
        await requireIdle(model, timeout: 15)

        #expect(model.grant == nil)
        #expect(!model.isAutoSortActive)
        #expect(!model.settings.autoSortEnabled)
        #expect(!model.settings.autoSortDecided)
        #expect(model.settings.autoSortConsentPath == nil)
        #expect(directory.exists("文档/Chrome Passwords.csv"))
        #expect(!directory.exists("安全箱/Chrome Passwords.csv"))
    }

    @Test("模型一直忙碌时 waitUntilIdle 超时返回 false")
    func waitUntilIdleReturnsFalseOnTimeout() async throws {
        let directory = try TestDirectory(name: "busy-timeout-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("busy.pdf", daysAgo: 0)

        let gate = MoveGate()
        defer { gate.release() }
        let model = makeModel(settings: .default, scanWait: { _ in
            gate.waitIfFirst(1)
        })

        await model.authorize(url: directory.root)
        model.startScan()
        try await awaitCondition("扫描卡在等待闸门") { gate.entered.isSet }

        let becameIdle = await model.waitUntilIdle(timeout: 0.05)
        #expect(!becameIdle)

        gate.release()
        let recovered = await model.waitUntilIdle(timeout: 5)
        #expect(recovered)
    }
}
