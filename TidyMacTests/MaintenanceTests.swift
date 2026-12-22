import Foundation
import Testing
@testable import TidyMac

@Suite("M5 持续维护")
struct MaintenanceTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeFile(
        id: UUID = UUID(),
        name: String = "doc.pdf",
        version: FileVersion,
        grantID: UUID,
        firstSeenAt: Date? = nil
    ) -> FileRecord {
        FileRecord(
            id: id,
            grantID: grantID,
            relativePath: name,
            displayName: name,
            version: version,
            contentTypeIdentifier: nil,
            byteCount: version.size,
            firstSeenAt: firstSeenAt ?? start,
            lastSeenAt: start,
            archivedRelativePath: nil,
            isPresentAtSource: true
        )
    }

    private func makeVersion(seed: UInt64 = 1) -> FileVersion {
        FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: seed),
            size: 100,
            modifiedAt: start,
            statusChangedAt: start
        )
    }

    // MARK: A14 到期

    @Test("A14 稍后提醒到期后出现在到期清单")
    func snoozedItemBecomesDue() {
        let clock = MutableDateProvider(start)
        let checker = DueChecker(clock: clock)
        let grantID = UUID()
        let version = makeVersion()
        let file = makeFile(version: version, grantID: grantID)

        let decision = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .snooze,
            expiresAt: start.addingTimeInterval(86_400),
            createdAt: start
        )

        // 未到期：不该出现。
        #expect(checker.dueItems(files: [file], decisions: [decision], grantID: grantID).isEmpty)

        clock.advance(by: 86_400 + 1)
        let due = checker.dueItems(files: [file], decisions: [decision], grantID: grantID)
        #expect(due.count == 1)
        if case .snoozeExpired = due.first?.kind {
            // 预期
        } else {
            Issue.record("应为 snoozeExpired")
        }
    }

    @Test("A14 保留期结束也进入到期清单")
    func keptItemBecomesDue() {
        let clock = MutableDateProvider(start)
        let checker = DueChecker(clock: clock)
        let grantID = UUID()
        let version = makeVersion()
        let file = makeFile(version: version, grantID: grantID)

        let decision = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .keep,
            expiresAt: start.addingTimeInterval(7 * 86_400),
            createdAt: start
        )

        clock.advance(by: 8 * 86_400)
        let due = checker.dueItems(files: [file], decisions: [decision], grantID: grantID)
        #expect(due.count == 1)
        if case .keepExpired = due.first?.kind {} else {
            Issue.record("应为 keepExpired")
        }
    }

    @Test("A14 始终忽略永不到期")
    func ignoreNeverBecomesDue() {
        let clock = MutableDateProvider(start)
        let checker = DueChecker(clock: clock)
        let grantID = UUID()
        let version = makeVersion()
        let file = makeFile(version: version, grantID: grantID)

        let decision = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .ignore,
            expiresAt: nil,
            createdAt: start
        )

        clock.advance(by: 365 * 86_400)
        #expect(checker.dueItems(files: [file], decisions: [decision], grantID: grantID).isEmpty)
    }

    @Test("A14 过期决策不作用于新版本文件")
    func expiredDecisionDoesNotApplyToNewVersion() {
        let clock = MutableDateProvider(start)
        let checker = DueChecker(clock: clock)
        let grantID = UUID()
        let oldVersion = makeVersion(seed: 1)
        let newVersion = makeVersion(seed: 2)

        let decision = UserDecision(
            fileID: UUID(),
            fileVersion: oldVersion,
            kind: .snooze,
            expiresAt: start.addingTimeInterval(86_400),
            createdAt: start
        )
        // 同 ID、不同版本的文件（同名替换）。
        let file = makeFile(id: decision.fileID, version: newVersion, grantID: grantID)

        clock.advance(by: 2 * 86_400)
        // 版本不同，过期决策不构成"该重新看一次"的理由。
        #expect(checker.dueItems(files: [file], decisions: [decision], grantID: grantID).isEmpty)
        #expect(!checker.shouldReappear(file: file, decisions: [decision]))
    }

    @Test("A14 已归档或已消失的文件不进入到期清单")
    func missingOrArchivedFilesAreNotDue() {
        let clock = MutableDateProvider(start)
        let checker = DueChecker(clock: clock)
        let grantID = UUID()
        let version = makeVersion()

        var archived = makeFile(version: version, grantID: grantID)
        archived.archivedRelativePath = "已归档/票据/doc.pdf"

        var vanished = makeFile(id: UUID(), name: "gone.pdf", version: version, grantID: grantID)
        vanished.isPresentAtSource = false

        let decisions = [archived, vanished].map { file in
            UserDecision(
                fileID: file.id,
                fileVersion: version,
                kind: .snooze,
                expiresAt: start.addingTimeInterval(3600),
                createdAt: start
            )
        }

        clock.advance(by: 7200)
        #expect(checker.dueItems(
            files: [archived, vanished],
            decisions: decisions,
            grantID: grantID
        ).isEmpty)
    }

    // MARK: 摘要节流

    @Test("摘要最多每周一次")
    func digestIsThrottledWeekly() {
        let clock = MutableDateProvider(start)
        let throttle = DigestThrottle(clock: clock)
        let ids: Set<UUID> = [UUID()]

        // 从未发送过：可以发。
        #expect(throttle.shouldNotify(lastSentAt: nil, actionableFileIDs: ids, notifiedFileIDs: []))

        // 刚发过：不发。
        #expect(!throttle.shouldNotify(
            lastSentAt: start,
            actionableFileIDs: ids,
            notifiedFileIDs: []
        ))

        // 6 天后：仍不发。
        clock.advance(by: 6 * 86_400)
        #expect(!throttle.shouldNotify(
            lastSentAt: start,
            actionableFileIDs: ids,
            notifiedFileIDs: []
        ))

        // 8 天后且出现新项：可以发。
        clock.advance(by: 2 * 86_400)
        #expect(throttle.shouldNotify(
            lastSentAt: start,
            actionableFileIDs: ids,
            notifiedFileIDs: []
        ))
    }

    @Test("旧建议未处理时不重复提醒")
    func unchangedSuggestionsAreNotRenotified() {
        let clock = MutableDateProvider(start)
        let throttle = DigestThrottle(clock: clock)
        let existing = UUID()

        clock.advance(by: 8 * 86_400)
        // 同一批文件，且已通知过：不再打扰。
        #expect(!throttle.shouldNotify(
            lastSentAt: start,
            actionableFileIDs: [existing],
            notifiedFileIDs: [existing]
        ))

        // 出现新文件：可以提醒。
        let newFile = UUID()
        #expect(throttle.shouldNotify(
            lastSentAt: start,
            actionableFileIDs: [existing, newFile],
            notifiedFileIDs: [existing]
        ))

        // 没有可操作项：绝不发。
        #expect(!throttle.shouldNotify(
            lastSentAt: start,
            actionableFileIDs: [],
            notifiedFileIDs: []
        ))
    }

    // MARK: A15 目录事件

    @Test("A15 自己归档目录内的变化被识别，不触发建议循环")
    func ownArchiveChangeIsDetected() {
        let root = "/Users/test/Downloads"
        let ownPaths = [
            "/Users/test/Downloads/已归档/票据/a.pdf",
            "/Users/test/Downloads/已归档/图片/b.png",
        ]
        let ownRelative = ownPaths.map { WatchContext.relativePath(of: $0, under: root) }
        #expect(ownRelative == ["已归档/票据/a.pdf", "已归档/图片/b.png"])

        // 全部落在归档目录 → 视为自己的操作。
        let allArchive = ownRelative.allSatisfy {
            $0.split(separator: "/").first.map(String.init) == ArchiveCategories.archiveRootName
        }
        #expect(allArchive)
    }

    @Test("A15 相对路径换算正确")
    func relativePathConversion() {
        #expect(WatchContext.relativePath(of: "/root/a.pdf", under: "/root") == "a.pdf")
        #expect(WatchContext.relativePath(of: "/root/sub/b.pdf", under: "/root") == "sub/b.pdf")
        // 根目录本身。
        #expect(WatchContext.relativePath(of: "/root", under: "/root") == "")
        // 不在根下时原样返回（不猜测）。
        #expect(WatchContext.relativePath(of: "/other/c.pdf", under: "/root") == "/other/c.pdf")
    }
}

