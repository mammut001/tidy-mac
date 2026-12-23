import Foundation
import Testing
@testable import TidyMac

// 这些测试来自一次全量评估：每一条都对应一个当时在隔离环境里复现出来的真实问题。
// 原有测试都通过，是因为它们没有覆盖这些场景（重启、同名重新下载、纳秒精度时间、扫描耗时……）。

// MARK: - 测试隔离

@Suite("测试隔离")
struct IsolationTests {
    @Test("测试宿主必须处于隔离模式，不读写真实状态与真实目录")
    func hostIsIsolated() {
        // 测试宿主就是应用本体。如果这里是 false，跑测试就会用真实授权目录启动完整的应用实例，
        // 并按默认设置自动整理真实的 Downloads。
        #expect(RuntimeEnvironment.isIsolated)
    }
}

// MARK: - 安全箱检测

@Suite("安全箱检测：不误伤普通文件")
struct SensitiveDetectorHardeningTests {
    private func routed(_ name: String, content: String? = nil) -> Bool {
        let detection = SensitiveContentDetector.detect(fileName: name, content: content)
        return SensitiveContentDetector.shouldRouteToSafeBox(detection, fileName: name)
    }

    @Test("普通文件名不会被送进安全箱", arguments: [
        "Assignment4.docx", "Report4.pdf", "Sheet4.xlsx", "Part4.pdf", "chapter-draft4.pdf",
        "show2.pdf", "view2.png", "ww2-history.pdf",
        "coefficients.xlsx", "coexist-notes.md",
        "wifi2023-setup.pdf", "Taxi2022-receipt.pdf", "advisable-reading.pdf",
        "Password Manager Comparison.pdf", "forgot-password-screenshot.png", "keychain-icon.png",
        "Password Guide.pdf", "Keynote Deck.key",
        "Admission essay draft.docx", "Admission Ticket.pdf",
        "流水线设计.pdf", "性能诊断报告.pdf", "secret santa.xlsx", "passport.js",
    ])
    func benignNamesStayOut(_ name: String) {
        #expect(!routed(name), "\(name) 不该进安全箱")
    }

    @Test("真正敏感的文件仍然会被识别", arguments: [
        "id_rsa", "id_ed25519", "server.pem", "cert.p12", "backup.kdbx",
        "passport scan.pdf", "护照扫描.jpg", "签证材料.pdf", "身份证正反面.png",
        "T4_2023.pdf", "W-2 2023.pdf", "银行流水.pdf", "bank statement march.pdf",
        "firefox-passwords-temporary.csv", "Chrome Passwords.csv", "bitwarden_export_2023.json",
        "aws_credentials.csv", "密码导出.csv",
    ])
    func sensitiveNamesAreCaught(_ name: String) {
        #expect(routed(name), "\(name) 应当进安全箱")
    }

    @Test("公钥、参考资料、含「密码」的无关文档不算", arguments: [
        "id_rsa.pub", "护照模板.pdf", "visa application guide.pdf", "密码学课件.xlsx",
        "Sample Passport Template.pdf", "签证攻略.pdf",
    ])
    func referenceMaterialIsNotSensitive(_ name: String) {
        #expect(!routed(name), "\(name) 不该进安全箱")
    }

    @Test("驾照与 AWS 访问密钥文件的常见写法也会被识别", arguments: [
        "Driver's License.pdf", "drivers_license.jpg", "Drivers License Scan.png",
        "driving-license.pdf", "Driver Licence.pdf", "drivers licence.jpg",
        "alice_accessKeys.csv", "bob-accesskeys.csv",
        "rootkey.csv", "rootkey (1).csv",
    ])
    func commonDriversLicenseAndAccessKeyNamesAreCaught(_ name: String) {
        // 设置里承诺「疑似证件、私钥的文件进安全箱」，这些是系统与云控制台给出的默认文件名。
        #expect(routed(name), "\(name) 应当进安全箱")
    }

    @Test("驾照与访问密钥的参考资料、笔记不算", arguments: [
        "Driver's License Guide.pdf", "drivers license template.pdf",
        "accessKeys.md", "rootkey.pdf",
    ])
    func driversLicenseAndAccessKeyReferencesStayOut(_ name: String) {
        #expect(!routed(name), "\(name) 不该进安全箱")
    }

    @Test("多语言密码导出文件会被识别，密码学和加密货币不会误伤")
    func localizedPasswordExportsAndFalseFriends() {
        for name in [
            "Chrome パスワード.csv",
            "Mots de passe Chrome.csv",
            "mon mot de passe.txt",
            "비밀번호.csv",
            "암호 내보내기.csv",
            "密碼.csv",
            "पासवर्ड.csv",
            "試験 パスワード.csv",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.signals.contains(.passwordExport), "\(name) 应当识别为密码导出")
        }
        for name in [
            "密碼學筆記.xlsx",
            "암호화폐 거래내역.csv",
        ] {
            #expect(!routed(name), "\(name) 不该进安全箱")
        }
    }

    @Test("繁体「身份證」和多语言签证词会被识别，常见假朋友不会误伤")
    func traditionalIDAndLocalizedVisaDetection() {
        for name in [
            "身份證正反面.pdf",
            "身份證.jpg",
            "簽證.pdf",
            "ビザ.pdf",
            "비자.pdf",
            "財務簽證與美國簽證.pdf",
        ] {
            #expect(routed(name), "\(name) 应当进安全箱")
        }
        for name in [
            "소비자 보호법.pdf",
            "ビザンツ帝国.pdf",
            "財務簽證報告.pdf",
        ] {
            #expect(!routed(name), "\(name) 不该进安全箱")
        }
    }

    @Test("韩语「비자」只在词首或明确的复合词里算签证，준비자료、정비자료、설비자재不算")
    func koreanVisaIsNotASubstring() {
        // 普通文档名里的「준비+자료」「정비+자료」「설비+자재」「장비+자산」：跨词边界出现「비자」，不是签证。
        for name in [
            "면접준비자료.pdf",
            "회의준비자료.docx",
            "정비자료.pdf",
            "경비자료.pdf",
            "설비자재목록.pdf",
            "장비자산.pdf",
            "비자발적 퇴사.pdf",
            "비자발성 사직서.pdf",
            "비자발이직 확인서.pdf",
            "소비자발급.pdf",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(!detection.signals.contains(.visaOrImmigration), "\(name) 不该识别为签证")
            #expect(!routed(name), "\(name) 不该进安全箱")
        }
        // 词首的「비자」和明确的复合词仍然是签证。
        for name in [
            "비자.pdf",
            "미국 비자.pdf",
            "학생비자.pdf",
            "학생비자발급확인서.pdf",
            "비자발급신청서.pdf",
            "캐나다비자.pdf",
            "호주비자.pdf",
            "영국비자.pdf",
            "전자비자.pdf",
            "입국비자.pdf",
            "워킹홀리데이비자.pdf",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.signals.contains(.visaOrImmigration), "\(name) 应当识别为签证")
            #expect(routed(name), "\(name) 应当进安全箱")
        }
    }

    @Test("驾照备考题集和交规资料不会误进安全箱，证件扫描件仍然进")
    func licenceStudyMaterialsStayOut() {
        for name in [
            "運転免許 学科試験 問題集.pdf",
            "운전면허 필기시험 문제집.pdf",
            "Code de la route - permis de conduire.pdf",
        ] {
            #expect(!routed(name), "\(name) 不该进安全箱")
        }
        #expect(routed("運転免許.jpg"), "证件扫描件仍应进安全箱")
    }

    @Test("法语、日语、韩语、印地语、繁体中文的证件名也会被识别", arguments: [
        "パスポート.pdf", "運転免許証.jpg", "マイナンバーカード.pdf", "在留カード.png",
        "passeport.pdf", "carte d'identité.jpg", "carte d’identité.png",
        "carte d’identite.pdf", "permis de conduire.pdf",
        "주민등록증.pdf", "운전면허증.jpg", "여권사본.pdf", "여권 사본.png",
        "護照.pdf", "身分證.jpg", "駕照.png",
        "पासपोर्ट.pdf",
    ])
    func localizedIdentityNamesAreCaught(_ name: String) {
        // 界面在这几种语言里都承诺「像证件的文件进安全箱」，文件名却不认就是空话。
        #expect(routed(name), "\(name) 应当进安全箱")
    }

    @Test("这些语言的「指南／模板」与无关词不算", arguments: [
        "パスポートガイド.pdf", "運転免許テンプレート.jpg", "パスポート見本.pdf",
        "carte d'identité modèle.jpg",
        "주민등록증 가이드.pdf", "여권 양식.pdf",
        "護照範本.pdf", "पासपोर्ट गाइड.pdf",
        // 单独「여권」也指女权、执政党：不收，免得普通文章被搬进安全箱。
        "여권.pdf", "여권 운동.pdf",
        // 「modèle」也指时装模特，不是证件。
        "passeport modele.pdf",
    ])
    func localizedReferenceMaterialStaysOut(_ name: String) {
        #expect(!routed(name), "\(name) 不该进安全箱")
    }

    @Test("分解形式（NFD）的文件名在比较前统一规范化")
    func decomposedUnicodeNamesAreNormalized() {
        // macOS 上的文件名可能是 e + 组合重音符；表里的关键词是组合形式。
        let decomposed = "carte d'identite\u{0301}.pdf".decomposedStringWithCanonicalMapping
        #expect(decomposed.unicodeScalars.count == "carte d'identite.pdf".unicodeScalars.count + 1)
        #expect(SensitiveContentDetector.normalizedName(decomposed) == "carte d'identité.pdf")
        #expect(routed(decomposed), "分解形式的名字应当进安全箱")
        // 日语同样：带浊音／半浊音假名有分解形式。
        let decomposedJapanese = "パスポート".decomposedStringWithCanonicalMapping + ".pdf"
        #expect(SensitiveContentDetector.normalizedName(decomposedJapanese) == "パスポート.pdf")
        #expect(routed(decomposedJapanese), "分解形式的日语名字应当进安全箱")
        // 韩语同样：macOS 可能把韩语音节拆成 Jamo（NFD）。
        for name in ["학생비자발급확인서.pdf", "비자발급신청서.pdf", "캐나다비자.pdf"] {
            let decomposedKorean = name.decomposedStringWithCanonicalMapping
            #expect(decomposedKorean.unicodeScalars.count > name.unicodeScalars.count)
            #expect(SensitiveContentDetector.normalizedName(decomposedKorean) == name)
            let detection = SensitiveContentDetector.detect(fileName: decomposedKorean, content: nil)
            #expect(detection.signals.contains(.visaOrImmigration), "分解形式的 \(name) 应当识别为签证")
            #expect(routed(decomposedKorean), "分解形式的 \(name) 应当进安全箱")
        }
        for name in ["면접준비자료.pdf", "비자발적 퇴사.pdf"] {
            let decomposedKorean = name.decomposedStringWithCanonicalMapping
            #expect(decomposedKorean.unicodeScalars.count > name.unicodeScalars.count)
            let detection = SensitiveContentDetector.detect(fileName: decomposedKorean, content: nil)
            #expect(!detection.signals.contains(.visaOrImmigration), "分解形式的 \(name) 不该识别为签证")
            #expect(!routed(decomposedKorean), "分解形式的 \(name) 不该进安全箱")
        }
    }

    @Test("内容里的私钥头仍然会命中")
    func contentMarkersStillWork() {
        #expect(routed("notes.txt", content: "-----BEGIN OPENSSH PRIVATE KEY-----\nabc"))
        #expect(!routed("notes.txt", content: "just some ordinary meeting notes"))
    }

    @Test("「第 2 周」和显卡型号不会被当成税务表格或支付记录", arguments: [
        "CS101_Lecture_W2.pdf", "NVIDIA T4 datasheet.pdf", "Week 2 slides.pdf",
        "CS101 2024 Lecture W2.pdf", "T4 GPU benchmark.pdf", "week_w_2.pdf",
        "Homework W2 solutions.pdf", "datasheet T4.pdf",
    ])
    func courseAndHardwareNamesAreNotFinancial(_ name: String) {
        let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
        #expect(!detection.signals.contains(.financialRecord), "\(name) 不该被判成银行或支付记录")

        let file = FileRecord(
            id: UUID(), grantID: UUID(), relativePath: name, displayName: name,
            version: FileVersion(
                identity: FileIdentity(deviceID: 1, fileID: 1), size: 10,
                modifiedAt: Date(timeIntervalSince1970: 1_800_000_000 - 30 * 86_400),
                statusChangedAt: Date(timeIntervalSince1970: 1_800_000_000)
            ),
            contentTypeIdentifier: nil, byteCount: 10,
            firstSeenAt: Date(timeIntervalSince1970: 1_800_000_000 - 30 * 86_400),
            lastSeenAt: Date(timeIntervalSince1970: 1_800_000_000),
            archivedRelativePath: nil, isPresentAtSource: true
        )
        let decision = AutoSorter(clock: MutableDateProvider(Date(timeIntervalSince1970: 1_800_000_000)))
            .evaluate(files: [file], decisions: [], preferenceRules: [], autoSortEnabled: true)[0]
        #expect(decision.kind != .safeBox, "\(name) 不该进安全箱")
    }

    @Test(".key 可能是 Keynote 也可能是私钥：都不自动移动")
    func dotKeyIsNotAutoMoved() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let version = FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: 1), size: 10,
            modifiedAt: now.addingTimeInterval(-30 * 86_400), statusChangedAt: now
        )
        let file = FileRecord(
            id: UUID(), grantID: UUID(), relativePath: "Quarterly Deck.key", displayName: "Quarterly Deck.key",
            version: version, contentTypeIdentifier: nil, byteCount: 10,
            firstSeenAt: now.addingTimeInterval(-30 * 86_400), lastSeenAt: now,
            archivedRelativePath: nil, isPresentAtSource: true
        )
        let decision = AutoSorter(clock: MutableDateProvider(now)).evaluate(
            files: [file], decisions: [], preferenceRules: [], autoSortEnabled: true
        )[0]
        #expect(!decision.shouldMove)
        #expect(decision.kind == .unsorted)
    }

    @Test("中文签到表、签约仪式、签字单和工程签证不会被误判成签证")
    func chineseSignInAndConstructionVisaFalseFriends() {
        for name in [
            "员工签到表.docx",
            "开学签到表.pdf",
            "大学签约仪式.jpg",
            "施工签字单.pdf",
            "工程签证单.pdf",
            "现场签证.pdf",
            "财务签证.pdf",
            "税务签证.pdf",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(!detection.signals.contains(.visaOrImmigration), "\(name) 不该识别为签证")
            #expect(!routed(name), "\(name) 不该进安全箱")
        }
        for name in [
            "加拿大学签.pdf",
            "英国工签.pdf",
            "签证材料.pdf",
            "签证单次入境.pdf",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.signals.contains(.visaOrImmigration), "\(name) 应当识别为签证")
            #expect(routed(name), "\(name) 应当进安全箱")
        }
    }

    @Test("法语第四季度报告（T4 2024）和中文财报不会被当成税表，纯表号加年份仍会命中")
    func frenchAndChineseT4ReportsAreNotTaxSlips() {
        for name in [
            "Rapport T4 2024.pdf",
            "Résultats T4 2024.pdf",
            "T4 2024 财报.pdf",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(!detection.signals.contains(.financialRecord), "\(name) 不该识别为财务记录")
            #expect(!routed(name), "\(name) 不该进安全箱")
        }
        for name in [
            "T4_2023.pdf",
            "W-2 2023.pdf",
            "T4 tax slip 2024.pdf",
            "W2_2023_JohnSmith.pdf",
            "2024 W-2 Acme Corp.pdf",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.signals.contains(.financialRecord), "\(name) 应当识别为财务记录")
            #expect(routed(name), "\(name) 应当进安全箱")
            #expect(SensitiveContentDetector.shouldBlockModelSubmission(fileName: name), "\(name) 应当拦截送给模型")
        }
        // 带人名的 T4 仍不进安全箱（避免误伤法语 T4 报告），但不读取正文送给模型。
        let t4WithName = "T4 2023 Jane Doe.pdf"
        #expect(!SensitiveContentDetector.detect(fileName: t4WithName, content: nil).signals.contains(.financialRecord))
        #expect(!routed(t4WithName))
        #expect(SensitiveContentDetector.shouldBlockModelSubmission(fileName: t4WithName))
    }

    @Test("带年份和周期／计划词的 W2 文件不会被误判成税表，带税务线索或纯雇主名的 W-2 仍会命中")
    func w2WeekNumberDocumentsStayOutOfSafeBox() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for name in [
            "Weekly Report 2026-W2.pdf",
            "Team schedule W2 2026.docx",
            "Sprint plan W2 2026.pdf",
            "2026-W2 周报.pdf",
            "2026 W2 週報.pdf",
            "2026 W2 予定.pdf",
            "2026 W2 주간.pdf",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(!detection.signals.contains(.financialRecord), "\(name) 不该被判成财务记录")
            #expect(!routed(name), "\(name) 不该进安全箱")

            let file = FileRecord(
                id: UUID(), grantID: UUID(), relativePath: name, displayName: name,
                version: FileVersion(
                    identity: FileIdentity(deviceID: 1, fileID: 1), size: 10,
                    modifiedAt: now.addingTimeInterval(-30 * 86_400), statusChangedAt: now
                ),
                contentTypeIdentifier: nil, byteCount: 10,
                firstSeenAt: now.addingTimeInterval(-30 * 86_400), lastSeenAt: now,
                archivedRelativePath: nil, isPresentAtSource: true
            )
            let decision = AutoSorter(clock: MutableDateProvider(now))
                .evaluate(files: [file], decisions: [], preferenceRules: [], autoSortEnabled: true)[0]
            #expect(decision.kind != .safeBox, "\(name) 不该被分进安全箱")
        }
        // 新词表不并入 courseOrHardwareTokens：不明确的文件仍拦截送给模型。
        #expect(SensitiveContentDetector.shouldBlockModelSubmission(fileName: "Weekly Report 2026-W2.pdf"))
        // 含税务佐证词（即使同时含 report）以及不含周期词的 W-2 税表仍会命中。
        for name in [
            "W2 tax form 2026 report.pdf",
            "W2_2023_JohnSmith.pdf",
            "2024 W-2 Acme Corp.pdf",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.signals.contains(.financialRecord), "\(name) 应当识别为财务记录")
            #expect(routed(name), "\(name) 应当进安全箱")
        }
    }

    @Test("普通 txt／xlsx 文件名里的 secrets／password／密码子 不会被当成凭证泄漏，但仍拦截送给模型")
    func looseCredentialNamesInOfficeAndTextFilesStayOutOfSafeBox() {
        for name in [
            "The Secrets of Success.txt",
            "forgot_password_test_cases.xlsx",
            "密码子优化.xlsx",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(!detection.isSensitive, "\(name) 不该判定为敏感")
            #expect(!detection.isHighConfidence, "\(name) 不该是高置信度敏感文件")
            #expect(!routed(name), "\(name) 不该进安全箱")
        }
        // 含宽松密码／凭证关键词的文件仍不读取送给模型。
        #expect(SensitiveContentDetector.shouldBlockModelSubmission(fileName: "The Secrets of Success.txt"))
        #expect(SensitiveContentDetector.shouldBlockModelSubmission(fileName: "forgot_password_test_cases.xlsx"))
        // 明确的凭证／密码表格仍然会被高置信度识别。
        for name in [
            "passwords.xlsx",
            "我的密码.txt",
            "aws_credentials.xlsx",
            "firefox-passwords-temporary.csv",
            "Chrome Passwords.csv",
            "密码导出.csv",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.isHighConfidence, "\(name) 应当仍是高置信度敏感文件")
            #expect(routed(name), "\(name) 应当进安全箱")
        }
    }

    @Test("常见个人密码表会被识别进安全箱，普通含「密码」或 secrets 的文档仍不误判")
    func commonPersonalPasswordTablesStayProtected() {
        for name in [
            "银行卡密码.xlsx",
            "银行密码.txt",
            "微信密码.txt",
            "支付宝密码.xlsx",
            "WiFi密码.txt",
            "路由器密码.txt",
            "公司常用网站账号密码.xlsx",
            "家里手机电脑邮箱密码.numbers",
            "各种网银所有密码.xls",
            "home wifi password.txt",
            "bank login passwords.xlsx",
            "family icloud passwords.numbers",
            "personal google github email password.txt",
            "our saved important websites passwords.xls",
            "work router password.txt",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.isHighConfidence, "\(name) 应当是高置信度敏感文件")
            #expect(routed(name), "\(name) 应当进安全箱")
        }
        for name in [
            "The Secrets of Success.txt",
            "forgot_password_test_cases.xlsx",
            "密码子表.xlsx",
            "忘记密码功能需求.xlsx",
            "公司密码管理规范.txt",
            "银行密码安全指引.xlsx",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(!detection.isSensitive, "\(name) 不该判定为敏感")
            #expect(!detection.isHighConfidence, "\(name) 不该是高置信度敏感文件")
            #expect(!routed(name), "\(name) 不该进安全箱")
        }
    }

    @Test("日语、韩语、中文的常见假朋友不会被误判成签证或证件，真证件与签证仍会命中")
    func otherLanguageIdentityAndVisaFalseFriends() {
        for name in [
            "ビザンティン美術.pdf",
            "제주 비자림.jpg",
            "제주 비자나무.jpg",
            "年間パスポート.pdf",
            "驾照科目一题库.pdf",
        ] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(!detection.isSensitive, "\(name) 不该误判为敏感文件")
            #expect(!routed(name), "\(name) 不该进安全箱")
        }
        for name in ["비자.pdf", "미국 비자.pdf"] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.signals.contains(.visaOrImmigration), "\(name) 应当识别为签证")
            #expect(routed(name), "\(name) 应当进安全箱")
        }
        for name in ["パスポート.pdf", "考试用身份证.jpg"] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.signals.contains(.identityDocument), "\(name) 应当识别为证件")
            #expect(routed(name), "\(name) 应当进安全箱")
        }
    }

    @Test("仅凭扩展名的 .pem 报证书或密钥文件，.gpg／.pgp 报低置信度加密文件或 PGP 密钥，正文私钥头仍报私钥")
    func gpgAndPemWordingAndConfidence() {
        for name in ["global-bundle.pem", "server.pem"] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.signals == [.certificateBundle], "\(name) 应只报 certificateBundle")
            #expect(!detection.signals.contains(.sshPrivateKey), "\(name) 仅凭扩展名不应声称是 SSH 私钥")
            #expect(detection.isHighConfidence)
            #expect(detection.signals.first?.description == "包含证书或密钥文件")
            #expect(routed(name))
        }
        for name in ["docker.gpg", "backup.tar.gz.gpg", "archive.pgp"] {
            let detection = SensitiveContentDetector.detect(fileName: name, content: nil)
            #expect(detection.signals == [.pgpOrEncryptedFile], "\(name) 应只报 pgpOrEncryptedFile")
            #expect(!detection.signals.contains(.pgpPrivateKey), "\(name) 仅凭扩展名不应声称是 PGP 私钥")
            #expect(!detection.isHighConfidence)
            #expect(detection.signals.first?.description == "可能是加密文件或 PGP 密钥")
            #expect(routed(name))
        }
        let pgpHeader = SensitiveContentDetector.detect(
            fileName: "exported.asc",
            content: "-----BEGIN PGP PRIVATE KEY BLOCK-----\nabc"
        )
        #expect(pgpHeader.signals.contains(.pgpPrivateKey))
        #expect(pgpHeader.isHighConfidence)
        let ppk = SensitiveContentDetector.detect(fileName: "client.ppk", content: nil)
        #expect(ppk.signals.contains(.sshPrivateKey))
        #expect(ppk.isHighConfidence)
    }
}

