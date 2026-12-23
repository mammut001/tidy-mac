import Foundation

/// 敏感文件检测（不依赖本地模型）。
///
/// 为什么先做这一层：本地模型在当前机器上不可用（`modelNotReady`），
/// 但"识别 SSH 私钥、护照、签证、密码导出"这类判断有很强的确定性特征，
/// 用扩展名、文件头和少量关键词就能可靠识别。
///
/// 这一层优先于模型：即使模型可用，命中敏感特征的内容也不送给模型，
/// 避免把私钥正文写进推理上下文。
///
/// ## 匹配原则（吸取了一次误判教训）
///
/// 早期版本用「文件名包含子串」判断，`t4`、`w2`、`i20`、`coe`、`visa` 这类短词会误伤
/// `Report4.pdf`、`view2.png`、`wifi2023.pdf`，`.key` 扩展名还会把 Keynote 演示文稿当成私钥。
/// 现在的规则：
/// - 英文关键词按「词」匹配（以非字母数字分隔），`report4` 不会命中 `t4`；
/// - 私钥／密钥库文件名要求扩展名像密钥文件（无扩展名、`.pem`…），`SSH Key Setup Guide.pdf` 这类教程、课件不算；
/// - 凭证类（密码导出、云凭证）还要求扩展名像数据文件，`Password Guide.pdf` 不算；
/// - 证件／签证／财务类要求扩展名像扫描件或文档，且文件名不含「指南／模板」等参考资料标记；
/// - 只宁可漏判、不要误判：被误送进「安全箱」的普通文件，用户会再也找不到它。
enum SensitiveContentDetector {

    enum Signal: String, Sendable, Equatable {
        case sshPrivateKey
        case pgpPrivateKey
        case pgpOrEncryptedFile
        case certificateBundle
        case cloudCredential
        case passwordExport
        case identityDocument
        case financialRecord
        case visaOrImmigration
        case medicalRecord

        /// 给用户看的一句话依据。不含原文片段。
        var description: String {
            switch self {
            case .sshPrivateKey: String(localized: "包含 SSH 私钥")
            case .pgpPrivateKey: String(localized: "包含 PGP 私钥")
            case .pgpOrEncryptedFile: String(localized: "可能是加密文件或 PGP 密钥")
            case .certificateBundle: String(localized: "包含证书或密钥文件")
            case .cloudCredential: String(localized: "包含云服务访问凭证")
            case .passwordExport: String(localized: "包含导出的密码或其他登录凭证")
            case .identityDocument: String(localized: "看起来是身份或证件文件")
            case .financialRecord: String(localized: "包含银行或支付记录")
            case .visaOrImmigration: String(localized: "看起来是签证或出入境材料")
            case .medicalRecord: String(localized: "看起来是医疗记录")
            }
        }

        /// 高置信度：私钥、证书、凭证、密码导出。拿到就能登录或冒充，且几乎不会是普通文档。
        var isHighConfidence: Bool {
            switch self {
            case .sshPrivateKey, .pgpPrivateKey, .certificateBundle, .cloudCredential, .passwordExport:
                true
            case .pgpOrEncryptedFile, .identityDocument, .financialRecord, .visaOrImmigration, .medicalRecord:
                false
            }
        }
    }

    /// 命中结果。命中即视为应归入安全箱。
    struct Detection: Sendable, Equatable {
        var signals: [Signal]
        /// 敏感度评分，便于排序与解释。
        var score: Int

        var isSensitive: Bool { !signals.isEmpty }
        /// 是否包含高置信度信号。对已经归好类的文件做「纠正」时只采信高置信度信号。
        var isHighConfidence: Bool { signals.contains { $0.isHighConfidence } }
    }

    // MARK: 规则表

    /// 私钥、证书、凭证库的扩展名：几乎必然敏感。
    ///
    /// 刻意不含 `key`（Keynote 演示文稿也用 .key）和 `asc`（AsciiDoc、公开签名也用）。
    static let sensitiveExtensions: Set<String> = [
        "pem", "p12", "pfx", "jks", "keystore", "ppk", "kdbx", "gpg", "pgp",
    ]

    /// 像"扫描件或文档"的扩展名。证件／签证／财务类关键词只在这些扩展名上生效，
    /// `passport.js`、`visa.py` 这类代码文件不算。
    private static let documentExtensions: Set<String> = [
        "pdf", "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp",
        "doc", "docx", "pages",
    ]

