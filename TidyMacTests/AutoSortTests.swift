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
        size: Int64 = 100,
        modifiedAt: Date? = nil
    ) -> FileRecord {
        let version = FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: seed),
            size: size,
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
            byteCount: size,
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

    @Test("偏好规则指向手动归档类别（票据等）时留在原地等手动归档，不按扩展名搬进文档")
    func preferenceTargetingManualCategoryHoldsTheFile() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let file = makeFile(
            name: "invoice.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400)
        )
        let rule = PreferenceRule(
            condition: .fileExtension("pdf"),
            targetCategoryID: ArchiveCategories.receipts.id,
            createdAt: start
        )

        let decisions = sorter.evaluate(
            files: [file],
            decisions: [],
            preferenceRules: [rule],
            autoSortEnabled: true
        )

        // 以前这里跳过这条规则，pdf 于是按扩展名被搬进「文档」，与用户存下的偏好相反。
        #expect(!decisions[0].shouldMove)
        #expect(decisions[0].kind == .unsorted)
        #expect(decisions[0].reason.contains("票据"))
        #expect(!decisions[0].reason.contains("认不出"))
    }

    @Test("偏好规则指向未知类别时仍按扩展名判断，不会因此把文件锁在原地")
    func preferenceWithUnknownCategoryStillFallsThrough() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let file = makeFile(
            name: "report.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400)
        )
        // 旧版本或手改过的状态文件里可能有已经不存在的类别 ID。
        let rule = PreferenceRule(
            condition: .fileExtension("pdf"),
            targetCategoryID: "some-removed-category",
            createdAt: start
        )

        let decisions = sorter.evaluate(
            files: [file],
            decisions: [],
            preferenceRules: [rule],
            autoSortEnabled: true
        )

        #expect(decisions[0].shouldMove)
        #expect(decisions[0].kind == .documents)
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

    @Test("带服务名或外语的疑似密码表留在原地等待判断，不静默归入文档")
    func uncertainPasswordNamesStayPut() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let old = start.addingTimeInterval(-10 * 86_400)
        let holdReason = "文件名提到密码，但不确定是不是密码表，留在原地等你判断"

        let uncertainNames = [
            "Netflix password.txt",
            "facebook passwords.xlsx",
            "QQ密码.txt",
            "淘宝密码.txt",
            "mes mots de passe.txt",
            "내 비밀번호.txt",
        ]
        for name in uncertainNames {
            let file = makeFile(name: name, grantID: grantID, firstSeenAt: old)
            let decision = sorter.evaluate(
                files: [file],
                decisions: [],
                preferenceRules: [],
                autoSortEnabled: true
            )[0]
            #expect(!decision.shouldMove, "\(name) 不应自动移入文档")
            #expect(decision.kind == .unsorted, "\(name) 应保持未归类")
            #expect(decision.reason == holdReason, "\(name) 应说明停留原因")
        }

        // 明确的个人密码表仍直接进安全箱。
        let safeBoxFile = makeFile(name: "我的密码.txt", grantID: grantID, firstSeenAt: old)
        let safeBoxDecision = sorter.evaluate(
            files: [safeBoxFile],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )[0]
        #expect(safeBoxDecision.shouldMove)
        #expect(safeBoxDecision.kind == .safeBox)

        // 只含 secrets 或假朋友「密码子」的普通文档仍照常归入文档。
        for name in ["The Secrets of Success.txt", "密码子优化.xlsx"] {
            let file = makeFile(name: name, grantID: grantID, firstSeenAt: old)
            let decision = sorter.evaluate(
                files: [file],
                decisions: [],
                preferenceRules: [],
                autoSortEnabled: true
            )[0]
            #expect(decision.shouldMove, "\(name) 应照常自动归入文档")
            #expect(decision.kind == .documents, "\(name) 应归入文档")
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

    @Test("过期的保留与稍后提醒仍拦住自动整理（含立即整理），文件版本变化后才放行")
    func expiredKeepAndSnoozeHoldAutoSort() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        let kept = makeFile(name: "kept.pdf", grantID: grantID, firstSeenAt: start.addingTimeInterval(-10 * 86_400))
        let snoozed = makeFile(name: "snoozed.pdf", grantID: grantID, firstSeenAt: start.addingTimeInterval(-10 * 86_400))
        var changed = makeFile(name: "changed.pdf", grantID: grantID, firstSeenAt: start.addingTimeInterval(-10 * 86_400))
        let oldVersion = changed.version
        changed.version.size += 10
        changed.version.modifiedAt = start.addingTimeInterval(-2 * 3_600)

        let decisions = [
            UserDecision(
                fileID: kept.id,
                fileVersion: kept.version,
                kind: .keep,
                expiresAt: start.addingTimeInterval(-60),
                createdAt: start.addingTimeInterval(-8 * 86_400)
            ),
            UserDecision(
                fileID: snoozed.id,
                fileVersion: snoozed.version,
                kind: .snooze,
                expiresAt: start.addingTimeInterval(-60),
                createdAt: start.addingTimeInterval(-2 * 86_400)
            ),
            UserDecision(
                fileID: changed.id,
                fileVersion: oldVersion,
                kind: .keep,
                expiresAt: start.addingTimeInterval(-60),
                createdAt: start.addingTimeInterval(-8 * 86_400)
            ),
        ]

        for ignoreDelay in [false, true] {
            let results = sorter.evaluate(
                files: [kept, snoozed, changed],
                decisions: decisions,
                preferenceRules: [],
                autoSortEnabled: true,
                ignoreDelay: ignoreDelay
            )
            let byName = Dictionary(uniqueKeysWithValues: results.map { ($0.displayName, $0) })
            #expect(byName["kept.pdf"]?.shouldMove == false)
            #expect(byName["kept.pdf"]?.reason == "提醒或保留期已到期，等你决定")
            #expect(byName["snoozed.pdf"]?.shouldMove == false)
            #expect(byName["snoozed.pdf"]?.reason == "提醒或保留期已到期，等你决定")
            #expect(byName["changed.pdf"]?.shouldMove == true)
        }
    }

    @Test("「这次保留」「稍后提醒」跟着文件身份走：Finder 里改名后自动整理仍然不动它")
    func keepAndSnoozeFollowRename() {
        let clock = MutableDateProvider(start)
        let sorter = AutoSorter(clock: clock)
        let grantID = UUID()
        // 同一个文件，改名之后扫描器给了它一条新记录（新 ID），身份与版本都没变。
        let renamedKept = makeFile(name: "report-final.pdf", grantID: grantID, firstSeenAt: start.addingTimeInterval(-10 * 86_400), seed: 11)
        let renamedSnoozed = makeFile(name: "invoice-final.pdf", grantID: grantID, firstSeenAt: start.addingTimeInterval(-10 * 86_400), seed: 12)
        let renamedExpired = makeFile(name: "contract-final.pdf", grantID: grantID, firstSeenAt: start.addingTimeInterval(-10 * 86_400), seed: 13)
        let expiredVersion = renamedExpired.version
        var editedAfterRename = makeFile(name: "edited.pdf", grantID: grantID, firstSeenAt: start.addingTimeInterval(-10 * 86_400), seed: 14)
        let editedVersion = editedAfterRename.version
        editedAfterRename.version.size += 10

        // 决策里记的是改名之前的记录 ID：那时文件还叫 report.pdf 等。
        let decisions = [
            UserDecision(fileID: UUID(), fileVersion: renamedKept.version, kind: .keep,
                         expiresAt: start.addingTimeInterval(7 * 86_400), createdAt: start),
            UserDecision(fileID: UUID(), fileVersion: renamedSnoozed.version, kind: .snooze,
                         expiresAt: start.addingTimeInterval(86_400), createdAt: start),
            UserDecision(fileID: UUID(), fileVersion: expiredVersion, kind: .keep,
                         expiresAt: start.addingTimeInterval(-60), createdAt: start.addingTimeInterval(-8 * 86_400)),
            UserDecision(fileID: UUID(), fileVersion: editedVersion, kind: .keep,
                         expiresAt: start.addingTimeInterval(7 * 86_400), createdAt: start),
        ]

        for ignoreDelay in [false, true] {
            let results = sorter.evaluate(
                files: [renamedKept, renamedSnoozed, renamedExpired, editedAfterRename],
                decisions: decisions,
                preferenceRules: [],
                autoSortEnabled: true,
                ignoreDelay: ignoreDelay
            )
            let byName = Dictionary(uniqueKeysWithValues: results.map { ($0.displayName, $0) })
            #expect(byName["report-final.pdf"]?.shouldMove == false, "改名不该让「这次保留」失效")
            #expect(byName["report-final.pdf"]?.reason == "你选择了这次保留")
            #expect(byName["invoice-final.pdf"]?.shouldMove == false, "改名不该让「稍后提醒」失效")
            #expect(byName["invoice-final.pdf"]?.reason == "你选择了稍后提醒")
            #expect(byName["contract-final.pdf"]?.shouldMove == false, "改名不该让到期的保留失去保护")
            #expect(byName["contract-final.pdf"]?.reason == "提醒或保留期已到期，等你决定")
            // 内容改过就不是同一个版本了：旧决策失效，照常整理。
            #expect(byName["edited.pdf"]?.shouldMove == true)
        }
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

    // MARK: 私钥文件名要求扩展名像密钥文件

    @Test("讲私钥的教程、课件、截图不是私钥：不进安全箱", arguments: [
        "SSH Key Setup Guide.pdf", "How to generate an SSH key tutorial.pdf",
        "Lecture 5 - Public and Private Key Cryptography.pptx",
        "Public and Private Key Cryptography.key", "Private Key Basics.key",
        "Android keystore explained.pdf", "ssh-key-cheatsheet.png", "id_rsa_explained.pdf",
        "private-key-management-whitepaper.docx", "SSH Key Primer.html", "Private Key Handbook.epub",
        "ssh key notes.md", "ssh key notes.txt",
    ])
    func keyTutorialsAreNotSensitive(_ name: String) {
        // 以前文件名里出现 ssh key／private key／keystore 就算高置信度私钥，不看扩展名。
        #expect(!SensitiveContentDetector.detect(fileName: name, content: nil).isSensitive, "\(name) 不是私钥")

        let file = makeFile(name: name, grantID: UUID(), firstSeenAt: start.addingTimeInterval(-10 * 86_400))
        let decision = AutoSorter(clock: MutableDateProvider(start)).evaluate(
            files: [file], decisions: [], preferenceRules: [], autoSortEnabled: true
        )[0]
        #expect(decision.kind != .safeBox, "\(name) 不该进安全箱")
    }

    @Test("已归进「文档」的私钥教程和课件不会被拉进安全箱")
    func filedKeyTutorialsStayPut() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        for name in [
            "SSH Key Setup Guide.pdf",
            "Lecture 5 - Public and Private Key Cryptography.pptx",
            "Android keystore explained.pdf",
        ] {
            let filed = FiledFile(
                fileID: UUID(),
                relativePath: "文档/\(name)",
                displayName: name,
                currentKind: .documents,
                version: FileVersion(
                    identity: FileIdentity(deviceID: 1, fileID: 1),
                    size: 100,
                    modifiedAt: start.addingTimeInterval(-30 * 86_400),
                    statusChangedAt: start
                )
            )
            #expect(sorter.reclassification(for: filed, preferenceRules: []) == nil, "\(name) 应留在文档")
        }
    }

    @Test("真正的私钥、密钥库文件名仍是高置信度", arguments: [
        "id_rsa", "id_ed25519", "id_rsa (1)", "private_key", "ssh_key", "my_private_key",
        "private_key.key", "id_rsa.key", "private.key", "id_rsa.txt", "private_key.txt", "id_rsa.bak",
        "server.pem", "keystore", "release.keystore", "keystore.properties",
    ])
    func realKeyNamesAreStillCaught(_ name: String) {
        #expect(SensitiveContentDetector.detect(fileName: name, content: nil).isHighConfidence, "\(name) 应当进安全箱")
    }

    // MARK: 字幕与有歧义的扩展名

    @Test("字幕、歌词归入音视频，和视频放在一起")
    func subtitlesAreMedia() {
        for name in [
            "lecture.srt", "lecture.en.vtt", "lecture.ass", "lecture.ssa",
            "lecture.sub", "lecture.idx", "lecture.sup", "song.lrc", "LECTURE.SRT",
        ] {
            #expect(FileKindClassifier.kind(forFileName: name) == .media, "\(name) 应归入音视频")
        }
    }

    @Test("视频和同名字幕都会被整理进音视频")
    func subtitleMovesWithItsVideo() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        let grantID = UUID()
        let video = makeFile(name: "group-16.mp4", grantID: grantID,
                             firstSeenAt: start.addingTimeInterval(-10 * 86_400), seed: 1)
        let subtitle = makeFile(name: "group-16.srt", grantID: grantID,
                                firstSeenAt: start.addingTimeInterval(-10 * 86_400), seed: 2)

        let results = sorter.evaluate(files: [video, subtitle], decisions: [], preferenceRules: [], autoSortEnabled: true)

        #expect(results.map(\.kind) == [.media, .media])
        #expect(results[0].shouldMove)
        #expect(results[1].shouldMove)
    }

    @Test(".ts 分不清是 TypeScript 还是视频：不送进文档，留在原地")
    func dotTSIsNotGuessed() {
        #expect(FileKindClassifier.kind(forFileName: "stream.ts") == .unsorted)
        #expect(FileKindClassifier.kind(forFileName: "index.TS") == .unsorted)

        let file = makeFile(name: "stream.ts", grantID: UUID(), firstSeenAt: start.addingTimeInterval(-10 * 86_400))
        let decision = AutoSorter(clock: MutableDateProvider(start)).evaluate(
            files: [file], decisions: [], preferenceRules: [], autoSortEnabled: true
        )[0]
        #expect(!decision.shouldMove)
        #expect(decision.kind == .unsorted)
    }

    @Test("没有歧义的视频、音频扩展名归入音视频")
    func unambiguousMediaExtensions() {
        for name in ["show.m2ts", "camera.mts", "old.mpg", "old.mpeg", "phone.3gp", "song.wma"] {
            #expect(FileKindClassifier.kind(forFileName: name) == .media, "\(name) 应归入音视频")
        }
    }

    @Test("0 字节的旧文件不会自动移动，并给出空文件原因")
    func zeroByteOldFileIsNotMoved() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        let grantID = UUID()
        let empty = makeFile(
            name: "empty.pdf",
            grantID: grantID,
            firstSeenAt: start.addingTimeInterval(-10 * 86_400),
            size: 0
        )

        let decisions = sorter.evaluate(
            files: [empty],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )

        #expect(decisions.count == 1)
        #expect(!decisions[0].shouldMove)
        #expect(decisions[0].reason == "空文件，不自动整理")
        #expect(decisions[0].waitUntil == nil)
    }

    @Test("字幕跟随对应视频移动：带语言标签的字幕、认不出的容器、被保留／忽略的视频以及已在音视频目录中的视频")
    func subtitleFollowsItsVideoDecision() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        let grantID = UUID()
        let old = start.addingTimeInterval(-10 * 86_400)

        // 1. movie.mkv + movie.en.srt 都已过等待期 → 两个一起移动
        let mkv = makeFile(name: "movie.mkv", grantID: grantID, firstSeenAt: old, seed: 1)
        let enSrt = makeFile(name: "movie.en.srt", grantID: grantID, firstSeenAt: old, seed: 2)
        let bothMove = sorter.evaluate(
            files: [mkv, enSrt],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )
        #expect(bothMove.count == 2)
        #expect(bothMove[0].shouldMove)
        #expect(bothMove[1].shouldMove)

        // 2. Episode 01.rmvb + Episode 01.ass → .rmvb 认不出留在原地，.ass 也留在原地
        let rmvb = makeFile(name: "Episode 01.rmvb", grantID: grantID, firstSeenAt: old, seed: 3)
        let ass = makeFile(name: "Episode 01.ass", grantID: grantID, firstSeenAt: old, seed: 4)
        let unrecognizedVideo = sorter.evaluate(
            files: [rmvb, ass],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )
        #expect(!unrecognizedVideo[0].shouldMove)
        #expect(unrecognizedVideo[0].kind == .unsorted)
        #expect(!unrecognizedVideo[1].shouldMove)
        #expect(unrecognizedVideo[1].reason == "等对应的视频一起整理")

        // 3. movie.mkv 被用户保留或忽略 + movie.srt → 字幕不单独移走
        let plainSrt = makeFile(name: "movie.srt", grantID: grantID, firstSeenAt: old, seed: 5)
        let keepDecision = UserDecision(
            fileID: mkv.id,
            fileVersion: mkv.version,
            kind: .keep,
            expiresAt: start.addingTimeInterval(7 * 86_400),
            createdAt: start
        )
        let keptVideo = sorter.evaluate(
            files: [mkv, plainSrt],
            decisions: [keepDecision],
            preferenceRules: [],
            autoSortEnabled: true
        )
        #expect(!keptVideo[0].shouldMove)
        #expect(!keptVideo[1].shouldMove)
        #expect(keptVideo[1].reason == "等对应的视频一起整理")

        let ignoreDecision = UserDecision(
            fileID: mkv.id,
            fileVersion: mkv.version,
            kind: .ignore,
            expiresAt: nil,
            createdAt: start
        )
        let ignoredVideo = sorter.evaluate(
            files: [mkv, plainSrt],
            decisions: [ignoreDecision],
            preferenceRules: [],
            autoSortEnabled: true
        )
        #expect(!ignoredVideo[0].shouldMove)
        #expect(!ignoredVideo[1].shouldMove)
        #expect(ignoredVideo[1].reason == "等对应的视频一起整理")

        // 4. film.srt 单独在顶层，但 sortedMediaStems 包含 film → 可以移进音视频
        let filmSrt = makeFile(name: "film.srt", grantID: grantID, firstSeenAt: old, seed: 6)
        let aloneWithoutSortedMedia = sorter.evaluate(
            files: [filmSrt],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )
        #expect(!aloneWithoutSortedMedia[0].shouldMove)
        #expect(aloneWithoutSortedMedia[0].reason == "等对应的视频一起整理")

        let aloneWithSortedMedia = sorter.evaluate(
            files: [filmSrt],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true,
            sortedMediaStems: ["film"]
        )
        #expect(aloneWithSortedMedia[0].shouldMove)
        #expect(aloneWithSortedMedia[0].kind == .media)
    }

    @Test("分卷压缩包（.zip + .zNN、.rar + .rNN）一起留在原地，普通压缩包照常移动")
    func splitArchiveVolumesStayTogether() {
        let sorter = AutoSorter(clock: MutableDateProvider(start))
        let grantID = UUID()
        let old = start.addingTimeInterval(-10 * 86_400)

        let files = [
            makeFile(name: "photos.zip", grantID: grantID, firstSeenAt: old, seed: 1),
            makeFile(name: "photos.z01", grantID: grantID, firstSeenAt: old, seed: 2),
            makeFile(name: "photos.z02", grantID: grantID, firstSeenAt: old, seed: 3),
            makeFile(name: "game.rar", grantID: grantID, firstSeenAt: old, seed: 4),
            makeFile(name: "game.r00", grantID: grantID, firstSeenAt: old, seed: 5),
            makeFile(name: "alone.zip", grantID: grantID, firstSeenAt: old, seed: 6),
        ]

        for ignoreDelay in [false, true] {
            let decisions = sorter.evaluate(
                files: files,
                decisions: [],
                preferenceRules: [],
                autoSortEnabled: true,
                ignoreDelay: ignoreDelay
            )
            let byName = Dictionary(uniqueKeysWithValues: decisions.map { ($0.displayName, $0) })
            #expect(byName["photos.zip"]?.shouldMove == false)
            #expect(byName["photos.zip"]?.reason == "分卷压缩包，一起留在原地")
            #expect(byName["photos.z01"]?.shouldMove == false)
            #expect(byName["photos.z02"]?.shouldMove == false)
            #expect(byName["game.rar"]?.shouldMove == false)
            #expect(byName["game.rar"]?.reason == "分卷压缩包，一起留在原地")
            #expect(byName["game.r00"]?.shouldMove == false)
            #expect(byName["alone.zip"]?.shouldMove == true)
            #expect(byName["alone.zip"]?.kind == .archives)
        }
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
        await requireIdle(model, timeout: timeout)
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
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(model.scansCompleted >= 1)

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
        #expect(model.scansCompleted >= 1)
        #expect(model.reviewItems.contains { $0.file.displayName == "report.pdf" })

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
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(model.scansCompleted >= 1)
        #expect(model.reviewItems.contains { $0.file.displayName == "brand-new.pdf" })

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
        settings.autoSortConsentPath = directory.root.path
        settings.isPaused = true

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(model.settings.isPaused)
        #expect(model.scansStarted == 0)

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
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(model.scansCompleted >= 1)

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
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(model.scansCompleted >= 1)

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
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(model.scansCompleted >= 1)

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
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(model.scansCompleted >= 1)

        #expect(!model.reviewItems.contains { $0.file.displayName == "安全箱" })
        #expect(directory.exists("安全箱/already-id_rsa"))
        #expect(directory.exists("文档/report.pdf"))
    }

    @Test("字幕跟视频进音视频；.ts 留在原地；私钥教程和已归档的课件留在文档")
    func subtitlesAmbiguousTSAndKeyTutorials() async throws {
        let directory = try TestDirectory(name: "classify-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        // 早就归进「文档」的课件：以前每次扫描后的重评估都会把它当私钥拉进安全箱。
        try directory.writeFile("文档/Lecture 5 - Public and Private Key Cryptography.pptx", daysAgo: 30)
        try directory.writeFile("clip.mp4", daysAgo: 30)
        try directory.writeFile("clip.srt", daysAgo: 30)
        try directory.writeFile("stream.ts", daysAgo: 30)
        try directory.writeFile("SSH Key Setup Guide.pdf", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        // 再扫一次：重评估在每次扫描之后都会跑，确认不会来回搬。
        model.startScan()
        try await waitForScan(model)

        #expect(directory.exists("音视频/clip.mp4"))
        #expect(directory.exists("音视频/clip.srt"))
        #expect(directory.exists("stream.ts"))
        #expect(!directory.exists("文档/stream.ts"))
        #expect(directory.exists("文档/SSH Key Setup Guide.pdf"))
        #expect(directory.exists("文档/Lecture 5 - Public and Private Key Cryptography.pptx"))
        #expect(!directory.exists("安全箱"))
    }

    @Test("视频已在音视频目录时后到的同名字幕自动跟进；视频留在顶层时字幕不单独搬走")
    func lateSubtitleJoinsSortedVideoWhileUnmovedVideoKeepsSubtitle() async throws {
        let directory = try TestDirectory(name: "subtitles-e2e-\(UUID().uuidString)")
        defer { directory.cleanup() }

        try FileManager.default.createDirectory(at: directory.url("音视频"), withIntermediateDirectories: true)
        try directory.writeFile("音视频/film.mp4", daysAgo: 30)
        try directory.writeFile("film.srt", daysAgo: 30)
        try directory.writeFile("Episode 01.rmvb", daysAgo: 30)
        try directory.writeFile("Episode 01.ass", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        #expect(directory.exists("音视频/film.mp4"))
        #expect(directory.exists("音视频/film.srt"))
        #expect(!directory.exists("film.srt"))
        #expect(directory.exists("Episode 01.rmvb"))
        #expect(directory.exists("Episode 01.ass"))
        #expect(!directory.exists("音视频/Episode 01.ass"))
    }

    @Test("扩展名覆盖：.aar/.yaa/.xip/.cpgz 归入压缩包，.iso/.apk 归入软件，.avif/.dng 归入图片，.ts 保持待确认")
    func extendedFileExtensions() {
        for ext in ["aar", "yaa", "xip", "cpgz", "lz4", "txz"] {
            #expect(FileKindClassifier.kind(forFileName: "bundle.\(ext)") == .archives)
            #expect(RuleBasedSuggester().suggestion(for: RuleBasedSuggester.Context(
                file: FileRecord(
                    id: UUID(), grantID: UUID(), relativePath: "bundle.\(ext)", displayName: "bundle.\(ext)",
                    version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: 10, modifiedAt: Date(), statusChangedAt: Date()),
                    contentTypeIdentifier: nil, byteCount: 10, firstSeenAt: Date(), lastSeenAt: Date(),
                    archivedRelativePath: nil, isPresentAtSource: true
                ),
                preferenceRules: []
            ))?.kind == .reviewTemporary)
        }
        #expect(FileKindClassifier.kind(forFileName: "ubuntu.iso") == .apps)
        #expect(FileKindClassifier.kind(forFileName: "client.apk") == .apps)
        #expect(FileKindClassifier.kind(forFileName: "shot.avif") == .images)
        #expect(FileKindClassifier.kind(forFileName: "raw.dng") == .images)
        #expect(FileKindClassifier.kind(forFileName: "book.m4b") == .media)
        #expect(FileKindClassifier.kind(forFileName: "config.toml") == .documents)
        #expect(FileKindClassifier.kind(forFileName: "stream.ts") == .unsorted)
    }

    @Test("偏好规则指向 FileKind 分类时，手动建议与自动整理都能正确命中")
    func preferenceTargetingFileKindWorksInBothManualAndAutoSort() async throws {
        let directory = try TestDirectory(name: "pref-filekind-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("data.customext", daysAgo: 30)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(directory.exists("data.customext"))

        await model.addPreferenceRule(
            condition: .fileExtension("customext"),
            categoryID: FileKind.archives.categoryID
        )
        #expect(ArchiveCategories.displayName(for: FileKind.archives.categoryID) == "压缩包")
        #expect(model.reviewItems.first { $0.file.displayName == "data.customext" }?.suggestion.kind == .archive(categoryID: FileKind.archives.categoryID))

        model.startScan()
        try await waitForScan(model)
        #expect(directory.exists("压缩包/data.customext"))
    }

    @Test("菜单栏「立即整理」跳过等待时间搬走符合条件的新文件，仍保护忽略/0字节/下载中/配套网页/文件夹")
    func sortNowSkippingDelayMovesWaitingFilesAndRespectsGuards() async throws {
        let directory = try TestDirectory(name: "sort-now-\(UUID().uuidString)")
        defer { directory.cleanup() }

        // 刚下载的文件（仍在 1 小时等待期内）
        try directory.writeFile("fresh.pdf", contents: "hello", daysAgo: 0)
        try directory.writeFile("model.aar", contents: "archive", daysAgo: 0)
        // 受保护项：0 字节、下载中、配套网页、顶层文件夹
        try directory.writeFile("empty.pdf", contents: "", daysAgo: 0)
        try directory.writeFile("wip.dmg", contents: "part", daysAgo: 0)
        try directory.writeFile("wip.dmg.aria2", contents: "ctl", daysAgo: 0)
        try directory.writeFile("page.html", contents: "<html>", daysAgo: 0)
        try FileManager.default.createDirectory(at: directory.url("page_files"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.url("SomeFolder"), withIntermediateDirectories: true)
        try directory.writeFile("SomeFolder/inside.txt", contents: "keep", daysAgo: 0)
        // 将被用户忽略的新文件
        try directory.writeFile("keepme.png", contents: "png", daysAgo: 0)

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        // 先标为始终忽略 keepme.png
        let keepItem = try #require(model.reviewItems.first { $0.file.displayName == "keepme.png" })
        await model.applyDecision(.ignore, to: keepItem)
        await model.refreshAutoSortPreview()

        // 普通扫描后这些文件仍在等待，未移走
        #expect(directory.exists("fresh.pdf"))
        #expect(directory.exists("model.aar"))
        #expect(model.autoSortPreview.waitingCount >= 2)

        await model.sortNowSkippingDelay()
        await requireIdle(model, timeout: 10)

        #expect(directory.exists("文档/fresh.pdf"))
        #expect(directory.exists("压缩包/model.aar"))
        #expect(directory.exists("empty.pdf"))
        #expect(directory.exists("wip.dmg"))
        #expect(directory.exists("page.html"))
        #expect(directory.exists("page_files"))
        #expect(directory.exists("SomeFolder/inside.txt"))
        #expect(directory.exists("keepme.png"))
        #expect(model.topLevelFolders.map(\.displayName).sorted() == ["SomeFolder", "page_files"])
    }

    @Test("相同条件的偏好规则原地更新目标且不重复建行；首次扫描后自动收敛授权提示")
    func addPreferenceRuleUpdatesExistingAndScanClearsAuthorizationBanner() async throws {
        let directory = try TestDirectory(name: "pref-dedup-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("item.xyz99", contents: "x", daysAgo: 0)

        let model = makeModel(in: directory, settings: .default)
        await model.authorize(url: directory.root)
        #expect(model.banner?.text.hasPrefix("已授权：") == true)

        model.startScan()
        try await waitForScan(model)
        #expect(model.banner == nil)

        await model.addPreferenceRule(condition: .fileExtension("xyz99"), categoryID: FileKind.documents.categoryID)
        await model.addPreferenceRule(condition: .fileExtension("XYZ99"), categoryID: FileKind.archives.categoryID)
        #expect(model.preferenceRules.count == 1)
        #expect(model.preferenceRules.first?.targetCategoryID == FileKind.archives.categoryID)
        #expect(model.reviewItems.first?.suggestion.kind == .archive(categoryID: FileKind.archives.categoryID))
    }

    // MARK: 锁定、失败记忆、卷不支持

    /// 把文件标成 Finder「已锁定」，并在清理前解锁（锁定的文件删不掉）。
    private func lock(_ directory: TestDirectory, _ name: String) throws {
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: directory.url(name).path)
    }

    @Test("锁定的文件不进计划：多次扫描也不会为它记一堆失败，解锁后下一次扫描正常移动")
    func lockedFileIsHeldBackUntilUnlocked() async throws {
        let directory = try TestDirectory(name: "locked-autosort-\(UUID().uuidString)")
        defer {
            try? FileManager.default.setAttributes(
                [.immutable: false], ofItemAtPath: directory.url("locked.pdf").path
            )
            directory.cleanup()
        }
        try directory.writeFile("locked.pdf", daysAgo: 30)
        try directory.writeFile("normal.pdf", daysAgo: 30)
        try lock(directory, "locked.pdf")

        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path

        let model = makeModel(in: directory, settings: settings)
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        // 连扫三次：锁定的文件一直留在原处，但没有为它记任何失败，也没有重复提交。
        model.startScan()
        try await waitForScan(model)
        model.startScan()
        try await waitForScan(model)

        #expect(directory.exists("locked.pdf"))
        #expect(directory.exists("文档/normal.pdf"))
        #expect(model.records.filter { $0.originalRelativePath == "locked.pdf" }.isEmpty)
        // 预览里如实说明「已锁定」，不说「马上会移入」。
        await model.refreshAutoSortPreview()
        let lockedID = try #require(model.reviewItems.first { $0.file.displayName == "locked.pdf" }?.file.id)
        let status = try #require(model.autoSortPreview.fileStatus[lockedID])
        guard case let .heldBack(reason) = status else {
            Issue.record("锁定的文件应显示为不会移动，实际 \(status)")
            return
        }
        #expect(reason.contains("锁定"))

        // 解锁后下一次扫描就能移动它。
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: directory.url("locked.pdf").path)
        model.startScan()
        try await waitForScan(model)
        #expect(directory.exists("文档/locked.pdf"))
    }

    @Test("自动整理失败一次后不再每次扫描重试；用户点「现在整理」时照常再试")
    func failedFileIsNotRetriedOnEveryScanButSortNowRetries() async throws {
        let directory = try TestDirectory(name: "retry-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)

        // 每次改名都被系统拒绝（模拟 EPERM），但文件本身在、版本也没变。
        let mutator = FlakyMutator()
        mutator.failAtCall = 1
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore({
                var settings = AppSettings.default
                settings.autoSortEnabled = true
                settings.autoSortDecided = true
                settings.autoSortConsentPath = directory.root.path
                return settings
            }()),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            mutator: mutator
        )
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)
        #expect(mutator.moveCount == 1)
        #expect(model.records.filter { $0.originalRelativePath == "report.pdf" }.count == 1)

        // 再扫两次：不再重试，记录也不再增加。
        model.startScan()
        try await waitForScan(model)
        model.startScan()
        try await waitForScan(model)
        #expect(mutator.moveCount == 1, "版本没变的失败文件不该每次扫描都再试一遍")
        #expect(model.records.filter { $0.originalRelativePath == "report.pdf" }.count == 1)

        // 用户自己点「现在整理」：照常再试一次。
        await model.sortNowSkippingDelay()
        await requireIdle(model, timeout: 10)
        #expect(mutator.moveCount == 2)
    }

    @Test("卷不支持安全的移动方式（ENOTSUP）：整轮停下并只提示一次，不每个文件记一条失败")
    func unsupportedVolumeStopsAfterFirstBatch() async throws {
        let directory = try TestDirectory(name: "notsup-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 1...4 {
            try directory.writeFile("doc\(index).pdf", daysAgo: 30)
        }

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
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            mutator: UnsupportedVolumeMutator()
        )
        await model.authorize(url: directory.root)
        model.startScan()
        try await waitForScan(model)

        // 第一批里每个文件都会失败（执行器已经提交了），但只提交这一批，不再继续。
        #expect(!model.records.isEmpty)
        #expect(model.records.count <= 4)
        #expect(model.records.allSatisfy { $0.issue == .volumeUnsupported })
        #expect(model.banner?.text.contains("这个磁盘不支持安全的移动方式") == true)
        for index in 1...4 {
            #expect(directory.exists("doc\(index).pdf"))
        }
        let afterFirstScan = model.records.count

        // 之后的扫描直接跳过：不再新增记录，预览也不再承诺会移动。
        model.startScan()
        try await waitForScan(model)
        #expect(model.records.count == afterFirstScan)
        await model.refreshAutoSortPreview()
        let doc1 = try #require(model.reviewItems.first { $0.file.displayName == "doc1.pdf" })
        if case let .heldBack(reason) = try #require(model.autoSortPreview.fileStatus[doc1.file.id]) {
            #expect(reason.contains("不支持安全的移动方式"))
        } else {
            Issue.record("卷不支持时预览仍说会移动")
        }
    }

    @Test("保留期到期后点允许自动整理：只移除过期的保留／稍后，不删掉 noAutoSort 标记")
    func allowAutoSortReleasesExpiredKeepWithoutRemovingNoAutoSort() async throws {
        let directory = try TestDirectory(name: "expired-allow-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("contract.pdf", contents: "contract", daysAgo: 30)
        try directory.writeFile("restored.pdf", contents: "restored", daysAgo: 30)

        let clock = MutableDateProvider(Date())
        let repository = InMemoryRepository()
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let model = AppModel(
            repository: repository,
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            clock: clock,
            automaticallyBootstrap: false
        )

        await model.authorize(url: directory.root)
        // 先关着自动整理扫描，拿到两个文件条目再加决策。
        await model.setAutoSortEnabled(false)
        model.startScan()
        try await waitForScan(model)

        let contract = try #require(model.reviewItems.first { $0.file.displayName == "contract.pdf" })
        let restored = try #require(model.reviewItems.first { $0.file.displayName == "restored.pdf" })
        await model.applyDecision(.keep, to: contract)
        await model.applyDecision(.noAutoSort, to: restored)
        await model.applyDecision(.keep, to: restored)

        // 快进过 7 天保留期再开启自动整理：两个文件都必须留在原地。
        clock.advance(by: 8 * 86_400)
        await model.setAutoSortEnabled(true)
        await model.refreshFromRepository()
        await model.sortNowSkippingDelay()
        try await waitForScan(model)
        #expect(directory.exists("contract.pdf"))
        #expect(directory.exists("restored.pdf"))

        // contract.pdf 只有过期保留：点允许自动整理后移除过期保留并立即自动归入文档。
        let expiredContract = try #require(model.reviewItems.first { $0.file.displayName == "contract.pdf" })
        #expect(expiredContract.suppression == nil)
        #expect(expiredContract.hasExpiredKeepOrSnooze)
        #expect(!expiredContract.isNoAutoSort)
        await model.allowAutoSort(for: expiredContract)
        try await waitForScan(model)
        #expect(!directory.exists("contract.pdf"))
        #expect(directory.exists("文档/contract.pdf"))

        // restored.pdf 同时有 noAutoSort 和过期保留：调用一次 allowAutoSort（仅带过期标志）也不能删掉 noAutoSort。
        var onlyExpiredView = try #require(model.reviewItems.first { $0.file.displayName == "restored.pdf" })
        #expect(onlyExpiredView.isNoAutoSort)
        #expect(onlyExpiredView.hasExpiredKeepOrSnooze)
        onlyExpiredView.isNoAutoSort = false
        await model.allowAutoSort(for: onlyExpiredView)
        let restoredDecisions = await repository.snapshot().decisions.filter { $0.fileID == restored.file.id }
        #expect(restoredDecisions.contains { $0.kind == .noAutoSort })
        #expect(!restoredDecisions.contains { $0.kind == .keep })
        #expect(directory.exists("restored.pdf"))
    }

    @Test("添加指向自动整理分类（非安全箱）的偏好规则时，提示偏好优先于安全箱判断")
    func preferenceBannerDisclosesSafeBoxOverride() async throws {
        let directory = try TestDirectory(name: "pref-safebox-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let model = AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: FakeClassifier(),
            extractor: FakeExtractor(),
            settingsStore: InMemorySettingsStore(.default),
            watcher: ManualDirectoryWatcher(),
            loginItems: FakeLoginItemManager(),
            notifications: FakeNotificationDeliverer(),
            automaticallyBootstrap: false
        )

        await model.addPreferenceRule(condition: .fileExtension("pdf"), categoryID: FileKind.documents.categoryID)
        #expect(model.banner?.text.contains("偏好优先于「安全箱」判断") == true)

        await model.addPreferenceRule(condition: .fileExtension("pem"), categoryID: FileKind.safeBox.categoryID)
        #expect(model.banner?.text.contains("偏好优先于「安全箱」判断") == false)

        await model.addPreferenceRule(condition: .fileExtension("xyz"), categoryID: ArchiveCategories.work.id)
        #expect(model.banner?.text.contains("偏好优先于「安全箱」判断") == false)
    }

    @Test("「记住：.扩展名 总是归入…」的说明只在真的绕开安全箱时才说绕开，选安全箱或手动类别时不说反话")
    func preferenceRuleHelpMatchesWhatTheRuleDoes() {
        // 自动整理类别、而且不是安全箱：偏好确实让文件不再进「安全箱」。
        let documents = ReviewWindow.preferenceRuleHelp(forCategoryID: FileKind.documents.categoryID)
        #expect(documents.contains("不再进入「安全箱」"))
        #expect(documents.contains("会放到你指定的类别"))

        // 选的就是「安全箱」：按钮说「总是归入「安全箱」」，说明不能说文件不再去那里。
        let safeBox = ReviewWindow.preferenceRuleHelp(forCategoryID: FileKind.safeBox.categoryID)
        #expect(!safeBox.contains("不再进入「安全箱」"))
        #expect(safeBox == "保存为偏好规则，之后相同扩展名也会按此分类。")

        // 手动归档类别：自动整理会留在原地等你归档，不能说「会放到你指定的类别」。
        let manual = ReviewWindow.preferenceRuleHelp(forCategoryID: ArchiveCategories.receipts.id)
        #expect(!manual.contains("不再进入「安全箱」"))
        #expect(!manual.contains("会放到你指定的类别"))
        #expect(manual == "保存为偏好规则，之后相同扩展名也会按此分类。")
    }
}
