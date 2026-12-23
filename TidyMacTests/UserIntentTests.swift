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
    private final class MoveGate: @unchecked Sendable {        let entered = StopFlag()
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

    @Test("换目录后「刚刚搬去了哪」和「上次整理」跟着清空，不会拿旧目录的相对路径去新目录里找")
    func switchingDirectoriesClearsLastMoveBatch() async throws {
        let first = try TestDirectory(name: "batch-a-\(UUID().uuidString)")
        let second = try TestDirectory(name: "batch-b-\(UUID().uuidString)")
        defer { first.cleanup(); second.cleanup() }
        try first.writeFile("a.pdf", daysAgo: 30)
        try second.writeFile("b.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: first.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(first.exists("文档/a.pdf"))
        let batch = try #require(model.lastMoveBatch)
        #expect(batch.moves.map(\.displayName) == ["a.pdf"])
        #expect(model.lastAutoSortSummary != nil)

        await model.authorize(url: second.root)
        // 旧目录的那一批不属于新目录：「文件去哪了」不能把它拼到新目录上。
        #expect(model.lastMoveBatch == nil)
        #expect(model.lastAutoSortSummary == nil)

        // 移除授权时同样清掉。
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(model.lastMoveBatch != nil)
        await model.removeGrant()
        #expect(model.lastMoveBatch == nil)
        #expect(model.lastAutoSortSummary == nil)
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

    @Test("开启预览把分类目录里会被纠正的文件也算进去：顶层没有可整理项时不会说「不会移动任何东西」")
    func previewIncludesReclassifiedFiles() async throws {
        let directory = try TestDirectory(name: "preview-reclass-\(UUID().uuidString)")
        defer { directory.cleanup() }
        // 顶层没有可整理的文件，但「文档」里有一份密码导出：开启后会被立刻搬进安全箱。
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try directory.writeFile("文档/firefox-passwords-temporary.csv", contents: "url,user,pw", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        #expect(await model.prepareAutoSortPreview() == .ready)

        #expect(model.autoSortPreview.movableNowCount == 0)
        #expect(model.autoSortPreview.reclassifiedCount == 1)
        #expect(model.autoSortPreview.immediateMoveCount == 1)
        // 预览是只读的。
        #expect(directory.exists("文档/firefox-passwords-temporary.csv"))

        // 与真正开启后的行为一致：文件确实被搬进安全箱，而且有「刚刚搬去了哪」的提示。
        var movedBatch: MoveBatch?
        model.onMovesCompleted = { movedBatch = $0 }
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()

        #expect(directory.exists("安全箱/firefox-passwords-temporary.csv"))
        #expect(!directory.exists("文档/firefox-passwords-temporary.csv"))
        let batch = try #require(movedBatch, "重评估搬了文件却没有「刚刚搬去了哪」的提示")
        #expect(batch.moves.contains { $0.displayName == "firefox-passwords-temporary.csv" })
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

    @Test("「这次保留」的文件在 Finder 里改名后，开着自动整理也不会被搬走")
    func keepFollowsRename() async throws {
        let directory = try TestDirectory(name: "keep-rename-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await model.chooseAutoSort(false)
        await scan(model)
        let item = try #require(model.reviewItems.first { $0.file.displayName == "report.pdf" })
        await model.applyDecision(.keep, to: item)

        // 用户在 Finder 里改名：扫描器会给他一条新记录（新 ID），但仍是同一个文件。
        try FileManager.default.moveItem(at: directory.url("report.pdf"), to: directory.url("report-final.pdf"))
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        // 改名后的记录是新发现的，普通扫描还在等待期里：用「立即整理」跳过等待，
        // 这时只剩「这次保留」这一道保护（旧代码就是在这里把文件搬走的）。
        await model.sortNowSkippingDelay()
        await model.waitUntilIdle()

        #expect(directory.exists("report-final.pdf"))
        #expect(!directory.exists("文档/report-final.pdf"))
        let renamed = try #require(model.reviewItems.first { $0.file.displayName == "report-final.pdf" })
        #expect(renamed.suppression == .keep, "改名不该让「这次保留」失效")
    }

    @Test("保留期到期后文件被改名：仍留在原地，点「允许自动整理」后按规则搬走")
    func expiredKeepFollowsRenameUntilAllowed() async throws {
        let directory = try TestDirectory(name: "keep-expire-rename-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("contract.pdf", daysAgo: 30)

        let clock = MutableDateProvider(Date())
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: UnavailableClassifier(),
            extractor: DocumentTextExtractor(),
            settingsStore: InMemorySettingsStore(settings(enabled: false)),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            clock: clock,
            automaticallyBootstrap: false
        )

        await model.authorize(url: directory.root)
        await scan(model)
        let item = try #require(model.reviewItems.first { $0.file.displayName == "contract.pdf" })
        await model.applyDecision(.keep, to: item)

        // 改名之后再让保留期到期：决策记的还是旧记录 ID。
        try FileManager.default.moveItem(at: directory.url("contract.pdf"), to: directory.url("contract-final.pdf"))
        await scan(model)
        clock.advance(by: 8 * 86_400)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        // 改名后的记录是新发现的，普通扫描还在等待期里：用「立即整理」跳过等待，
        // 这时只剩「到期了也等你决定」这一道保护（旧代码就是在这里把文件搬走的）。
        await model.sortNowSkippingDelay()
        await model.waitUntilIdle()

        #expect(directory.exists("contract-final.pdf"), "保留期到期后也要等用户决定，不能被悄悄搬走")
        #expect(!directory.exists("文档/contract-final.pdf"))
        let renamed = try #require(model.reviewItems.first { $0.file.displayName == "contract-final.pdf" })
        #expect(renamed.suppression == nil)
        #expect(renamed.hasExpiredKeepOrSnooze, "改名之后仍要说明「提醒或保留期已到期」")

        // 「允许自动整理」要真的把这条过期的保留删掉，否则按钮出现、点了却什么都不变。
        await model.allowAutoSort(for: renamed)
        await model.waitUntilIdle()
        // 改名后这条记录是新发现的，仍在等待期内：用「立即整理」跳过等待。
        await model.sortNowSkippingDelay()
        await model.waitUntilIdle()
        #expect(directory.exists("文档/contract-final.pdf"))
        #expect(!directory.exists("contract-final.pdf"))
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

    @Test("撤销「这次保留」不会顺带删掉「不自动整理」，文件仍留在顶层")
    func undoingKeepKeepsTheNoAutoSortHold() async throws {
        let directory = try TestDirectory(name: "undo-keep-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", contents: "mine", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await scan(model)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        #expect(directory.exists("文档/report.pdf"))

        // 从整理记录里恢复：文件回到顶层，并被记为「不自动整理」。
        let candidate = try #require(model.restoreCandidates.first { $0.availability.isAvailable })
        await model.restore(candidate)
        await model.waitUntilIdle()
        #expect(directory.exists("report.pdf"))

        // 用户在这个文件上点了「这次保留」，然后撤销。他只想撤销「保留」。
        let held = try #require(model.reviewItems.first { $0.file.displayName == "report.pdf" })
        #expect(held.isNoAutoSort)
        await model.applyDecision(.keep, to: held)
        let kept = try #require(model.reviewItems.first { $0.file.displayName == "report.pdf" })
        #expect(kept.suppression == .keep)
        await model.clearDecision(for: kept)
        await model.waitUntilIdle()

        // 撤销之后文件仍受「不自动整理」保护：界面刚说过「之后不会再自动整理这个文件」。
        // 以前这里一次删掉这个文件的全部决定，「不自动整理」跟着没了，自动整理立刻把它搬回「文档」。
        #expect(directory.exists("report.pdf"))
        #expect(!directory.exists("文档/report.pdf"))
        let after = try #require(model.reviewItems.first { $0.file.displayName == "report.pdf" })
        #expect(after.suppression == nil)
        #expect(after.isNoAutoSort)
    }

    @Test("「立即整理」的扫描被取消后不再移动任何文件，等待时间也不会被跳过")
    func cancellingScanStartedBySortNowStopsTheSort() async throws {
        let directory = try TestDirectory(name: "sort-now-cancel-\(UUID().uuidString)")
        defer { directory.cleanup() }
        // 5 分钟前下载：还在 60 分钟的等待期里，只有「立即整理」才会搬它。
        try directory.writeFile("old.pdf", contents: "hello", daysAgo: 0)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-300)],
            ofItemAtPath: directory.url("old.pdf").path
        )

        // 第一次扫描不拦；第二次（「立即整理」启动的那次）停在稳定性观察上，
        // 好让测试在扫描进行中按「取消」。
        let gate = MoveGate()
        defer { gate.release() }
        let waits = TestCounter()
        let model = makeModel(
            settings: {
                var settings = AppSettings.default
                settings.autoSortEnabled = true
                settings.autoSortDecided = true
                settings.autoSortConsentPath = directory.root.path
                return settings
            }(),
            scanWait: { _ in if waits.increment() == 2 { gate.waitIfFirst(1) } }
        )

        await model.authorize(url: directory.root)
        await scan(model)
        // 第一次扫描已经把这个文件记进索引，但它在等待期里，没有被搬走。
        #expect(directory.exists("old.pdf"))

        // 再来一个文件，让「立即整理」那次扫描真的进入稳定性观察。
        try directory.writeFile("fresh.pdf", contents: "new", daysAgo: 0)
        let sorting = Task { await model.sortNowSkippingDelay() }
        try await awaitCondition("「立即整理」的扫描停在等待闸门") { gate.entered.isSet }

        // 用户改了主意：点面板上的「取消」。
        model.cancelScan()
        gate.release()
        await sorting.value
        await model.waitUntilIdle()

        // 扫描没完成，就不该拿旧索引跳过等待时间搬文件。
        #expect(model.lastScanIssue == .cancelled)
        #expect(directory.exists("old.pdf"))
        #expect(directory.exists("fresh.pdf"))
        #expect(!directory.exists("文档/old.pdf"))
        #expect(!directory.exists("文档/fresh.pdf"))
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

    @Test("批次运行中到达的「自己刚移走的文件」事件不再触发多余的全量扫描")
    func ownMovesDuringBatchDoNotScheduleRescan() async throws {
        let directory = try TestDirectory(name: "own-moves-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...2 {
            try directory.writeFile("doc\(index).pdf", daysAgo: 30)
        }

        // 第 2 次移动前停住：这时第 1 个文件已经移完，事件正该在这时候到。
        let mutator = FlakyMutator()
        let gate = MoveGate()
        mutator.beforeMove = { if $0 == 2 { gate.waitIfFirst(1) } }
        defer { gate.release() }
        let model = makeModel(settings: .default, mutator: mutator)

        await model.authorize(url: directory.root)
        await scan(model)
        let scansBefore = model.scansStarted

        let running = Task { await model.chooseAutoSort(true) }
        try await awaitCondition("第 2 次移动进入") { gate.entered.isSet }
        // 第 1 个文件已经移完：进度回调已经在主线程跑过，同时记下了「doc1.pdf 是自己移走的」。
        // 进度计数只在回调跑完之后才增加，因此等到它就能确定名字已经记下。
        let progressDeadline = Date().addingTimeInterval(10)
        while model.executionProgress.done < 1, Date() < progressDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.executionProgress.done >= 1, "第 1 个文件的进度回调没有执行")

        // FSEvents 会在批次还没跑完时就报上刚移走的顶层名字。
        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["doc1.pdf"])
        )

        gate.release()
        await running.value
        await requireIdle(model, timeout: 15)

        #expect(directory.exists("文档/doc1.pdf"))
        #expect(directory.exists("文档/doc2.pdf"))
        // 以前 moved 名字要等整批结束才记，这条事件被当成外面改的，批次收尾后又白扫一遍。
        #expect(model.scansStarted == scansBefore, "自己搬的文件又触发了一轮多余的全量扫描")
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

    // MARK: 外接盘重新挂载：设备号变了，文件夹没变

    /// 把快照里所有身份的设备号换成 `deviceID`，模拟「同一块盘重新挂载后 st_dev 变了」。
    /// inode 一律不动：同一块盘上的同一个文件，inode 不变。
    private func snapshotWithDevice(_ snapshot: RepositorySnapshot, deviceID: UInt64) -> RepositorySnapshot {
        func identity(_ value: FileIdentity) -> FileIdentity {
            FileIdentity(deviceID: deviceID, fileID: value.fileID)
        }
        func version(_ value: FileVersion) -> FileVersion {
            var copy = value
            copy.identity = identity(value.identity)
            return copy
        }
        var copy = snapshot
        for index in copy.grants.indices {
            if let root = copy.grants[index].rootIdentity {
                copy.grants[index].rootIdentity = identity(root)
            }
        }
        for index in copy.files.indices {
            copy.files[index].version = version(copy.files[index].version)
        }
        for index in copy.suggestions.indices {
            copy.suggestions[index] = copy.suggestions[index]
                .replacingFileVersion(version(copy.suggestions[index].fileVersion))
        }
        for index in copy.decisions.indices {
            let decision = copy.decisions[index]
            copy.decisions[index] = UserDecision(
                id: decision.id,
                fileID: decision.fileID,
                fileVersion: version(decision.fileVersion),
                kind: decision.kind,
                expiresAt: decision.expiresAt,
                createdAt: decision.createdAt
            )
        }
        for index in copy.plans.indices {
            for itemIndex in copy.plans[index].items.indices {
                copy.plans[index].items[itemIndex].expectedVersion =
                    version(copy.plans[index].items[itemIndex].expectedVersion)
            }
        }
        for index in copy.records.indices {
            let record = copy.records[index]
            copy.records[index] = record.replacingVersions(
                before: version(record.versionBefore),
                after: record.versionAfter.map(version)
            )
        }
        return copy
    }

    /// 准备一个「整理过一次、记了忽略与不自动整理」的目录，并返回重启前的状态。
    private func preparedSnapshot(
        _ directory: TestDirectory
    ) async throws -> (repository: InMemoryRepository, model: AppModel) {
        try directory.writeFile("taxes.pdf", daysAgo: 30)
        try directory.writeFile("plan.pdf", daysAgo: 30)
        try directory.writeFile("notes.pdf", daysAgo: 30)
        let repository = InMemoryRepository()
        let model = makeModel(settings: .default, repository: repository)
        await model.authorize(url: directory.root)
        await model.chooseAutoSort(false)
        await scan(model)
        let taxes = try #require(model.reviewItems.first { $0.file.displayName == "taxes.pdf" })
        await model.applyDecision(.ignore, to: taxes)
        let plan = try #require(model.reviewItems.first { $0.file.displayName == "plan.pdf" })
        await model.applyDecision(.noAutoSort, to: plan)
        let notes = try #require(model.reviewItems.first { $0.file.displayName == "notes.pdf" })
        let archive = try model.makePlan(
            action: .archive,
            selectedIDs: [notes.id],
            categoryOverrides: [notes.id: FileKind.documents.categoryID]
        )
        _ = await model.execute(archive)
        await requireIdle(model)
        #expect(directory.exists("文档/notes.pdf"))
        return (repository, model)
    }

    @Test("外接盘重新挂载后设备号变了：始终忽略、不自动整理、还原和整理记录都照常")
    func deviceIDChangeKeepsIgnoreRestoreAndHistory() async throws {
        let directory = try TestDirectory(name: "remount-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let (repository, first) = try await preparedSnapshot(directory)
        let originalGrantID = try #require(first.grant?.id)
        let realIdentity = try #require(try FileInspection.version(at: directory.root).identity)

        // 模拟重新挂载：所有存下来的身份都变成另一个设备号，inode 不变。
        let stored = snapshotWithDevice(await repository.snapshot(), deviceID: realIdentity.deviceID + 7)
        let remounted = InMemoryRepository(stored)
        let model = makeModel(settings: .default, repository: remounted)

        await model.bootstrap()
        await requireIdle(model)

        // 授权 ID 没变，历史还在。
        #expect(model.grant?.id == originalGrantID)
        #expect(model.records.count == 1)
        // 「始终忽略」「不自动整理」照旧。
        let taxes = try #require(model.reviewItems.first { $0.file.displayName == "taxes.pdf" })
        #expect(taxes.suppression == .ignore)
        let plan = try #require(model.reviewItems.first { $0.file.displayName == "plan.pdf" })
        #expect(plan.isNoAutoSort)
        // 归档记录仍然可以恢复，而不是「已被替换」。
        let candidate = try #require(model.restoreCandidates.first)
        #expect(candidate.availability.isAvailable, "\(candidate.availability)")

        // 换身份可以重复执行：第二次什么都不改。
        let afterFirst = await remounted.snapshot()
        #expect(await model.reconcileVolumeIdentityIfNeeded())
        #expect(await remounted.snapshot() == afterFirst)
        // 存下来的身份已经是新的设备号。
        #expect(afterFirst.grants.first?.rootIdentity == realIdentity)
        #expect(afterFirst.files.allSatisfy { $0.version.identity.deviceID == realIdentity.deviceID })

        // 撤销「始终忽略」也照常：撤掉之后这个文件就不再被忽略。
        let refreshed = try #require(model.reviewItems.first { $0.file.displayName == "taxes.pdf" })
        await model.clearDecision(for: refreshed)
        await model.waitUntilIdle()
        #expect(model.reviewItems.first { $0.file.displayName == "taxes.pdf" }?.suppression == nil)
    }

    @Test("盘重新插过之后手动重新授权：旧记录的设备号一起换，忽略和恢复都还在")
    func reauthorizingAfterRemountRemapsRecords() async throws {
        let directory = try TestDirectory(name: "remount-reauth-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let (repository, first) = try await preparedSnapshot(directory)
        let originalGrantID = try #require(first.grant?.id)
        let realIdentity = try #require(try FileInspection.version(at: directory.root).identity)
        let stored = snapshotWithDevice(await repository.snapshot(), deviceID: realIdentity.deviceID + 7)
        let remounted = InMemoryRepository(stored)
        let model = makeModel(settings: .default, repository: remounted)

        // 没有经过启动时的核对，用户直接重新选了同一个文件夹。
        await model.authorize(url: directory.root)
        await model.waitUntilIdle()

        #expect(model.grant?.id == originalGrantID)
        let after = await remounted.snapshot()
        #expect(after.grants.first?.rootIdentity == realIdentity)
        #expect(after.files.allSatisfy { $0.version.identity.deviceID == realIdentity.deviceID })
        #expect(after.decisions.allSatisfy { $0.fileVersion.identity.deviceID == realIdentity.deviceID })
        let taxes = try #require(model.reviewItems.first { $0.file.displayName == "taxes.pdf" })
        #expect(taxes.suppression == .ignore)
        let candidate = try #require(model.restoreCandidates.first)
        #expect(candidate.availability.isAvailable, "\(candidate.availability)")
    }

    @Test("换设备号写不进去：明确报存储问题，记录一个字节都不改，也不继续扫描")
    func failedRemapIsReportedAndChangesNothing() async throws {
        let directory = try TestDirectory(name: "remap-fail-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let realIdentity = try #require(try FileInspection.version(at: directory.root).identity)
        let staleIdentity = FileIdentity(deviceID: realIdentity.deviceID + 7, fileID: realIdentity.fileID)
        var snapshot = RepositorySnapshot()
        snapshot.grants = [DirectoryGrant(
            bookmark: Data(), displayPath: directory.root.path, rootIdentity: staleIdentity,
            createdAt: Date(), lastVerifiedAt: Date(), status: .active,
            volumeUUID: FileInspection.volumeUUID(at: directory.root)
        )]
        let repository = InMemoryRepository(snapshot)
        repository.failWrites = true

        // 换不进去就按旧设备号合并，会把每个文件当成「另一个文件」，
        // 所以这一轮不扫描、也不产生整理建议。
        let bootModel = makeModel(settings: .default, repository: repository)
        await bootModel.bootstrap()
        await bootModel.waitUntilIdle()
        #expect(bootModel.reviewItems.isEmpty)
        #expect(bootModel.banner?.level == .error)
        #expect(bootModel.banner?.text.contains("没能更新") == true)
        #expect(await bootModel.reconcileVolumeIdentityIfNeeded() == false)
        // 状态原样保留：没有只换一半。
        #expect(await repository.snapshot() == snapshot)
    }

    @Test("卷 UUID 不同（换了一块盘）：绝不换算设备号，旧记录不会被当成这个文件夹的")
    func differentVolumeIsNeverRemapped() async throws {
        let directory = try TestDirectory(name: "other-volume-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let (repository, first) = try await preparedSnapshot(directory)
        let realIdentity = try #require(try FileInspection.version(at: directory.root).identity)

        var stored = snapshotWithDevice(await repository.snapshot(), deviceID: realIdentity.deviceID + 7)
        // 另一块盘：UUID 对不上。
        for index in stored.grants.indices where stored.grants[index].id == first.grant?.id {
            stored.grants[index].volumeUUID = "00000000-0000-0000-0000-000000000000"
        }
        let otherVolume = InMemoryRepository(stored)
        let model = makeModel(settings: .default, repository: otherVolume)

        await model.bootstrap()
        await requireIdle(model)

        // 没有换算：存下来的身份原样保留。
        let after = await otherVolume.snapshot()
        #expect(after.grants.first?.rootIdentity?.deviceID == realIdentity.deviceID + 7)
        #expect(after.records.first?.versionAfter?.identity.deviceID == realIdentity.deviceID + 7)
        // 旧记录不会被冒充成这块盘上的文件：恢复入口明确不可用，而不是按错的依据搬动文件。
        #expect(model.restoreCandidates.allSatisfy { !$0.availability.isAvailable })
    }

    // MARK: 文件夹改名、同路径换文件夹

    @Test("文件夹改名后重新授权：沿用原授权，整理记录和恢复入口都还在")
    func renamedFolderKeepsHistory() async throws {
        let directory = try TestDirectory(name: "rename-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let renamed = directory.root.deletingLastPathComponent()
            .appendingPathComponent("TidyMacTests-renamed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: renamed) }

        try directory.writeFile("notes.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)
        await model.authorize(url: directory.root)
        let originalID = try #require(model.grant?.id)
        await scan(model)
        let notes = try #require(model.reviewItems.first { $0.file.displayName == "notes.pdf" })
        let archive = try model.makePlan(
            action: .archive,
            selectedIDs: [notes.id],
            categoryOverrides: [notes.id: FileKind.documents.categoryID]
        )
        _ = await model.execute(archive)
        await requireIdle(model)
        #expect(model.records.count == 1)

        // 改名：书签过期，用户要重新选择，而路径已经变了。
        try FileManager.default.moveItem(at: directory.root, to: renamed)
        await model.authorize(url: renamed)

        #expect(model.grant?.id == originalID)
        #expect(model.grant?.displayPath == renamed.path)
        #expect(model.records.count == 1)
        await requireIdle(model)
        #expect(model.restoreCandidates.contains { $0.availability.isAvailable })
    }

    @Test("重新授权没认出同一个文件夹时：历史页要说记录还在，而不是说「还没有整理记录」")
    func historyPointsAtRecordsInOtherGrants() async throws {
        let directory = try TestDirectory(name: "other-records-\(UUID().uuidString)")
        defer { directory.cleanup() }
        // 另一个授权下有一条整理记录；当前目录一条都没有。
        let otherGrantID = UUID()
        let identity = FileIdentity(deviceID: 1, fileID: 9)
        let version = FileVersion(
            identity: identity, size: 1,
            modifiedAt: Date(timeIntervalSince1970: 1_790_000_000),
            statusChangedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        let repository = InMemoryRepository()
        try await repository.upsertGrant(DirectoryGrant(
            id: otherGrantID, bookmark: Data(), displayPath: "/Volumes/Elsewhere",
            rootIdentity: identity, createdAt: Date(), status: .active
        ))
        try await repository.appendRecord(OperationRecord(
            planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: otherGrantID, action: .archive,
            originalRelativePath: "old.pdf", originalDisplayName: "old.pdf",
            resultingRelativePath: "文档/old.pdf", resultingTrashPath: nil,
            versionBefore: version, versionAfter: version, categoryID: "documents",
            status: .succeeded, issue: nil, recordedAt: Date()
        ))
        let model = makeModel(settings: .default, repository: repository)

        await model.authorize(url: directory.root)
        await model.waitUntilIdle()

        #expect(model.records.isEmpty)
        #expect(model.hasRecordsInOtherGrants)
    }

    @Test("同一路径换成另一个文件夹：自动整理的同意被清掉，不会在没有预览的情况下搬走新文件夹里的文件")
    func samePathDifferentFolderResetsConsent() async throws {
        let directory = try TestDirectory(name: "same-path-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("new.pdf", daysAgo: 30)
        // 另一个文件夹的身份：假装这个路径以前授权过的是它。
        let other = try TestDirectory(name: "same-path-old-\(UUID().uuidString)")
        defer { other.cleanup() }
        let otherIdentity = try #require(try FileInspection.version(at: other.root).identity)
        let currentIdentity = try #require(try FileInspection.version(at: directory.root).identity)
        let volume = FileInspection.volumeUUID(at: directory.root)
        #expect(otherIdentity.fileID != currentIdentity.fileID)

        var stored = settings(enabled: true)
        stored.autoSortConsentPath = directory.root.path
        let oldGrantID = UUID()
        let repository = InMemoryRepository()
        try await repository.upsertGrant(DirectoryGrant(
            id: oldGrantID,
            bookmark: Data(),
            displayPath: directory.root.path,
            rootIdentity: otherIdentity,
            createdAt: Date().addingTimeInterval(-86_400),
            lastVerifiedAt: Date().addingTimeInterval(-86_400),
            status: .removed,
            volumeUUID: volume
        ))
        let model = makeModel(settings: stored, repository: repository)

        await model.authorize(url: directory.root)

        // 身份已知且不同：新建授权、清掉同意，先问再预览。
        #expect(model.grant?.id != oldGrantID)
        #expect(model.needsAutoSortChoice)
        #expect(!model.isAutoSortActive)
        #expect(model.settings.autoSortConsentPath == nil)
        await scan(model)
        #expect(directory.exists("new.pdf"))
        #expect(!directory.exists("文档/new.pdf"))
    }

    @Test("授权确认框按状态选文案：同意会沿用时说明会自动移动，否则仍说会先问")
    func consentSurvivesOnlyForTheSameFolder() async throws {
        let directory = try TestDirectory(name: "confirm-\(UUID().uuidString)")
        let other = try TestDirectory(name: "confirm-other-\(UUID().uuidString)")
        defer { directory.cleanup(); other.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()

        // 同一个文件夹重新授权：同意会沿用，确认框要如实说明会直接移动。
        #expect(model.autoSortConsentSurvives(for: directory.root))
        #expect(DirectoryPicker.consentStatement(for: directory.root, model: model).contains("直接移入"))
        // 别的目录：同意不沿用，仍然说「移动前都会先问」。
        #expect(!model.autoSortConsentSurvives(for: other.root))
        #expect(DirectoryPicker.consentStatement(for: other.root, model: model).contains("都会先问你"))
        // 关掉自动整理之后也不再沿用。
        await model.chooseAutoSort(false)
        #expect(!model.autoSortConsentSurvives(for: directory.root))
        #expect(DirectoryPicker.consentStatement(for: directory.root, model: model).contains("都会先问你"))
    }

    @Test("缺少卷 UUID 的旧授权：另一块盘复用设备号且路径不同时不认领；同路径或书签指向新路径才认领")
    func legacyGrantWithoutVolumeUUIDDoesNotHijackOtherDisk() async throws {
        let directory = try TestDirectory(name: "legacy-disk-b-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let currentIdentity = try #require(try FileInspection.version(at: directory.root).identity)
        let currentVolume = FileInspection.volumeUUID(at: directory.root)
        let legacyID = UUID()
        let legacy = DirectoryGrant(
            id: legacyID,
            bookmark: Data(),
            displayPath: "/Volumes/DiskA",
            rootIdentity: currentIdentity,
            createdAt: Date().addingTimeInterval(-86_400),
            lastVerifiedAt: Date().addingTimeInterval(-86_400),
            status: .removed,
            volumeUUID: nil
        )
        let fresh = DirectoryGrant(
            bookmark: Data(),
            displayPath: directory.root.path,
            rootIdentity: currentIdentity,
            createdAt: Date(),
            lastVerifiedAt: Date(),
            status: .active,
            volumeUUID: currentVolume
        )

        // 另一路径、无卷 UUID、空书签：即使 inode 与设备号相同，也不能算同一个目录。
        #expect(!AppModel.sameFolder(legacy, as: fresh))
        // 同路径时仍算同一个目录（保留旧版无 UUID 授权）。
        var samePathLegacy = legacy
        samePathLegacy.displayPath = directory.root.path
        #expect(AppModel.sameFolder(samePathLegacy, as: fresh))

        // authorize 也不会把 DiskA 的旧授权 ID 和历史挪到新目录上。
        let repository = InMemoryRepository()
        try await repository.upsertGrant(legacy)
        let model = makeModel(settings: .default, repository: repository)
        await model.authorize(url: directory.root)
        #expect(model.grant?.id != legacyID)
        #expect(model.grant?.displayPath == directory.root.path)

        // 旧授权书签非空且能解析到改名后的新路径：仍认作同一个目录。
        let renamed = directory.root.deletingLastPathComponent()
            .appendingPathComponent("TidyMacTests-legacy-renamed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: renamed) }
        if let bookmark = try? directory.root.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            try FileManager.default.moveItem(at: directory.root, to: renamed)
            let renamedFresh = DirectoryGrant(
                bookmark: Data(),
                displayPath: renamed.path,
                rootIdentity: try #require(try FileInspection.version(at: renamed).identity),
                createdAt: Date(),
                lastVerifiedAt: Date(),
                status: .active,
                volumeUUID: FileInspection.volumeUUID(at: renamed)
            )
            let legacyWithBookmark = DirectoryGrant(
                id: UUID(),
                bookmark: bookmark,
                displayPath: directory.root.path,
                rootIdentity: currentIdentity,
                createdAt: Date().addingTimeInterval(-86_400),
                lastVerifiedAt: Date().addingTimeInterval(-86_400),
                status: .active,
                volumeUUID: nil
            )
            #expect(AppModel.sameFolder(legacyWithBookmark, as: renamedFresh))
        }
    }

    @Test("同一路径留有旧的已移除授权行：重新授权当前目录不会误清自动整理同意")
    func stalePathRowDoesNotClearAutoSortConsent() async throws {
        let directory = try TestDirectory(name: "stale-row-\(UUID().uuidString)")
        let other = try TestDirectory(name: "stale-row-other-\(UUID().uuidString)")
        defer { directory.cleanup(); other.cleanup() }
        let currentIdentity = try #require(try FileInspection.version(at: directory.root).identity)
        let otherIdentity = try #require(try FileInspection.version(at: other.root).identity)
        let volume = FileInspection.volumeUUID(at: directory.root)

        var stored = settings(enabled: true)
        stored.autoSortConsentPath = directory.root.path
        let currentGrantID = UUID()
        let repository = InMemoryRepository()
        // 旧行：同一路径上曾经授权过的另一个文件夹。
        try await repository.upsertGrant(DirectoryGrant(
            id: UUID(),
            bookmark: Data(),
            displayPath: directory.root.path,
            rootIdentity: otherIdentity,
            createdAt: Date().addingTimeInterval(-172_800),
            lastVerifiedAt: Date().addingTimeInterval(-172_800),
            status: .removed,
            volumeUUID: volume
        ))
        // 当前行：现在正在使用的这个文件夹。
        try await repository.upsertGrant(DirectoryGrant(
            id: currentGrantID,
            bookmark: Data(),
            displayPath: directory.root.path,
            rootIdentity: currentIdentity,
            createdAt: Date().addingTimeInterval(-86_400),
            lastVerifiedAt: Date().addingTimeInterval(-3_600),
            status: .active,
            volumeUUID: volume
        ))
        let model = makeModel(settings: stored, repository: repository)
        await model.bootstrap()
        await model.waitUntilIdle()

        // 确认框与 authorize 结论一致：同意仍保留。
        #expect(model.grant?.id == currentGrantID)
        #expect(model.autoSortConsentSurvives(for: directory.root))
        await model.authorize(url: directory.root)
        #expect(model.grant?.id == currentGrantID)
        #expect(model.isAutoSortActive)
        #expect(model.settings.autoSortConsentPath == directory.root.path)
    }

    @Test("卷设备号换算失败后：不再显示一切正常；自动扫描不重试不弹窗，手动重新检查会重试")
    func volumeMismatchShowsUnknownAndManualScanRetries() async throws {
        let directory = try TestDirectory(name: "mismatch-unknown-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let repository = InMemoryRepository()
        let model = makeModel(settings: .default, repository: repository)
        await model.authorize(url: directory.root)
        await scan(model)
        #expect(MenuBarStatusContent.from(model).headline == .clean)

        // 模拟外接盘重新挂载后设备号变化，且此时保存失败。
        var grant = try #require(model.grant)
        let realIdentity = try #require(try FileInspection.version(at: directory.root).identity)
        grant.rootIdentity = FileIdentity(deviceID: realIdentity.deviceID + 7, fileID: realIdentity.fileID)
        try await repository.upsertGrant(grant)
        repository.failWrites = true
        await model.refreshFromRepository()
        #expect(model.banner?.level == .error)

        // 自动扫描：记为失败（不再显示 .clean），也不重复弹提示。
        model.banner = nil
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.banner == nil)
        #expect(model.lastScanIssue == .failed)
        #expect(MenuBarStatusContent.from(model).notice == .scanFailed)
        #expect(MenuBarStatusContent.from(model).headline == .unknown)
        #expect(ReviewEmptyState.from(model) == .unconfirmed(.scanFailed))

        // 手动重新检查且仍写失败：会再试一次并重新提示，且仍保持未知状态。
        model.startScan(userInitiated: true)
        await model.waitUntilIdle()
        #expect(model.banner?.level == .error)
        #expect(model.banner?.text.contains("重新检查") == true)
        #expect(model.lastScanIssue == .failed)
        #expect(MenuBarStatusContent.from(model).headline == .unknown)

        // 存储恢复后用户点重新检查：换算成功、清掉旧错误提示并恢复正常扫描。
        repository.failWrites = false
        model.startScan(userInitiated: true)
        await requireIdle(model)
        #expect(model.banner == nil)
        #expect(model.lastScanIssue == nil)
        #expect(MenuBarStatusContent.from(model).headline == .clean)
        #expect(model.grant?.rootIdentity == realIdentity)
    }

    @Test("卷设备号重试成功时，不会误清掉后来出现的其他提示条")
    func volumeMismatchRetryPreservesUnrelatedBanner() async throws {
        let directory = try TestDirectory(name: "mismatch-banner-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let repository = InMemoryRepository()
        let model = makeModel(settings: .default, repository: repository)
        await model.authorize(url: directory.root)
        await scan(model)

        var grant = try #require(model.grant)
        let realIdentity = try #require(try FileInspection.version(at: directory.root).identity)
        grant.rootIdentity = FileIdentity(deviceID: realIdentity.deviceID + 7, fileID: realIdentity.fileID)
        try await repository.upsertGrant(grant)
        repository.failWrites = true
        await model.refreshFromRepository()
        #expect(model.banner?.level == .error)

        let unrelated = AppModel.Banner(level: .warning, text: "另一条提示")
        model.banner = unrelated
        repository.failWrites = false
        model.startScan(userInitiated: true)
        await requireIdle(model)
        #expect(model.banner?.id == unrelated.id)
        #expect(model.grant?.rootIdentity == realIdentity)
    }
}

/// 计数的假个人文件夹访问层：检查每次 `beginHome()` 都成对 `end()`。
private final class CountingHomeAccess: DevRootAccessing, @unchecked Sendable {
    private let lock = NSLock()
    let home: URL
    private var _hasAccess: Bool
    private var _beginCount = 0
    private var _endCount = 0

    init(home: URL, hasAccess: Bool = true) {
        self.home = home
        self._hasAccess = hasAccess
    }

    var hasHomeAccess: Bool { lock.withLock { _hasAccess } }
    var beginCount: Int { lock.withLock { _beginCount } }
    var endCount: Int { lock.withLock { _endCount } }

    func setAccess(_ value: Bool) {
        lock.withLock { _hasAccess = value }
    }

    func grantedRoots() -> Set<DevRoot> {
        hasHomeAccess ? Set(DevRoot.allCases) : []
    }

    func begin(_ root: DevRoot) -> (url: URL, end: @Sendable () -> Void)? { nil }

    func beginHome() -> (url: URL, end: @Sendable () -> Void)? {
        let allowed = lock.withLock { () -> Bool in
            guard _hasAccess else { return false }
            _beginCount += 1
            return true
        }
        guard allowed else { return nil }
        return (home, { [weak self] in
            self?.lock.withLock { self?._endCount += 1 }
        })
    }
}

/// 可单独控制「恢复试开」和「扫描打开」的访问层，用来验证只试恢复一次、不会循环。
private final class OneShotRecoveryAccess: DirectoryAccessing, @unchecked Sendable {
    private let lock = NSLock()
    var failScan = false
    var failRecoveryProbe = false
    var recoveryDate: Date?
    private var _probeSucceeded = false

    func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
        let shouldFail = lock.withLock { () -> Bool in
            if failRecoveryProbe { return true }
            if failScan {
                // 仅让 recoverGrantFromHome 构造的新授权（时间等于 recoveryDate）试开成功一次；
                // 之前的扫描和之后的重试扫描全部失败，以此验证最多恢复一次。
                if !_probeSucceeded, let recoveryDate, grant.lastVerifiedAt == recoveryDate {
                    _probeSucceeded = true
                    return false
                }
                return true
            }
            return false
        }
        if shouldFail { throw DirectoryAccessError.bookmarkStale }
        return try TemporaryDirectoryAccess().beginAccess(grant: grant)
    }
}

@MainActor
@Suite("个人文件夹授权与自动恢复")
struct HomeAccessOrganizeTests {
    private func makeHomeTree() throws -> (home: TestDirectory, sibling: TestDirectory) {
        let home = try TestDirectory(name: "home-picker-\(UUID().uuidString)")
        let sibling = try TestDirectory(name: "home-picker-\(UUID().uuidString)-other")
        // 确保 sibling 的路径与 home 有同名前缀，但不是子目录。
        let fm = FileManager.default
        let make = { (url: URL) throws in
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try make(home.url("Documents"))
        try make(home.url("Downloads"))
        // Desktop 故意不创建：验证常用文件夹不存在时不列。
        try make(home.url("Zebra"))
        try make(home.url("Alpha"))
        try make(home.url("Library"))
        try make(home.url("Applications"))
        try make(home.url("Public"))
        try make(home.url(".hidden"))
        try make(home.url("FakeApp.app"))
        try make(home.url("HiddenFlag"))
        chflags(home.url("HiddenFlag").path, UInt32(UF_HIDDEN))
        try fm.createSymbolicLink(at: home.url("SymLink"), withDestinationURL: home.url("Alpha"))
        try make(home.url("Alpha/Sub"))
        try fm.createSymbolicLink(at: home.url("MidLink"), withDestinationURL: home.url("Alpha"))
        try make(home.url("Library/Caches"))
        try make(sibling.url("Downloads"))
        return (home, sibling)
    }

    @Test("候选列表：常用文件夹顺序、缺失不列，排除符号链接、隐藏项、包和系统目录")
    func candidateListOrderAndExclusions() throws {
        let (home, sibling) = try makeHomeTree()
        defer { home.cleanup(); sibling.cleanup() }

        let candidates = OrganizeFolderRules.candidates(inHome: home.root)
        let folderNames = candidates.map { $0.url.lastPathComponent }
        #expect(folderNames == ["Downloads", "Documents", "Alpha", "Zebra"])
        #expect(candidates.prefix(2).allSatisfy { $0.isPreferred })
        #expect(candidates.dropFirst(2).allSatisfy { !$0.isPreferred })
    }

    @Test("个人文件夹边界：同名前缀兄弟目录、含 .. 的路径、~ 本身、~/Library、中间符号链接全部拒绝")
    func homeBoundaryRejectsEscapesAndExcludedPaths() throws {
        let (home, sibling) = try makeHomeTree()
        defer { home.cleanup(); sibling.cleanup() }
        // 构造严格同名前缀的兄弟路径：/tmp/xxx-a 与 /tmp/xxx-ab
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("TidyMacPrefix-\(UUID().uuidString)", isDirectory: true)
        let dirA = base.appendingPathComponent("a", isDirectory: true)
        let dirAB = base.appendingPathComponent("ab", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirAB.appendingPathComponent("Downloads"), withIntermediateDirectories: true)

        #expect(OrganizeFolderRules.validatedFolderInsideHome(dirAB.appendingPathComponent("Downloads"), home: dirA) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(home.root, home: home.root) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(URL(fileURLWithPath: home.url("Downloads").path + "/../Documents"), home: home.root) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(home.url("Library"), home: home.root) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(home.url("Library/Caches"), home: home.root) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(home.url(".hidden"), home: home.root) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(home.url("FakeApp.app"), home: home.root) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(home.url("HiddenFlag"), home: home.root) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(home.url("MidLink/Sub"), home: home.root) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(sibling.url("Downloads"), home: home.root) == nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(home.url("Downloads"), home: home.root) != nil)
        #expect(OrganizeFolderRules.validatedFolderInsideHome(home.url("Alpha/Sub"), home: home.root) != nil)
    }

    @Test("authorizeInsideHome：成功授权并配对结束会话；没有 ~ 授权时返回 false 且不改动现有授权")
    func authorizeInsideHomeSuccessAndMissingHomeAccess() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )

        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        let ok = await model.authorizeInsideHome(url: downloads)
        #expect(ok)
        #expect(model.grant?.displayPath == downloads.path)
        #expect(homeAccess.beginCount == 1)
        #expect(homeAccess.endCount == 1)

        // 失去 ~ 授权后尝试切换：返回 false，旧授权保持不变。
        homeAccess.setAccess(false)
        let originalID = model.grant?.id
        let documents = home.url("Documents").resolvingSymlinksInPath()
        let denied = await model.authorizeInsideHome(url: documents)
        #expect(!denied)
        #expect(model.grant?.id == originalID)
        #expect(model.grant?.displayPath == downloads.path)
        #expect(homeAccess.beginCount == homeAccess.endCount)
    }

    @Test("自动恢复：路径没变保留 ID 与自动整理同意；改名时清掉同意并提示新路径")
    func recoverGrantSamePathAndRenamed() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let repository = InMemoryRepository()
        let access = SwitchableStaleAccess()
        let model = AppModel(
            repository: repository,
            access: access,
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        await model.authorizeInsideHome(url: downloads)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()
        let original = try #require(model.grant)
        model.banner = nil

        // 路径没变：标记 stale 后恢复，保留 ID、createdAt 和自动整理同意，不弹提示。
        var stale = original
        stale.status = .stale
        try await repository.upsertGrant(stale)
        await model.refreshFromRepository()
        let recoveredSame = await model.recoverGrantFromHome()
        #expect(recoveredSame)
        #expect(model.grant?.id == original.id)
        #expect(model.grant?.createdAt == original.createdAt)
        #expect(model.grant?.status == .active)
        #expect(model.settings.autoSortEnabled)
        #expect(model.settings.autoSortConsentPath == original.displayPath)
        #expect(model.banner == nil)
        #expect(homeAccess.beginCount == homeAccess.endCount)

        // 改名（仍在 ~ 里，靠过期书签找到新路径）：保留 ID，清掉同意，提示新路径。
        let renamed = home.url("DownloadsRenamed").resolvingSymlinksInPath()
        try FileManager.default.moveItem(at: downloads, to: renamed)
        var staleRenamed = try #require(model.grant)
        staleRenamed.status = .stale
        try await repository.upsertGrant(staleRenamed)
        await model.refreshFromRepository()
        let recoveredRenamed = await model.recoverGrantFromHome()
        #expect(recoveredRenamed)
        #expect(model.grant?.id == original.id)
        #expect(model.grant?.displayPath == renamed.path)
        #expect(!model.settings.autoSortEnabled)
        #expect(model.settings.autoSortConsentPath == nil)
        #expect(model.banner?.text == "整理目录改名或移动过，已继续使用：\(renamed.path)")
        #expect(homeAccess.beginCount == homeAccess.endCount)
    }

    @Test("自动恢复：路径换成别的文件夹、没记身份、已移除、存盘失败时均不恢复")
    func recoverGrantRejectsUnsafeConditions() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let repository = InMemoryRepository()
        let access = OneShotRecoveryAccess()
        let model = AppModel(
            repository: repository,
            access: access,
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        await model.authorizeInsideHome(url: downloads)
        let original = try #require(model.grant)

        // 1. 没有 rootIdentity：不恢复。
        var noIdentity = original
        noIdentity.status = .stale
        noIdentity.rootIdentity = nil
        noIdentity.bookmark = Data()
        try await repository.upsertGrant(noIdentity)
        await model.refreshFromRepository()
        #expect(!(await model.recoverGrantFromHome()))

        // 2. 同一路径换成另一个文件夹（不同 inode）：不恢复。
        let movedAway = home.url("DownloadsOld")
        try FileManager.default.moveItem(at: downloads, to: movedAway)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var replacedGrant = original
        replacedGrant.status = .stale
        replacedGrant.bookmark = Data()
        try await repository.upsertGrant(replacedGrant)
        await model.refreshFromRepository()
        #expect(!(await model.recoverGrantFromHome()))

        // 恢复原文件夹以便继续测试 3、4、5。
        try FileManager.default.removeItem(at: downloads)
        try FileManager.default.moveItem(at: movedAway, to: downloads)
        var validStale = original
        validStale.status = .stale
        try await repository.upsertGrant(validStale)
        await model.refreshFromRepository()

        // 3. 新书签试开失败：不换。
        access.failRecoveryProbe = true
        #expect(!(await model.recoverGrantFromHome()))
        #expect(model.grant?.status == .stale)
        access.failRecoveryProbe = false

        // 4. 存盘失败：不换。
        repository.failWrites = true
        #expect(!(await model.recoverGrantFromHome()))
        #expect(model.grant?.status == .stale)
        repository.failWrites = false

        // 5. 用户主动移除授权后：绝不因为有 ~ 授权就自动恢复。
        await model.removeGrant()
        #expect(model.grant == nil)
        #expect(!(await model.recoverGrantFromHome()))
        #expect(homeAccess.beginCount == homeAccess.endCount)
    }

    @Test("扫描遇到 DirectoryAccessError 时最多自动恢复一次，不会来回循环")
    func scanRecoversAtMostOnce() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let clock = MutableDateProvider(Date(timeIntervalSince1970: 1_800_000_000))
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let access = OneShotRecoveryAccess()
        let model = AppModel(
            repository: InMemoryRepository(),
            access: access,
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            clock: clock,
            automaticallyBootstrap: false
        )
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        await model.authorizeInsideHome(url: downloads)
        let beginBefore = homeAccess.beginCount

        clock.advance(by: 60)
        access.recoveryDate = clock.now
        access.failScan = true
        model.startScan()
        await model.waitUntilIdle()

        #expect(homeAccess.beginCount - beginBefore == 1)
        #expect(homeAccess.beginCount == homeAccess.endCount)
        #expect(model.grant?.status == .stale)
    }

    @Test("目录选择窗口模型：授权 ~ 成功后切换状态，默认不选，处理与失败流程正确")
    func pickerModelStateTransitions() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: false)
        var grantResult = false
        var authorizedCount = 0
        var fallbackReason: String?
        var closedCount = 0
        var busy = false
        var authorizeShouldSucceed = true

        let picker = OrganizeFolderPickerModel(
            homeAccess: homeAccess,
            currentGrantPath: home.url("Downloads").path,
            requestHome: {
                if grantResult { homeAccess.setAccess(true) }
                return grantResult
            },
            authorizeFolder: { _ in authorizeShouldSucceed },
            isBusy: { busy },
            consentText: { url in "consent:\(url.lastPathComponent)" },
            onAuthorized: { authorizedCount += 1 },
            onFallbackToSystemPanel: { reason in fallbackReason = reason },
            onClose: { closedCount += 1 }
        )

        #expect(picker.phase == .needsHomeAccess)
        #expect(!picker.canConfirm)

        // 取消/失败留在未授权状态。
        await picker.grantHome()
        #expect(picker.phase == .needsHomeAccess)

        // 授权成功后直接切换到选目录状态，默认不选中任何一项。
        grantResult = true
        await picker.grantHome()
        #expect(picker.phase == .choosingFolder)
        #expect(picker.selectedURL == nil)
        #expect(!picker.canConfirm)
        let downloads = try #require(picker.candidates.first)
        #expect(picker.isCurrent(downloads))

        // 选中后展示同意说明并允许确认。
        picker.selectedURL = downloads.url
        #expect(picker.canConfirm)
        #expect(picker.selectedConsentStatement == "consent:Downloads")

        // 正忙时拒绝确认并说明原因。
        busy = true
        #expect(!(await picker.confirmSelection()))
        #expect(picker.errorMessage == "正在整理文件，请完成后再选择目录。")
        #expect(closedCount == 0)
        picker.chooseWithSystemPanel()
        #expect(picker.errorMessage == "正在整理文件，请完成后再选择目录。")
        #expect(closedCount == 0)
        #expect(fallbackReason == nil)
        busy = false

        // 刷新：~ 仍有效且已选目录仍在时保留选中项；目录消失或移除 ~ 时清掉。
        picker.refresh()
        #expect(picker.phase == .choosingFolder)
        #expect(picker.selectedURL == downloads.url)
        homeAccess.setAccess(false)
        picker.refresh()
        #expect(picker.phase == .needsHomeAccess)
        #expect(picker.selectedURL == nil)
        homeAccess.setAccess(true)
        picker.refresh()
        #expect(picker.phase == .choosingFolder)
        picker.selectedURL = downloads.url

        // 授权成功：关窗口并触发扫描回调。
        #expect(await picker.confirmSelection())
        #expect(closedCount == 1)
        #expect(authorizedCount == 1)

        // 授权失败：说明原因并退回系统选择窗口。
        authorizeShouldSucceed = false
        #expect(!(await picker.confirmSelection()))
        #expect(closedCount == 2)
        #expect(fallbackReason != nil)
        #expect(homeAccess.beginCount == homeAccess.endCount)
    }

    // MARK: 审查修复回归测试

    @Test("自动恢复：路径没变但设备号变了时，记录和决定的设备号都换成新的，受保护的文件不会被自动整理")
    func recoverGrantSamePathRemapsDeviceID() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        try Data("keep".utf8).write(to: downloads.appendingPathComponent("keep.pdf"))
        try Data("move".utf8).write(to: downloads.appendingPathComponent("move.pdf"))
        let oldDate = Date().addingTimeInterval(-30 * 86_400)
        for name in ["keep.pdf", "move.pdf"] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: downloads.appendingPathComponent(name).path)
        }

        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let repository = InMemoryRepository()
        let model = AppModel(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.authorizeInsideHome(url: downloads)
        model.startScan()
        await model.waitUntilIdle()

        let keepItem = try #require(model.reviewItems.first { $0.file.displayName == "keep.pdf" })
        await model.applyDecision(.noAutoSort, to: keepItem)
        let moveItem = try #require(model.reviewItems.first { $0.file.displayName == "move.pdf" })
        let movePlan = try model.makePlan(action: .archive, selectedIDs: [moveItem.id], categoryOverrides: [moveItem.id: FileKind.documents.categoryID])
        _ = await model.execute(movePlan)
        await model.chooseAutoSort(true)
        await model.waitUntilIdle()

        let original = try #require(model.grant)
        let realIdentity = try #require(original.rootIdentity)
        let fakeOldDeviceID = realIdentity.deviceID ^ 0x5555

        // 模拟重启后挂载设备号变了：把仓储里的授权、文件、决定和记录都改成旧设备号，并标为 stale。
        _ = try await repository.remapDeviceID(grantID: original.id, from: realIdentity.deviceID, to: fakeOldDeviceID)
        var stale = try #require(await repository.snapshot().grants.first { $0.id == original.id })
        stale.status = .stale
        try await repository.upsertGrant(stale)
        await model.refreshFromRepository()

        // 换算失败时返回 false 且不修改内存里的授权。
        repository.failWrites = true
        #expect(!(await model.recoverGrantFromHome()))
        #expect(model.grant?.status == .stale)
        #expect(model.grant?.rootIdentity?.deviceID == fakeOldDeviceID)
        repository.failWrites = false

        // 恢复成功：记录与决定的设备号都换成真实设备号，内存中已刷新。
        #expect(await model.recoverGrantFromHome())
        #expect(model.grant?.status == .active)
        #expect(model.grant?.rootIdentity?.deviceID == realIdentity.deviceID)
        let snap = await repository.snapshot()
        let keepDecision = try #require(snap.decisions.first { $0.fileID == keepItem.file.id && $0.kind == .noAutoSort })
        #expect(keepDecision.fileVersion.identity.deviceID == realIdentity.deviceID)
        #expect(!model.records.isEmpty)
        #expect(model.records.allSatisfy { $0.versionBefore.identity.deviceID == realIdentity.deviceID })
        #expect(model.reviewItems.first { $0.file.displayName == "keep.pdf" }?.isNoAutoSort == true)

        // 再扫描并自动整理：受「不自动整理」保护的 keep.pdf 必须留在顶层。
        model.startScan()
        await model.waitUntilIdle()
        #expect(FileManager.default.fileExists(atPath: downloads.appendingPathComponent("keep.pdf").path))
        #expect(!FileManager.default.fileExists(atPath: downloads.appendingPathComponent("文档/keep.pdf").path))
    }

    @Test("恢复成功后重新开始监视目录：扫描失败恢复和定时重试后，目录事件都会触发扫描")
    func recoveryRestartsDirectoryWatcher() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        let clock = MutableDateProvider(Date(timeIntervalSince1970: 1_800_000_000))
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let repository = InMemoryRepository()
        let watcher = ManualDirectoryWatcher()
        let access = OneShotScanFailThenRecoverAccess()
        let model = AppModel(
            repository: repository,
            access: access,
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: watcher,
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            clock: clock,
            automaticallyBootstrap: false
        )
        await model.authorizeInsideHome(url: downloads)
        await model.bootstrap()
        await model.waitUntilIdle()

        // 入口 1：扫描失败时自动恢复，恢复后监视器必须重新启动。
        watcher.stop()
        #expect(!watcher.isRunning)
        let startsBeforeScanRecovery = watcher.startCount
        let homeBeginsBeforeScanRecovery = homeAccess.beginCount
        let staleForScan = try #require(model.grant)
        clock.advance(by: 60)
        access.failGrant(staleForScan)
        model.startScan()
        await model.waitUntilIdle()
        #expect(homeAccess.beginCount > homeBeginsBeforeScanRecovery)
        #expect(model.grant?.status == .active)
        #expect(watcher.isRunning)
        #expect(watcher.startCount > startsBeforeScanRecovery)

        // 发出目录事件，确认新监视器确实能触发扫描。
        let completedBeforeEvent1 = model.scansCompleted
        watcher.emit(WatchEvent(requiresFullRescan: true, isOwnArchiveChange: false, changedPaths: ["new.pdf"]))
        try await awaitCondition("扫描失败恢复后的目录事件触发扫描") {
            await model.scansCompleted > completedBeforeEvent1
        }
        await model.waitUntilIdle()

        // 入口 2：定时重试（retryAccessIfNeeded）恢复后，监视器同样要重新启动。
        var stale = try #require(model.grant)
        stale.status = .stale
        stale.bookmark = Data()
        try await repository.upsertGrant(stale)
        await model.refreshFromRepository()
        watcher.stop()
        #expect(!watcher.isRunning)
        let startsBeforeRetry = watcher.startCount
        let homeBeginsBeforeRetry = homeAccess.beginCount
        clock.advance(by: 60)
        access.failGrant(stale)
        await model.retryAccessIfNeeded()
        await model.waitUntilIdle()
        #expect(homeAccess.beginCount > homeBeginsBeforeRetry)
        #expect(model.grant?.status == .active)
        #expect(watcher.isRunning)
        #expect(watcher.startCount > startsBeforeRetry)

        let completedBeforeEvent2 = model.scansCompleted
        watcher.emit(WatchEvent(requiresFullRescan: true, isOwnArchiveChange: false, changedPaths: ["another.pdf"]))
        try await awaitCondition("定时重试恢复后的目录事件触发扫描") {
            await model.scansCompleted > completedBeforeEvent2
        }
        await model.waitUntilIdle()
    }

    @Test("恢复或重新激活成功后只清掉「无法访问该目录」提示，不误清其他提示")
    func recoveryClearsOnlyUnavailableGrantBanner() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: false)
        let repository = InMemoryRepository()
        let access = SwitchableStaleAccess()
        let model = AppModel(
            repository: repository,
            access: access,
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.authorize(url: downloads)

        // 先让扫描失败产生「无法访问该目录」提示。
        access.isStale = true
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.grant?.status == .stale)
        #expect(model.banner?.text == "无法访问该目录，请重新授权后再整理。")

        // 通过 ~ 恢复成功后，这条提示被清掉。
        access.isStale = false
        homeAccess.setAccess(true)
        #expect(await model.recoverGrantFromHome())
        #expect(model.banner == nil)

        // 再产生一次不可用提示，但之后被其他提示替换：恢复后不能清掉别人的提示。
        access.isStale = true
        model.startScan()
        await model.waitUntilIdle()
        model.banner = AppModel.Banner(level: .error, text: "其他错误提示")
        access.isStale = false
        homeAccess.setAccess(true)
        #expect(await model.recoverGrantFromHome())
        #expect(model.banner?.text == "其他错误提示")

        // reactivateGrantIfAccessible() 成功时同样只清掉不可用提示。
        homeAccess.setAccess(false)
        access.isStale = true
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.banner?.text == "无法访问该目录，请重新授权后再整理。")
        access.isStale = false
        await model.retryAccessIfNeeded()
        #expect(model.grant?.status == .active)
        #expect(model.banner == nil)
    }

    @Test("扫描失败走改名恢复但重新授权失败时，仍把授权标为不可用；外部取消扫描时不误标")
    func renamedRecoveryFailureMarksGrantUnavailableUnlessCancelled() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        let renamed = home.url("DownloadsRenamed").resolvingSymlinksInPath()
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let baseRepo = InMemoryRepository()
        let gatedRepo = GatedGrantRepository(base: baseRepo)
        let access = SwitchableStaleAccess()
        let model = AppModel(
            repository: gatedRepo,
            access: access,
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.authorizeInsideHome(url: downloads)
        // 改名但保留原书签：扫描会失败并进入改名恢复分支。
        try FileManager.default.moveItem(at: downloads, to: renamed)

        // 1. 改名分支里的 performAuthorize 失败（upsertGrant 抛出）：授权仍应标为 stale。
        access.isStale = true
        gatedRepo.failNextUpsert = true
        model.startScan()
        await model.waitUntilIdle()
        #expect(model.grant?.status == .stale)
        #expect(model.banner?.text == "无法访问该目录，请重新授权后再整理。")

        // 恢复为 active 再测「用户在此期间取消扫描」。
        var activeGrant = try #require(model.grant)
        activeGrant.status = .active
        try await baseRepo.upsertGrant(activeGrant)
        await model.refreshFromRepository()

        // 2. 改名分支正在等待 upsertGrant 时用户取消扫描，然后 upsertGrant 失败：不应误标 stale。
        gatedRepo.pauseNextUpsert = true
        gatedRepo.failNextUpsert = true
        model.startScan()
        try await awaitCondition("等待进入改名恢复的 upsertGrant") { gatedRepo.upsertEntered }
        model.cancelScan()
        gatedRepo.releaseUpsert()
        await model.waitUntilIdle()
        #expect(model.grant?.status == .active)
    }

    @Test("恢复进行到一半时移除授权：会等恢复结束后再移除，最终没有活动授权且监视器已停止")
    func removeGrantWaitsForInFlightRecovery() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let baseRepo = InMemoryRepository()
        let gatedRepo = GatedGrantRepository(base: baseRepo)
        let watcher = ManualDirectoryWatcher()
        let model = AppModel(
            repository: gatedRepo,
            access: TemporaryDirectoryAccess(),
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: watcher,
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.authorizeInsideHome(url: downloads)
        var stale = try #require(model.grant)
        stale.status = .stale
        try await baseRepo.upsertGrant(stale)
        await model.refreshFromRepository()

        gatedRepo.pauseNextUpsert = true
        let recoverTask = Task { await model.recoverGrantFromHome() }
        try await awaitCondition("等待恢复进入 upsertGrant") { gatedRepo.upsertEntered }

        let removeTask = Task { await model.removeGrant() }
        // 给 removeTask 机会挂到等待队列上（一旦它完成说明没有等待）。
        await Task.yield()
        gatedRepo.releaseUpsert()

        let recovered = await recoverTask.value
        await removeTask.value
        #expect(recovered)
        #expect(model.grant == nil)
        #expect(!watcher.isRunning)
        let activeGrants = (await baseRepo.snapshot().grants).filter { $0.status == .active }
        #expect(activeGrants.isEmpty)
    }

    @Test("通过 retryAccessIfNeeded 恢复进行中移除授权：结束后目录监视器保持停止")
    func removeGrantDuringRetryAccessKeepsWatcherStopped() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        let clock = MutableDateProvider(Date(timeIntervalSince1970: 1_800_000_000))
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let baseRepo = InMemoryRepository()
        let gatedRepo = GatedGrantRepository(base: baseRepo)
        let watcher = ManualDirectoryWatcher()
        let access = OneShotScanFailThenRecoverAccess()
        let model = AppModel(
            repository: gatedRepo,
            access: access,
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: watcher,
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            clock: clock,
            automaticallyBootstrap: false
        )
        await model.authorizeInsideHome(url: downloads)
        await model.bootstrap()
        await model.waitUntilIdle()

        var stale = try #require(model.grant)
        stale.status = .stale
        try await baseRepo.upsertGrant(stale)
        await model.refreshFromRepository()
        watcher.stop()
        #expect(!watcher.isRunning)

        // 让 reactivateGrantIfAccessible 失败，走 performRecoverGrantFromHome。
        clock.advance(by: 60)
        access.failGrant(stale)
        gatedRepo.pauseNextUpsert = true
        let retryTask = Task { await model.retryAccessIfNeeded() }
        try await awaitCondition("等待恢复进入 upsertGrant") { gatedRepo.upsertEntered }

        let removeTask = Task { await model.removeGrant() }
        await Task.yield()
        // 放行恢复的 upsertGrant，并拦住 removeGrant 的 upsertGrant，确保
        // retryAccessIfNeeded 在 removeGrant 停掉监视器之后、置空 grant 之前恢复执行。
        gatedRepo.releaseUpsert()
        gatedRepo.pauseNextUpsert = true
        try await awaitCondition("等待 removeGrant 进入 upsertGrant") { gatedRepo.upsertEntered }

        await retryTask.value
        gatedRepo.releaseUpsert()
        await removeTask.value

        #expect(model.grant == nil)
        #expect(!watcher.isRunning)
        let activeGrants = (await baseRepo.snapshot().grants).filter { $0.status == .active }
        #expect(activeGrants.isEmpty)
    }

    @Test("扫描失败触发恢复期间移除授权：结束后目录监视器保持停止")
    func removeGrantDuringScanRecoveryKeepsWatcherStopped() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        let clock = MutableDateProvider(Date(timeIntervalSince1970: 1_800_000_000))
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let baseRepo = InMemoryRepository()
        let gatedRepo = GatedGrantRepository(base: baseRepo)
        let watcher = ManualDirectoryWatcher()
        let access = OneShotRecoveryAccess()
        let model = AppModel(
            repository: gatedRepo,
            access: access,
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: watcher,
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            clock: clock,
            automaticallyBootstrap: false
        )
        await model.authorizeInsideHome(url: downloads)
        await model.bootstrap()
        await model.waitUntilIdle()
        watcher.stop()
        #expect(!watcher.isRunning)

        let completedBefore = model.scansCompleted
        clock.advance(by: 60)
        // 用 recoveryDate 区分旧授权和恢复构造的新授权，避免 reconcileVolumeIdentityIfNeeded 提前消耗失败次数。
        access.recoveryDate = clock.now
        access.failScan = true
        gatedRepo.pauseNextUpsert = true
        model.startScan()
        try await awaitCondition("等待扫描恢复进入 upsertGrant") { gatedRepo.upsertEntered }

        let removeTask = Task { await model.removeGrant() }
        await Task.yield()
        gatedRepo.releaseUpsert()
        gatedRepo.pauseNextUpsert = true
        try await awaitCondition("等待 removeGrant 进入 upsertGrant") { gatedRepo.upsertEntered }

        try await awaitCondition("等待扫描恢复任务结束") { await model.scansCompleted > completedBefore }
        gatedRepo.releaseUpsert()
        await removeTask.value

        #expect(model.grant == nil)
        #expect(!watcher.isRunning)
        let activeGrants = (await baseRepo.snapshot().grants).filter { $0.status == .active }
        #expect(activeGrants.isEmpty)
    }

    @Test("移除目录授权时写入失败：本会话停用目录，但提示保存失败且不虚报成功")
    func removeGrantWriteFailureShowsErrorBanner() async throws {
        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        let baseRepo = InMemoryRepository()
        let gatedRepo = GatedGrantRepository(base: baseRepo)
        let watcher = ManualDirectoryWatcher()
        let model = AppModel(
            repository: gatedRepo,
            access: TemporaryDirectoryAccess(),
            homeAccess: CountingHomeAccess(home: home.root, hasAccess: true),
            settingsStore: InMemorySettingsStore(.default),
            watcher: watcher,
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.authorizeInsideHome(url: downloads)
        #expect(model.grant != nil)

        gatedRepo.failNextUpsert = true
        await model.removeGrant()

        #expect(model.grant == nil)
        #expect(!watcher.isRunning)
        #expect(model.banner?.level == .error)
        #expect(model.banner?.text.contains("没能保存移除状态") == true)
        let activeGrants = (await baseRepo.snapshot().grants).filter { $0.status == .active }
        #expect(activeGrants.count == 1)
    }

    @Test("「重新授权」通过个人文件夹恢复后若仍无权列目录，不再重扫而是提示系统设置")
    func reauthorizeStopsLoopWhenRecoveredFolderListingIsDenied() async throws {
        final class TrackingAccess: DirectoryAccessing, @unchecked Sendable {
            private let lock = NSLock()
            private var _beginCount = 0
            private var _endCount = 0
            var beginCount: Int { lock.withLock { _beginCount } }
            var endCount: Int { lock.withLock { _endCount } }

            func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
                let inner = try TemporaryDirectoryAccess().beginAccess(grant: grant)
                lock.withLock { _beginCount += 1 }
                return GrantAccess(rootURL: inner.rootURL) { [weak self] in
                    inner.end()
                    self?.lock.withLock { self?._endCount += 1 }
                }
            }
        }

        final class BoolBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = false
            var value: Bool {
                get { lock.withLock { _value } }
                set { lock.withLock { _value = newValue } }
            }
        }

        let (home, _) = try makeHomeTree()
        defer { home.cleanup() }
        let downloads = home.url("Downloads").resolvingSymlinksInPath()
        let repository = InMemoryRepository()
        let access = TrackingAccess()
        let homeAccess = CountingHomeAccess(home: home.root, hasAccess: true)
        let model = AppModel(
            repository: repository,
            access: access,
            homeAccess: homeAccess,
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.authorizeInsideHome(url: downloads)
        var stale = try #require(model.grant)
        stale.status = .denied
        try await repository.upsertGrant(stale)
        await model.refreshFromRepository()

        let scansBefore = model.scansCompleted
        let checkedOffMain = BoolBox()
        var deniedPaths: [String] = []
        var pickerCount = 0
        let beginsBeforeDenied = access.beginCount
        let endsBeforeDenied = access.endCount

        let deniedOutcome = await DirectoryPicker.performReauthorize(
            for: model,
            isPermissionDenied: { _ in
                checkedOffMain.value = !Thread.isMainThread
                return true
            },
            presentPermissionDenied: { path in deniedPaths.append(path) },
            presentPicker: { pickerCount += 1 }
        )
        await model.waitUntilIdle()

        #expect(deniedOutcome == .permissionDenied)
        #expect(checkedOffMain.value)
        #expect(access.beginCount > beginsBeforeDenied)
        #expect(access.endCount - endsBeforeDenied == access.beginCount - beginsBeforeDenied)
        #expect(deniedPaths == [downloads.path])
        #expect(pickerCount == 0)
        #expect(model.scansCompleted == scansBefore)
        #expect(!model.isScanning)
        let alert = DirectoryPicker.permissionDeniedAlertContent(for: downloads.path)
        #expect(alert.detail.contains("系统设置 › 隐私与安全性 › 文件与文件夹"))
        #expect(alert.detail.contains(downloads.path))

        // 恢复后可以正常列目录时，仍按原流程直接重新扫描，不弹提示。
        stale = try #require(model.grant)
        stale.status = .denied
        try await repository.upsertGrant(stale)
        await model.refreshFromRepository()
        deniedPaths.removeAll()
        let allowedOutcome = await DirectoryPicker.performReauthorize(
            for: model,
            isPermissionDenied: { _ in false },
            presentPermissionDenied: { path in deniedPaths.append(path) },
            presentPicker: { pickerCount += 1 }
        )
        await model.waitUntilIdle()
        #expect(allowedOutcome == .rescanned)
        #expect(deniedPaths.isEmpty)
        #expect(pickerCount == 0)
        #expect(model.scansCompleted == scansBefore + 1)

        // 个人文件夹无法恢复时，仍退回目录选择入口。
        homeAccess.setAccess(false)
        let fallbackOutcome = await DirectoryPicker.performReauthorize(
            for: model,
            isPermissionDenied: { _ in true },
            presentPermissionDenied: { path in deniedPaths.append(path) },
            presentPicker: { pickerCount += 1 }
        )
        #expect(fallbackOutcome == .openedPicker)
        #expect(pickerCount == 1)
        #expect(deniedPaths.isEmpty)
    }
}

/// 模拟过期书签：指定的旧授权（书签与 `lastVerifiedAt` 都相同）每次打开都失败，
/// 只有恢复后新建的授权才能打开。这样 `reconcileVolumeIdentityIfNeeded` 的 `try?`
/// 不会提前吃掉失败，随后的扫描一定失败并触发恢复。
private final class OneShotScanFailThenRecoverAccess: DirectoryAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var staleBookmark: Data?
    private var staleVerifiedAt: Date?
    private var hasStaleGrant = false

    func failGrant(_ grant: DirectoryGrant) {
        lock.withLock {
            staleBookmark = grant.bookmark
            staleVerifiedAt = grant.lastVerifiedAt
            hasStaleGrant = true
        }
    }

    func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
        let shouldFail = lock.withLock { () -> Bool in
            guard hasStaleGrant else { return false }
            return grant.bookmark == staleBookmark && grant.lastVerifiedAt == staleVerifiedAt
        }
        if shouldFail { throw DirectoryAccessError.bookmarkStale }
        return try TemporaryDirectoryAccess().beginAccess(grant: grant)
    }
}