    /// 像"数据文件"的扩展名。密码导出、云凭证关键词只在这些扩展名上生效。
    private static let dataExtensions: Set<String> = [
        "csv", "json", "txt", "xml", "1pux", "1pif", "xlsx", "xls", "numbers",
        "kdbx", "ini", "yaml", "yml", "cfg", "conf", "env",
    ]

    /// 文件名里出现这些词，说明是参考资料或模板，而不是本人的材料。
    private static let referenceTokens: Set<String> = [
        "guide", "template", "sample", "example", "tutorial", "demo", "howto",
    ]
    // l10n:data-begin
    private static let referenceSubstrings: [String] = [
        "攻略", "指南", "模板", "示例", "教程", "说明书",
        // 其他语言里表示「指南／模板」的词：不认这些词，外语的证件教程也会被搬进安全箱。
        "ガイド", "テンプレート", "見本", "가이드", "양식", "modèle", "modele", "範本", "गाइड",
    ]
    // l10n:data-end

    // 以下关键词都以小写、已分词的形式给出。

    private static let keyFilePhrases: [[String]] = [
        ["id", "rsa"], ["id", "ed25519"], ["id", "ecdsa"], ["id", "dsa"],
        ["private", "key"], ["ssh", "key"],
    ]
    private static let keyFileTokens: Set<String> = ["privatekey", "sshkey"]
    private static let keystoreTokens: Set<String> = ["keystore", "truststore"]

    /// 私钥文件名只在这些扩展名上生效：无扩展名（`id_rsa`、`private_key`）或私钥专用的扩展名。
    /// 文档、演示文稿、图片、网页、电子书一律不算：`SSH Key Setup Guide.pdf`、
    /// `Public and Private Key Cryptography.pptx` 是教程和课件，不是私钥。
    private static let keyNameExtensions: Set<String> = ["", "pem", "ppk", "priv", "openssh"]

    /// 这些扩展名也常用于普通文件（Keynote 演示文稿、文本笔记、备份）：
    /// 只有文件名主干**全部由私钥用词（和数字）组成**时才算，
    /// 例如 `private_key.key`、`id_rsa.txt`、`id_rsa.bak`；`Private Key Basics.key`、`ssh key notes.txt` 不算。
    private static let strictKeyNameExtensions: Set<String> = ["key", "txt", "bak", "old", "backup"]

    /// 私钥文件名里允许出现的全部用词，供 `strictKeyNameExtensions` 判断主干。
    private static let keyNameVocabulary: Set<String> = Set(keyFilePhrases.joined()).union(keyFileTokens)

    /// 密钥库文件名（keystore、truststore）只在这些扩展名上生效，`Android keystore explained.pdf` 不算。
    /// `keystore.properties` 是 Android 存放密钥库密码的惯用文件名。
    private static let keystoreNameExtensions: Set<String> = [
        "", "jks", "keystore", "bks", "p12", "pfx", "properties",
    ]

    /// 这些扩展名常用于普通笔记和表格：只有文件名主干去掉凭证关键词和少量限定词后，
    /// 只剩下空白、分隔符或数字时才算敏感，避免 `The Secrets of Success.txt`、`forgot_password_test_cases.xlsx`
    /// 被当成泄漏凭证并从「文档」搬走。
    private static let strictCredentialExtensions: Set<String> = ["txt", "xlsx", "xls", "numbers"]
    private static let strictCredentialAllowTokens: Set<String> = [
        "my", "all", "list", "export", "backup", "chrome", "firefox", "safari",
        "aws", "account", "accounts", "login", "logins",
        "wifi", "email", "gmail", "website", "websites", "bank", "router",
        "icloud", "google", "github", "work", "home", "personal", "saved",
        "important", "our", "family",
        // 既有测试 `mon mot de passe.txt`（法语「我的密码」）依赖此词。
        "mon",
    ]
    // l10n:data-begin
    private static let strictCredentialAllowSubstrings: [String] = [
        "我的", "账号", "导出", "备份", "管理", "本",
        "银行卡", "银行", "微信", "支付宝", "邮箱", "网站", "网银",
        "常用", "各种", "所有", "手机", "电脑", "路由器", "家里", "公司",
    ]
    // l10n:data-end

