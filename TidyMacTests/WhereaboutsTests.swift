import AppKit
import Foundation
import Testing
@testable import TidyMac

@MainActor
@Suite("文件去向与应用内更新")
struct WhereaboutsTests {
    private let grantID = UUID()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func version(_ seed: UInt64) -> FileVersion {
        FileVersion(identity: FileIdentity(deviceID: 1, fileID: seed), size: 10, modifiedAt: start, statusChangedAt: start)
    }

    private func item(_ source: String, target: String?, actual: String? = nil, status: ItemStatus = .succeeded) -> OperationItem {
        OperationItem(
            fileID: UUID(),
            sourceRelativePath: source,
            targetRelativePath: target,
            expectedVersion: version(1),
            status: status,
            actualRelativePath: actual
        )
    }

    private func record(
        _ original: String,
        to result: String?,
        action: OperationAction = .archive,
        kind: FileKind? = .documents,
        fileID: UUID = UUID(),
        id: UUID = UUID(),
        status: ItemStatus = .succeeded,
        minutesAgo: Double,
        restores: UUID? = nil,
        grant: UUID? = nil,
        origin: PlanOrigin = .autoSort
    ) -> OperationRecord {
        OperationRecord(
            id: id, planID: UUID(), itemID: UUID(), fileID: fileID, grantID: grant ?? grantID,
            action: action, originalRelativePath: original, originalDisplayName: original,
            resultingRelativePath: result, resultingTrashPath: nil,
            versionBefore: version(1), versionAfter: nil, categoryID: kind?.categoryID,
            status: status, issue: nil, recordedAt: start.addingTimeInterval(-minutesAgo * 60),
            restoresRecordID: restores, origin: origin
        )
    }

    // MARK: MoveBatch

    @Test("一次整理只收成功的条目；重名加后缀时用实际路径；废纸篓没有目标路径")
    func batchFromPlans() throws {
        let docs = OperationPlan(
            grantID: grantID, action: .archive, targetCategoryID: FileKind.documents.categoryID,
            items: [
                item("a.pdf", target: "文档/a.pdf", actual: "文档/a (2).pdf"),
                item("b.pdf", target: "文档/b.pdf"),
                item("c.pdf", target: "文档/c.pdf", status: .skipped),
            ],
            createdAt: start
        )
        let images = OperationPlan(
            grantID: grantID, action: .archive, targetCategoryID: FileKind.images.categoryID,
            items: [item("p.png", target: "图片/p.png")],
            createdAt: start
        )
        let batch = try #require(MoveBatch.from(plans: [images, docs], origin: .autoSort, rootName: "下载"))

        #expect(batch.moves.count == 3)
        #expect(batch.moves.first { $0.displayName == "a.pdf" }?.toRelativePath == "文档/a (2).pdf")
        #expect(batch.moves.first { $0.displayName == "a.pdf" }?.breadcrumb(rootName: "下载") == ["下载", "文档", "a (2).pdf"])
        // 去处按文件数排序：文档 2 > 图片 1
        #expect(batch.destinations.map(\.label) == ["文档", "图片"])
        #expect(batch.destinations.map(\.count) == [2, 1])
        #expect(batch.title == "自动整理了 3 个文件")

        let trash = OperationPlan(
            grantID: grantID, action: .trash, targetCategoryID: nil,
            items: [item("old.dmg", target: nil)], createdAt: start
        )
        let trashBatch = try #require(MoveBatch.from(plans: [trash], origin: .manual, rootName: "下载"))
        #expect(trashBatch.moves[0].toRelativePath == nil)
        #expect(trashBatch.moves[0].destinationLabel(rootName: "下载") == "废纸篓")
        #expect(trashBatch.title == "移到废纸篓了 1 个文件")
    }

