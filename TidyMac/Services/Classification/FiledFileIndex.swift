import Foundation

/// 已经在分类目录里的文件：枚举、探测与「用户自己表达过意图」的判断。
///
/// 只读文件系统与记录，不做任何变更；AppModel 据此决定要不要纠正、跳过谁。
/// 从 AppModel 拆出来，让这些规则可以脱离整个应用状态单独测试。
enum FiledFileIndex {
    /// 路径存在、却不是一个真正的文件夹（是普通文件，或是指向别处的符号链接）。
    static func categoryFolderIsUnusable(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }   // 不存在：执行器会创建
        return (info.st_mode & S_IFMT) != S_IFDIR
    }

    /// 「音视频」分类目录里已有媒体文件的主干名（不递归；目录不存在时返回空集）。
    static func mediaStems(inFolder url: URL) -> Set<String> {
        let folder = url.lastPathComponent == FileKind.media.directoryName
            ? url
            : url.appendingPathComponent(FileKind.media.directoryName, isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            return []
        }
        return Set(names.compactMap { name -> String? in
            guard !name.hasPrefix("."), !AutoSorter.isSubtitle(fileName: name) else { return nil }
            let stem = AutoSorter.mediaStem(forFileName: name)
            return stem.isEmpty ? nil : stem
        })
    }

    /// 用户在记录里恢复过的文件身份。自动整理不再搬它们（不管恢复时自动整理开没开）。
    static func restoredIdentities(in records: [OperationRecord], grantID: UUID) -> Set<FileIdentity> {
        Set(records.lazy
            .filter { $0.grantID == grantID && $0.status == .succeeded && $0.action.isRestore }
            .map { ($0.versionAfter ?? $0.versionBefore).identity })
    }

    /// 已在分类目录里的文件中，用户表达过意图、不应再被「纠正」的文件身份。
    ///
    /// - 「始终忽略」，以及仍然有效的「这次保留」「稍后提醒」；
    /// - 恢复过的文件（不管恢复时自动整理开没开）；
    /// - 本应用放到某处、之后被用户自己挪到别处的文件：用户把它从安全箱拖回「文档」，
    ///   就是在说「放这儿」。以前下一次扫描就又把它搬回安全箱，恢复也一样，来回拉锯。
    static func identitiesUserPlaced(
        filed: [FiledFile],
        records: [OperationRecord],
        decisions: [UserDecision],
        now: Date
    ) -> Set<FileIdentity> {
        var result = ReviewComposer.ignoredIdentities(in: decisions)
            .union(ReviewComposer.noAutoSortIdentities(in: decisions))
        for decision in decisions where decision.kind != .ignore && decision.kind != .noAutoSort && decision.isActive(at: now) {
            result.insert(decision.fileVersion.identity)
        }
        // 每个文件身份最近一次被本应用移动后所在的位置。
        var lastPlacement: [FileIdentity: (at: Date, path: String?)] = [:]
        for record in records where record.status == .succeeded {
            let identity = (record.versionAfter ?? record.versionBefore).identity
            if record.action.isRestore {
                result.insert(identity)
                continue
            }
            if let current = lastPlacement[identity], current.at > record.recordedAt { continue }
            lastPlacement[identity] = (record.recordedAt, record.resultingRelativePath)
        }
        for file in filed {
            guard let placement = lastPlacement[file.version.identity],
                  let path = placement.path else { continue }
            if path != file.relativePath { result.insert(file.version.identity) }
        }
        return result
    }

    /// 枚举分类目录里已归档的文件，用于纠正错误分类。
    ///
    /// 为什么必须单独枚举：扫描器只列顶层、不递归，因此移进分类目录的文件
    /// 不会出现在 `snapshot.files` 的"在源位置"集合里。
    /// 不补这一步，分类规则升级后旧的错误分类永远无法纠正。
    ///
    /// 只读顶层分类目录的一层，不递归进子目录。
    static func collect(root: URL, records: [OperationRecord] = []) -> [FiledFile] {
        let fm = FileManager.default
        var result: [FiledFile] = []
        // 有记录的文件沿用记录里的文件 ID：恢复时记下的「始终忽略」、历史里的同一文件才对得上。
        var knownIDs: [FileIdentity: UUID] = [:]
        for record in records.sorted(by: { $0.recordedAt < $1.recordedAt }) where record.status == .succeeded {
            knownIDs[(record.versionAfter ?? record.versionBefore).identity] = record.fileID
        }

        for kind in FileKind.allCases where kind != .unsorted {
            let directory = root.appendingPathComponent(kind.directoryName, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDir),
                  isDir.boolValue
            else { continue }
            // 分类目录本身不能是符号链接，避免越过授权范围读写。
            guard (try? FileInspection.fileType(at: directory)) != .symlink else { continue }

            guard let entries = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            ) else { continue }

            for entry in entries {
                guard let isRegular = try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile,
                      isRegular == true
                else { continue }
                // 只处理普通文件，符号链接与包跳过。
                guard (try? FileInspection.fileType(at: entry)) == .regular else { continue }
                guard let version = try? FileInspection.version(at: entry) else { continue }

                result.append(FiledFile(
                    // 归档文件脱离了主索引：有操作记录的沿用记录里的 ID，没有记录的（旧版本或用户自己放进来的）
                    // 才新生成。判断用户意图看的是文件身份，不靠这个 ID。
                    fileID: knownIDs[version.identity] ?? UUID(),
                    relativePath: "\(kind.directoryName)/\(entry.lastPathComponent)",
                    displayName: entry.lastPathComponent,
                    currentKind: kind,
                    version: version
                ))
            }
        }
        return result
    }

    /// 廉价探针：分类目录里是否有「文件名看起来敏感、却不在安全箱」的文件。
    ///
    /// 只列文件名，不读版本、不比对内容，远比完整枚举便宜；
    /// 让「没有错误分类可纠正」的常见情况直接跳过重评估。
    static func hasMisplacedSensitiveName(root: URL) -> Bool {
        let fm = FileManager.default
        for kind in FileKind.allCases where kind != .unsorted && kind != .safeBox {
            let directory = root.appendingPathComponent(kind.directoryName, isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { continue }
            for name in names where !name.hasPrefix(".") {
                // 与 AutoSorter.reclassification 保持一致：只关心高置信度的敏感文件。
                if SensitiveContentDetector.detect(fileName: name, content: nil).isHighConfidence {
                    return true
                }
            }
        }
        return false
    }
}
