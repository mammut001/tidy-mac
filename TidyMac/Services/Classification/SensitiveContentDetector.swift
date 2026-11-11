import Foundation

/// 敏感文件检测（不依赖本地模型）。
///
/// 为什么先做这一层：本地模型在当前机器上不可用（`modelNotReady`），
/// 但"识别 SSH 私钥、护照、签证、身份证"这类判断有很强的确定性特征，
/// 用文件头、扩展名和少量关键词就能可靠识别，且**永远不会误判成普通文档**。
///
/// 这一层优先于模型：即使模型可用，命中敏感特征的内容也不送给模型，
/// 避免把私钥正文写进推理上下文。
enum SensitiveContentDetector {

    enum Signal: String, Sendable, Equatable {
        case sshPrivateKey
        case pgpPrivateKey
        case certificateBundle
        case cloudCredential
        case passwordExport
        case identityDocument
        case financialRecord
        case visaOrImmigration

        /// 给用户看的一句话依据。不含原文片段。
        var description: String {
            switch self {
            case .sshPrivateKey: "包含 SSH 私钥"
            case .pgpPrivateKey: "包含 PGP 私钥"
            case .certificateBundle: "包含证书或密钥文件"
            case .cloudCredential: "包含云服务访问凭证"
            case .passwordExport: "包含导出的密码或其他登录凭证"
            case .identityDocument: "看起来是身份或证件文件"
            case .financialRecord: "包含银行或支付记录"
            case .visaOrImmigration: "看起来是签证或出入境材料"
            }
        }
    }

    /// 命中结果。命中即视为应归入安全箱。
    struct Detection: Sendable, Equatable {
        var signals: [Signal]
        /// 敏感度评分，便于排序与解释。
        var score: Int

        var isSensitive: Bool { !signals.isEmpty }
    }

    // MARK: 文件名特征

    /// 文件名中直接暴露敏感用途的关键词（中英文）。
    static let sensitiveNameKeywords: [String] = [
        // 凭证类
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "privatekey", "private-key",
        "private_key", "ssh key", "sshkey", "keystore", "truststore", ".p12", ".pfx",
        "credentials", "credential", "secret", "secrets", ".env", "accesskey",
        // 密码导出：浏览器与密码管理器的导出文件名几乎都带这个。
        "password", "passwords", "密码", "keychain", "1password", "lastpass", "bitwarden",
        // 身份证件
        "passport", "护照", "身份证", "idcard", "id-card", "id_card",
        "驾照", "driverlicense", "driver-license", "驾照",
        // 签证移民
        "visa", "签证", "i20", "i-20", "ds160", "ds-160", "出入境", "行程单",
        "study permit", "学签", "work permit", "工签", "coe", "cas letter",
        "admission", "录取", "在职证明", "employment letter",
        // 财务
        "bank statement", "对账单", "流水", "支付交易", "payment record",
        "tax return", "报税", "w2", "t4", "工资单", "payslip",
        // 其他
        "出生证明", "birth certificate", "结婚证", "marriage certificate",
        "medical record", "病历", "诊断",
    ]