    @Test("混合类别计划生成 MoveBatch 时，每个移动事件保留各自条目的 FileKind")
    func batchFromMixedCategoryPlan() throws {
        let mixed = OperationPlan(
            grantID: grantID,
            action: .archive,
            targetCategoryID: nil,
            items: [
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "a.pdf",
                    targetRelativePath: "文档/a.pdf",
                    categoryID: FileKind.documents.categoryID,
                    expectedVersion: version(1),
                    status: .succeeded,
                    actualRelativePath: "文档/a.pdf"
                ),
                OperationItem(
                    fileID: UUID(),
                    sourceRelativePath: "p.png",
                    targetRelativePath: "图片/p.png",
                    categoryID: FileKind.images.categoryID,
                    expectedVersion: version(2),
                    status: .succeeded,
                    actualRelativePath: "图片/p.png"
                ),
            ],
            createdAt: start
        )
        let batch = try #require(MoveBatch.from(plans: [mixed], origin: .manual, rootName: "下载"))
        let kindByName = Dictionary(uniqueKeysWithValues: batch.moves.map { ($0.displayName, $0.kind) })
        #expect(kindByName["a.pdf"] == .documents)
        #expect(kindByName["p.png"] == .images)
        #expect(batch.destinations.map(\.label) == ["文档", "图片"])
        #expect(batch.destinations.map(\.symbol) == [FileKind.documents.systemImage, FileKind.images.systemImage])
    }

    @Test("一个都没成功时不产生提示")
    func emptyBatchIsNil() {
        let plan = OperationPlan(
            grantID: grantID, action: .archive, targetCategoryID: FileKind.documents.categoryID,
            items: [item("a.pdf", target: "文档/a.pdf", status: .failed)], createdAt: start
        )
        #expect(MoveBatch.from(plans: [plan], origin: .autoSort, rootName: "下载") == nil)
    }

    // MARK: 现在在哪

    @Test("地图只算现在还在那里的：放回原位的不算，同一文件只认最近一次，其他目录的不算")
    func destinationsFromRecords() {
        let restoredID = UUID()
        let movedTwice = UUID()
        let records = [
            record("x.pdf", to: "x.pdf", action: .restore, minutesAgo: 1, restores: restoredID),
            record("x.pdf", to: "文档/x.pdf", id: restoredID, minutesAgo: 5),
            record("y.png", to: "图片/y.png", kind: .images, fileID: movedTwice, minutesAgo: 2),
            record("y.png", to: "文档/y.png", fileID: movedTwice, minutesAgo: 10),
            record("z.zip", to: "压缩包/z.zip", kind: .archives, minutesAgo: 3),
            record("skip.pdf", to: nil, status: .skipped, minutesAgo: 4),
            record("t.dmg", to: nil, action: .trash, kind: nil, minutesAgo: 6),
            record("other.pdf", to: "文档/other.pdf", minutesAgo: 1, grant: UUID()),
            record("Folder", to: "文件夹/Folder", kind: nil, minutesAgo: 7, origin: .manual),
        ]
        let folders = Whereabouts.destinations(from: records, grantID: grantID)

        // 顺序：类别表顺序（文档、软件、图片、音视频、压缩包…），其余按名字。
        #expect(folders.map(\.relativePath) == ["图片", "压缩包", "文件夹"])
        #expect(folders[0].files.map(\.displayName) == ["y.png"])
        #expect(folders[0].kind == .images)
        #expect(folders[2].kind == nil)
        #expect(folders[2].autoSortedCount == 0)
    }

    @Test("已不见的归档记录从现在在哪中排除，且不会把同一文件更早的旧记录重新带出来")
    func destinationsSkipMissingWithoutResurrectingOlderRecord() {
        let sameFile = UUID()
        let latestID = UUID()
        let keptID = UUID()
        let records = [
            record("a.pdf", to: "文档/a.pdf", fileID: sameFile, id: latestID, minutesAgo: 1),
            record("a.pdf", to: "图片/a.pdf", kind: .images, fileID: sameFile, id: UUID(), minutesAgo: 10),
            record("b.png", to: "图片/b.png", kind: .images, id: keptID, minutesAgo: 2),
        ]
        let folders = Whereabouts.destinations(from: records, grantID: grantID, missingRecordIDs: [latestID])
        #expect(folders.map(\.relativePath) == ["图片"])
        #expect(folders[0].files.map(\.id) == [keptID])
    }

    @Test("归档文件从磁盘删除后，恢复候选标为 sourceMissing，现在在哪不再列出它")
    func deletedArchivedFileDropsOutOfDestinationFolders() async throws {
        let directory = try TestDirectory(name: "whereabouts-missing-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("gone.pdf", contents: "gone", daysAgo: 20)
        try directory.writeFile("here.png", contents: "here", daysAgo: 20)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: UnavailableClassifier(),
            extractor: DocumentTextExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 10)
        #expect(directory.exists("文档/gone.pdf"))
        #expect(directory.exists("图片/here.png"))
        #expect(Set(model.destinationFolders.map(\.relativePath)) == ["文档", "图片"])

        try FileManager.default.removeItem(at: directory.root.appendingPathComponent("文档/gone.pdf"))
        await model.refreshFromRepository()

        let goneCandidate = try #require(model.restoreCandidates.first { $0.displayName == "gone.pdf" })
        #expect(goneCandidate.isSourceMissing)
        let hereCandidate = try #require(model.restoreCandidates.first { $0.displayName == "here.png" })
        #expect(!hereCandidate.isSourceMissing)
        #expect(model.destinationFolders.map(\.relativePath) == ["图片"])
    }

    @Test("启动后是否自动打开主窗口：登录启动和自动更新后重启留在菜单栏，无目录／失效／紧急问题仍打开")
    func initialWindowPolicy() {
        // 手动冷启动：打开窗口
        #expect(InitialWindowPolicy.shouldOpenMainWindow(
            launchedAsLoginItem: false, launchedAfterAutoUpdate: false,
            hasGrant: true, grantIsActive: true, hasUrgentIssue: false
        ))
        // 登录项启动／自动更新后重启，且授权正常无紧急问题：留在菜单栏
        #expect(!InitialWindowPolicy.shouldOpenMainWindow(
            launchedAsLoginItem: true, launchedAfterAutoUpdate: false,
            hasGrant: true, grantIsActive: true, hasUrgentIssue: false
        ))
        #expect(!InitialWindowPolicy.shouldOpenMainWindow(
            launchedAsLoginItem: false, launchedAfterAutoUpdate: true,
            hasGrant: true, grantIsActive: true, hasUrgentIssue: false
        ))
        // 没选目录、授权失效或有必须马上处理的问题：仍然打开窗口
        #expect(InitialWindowPolicy.shouldOpenMainWindow(
            launchedAsLoginItem: true, launchedAfterAutoUpdate: false,
            hasGrant: false, grantIsActive: false, hasUrgentIssue: false
        ))
        #expect(InitialWindowPolicy.shouldOpenMainWindow(
            launchedAsLoginItem: true, launchedAfterAutoUpdate: false,
            hasGrant: true, grantIsActive: false, hasUrgentIssue: false
        ))
        #expect(InitialWindowPolicy.shouldOpenMainWindow(
            launchedAsLoginItem: false, launchedAfterAutoUpdate: true,
            hasGrant: true, grantIsActive: true, hasUrgentIssue: true
        ))

        // 一次性标记：读一次就清掉
        let suiteName = "TidyMacTests.initialWindow.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        #expect(!InitialWindowPolicy.consumePostAutoUpdateLaunch(defaults: defaults))
        InitialWindowPolicy.markAutoUpdateInstallStarting(defaults: defaults)
        #expect(InitialWindowPolicy.consumePostAutoUpdateLaunch(defaults: defaults))
        #expect(!InitialWindowPolicy.consumePostAutoUpdateLaunch(defaults: defaults))

        // Apple Event 检测
        let loginEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        loginEvent.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: AEKeyword(keyAELaunchedAsLogInItem))
        #expect(InitialWindowPolicy.isLoginItemLaunchEvent(loginEvent))
        #expect(!InitialWindowPolicy.isLoginItemLaunchEvent(nil))
        let plainEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        #expect(!InitialWindowPolicy.isLoginItemLaunchEvent(plainEvent))

        // 系统实际的写法：把 keyAELaunchedAsLogInItem 作为 keyAEPropData 参数的枚举值。
        let propDataEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        propDataEvent.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )
        #expect(InitialWindowPolicy.isLoginItemLaunchEvent(propDataEvent))

        // propData 里是别的枚举值：不算登录项启动。
        let otherPropEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        otherPropEvent.setParam(NSAppleEventDescriptor(enumCode: OSType(kAEYes)), forKeyword: AEKeyword(keyAEPropData))
        #expect(!InitialWindowPolicy.isLoginItemLaunchEvent(otherPropEvent))

        // 不是「打开应用」事件：即使带着同样的参数也不算。
        let otherEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        otherEvent.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )
        #expect(!InitialWindowPolicy.isLoginItemLaunchEvent(otherEvent))
    }

    // MARK: 以后

    @Test("规则表：你的偏好在最前，安全箱先于扩展名，认不出的留在原地放最后")
    func routesOrder() {
        let rules = [
            PreferenceRule(condition: .fileExtension("aar"), targetCategoryID: FileKind.archives.categoryID, createdAt: start),
            PreferenceRule(condition: .fileExtension("off"), targetCategoryID: FileKind.media.categoryID, isEnabled: false, createdAt: start),
        ]
        let routes = Whereabouts.routes(preferenceRules: rules)
        #expect(routes.first?.source == .preference)
        #expect(routes.first?.folder == "压缩包")
        #expect(routes.filter { $0.source == .preference }.count == 1)
        #expect(routes[1].source == .sensitive)
        #expect(routes[1].folder == "安全箱")
        #expect(routes.last?.source == .stays)
        #expect(routes.last?.folder == nil)
        #expect(routes.contains { $0.folder == "文档" && $0.matches.contains(".pdf") })
    }

    // MARK: 设置

    @Test("旧设置没有 showMoveToast 字段时默认开启")
    func showMoveToastDefaultsOn() throws {
        let legacy = #"{"contentAnalysisEnabled":false,"notificationsEnabled":false,"launchAtLoginEnabled":false,"isPaused":false,"autoSortEnabled":false,"autoSortDecided":false,"autoSortDelayMinutes":60,"notifiedFileIDs":[]}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacy.utf8))
        #expect(decoded.showMoveToast)
        #expect(AppSettings.default.showMoveToast)
    }

    // MARK: 端到端：自动整理后发出去向

    @Test("自动整理搬动文件后，模型发出一次去向提示，内容与实际位置一致")
    func autoSortPublishesMoveBatch() async throws {
        let directory = try TestDirectory(name: "whereabouts-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", contents: "pdf", daysAgo: 0)
        try directory.writeFile("photo.png", contents: "png", daysAgo: 0)
        try directory.writeFile("mystery.xyz123", contents: "?", daysAgo: 0)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: UnavailableClassifier(),
            extractor: DocumentTextExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
        var published: [MoveBatch] = []
        model.onMovesCompleted = { published.append($0) }

        await model.authorize(url: directory.root)
        model.startScan()
        await model.waitUntilIdle(timeout: 10)

        // 还在等待期：「接下来」里能看到它们要去哪，认不出的不在里面。
        await model.refreshAutoSortPreview()
        let upcoming = Dictionary(uniqueKeysWithValues: model.autoSortPreview.upcoming.map { ($0.displayName, $0.kind) })
        #expect(upcoming["report.pdf"] == .documents)
        #expect(upcoming["photo.png"] == .images)
        #expect(upcoming["mystery.xyz123"] == nil)
        #expect(published.isEmpty)

        await model.sortNowSkippingDelay()
        await model.waitUntilIdle(timeout: 10)

        let batch = try #require(published.last)
        #expect(model.lastMoveBatch == batch)
        #expect(batch.origin == .autoSort)
        #expect(Set(batch.moves.compactMap(\.toRelativePath)) == ["文档/report.pdf", "图片/photo.png"])
        for path in batch.moves.compactMap(\.toRelativePath) {
            #expect(directory.exists(path))
        }
        #expect(Set(model.destinationFolders.map(\.relativePath)) == ["文档", "图片"])
        #expect(directory.exists("mystery.xyz123"))
    }

    // MARK: 应用内更新

    @Test("应用内更新：测试宿主、开发探针、占位公钥、未展开的变量、非 https 都不启动")
    func updateGate() {
        let app = URL(fileURLWithPath: "/Applications/Tidy Mac.app")
        let good: [String: Any] = [
            "SUFeedURL": "https://github.com/mammut001/tidy-mac/releases/latest/download/appcast.xml",
            "SUPublicEDKey": "T+l3HfUKjJrPe23a7hfPJg5mvFJTvgAtUNBJdHybKYo=",
        ]
        #expect(UpdateGate.shouldStartUpdater(bundleURL: app, infoDictionary: good, isIsolated: false, isProbe: false))
        #expect(!UpdateGate.shouldStartUpdater(bundleURL: app, infoDictionary: good, isIsolated: true, isProbe: false))
        #expect(!UpdateGate.shouldStartUpdater(bundleURL: app, infoDictionary: good, isIsolated: false, isProbe: true))
        #expect(!UpdateGate.shouldStartUpdater(
            bundleURL: URL(fileURLWithPath: "/tmp/TidyMac"), infoDictionary: good, isIsolated: false, isProbe: false
        ))

        var placeholder = good
        placeholder["SUPublicEDKey"] = UpdateGate.placeholderPublicKey
        #expect(!UpdateGate.shouldStartUpdater(bundleURL: app, infoDictionary: placeholder, isIsolated: false, isProbe: false))

        var unexpanded = good
        unexpanded["SUPublicEDKey"] = "$(TIDYMAC_SPARKLE_PUBLIC_KEY)"
        #expect(!UpdateGate.shouldStartUpdater(bundleURL: app, infoDictionary: unexpanded, isIsolated: false, isProbe: false))

        var http = good
        http["SUFeedURL"] = "http://example.com/appcast.xml"
        #expect(!UpdateGate.shouldStartUpdater(bundleURL: app, infoDictionary: http, isIsolated: false, isProbe: false))

        // 本测试宿主自身：一定不启动。
        #expect(!UpdateController.shared.isActive)
    }

    @Test("去向提示停留时长与减少动态效果行为")
    func moveToastTimingAndReduceMotion() {
        #expect(MoveToastTiming.visibleSeconds(voiceOver: false) == 9)
        #expect(MoveToastTiming.visibleSeconds(voiceOver: true) == 15)
        #expect(!MoveFlightBehavior.shouldStartFinished(startsFinished: false, reduceMotion: false))
        #expect(MoveFlightBehavior.shouldStartFinished(startsFinished: false, reduceMotion: true))
        #expect(MoveFlightBehavior.shouldStartFinished(startsFinished: true, reduceMotion: false))
        #expect(MoveFlightBehavior.shouldStartFinished(startsFinished: true, reduceMotion: true))
    }

    @Test("自动整理进安全箱的文件，去向提示不显示文件名；手动确认的照常显示")
    func moveToastHidesAutoSortedSafeBoxFileNames() {
        // 卡片会在别的应用上面自动弹出：正在投屏或全屏演示时，文件名和「安全箱」一起暴露给别人。
        #expect(MoveToastPrivacy.hidesFileName(origin: .autoSort, kind: .safeBox))
        // 手动整理是用户刚亲手选的这些文件，照常显示名字。
        #expect(!MoveToastPrivacy.hidesFileName(origin: .manual, kind: .safeBox))
        // 普通类别不受影响。
        #expect(!MoveToastPrivacy.hidesFileName(origin: .autoSort, kind: .documents))
        #expect(!MoveToastPrivacy.hidesFileName(origin: .autoSort, kind: .images))
        #expect(!MoveToastPrivacy.hidesFileName(origin: .autoSort, kind: nil))
        #expect(MoveToastPrivacy.hiddenFileNameLabel == "敏感文件")
    }

    @Test("自动整理一批文件时，每个移动事件按各自的类别决定是否隐去名字")
    func moveToastPrivacyAppliesPerMove() throws {
        let plan = OperationPlan(
            grantID: grantID, action: .archive, targetCategoryID: nil,
            items: [
                OperationItem(
                    fileID: UUID(), sourceRelativePath: "张三护照扫描.pdf", targetRelativePath: "安全箱/张三护照扫描.pdf",
                    categoryID: FileKind.safeBox.categoryID, expectedVersion: version(1),
                    status: .succeeded, actualRelativePath: "安全箱/张三护照扫描.pdf"
                ),
                OperationItem(
                    fileID: UUID(), sourceRelativePath: "report.pdf", targetRelativePath: "文档/report.pdf",
                    categoryID: FileKind.documents.categoryID, expectedVersion: version(2),
                    status: .succeeded, actualRelativePath: "文档/report.pdf"
                ),
            ],
            createdAt: start
        )
        let batch = try #require(MoveBatch.from(plans: [plan], origin: .autoSort, rootName: "下载"))
        let hidden = batch.moves.filter { MoveToastPrivacy.hidesFileName(origin: batch.origin, kind: $0.kind) }
        #expect(hidden.map(\.displayName) == ["张三护照扫描.pdf"])
        #expect(batch.moves.count == 2)
    }

    @Test("安装位置判断：AppTranslocation 和只读卷给出提示，应用程序目录与启动卷不提示")
    func updateInstallLocationIssue() {
        #expect(UpdateGate.installLocationIssue(bundleURL: URL(fileURLWithPath: "/Applications/Tidy Mac.app")) == nil)
        #expect(UpdateGate.installLocationIssue(bundleURL: URL(fileURLWithPath: "/Users/demo/Downloads/Tidy Mac.app")) == nil)
        #expect(UpdateGate.installLocationIssue(
            bundleURL: URL(fileURLWithPath: "/private/var/folders/xx/yy/T/AppTranslocation/1234-ABCD/d/Tidy Mac.app")
        ) == .translocated)
        #expect(UpdateGate.installLocationIssue(
            bundleURL: URL(fileURLWithPath: "/Volumes/Tidy Mac/Tidy Mac.app"),
            resolveSymlinks: { $0 }, isReadOnly: { _ in true }
        ) == .mountedVolume)
        #expect(UpdateGate.installLocationIssue(
            bundleURL: URL(fileURLWithPath: "/Volumes/外接硬盘/Tidy Mac.app"),
            resolveSymlinks: { $0 }, isReadOnly: { _ in false }
        ) == nil, "可写的外接硬盘照常能更新")
        #expect(UpdateGate.installLocationIssue(
            bundleURL: URL(fileURLWithPath: "/Volumes/Macintosh HD/Applications/Tidy Mac.app"),
            resolveSymlinks: { url in
                url.path == "/Volumes/Macintosh HD" ? URL(fileURLWithPath: "/", isDirectory: true) : url
            }, isReadOnly: { _ in true }
        ) == nil)
    }

    @Test("版本号与上次检查时间的文案")
    func updateFormatting() {
        #expect(UpdateFormatting.versionString(marketing: "0.2.0", build: "2") == "0.2.0 (2)")
        #expect(UpdateFormatting.versionString(marketing: "0.2.0", build: "0.2.0") == "0.2.0")
        #expect(UpdateFormatting.versionString(marketing: nil, build: "2") == "—")
        let now = Date()
        #expect(UpdateFormatting.lastCheckDescription(date: nil, now: now) == "还没检查过")
        #expect(UpdateFormatting.lastCheckDescription(date: now.addingTimeInterval(-30), now: now) == "刚刚")
        #expect(UpdateFormatting.lastCheckDescription(date: now.addingTimeInterval(-600), now: now) == "10 分钟前")
        #expect(UpdateFormatting.lastCheckDescription(date: now.addingTimeInterval(-7_200), now: now) == "2 小时前")
    }
}