// MARK: - 自动整理的时间判断

@Suite("自动整理的时间判断")
struct AutoSortTimingHardeningTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(_ name: String, modifiedAgo: TimeInterval, seenAgo: TimeInterval) -> FileRecord {
        FileRecord(
            id: UUID(), grantID: UUID(), relativePath: name, displayName: name,
            version: FileVersion(
                identity: FileIdentity(deviceID: 1, fileID: 1), size: 10,
                modifiedAt: now.addingTimeInterval(-modifiedAgo), statusChangedAt: now
            ),
            contentTypeIdentifier: nil, byteCount: 10,
            firstSeenAt: now.addingTimeInterval(-seenAgo), lastSeenAt: now,
            archivedRelativePath: nil, isPresentAtSource: true
        )
    }

    private func decide(
        _ file: FileRecord, delayMinutes: Int? = nil, backlogCutoff: Date? = nil
    ) -> AutoSortDecision {
        AutoSorter(clock: MutableDateProvider(now)).evaluate(
            files: [file], decisions: [], preferenceRules: [], autoSortEnabled: true,
            delayMinutes: delayMinutes, backlogCutoff: backlogCutoff
        )[0]
    }

    @Test("刚进入目录但修改时间很旧的文件也要等（拷贝、移入、从压缩包解出）")
    func recentArrivalWithOldModificationTimeWaits() {
        // 以前只看 mtime：这种文件一进目录就被移走，而你可能正在用它。
        let decision = decide(record("a.pdf", modifiedAgo: 30 * 86_400, seenAgo: 60))
        #expect(!decision.shouldMove)
        #expect(decision.waitUntil == now.addingTimeInterval(-60 + 3_600))
    }

    @Test("首次授权时就已存在的积压文件不用再等「到达」延迟")
    func backlogIsSortedImmediately() {
        let file = record("a.pdf", modifiedAgo: 30 * 86_400, seenAgo: 60)
        #expect(decide(file, backlogCutoff: now).shouldMove)
    }

    @Test("等待时间来自设置，不是写死的默认值")
    func delayComesFromTheParameter() {
        let twoHours = record("a.pdf", modifiedAgo: 7_200, seenAgo: 7_200)
        #expect(decide(twoHours).shouldMove)                          // 默认 60 分钟：够了
        #expect(!decide(twoHours, delayMinutes: 1_440).shouldMove)    // 设成 24 小时：还要等
        let twentyMinutes = record("b.pdf", modifiedAgo: 1_200, seenAgo: 1_200)
        #expect(!decide(twentyMinutes).shouldMove)
        #expect(decide(twentyMinutes, delayMinutes: 10).shouldMove)
    }

    @Test("只差时间的文件会给出最早可整理时刻，供调度与界面使用")
    func waitUntilIsReported() {
        let decision = decide(record("a.pdf", modifiedAgo: 600, seenAgo: 600))
        #expect(!decision.shouldMove)
        #expect(decision.waitUntil == now.addingTimeInterval(3_000))
    }

    @Test("认不出类型的文件永远不会「等一等就整理」")
    func unknownTypesNeverWait() {
        let decision = decide(record("mystery.qqq999", modifiedAgo: 10, seenAgo: 10))
        #expect(!decision.shouldMove)
        #expect(decision.waitUntil == nil)
    }
}

// MARK: - 持久化与扫描合并