/// 可在 `upsertGrant` 处暂停并控制失败的仓储包装，用来确定性地测试授权切换并发。
private final class GatedGrantRepository: Repository, @unchecked Sendable {
    private let base: InMemoryRepository
    private let lock = NSLock()
    private var _pauseNextUpsert = false
    private var _failNextUpsert = false
    private var _upsertEntered = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(base: InMemoryRepository) {
        self.base = base
    }

    var pauseNextUpsert: Bool {
        get { lock.withLock { _pauseNextUpsert } }
        set {
            lock.withLock {
                _pauseNextUpsert = newValue
                if newValue { _upsertEntered = false }
            }
        }
    }

    var failNextUpsert: Bool {
        get { lock.withLock { _failNextUpsert } }
        set { lock.withLock { _failNextUpsert = newValue } }
    }

    var upsertEntered: Bool { lock.withLock { _upsertEntered } }

    func releaseUpsert() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume()
    }

    func snapshot() async -> RepositorySnapshot { await base.snapshot() }

    func upsertGrant(_ grant: DirectoryGrant) async throws {
        let shouldPause = lock.withLock { () -> Bool in
            guard _pauseNextUpsert else { return false }
            _pauseNextUpsert = false
            _upsertEntered = true
            return true
        }
        if shouldPause {
            await withCheckedContinuation { cont in
                lock.withLock { continuation = cont }
            }
        }
        let shouldFail = lock.withLock { () -> Bool in
            guard _failNextUpsert else { return false }
            _failNextUpsert = false
            return true
        }
        if shouldFail {
            throw PersistenceError.writeFailed
        }
        try await base.upsertGrant(grant)
    }

    func removeGrant(id: UUID) async throws { try await base.removeGrant(id: id) }
    func applyScanResult(grantID: UUID, discovered: [FileRecord], vanishedFileIDs: [UUID]) async throws {
        try await base.applyScanResult(grantID: grantID, discovered: discovered, vanishedFileIDs: vanishedFileIDs)
    }
    func saveSuggestions(_ suggestions: [Suggestion]) async throws { try await base.saveSuggestions(suggestions) }
    func updateSuggestionStatus(ids: [UUID], status: SuggestionStatus) async throws {
        try await base.updateSuggestionStatus(ids: ids, status: status)
    }
    func saveEnhancedSuggestion(_ suggestion: Suggestion, expectedBaseSuggestionID: UUID, expectedFileVersion: FileVersion) async throws -> Bool {
        try await base.saveEnhancedSuggestion(suggestion, expectedBaseSuggestionID: expectedBaseSuggestionID, expectedFileVersion: expectedFileVersion)
    }
    func saveDecision(_ decision: UserDecision) async throws { try await base.saveDecision(decision) }
    func saveDecisions(_ decisions: [UserDecision]) async throws { try await base.saveDecisions(decisions) }
    func removeDecisions(forFileID fileID: UUID) async throws { try await base.removeDecisions(forFileID: fileID) }
    func removeDecision(id: UUID) async throws { try await base.removeDecision(id: id) }
    func removeIgnoreDecisions(fileID: UUID, identity: FileIdentity) async throws {
        try await base.removeIgnoreDecisions(fileID: fileID, identity: identity)
    }
    func removeDecisions(kind: DecisionKind, fileID: UUID, identity: FileIdentity) async throws {
        try await base.removeDecisions(kind: kind, fileID: fileID, identity: identity)
    }
    func savePlan(_ plan: OperationPlan) async throws { try await base.savePlan(plan) }
    func updatePlan(_ plan: OperationPlan) async throws { try await base.updatePlan(plan) }
    func appendRecord(_ record: OperationRecord) async throws { try await base.appendRecord(record) }
    func appendRecordAndUpdatePlan(_ record: OperationRecord, plan: OperationPlan) async throws {
        try await base.appendRecordAndUpdatePlan(record, plan: plan)
    }
    func updateRecord(_ record: OperationRecord) async throws { try await base.updateRecord(record) }
    func savePreferenceRule(_ rule: PreferenceRule) async throws { try await base.savePreferenceRule(rule) }
    func deletePreferenceRule(id: UUID) async throws { try await base.deletePreferenceRule(id: id) }
    func remapDeviceID(grantID: UUID, from oldDeviceID: UInt64, to newDeviceID: UInt64) async throws -> Bool {
        try await base.remapDeviceID(grantID: grantID, from: oldDeviceID, to: newDeviceID)
    }
    func clearOperationHistory() async throws { try await base.clearOperationHistory() }
    func clearSuggestionCache() async throws { try await base.clearSuggestionCache() }
    func resetAll() async throws { try await base.resetAll() }
}