    private static let passwordTokens: Set<String> = [
        "password", "passwords", "1password", "lastpass", "bitwarden", "keychain",
    ]
    // l10n:data-begin
    private static let passwordSubstrings: [String] = [
        "密码",
        "密碼",                                 // 繁体中文
        "パスワード",                            // 日语
        "비밀번호", "암호 내보내기",               // 韩语（不收单独「암호」，以免误伤 암호화폐／암호화）
        "mots de passe", "mot de passe",        // 法语
        "पासवर्ड",                              // 印地语
    ]
    private static let passwordFalseFriends: [String] = ["密码学", "密碼學", "密码子", "密碼子"]
    // l10n:data-end

    // `accesskeys`／`rootkey` 是 AWS 控制台导出的访问密钥文件名的默认写法（`alice_accessKeys.csv`、`rootkey.csv`）。
    private static let credentialTokens: Set<String> = [
        "credentials", "credential", "accesskey", "accesskeys", "rootkey", "secrets",
    ]

    private static let identityTokens: Set<String> = ["passport", "idcard"]
    // `driver's license` 分词后是 [driver, s, license]，`drivers_license` 是 [drivers, license]：
    // 只写 [driver, license] 两种常见写法都认不出来。
    private static let identityPhrases: [[String]] = [
        ["id", "card"], ["driver", "license"], ["driving", "licence"],
        ["driver", "s", "license"], ["drivers", "license"],
        ["driver", "licence"], ["driver", "s", "licence"], ["drivers", "licence"],
        ["driving", "license"],
        ["birth", "certificate"], ["marriage", "certificate"],
    ]
    // l10n:data-begin
    private static let identitySubstrings: [String] = [
        "护照", "身份证", "驾照", "出生证明", "结婚证",
        // 界面在法语、日语、韩语、印地语里都承诺「像证件的文件进安全箱」，
        // 这些语言的文件名不认，承诺就是空的。只收不会歧义的写法。
        "護照", "身分證", "身份證", "駕照",            // 繁体中文
        "パスポート", "運転免許", "マイナンバーカード", "在留カード", // 日语
        "주민등록증", "운전면허", "여권사본", "여권 사본", "여권스캔", // 韩语（不收单独的「여권」：也指女权、执政党）
        "passeport", "carte d'identité", "carte d’identité", "carte d'identite", "carte d’identite",
        "permis de conduire",                       // 法语
        "पासपोर्ट",                                  // 印地语
    ]
    // 仅在证件匹配前移除的假朋友（例如主题乐园年票），保留文件名别处的真实命中。
    private static let identityFalseFriends: [String] = [
        "年間パスポート", "年間パス",
    ]
    // 只用于排除证件误判的备考／交规资料词（不放进全局 referenceSubstrings，免得顺带屏蔽密码、凭证和私钥）。
    private static let identityStudySubstrings: [String] = [
        "問題集", "学科試験",
        "문제집", "필기시험", "기출문제",
        "code de la route",
        "题库", "科目一", "科目二", "科目三", "科目四",
    ]
    // l10n:data-end

    private static let immigrationTokens: Set<String> = ["visa", "ds160", "sevis"]
    private static let immigrationPhrases: [[String]] = [
        ["ds", "160"], ["i", "20"], ["study", "permit"], ["work", "permit"],
        ["cas", "letter"], ["employment", "letter"],
    ]
    // l10n:data-begin
    // 韩语的「비자」不能按子串收进来：它也出现在「준비자료」（准备材料）、「정비자료」、「설비자재」这类普通词里，
    // 按子串匹配会把「면접준비자료.pdf」这类普通文档搬进安全箱。韩语改用 `isKoreanVisaHit` 单独判断。
    // 「学签」「工签」同理：也会跨词边界命中「签到表」「签约仪式」「签字单」，改用 `isChineseVisaShortHit` 单独判断。
    private static let immigrationSubstrings: [String] = [
        "签证", "出入境", "行程单", "在职证明", "录取通知",
        "簽證", "ビザ",
    ]
    private static let chineseVisaShortKeywords: [String] = ["学签", "工签"]
    private static let chineseVisaFollowingRejects: Set<Character> = [
        "到", "约", "字", "名", "收", "署", "订", "发", "认",
    ]
    // 仅在签证／出入境匹配前移除，避免误伤同时又保留文件名别处的真实命中。
    // `소비자` 必须排在 `비자발*` 前面，免得「소비자발급」等词漏掉去假朋友。
    private static let immigrationFalseFriends: [String] = [
        "ビザンツ", "ビザンチン", "ビザンティン", "ビザカード",
        "소비자", "비자금", "비자발적", "비자발성", "비자발이직", "비자카드", "비자림", "비자나무",
        "財務簽證", "稅務簽證", "會計師簽證",
        "工程签证", "现场签证", "财务签证", "税务签证",
    ]
    /// 韩语「비자」（签证）能安全采信的复合词：前面的字是韩语音节，按子串判断也不会误伤。
    private static let koreanVisaCompounds: [String] = [
        "취업비자", "학생비자", "관광비자", "유학비자", "방문비자",
        "결혼비자", "미국비자", "중국비자", "일본비자",
        "캐나다비자", "호주비자", "영국비자", "전자비자", "입국비자",
        "워킹홀리데이비자",
    ]
    // l10n:data-end