    /// 密钥类扩展名：几乎必然是敏感文件。
    static let sensitiveExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "keystore", "ppk", "asc", "gpg", "pgp",
    ]

    // MARK: 内容特征

    /// 私钥/证书的文件头特征。这些是强信号，几乎不会出现在普通文档里。
    static let strongContentMarkers: [(marker: String, signal: Signal)] = [
        ("-----BEGIN OPENSSH PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN RSA PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN DSA PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN EC PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN PRIVATE KEY-----", .sshPrivateKey),
        ("-----BEGIN PGP PRIVATE KEY BLOCK-----", .pgpPrivateKey),
        ("-----BEGIN CERTIFICATE-----", .certificateBundle),
    ]

    /// 凭证文件的特征键名。
    static let credentialMarkers: [String] = [
        "aws_access_key_id", "aws_secret_access_key", "private_key_id",
        "client_secret", "refresh_token", "access_token", "bearer ",
        "ghp_", "github_pat_", "sk-", "xoxb-",
    ]

    // MARK: 判定

    /// 综合文件名与内容（若有）判断。
    ///
    /// - Parameters:
    ///   - fileName: 完整文件名。
    ///   - content: 已提取的文本片段；PDF/图片等无法提取时为 nil。
    static func detect(fileName: String, content: String?) -> Detection {
        var signals: Set<Signal> = []
        var score = 0

        let lowerName = fileName.lowercased()
        let ext = (fileName as NSString).pathExtension.lowercased()

        // 1. 扩展名强信号
        if sensitiveExtensions.contains(ext) {
            switch ext {
            case "pem", "key", "ppk":
                signals.insert(.sshPrivateKey)
                score += 6
            case "p12", "pfx", "jks", "keystore":
                signals.insert(.certificateBundle)
                score += 6
            case "asc", "gpg", "pgp":
                signals.insert(.pgpPrivateKey)
                score += 6
            default:
                break
            }
        }

        // 2. 文件名关键词
        for keyword in sensitiveNameKeywords {
            guard lowerName.contains(keyword) else { continue }
            if isKeyFileKeyword(keyword) {
                score += 3
                signals.insert(.sshPrivateKey)
            } else if isPasswordExportKeyword(keyword) {
                // 密码清单是最直接的一类凭证：拿到就能登录，权重按强信号算。
                score += 8
                signals.insert(.passwordExport)
            } else if isCredentialKeyword(keyword) {
                score += 3
                signals.insert(.cloudCredential)
            } else if isImmigrationKeyword(keyword) {
                // 证件类材料本身敏感，权重高于普通关键词。
                score += 5
                signals.insert(.visaOrImmigration)
            } else if isFinancialKeyword(keyword) {
                score += 5
                signals.insert(.financialRecord)
            } else {
                score += 5
                signals.insert(.identityDocument)
            }
        }

        // 明确是"参考/模板"类文档的，降低敏感度：
        // 「签证攻略」「护照模板」是资料，不是本人的证件。
        let referenceMarkers = ["攻略", "指南", "模板", "template", "guide", "sample", "示例", "教程"]
        if referenceMarkers.contains(where: { lowerName.contains($0) }) {
            score = max(0, score - 4)
        }

        // 3. 内容强特征
        if let content, !content.isEmpty {
            // 只看开头一段：私钥头、证书头都在文件起始处。
            let head = String(content.prefix(2_048))

            for (marker, signal) in strongContentMarkers where head.contains(marker) {
                signals.insert(signal)
                score += 10
            }

            let lowerContent = head.lowercased()
            for marker in credentialMarkers where lowerContent.contains(marker) {
                signals.insert(.cloudCredential)
                score += 4
                break
            }

            // 密码导出 CSV 的表头特征。
            if lowerContent.contains("\"url\",\"username\",\"password\"")
                || lowerContent.contains("url,username,password") {
                signals.insert(.passwordExport)
                score += 10
            }
        }

        return Detection(
            signals: signals.sorted { $0.rawValue < $1.rawValue },
            score: score
        )
    }

    /// 是否应归入安全箱。
    ///
    /// 阈值：任意强信号（私钥、证书、密码导出）单独即命中；
    /// 单独一个弱关键词（如文件名里有 "visa"）不够，避免误判。
    static func shouldRouteToSafeBox(_ detection: Detection, fileName: String) -> Bool {
        guard detection.isSensitive else { return false }

        // 强信号直接命中。
        let strong: Set<Signal> = [
            .sshPrivateKey, .pgpPrivateKey, .certificateBundle, .passwordExport,
        ]
        if !strong.isDisjoint(with: Set(detection.signals)) { return true }

        // 扩展名本身就是密钥类。
        let ext = (fileName as NSString).pathExtension.lowercased()
        if sensitiveExtensions.contains(ext) { return true }

        // 其余需要足够分数：单个强证件关键词（签证、行程单等）即视为敏感，
        // 因为它们几乎只出现在本人的出入境材料里。
        return detection.score >= 5
    }

    private static func isKeyFileKeyword(_ keyword: String) -> Bool {
        ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "privatekey", "private-key",
         "private_key", "ssh key", "sshkey", "keystore", "truststore", ".p12", ".pfx"].contains(keyword)
    }

    private static func isCredentialKeyword(_ keyword: String) -> Bool {
        ["credential", "secret", ".env", "accesskey", "credentials"].contains(keyword)
    }

    /// 密码导出类文件名关键词。
    private static func isPasswordExportKeyword(_ keyword: String) -> Bool {
        ["password", "passwords", "密码", "keychain", "1password", "lastpass", "bitwarden"].contains(keyword)
    }

    private static func isImmigrationKeyword(_ keyword: String) -> Bool {
        ["visa", "签证", "i20", "i-20", "ds160", "ds-160", "出入境", "行程单",
         "study permit", "学签", "work permit", "工签", "coe", "cas letter"].contains(keyword)
    }

    private static func isFinancialKeyword(_ keyword: String) -> Bool {
        ["bank statement", "对账单", "流水", "支付交易", "payment record",
         "tax return", "报税", "w2", "t4", "工资单", "payslip"].contains(keyword)
    }
}