@Suite("持久化与扫描合并")
struct PersistenceHardeningTests {
    private func tempStateFile() -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TidyMacTests-state-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("state.json"))
    }

    private func version(seed: UInt64, random: Bool = false) -> FileVersion {
        let date: Date
        if random {
            let seconds = TimeInterval(1_790_000_000 + Int.random(in: 0..<10_000_000))
            let nanos = TimeInterval(Int.random(in: 0..<1_000_000_000)) / 1e9
            date = Date(timeIntervalSince1970: seconds + nanos)
        } else {
            date = Date(timeIntervalSince1970: 1_790_000_000)
        }
        return FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: seed), size: 1,
            modifiedAt: date, statusChangedAt: date
        )
    }

    private func record(
        _ name: String, grant: UUID, version: FileVersion,
        archived: String? = nil, present: Bool = true
    ) -> FileRecord {
        FileRecord(
            id: UUID(), grantID: grant, relativePath: name, displayName: name, version: version,
            contentTypeIdentifier: nil, byteCount: 1,
            firstSeenAt: Date(timeIntervalSince1970: 1_790_000_000),
            lastSeenAt: Date(timeIntervalSince1970: 1_790_000_000),
            archivedRelativePath: archived, isPresentAtSource: present
        )
    }

    @Test("重启后文件版本与磁盘上的完全一致（旧格式约 2.4% 会差一个浮点位）")
    func timestampsSurviveRestartExactly() async throws {
        let (dir, file) = tempStateFile()
        defer { try? FileManager.default.removeItem(at: dir) }
        let grant = UUID()
        let originals = (0..<2_000).map {
            record("f\($0).txt", grant: grant, version: version(seed: UInt64($0), random: true))
        }
        let repo = FileBackedRepository(fileURL: file)
        try await repo.applyScanResult(grantID: grant, discovered: originals, vanishedFileIDs: [])

        let reloaded = await FileBackedRepository(fileURL: file).snapshot()   // 模拟重启
        let byName = Dictionary(uniqueKeysWithValues: reloaded.files.map { ($0.relativePath, $0) })
        let mismatches = originals.filter { byName[$0.relativePath]?.version != $0.version }
        #expect(mismatches.isEmpty, "重启后有 \(mismatches.count)/2000 个文件版本与原值不相等")
    }

    @Test("版本 1（毫秒时间）的旧状态文件仍能读取，并在下一次写入时升级")
    func legacyMillisecondStateStillLoads() async throws {
        let (dir, file) = tempStateFile()
        defer { try? FileManager.default.removeItem(at: dir) }
        let grant = UUID()
        var legacy = RepositorySnapshot()
        legacy.schemaVersion = 1
        legacy.files = [record("old.pdf", grant: grant, version: version(seed: 7, random: true))]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(legacy).write(to: file)

        let repo = FileBackedRepository(fileURL: file)
        #expect(repo.loadNotice == nil)
        let loaded = await repo.snapshot()
        #expect(loaded.files.count == 1)
        let drift = abs(loaded.files[0].version.modifiedAt.timeIntervalSince(legacy.files[0].version.modifiedAt))
        #expect(drift < 0.001)
        // 旧数据里 2.4% 的时间会差一个浮点位，容差比较必须认为它们是同一个版本。
        #expect(loaded.files[0].version.matches(legacy.files[0].version))

        try await repo.upsertGrant(DirectoryGrant(bookmark: Data(), displayPath: "/x", createdAt: Date()))
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect(raw?["schemaVersion"] as? Int == RepositorySnapshot.currentSchemaVersion)
    }

    @Test("更新版本写入的状态文件只读打开：可查看历史，拒绝写入且原文件一字节不变")
    func newerSchemaStateStaysReadOnlyAndUnmodified() async throws {
        let (dir, file) = tempStateFile()
        defer { try? FileManager.default.removeItem(at: dir) }
        var future = RepositorySnapshot()
        future.schemaVersion = 99
        let v = version(seed: 42)
        future.records = [OperationRecord(
            planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: UUID(), action: .archive,
            originalRelativePath: "future.pdf", originalDisplayName: "future.pdf",
            resultingRelativePath: "文档/future.pdf", resultingTrashPath: nil,
            versionBefore: v, versionAfter: v, categoryID: "documents",
            status: .succeeded, issue: nil, recordedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )]
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["futureExtraField"] = "keep-me"
        let originalData = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try originalData.write(to: file)

        let repo = FileBackedRepository(fileURL: file)
        #expect(repo.isReadOnly)
        #expect(repo.loadNotice != nil)
        let loaded = await repo.snapshot()
        #expect(loaded.records.count == 1)
        #expect(loaded.records.first?.originalDisplayName == "future.pdf")
        await #expect(throws: PersistenceError.writeFailed) {
            try await repo.upsertGrant(DirectoryGrant(bookmark: Data(), displayPath: "/x", createdAt: Date()))
        }
        #expect(try Data(contentsOf: file) == originalData)

        // 当前版本仍可正常读写。
        let (_, currentFile) = tempStateFile()
        let currentRepo = FileBackedRepository(fileURL: currentFile)
        #expect(!currentRepo.isReadOnly)
        #expect(currentRepo.loadNotice == nil)
        try await currentRepo.upsertGrant(DirectoryGrant(bookmark: Data(), displayPath: "/ok", createdAt: Date()))
        try? FileManager.default.removeItem(at: currentFile.deletingLastPathComponent())
    }

    @Test("状态文件无法读取时先备份并明确告知，不悄悄从空白开始")
    func unreadableStateIsBackedUpAndReported() throws {
        let (dir, file) = tempStateFile()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("this is not json".utf8).write(to: file)

        let repo = FileBackedRepository(fileURL: file)
        #expect(repo.loadNotice != nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.contains { $0.hasPrefix("state-unreadable-") })
    }

    @Test("反复扫描不会让建议无限增长")
    func suggestionsDoNotAccumulate() async throws {
        let repo = InMemoryRepository()
        let fileIDs = (0..<50).map { _ in UUID() }
        let v = version(seed: 1)
        for _ in 0..<10 {
            let batch = fileIDs.map {
                Suggestion(fileID: $0, fileVersion: v, kind: .needsReview, source: .rule,
                           rationale: "x", createdAt: Date())
            }
            try await repo.saveSuggestions(batch)
        }
        // 实测过：96 个文件对应 1,264 条建议，92% 是作废的。
        #expect(await repo.snapshot().suggestions.count == 50)
    }

    @Test("同路径的新文件（身份不同）不继承旧记录的 ID、已归档标记和建议")
    func sameNameNewFileIsANewRecord() {
        let grant = UUID()
        var snapshot = RepositorySnapshot()
        let old = record("invoice.pdf", grant: grant, version: version(seed: 1),
                         archived: "文档/invoice.pdf", present: false)
        snapshot.files = [old]
        snapshot.suggestions = [Suggestion(fileID: old.id, fileVersion: old.version, kind: .needsReview,
                                           source: .rule, rationale: "x", createdAt: Date())]
        let fresh = record("invoice.pdf", grant: grant, version: version(seed: 2))

        RepositoryRules.applyScan(grantID: grant, discovered: [fresh], vanishedFileIDs: [], in: &snapshot)

        #expect(snapshot.files.count == 1)
        #expect(snapshot.files[0].id == fresh.id)
        #expect(!snapshot.files[0].isArchived)
        #expect(snapshot.files[0].isPresentAtSource)
        #expect(snapshot.suggestions.isEmpty)
    }

    @Test("同一个文件回到了原位，不再算已归档")
    func sameFileBackAtSourceIsNoLongerArchived() {
        let grant = UUID()
        var snapshot = RepositorySnapshot()
        let old = record("a.pdf", grant: grant, version: version(seed: 1),
                         archived: "文档/a.pdf", present: false)
        snapshot.files = [old]
        let back = record("a.pdf", grant: grant, version: version(seed: 1))

        RepositoryRules.applyScan(grantID: grant, discovered: [back], vanishedFileIDs: [], in: &snapshot)

        #expect(snapshot.files.count == 1)
        #expect(snapshot.files[0].id == old.id)
        #expect(!snapshot.files[0].isArchived)
        #expect(snapshot.files[0].isPresentAtSource)
    }

    @Test("记录里出现同路径重复项时不崩溃")
    func duplicatePathsDoNotCrash() {
        let grant = UUID()
        var snapshot = RepositorySnapshot()
        snapshot.files = [
            record("dup.pdf", grant: grant, version: version(seed: 1)),
            record("dup.pdf", grant: grant, version: version(seed: 1)),
        ]
        RepositoryRules.applyScan(
            grantID: grant, discovered: [record("dup.pdf", grant: grant, version: version(seed: 1))],
            vanishedFileIDs: [], in: &snapshot
        )
        #expect(snapshot.files.count == 1)
    }

    @Test("清除建议缓存不删除「始终忽略」等用户决策")
    func clearingTheCacheKeepsDecisions() async throws {
        let repo = InMemoryRepository()
        let v = version(seed: 1)
        let fileID = UUID()
        try await repo.saveDecision(UserDecision(fileID: fileID, fileVersion: v, kind: .ignore,
                                                 expiresAt: nil, createdAt: Date()))
        try await repo.saveSuggestions([Suggestion(fileID: fileID, fileVersion: v, kind: .needsReview,
                                                   source: .rule, rationale: "x", createdAt: Date())])
        try await repo.clearSuggestionCache()
        let snapshot = await repo.snapshot()
        #expect(snapshot.suggestions.isEmpty)
        #expect(snapshot.decisions.count == 1)
    }

    @Test("卷重新挂载后只有设备号变了：文件、建议、决策、计划、记录和根身份一起换，第二次执行什么都不改")
    func remapDeviceIDRewritesEveryStoredIdentity() async throws {
        let grant = UUID()
        let oldDevice: UInt64 = 16_777_259
        let newDevice: UInt64 = 16_777_266
        let inode: UInt64 = 21
        let oldIdentity = FileIdentity(deviceID: oldDevice, fileID: inode)
        let oldVersion = FileVersion(
            identity: oldIdentity, size: 10,
            modifiedAt: Date(timeIntervalSince1970: 1_790_000_000),
            statusChangedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        let fileID = UUID()
        var snapshot = RepositorySnapshot()
        snapshot.grants = [DirectoryGrant(
            id: grant, bookmark: Data(), displayPath: "/Volumes/External",
            rootIdentity: oldIdentity, createdAt: Date(),
            lastVerifiedAt: Date(), status: .active, volumeUUID: "UUID-A"
        )]
        snapshot.files = [FileRecord(
            id: fileID, grantID: grant, relativePath: "taxes.pdf", displayName: "taxes.pdf",
            version: oldVersion, contentTypeIdentifier: nil, byteCount: 10,
            firstSeenAt: Date(), lastSeenAt: Date(), archivedRelativePath: nil, isPresentAtSource: true
        )]
        snapshot.suggestions = [Suggestion(
            fileID: fileID, fileVersion: oldVersion, kind: .needsReview,
            source: .rule, rationale: "x", createdAt: Date()
        )]
        snapshot.decisions = [UserDecision(
            fileID: fileID, fileVersion: oldVersion, kind: .ignore, expiresAt: nil, createdAt: Date()
        )]
        let planID = UUID()
        snapshot.plans = [OperationPlan(
            grantID: grant, action: .archive, targetCategoryID: "documents",
            items: [OperationItem(
                fileID: fileID, sourceRelativePath: "taxes.pdf",
                targetRelativePath: "文档/taxes.pdf", expectedVersion: oldVersion
            )],
            status: .confirmed, createdAt: Date(), origin: .manual
        )]
        snapshot.records = [OperationRecord(
            planID: planID, itemID: UUID(), fileID: fileID, grantID: grant, action: .archive,
            originalRelativePath: "taxes.pdf", originalDisplayName: "taxes.pdf",
            resultingRelativePath: "文档/taxes.pdf", resultingTrashPath: nil,
            versionBefore: oldVersion, versionAfter: oldVersion, categoryID: "documents",
            status: .succeeded, issue: nil, recordedAt: Date()
        )]
        let repo = InMemoryRepository(snapshot)

        #expect(try await repo.remapDeviceID(grantID: grant, from: oldDevice, to: newDevice))
        let after = await repo.snapshot()
        let expected = FileIdentity(deviceID: newDevice, fileID: inode)
        #expect(after.grants.first?.rootIdentity == expected)
        #expect(after.files.first?.version.identity == expected)
        #expect(after.suggestions.first?.fileVersion.identity == expected)
        #expect(after.decisions.first?.fileVersion.identity == expected)
        #expect(after.plans.first?.items.first?.expectedVersion.identity == expected)
        #expect(after.records.first?.versionBefore.identity == expected)
        #expect(after.records.first?.versionAfter?.identity == expected)
        // 其余字段原样保留。
        #expect(after.files.first?.id == fileID)
        #expect(after.decisions.first?.kind == .ignore)
        #expect(after.plans.first?.status == .confirmed)

        // 第二次执行：已经没有旧设备号，什么都不改，结果与第一次完全相同。
        #expect(try await repo.remapDeviceID(grantID: grant, from: oldDevice, to: newDevice) == false)
        #expect(await repo.snapshot() == after)
    }

    @Test("两块盘互换设备号：没有文件记录的决策只按设备号认时，不会把另一块盘的决策一起换掉")
    func remapDeviceIDLeavesTheOtherGrantsDecisionsAlone() async throws {
        let first = UUID()
        let second = UUID()
        let oldDevice: UInt64 = 16_777_259
        let newDevice: UInt64 = 16_777_266
        func version(_ device: UInt64, _ inode: UInt64) -> FileVersion {
            let date = Date(timeIntervalSince1970: 1_790_000_000)
            return FileVersion(identity: FileIdentity(deviceID: device, fileID: inode), size: 1,
                               modifiedAt: date, statusChangedAt: date)
        }
        var snapshot = RepositorySnapshot()
        snapshot.grants = [
            DirectoryGrant(id: first, bookmark: Data(), displayPath: "/Volumes/A",
                           rootIdentity: FileIdentity(deviceID: oldDevice, fileID: 2),
                           createdAt: Date(), status: .active, volumeUUID: "UUID-A"),
            // 第二块盘现在占着这个旧设备号（两块盘互换设备号）。
            DirectoryGrant(id: second, bookmark: Data(), displayPath: "/Volumes/B",
                           rootIdentity: FileIdentity(deviceID: oldDevice, fileID: 3),
                           createdAt: Date(), status: .active, volumeUUID: "UUID-B"),
        ]
        // 第一块盘的决策：有文件记录（能认出来自第一块盘）。
        let knownFileID = UUID()
        snapshot.files = [FileRecord(
            id: knownFileID, grantID: first, relativePath: "a.pdf", displayName: "a.pdf",
            version: version(oldDevice, 10), contentTypeIdentifier: nil, byteCount: 1,
            firstSeenAt: Date(), lastSeenAt: Date(), archivedRelativePath: nil, isPresentAtSource: true
        )]
        // 第二块盘的决策：索引里已经没有对应文件记录，只剩设备号，而这个号码现在归第一块盘。
        let orphanFileID = UUID()
        snapshot.decisions = [
            UserDecision(fileID: knownFileID, fileVersion: version(oldDevice, 10), kind: .ignore,
                         expiresAt: nil, createdAt: Date()),
            UserDecision(fileID: orphanFileID, fileVersion: version(oldDevice, 10), kind: .ignore,
                         expiresAt: nil, createdAt: Date()),
        ]
        let repo = InMemoryRepository(snapshot)

        #expect(try await repo.remapDeviceID(grantID: first, from: oldDevice, to: newDevice))
        let after = await repo.snapshot()
        let known = after.decisions.first { $0.fileID == knownFileID }
        let orphan = after.decisions.first { $0.fileID == orphanFileID }
        #expect(known?.fileVersion.identity == FileIdentity(deviceID: newDevice, fileID: 10))
        // 没有文件记录的决策：另一块盘的授权也在用这个旧设备号，因此一律不动。
        #expect(orphan?.fileVersion.identity == FileIdentity(deviceID: oldDevice, fileID: 10))
    }

    @Test("卷 UUID 不同、卷没有 UUID、根 inode 不同：都不换设备号")
    func volumeIdentityRequiresSameFolderOnSameVolume() {
        let stored = FileIdentity(deviceID: 1, fileID: 21)
        func remap(_ storedVolume: String?, _ current: FileIdentity, _ currentVolume: String?) -> (from: UInt64, to: UInt64)? {
            VolumeIdentity.remap(stored: stored, storedVolume: storedVolume, current: current, currentVolume: currentVolume)
        }
        // 正常情况：inode 相同、卷 UUID 相同、设备号不同 → 换。
        #expect(remap("A", FileIdentity(deviceID: 2, fileID: 21), "A")?.from == 1)
        #expect(remap("A", FileIdentity(deviceID: 2, fileID: 21), "A")?.to == 2)
        // 老授权没存过 UUID：inode 相同就接受。
        #expect(remap(nil, FileIdentity(deviceID: 2, fileID: 21), "A")?.to == 2)
        // 换了一块盘：绝不换。
        #expect(remap("A", FileIdentity(deviceID: 2, fileID: 21), "B") == nil)
        // 卷没有 UUID：没有依据。
        #expect(remap("A", FileIdentity(deviceID: 2, fileID: 21), nil) == nil)
        // 根 inode 不同：是另一个文件夹。
        #expect(remap("A", FileIdentity(deviceID: 2, fileID: 22), "A") == nil)
        // 设备号没变：不需要动。
        #expect(remap("A", stored, "A") == nil)
    }

    @Test("旧状态文件里的授权没有卷 UUID：照样能读，字段为 nil，版本号不变")
    func legacyGrantWithoutVolumeUUIDStillDecodes() throws {
        let json = """
        {"bookmark":"","createdAt":800000000,"displayPath":"/Volumes/External","id":"3E1F0A7C-0000-4000-8000-000000000001","rootIdentity":{"deviceID":16777259,"fileID":21},"status":"active"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let grant = try decoder.decode(DirectoryGrant.self, from: Data(json.utf8))
        #expect(grant.volumeUUID == nil)
        #expect(grant.rootIdentity == FileIdentity(deviceID: 16_777_259, fileID: 21))
        #expect(grant.displayPath == "/Volumes/External")
        // 没有提高 schemaVersion：新字段是可选的，旧版读到它也不会丢数据。
        #expect(RepositorySnapshot.currentSchemaVersion == 2)
    }

    @Test("旧设置缺少新字段时：自动整理保持关闭；旧版本默认的「开启」不算选择；小时换算成分钟")
    func legacySettingsDecoding() throws {
        func decode(_ json: String) throws -> AppSettings {
            try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        }
        // 缺失字段不能被解码成「开启」：那等于更新时替用户打开了会移动文件的功能。
        let empty = try decode("{}")
        #expect(!empty.autoSortEnabled)
        #expect(!empty.autoSortDecided)
        #expect(empty.autoSortDelayMinutes == 60)
        // 旧版本默认开启、从没问过用户：那个「开启」不是用户的选择，授权后要问一次并先预览。
        let enabled = try decode(#"{"autoSortEnabled":true}"#)
        #expect(!enabled.autoSortDecided)
        #expect(enabled.autoSortConsentPath == nil)
        // 明确选择过（有 autoSortDecided 字段）的保持已选择。
        let decided = try decode(#"{"autoSortEnabled":true,"autoSortDecided":true}"#)
        #expect(decided.autoSortEnabled && decided.autoSortDecided)
        // 旧字段是小时。
        #expect(try decode(#"{"autoSortDelayHours":24}"#).autoSortDelayMinutes == 1_440)
        // 新安装的默认值。
        #expect(!AppSettings.default.autoSortEnabled)
        #expect(!AppSettings.default.autoSortDecided)
        // 往返不变。
        let data = try JSONEncoder().encode(AppSettings.default)
        #expect(try JSONDecoder().decode(AppSettings.self, from: data) == AppSettings.default)
    }

    @Test("旧的计划与记录没有 origin／collisionPolicy 字段时也能读取")
    func legacyPlanAndRecordDecode() throws {
        let v = version(seed: 1)
        let item = OperationItem(fileID: UUID(), sourceRelativePath: "a.pdf",
                                 targetRelativePath: "文档/a.pdf", expectedVersion: v)
        let plan = OperationPlan(grantID: UUID(), action: .archive, targetCategoryID: "documents",
                                 items: [item], status: .confirmed, createdAt: Date(), confirmedAt: Date(),
                                 origin: .autoSort, collisionPolicy: .appendSuffix)
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any]
        )
        #expect(object["origin"] as? String == "autoSort")
        object.removeValue(forKey: "origin")
        object.removeValue(forKey: "collisionPolicy")
        let legacy = try JSONDecoder().decode(OperationPlan.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.origin == .manual)
        #expect(legacy.collisionPolicy == .skip)
    }

    @Test("新加的失败原因不能写进 issue：旧版本（0.3.2）不认识就会整份快照解码失败、从空白开始")
    func newIssueValuesStayOutOfPersistedIssue() throws {
        let v = version(seed: 1)
        // 0.3.2 认识的值。
        let legacy: Set<String> = ["sourceMissing", "sourceChanged", "identityUnavailable", "notRegularFile", "targetExists",
                                   "targetDirectoryUnavailable", "pathEscapesGrant", "symbolicLinkChain", "grantUnavailable",
                                   "permissionDenied", "userStopped", "unknown"]
        #expect(Set(OperationIssue.legacyCases.map(\.rawValue)) == legacy)

        let newValues: [OperationIssue] = [.fileLocked, .volumeUnsupported]
        for issue in newValues {
            let item = OperationItem(fileID: UUID(), sourceRelativePath: "a.pdf", targetRelativePath: nil,
                                     expectedVersion: v, status: .failed, issue: issue)
            let plan = OperationPlan(grantID: UUID(), action: .trash, targetCategoryID: nil, items: [item],
                                     status: .completedWithIssues, createdAt: Date())
            let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
            let rawItem = try #require((object["items"] as? [[String: Any]])?.first)
            let persistedIssue = try #require(rawItem["issue"] as? String)
            #expect(legacy.contains(persistedIssue), "\(issue.rawValue) 写成了 \(persistedIssue)")
            #expect(rawItem["issueDetail"] as? String == issue.rawValue, "精确原因另存")
            // 旧版本能解码整份计划（只认识 issue 里的值）。
            var legacyView = object
            var legacyItems = try #require(legacyView["items"] as? [[String: Any]])
            legacyItems[0].removeValue(forKey: "issueDetail")
            legacyView["items"] = legacyItems
            let decodedLegacy = try JSONDecoder().decode(OperationPlan.self, from: JSONSerialization.data(withJSONObject: legacyView))
            #expect(decodedLegacy.items.first?.issue == .unknown)

            // 本版本读回来：精确原因还在。
            let decoded = try JSONDecoder().decode(OperationPlan.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(decoded.items.first?.issue == issue)
        }

        // 旧版本认识的值照原样写进 issue，不需要 issueDetail 也能读。
        let locked = OperationItem(fileID: UUID(), sourceRelativePath: "a.pdf", targetRelativePath: nil,
                                   expectedVersion: v, status: .failed, issue: .permissionDenied)
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(locked)) as? [String: Any])
        #expect(object["issue"] as? String == "permissionDenied")
        let decoded = try JSONDecoder().decode(OperationItem.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.issue == .permissionDenied)
    }

    @Test("操作记录也一样：新的失败原因只写 unknown 到 issue，精确原因在 issueDetail，读回来还原")
    func recordEncodesNewIssueSafely() throws {
        let v = version(seed: 2)
        let record = OperationRecord(
            planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: UUID(), action: .trash,
            originalRelativePath: "a.pdf", originalDisplayName: "a.pdf",
            resultingRelativePath: nil, resultingTrashPath: nil,
            versionBefore: v, versionAfter: nil, categoryID: nil,
            status: .failed, issue: .volumeUnsupported, recordedAt: Date()
        )
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        #expect(object["issue"] as? String == "unknown")
        #expect(object["issueDetail"] as? String == "volumeUnsupported")

        // 旧版本读到它（没有 issueDetail）也不失败，只是原因显示成未知错误。
        var legacyView = object
        legacyView.removeValue(forKey: "issueDetail")
        let legacy = try JSONDecoder().decode(OperationRecord.self, from: JSONSerialization.data(withJSONObject: legacyView))
        #expect(legacy.issue == .unknown)

        // 本版本：精确原因还原。
        let decoded = try JSONDecoder().decode(OperationRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.issue == .volumeUnsupported)

        // 更晚的版本写了本版本不认识的 issue：整份快照照样能读，只把这一项当成未知错误。
        var future = object
        future["issue"] = "someFutureIssue"
        future.removeValue(forKey: "issueDetail")
        let fromFuture = try JSONDecoder().decode(OperationRecord.self, from: JSONSerialization.data(withJSONObject: future))
        #expect(fromFuture.issue == .unknown)

        // 没有失败原因时两个键都不写。
        let ok = OperationRecord(
            planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: UUID(), action: .trash,
            originalRelativePath: "b.pdf", originalDisplayName: "b.pdf",
            resultingRelativePath: nil, resultingTrashPath: nil,
            versionBefore: v, versionAfter: nil, categoryID: nil,
            status: .succeeded, issue: nil, recordedAt: Date()
        )
        let okObject = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(ok)) as? [String: Any])
        #expect(okObject["issue"] == nil)
        #expect(okObject["issueDetail"] == nil)
    }

    @Test("版本比较：1 毫秒内的时间差算同一版本，其余字段仍须一致")
    func versionMatchesTolerance() {
        let a = version(seed: 1)
        var b = a
        b.modifiedAt = a.modifiedAt.addingTimeInterval(0.0004)
        #expect(a.matches(b))
        b.modifiedAt = a.modifiedAt.addingTimeInterval(0.005)
        #expect(!a.matches(b))
        var c = a; c.size = 2
        #expect(!a.matches(c))
        var d = a; d.identity = FileIdentity(deviceID: 1, fileID: 99)
        #expect(!a.matches(d))
    }
}

// MARK: - 扫描器

@Suite("扫描器")
struct ScannerHardeningTests {
    private func options() -> ScanOptions {
        ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true)
    }

    @Test("同路径上身份不同的文件是新记录，不继承旧记录的已归档标记")
    func sameNameDifferentFileIsNew() throws {
        let directory = try TestDirectory(name: "scan-same-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("invoice.pdf", contents: "v2", daysAgo: 30)
        let grant = UUID()
        let old = FileRecord(
            id: UUID(), grantID: grant, relativePath: "invoice.pdf", displayName: "invoice.pdf",
            version: FileVersion(identity: FileIdentity(deviceID: 1, fileID: 424_242), size: 2,
                                 modifiedAt: Date(timeIntervalSince1970: 1), statusChangedAt: Date(timeIntervalSince1970: 1)),
            contentTypeIdentifier: nil, byteCount: 2,
            firstSeenAt: Date(timeIntervalSince1970: 5), lastSeenAt: Date(timeIntervalSince1970: 5),
            archivedRelativePath: "文档/invoice.pdf", isPresentAtSource: false
        )

        let output = try DirectoryScanner().scan(
            root: directory.root, grantID: grant, existing: [old], options: options(), isCancelled: { false }
        )

        let record = try #require(output.records.first)
        #expect(record.id != old.id)
        #expect(record.archivedRelativePath == nil)
        #expect(record.firstSeenAt > old.firstSeenAt)
    }

    @Test("同一个文件再次扫描时沿用 ID 与首次发现时间")
    func sameFileKeepsIdentity() throws {
        let directory = try TestDirectory(name: "scan-keep-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let grant = UUID()
        let scanner = DirectoryScanner()
        let first = try scanner.scan(root: directory.root, grantID: grant, existing: [],
                                     options: options(), isCancelled: { false })
        let second = try scanner.scan(root: directory.root, grantID: grant, existing: first.records,
                                      options: options(), isCancelled: { false })
        #expect(second.records.first?.id == first.records.first?.id)
        #expect(second.records.first?.firstSeenAt == first.records.first?.firstSeenAt)
    }

    @Test("早就没变化的文件不会被逐个等待（以前每个文件固定等 350ms）")
    func oldFilesAreNotDelayedByTheStabilityCheck() throws {
        let directory = try TestDirectory(name: "scan-fast-\(UUID().uuidString)")
        defer { directory.cleanup() }
        for index in 0..<40 { try directory.writeFile("f\(index).pdf", daysAgo: 30) }

        let started = Date()
        let output = try DirectoryScanner().scan(
            root: directory.root, grantID: UUID(), existing: [],
            options: ScanOptions.defaultOptions(), isCancelled: { false }
        )
        let elapsed = Date().timeIntervalSince(started)

        #expect(output.records.count == 40)
        // 旧行为约 14 秒（40 × 350ms）。预算放宽到旧行为的一半以内：慢机器不会误报，退化到逐个等待仍会失败。
        #expect(elapsed < 7, "扫描 40 个旧文件用了 \(elapsed) 秒")
    }

    @Test("刚刚修改过的文件仍然会做两次观察")
    func recentlyModifiedFilesAreStillObserved() throws {
        let directory = try TestDirectory(name: "scan-recent-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("new.pdf", daysAgo: 0)   // 修改时间就是现在

        let started = Date()
        _ = try DirectoryScanner().scan(
            root: directory.root, grantID: UUID(), existing: [],
            options: ScanOptions(stabilityInterval: .milliseconds(300), detectTemporaryDownloads: true),
            isCancelled: { false }
        )
        #expect(Date().timeIntervalSince(started) >= 0.28)
    }
}

// MARK: - 执行器

@Suite("执行器：同名与时间容差")
struct ExecutorHardeningTests {
    private func plan(
        grant: DirectoryGrant, version: FileVersion, policy: CollisionPolicy, origin: PlanOrigin = .manual
    ) -> OperationPlan {
        let item = OperationItem(fileID: UUID(), sourceRelativePath: "a.pdf",
                                 targetRelativePath: "文档/a.pdf", expectedVersion: version)
        return OperationPlan(grantID: grant.id, action: .archive, targetCategoryID: "documents",
                             items: [item], status: .confirmed, createdAt: Date(), confirmedAt: Date(),
                             origin: origin, collisionPolicy: policy)
    }

    private func seed(_ directory: TestDirectory) throws {
        try directory.writeFile("a.pdf", contents: "new", daysAgo: 30)
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        try "existing".write(to: directory.url("文档/a.pdf"), atomically: true, encoding: .utf8)
        try "existing2".write(to: directory.url("文档/a (2).pdf"), atomically: true, encoding: .utf8)
    }

    @Test("自动整理遇到同名：加后缀归位，已有文件一份都不覆盖")
    func appendSuffixNeverOverwrites() async throws {
        let directory = try TestDirectory(name: "exec-suffix-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try seed(directory)
        let grant = makeGrant(for: directory)
        let repo = InMemoryRepository()
        let executor = OperationExecutor(repository: repo, access: TemporaryDirectoryAccess())
        let version = try FileInspection.version(at: directory.url("a.pdf"))

        let outcome = try await executor.execute(
            plan: plan(grant: grant, version: version, policy: .appendSuffix, origin: .autoSort), grant: grant
        )

        #expect(outcome.plan.succeededCount == 1)
        #expect(directory.contents(of: "文档/a (3).pdf") == "new")   // (2) 已被占用，顺延到 (3)
        #expect(directory.contents(of: "文档/a.pdf") == "existing")
        #expect(directory.contents(of: "文档/a (2).pdf") == "existing2")
        #expect(!directory.exists("a.pdf"))
        // 记录里的实际去向是加了后缀的路径，恢复才找得到；并且标明是自动整理。
        let record = try #require(await repo.snapshot().records.first)
        #expect(record.resultingRelativePath == "文档/a (3).pdf")
        #expect(record.origin == .autoSort)
    }

    @Test("手动整理遇到同名仍然跳过")
    func skipPolicyStillSkips() async throws {
        let directory = try TestDirectory(name: "exec-skip-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try seed(directory)
        let grant = makeGrant(for: directory)
        let executor = OperationExecutor(repository: InMemoryRepository(), access: TemporaryDirectoryAccess())
        let version = try FileInspection.version(at: directory.url("a.pdf"))

        let outcome = try await executor.execute(plan: plan(grant: grant, version: version, policy: .skip), grant: grant)

        #expect(outcome.plan.skippedCount == 1)
        #expect(directory.exists("a.pdf"))
        #expect(directory.contents(of: "文档/a.pdf") == "existing")
    }

    @Test("计划里的修改时间有 1 毫秒内的误差时仍能执行（兼容旧状态文件）")
    func millisecondToleranceInValidation() async throws {
        let directory = try TestDirectory(name: "exec-tol-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let grant = makeGrant(for: directory)
        let executor = OperationExecutor(repository: InMemoryRepository(), access: TemporaryDirectoryAccess())
        var version = try FileInspection.version(at: directory.url("a.pdf"))
        version.modifiedAt = version.modifiedAt.addingTimeInterval(0.0004)

        let outcome = try await executor.execute(plan: plan(grant: grant, version: version, policy: .skip), grant: grant)
        #expect(outcome.plan.succeededCount == 1)
    }

    @Test("真正变化了的文件（超过容差）仍然会被拒绝")
    func realChangesAreStillRejected() async throws {
        let directory = try TestDirectory(name: "exec-changed-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let grant = makeGrant(for: directory)
        let executor = OperationExecutor(repository: InMemoryRepository(), access: TemporaryDirectoryAccess())
        var version = try FileInspection.version(at: directory.url("a.pdf"))
        version.modifiedAt = version.modifiedAt.addingTimeInterval(5)

        let outcome = try await executor.execute(plan: plan(grant: grant, version: version, policy: .skip), grant: grant)
        #expect(outcome.plan.items.first?.issue == .sourceChanged)
        #expect(directory.exists("a.pdf"))
    }
}

// MARK: - 应用模型

@MainActor
@Suite("应用模型：同意、重复下载、恢复与调度")
struct AppModelHardeningTests {
    private func settings(enabled: Bool, decided: Bool = true, delay: Int = 60, consentPath: String? = nil) -> AppSettings {
        var value = AppSettings.default
        value.autoSortEnabled = enabled
        value.autoSortDecided = decided
        value.autoSortDelayMinutes = delay
        value.autoSortConsentPath = consentPath
        return value
    }

    private func makeModel(
        settings: AppSettings,
        clock: any DateProviding = SystemDateProvider(),
        watcher: ManualDirectoryWatcher = ManualDirectoryWatcher(),
        repository: InMemoryRepository = InMemoryRepository(),
        storageIssue: String? = nil,
        archiveReader: FiledArchiveReader? = nil,
        scanWait: (@Sendable (Duration) -> Void)? = nil,
        ownArchiveRefreshWait: (@Sendable (Duration) async throws -> Void)? = nil,
        watchScanMinInterval: Duration = .seconds(10),
        watchScanWait: (@Sendable (Duration) async throws -> Void)? = nil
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
            clock: clock,
            storageIssue: storageIssue,
            automaticallyBootstrap: false,
            archiveReader: archiveReader,
            scanWait: scanWait,
            ownArchiveRefreshWait: ownArchiveRefreshWait,
            watchScanMinInterval: watchScanMinInterval,
            watchScanWait: watchScanWait
        )
    }

    @Test("自动整理在用户做出选择之前不会移动任何文件")
    func nothingMovesBeforeTheUserChooses() async throws {
        let directory = try TestDirectory(name: "choice-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)

        #expect(directory.exists("report.pdf"))
        #expect(model.needsAutoSortChoice)

        await model.chooseAutoSort(true)
        await requireIdle(model)

        #expect(directory.exists("文档/report.pdf"))
        #expect(!model.needsAutoSortChoice)
        #expect(model.settings.autoSortEnabled)
    }

    @Test("明确选择「只手动整理」之后不再询问，也不移动文件")
    func choosingManualOnlyIsRemembered() async throws {
        let directory = try TestDirectory(name: "manual-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)
        let model = makeModel(settings: .default)

        await model.authorize(url: directory.root)
        await model.chooseAutoSort(false)
        model.startScan()
        await requireIdle(model)

        #expect(!model.needsAutoSortChoice)
        #expect(directory.exists("report.pdf"))
    }

    @Test("预览如实告诉你：现在会移动什么、什么在等、什么不会动")
    func previewMatchesWhatWillHappen() async throws {
        let directory = try TestDirectory(name: "preview-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        try directory.writeFile("b.pdf", daysAgo: 30)
        try directory.writeFile("recent.png", daysAgo: 0)        // 刚修改：要等
        try directory.writeFile("mystery.qqq999", daysAgo: 30)   // 认不出：不会动
        let model = makeModel(settings: settings(enabled: false, decided: false))

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)

        let preview = await model.computeAutoSortPreview()
        #expect(preview.movableNow[.documents] == 2)
        #expect(preview.movableNowCount == 2)
        #expect(preview.waitingCount == 1)
        #expect(preview.heldBackCount == 1)
        #expect(preview.nextEligibleAt != nil)
        // 预览是只读的。
        #expect(directory.exists("a.pdf") && directory.exists("b.pdf"))
    }

    @Test("自动整理预览的规则判断在后台线程执行")
    func computeAutoSortPreviewEvaluatesOffMainThread() async throws {
        let directory = try TestDirectory(name: "preview-bg-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        final class ThreadRecordingClock: DateProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var recording = false
            private var flags: [Bool] = []
            func startRecording() { lock.withLock { recording = true; flags.removeAll() } }
            var recordedIsMainThread: [Bool] { lock.withLock { flags } }
            var now: Date {
                let isMain = Thread.isMainThread
                lock.withLock { if recording { flags.append(isMain) } }
                return Date()
            }
        }
        let clock = ThreadRecordingClock()
        let model = makeModel(settings: settings(enabled: false, decided: false), clock: clock)

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)

        clock.startRecording()
        let preview = await model.computeAutoSortPreview()
        #expect(preview.movableNowCount == 1)
        let recorded = clock.recordedIsMainThread
        #expect(!recorded.isEmpty)
        #expect(recorded.allSatisfy { !$0 }, "AutoSorter.evaluate 必须在后台线程执行")
    }

    @Test("刷新自动整理预览期间有更新的刷新或移除授权时，丢弃过期结果")
    func refreshAutoSortPreviewDiscardsStaleResult() async throws {
        let directory = try TestDirectory(name: "preview-stale-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)

        let gate = CoalesceWindow()
        final class CallFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var remaining = 0
            func blockNext(_ count: Int = 1) { lock.withLock { remaining = count } }
            func shouldBlock() -> Bool {
                lock.withLock {
                    guard remaining > 0 else { return false }
                    remaining -= 1
                    return true
                }
            }
        }
        let blocker = CallFlag()
        let reader = FiledArchiveReader(
            mediaStems: { _ in
                if blocker.shouldBlock() {
                    let semaphore = DispatchSemaphore(value: 0)
                    Task {
                        await gate.waitForRelease()
                        semaphore.signal()
                    }
                    semaphore.wait()
                }
                return []
            },
            hasMisplacedSensitiveName: { _ in false },
            collect: { _, _ in [] }
        )
        let model = makeModel(settings: settings(enabled: false, decided: false), archiveReader: reader)

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)

        // 情况一：第一次开启前预览卡在 mediaStems 时，新增文件并完成第二次开启前预览，释放第一次后不得覆盖新结果。
        // （例行刷新现在不会顶掉进行中的开启前预览，改由第二次开启前预览接替。）
        blocker.blockNext(1)
        let staleTask = Task { await model.refreshAutoSortPreview(forEnableDecision: true) }
        try await awaitCondition("第一次预览进入等待") { gate.waiterCount == 1 }

        try directory.writeFile("b.pdf", daysAgo: 30)
        model.startScan()
        await requireIdle(model)
        await model.refreshAutoSortPreview(forEnableDecision: true)
        #expect(model.autoSortPreview.movableNowCount == 2)

        gate.release()
        await staleTask.value
        #expect(model.autoSortPreview.movableNowCount == 2, "过期的预览结果不能覆盖新结果")

        // 情况二：预览进行中移除授权，释放后不能把旧目录的预览写回来。
        blocker.blockNext(1)
        let revokedTask = Task { await model.refreshAutoSortPreview(forEnableDecision: true) }
        try await awaitCondition("第二次阻塞预览进入等待") { gate.waiterCount == 2 }

        await model.removeGrant()
        #expect(model.autoSortPreview == .empty)
        gate.release()
        await revokedTask.value
        #expect(model.autoSortPreview == .empty, "移除授权后的过期预览不能写回")
    }

    @Test("开启自动整理前的预览计算期间，例行刷新不能顶掉它，换目录或移除授权仍会作废")
    func enableDecisionPreviewSurvivesRoutineRefresh() async throws {
        let dirA = try TestDirectory(name: "preview-enable-a-\(UUID().uuidString)")
        let dirB = try TestDirectory(name: "preview-enable-b-\(UUID().uuidString)")
        defer {
            dirA.cleanup()
            dirB.cleanup()
        }
        try FileManager.default.createDirectory(at: dirA.url("文档"), withIntermediateDirectories: true)
        try dirA.writeFile("文档/firefox-passwords-temporary.csv", contents: "url,username,password", daysAgo: 30)

        let gate = CoalesceWindow()
        final class BlockFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var remaining = 0
            func blockNext(_ count: Int = 1) { lock.withLock { remaining = count } }
            func shouldBlock() -> Bool {
                lock.withLock {
                    guard remaining > 0 else { return false }
                    remaining -= 1
                    return true
                }
            }
        }
        let blocker = BlockFlag()
        let live = FiledArchiveReader.live()
        let reader = FiledArchiveReader(
            mediaStems: live.mediaStems,
            hasMisplacedSensitiveName: live.hasMisplacedSensitiveName,
            collect: { root, records in
                if blocker.shouldBlock() {
                    let semaphore = DispatchSemaphore(value: 0)
                    Task {
                        await gate.waitForRelease()
                        semaphore.signal()
                    }
                    semaphore.wait()
                }
                return live.collect(root, records)
            }
        )
        let model = makeModel(settings: settings(enabled: false, decided: false), archiveReader: reader)
        await model.authorize(url: dirA.root)
        model.startScan()
        await requireIdle(model)

        // 开启前预览卡在分类目录枚举期间，触发例行刷新：例行刷新直接跳过，不增加代次、不丢掉 reclassifiedCount。
        blocker.blockNext(1)
        let enableTask = Task { await model.prepareAutoSortPreview() }
        try await awaitCondition("开启前预览进入 collect 等待") { gate.waiterCount == 1 }

        await model.refreshAutoSortPreview()
        gate.release()
        let readiness = await enableTask.value
        #expect(readiness == .ready)
        #expect(model.autoSortPreview.reclassifiedCount == 1, "例行刷新不能顶掉开启前预览的待纠正数量")

        // 计算期间切换目录：旧目录的开启前预览必须作废。
        blocker.blockNext(1)
        let switchedTask = Task { await model.refreshAutoSortPreview(forEnableDecision: true) }
        try await awaitCondition("换目录前的开启前预览进入等待") { gate.waiterCount == 2 }
        await model.authorize(url: dirB.root)
        #expect(model.autoSortPreview == .empty)
        gate.release()
        await switchedTask.value
        #expect(model.autoSortPreview == .empty, "换目录后的旧开启前预览不能写回")

        // 计算期间移除授权：同样必须作废。
        blocker.blockNext(1)
        let removedTask = Task { await model.refreshAutoSortPreview(forEnableDecision: true) }
        try await awaitCondition("移除授权前的开启前预览进入等待") { gate.waiterCount == 3 }
        await model.removeGrant()
        #expect(model.autoSortPreview == .empty)
        gate.release()
        await removedTask.value
        #expect(model.autoSortPreview == .empty, "移除授权后的旧开启前预览不能写回")
    }

    @Test("整理走之后再下载同名文件：加后缀归位，两份都在（以前永远卡在顶层）")
    func reDownloadedFileIsSorted() async throws {
        let directory = try TestDirectory(name: "redownload-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", contents: "first", daysAgo: 30)
        let model = makeModel(settings: settings(enabled: true, consentPath: directory.root.path))

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)
        #expect(directory.contents(of: "文档/a.pdf") == "first")

        // 浏览器会直接沿用原名，因为原文件已经被移走。
        try directory.writeFile("a.pdf", contents: "second", daysAgo: 30)
        model.startScan()
        await requireIdle(model)

        #expect(!directory.exists("a.pdf"))
        #expect(directory.contents(of: "文档/a.pdf") == "first")
        #expect(directory.contents(of: "文档/a (2).pdf") == "second")
    }

    @Test("你把文件从分类文件夹拿回来，它就不会再被自动整理")
    func fileMovedBackByTheUserIsLeftAlone() async throws {
        let directory = try TestDirectory(name: "moveback-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", contents: "mine", daysAgo: 30)
        let model = makeModel(settings: settings(enabled: true, consentPath: directory.root.path))

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)
        #expect(directory.exists("文档/a.pdf"))

        try FileManager.default.moveItem(at: directory.url("文档/a.pdf"), to: directory.url("a.pdf"))
        model.startScan()
        await requireIdle(model)
        model.startScan()
        await requireIdle(model)

        #expect(directory.contents(of: "a.pdf") == "mine")
        #expect(!directory.exists("文档/a.pdf"))
        let item = model.reviewItems.first { $0.file.relativePath == "a.pdf" }
        #expect(item?.suppression == nil)
        #expect(item?.isNoAutoSort == true)
    }

    @Test("在记录里恢复的文件，不会过一会儿又被自动整理搬走")
    func restoredFileStaysPut() async throws {
        let directory = try TestDirectory(name: "restore-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", contents: "mine", daysAgo: 30)
        let model = makeModel(settings: settings(enabled: true, consentPath: directory.root.path))

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)
        #expect(directory.exists("文档/a.pdf"))

        let candidate = try #require(model.restoreCandidates.first { $0.availability.isAvailable })
        await model.restore(candidate)
        await requireIdle(model)
        model.startScan()
        await requireIdle(model)

        #expect(directory.contents(of: "a.pdf") == "mine")
        #expect(!directory.exists("文档/a.pdf"))
    }

    @Test("同一目录重新授权：授权 ID 不变，已有的忽略选择不丢")
    func reauthorizingKeepsDecisions() async throws {
        let directory = try TestDirectory(name: "reauth-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("keep-me.pdf", daysAgo: 30)
        let model = makeModel(settings: settings(enabled: false))

        await model.authorize(url: directory.root)
        let firstID = try #require(model.grant?.id)
        model.startScan()
        await requireIdle(model)
        let item = try #require(model.reviewItems.first)
        await model.applyDecision(.ignore, to: item)

        await model.authorize(url: directory.root)
        #expect(model.grant?.id == firstID)
        model.startScan()
        await requireIdle(model)

        #expect(model.reviewItems.first?.suppression == .ignore)
    }

    @Test("换过目录之后重启，回到最近授权的目录而不是第一个")
    func bootstrapPicksTheMostRecentGrant() async throws {
        let older = try TestDirectory(name: "grant-old-\(UUID().uuidString)")
        let newer = try TestDirectory(name: "grant-new-\(UUID().uuidString)")
        defer { older.cleanup(); newer.cleanup() }
        let oldGrant = DirectoryGrant(bookmark: Data(), displayPath: older.root.path,
                                      createdAt: Date(timeIntervalSince1970: 1_000))
        let newGrant = DirectoryGrant(bookmark: Data(), displayPath: newer.root.path,
                                      createdAt: Date(timeIntervalSince1970: 2_000))
        var snapshot = RepositorySnapshot()
        snapshot.grants = [oldGrant, newGrant]   // 旧的排在前面：以前取 first 会选到它
        let model = makeModel(settings: settings(enabled: false), repository: InMemoryRepository(snapshot))

        await model.bootstrap()
        await requireIdle(model)

        #expect(model.grant?.id == newGrant.id)
    }

    @Test("存储不可用时，自动整理同样不动文件")
    func storageIssueBlocksAutoSort() async throws {
        let directory = try TestDirectory(name: "storage-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)
        let model = makeModel(settings: settings(enabled: true, consentPath: directory.root.path), storageIssue: "无法保存记录")

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)

        // 以前只有手动整理检查这一项，自动整理会在日志只存在于内存的情况下搬文件。
        #expect(directory.exists("report.pdf"))
    }

    @Test("深层子目录里的变动不触发重扫；顶层条目变动才触发")
    func onlyTopLevelEventsTriggerRescans() async throws {
        let directory = try TestDirectory(name: "events-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let watcher = ManualDirectoryWatcher()
        let model = makeModel(settings: settings(enabled: false), watcher: watcher)

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)
        let before = model.scansStarted

        // 解压出来的项目文件夹里的成千上万次写入，与整理无关。
        watcher.emit(WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false,
                                changedPaths: ["project/src/a.swift", "project/build/x.o"]))
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.scansStarted == before)

        watcher.emit(WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["new.pdf"]))
        try await Task.sleep(for: .milliseconds(300))
        await requireIdle(model)
        #expect(model.scansStarted == before + 1)
    }

    @Test("Finder 的 .DS_Store 与 Office 的「~$」锁文件不触发扫描")
    func hiddenAndLockFilesDoNotTriggerScans() async throws {
        let directory = try TestDirectory(name: "hidden-events-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let model = makeModel(settings: settings(enabled: false))

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)
        let before = model.scansStarted

        // 扫描器本来就把这些当隐藏项丢掉：扫了也不可能发现任何东西。
        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: [".DS_Store"])
        )
        #expect(model.scansStarted == before)

        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false,
                       changedPaths: ["~$Deck.pptx", ".localized"])
        )
        await requireIdle(model)
        #expect(model.scansStarted == before)

        // 反向核对：真的新增了一个看得见的文件，照样触发扫描。
        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["b.pdf"])
        )
        await requireIdle(model)
        #expect(model.scansStarted == before + 1)
    }

    @Test("目录没变时的扫描不再重写状态文件")
    func unchangedScanDoesNotRewriteState() async throws {
        let directory = try TestDirectory(name: "noop-scan-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        try directory.writeFile("b.png", daysAgo: 30)
        let repository = InMemoryRepository()
        let model = makeModel(settings: settings(enabled: false), repository: repository)

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)
        #expect(model.reviewItems.count == 2)

        // 第二次扫描：文件一个没变，记录、建议、决策都不该重新落盘。
        // 以前每次扫描（回到前台、唤醒、每 30 分钟、每个目录事件）都整份重写两次。
        let before = repository.writeCount
        model.startScan()
        await requireIdle(model)
        #expect(repository.writeCount == before, "目录没变，扫描却写了 \(repository.writeCount - before) 次状态文件")
        #expect(model.reviewItems.count == 2)

        // 新增文件后照常写入。
        try directory.writeFile("c.pdf", daysAgo: 30)
        model.startScan()
        await requireIdle(model)
        #expect(repository.writeCount > before)
        #expect(model.reviewItems.count == 3)
    }

    @Test("归档目录里连续写入时，界面刷新合并成一次，不每批都完整重算")
    func ownArchiveEventsAreCoalesced() async throws {
        let directory = try TestDirectory(name: "coalesce-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        // 合并窗口用闸门控制：事件都在窗口里到达，窗口结束才刷一次。
        let window = CoalesceWindow()
        let repository = InMemoryRepository()
        let model = makeModel(
            settings: settings(enabled: false),
            repository: repository,
            ownArchiveRefreshWait: { _ in await window.waitForRelease() }
        )

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)
        #expect(model.preferenceRules.isEmpty)

        // 刷新会重读仓储：先放一条偏好规则进去，用它来观察「刷过了」。
        try await repository.savePreferenceRule(PreferenceRule(
            condition: .fileExtension("pdf"),
            targetCategoryID: FileKind.documents.categoryID,
            createdAt: Date()
        ))

        // 构建／同步时 FSEvents 每秒送来一批，全部落在归档目录里。
        let event = WatchEvent(requiresFullRescan: false, isOwnArchiveChange: true, changedPaths: ["文档/a.pdf"])
        for _ in 0..<5 { await model.handleWatchEvent(event) }
        // 窗口还没结束：只排了一轮，界面也还没刷新。
        try await awaitCondition("合并窗口进入等待") { window.waiterCount == 1 }
        #expect(model.preferenceRules.isEmpty)

        // 窗口结束：五批事件只换来一次刷新。
        window.release()
        try await awaitCondition("合并后的刷新发生") { await model.preferenceRules.isEmpty == false }
        // 五批事件只排了一轮窗口，没有各刷各的。
        #expect(window.waiterCount == 1)

        // 窗口过去之后的新事件照常排下一轮，不会被永久吞掉。
        await model.handleWatchEvent(event)
        try await awaitCondition("下一轮窗口进入等待") { window.waiterCount == 2 }
        // 先放行再停：合并任务挂在闸门上，直接取消会让它一直等下去。
        window.release()
        model.stopMaintenanceForProbe()
    }

    @Test("顶层事件跳过下载临时文件但保留 aria2，连续事件按最小间隔合并成一次补扫")
    func topLevelEventFiltersTempDownloadsAndCoalescesScans() async throws {
        let directory = try TestDirectory(name: "watch-coalesce-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let window = CoalesceWindow()
        let model = makeModel(
            settings: settings(enabled: false),
            watchScanMinInterval: .seconds(60),
            watchScanWait: { _ in await window.waitForRelease() }
        )

        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)
        let before = model.scansStarted

        // 下载过程中的临时文件不触发扫描，也不排补扫。
        let ignored = ["movie.mp4.part", "file.crdownload", "pkg.download", "video.mp4.part-Frag12", "video.mp4.ytdl"]
        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ignored)
        )
        #expect(model.scansStarted == before)
        #expect(window.waiterCount == 0)

        // aria2 控制文件不能跳过：第一次事件立即扫描。
        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["archive.zip.aria2"])
        )
        #expect(model.scansStarted == before + 1)
        await requireIdle(model)

        // 冷却窗口内连续 5 次事件：合并成窗口末尾的一次补扫。
        let storm = WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["run.log"])
        for _ in 0..<5 { await model.handleWatchEvent(storm) }
        #expect(model.scansStarted == before + 1, "冷却窗口内不应立刻连续全量扫描")
        try await awaitCondition("顶层事件合并窗口进入等待") { window.waiterCount == 1 }

        window.release()
        try await awaitCondition("合并后的补扫开始") { await model.scansStarted == before + 2 }
        await requireIdle(model)
        model.stopMaintenanceForProbe()
    }

    @Test("扫描进行中到达的顶层事件若还在冷却窗口内，只排一次窗口末尾补扫")
    func watchEventDuringScanInsideCooldownDefersToTrailingScan() async throws {
        let directory = try TestDirectory(name: "watch-during-scan-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let scanGate = CoalesceWindow()
        final class ScanHoldFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var hold = false
            func arm() { lock.withLock { hold = true } }
            func take() -> Bool { lock.withLock { let v = hold; hold = false; return v } }
        }
        let holdNext = ScanHoldFlag()
        let window = CoalesceWindow()
        let model = makeModel(
            settings: settings(enabled: false),
            scanWait: { _ in
                if holdNext.take() {
                    let semaphore = DispatchSemaphore(value: 0)
                    Task {
                        await scanGate.waitForRelease()
                        semaphore.signal()
                    }
                    semaphore.wait()
                }
            },
            watchScanMinInterval: .seconds(60),
            watchScanWait: { _ in await window.waitForRelease() }
        )

        await model.authorize(url: directory.root)
        let before = model.scansStarted
        holdNext.arm()
        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["a.pdf"])
        )
        #expect(model.scansStarted == before + 1)
        try await awaitCondition("扫描卡在稳定性等待") { scanGate.waiterCount == 1 }

        // 冷却窗口内、扫描进行中再到的事件：不能置位立即重扫，而是排到窗口末尾。
        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["b.pdf"])
        )
        scanGate.release()
        await requireIdle(model)
        #expect(model.scansStarted == before + 1, "冷却窗口内扫描结束后不应立刻再扫一遍")
        try await awaitCondition("补扫等待冷却窗口结束") { window.waiterCount == 1 }

        window.release()
        try await awaitCondition("冷却结束后的补扫启动") { await model.scansStarted == before + 2 }
        await requireIdle(model)
        model.stopMaintenanceForProbe()
    }

    @Test("暂停会取消待执行的顶层事件补扫")
    func pauseCancelsPendingWatchScan() async throws {
        let directory = try TestDirectory(name: "watch-pause-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 30)
        let window = CoalesceWindow()
        let model = makeModel(
            settings: settings(enabled: false),
            watchScanMinInterval: .seconds(60),
            watchScanWait: { _ in await window.waitForRelease() }
        )

        await model.authorize(url: directory.root)
        let before = model.scansStarted
        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["a.pdf"])
        )
        await requireIdle(model)
        #expect(model.scansStarted == before + 1)

        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["b.pdf"])
        )
        try await awaitCondition("补扫任务进入等待") { window.waiterCount == 1 }

        await model.setPaused(true)
        window.release()
        await Task.yield()
        await Task.yield()
        #expect(model.scansStarted == before + 1, "暂停取消后的补扫任务不应再启动扫描")
    }

    @Test("文件到点后会自动重新检查并整理，不用等下一个文件事件")
    func scheduledScanFiresWhenAFileBecomesDue() async throws {
        let directory = try TestDirectory(name: "schedule-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("late.pdf", daysAgo: 0)
        // 5 分钟前修改；等待 10 分钟 → 5 分钟后到点。
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: directory.url("late.pdf").path
        )
        let clock = MutableDateProvider(Date())
        let model = makeModel(settings: settings(enabled: true, delay: 10, consentPath: directory.root.path), clock: clock)

        await model.authorize(url: directory.root)
        await model.bootstrap()
        await requireIdle(model)
        #expect(directory.exists("late.pdf"))
        #expect(model.autoSortPreview.waitingCount == 1)

        // 还没到点（也没到 30 分钟的兜底补扫）：不应该扫描。
        let before = model.scansStarted
        model.runScheduledScanIfNeeded()
        clock.advance(by: 120)
        model.runScheduledScanIfNeeded()
        #expect(model.scansStarted == before)

        // 到点：自动重扫并整理。以前没有任何东西会在这一刻去检查。
        clock.advance(by: 240)
        model.runScheduledScanIfNeeded()
        await requireIdle(model)
        #expect(model.scansStarted == before + 1)
        #expect(directory.exists("文档/late.pdf"))
    }

    @Test("首次扫描被取消后 30 分钟内定时检查和回到前台不再自启扫描；满 30 分钟、手动重扫或换目录后恢复")
    func cancelledFirstScanDoesNotRestartItselfWithinCooldown() async throws {
        let dirA = try TestDirectory(name: "cancel-a-\(UUID().uuidString)")
        let dirB = try TestDirectory(name: "cancel-b-\(UUID().uuidString)")
        defer { dirA.cleanup(); dirB.cleanup() }
        try dirA.writeFile("a.pdf", daysAgo: 1)
        try dirB.writeFile("b.pdf", daysAgo: 1)

        final class ScanHoldFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var hold = false
            func arm() { lock.withLock { hold = true } }
            func take() -> Bool { lock.withLock { let value = hold; hold = false; return value } }
        }
        let holdNext = ScanHoldFlag()
        let scanGate = CoalesceWindow()
        let clock = MutableDateProvider(Date())
        let model = makeModel(
            settings: settings(enabled: false),
            clock: clock,
            scanWait: { _ in
                if holdNext.take() {
                    let semaphore = DispatchSemaphore(value: 0)
                    Task {
                        await scanGate.waitForRelease()
                        semaphore.signal()
                    }
                    semaphore.wait()
                }
            }
        )

        // 先 bootstrap（此时还没有授权，不会提前扫完），再授权并立刻发起首次扫描。
        await model.bootstrap()
        await model.authorize(url: dirA.root)
        // 首次扫描被取消：先停在稳定观察里再点取消。
        holdNext.arm()
        let beforeFirst = model.scansStarted
        model.startScan(userInitiated: true)
        try await awaitCondition("等待扫描进入稳定观察") { scanGate.waiterCount == 1 }
        model.cancelScan()
        scanGate.release()
        await requireIdle(model)
        #expect(model.lastScanIssue == .cancelled)
        #expect(model.lastCompletedScanGrantID == nil)
        #expect(model.scansStarted == beforeFirst + 1)

        // 取消后立刻和 29 分 59 秒后：定时检查与回到前台都不会再自己启动扫描。
        let afterCancel = model.scansStarted
        model.runScheduledScanIfNeeded()
        clock.advance(by: 1_799)
        model.runScheduledScanIfNeeded()
        await model.resumeAfterActivation()
        await requireIdle(model)
        #expect(model.scansStarted == afterCancel)

        // 满 30 分钟（1800 秒）后恢复自动兜底补扫。
        clock.advance(by: 1)
        model.runScheduledScanIfNeeded()
        await requireIdle(model)
        #expect(model.scansStarted == afterCancel + 1)
        #expect(model.lastCompletedScanGrantID == model.grant?.id)

        // 再次取消后，手动重扫不受冷却影响；换目录（performAuthorize）也会清除冷却记录。
        let secondGate = CoalesceWindow()
        let modelForSwitch = makeModel(
            settings: settings(enabled: false),
            clock: clock,
            scanWait: { _ in
                if holdNext.take() {
                    let semaphore = DispatchSemaphore(value: 0)
                    Task {
                        await secondGate.waitForRelease()
                        semaphore.signal()
                    }
                    semaphore.wait()
                }
            }
        )
        await modelForSwitch.bootstrap()
        await modelForSwitch.authorize(url: dirA.root)
        holdNext.arm()
        modelForSwitch.startScan(userInitiated: true)
        try await awaitCondition("等待切换用例扫描进入稳定观察") { secondGate.waiterCount == 1 }
        modelForSwitch.cancelScan()
        secondGate.release()
        await requireIdle(modelForSwitch)
        #expect(modelForSwitch.lastScanIssue == .cancelled)
        #expect(modelForSwitch.lastCompletedScanGrantID == nil)

        let beforeSwitch = modelForSwitch.scansStarted
        await modelForSwitch.authorize(url: dirB.root)
        modelForSwitch.runScheduledScanIfNeeded()
        await requireIdle(modelForSwitch)
        #expect(modelForSwitch.scansStarted == beforeSwitch + 1)
    }

    @Test("取消扫描后冷却期内，取消前已到点的文件不重启扫描，取消后才到点的文件会在定时检查和回到前台时补扫")
    func cancelledScanStillSortsFilesDueAfterCancel() async throws {
        final class ScanHoldFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var hold = false
            func arm() { lock.withLock { hold = true } }
            func take() -> Bool { lock.withLock { let value = hold; hold = false; return value } }
        }

        for wakeTriggered in [false, true] {
            let directory = try TestDirectory(name: "cancel-due-\(wakeTriggered)-\(UUID().uuidString)")
            defer { directory.cleanup() }
            let base = Date()
            try directory.writeFile("early.pdf", daysAgo: 0)
            try directory.writeFile("late.pdf", daysAgo: 0)
            // 等待 10 分钟（600 秒）：early 在 base+100s 到点，late 在 base+300s 到点。
            try FileManager.default.setAttributes(
                [.modificationDate: base.addingTimeInterval(-500)],
                ofItemAtPath: directory.url("early.pdf").path
            )
            try FileManager.default.setAttributes(
                [.modificationDate: base.addingTimeInterval(-300)],
                ofItemAtPath: directory.url("late.pdf").path
            )

            let holdNext = ScanHoldFlag()
            let scanGate = CoalesceWindow()
            let clock = MutableDateProvider(base)
            let model = makeModel(
                settings: settings(enabled: true, delay: 10, consentPath: directory.root.path),
                clock: clock,
                scanWait: { _ in
                    if holdNext.take() {
                        let semaphore = DispatchSemaphore(value: 0)
                        Task {
                            await scanGate.waitForRelease()
                            semaphore.signal()
                        }
                        semaphore.wait()
                    }
                }
            )

            await model.authorize(url: directory.root)
            await model.bootstrap()
            await requireIdle(model)
            #expect(model.autoSortPreview.waitingCount == 2)
            #expect(directory.exists("early.pdf"))
            #expect(directory.exists("late.pdf"))

            // 推进到 early 到点之后、late 到点之前，再发起并取消一轮扫描。
            // 此时 nextEligibleAt 落在取消前（early），late 的 eta 落在取消后。
            // 放一个刚修改、还没建档的 fresh.pdf（mtime 取模拟时钟），确保本轮扫描进入稳定观察；
            // 它的 eta 至少在 base+750s，晚于测试结束时刻（base+310s）。
            clock.advance(by: 150)
            try directory.writeFile("fresh.pdf", daysAgo: 0)
            try FileManager.default.setAttributes(
                [.modificationDate: clock.now],
                ofItemAtPath: directory.url("fresh.pdf").path
            )
            holdNext.arm()
            model.startScan(userInitiated: true)
            try await awaitCondition("等待扫描进入稳定观察") { scanGate.waiterCount == 1 }
            model.cancelScan()
            scanGate.release()
            await requireIdle(model)
            #expect(model.lastScanIssue == .cancelled)

            // 取消后立刻检查：early 的 eta 早于取消时刻，不应触发重扫；late 还没到点。
            let afterCancel = model.scansStarted
            if wakeTriggered {
                await model.resumeAfterActivation()
            } else {
                model.runScheduledScanIfNeeded()
            }
            await requireIdle(model)
            #expect(model.scansStarted == afterCancel)

            // 推进到 late 的 eta 之后（仍在 30 分钟冷却期内）：只触发一次新扫描并整理到位。
            clock.advance(by: 160)
            if wakeTriggered {
                await model.resumeAfterActivation()
            } else {
                model.runScheduledScanIfNeeded()
            }
            await requireIdle(model)
            #expect(model.scansStarted == afterCancel + 1)
            #expect(directory.exists("文档/late.pdf"))
            #expect(directory.exists("文档/early.pdf"))
            #expect(directory.exists("fresh.pdf"))
        }
    }

    @Test("取消扫描时若期间收到顶层目录事件，不立即重扫而是延后几分钟补扫")
    func cancelledScanDefersPendingWatchRescan() async throws {
        let directory = try TestDirectory(name: "cancel-watch-defer-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", daysAgo: 1)

        final class ScanHoldFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var hold = false
            func arm() { lock.withLock { hold = true } }
            func take() -> Bool { lock.withLock { let value = hold; hold = false; return value } }
        }
        final class RecordedDelays: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Duration] = []
            func append(_ delay: Duration) { lock.withLock { values.append(delay) } }
            var all: [Duration] { lock.withLock { values } }
        }

        let holdNext = ScanHoldFlag()
        let scanGate = CoalesceWindow()
        let watchWindow = CoalesceWindow()
        let delays = RecordedDelays()
        let model = makeModel(
            settings: settings(enabled: false),
            scanWait: { _ in
                if holdNext.take() {
                    let semaphore = DispatchSemaphore(value: 0)
                    Task {
                        await scanGate.waitForRelease()
                        semaphore.signal()
                    }
                    semaphore.wait()
                }
            },
            watchScanWait: { delay in
                delays.append(delay)
                await watchWindow.waitForRelease()
            }
        )

        await model.bootstrap()
        await model.authorize(url: directory.root)

        // 用手动扫描开局（不占用事件冷却时间），确保扫描期间到来的顶层事件会置位 watchRescanPending。
        holdNext.arm()
        let beforeScan = model.scansStarted
        model.startScan(userInitiated: true)
        try await awaitCondition("等待扫描进入稳定观察") { scanGate.waiterCount == 1 }
        #expect(model.scansStarted == beforeScan + 1)

        try directory.writeFile("arrived.pdf", daysAgo: 1)
        await model.handleWatchEvent(
            WatchEvent(requiresFullRescan: false, isOwnArchiveChange: false, changedPaths: ["arrived.pdf"])
        )

        model.cancelScan()
        scanGate.release()
        await requireIdle(model)

        // 取消后不应立刻兑现补扫，而是排到几分钟后。
        #expect(model.scansStarted == beforeScan + 1)
        try await awaitCondition("等待延后补扫排入调度") { watchWindow.waiterCount == 1 }
        #expect(delays.all == [.seconds(180)])

        watchWindow.release()
        try await awaitCondition("等待延后补扫启动") { await model.scansStarted == beforeScan + 2 }
        await requireIdle(model)
        #expect(model.reviewItems.contains { $0.file.relativePath == "arrived.pdf" })
        model.stopMaintenanceForProbe()
    }
}

/// 归档目录事件的合并窗口：窗口内的连续事件只换来一次刷新。
/// 用闸门而不是固定等待，测试能确定性地控制窗口何时结束。
private final class CoalesceWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var entered = 0

    var waiterCount: Int {
        lock.withLock { entered }
    }

    /// 一直挂着，直到 `release()` 放行当前这一轮。
    func waitForRelease() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                entered += 1
                continuations.append(continuation)
            }
        }
    }

    func release() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            let all = continuations
            continuations.removeAll()
            return all
        }
        for continuation in pending { continuation.resume() }
    }
}

// MARK: - 大目录与长期使用

@Suite("大目录与长期使用")
struct ScaleHardeningTests {
    private func version(_ seed: UInt64) -> FileVersion {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        return FileVersion(identity: FileIdentity(deviceID: 1, fileID: seed), size: 1,
                           modifiedAt: date, statusChangedAt: date)
    }

    @Test("整理窗口的列表合成不是 O(n²)：两万个文件在宽松预算内完成")
    func composeScalesWithFileCount() {
        let grant = UUID()
        let count = 20_000
        var files: [FileRecord] = []
        var suggestions: [Suggestion] = []
        var decisions: [UserDecision] = []
        files.reserveCapacity(count)
        for index in 0..<count {
            let v = version(UInt64(index))
            let file = FileRecord(
                id: UUID(), grantID: grant, relativePath: "f\(index).pdf", displayName: "f\(index).pdf",
                version: v, contentTypeIdentifier: nil, byteCount: 1,
                firstSeenAt: Date(), lastSeenAt: Date(), archivedRelativePath: nil, isPresentAtSource: true
            )
            files.append(file)
            suggestions.append(Suggestion(fileID: file.id, fileVersion: v, kind: .needsReview, source: .rule,
                                          rationale: "x", createdAt: Date()))
            if index % 40 == 0 {
                decisions.append(UserDecision(fileID: file.id, fileVersion: v, kind: .ignore,
                                              expiresAt: nil, createdAt: Date()))
            }
        }

        let started = Date()
        let items = ReviewComposer().compose(files: files, suggestions: suggestions, decisions: decisions, grantID: grant)
        let elapsed = Date().timeIntervalSince(started)

        #expect(items.count == count)
        #expect(items.filter { $0.suppression == .ignore }.count == count / 40)
        // 旧实现对每个文件线性扫描全部建议与决策：两万个文件要几十亿次比较（数十秒以上）。
        // 预算给到线性实现（毫秒级）的几百倍：忙碌的机器不会误报，只拦住二次方退化。
        #expect(elapsed < 8.0, "合成 \(count) 个文件用了 \(elapsed) 秒")
    }

    private final class CountingAccess: DirectoryAccessing, @unchecked Sendable {
        private let lock = NSLock()
        private var opened = 0
        let root: URL
        init(root: URL) { self.root = root }
        var openCount: Int { lock.withLock { opened } }
        func beginAccess(grant: DirectoryGrant) throws -> GrantAccess {
            lock.withLock { opened += 1 }
            return GrantAccess(rootURL: root) {}
        }
    }

    @Test("历史记录上千条时，计算可恢复状态只解析一次授权")
    func restoreCandidatesOpenAccessOncePerGrant() async throws {
        let directory = try TestDirectory(name: "restore-scale-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let grant = makeGrant(for: directory)
        var snapshot = RepositorySnapshot()
        snapshot.grants = [grant]
        for index in 0..<300 {
            let v = version(UInt64(index))
            snapshot.records.append(OperationRecord(
                planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: grant.id, action: .archive,
                originalRelativePath: "f\(index).pdf", originalDisplayName: "f\(index).pdf",
                resultingRelativePath: "文档/f\(index).pdf", resultingTrashPath: nil,
                versionBefore: v, versionAfter: v, categoryID: "documents",
                status: .succeeded, issue: nil, recordedAt: Date()
            ))
        }
        let repo = InMemoryRepository(snapshot)
        let access = CountingAccess(root: directory.root)
        let executor = OperationExecutor(repository: repo, access: access)
        let service = RestoreService(repository: repo, access: access, executor: executor)

        let candidates = await service.restoreCandidates()

        #expect(candidates.count == 300)
        // 以前每条记录各解析一次书签：300 条就是 300 次。
        #expect(access.openCount == 1, "授权被解析了 \(access.openCount) 次")
    }

    @Test("仅检查当前授权目录的记录，不打开旧目录")
    func restoreCandidatesCheckOnlyVisibleRecords() async throws {
        let directory = try TestDirectory()
        defer { directory.cleanup() }
        let grant = makeGrant(for: directory)
        let other = DirectoryGrant(bookmark: Data(), displayPath: "/old", createdAt: Date())
        let v = version(1)
        func record(_ grant: DirectoryGrant) -> OperationRecord {
            OperationRecord(
                planID: UUID(), itemID: UUID(), fileID: UUID(), grantID: grant.id, action: .archive,
                originalRelativePath: "a.pdf", originalDisplayName: "a.pdf",
                resultingRelativePath: "文档/a.pdf", resultingTrashPath: nil,
                versionBefore: v, versionAfter: v, categoryID: "documents",
                status: .succeeded, issue: nil, recordedAt: Date()
            )
        }
        let current = record(grant)
        var snapshot = RepositorySnapshot()
        snapshot.grants = [grant, other]
        snapshot.records = [current, record(other)]
        let repo = InMemoryRepository(snapshot)
        let access = CountingAccess(root: directory.root)
        let executor = OperationExecutor(repository: repo, access: access)
        let service = RestoreService(repository: repo, access: access, executor: executor)

        let candidates = await service.restoreCandidates(for: [current], grants: [grant])
        #expect(candidates.map(\.id) == [current.id])
        #expect(access.openCount == 1)
    }

    @Test("清理只删早已结束、且没有待核对条目的计划，历史记录一条不动")
    func compactionOnlyDropsOldResolvedPlans() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-60 * 86_400)
        let recent = now.addingTimeInterval(-86_400)
        let v = FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: 1, modifiedAt: old, statusChangedAt: old)
        func item(_ status: ItemStatus) -> OperationItem {
            OperationItem(fileID: UUID(), sourceRelativePath: "a.pdf", targetRelativePath: "文档/a.pdf",
                          expectedVersion: v, status: status)
        }
        func plan(_ status: PlanStatus, finished: Date?, items: [OperationItem] = []) -> OperationPlan {
            OperationPlan(grantID: UUID(), action: .archive, targetCategoryID: "documents", items: items,
                          status: status, createdAt: old, confirmedAt: old, finishedAt: finished)
        }
        var snapshot = RepositorySnapshot()
        let keepers = [
            plan(.completed, finished: recent),                        // 最近完成：保留
            plan(.completedWithIssues, finished: old,                  // 有待核对条目：保留（核对提示依赖它）
                 items: [item(.needsReconciliation)]),
            plan(.running, finished: nil),                             // 仍在运行：保留
            // 带问题结束、但每一项都已有结果：删（以前这类计划永不清理，一个锁定的文件
            // 每次扫描都会留下一条，状态文件无限变大）。
        ]
        snapshot.plans = [
            plan(.completed, finished: old),
            plan(.completedWithIssues, finished: old, items: [item(.skipped), item(.failed)]),
        ] + keepers
        snapshot.records = [OperationRecord(
            planID: snapshot.plans[0].id, itemID: UUID(), fileID: UUID(), grantID: UUID(), action: .archive,
            originalRelativePath: "a.pdf", originalDisplayName: "a.pdf", resultingRelativePath: "文档/a.pdf",
            resultingTrashPath: nil, versionBefore: v, versionAfter: v, categoryID: "documents",
            status: .succeeded, issue: nil, recordedAt: old
        )]

        RepositoryRules.compact(&snapshot, now: now)

        #expect(snapshot.plans.count == 3)
        #expect(Set(snapshot.plans.map(\.id)) == Set(keepers.map(\.id)))
        #expect(snapshot.records.count == 1)   // 找回入口读的是记录，不受影响
    }
}

// MARK: - 真实目录监视

@MainActor
@Suite("真实 FSEvents 驱动自动整理")
struct RealWatcherTests {
    private func makeModel(watcher: FSEventsDirectoryWatcher, consentPath: String? = nil) -> AppModel {
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = consentPath
        return AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: UnavailableClassifier(),
            extractor: DocumentTextExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: watcher,
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false
        )
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() { try await Task.sleep(for: .milliseconds(100)) }
    }

    @Test("相对路径转换：/var 与 /private/var 视为同一位置（FSEvents 给的是真实路径）")
    func relativePathToleratesPrivatePrefix() {
        // 以前对不上时会原样返回绝对路径，上层把它当成「深层路径」忽略，文件就不会被整理。
        let root = "/var/folders/xx/T/watch"
        #expect(WatchContext.relativePath(of: "/private/var/folders/xx/T/watch/a.pdf", under: root) == "a.pdf")
        #expect(WatchContext.relativePath(of: "/var/folders/xx/T/watch/a.pdf", under: "/private/var/folders/xx/T/watch") == "a.pdf")
        #expect(WatchContext.relativePath(of: "/private/var/folders/xx/T/watch", under: root) == "")
        #expect(WatchContext.relativePath(of: "/Users/me/Downloads/文档/b.pdf", under: "/Users/me/Downloads") == "文档/b.pdf")
        // 不在授权目录里的路径原样返回，不会被误判成顶层。
        #expect(WatchContext.relativePath(of: "/Users/me/Other/c.pdf", under: "/Users/me/Downloads") == "/Users/me/Other/c.pdf")
    }

    @Test("规范路径与 FSEvents 一致：/var 展开为 /private/var")
    func canonicalPathMatchesFSEvents() {
        let url = FileManager.default.temporaryDirectory
        #expect(FSEventsDirectoryWatcher.canonicalPath(of: url).hasPrefix("/private/var/"))
    }

    @Test("文件落进目录后，只靠目录监视就会被整理（不需要手动扫描）")
    func fileDroppedIntoFolderIsSortedByTheWatcherAlone() async throws {
        let directory = try TestDirectory(name: "realwatch-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let model = makeModel(watcher: FSEventsDirectoryWatcher(latency: 0.2), consentPath: directory.root.path)

        await model.authorize(url: directory.root)
        try await Task.sleep(for: .milliseconds(800))      // 等监视真正建立
        try directory.writeFile("new-report.pdf", daysAgo: 30)
        try directory.writeFile("new-photo.png", daysAgo: 30)

        try await waitUntil(15) { directory.exists("文档/new-report.pdf") && directory.exists("图片/new-photo.png") }
        let diagnostics = "scans=\(model.scansStarted)/\(model.scansCompleted) executing=\(model.isExecuting) "
            + "scanning=\(model.isScanning) lastEvent=\(String(describing: model.lastDirectoryEventAt))"
        model.stopMaintenanceForProbe()

        #expect(directory.exists("文档/new-report.pdf"), "没被整理。\(diagnostics)")
        #expect(directory.exists("图片/new-photo.png"), "没被整理。\(diagnostics)")
    }
}

// MARK: - 连续多轮

extension AppModelHardeningTests {
    @Test("连续多轮整理：同名文件反复出现，内容一个都不丢、不被覆盖，状态不膨胀")
    func manyRoundsLoseNothing() async throws {
        let directory = try TestDirectory(name: "soak-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let repository = InMemoryRepository()
        let model = makeModel(settings: settings(enabled: true, consentPath: directory.root.path), repository: repository)
        await model.authorize(url: directory.root)

        var expected: Set<String> = []
        let rounds = 25
        for round in 0..<rounds {
            // 每轮：两个「反复出现的同名文件」（浏览器在原文件被整理走后会沿用原名）＋两个唯一名称的文件。
            for (name, ext) in [("report", "pdf"), ("setup", "dmg")] {
                let content = "\(name)-round-\(round)"
                try directory.writeFile("\(name).\(ext)", contents: content, daysAgo: 30)
                expected.insert(content)
            }
            for (name, ext) in [("photo", "png"), ("clip", "mp4")] {
                let content = "\(name)-\(round)"
                try directory.writeFile("\(name)-\(round).\(ext)", contents: content, daysAgo: 30)
                expected.insert(content)
            }
            model.startScan()
            await requireIdle(model)
        }

        // 收集整棵目录树里每个普通文件的内容。
        var found: [String] = []
        var topLevelRegularFiles: [String] = []
        // 用 subpathsOfDirectory：enumerator 的迭代器在 Swift 6 的异步上下文里不可用。
        let manager = FileManager.default
        for subpath in try manager.subpathsOfDirectory(atPath: directory.root.path) {
            let url = directory.root.appendingPathComponent(subpath)
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            found.append((try? String(contentsOf: url, encoding: .utf8)) ?? "<unreadable>")
            if !subpath.contains("/") { topLevelRegularFiles.append(subpath) }
        }

        // 数量一致且集合一致 ⇒ 每份内容恰好出现一次：没丢、没被覆盖、没多出来。
        #expect(found.count == expected.count, "找到 \(found.count) 个文件，应为 \(expected.count)")
        #expect(Set(found) == expected)
        // 这些类型都认得出来，整理完顶层不应残留。
        #expect(topLevelRegularFiles.isEmpty, "顶层残留：\(topLevelRegularFiles)")

        // 状态不膨胀：每个被整理的文件恰好一条成功记录；建议只留给还在原位的文件。
        let snapshot = await repository.snapshot()
        #expect(snapshot.records.filter { $0.status == .succeeded }.count == expected.count)
        // 最后一轮刚被整理走的 4 个文件，它们的建议要到下一次扫描才会清掉，所以上界是「一轮的文件数」，
        // 而不是总数。没有清理时这里会是 100。
        #expect(snapshot.suggestions.count <= 4, "建议留了 \(snapshot.suggestions.count) 条")
    }
}

// MARK: - 代码审查发现的问题

@Suite("审查发现：对账、移除授权、恢复竞态")
struct ReviewFindingsTests {
    @Test("崩溃后对账：目标位置上是另一个同名文件时，不能把它认成本次结果")
    func reconcileDoesNotMistakeAnotherFileForTheResult() async throws {
        let directory = try TestDirectory(name: "recon-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try FileManager.default.createDirectory(at: directory.url("文档"), withIntermediateDirectories: true)
        // 原来就在 文档/ 里的另一个文件；而本次的文件已经被改名为 a (2).pdf（但崩溃前没来得及记账）。
        try "old".write(to: directory.url("文档/a.pdf"), atomically: true, encoding: .utf8)
        try directory.writeFile("a.pdf", contents: "mine", daysAgo: 30)
        let mine = try FileInspection.version(at: directory.url("a.pdf"))
        try FileManager.default.moveItem(at: directory.url("a.pdf"), to: directory.url("文档/a (2).pdf"))

        let grant = makeGrant(for: directory)
        let item = OperationItem(fileID: UUID(), sourceRelativePath: "a.pdf",
                                 targetRelativePath: "文档/a.pdf", expectedVersion: mine, status: .executing)
        func plan(_ policy: CollisionPolicy) -> OperationPlan {
            OperationPlan(grantID: grant.id, action: .archive, targetCategoryID: "documents", items: [item],
                          status: .running, createdAt: Date(), confirmedAt: Date(), origin: .autoSort, collisionPolicy: policy)
        }

        // 自动整理（带后缀）：应当找到 a (2).pdf，并记下它的真实位置。
        var snapshot = RepositorySnapshot(); snapshot.grants = [grant]; snapshot.plans = [plan(.appendSuffix)]
        let repo = InMemoryRepository(snapshot)
        _ = await ReconciliationService(repository: repo, access: TemporaryDirectoryAccess()).reconcilePendingWork()
        let record = try #require(await repo.snapshot().records.first)
        #expect(record.resultingRelativePath == "文档/a (2).pdf")

        // 手动整理（不会加后缀）：目标位置上是别的文件，无法确认，必须交给用户而不是补记成功。
        var manual = RepositorySnapshot(); manual.grants = [grant]; manual.plans = [plan(.skip)]
        let repo2 = InMemoryRepository(manual)
        let report = await ReconciliationService(repository: repo2, access: TemporaryDirectoryAccess()).reconcilePendingWork()
        #expect(await repo2.snapshot().records.isEmpty)
        #expect(report.needsAttention == 1)
    }

    @MainActor
    @Test("移除目录授权会清掉所有授权，重启后不会回到旧目录")
    func removingTheGrantDoesNotResurrectAnOlderOne() async throws {
        let older = try TestDirectory(name: "rm-old-\(UUID().uuidString)")
        let newer = try TestDirectory(name: "rm-new-\(UUID().uuidString)")
        defer { older.cleanup(); newer.cleanup() }
        var snapshot = RepositorySnapshot()
        snapshot.grants = [
            DirectoryGrant(bookmark: Data(), displayPath: older.root.path, createdAt: Date(timeIntervalSince1970: 1_000)),
            DirectoryGrant(bookmark: Data(), displayPath: newer.root.path, createdAt: Date(timeIntervalSince1970: 2_000)),
        ]
        let repo = InMemoryRepository(snapshot)
        var settings = AppSettings.default
        settings.autoSortDecided = true
        let model = AppModel(repository: repo, access: TemporaryDirectoryAccess(),
                             settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
                             loginItems: NoopLoginItems(), notifications: SilentNotifications(),
                             automaticallyBootstrap: false)
        await model.bootstrap()
        await requireIdle(model)
        #expect(model.grant != nil)

        await model.removeGrant()

        #expect(model.grant == nil)
        // 授权行保留路径与 ID（同一目录再次添加时沿用），但都作废、清掉书签，启动时不会被选中。
        let grants = await repo.snapshot().grants
        #expect(grants.count == 2)
        #expect(grants.allSatisfy { $0.status == .removed && $0.bookmark.isEmpty })
        let restarted = AppModel(repository: repo, access: TemporaryDirectoryAccess(),
                                 settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
                                 loginItems: NoopLoginItems(), notifications: SilentNotifications(),
                                 automaticallyBootstrap: false)
        await restarted.bootstrap()
        await requireIdle(restarted)
        #expect(restarted.grant == nil)
    }

    @MainActor
    @Test("恢复：重扫启动时忽略决策已经落盘，文件不会被搬回去")
    func restoreSavesTheIgnoreBeforeTheRescan() async throws {
        let directory = try TestDirectory(name: "restore-race-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("a.pdf", contents: "mine", daysAgo: 30)
        var settings = AppSettings.default
        settings.autoSortEnabled = true
        settings.autoSortDecided = true
        settings.autoSortConsentPath = directory.root.path
        let repo = InMemoryRepository()
        let model = AppModel(repository: repo, access: TemporaryDirectoryAccess(),
                             settingsStore: InMemorySettingsStore(settings), watcher: ManualDirectoryWatcher(),
                             loginItems: NoopLoginItems(), notifications: SilentNotifications(),
                             automaticallyBootstrap: false)
        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model)
        let candidate = try #require(model.restoreCandidates.first { $0.availability.isAvailable })

        await model.restore(candidate)
        // 恢复一返回，决策就必须已经在库里（以前是在重扫启动之后才写）。
        let decisions = await repo.snapshot().decisions
        #expect(decisions.contains { $0.kind == .noAutoSort && $0.fileID == candidate.record.fileID })
        await requireIdle(model)
        #expect(directory.exists("a.pdf"))
    }

    @Test("扫描：与上次相比变大了的文件，即使修改时间很旧也要再观察一次")
    func growingFileWithOldModificationTimeIsObserved() throws {
        let directory = try TestDirectory(name: "grow-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("big.bin", contents: "1", daysAgo: 30)
        let grant = UUID()
        let scanner = DirectoryScanner()
        let first = try scanner.scan(root: directory.root, grantID: grant, existing: [],
                                     options: ScanOptions(stabilityInterval: .zero, detectTemporaryDownloads: true),
                                     isCancelled: { false })
        // 拷贝还在继续：文件变大了，但修改时间仍是 30 天前（拷贝工具保留了源文件的时间）。
        try directory.writeFile("big.bin", contents: "12345", daysAgo: 30)
        let started = Date()
        _ = try scanner.scan(root: directory.root, grantID: grant, existing: first.records,
                             options: ScanOptions(stabilityInterval: .milliseconds(250), detectTemporaryDownloads: true),
                             isCancelled: { false })
        #expect(Date().timeIntervalSince(started) >= 0.2, "变化过的文件应当被再观察一次")
    }

    @Test("私钥名的 .key 文件进安全箱；Keynote 演示文稿不动")
    func dotKeyPrivateKeysGoToTheSafeBox() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func decide(_ name: String) -> AutoSortDecision {
            let v = FileVersion(identity: FileIdentity(deviceID: 1, fileID: 1), size: 1,
                                modifiedAt: now.addingTimeInterval(-86_400 * 30), statusChangedAt: now)
            let file = FileRecord(id: UUID(), grantID: UUID(), relativePath: name, displayName: name, version: v,
                                  contentTypeIdentifier: nil, byteCount: 1, firstSeenAt: now.addingTimeInterval(-86_400 * 30),
                                  lastSeenAt: now, archivedRelativePath: nil, isPresentAtSource: true)
            return AutoSorter(clock: MutableDateProvider(now)).evaluate(
                files: [file], decisions: [], preferenceRules: [], autoSortEnabled: true)[0]
        }
        #expect(decide("private_key.key").kind == .safeBox)
        #expect(decide("id_rsa.key").kind == .safeBox)
        #expect(!decide("Quarterly Deck.key").shouldMove)
    }
}

// MARK: - 敏感检测与私钥命名边界（Findings 7, 15）

@Suite("敏感正文与私钥文件名边界")
struct SensitiveContentAndKeyNameHardeningTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeRecord(_ name: String) -> FileRecord {
        let version = FileVersion(
            identity: FileIdentity(deviceID: 1, fileID: UInt64(abs(name.hashValue))),
            size: 64,
            modifiedAt: now.addingTimeInterval(-30 * 86_400),
            statusChangedAt: now
        )
        return FileRecord(
            id: UUID(),
            grantID: UUID(),
            relativePath: name,
            displayName: name,
            version: version,
            contentTypeIdentifier: nil,
            byteCount: 64,
            firstSeenAt: now.addingTimeInterval(-30 * 86_400),
            lastSeenAt: now,
            archivedRelativePath: nil,
            isPresentAtSource: true
        )
    }

    @Test("普通论文与财务笔记中的常见词组不会触发正文敏感拦截", arguments: [
        "task-agnostic",
        "risk-free",
        "multi-task-learning",
        "desk-",
        "disk-usage",
        "bearer bonds",
        "the bearer of this letter",
    ])
    func benignContentPhrasesAreNotSensitive(_ phrase: String) async throws {
        let text = """
        Quarterly Research & Finance Notes
        In section 2 we evaluate \(phrase) representations under standard assumptions.
        Conclusion: no credentials or keys are present in this document.
        """
        let detection = SensitiveContentDetector.detect(fileName: "research-note.md", content: text)
        #expect(!detection.isSensitive, "包含 \(phrase) 的普通文本不应被判为敏感")

        let directory = try TestDirectory(name: "benign-content-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("research-note.md", contents: text, daysAgo: 20)

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        let version = try FileInspection.version(at: directory.url("research-note.md"))
        let record = FileRecord(
            id: UUID(), grantID: grant.id, relativePath: "research-note.md", displayName: "research-note.md",
            version: version, contentTypeIdentifier: nil, byteCount: version.size,
            firstSeenAt: now.addingTimeInterval(-20 * 86_400), lastSeenAt: now,
            archivedRelativePath: nil, isPresentAtSource: true
        )
        let suggestion = Suggestion(
            fileID: record.id, fileVersion: version, kind: .needsReview,
            source: .rule, rationale: "待确认", createdAt: now
        )
        try await repository.applyScanResult(grantID: grant.id, discovered: [record], vanishedFileIDs: [])
        try await repository.saveSuggestions([suggestion])

        let items = ReviewComposer().compose(
            files: [record], suggestions: [suggestion], decisions: [], grantID: grant.id
        )
        let classifier = FakeClassifier()
        classifier.defaultCategory = .research
        let coordinator = ClassificationCoordinator(
            repository: repository,
            classifier: classifier,
            extractor: DocumentTextExtractor(),
            access: TemporaryDirectoryAccess()
        )
        let recorder = OutcomeRecorder()
        _ = await coordinator.analyze(
            candidates: items,
            grant: grant,
            settingsRevision: 0,
            preferenceRevision: 0,
            onResult: { recorder.record($0) },
            isCancelled: { false }
        )
        #expect(classifier.callCount == 1)
        #expect(recorder.successCount == 1)
        #expect(recorder.failures.isEmpty)
    }

    @Test("真实形态的密钥、令牌与私钥头会被正文检测拦截", arguments: [
        "OPENAI_API_KEY=sk-proj-1234567890abcdefghijklmnopqrstuvwxyzABCD1234",
        "Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0",
        "-----BEGIN ENCRYPTED PRIVATE KEY-----\nMIIFDjBABgkqhkiG9w0BBQ0wMzAbBgkqhkiG9w0BBQwwDgQI",
        "PuTTY-User-Key-File-3: ssh-ed25519\nEncryption: none\nComment: imported-openssh-key",
        "aws_access_key = AKIAIOSFODNN7EXAMPLE",
        "client_secret: \"my_super_secret_token_value_987654\"",
        "token = ghp_1234567890abcdefghijklmnopqrstuvwxyz",
        "token = github_pat_11AA22BB33CC44DD55EE66FF77GG",
        "slack = xoxb-1234567890-1234567890-abcdef",
    ])
    func realisticSecretsAreDetectedInContent(_ secretLine: String) async throws {
        let text = "Config dump:\n\(secretLine)\nEnd of file."
        let detection = SensitiveContentDetector.detect(fileName: "notes.txt", content: text)
        #expect(detection.isSensitive, "应当识别出敏感内容：\(secretLine)")

        let directory = try TestDirectory(name: "secret-content-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("notes.txt", contents: text, daysAgo: 20)

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        let version = try FileInspection.version(at: directory.url("notes.txt"))
        let record = FileRecord(
            id: UUID(), grantID: grant.id, relativePath: "notes.txt", displayName: "notes.txt",
            version: version, contentTypeIdentifier: nil, byteCount: version.size,
            firstSeenAt: now.addingTimeInterval(-20 * 86_400), lastSeenAt: now,
            archivedRelativePath: nil, isPresentAtSource: true
        )
        let suggestion = Suggestion(
            fileID: record.id, fileVersion: version, kind: .needsReview,
            source: .rule, rationale: "待确认", createdAt: now
        )
        try await repository.applyScanResult(grantID: grant.id, discovered: [record], vanishedFileIDs: [])
        try await repository.saveSuggestions([suggestion])

        let items = ReviewComposer().compose(
            files: [record], suggestions: [suggestion], decisions: [], grantID: grant.id
        )
        let classifier = FakeClassifier()
        let coordinator = ClassificationCoordinator(
            repository: repository,
            classifier: classifier,
            extractor: DocumentTextExtractor(),
            access: TemporaryDirectoryAccess()
        )
        let recorder = OutcomeRecorder()
        _ = await coordinator.analyze(
            candidates: items,
            grant: grant,
            settingsRevision: 0,
            preferenceRevision: 0,
            onResult: { recorder.record($0) },
            isCancelled: { false }
        )
        #expect(classifier.callCount == 0)
        #expect(recorder.failure(forName: "notes.txt") == .sensitiveContent)
    }

    @Test("带附加词或非常规扩展名的私钥文件名：不归入文档、留在原地，且不送给模型", arguments: [
        "my_private_key.txt",
        "id_rsa_github.txt",
        "ssh-key-backup.txt",
        "server private key.txt",
        "private_key copy.txt",
        "private_key.json",
        "privatekey.asc",
        "private-key.asc",
        "privatekey.p8",
    ])
    func heldPrivateKeyNamesAreNotSortedToDocumentsAndBlockedFromModel(_ name: String) async throws {
        #expect(FileKindClassifier.kind(forFileName: name) != .documents)
        #expect(FileKindClassifier.kind(forFileName: name) == .unsorted)
        #expect(SensitiveContentDetector.shouldBlockModelSubmission(fileName: name))

        let sorter = AutoSorter(clock: MutableDateProvider(now))
        let decision = sorter.evaluate(
            files: [makeRecord(name)],
            decisions: [],
            preferenceRules: [],
            autoSortEnabled: true
        )[0]
        #expect(decision.kind != .documents)
        #expect(decision.kind == .unsorted)
        #expect(!decision.shouldMove)

        let directory = try TestDirectory(name: "keyname-hold-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile(name, contents: "custom key material without standard PEM header", daysAgo: 20)

        let repository = InMemoryRepository()
        let grant = makeGrant(for: directory)
        try await repository.upsertGrant(grant)
        let version = try FileInspection.version(at: directory.url(name))
        let record = FileRecord(
            id: UUID(), grantID: grant.id, relativePath: name, displayName: name,
            version: version, contentTypeIdentifier: nil, byteCount: version.size,
            firstSeenAt: now.addingTimeInterval(-20 * 86_400), lastSeenAt: now,
            archivedRelativePath: nil, isPresentAtSource: true
        )
        let suggestion = Suggestion(
            fileID: record.id, fileVersion: version, kind: .needsReview,
            source: .rule, rationale: "待确认", createdAt: now
        )
        try await repository.applyScanResult(grantID: grant.id, discovered: [record], vanishedFileIDs: [])
        try await repository.saveSuggestions([suggestion])

        let items = ReviewComposer().compose(
            files: [record], suggestions: [suggestion], decisions: [], grantID: grant.id
        )
        let classifier = FakeClassifier()
        let extractor = FakeExtractor()
        extractor.supportedExtensions = ["txt", "md", "pdf", "json", "asc", "p8"]
        let coordinator = ClassificationCoordinator(
            repository: repository,
            classifier: classifier,
            extractor: extractor,
            access: TemporaryDirectoryAccess()
        )
        let recorder = OutcomeRecorder()
        _ = await coordinator.analyze(
            candidates: items,
            grant: grant,
            settingsRevision: 0,
            preferenceRevision: 0,
            onResult: { recorder.record($0) },
            isCancelled: { false }
        )
        #expect(extractor.callCount == 0)
        #expect(classifier.callCount == 0)
        #expect(recorder.failure(forName: name) == .sensitiveContent)
    }

    @MainActor
    @Test("自动整理端到端：已知私钥进安全箱，带附加词私钥留在原地，含 key 子串的普通文档进文档")
    func keyNamesAndOrdinaryDocumentsInAutoSort() async throws {
        let directory = try TestDirectory(name: "keyname-e2e-\(UUID().uuidString)")
        defer { directory.cleanup() }

        let heldKeyNames = [
            "my_private_key.txt",
            "id_rsa_github.txt",
            "ssh-key-backup.txt",
            "server private key.txt",
            "private_key copy.txt",
            "private_key.json",
            "privatekey.asc",
            "private-key.asc",
            "privatekey.p8",
        ]
        let safeBoxNames = ["id_rsa", "id_ed25519", "server.pem"]
        let ordinaryDocNames = ["keynote-tips.pdf", "monkey.txt", "keyboard.txt"]

        for name in heldKeyNames + safeBoxNames + ordinaryDocNames {
            try directory.writeFile(name, contents: "ordinary text", daysAgo: 30)
        }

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
        await requireIdle(model)

        for name in safeBoxNames {
            #expect(directory.exists("安全箱/\(name)"), "\(name) 应移入安全箱")
            #expect(!directory.exists(name))
        }
        for name in heldKeyNames {
            #expect(directory.exists(name), "\(name) 应留在顶层原地")
            #expect(!directory.exists("文档/\(name)"), "\(name) 不应被移入文档")
        }
        for name in ordinaryDocNames {
            #expect(directory.exists("文档/\(name)"), "\(name) 应归入文档")
            #expect(!directory.exists(name))
        }
    }
}

// MARK: - 归档目录的读取不占主线程

/// 记录归档目录读取的调用：在哪个线程、调了几次。
private final class ArchiveReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var mainThreadCalls: [String] = []
    private var counts: [String: Int] = [:]

    func note(_ name: String) {
        lock.withLock {
            counts[name, default: 0] += 1
            if Thread.isMainThread { mainThreadCalls.append(name) }
        }
    }

    func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
    var onMainThread: [String] { lock.withLock { mainThreadCalls } }

    /// 包一层真实实现，只多记一笔。
    func recording(_ live: FiledArchiveReader = .live()) -> FiledArchiveReader {
        FiledArchiveReader(
            mediaStems: { url in self.note("mediaStems"); return live.mediaStems(url) },
            hasMisplacedSensitiveName: { url in self.note("probe"); return live.hasMisplacedSensitiveName(url) },
            collect: { url, records in self.note("collect"); return live.collect(url, records) }
        )
    }
}

@MainActor
@Suite("每次扫描后的归档目录读取不在主线程")
struct ArchiveReadOffMainActorTests {
    private func makeModel(settings: AppSettings, reader: FiledArchiveReader) -> AppModel {
        AppModel(
            repository: InMemoryRepository(),
            access: TemporaryDirectoryAccess(),
            thresholds: .default,
            classifier: UnavailableClassifier(),
            extractor: DocumentTextExtractor(),
            settingsStore: InMemorySettingsStore(settings),
            watcher: ManualDirectoryWatcher(),
            loginItems: NoopLoginItems(),
            notifications: SilentNotifications(),
            automaticallyBootstrap: false,
            archiveReader: reader
        )
    }

    private func activeSettings(_ directory: TestDirectory, enabled: Bool = true) -> AppSettings {
        var value = AppSettings.default
        value.autoSortEnabled = enabled
        value.autoSortDecided = true
        value.autoSortConsentPath = directory.root.path
        return value
    }

    @Test("扫描后的探针、枚举、媒体主干名读取都不在主线程，且结果与以前一致：放错的密码导出被移进安全箱")
    func archiveReadsRunOffMainThread() async throws {
        let directory = try TestDirectory(name: "offmain-\(UUID().uuidString)")
        defer { directory.cleanup() }
        let fm = FileManager.default
        let docs = directory.root.appendingPathComponent(FileKind.documents.directoryName, isDirectory: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        // 旧版本误归进「文档」的密码导出。
        try "x".write(to: docs.appendingPathComponent("firefox-passwords-temporary.csv"), atomically: true, encoding: .utf8)
        try directory.writeFile("report.pdf", daysAgo: 30)

        let log = ArchiveReadLog()
        let model = makeModel(settings: activeSettings(directory), reader: log.recording())
        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model, timeout: 20)

        // 行为不变：新文件归位，放错的密码导出被纠正到安全箱。
        #expect(directory.exists("文档/report.pdf"))
        #expect(directory.exists("安全箱/firefox-passwords-temporary.csv"))
        #expect(!directory.exists("文档/firefox-passwords-temporary.csv"))

        #expect(log.count("mediaStems") > 0)
        #expect(log.count("probe") > 0)
        #expect(log.count("collect") > 0)
        #expect(log.onMainThread.isEmpty, "这些读取不该在主线程：\(log.onMainThread)")
    }

    @Test("清除操作记录时枚举归档文件也不在主线程")
    func clearHistoryEnumeratesOffMainThread() async throws {
        let directory = try TestDirectory(name: "offmain-clear-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)

        let log = ArchiveReadLog()
        let model = makeModel(settings: activeSettings(directory), reader: log.recording())
        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model, timeout: 20)
        let before = log.count("collect")

        await model.clearOperationHistory()
        #expect(log.count("collect") > before)
        #expect(log.onMainThread.isEmpty, "这些读取不该在主线程：\(log.onMainThread)")
    }

    @Test("自动整理没开时，扫描后的预览刷新不去列「音视频」目录；开启前的预览仍然读")
    func previewSkipsMediaListingWhenAutoSortIsOff() async throws {
        let directory = try TestDirectory(name: "preview-skip-\(UUID().uuidString)")
        defer { directory.cleanup() }
        try directory.writeFile("report.pdf", daysAgo: 30)

        let log = ArchiveReadLog()
        let model = makeModel(settings: activeSettings(directory, enabled: false), reader: log.recording())
        await model.authorize(url: directory.root)
        model.startScan()
        await requireIdle(model, timeout: 20)
        #expect(log.count("mediaStems") == 0)
        #expect(log.count("probe") == 0)   // 没开自动整理，也不做重评估探针

        // 开启前的预览要如实，仍然读取。
        let readiness = await model.prepareAutoSortPreview()
        #expect(readiness == .ready)
        #expect(log.count("mediaStems") > 0)
        #expect(log.onMainThread.isEmpty)
    }
}

@Suite("放错位置的敏感文件名探针：没变化的归档目录不重复检查")
struct MisplacedProbeCacheTests {
    private func backdate(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3600)],
            ofItemAtPath: url.path
        )
    }

    @Test("目录签名没变：第二次不再列目录；目录有变化：重新检查")
    func unchangedFoldersAreNotRelisted() throws {
        let dir = try TestDirectory()
        defer { dir.cleanup() }
        let fm = FileManager.default
        let docs = dir.root.appendingPathComponent(FileKind.documents.directoryName, isDirectory: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        try "x".write(to: docs.appendingPathComponent("报告.pdf"), atomically: true, encoding: .utf8)
        try backdate(docs)

        let cache = MisplacedSensitiveProbeCache()
        #expect(FiledFileIndex.hasMisplacedSensitiveName(root: dir.root, cache: cache) == false)
        let afterFirst = cache.listingCount
        #expect(afterFirst > 0)

        // 没变化：一次 stat 就够，不再列目录。
        #expect(FiledFileIndex.hasMisplacedSensitiveName(root: dir.root, cache: cache) == false)
        #expect(cache.listingCount == afterFirst)

        // 放进一个放错的密码导出：目录修改时间变了，必须重新检查并发现它。
        try "x".write(to: docs.appendingPathComponent("chrome-passwords.csv"), atomically: true, encoding: .utf8)
        #expect(FiledFileIndex.hasMisplacedSensitiveName(root: dir.root, cache: cache))
        #expect(cache.listingCount > afterFirst)
    }

    @Test("发现可疑文件名的结果不缓存：处理前每次都照实报告")
    func positiveResultIsNeverCached() throws {
        let dir = try TestDirectory()
        defer { dir.cleanup() }
        let docs = dir.root.appendingPathComponent(FileKind.documents.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "x".write(to: docs.appendingPathComponent("id_rsa"), atomically: true, encoding: .utf8)
        try backdate(docs)

        let cache = MisplacedSensitiveProbeCache()
        #expect(FiledFileIndex.hasMisplacedSensitiveName(root: dir.root, cache: cache))
        let first = cache.listingCount
        #expect(FiledFileIndex.hasMisplacedSensitiveName(root: dir.root, cache: cache))
        #expect(cache.listingCount > first)
        // 与不带缓存的结果一致。
        #expect(FiledFileIndex.hasMisplacedSensitiveName(root: dir.root) == true)
    }

    @Test("刚刚改过的目录不缓存：时间戳精度之内的后续变动不会被漏掉")
    func freshlyModifiedFolderIsNotCached() throws {
        let dir = try TestDirectory()
        defer { dir.cleanup() }
        let docs = dir.root.appendingPathComponent(FileKind.documents.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "x".write(to: docs.appendingPathComponent("报告.pdf"), atomically: true, encoding: .utf8)

        let cache = MisplacedSensitiveProbeCache()
        _ = FiledFileIndex.hasMisplacedSensitiveName(root: dir.root, cache: cache)
        let first = cache.listingCount
        _ = FiledFileIndex.hasMisplacedSensitiveName(root: dir.root, cache: cache)
        #expect(cache.listingCount > first)
    }
}