@MainActor
@Suite("M5 维护接线（AppModel）")
struct MaintenanceRoutingTests {

    /// 关闭自动整理，避免文件被移走影响维护语义的断言。
    private static func autoSortOff(_ settings: AppSettings) -> AppSettings {
        var copy = settings
        copy.autoSortEnabled = false
        return copy
    }

    private func makeModel(
        watcher: ManualDirectoryWatcher = ManualDirectoryWatcher(),
        loginItems: FakeLoginItemManager = FakeLoginItemManager(),
        notifications: FakeNotificationDeliverer = FakeNotificationDeliverer(),
        settings: AppSettings = .default
    ) -> AppModel {
        AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff(settings)),
            watcher: watcher,
            loginItems: loginItems,
            notifications: notifications
        )
    }

    // MARK: 暂停

    @Test("暂停后停止监视且不产生到期提醒")
    func pauseStopsWatcher() async throws {
        let directory = try TestDirectory(name: "pause-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("doc.pdf", daysAgo: 20)

        let watcher = ManualDirectoryWatcher()
        let model = makeModel(watcher: watcher)

        await model.authorize(url: directory.root)
        await model.startMaintenance()
        #expect(watcher.isRunning)

        await model.setPaused(true)
        #expect(!watcher.isRunning)
        #expect(model.settings.isPaused)
        #expect(model.dueItems.isEmpty)

        // 模拟「暂停前已经排队、暂停后才送到 MainActor」的目录事件：
        // 直接走 handleWatchEvent（绕过已经被 stop() 清空的 watcher），才能真正测到 guard !settings.isPaused。
        let beforePausedEvent = model.scansStarted
        let event = WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["new.pdf"])
        await model.handleWatchEvent(event)
        await requireIdle(model)
        #expect(model.scansStarted == beforePausedEvent)

        // 反向核对：恢复暂停后，同一事件确实会启动扫描。
        await model.setPaused(false)
        await requireIdle(model)
        let beforeResumedEvent = model.scansStarted
        await model.handleWatchEvent(event)
        #expect(model.scansStarted == beforeResumedEvent + 1)
        await requireIdle(model)
    }

    @Test("恢复暂停后重新开始监视")
    func resumeRestartsWatcher() async throws {
        let directory = try TestDirectory(name: "resume-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("doc.pdf", daysAgo: 20)

        let watcher = ManualDirectoryWatcher()
        let model = makeModel(watcher: watcher)

        await model.authorize(url: directory.root)
        await model.setPaused(true)
        #expect(!watcher.isRunning)

        await model.setPaused(false)
        #expect(watcher.isRunning)
    }

    // MARK: 登录项

    @Test("登录项设置失败时如实反映，不显示假的已开启")
    func loginItemFailureIsReported() async {
        let loginItems = FakeLoginItemManager()
        loginItems.failureReason = "ad-hoc 签名应用无法注册登录项"

        let model = makeModel(loginItems: loginItems)

        await model.setLaunchAtLogin(true)

        // 开关必须保持关闭，且给出原因。
        #expect(!model.settings.launchAtLoginEnabled)
        #expect(model.banner?.text.contains("ad-hoc") == true)
    }

    @Test("登录项设置成功时同步状态")
    func loginItemSuccessUpdatesSetting() async {
        let loginItems = FakeLoginItemManager()
        let model = makeModel(loginItems: loginItems)

        await model.setLaunchAtLogin(true)
        #expect(model.settings.launchAtLoginEnabled)
        #expect(loginItems.isEnabled)

        await model.setLaunchAtLogin(false)
        #expect(!model.settings.launchAtLoginEnabled)
    }

    // MARK: 通知

    @Test("通知授权失败时不把开关打开")
    func notificationAuthorizationFailureKeepsToggleOff() async {
        let notifications = FakeNotificationDeliverer()
        notifications.authorizationFailure = "系统未允许通知"

        let model = makeModel(notifications: notifications)

        await model.setNotificationsEnabled(true)

        #expect(!model.settings.notificationsEnabled)
        #expect(model.banner?.text.contains("通知") == true)
        #expect(notifications.deliveries.isEmpty)
    }

    @Test("通知默认关闭，不会自发发送")
    func notificationsAreOffByDefault() async throws {
        let directory = try TestDirectory(name: "notif-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("doc.pdf", daysAgo: 20)

        let notifications = FakeNotificationDeliverer()
        let model = makeModel(notifications: notifications)

        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 8)

        await model.checkDuePrompts()
        #expect(notifications.deliveries.isEmpty)
        #expect(!model.settings.notificationsEnabled)
    }

    // MARK: 设置兼容

    @Test("旧版本设置缺少新字段时仍可解码")
    func legacySettingsDecode() throws {
        // 模拟只含旧字段的数据。
        let legacy = """
        {"contentAnalysisEnabled":true,"notificationsEnabled":false,"launchAtLoginEnabled":false,"isPaused":true}
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacy.utf8))

        #expect(decoded.contentAnalysisEnabled)
        #expect(decoded.isPaused)
        #expect(decoded.lastDigestAt == nil)
        #expect(decoded.notifiedFileIDs.isEmpty)
    }

    @Test("设置往返编解码保持字段")
    func settingsRoundTrip() throws {
        var original = AppSettings.default
        original.contentAnalysisEnabled = true
        original.notifiedFileIDs = [UUID()]
        original.lastDigestAt = Date(timeIntervalSince1970: 1_800_000_000)

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(decoded == original)
    }
}
