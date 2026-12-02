import Foundation
import UniformTypeIdentifiers

/// 下载文件的直观类别。
///
/// 与旧版「票据／研究资料」不同：这里按**文件是什么**分类，
/// 而不是按内容语义。理由是自动整理需要确定、可解释的判断，
/// 而"这是不是发票"需要读内容，容易错。
enum FileKind: String, CaseIterable, Sendable, Codable {
    case documents
    case apps
    case images
    case media
    case archives
    /// 敏感文件：私钥、证件、签证、财务记录等。
    ///
    /// 单独成箱而不是混在「文档」里：用户找证件时不需要翻遍所有 PDF，
    /// 也避免敏感材料出现在普通浏览路径上。
    case safeBox
    case unsorted

    /// 界面上显示的类别名，随界面语言变化。
    var displayName: String {
        switch self {
        case .documents: String(localized: "文档", comment: "file category: documents")
        case .apps: String(localized: "软件", comment: "file category: apps and installers")
        case .images: String(localized: "图片", comment: "file category: images")
        case .media: String(localized: "音视频", comment: "file category: audio and video")
        case .archives: String(localized: "压缩包", comment: "file category: compressed archives")
        case .safeBox: String(localized: "安全箱", comment: "file category: sensitive files (IDs, keys)")
        case .unsorted: String(localized: "待确认", comment: "file category: not recognized yet")
        }
    }

    /// 磁盘上的归类目录名。
    ///
    /// 这是**数据**，不随界面语言变化：取自当前授权目录固定下来的命名（见 `FolderNaming`），
    /// 换了系统语言也不会另起一套目录、把同一类文件分到两个地方。
    var directoryName: String { FolderNaming.current.directoryName(for: self) }

    /// 该类是否应当自动移动。
    ///
    /// `unsorted` 不自动移动：认不出来就留在原地，不猜。
    var isAutoMovable: Bool { self != .unsorted }

    var systemImage: String {
        switch self {
        case .documents: "doc.text"
        case .apps: "shippingbox"
        case .images: "photo"
        case .media: "play.rectangle"
        case .archives: "archivebox"
        case .safeBox: "lock.shield"
        case .unsorted: "questionmark.folder"
        }
    }
}

/// 扩展名 → 类别。
///
/// 纯查表，不读文件内容：确定性、可解释、不会把文件送到意外的位置。
/// 判断不了的返回 `unsorted`，不猜。
enum FileKindClassifier {
    /// 刻意不含 `ts`：它既是 TypeScript 源码，也是 MPEG 传输流视频（m3u8／直播下载器的产物），
    /// 系统按扩展名给出的类型同样一律是 `public.mpeg-2-transport-stream`，这一层又拿不到大小和内容，
    /// 分不清就不猜，留在原地等用户判断。明确是传输流视频的 `.m2ts`／`.mts` 归入音视频。
    static let documents: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key",
        "rtfd", "odt", "ods", "odp", "mobi", "azw3",
        "txt", "md", "markdown", "rtf", "csv", "tsv", "json", "jsonl", "xml", "yaml", "yml",
        "toml", "ini", "sql", "sh", "zsh", "bash", "css", "scss", "jsx", "tsx",
        "r", "rmd", "ipynb", "py", "js", "swift", "java", "c", "cpp", "h", "hpp",
        "go", "rs", "rb", "php", "kt", "m", "mm",
        "html", "htm", "tex", "bib", "log", "epub",
    ]

    static let apps: Set<String> = [
        "dmg", "pkg", "mpkg", "app", "ipa", "exe", "msi", "deb", "rpm",
        "iso", "appimage", "apk",
    ]

    static let images: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "avif", "tiff", "tif", "bmp",
        "svg", "ico", "icns", "raw", "dng", "cr2", "cr3", "nef", "arw", "psd", "ai", "eps", "sketch", "fig",
    ]

    /// 字幕、歌词也归在这里：播放器（IINA、VLC、QuickTime）只在视频**同一目录**里找同名字幕，
    /// 视频被移进「音视频」而字幕留在顶层，字幕就再也加载不出来了。
    /// `.idx` 与 VobSub 的 `.sub` 成对出现，要一起走。
    static let media: Set<String> = [
        "mp4", "mov", "m4v", "avi", "mkv", "webm", "flv", "wmv",
        "mpg", "mpeg", "m2ts", "mts", "3gp", "ogv",
        "mp3", "m4a", "m4b", "wav", "aiff", "aac", "flac", "ogg", "opus", "wma", "caf", "mid", "midi",
        "srt", "vtt", "ass", "ssa", "sub", "idx", "sup", "lrc",
    ]

    static let archives: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst", "dmgpart",
        "aar", "yaa", "xip", "cpgz", "lz4", "lzma", "tbz", "tbz2", "txz", "cab", "cpio",
    ]

    /// 按扩展名判定类别。
    ///
    /// 注意 `.dmg` 同时是安装介质：这里归入"软件"，
    /// 因为用户的直觉是"这是个软件"，而不是"这是个压缩包"。
    static func kind(forFileName name: String) -> FileKind {
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return .unsorted }

        // 文件名命中私钥词组但扩展名不足以直接确认时（如 my_private_key.txt、private_key.json）：
        // 与有歧义的 .key 一样留在原地（unsorted），不按扩展名落入「文档」；明确命中的私钥由上层归入「安全箱」。
        if SensitiveContentDetector.hasPrivateKeyName(name) {
            return .unsorted
        }

        // 优先级：软件 > 压缩包 > 文档 > 图片 > 音视频。
        // 顺序有意义：.pkg 归软件而不是其他。
        if apps.contains(ext) { return .apps }
        if archives.contains(ext) { return .archives }
        if documents.contains(ext) { return .documents }
        if images.contains(ext) { return .images }
        if media.contains(ext) { return .media }
        return .unsorted
    }

    /// 所有归类目录名，用于扫描时跳过。
    static var allDirectoryNames: Set<String> {
        Set(FileKind.allCases.map(\.directoryName))
    }
}

// MARK: - 与归档类别的兼容映射

/// 旧的 `ArchiveCategories` 用于手动整理路径；这里把新的 `FileKind`
/// 映射到同一套目录名，避免两套目录结构并存。
extension FileKind {
    /// 执行器使用的类别 ID。与 `displayName` 一致，保证目录名直观。
    var categoryID: String { rawValue }

    /// 从类别 ID 还原。执行器只持有 ID，不持有 `FileKind`。
    static func from(categoryID: String) -> FileKind? {
        FileKind(rawValue: categoryID)
    }
}