    /// 只有在文件名里另有税务线索时才采信的短词：`w2`、`t4` 单独出现多半是「第 2 周」
    /// （`CS101_Lecture_W2.pdf`）或显卡型号（`NVIDIA T4 datasheet.pdf`），
    /// 光凭它就把普通课件或硬件文档送进安全箱，用户会找不到文件。
    private static let financialAmbiguousTokens: Set<String> = ["w2", "t4"]
    private static let financialAmbiguousPhrases: [[String]] = [["w", "2"]]
    /// 让上面的短词变成「财务材料」的佐证。
    private static let financialSupportTokens: Set<String> = [
        "tax", "form", "wage", "wages", "slip", "irs", "cra", "employer", "income", "salary",
    ]
    private static let financialTokens: Set<String> = ["payslip", "paystub"]
    private static let financialPhrases: [[String]] = [
        ["bank", "statement"], ["tax", "return"], ["payment", "record"],
    ]
    private static let courseOrHardwareTokens: Set<String> = [
        "lecture", "week", "class", "homework", "slides", "datasheet", "gpu", "nvidia",
    ]
    /// 表示周期或日程／计划的词：与 `w2` + 年份同现时多半指第 2 周，而不是 W-2 税表。
    /// 单独成表，不并入 `courseOrHardwareTokens`，以免影响 `hasBroadTaxSlipName` 拦截送给模型。
    private static let periodOrPlanningTokens: Set<String> = [
        "weekly", "weeks", "report", "schedule", "plan", "planning", "sprint",
        "timesheet", "agenda", "notes", "meeting", "minutes", "standup", "status",
        "update", "review", "roadmap", "calendar", "menu", "roster", "rota",
        "q1", "q2", "q3", "q4",
    ]
    // l10n:data-begin
    private static let periodOrPlanningSubstrings: [String] = [
        "周报", "周计划", "计划", "日程", "排班", "会议", "例会", "週報", "予定", "주간",
    ]
    // l10n:data-end
    private static let financialSubstrings: [String] = ["对账单", "银行流水", "支付交易", "工资单", "报税"] // l10n:data

    private static let medicalPhrases: [[String]] = [["medical", "record"]]
    private static let medicalSubstrings: [String] = ["病历", "诊断证明"] // l10n:data

    // MARK: 内容特征

    /// 私钥/证书的文件头特征。这些是强信号，几乎不会出现在普通文档里。
    static let strongContentMarkers: [(marker: String, signal: Signal)] = [
        ("-----BEGIN OPENSSH PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN RSA PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN DSA PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN EC PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN ENCRYPTED PRIVATE KEY-----", .sshPrivateKey),
        ("PuTTY-User-Key-File-", .sshPrivateKey),
        ("-----BEGIN PGP PRIVATE KEY BLOCK-----", .pgpPrivateKey),
        ("-----BEGIN CERTIFICATE-----", .certificateBundle),
    ]