@Suite("自动更新：安装时机与发布配置")
struct AutoUpdatePolicyTests {
    @Test func installsOnlyWhenIdleAndNoWindow() {
        #expect(UpdateInstallPolicy.canInstallNow(isBusy: false, hasVisibleWindow: false))
        #expect(!UpdateInstallPolicy.canInstallNow(isBusy: true, hasVisibleWindow: false), "正在扫描或移动文件时不能打断")
        #expect(!UpdateInstallPolicy.canInstallNow(isBusy: false, hasVisibleWindow: true), "有打开的窗口时不能突然重启")
        #expect(!UpdateInstallPolicy.canInstallNow(isBusy: false, hasVisibleWindow: false, autoInstall: false),
                "下载好之后关掉了自动安装，就不能再替用户重启")
    }

    @Test("换语言后的「立即重新启动」：正忙时只说明原因，不启动新的")
    @MainActor func relaunchWaitsForBusyWork() {
        var events: [String] = []
        InterfaceLanguage.relaunch(isBusy: true, warn: { events.append("warn") }, open: { events.append("open") })
        InterfaceLanguage.relaunch(isBusy: false, warn: { events.append("warn") }, open: { events.append("open") })
        #expect(events == ["warn", "open"])
    }

    @Test func detectsJustUpdated() {
        #expect(UpdateInstallPolicy.justUpdated(previous: "0.2.1", current: "0.3.0") == "0.3.0")
        #expect(UpdateInstallPolicy.justUpdated(previous: nil, current: "0.3.0") == nil, "第一次运行不算更新")
        #expect(UpdateInstallPolicy.justUpdated(previous: "0.3.0", current: "0.3.0") == nil)
    }

    @Test("Info.plist：默认自动下载安装、每 6 小时检查、更新走 Sparkle 的 XPC 服务")
    func infoPlistEnablesAutomaticUpdates() throws {
        let info = try #require(Bundle(for: AppModel.self).infoDictionary)
        #expect(info["SUEnableAutomaticChecks"] as? Bool == true)
        #expect(info["SUAutomaticallyUpdate"] as? Bool == true)
        #expect(info["SUAllowsAutomaticUpdates"] as? Bool == true)
        #expect((info["SUScheduledCheckInterval"] as? Int) == 21_600)
        #expect(info["SUEnableDownloaderService"] as? Bool == true)
        #expect(info["SUEnableInstallerLauncherService"] as? Bool == true)
        #expect((info["SUFeedURL"] as? String)?.hasPrefix("https://") == true)
    }

    @Test("Info.plist：解压前校验更新包 EdDSA 签名")
    func infoPlistVerifiesUpdateBeforeExtraction() throws {
        let info = try #require(Bundle(for: AppModel.self).infoDictionary)
        #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
    }

    @Test("应用本体没有网络权限：下载只走 Sparkle 的下载服务")
    func appHasNoNetworkEntitlement() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TidyMac/Resources/TidyMac.entitlements")
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("com.apple.security.app-sandbox"))
        #expect(!text.contains("com.apple.security.network"))
    }

    @Test("发布与更新管道配置不变量：mach-lookup、仓库地址、EdDSA 公钥与 Info.plist 变量")
    func updatePlumbingConfigInvariants() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()

        // 1) Entitlements 的 mach-lookup 必须精确包含 -spks 与 -spki
        let entitlementsURL = repoRoot.appendingPathComponent("TidyMac/Resources/TidyMac.entitlements")
        let entitlementsData = try Data(contentsOf: entitlementsURL)
        let entitlements = try #require(
            try PropertyListSerialization.propertyList(from: entitlementsData, options: [], format: nil) as? [String: Any]
        )
        let machLookup = entitlements["com.apple.security.temporary-exception.mach-lookup.global-name"] as? [String]
        #expect(machLookup == [
            "$(PRODUCT_BUNDLE_IDENTIFIER)-spks",
            "$(PRODUCT_BUNDLE_IDENTIFIER)-spki",
        ])

        // 2) Info.plist 源文件中的 SUFeedURL / SUPublicEDKey 必须保持构建变量引用，且开启解压前验签
        let infoPlistURL = repoRoot.appendingPathComponent("TidyMac/Resources/Info.plist")
        let infoPlistData = try Data(contentsOf: infoPlistURL)
        let sourceInfo = try #require(
            try PropertyListSerialization.propertyList(from: infoPlistData, options: [], format: nil) as? [String: Any]
        )
        #expect(sourceInfo["SUFeedURL"] as? String == "$(TIDYMAC_SPARKLE_FEED_URL)")
        #expect(sourceInfo["SUPublicEDKey"] as? String == "$(TIDYMAC_SPARKLE_PUBLIC_KEY)")
        #expect(sourceInfo["SUVerifyUpdateBeforeExtraction"] as? Bool == true)

        // 3) project.yml 的 TIDYMAC_SPARKLE_FEED_URL 必须与 make-release.sh / publish-release.sh 的 REPO_SLUG 一致
        func shellRepoSlug(scriptRelativePath: String) throws -> String? {
            let text = try String(contentsOf: repoRoot.appendingPathComponent(scriptRelativePath), encoding: .utf8)
            for rawLine in text.split(separator: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("REPO_SLUG=\"") && line.hasSuffix("\"") {
                    return String(line.dropFirst("REPO_SLUG=\"".count).dropLast())
                }
            }
            return nil
        }

        let makeSlug = try #require(try shellRepoSlug(scriptRelativePath: "scripts/make-release.sh"))
        let publishSlug = try #require(try shellRepoSlug(scriptRelativePath: "scripts/publish-release.sh"))
        #expect(makeSlug == publishSlug)

        let projectYML = try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        let feedLine = try #require(
            projectYML.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix("TIDYMAC_SPARKLE_FEED_URL:") }
        )
        let rawFeed = feedLine
            .dropFirst("TIDYMAC_SPARKLE_FEED_URL:".count)
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        #expect(rawFeed == "https://github.com/\(makeSlug)/releases/latest/download/appcast.xml")

        // 4) config/sparkle-public-ed-key.txt 必须是非占位符的 32 字节 base64 Ed25519 公钥
        let keyText = try String(
            contentsOf: repoRoot.appendingPathComponent("config/sparkle-public-ed-key.txt"),
            encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!keyText.isEmpty)
        #expect(keyText != UpdateGate.placeholderPublicKey)
        let keyBytes = try #require(Data(base64Encoded: keyText))
        #expect(keyBytes.count == 32)
    }

    @Test("更新健康状态：成功、失败、连续失败、无新版本按成功算、成功后清零")
    func updateHealthTracking() {
        var health = UpdateHealth()
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = t1.addingTimeInterval(600)
        let t3 = t2.addingTimeInterval(600)
        let t4 = t3.addingTimeInterval(600)

        #expect(health.lastSuccessfulCheck == nil)
        #expect(health.lastFailure == nil)
        #expect(health.consecutiveFailures == 0)

        health.recordCycle(isBenign: true, errorMessage: nil, at: t1)
        #expect(health.lastSuccessfulCheck == t1)
        #expect(health.lastFailure == nil)
        #expect(health.consecutiveFailures == 0)

        health.recordCycle(isBenign: false, errorMessage: "appcast 404", at: t2)
        #expect(health.lastSuccessfulCheck == t1)
        #expect(health.lastFailure == .init(message: "appcast 404", date: t2))
        #expect(health.consecutiveFailures == 1)

        health.recordCycle(isBenign: false, errorMessage: "   ", at: t3)
        #expect(health.lastSuccessfulCheck == t1)
        #expect(health.lastFailure == .init(message: "更新检查失败", date: t3))
        #expect(health.consecutiveFailures == 2)

        // SUNoUpdateError / SUInstallationCanceledError 归类为 benign（成功），并清零失败状态。
        health.recordCycle(isBenign: true, errorMessage: "No update found", at: t4)
        #expect(health.lastSuccessfulCheck == t4)
        #expect(health.lastFailure == nil)
        #expect(health.consecutiveFailures == 0)
    }

    @Test("暂存更新状态：失败周期清掉暂存版本与安装闭包；成功周期保留；空闲时「现在更新」立即调用")
    @MainActor func stagedUpdateLifecycle() {
        let controller = UpdateController.shared
        let previousBusy = UpdateController.isAppBusy
        defer {
            UpdateController.isAppBusy = previousBusy
            controller.clearStagedUpdate()
        }

        var installed = 0
        controller.setStagedUpdateForTesting(version: "0.9.0", install: { installed += 1 })
        #expect(controller.stagedUpdateVersion == "0.9.0")

        // 正常结束（例如刚下载完等待退出安装）不能清掉暂存状态。
        controller.handleCycleOutcome(isBenign: true, errorMessage: nil)
        #expect(controller.stagedUpdateVersion == "0.9.0")

        // 周期失败中止时必须清掉暂存状态，避免永远卡住。
        controller.handleCycleOutcome(isBenign: false, errorMessage: "signature invalid")
        #expect(controller.stagedUpdateVersion == nil)
        #expect(controller.health.lastFailure?.message == "signature invalid")
        controller.installStagedUpdate()
        #expect(installed == 0)

        // 用户点「现在更新」且应用空闲时立即执行安装闭包。
        UpdateController.isAppBusy = { false }
        controller.setStagedUpdateForTesting(version: "0.9.1", install: { installed += 1 })
        controller.installStagedUpdate()
        #expect(installed == 1)

        // 若退出被拒绝，安装闭包仍保留，再次点「现在更新」仍会调用；clearStagedUpdate 后才失效。
        controller.installStagedUpdate()
        #expect(installed == 2)
        controller.clearStagedUpdate()
        controller.installStagedUpdate()
        #expect(installed == 2)
    }

    @Test("提醒模式下找到新版本：清除之前的「上次检查失败」并记录成功时间")
    @MainActor func validUpdateFoundClearsStaleFailure() {
        let controller = UpdateController.shared
        let foundAt = Date(timeIntervalSince1970: 1_800_001_234)
        controller.handleCycleOutcome(isBenign: false, errorMessage: "offline")
        #expect(controller.health.lastFailure != nil)

        controller.recordValidUpdateFound(at: foundAt)
        #expect(controller.health.lastFailure == nil)
        #expect(controller.health.lastSuccessfulCheck == foundAt)
        #expect(controller.health.consecutiveFailures == 0)
    }

    @Test("设置里的自动检查说明：关闭自动检查时不再声称每 6 小时检查")
    func autoCheckDescriptionReflectsToggleState() {
        let offWithDownloadOn = UpdateFormatting.autoCheckDescription(
            checksAutomatically: false,
            downloadsAutomatically: true
        )
        let offWithDownloadOff = UpdateFormatting.autoCheckDescription(
            checksAutomatically: false,
            downloadsAutomatically: false
        )
        let reminderMode = UpdateFormatting.autoCheckDescription(
            checksAutomatically: true,
            downloadsAutomatically: false
        )
        let autoMode = UpdateFormatting.autoCheckDescription(
            checksAutomatically: true,
            downloadsAutomatically: true
        )
        #expect(!offWithDownloadOn.contains("每 6 小时"))
        #expect(offWithDownloadOn.contains("自动检查已关闭"))
        #expect(!offWithDownloadOff.contains("每 6 小时"))
        #expect(offWithDownloadOff.contains("自动检查已关闭"))
        #expect(reminderMode.contains("每 6 小时"))
        #expect(reminderMode.contains("只有你点「更新」"))
        #expect(autoMode.contains("每 6 小时"))
        #expect(autoMode.contains("后台下载"))
    }

    @Test("废纸篓批次在文件去向和提示条里都指向打开废纸篓，而不是说文件丢失")
    func trashBatchRoutesToOpenTrash() throws {
        let grantID = UUID()
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let version = FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: 100, modifiedAt: now, statusChangedAt: now)
        let trashPlan = OperationPlan(
            grantID: grantID, action: .trash, targetCategoryID: nil,
            items: [OperationItem(fileID: UUID(), sourceRelativePath: "old.dmg", targetRelativePath: nil,
                                  expectedVersion: version, status: .succeeded)],
            createdAt: now
        )
        let trashBatch = try #require(MoveBatch.from(plans: [trashPlan], origin: .manual, rootName: "下载"))
        #expect(WhereaboutsWindow.isTrashBatch(trashBatch))

        let archivePlan = OperationPlan(
            grantID: grantID, action: .archive, targetCategoryID: FileKind.documents.categoryID,
            items: [OperationItem(fileID: UUID(), sourceRelativePath: "a.pdf", targetRelativePath: "文档/a.pdf",
                                  expectedVersion: version, status: .succeeded, actualRelativePath: "文档/a.pdf")],
            createdAt: now
        )
        let archiveBatch = try #require(MoveBatch.from(plans: [archivePlan], origin: .manual, rootName: "下载"))
        #expect(!WhereaboutsWindow.isTrashBatch(archiveBatch))

        let root = URL(fileURLWithPath: "/Users/demo/Downloads", isDirectory: true)
        #expect(MoveToastView.revealTarget(moves: trashBatch.moves, rootURL: root, exists: { _ in false }) == .trash)
        #expect(MoveToastView.revealTarget(moves: archiveBatch.moves, rootURL: root, exists: { _ in true })
                == .files([root.appendingPathComponent("文档/a.pdf")]))
        #expect(MoveToastView.revealTarget(moves: archiveBatch.moves, rootURL: root, exists: { _ in false }) == .root(root))
    }
}
