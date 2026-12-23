import Foundation

/// 磁盘上分类文件夹用哪种语言命名。
///
/// 文件夹名是**数据**：一个目录一旦开始整理，名字就固定下来，换系统语言也不改——
/// 否则同一类文件会被分进两套文件夹（「文档」和「Documents」），已整理的文件也认不出来了。
///
/// 规则：
/// - 授权目录时按当时的界面语言选定，记在 `DirectoryGrant.folderLanguage` 里；
/// - 旧版本创建的授权没有这个字段，一律按简体中文（与之前的行为完全一致）；
/// - 应用同一时间只整理一个目录，`FolderNaming.current` 跟随当前授权，执行器、扫描器、自动整理都从这里取名字。
struct FolderNaming: Equatable, Sendable {
    let language: Language

    enum Language: String, CaseIterable, Codable, Sendable {
        case zhHans = "zh-Hans"
        case en
        case fr
        case ja
        case ko
        case hi
    }

    static let legacy = FolderNaming(language: .zhHans)

    /// 按界面语言选：应用实际用的本地化优先（与用户看到的界面一致），没有匹配的回落到中文。
    static func forInterfaceLanguage(_ preferred: [String] = Bundle.main.preferredLocalizations) -> FolderNaming {
        for code in preferred {
            if let match = Language(rawValue: code) { return FolderNaming(language: match) }
            let base = code.split(separator: "-").first.map(String.init) ?? code
            if base == "zh" { return .legacy }
            if let match = Language(rawValue: base) { return FolderNaming(language: match) }
        }
        return .legacy
    }

    // l10n:data-begin
    /// 每种语言一行：文档、软件、图片、音视频、压缩包、安全箱、待确认、文件夹。
    private static func names(_ language: Language) -> [String] {
        switch language {
        case .zhHans: ["文档", "软件", "图片", "音视频", "压缩包", "安全箱", "待确认", "文件夹"]
        case .en: ["Documents", "Apps", "Images", "Media", "Archives", "Safe Box", "To Review", "Folders"]
        case .fr: ["Documents", "Applications", "Images", "Médias", "Archives", "Coffre-fort", "À vérifier", "Dossiers"]
        case .ja: ["書類", "アプリ", "画像", "メディア", "圧縮ファイル", "セーフボックス", "未確認", "フォルダ"]
        case .ko: ["문서", "앱", "이미지", "미디어", "압축 파일", "보안 보관함", "확인 필요", "폴더"]
        case .hi: ["दस्तावेज़", "ऐप्스", "चित्र", "मीडिया", "आर्काइव", "सुरक्षित बॉक्स", "जाँच बाकी", "फ़ोल्डर"]
        }
    }
    // l10n:data-end

    func directoryName(for kind: FileKind) -> String {
        let index: Int
        switch kind {
        case .documents: index = 0
        case .apps: index = 1
        case .images: index = 2
        case .media: index = 3
        case .archives: index = 4
        case .safeBox: index = 5
        case .unsorted: index = 6
        }
        return Self.names(language)[index]
    }

    /// 顶层文件夹手动归档的目标目录。
    var folderArchiveDirectoryName: String { Self.names(language)[7] }

    /// 目录里已经有哪种语言的分类文件夹，就沿用哪种（文件夹最多的那种）；一个都没有时用 `fallback`。
    ///
    /// 防止「移除授权后重新添加」「换了系统语言再授权同一个目录」时另起一套文件夹。
    ///
    /// 中文与其他语言有同名目录（「Documents」「Images」「Archives」在英文和法文里都一样），
    /// 数量相同时中文优先（保持旧版行为）。但当界面语言是法文时，用户目录里只有一个
    /// 「Documents」并不能证明那是英文命名：法语用户也会自己建这个名字。以前这种平局一律
    /// 判给英文，法语用户就永久拿到「Apps」「Media」「Safe Box」，而不是「Applications」
    /// 「Médias」「Coffre-fort」。因此平局时让 `fallback` 赢得（中文仍然优先）。
    static func detect(in root: URL, fallback: FolderNaming) -> FolderNaming {
        let fm = FileManager.default
        var best: (naming: FolderNaming, count: Int)?
        // 中文排第一：数量相同时优先保持旧版行为。
        for language in Language.allCases {
            let naming = FolderNaming(language: language)
            let names = FileKind.allCases.map(naming.directoryName(for:)) + [naming.folderArchiveDirectoryName]
            let count = names.filter { name in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDir) && isDir.boolValue
            }.count
            guard count > 0 else { continue }
            if let current = best {
                if count > current.count {
                    best = (naming, count)
                } else if count == current.count, language == fallback.language,
                          current.naming.language != .zhHans {
                    // 与中文平局：中文优先。与其他语言平局：用户看到的界面语言优先。
                    best = (naming, count)
                }
            } else {
                best = (naming, count)
            }
        }
        return best?.naming ?? fallback
    }

    // MARK: 当前目录用的命名

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _current = FolderNaming.legacy

    /// 当前授权目录的命名。AppModel 在授权、启动、移除授权时设置；默认（含测试）为简体中文。
    static var current: FolderNaming {
        get { taskOverride ?? lock.withLock { _current } }
        set { lock.withLock { _current = newValue } }
    }

    /// 只在当前任务（及其子任务）里换一种命名。测试用它，避免改全局状态影响并行跑的其他测试。
    @TaskLocal static var taskOverride: FolderNaming?
}