    /// 凭证正文的锚定特征：要求词边界与密钥形态的尾部，避免普通文档里的 `task-`、`risk-`、`bearer bonds` 误命中。
    private static let credentialPatterns: [NSRegularExpression] = [
        #"(^|[^a-z0-9_-])sk-[A-Za-z0-9_-]{20,}"#,
        #"(^|[^a-z0-9_-])bearer\s+[A-Za-z0-9._~+/=-]{20,}"#,
        #"(^|[^a-z0-9_])(access_token|refresh_token|api[_-]?key|secret[_-]?key|client_secret|aws_access_key_id|aws_secret_access_key|private_key_id)\s*["']?\s*[:=]\s*["']?[A-Za-z0-9._~+/=-]{12,}"#,
        #"(^|[^a-z0-9_-])AKIA[0-9A-Z]{16}([^a-z0-9_-]|$)"#,
        #"(^|[^a-z0-9_-])(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[baprs]-[A-Za-z0-9-]{10,})"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    // MARK: 判定

    /// 综合文件名与内容（若有）判断。
    ///
    /// - Parameters:
    ///   - fileName: 完整文件名。
    ///   - content: 已提取的文本片段；PDF/图片等无法提取时为 nil。
    static func detect(fileName: String, content: String?) -> Detection {
        var signals: Set<Signal> = []
        var score = 0
        func add(_ signal: Signal, _ points: Int) {
            signals.insert(signal)
            score += points
        }

        // macOS 上的文件名可能是分解形式（NFD，例如「é」= e + 组合重音符），
        // 而法语、日语的关键词按组合形式（NFC）写：比较前先统一规范化。
        let lowerName = Self.normalizedName(fileName)
        let ext = (fileName as NSString).pathExtension.lowercased()
        let words = tokens(of: lowerName)
        let isReference = !referenceTokens.isDisjoint(with: words)
            || referenceSubstrings.contains { lowerName.contains($0) }

        // 1. 扩展名：私钥、证书、密码库。
        if sensitiveExtensions.contains(ext) {
            switch ext {
            case "pem", "p12", "pfx", "jks", "keystore": add(.certificateBundle, 10)
            case "ppk": add(.sshPrivateKey, 10)
            case "gpg", "pgp": add(.pgpOrEncryptedFile, 5)
            case "kdbx": add(.passwordExport, 10)
            default: break
            }
        }

        // 2. 私钥、密钥库文件名（id_rsa、private_key、keystore…）：扩展名要像密钥文件，且不是参考资料。
        //    这两项都算高置信度，会把已归档的文件搬进安全箱，所以不能只看文件名里的词。
        //    `.pub` 是公钥，不在任何一个扩展名集合里，不敏感。
        if !isReference {
            let keyNameHit = keyFilePhrases.contains(where: { hasPhrase(words, $0) })
                || !keyFileTokens.isDisjoint(with: words)
            if keyNameHit {
                let stemWords = tokens(of: (lowerName as NSString).deletingPathExtension)
                let extensionFits = keyNameExtensions.contains(ext)
                    || (strictKeyNameExtensions.contains(ext) && stemWords.allSatisfy(isKeyNameWord))
                if extensionFits { add(.sshPrivateKey, 10) }
            }
            if keystoreNameExtensions.contains(ext), !keystoreTokens.isDisjoint(with: words) {
                add(.certificateBundle, 10)
            }
        }

        let lowerStem = (lowerName as NSString).deletingPathExtension

        // 3. 密码导出：关键词 + 数据文件扩展名。
        if dataExtensions.contains(ext), !isReference {
            let isStrictExtension = strictCredentialExtensions.contains(ext)
            let englishHit = !passwordTokens.isDisjoint(with: words)
            let localizedHit = passwordSubstrings.contains { lowerName.contains($0) }
                && !passwordFalseFriends.contains { lowerName.contains($0) }
            let credentialKeywordSet = passwordTokens.union(credentialTokens)
            if englishHit || localizedHit {
                let matchesStrict = !isStrictExtension || isStrictCredentialStem(
                    lowerStem: lowerStem,
                    englishKeywords: credentialKeywordSet,
                    substrings: passwordSubstrings
                )
                if matchesStrict { add(.passwordExport, 10) }
            }

            if !credentialTokens.isDisjoint(with: words) || ext == "env" {
                let matchesStrict = !isStrictExtension || isStrictCredentialStem(
                    lowerStem: lowerStem,
                    englishKeywords: credentialKeywordSet,
                    substrings: passwordSubstrings
                )
                if matchesStrict { add(.cloudCredential, 8) }
            }
        }

        // 4. 证件、签证、财务、医疗：关键词 + 文档扩展名，且不是参考资料。
        if documentExtensions.contains(ext), !isReference {
            let isIdentityStudyMaterial = identityStudySubstrings.contains { lowerName.contains($0) }
            let identityName = Self.removingSubstrings(identityFalseFriends, from: lowerName)
            if !isIdentityStudyMaterial,
               hit(words, identityName, tokens: identityTokens, phrases: identityPhrases, substrings: identitySubstrings) {
                add(.identityDocument, 5)
            }
            let immigrationName = Self.removingSubstrings(immigrationFalseFriends, from: lowerName)
            if hit(words, immigrationName, tokens: immigrationTokens, phrases: immigrationPhrases, substrings: immigrationSubstrings)
                || isKoreanVisaHit(immigrationName)
                || isChineseVisaShortHit(immigrationName) {
                add(.visaOrImmigration, 5)
            }
            if hit(words, lowerName, tokens: financialTokens, phrases: financialPhrases, substrings: financialSubstrings) {
                add(.financialRecord, 5)
            }
            // w2／t4 这类短词要另有税务线索才算；仅带年份时 W-2 放行，T4 仍要求主干只含表号与数字（不含非 ASCII 字母）。
            if isAmbiguousFinancialHit(words: words, lowerStem: lowerStem) {
                add(.financialRecord, 5)
            }
            if hit(words, lowerName, tokens: [], phrases: medicalPhrases, substrings: medicalSubstrings) {
                add(.medicalRecord, 5)
            }
        }

        // 5. 内容强特征（调用方已提取到文本时才有）。
        if let content, !content.isEmpty {
            // 只看开头一段：私钥头、证书头都在文件起始处。
            let head = String(content.prefix(2_048))

            for (marker, signal) in strongContentMarkers where head.contains(marker) {
                add(signal, 10)
            }

            let headRange = NSRange(head.startIndex..<head.endIndex, in: head)
            if credentialPatterns.contains(where: { $0.firstMatch(in: head, range: headRange) != nil }) {
                add(.cloudCredential, 4)
            }

            let lowerContent = head.lowercased()
            // 密码导出 CSV 的表头特征。
            if lowerContent.contains("\"url\",\"username\",\"password\"")
                || lowerContent.contains("url,username,password") {
                add(.passwordExport, 10)
            }
        }

        return Detection(
            signals: signals.sorted { $0.rawValue < $1.rawValue },
            score: score
        )
    }

    /// 文件名是否带有私钥词组（`id_rsa`、`private_key`、`ssh_key` 等，排除 `.pub` 公钥与参考资料）。
    ///
    /// 即使扩展名未满足直接归入「安全箱」的严格条件（例如 `my_private_key.txt`、`private_key.json`），
    /// 也不能把这类文件按扩展名当成普通文档移动，也不应读取正文送给本地模型。
    static func hasPrivateKeyName(_ fileName: String) -> Bool {
        let lowerName = Self.normalizedName(fileName)
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard ext != "pub" else { return false }
        let words = tokens(of: lowerName)
        let isReference = !referenceTokens.isDisjoint(with: words)
            || referenceSubstrings.contains { lowerName.contains($0) }
        guard !isReference else { return false }
        return keyFilePhrases.contains(where: { hasPhrase(words, $0) })
            || !keyFileTokens.isDisjoint(with: words)
    }

    /// 文件名是否带有宽松的密码关键词（不直接搬进安全箱，供拦截模型分析及自动整理原地保留使用）。
    ///
    /// 只匹配密码词表，不含 `credentialTokens`（例如 `secrets`），以免误拦 `The Secrets of Success.txt`。
    static func hasBroadPasswordName(_ fileName: String) -> Bool {
        let lowerName = Self.normalizedName(fileName)
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard dataExtensions.contains(ext) else { return false }
        let words = tokens(of: lowerName)
        let isReference = !referenceTokens.isDisjoint(with: words)
            || referenceSubstrings.contains { lowerName.contains($0) }
        guard !isReference else { return false }
        return !passwordTokens.isDisjoint(with: words)
            || (passwordSubstrings.contains { lowerName.contains($0) }
                && !passwordFalseFriends.contains { lowerName.contains($0) })
    }

    /// 文件名是否带有宽松的密码／凭证关键词（供拦截模型分析使用，不直接搬进安全箱）。
    private static func hasBroadCredentialName(_ fileName: String) -> Bool {
        if hasBroadPasswordName(fileName) { return true }
        let lowerName = Self.normalizedName(fileName)
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard dataExtensions.contains(ext) else { return false }
        let words = tokens(of: lowerName)
        let isReference = !referenceTokens.isDisjoint(with: words)
            || referenceSubstrings.contains { lowerName.contains($0) }
        guard !isReference else { return false }
        return !credentialTokens.isDisjoint(with: words)
    }

    /// 文件名是否带有宽松的 W-2／T4 税表特征（供拦截模型分析使用，不直接搬进安全箱）。
    ///
    /// T4 会和法语第四季度报告（`Rapport T4 2024.pdf`）撞名，因此不能仅凭年份放进安全箱；
    /// 但 `T4 2023 Jane Doe.pdf` 这类文件仍可能含 SIN 和工资信息，所以一律不送给本地模型。
    private static func hasBroadTaxSlipName(_ fileName: String) -> Bool {
        let lowerName = Self.normalizedName(fileName)
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard documentExtensions.contains(ext) else { return false }
        let words = tokens(of: lowerName)
        let isReference = !referenceTokens.isDisjoint(with: words)
            || referenceSubstrings.contains { lowerName.contains($0) }
        guard !isReference else { return false }
        let hasAmbiguous = !financialAmbiguousTokens.isDisjoint(with: words)
            || financialAmbiguousPhrases.contains { hasPhrase(words, $0) }
        guard hasAmbiguous else { return false }
        guard courseOrHardwareTokens.isDisjoint(with: words) else { return false }
        return words.contains { $0.count == 4 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    /// 文件名是否应拦截本地模型分析（已判定为敏感，或带有私钥词组，或带有宽松的密码／凭证／税表关键词）。
    static func shouldBlockModelSubmission(fileName: String) -> Bool {
        detect(fileName: fileName, content: nil).isSensitive
            || hasPrivateKeyName(fileName)
            || hasBroadCredentialName(fileName)
            || hasBroadTaxSlipName(fileName)
    }

    /// 是否应归入安全箱。命中任意信号即归入（弱关键词已在 `detect` 里用词边界与扩展名收紧）。
    static func shouldRouteToSafeBox(_ detection: Detection, fileName: String) -> Bool {
        detection.isSensitive
    }

    // MARK: 分词

    /// 文件名统一成小写、组合形式（NFC），供子串与分词匹配。
    ///
    /// macOS 的 HFS+／APFS 文件名可能是分解形式（NFD）：`carte d'identité.pdf` 里的「é」
    /// 可能是 e + U+0301，和表里的「é」不是同一串码位。不规范化就会漏判。
    static func normalizedName(_ fileName: String) -> String {
        fileName.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// 按非字母数字切词（只认 ASCII 字母数字；中文关键词另用子串匹配，天然没有词边界问题）。
    /// `Report4.pdf` → ["report4", "pdf"]，`id_rsa` → ["id", "rsa"]。
    static func tokens(of lowerName: String) -> [String] {
        var result: [String] = []
        var current = ""
        for scalar in lowerName.unicodeScalars {
            let value = scalar.value
            let isWordCharacter = (value >= 97 && value <= 122) || (value >= 48 && value <= 57)
            if isWordCharacter {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                result.append(current)
                current = ""
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// 是否是私钥文件名里会出现的词（`private`、`rsa`…）或纯数字（`private_key_2`、`id_rsa (1)`）。
    private static func isKeyNameWord(_ word: String) -> Bool {
        keyNameVocabulary.contains(word) || word.allSatisfy(\.isNumber)
    }

    /// 词序列里是否连续出现了某个短语。
    private static func hasPhrase(_ words: [String], _ phrase: [String]) -> Bool {
        guard !phrase.isEmpty, words.count >= phrase.count else { return false }
        for start in 0...(words.count - phrase.count)
        where Array(words[start..<(start + phrase.count)]) == phrase {
            return true
        }
        return false
    }

    /// 是否含非 ASCII 字母（涵盖汉字、假名、韩文、带重音的拉丁字母等）。
    private static func containsNonASCIILetter(_ text: String) -> Bool {
        text.unicodeScalars.contains { !$0.isASCII && CharacterSet.letters.contains($0) }
    }

    /// 对 `txt`／`xlsx`／`xls`／`numbers` 这类常见普通文档，检查去掉凭证关键词和限定词后的主干是否只剩数字或空白。
    private static func isStrictCredentialStem(
        lowerStem: String,
        englishKeywords: Set<String>,
        substrings: [String]
    ) -> Bool {
        var residual = removingSubstrings(substrings, from: lowerStem)
        residual = removingSubstrings(strictCredentialAllowSubstrings, from: residual)
        guard !containsNonASCIILetter(residual) else { return false }
        return tokens(of: residual).allSatisfy { token in
            englishKeywords.contains(token)
                || strictCredentialAllowTokens.contains(token)
                || token.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    /// `w2`／`t4`／「w 2」这类短词是否算财务材料。
    ///
    /// 有明确税务线索（tax、form、wage、slip…）时直接采信；
    /// 否则需含四位年份：W-2 允许附带姓名、雇主名等额外词；
    /// T4 仍要求主干不含非 ASCII 字母且只由表号与数字组成，
    /// 避免法语第四季度报告（`Rapport T4 2024.pdf`）或 `T4 2024 财报.pdf` 被误判进安全箱。
    private static func isAmbiguousFinancialHit(words: [String], lowerStem: String) -> Bool {
        let hasAmbiguous = !financialAmbiguousTokens.isDisjoint(with: words)
            || financialAmbiguousPhrases.contains { hasPhrase(words, $0) }
        guard hasAmbiguous else { return false }
        guard courseOrHardwareTokens.isDisjoint(with: words) else { return false }
        if !financialSupportTokens.isDisjoint(with: words) { return true }
        let stemWords = tokens(of: lowerStem)
        let hasYear = stemWords.contains { $0.count == 4 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
        guard hasYear else { return false }
        // 含周期／计划／会议等词时，带年份的 W2 多半指第 2 周（例如 `Weekly Report 2026-W2.pdf`）；
        // 放在 `financialSupportTokens` 之后，确保 `W2 tax form 2026 report.pdf` 仍被识别为税表。
        let isPeriodOrPlanning = !periodOrPlanningTokens.isDisjoint(with: stemWords)
            || periodOrPlanningSubstrings.contains { lowerStem.contains($0) }
        guard !isPeriodOrPlanning else { return false }
        if stemWords.contains("w2") || hasPhrase(stemWords, ["w", "2"]) {
            return true
        }
        guard !containsNonASCIILetter(lowerStem) else { return false }
        var index = 0
        while index < stemWords.count {
            let word = stemWords[index]
            if financialAmbiguousTokens.contains(word) || word.allSatisfy({ $0.isASCII && $0.isNumber }) {
                index += 1
            } else if let phrase = financialAmbiguousPhrases.first(where: {
                index + $0.count <= stemWords.count && Array(stemWords[index..<(index + $0.count)]) == $0
            }) {
                index += phrase.count
            } else {
                return false
            }
        }
        return true
    }

    private static func removingSubstrings(_ substrings: [String], from text: String) -> String {
        var result = text
        for substring in substrings {
            result = result.replacingOccurrences(of: substring, with: "")
        }
        return result
    }

    /// 中文「学签」「工签」是否真的命中：后一个字是「到」「约」「字」「名」等时，多半是「签到表」「签约」「签字单」。
    private static func isChineseVisaShortHit(_ name: String) -> Bool {
        for keyword in chineseVisaShortKeywords {
            var searchStart = name.startIndex
            while let range = name.range(of: keyword, range: searchStart..<name.endIndex) {
                if range.upperBound == name.endIndex { return true }
                let next = name[range.upperBound]
                if !chineseVisaFollowingRejects.contains(next) { return true }
                searchStart = range.upperBound
            }
        }
        return false
    }

    /// 韩语「비자」（签证）是否真的命中。
    ///
    /// 「비자」是两个字，按子串匹配会命中「준비자료」「정비자료」「설비자재」这类普通词（준비+자료、정비+자료、설비+자재），
    /// 把普通文档搬进安全箱。只有两种情况算：前面是词首或非韩语音节（`비자.pdf`、`미국 비자.pdf`），
    /// 或者是明确的复合词（`학생비자`、`취업비자`）。调用方已在匹配前统一为 NFC，并移除了假朋友（비자금、비자발적、비자발성、비자발이직、비자카드）。
    private static func isKoreanVisaHit(_ name: String) -> Bool {
        if koreanVisaCompounds.contains(where: { name.contains($0) }) { return true }
        let keyword = "비자"
        var searchStart = name.startIndex
        while let range = name.range(of: keyword, range: searchStart..<name.endIndex) {
            if range.lowerBound == name.startIndex { return true }
            let previous = name[name.index(before: range.lowerBound)]
            // 韩语音节（U+AC00…U+D7A3）紧挨在「비자」前面时，它是一个更长词的一部分，不算。
            if !((0xAC00...0xD7A3).contains(previous.unicodeScalars.first?.value ?? 0)) { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private static func hit(
        _ words: [String],
        _ lowerName: String,
        tokens: Set<String>,
        phrases: [[String]],
        substrings: [String]
    ) -> Bool {
        !tokens.isDisjoint(with: words)
            || phrases.contains { hasPhrase(words, $0) }
            || substrings.contains { lowerName.contains($0) }
    }
}
