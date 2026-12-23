import Foundation
import ServiceManagement
import Testing
import UserNotifications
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

    @Test("A14 改名之后到期提醒照常出现：按文件身份找，不按记录 ID")
    func renamedFileStillBecomesDue() {
        let clock = MutableDateProvider(start)
        let checker = DueChecker(clock: clock)
        let grantID = UUID()
        let version = makeVersion(seed: 21)
        let original = makeFile(id: UUID(), name: "report.pdf", version: version, grantID: grantID)
        // Finder 里改名：扫描器给了一条新记录（新 ID），身份与版本没变。
        let renamed = makeFile(id: UUID(), name: "report-final.pdf", version: version, grantID: grantID)

        let decision = UserDecision(
            fileID: original.id,
            fileVersion: version,
            kind: .snooze,
            expiresAt: start.addingTimeInterval(86_400),
            createdAt: start
        )

        clock.advance(by: 86_400 + 1)
        let due = checker.dueItems(files: [renamed], decisions: [decision], grantID: grantID)
        #expect(due.count == 1)
        #expect(due.first?.fileID == renamed.id, "到期事项要指向现在的记录，界面才找得到它")
        #expect(due.first?.displayName == "report-final.pdf")
        #expect(checker.shouldReappear(file: renamed, decisions: [decision]))

        // 内容改过就不是同一个版本：旧决策不再适用。
        var edited = renamed
        edited.version.size += 10
        #expect(checker.dueItems(files: [edited], decisions: [decision], grantID: grantID).isEmpty)
        #expect(!checker.shouldReappear(file: edited, decisions: [decision]))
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

    @Test("A14 到期后用户又选了「始终忽略」：不再说这个文件回到了列表")
    func expiredKeepIsNotReportedAfterIgnore() {
        let clock = MutableDateProvider(start)
        let checker = DueChecker(clock: clock)
        let grantID = UUID()
        let version = makeVersion()
        let file = makeFile(version: version, grantID: grantID)

        let keep = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .keep,
            expiresAt: start.addingTimeInterval(7 * 86_400),
            createdAt: start
        )
        // 保留期过完之后，用户对这个文件选择了「始终忽略」。
        let ignore = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .ignore,
            expiresAt: nil,
            createdAt: start.addingTimeInterval(8 * 86_400)
        )

        clock.advance(by: 9 * 86_400)
        // 过期的保留还在，但文件已被「始终忽略」挡住，根本不在列表里。
        #expect(checker.dueItems(files: [file], decisions: [keep, ignore], grantID: grantID).isEmpty)
        #expect(!checker.shouldReappear(file: file, decisions: [keep, ignore]))
    }

    @Test("A14 到期后用户又选了「稍后提醒」或「这次保留」：不再报告旧的到期项")
    func expiredDecisionIsNotReportedWhenANewerDecisionSuppressesTheFile() {
        let clock = MutableDateProvider(start)
        let checker = DueChecker(clock: clock)
        let grantID = UUID()
        let version = makeVersion()
        let file = makeFile(version: version, grantID: grantID)

        let expiredKeep = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .keep,
            expiresAt: start.addingTimeInterval(7 * 86_400),
            createdAt: start
        )
        let newerSnooze = UserDecision(
            fileID: file.id,
            fileVersion: version,
            kind: .snooze,
            expiresAt: start.addingTimeInterval(30 * 86_400),
            createdAt: start.addingTimeInterval(8 * 86_400)
        )

        clock.advance(by: 9 * 86_400)
        // 稍后提醒仍然有效：文件在「已忽略或稍后」里，没有回到列表。
        #expect(checker.dueItems(files: [file], decisions: [expiredKeep, newerSnooze], grantID: grantID).isEmpty)

        // 稍后提醒也到期了：两条都过期，但只算一项。
        clock.advance(by: 22 * 86_400)
        let due = checker.dueItems(files: [file], decisions: [expiredKeep, newerSnooze], grantID: grantID)
        #expect(due.count == 1)
        #expect(due.first?.fileID == file.id)
    }

    @Test("几千条过期决策不会让到期检查变成平方级：每 60 秒的主线程检查不再卡住界面")
    func dueCheckScalesWithDecisionCount() {
        let clock = MutableDateProvider(start)
        let checker = DueChecker(clock: clock)
        let grantID = UUID()
        let count = 8_000
        var files: [FileRecord] = []
        var decisions: [UserDecision] = []
        for index in 0..<count {
            let version = makeVersion(seed: UInt64(index + 1))
            let file = makeFile(
                id: UUID(),
                name: String(format: "doc-%05d.pdf", index),
                version: version,
                grantID: grantID
            )
            files.append(file)
            decisions.append(UserDecision(
                fileID: file.id,
                fileVersion: version,
                kind: .keep,
                expiresAt: start.addingTimeInterval(-60),
                createdAt: start.addingTimeInterval(-86_400)
            ))
        }

        let started = Date()
        let due = checker.dueItems(files: files, decisions: decisions, grantID: grantID)
        let elapsed = Date().timeIntervalSince(started)

        #expect(due.count == count)
        // 旧实现对每条过期决策都扫一遍全部决策：8,000 条在未优化的测试构建里要五秒以上，
        // 而且每分钟都要重来一次。线性实现是几十毫秒；预算给到它的几十倍，
        // 慢机器不会误报，平方级退化一定会失败。
        #expect(elapsed < 1.5, "\(count) 条过期决策用了 \(elapsed) 秒")
    }

    // MARK: 摘要节流    @Test("摘要最多每周一次")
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

    @Test("系统设置里关掉登录项后，refreshLoginItemStatus 和 resumeAfterActivation（暂停或无授权时）会同步开关")
    func loginItemStatusRefreshesFromSystemAndCoversRequiresApproval() async {
        let loginItems = FakeLoginItemManager()
        let model = makeModel(loginItems: loginItems)
        await model.bootstrap()

        await model.setLaunchAtLogin(true)
        #expect(model.settings.launchAtLoginEnabled)
        #expect(loginItems.isEnabled)

        // 模拟用户在系统设置里关掉登录项：调用 refreshLoginItemStatus 前是旧状态，刷新后同步为关。
        _ = loginItems.setEnabled(false)
        #expect(model.settings.launchAtLoginEnabled)
        model.refreshLoginItemStatus()
        #expect(!model.settings.launchAtLoginEnabled)

        // 再打开，暂停且没有授权目录时回到前台仍要同步登录项状态。
        await model.setLaunchAtLogin(true)
        await model.setPaused(true)
        #expect(model.grant == nil)
        #expect(model.settings.isPaused)
        _ = loginItems.setEnabled(false)
        await model.resumeAfterActivation()
        #expect(!model.settings.launchAtLoginEnabled)

        // 注册后若系统仍在等待批准，要给出明确提示而不是悄悄拨回开关。
        let message = SystemLoginItemManager.enableFailureMessage(for: .requiresApproval)
        #expect(message?.contains("登录项") == true)
        #expect(SystemLoginItemManager.enableFailureMessage(for: .enabled) == nil)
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

    @Test("系统关闭通知权限时保留开关并标记已被系统关闭，恢复权限后自动清除")
    func systemDeniedNotificationsFlagRefreshesWithoutFlippingSetting() async {
        let notifications = FakeNotificationDeliverer()
        let model = makeModel(notifications: notifications)
        await model.bootstrap()

        // 开关关闭时不查询系统权限，也不弹授权框。
        await model.refreshNotificationPermission()
        #expect(!model.notificationsDeniedBySystem)
        #expect(notifications.isDeniedCallCount == 0)
        #expect(notifications.requestAuthorizationCallCount == 0)

        await model.setNotificationsEnabled(true)
        #expect(model.settings.notificationsEnabled)
        #expect(!model.notificationsDeniedBySystem)
        #expect(notifications.requestAuthorizationCallCount == 1)

        // 用户后来在系统设置中关掉通知：回来前台只读查询，标记为被拒但保留开关状态，不再请求授权。
        notifications.denied = true
        await model.resumeAfterActivation()
        #expect(model.settings.notificationsEnabled)
        #expect(model.notificationsDeniedBySystem)
        #expect(notifications.isDeniedCallCount == 1)
        #expect(notifications.requestAuthorizationCallCount == 1)

        // 系统重新允许后，激活刷新自动清除提示。
        notifications.denied = false
        await model.resumeAfterActivation()
        #expect(model.settings.notificationsEnabled)
        #expect(!model.notificationsDeniedBySystem)
        #expect(notifications.isDeniedCallCount == 2)
        #expect(notifications.requestAuthorizationCallCount == 1)

        // 开关关闭时同时清除标记。
        notifications.denied = true
        await model.refreshNotificationPermission()
        #expect(model.notificationsDeniedBySystem)
        await model.setNotificationsEnabled(false)
        #expect(!model.settings.notificationsEnabled)
        #expect(!model.notificationsDeniedBySystem)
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

    @Test("前台收到摘要通知时仍以横幅和列表展示，其他通知不展示")
    func digestNotificationPresentsInForeground() {
        #expect(AppDelegate.presentationOptions(for: "tidymac.digest.123") == [.banner, .list])
        #expect(AppDelegate.presentationOptions(for: "other.notification") == [])
    }

    @Test("摘要通知投递失败时不消耗本周额度，恢复后可立即补发")
    func failedDigestDeliveryDoesNotConsumeWeek() async throws {
        let directory = try TestDirectory(name: "digest-fail-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("note.xyz123", contents: "unknown", daysAgo: 20)

        let notifications = FakeNotificationDeliverer()
        notifications.shouldFailDelivery = true
        let model = makeModel(notifications: notifications)

        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 8)

        await model.setNotificationsEnabled(true)
        #expect(notifications.deliveries.isEmpty)
        #expect(model.settings.lastDigestAt == nil)
        #expect(model.settings.notifiedFileIDs.isEmpty)

        notifications.shouldFailDelivery = false
        await model.checkDuePrompts()
        #expect(notifications.deliveries == [1])
        #expect(model.settings.lastDigestAt != nil)
        #expect(model.settings.notifiedFileIDs.count == 1)
    }

    @Test("开启自动整理时，摘要不计入即将被自动整理的文件")
    func digestExcludesUpcomingAutoSortFiles() async throws {
        let directory = try TestDirectory(name: "digest-autosort-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("soon.pdf", contents: "pdf", daysAgo: 0)

        let notifications = FakeNotificationDeliverer()
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: notifications,
            automaticallyBootstrap: false
        )

        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 8)
        #expect(model.isAutoSortActive)
        #expect(model.autoSortPreview.upcoming.contains { $0.displayName == "soon.pdf" })

        // 只有等时间到了会被自动整理走的 PDF：不发摘要，也不占本周额度。
        await model.setNotificationsEnabled(true)
        #expect(notifications.deliveries.isEmpty)
        #expect(model.settings.lastDigestAt == nil)

        // 再出现一个认不出类型、确实需要用户判断的文件：摘要只报这 1 项，且不包含 PDF 的 ID。
        try directory.writeFile("mystery.xyz123", contents: "?", daysAgo: 0)
        model.startScan()
        await model.waitUntilIdle(timeout: 8)
        await model.checkDuePrompts()
        let mystery = try #require(model.reviewItems.first { $0.file.displayName == "mystery.xyz123" })
        let pdf = try #require(model.reviewItems.first { $0.file.displayName == "soon.pdf" })
        #expect(notifications.deliveries == [1])
        #expect(model.settings.notifiedFileIDs.contains(mystery.id))
        #expect(!model.settings.notifiedFileIDs.contains(pdf.id))
    }

    @Test("摘要里出现过的文件选了「稍后提醒」：到期时会再提醒一次；没动过的文件不会重复提醒")
    func snoozedFileNotifiesAgainWhenDue() async throws {
        let directory = try TestDirectory(name: "digest-snooze-\(UUID().uuidString)")
        defer { directory.cleanup() }
        // 认不出的类型：自动整理不会碰它们，两个都是「等你决定」的可操作项。
        try directory.writeFile("note.xyz123", contents: "unknown", daysAgo: 20)
        try directory.writeFile("other.xyz789", contents: "unknown", daysAgo: 20)

        let notifications = FakeNotificationDeliverer()
        let clock = MutableDateProvider(Date())
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff(.default)),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: notifications,
            clock: clock,
            automaticallyBootstrap: false
        )

        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 8)

        // 第一条摘要报了两个文件，它们都被记成「已经通知过」。
        await model.setNotificationsEnabled(true)
        #expect(notifications.deliveries == [2])
        let note = try #require(model.reviewItems.first { $0.file.displayName == "note.xyz123" })
        #expect(model.settings.notifiedFileIDs.contains(note.id))

        // 用户对这个文件说「稍后提醒我」：到期时必须能再提醒，而不是被当成「旧建议原样不动」。
        await model.applyDecision(.snooze, to: note, snoozeDays: 7)
        #expect(!model.settings.notifiedFileIDs.contains(note.id))
        #expect(model.settings.lastDigestAt != nil, "不能顺手把每周额度清掉")

        // 过了提醒期，也过了每周一次的间隔。
        clock.advance(by: 8 * 86_400)
        await model.checkDuePrompts()
        #expect(model.dueItems.contains { $0.fileID == note.file.id })
        #expect(notifications.deliveries == [2, 2], "到期后应再发一条摘要")

        // 之后什么都没变：旧建议不反复通知。
        clock.advance(by: 8 * 86_400)
        await model.checkDuePrompts()
        #expect(notifications.deliveries == [2, 2], "原样不动的建议不该重复提醒")
    }

    // MARK: 到期条与列表一致

    @Test("保留期到期后：提示条说的文件确实回到了列表，再选「始终忽略」提示条立刻消失")
    func dueBarMatchesTheList() async throws {
        let directory = try TestDirectory(name: "due-bar-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)
        // 用真实时间的时钟：`applyDecision`、列表与到期检查都按同一个时钟算，避免注入固定时钟的测试互相干扰。
        let clock = MutableDateProvider(Date())
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(Self.autoSortOff(.default)),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            clock: clock,
            automaticallyBootstrap: false
        )

        await model.authorize(url: directory.root)
        await model.waitUntilIdle()
        model.startScan()
        await model.waitUntilIdle()

        let item = try #require(model.reviewItems.first { $0.file.displayName == "report.pdf" })
        await model.applyDecision(.keep, to: item)
        #expect(model.reviewItems.first?.suppression == .keep)
        #expect(model.dueItems.isEmpty)

        // 保留期过了：到期条出现，列表里的抑制也要一起解除，否则条说「回到了列表」、
        // 文件却还灰在「已忽略或稍后」下面。
        clock.advance(by: 8 * 86_400)
        await model.checkDuePrompts()
        #expect(model.dueItems.count == 1)
        #expect(model.reviewItems.first?.suppression == nil)

        // 用户改选「始终忽略」：过期的保留还在，但文件已被忽略，提示条不该继续说它回来了。
        let refreshed = try #require(model.reviewItems.first)
        await model.applyDecision(.ignore, to: refreshed)
        #expect(model.dueItems.isEmpty)
        #expect(model.reviewItems.first?.suppression == .ignore)
    }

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
