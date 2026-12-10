import Foundation

enum PathSafetyError: Error, Equatable {
    case escapesGrant
    case notRelative
    case containsSymbolicLink
    case invalidComponent
}

/// 路径安全工具。
///
/// 第一版只处理授权根目录内的顶层普通文件；任何输入都要经过这里检查，
/// 不允许 `..`、绝对路径或符号链接穿越到授权根之外。
enum PathSafety {
    /// 校验相对路径：必须是相对路径、不含 `..`、不含空组件。
    static func validateRelative(_ relative: String) throws {
        guard !relative.isEmpty else { throw PathSafetyError.invalidComponent }
        guard !relative.hasPrefix("/") else { throw PathSafetyError.notRelative }

        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else { throw PathSafetyError.invalidComponent }
        for component in components {
            if component.isEmpty || component == "." || component == ".." {
                throw PathSafetyError.invalidComponent
            }
        }
    }

    /// 把相对路径解析到授予根目录下，并确认结果仍在根目录内。
    static func resolve(relative: String, under root: URL) throws -> URL {
        try validateRelative(relative)
        let standardizedRoot = root.standardizedFileURL
        let candidate = standardizedRoot.appendingPathComponent(relative, isDirectory: false).standardizedFileURL

        let rootComponents = standardizedRoot.pathComponents
        let candidateComponents = candidate.pathComponents
        guard candidateComponents.count > rootComponents.count,
              Array(candidateComponents.prefix(rootComponents.count)) == rootComponents
        else {
            throw PathSafetyError.escapesGrant
        }
        return candidate
    }

    /// 检查从根到该路径的每一级父组件都不是符号链接。
    ///
    /// 只检查父链：目标本身是否为符号链接由调用方按场景判断（扫描时跳过）。
    /// 只读核对可允许尚未创建的父目录。已有的父组件仍须是实际目录。
    static func ensureNoSymbolicLinkInParents(
        of url: URL, under root: URL, allowMissingParents: Bool = false
    ) throws {
        let standardizedRoot = root.standardizedFileURL
        let parent = url.deletingLastPathComponent().standardizedFileURL
        guard parent.path != standardizedRoot.path else { return }

        let rootComponents = standardizedRoot.pathComponents
        let parentComponents = parent.pathComponents
        guard parentComponents.count >= rootComponents.count,
              Array(parentComponents.prefix(rootComponents.count)) == rootComponents
        else {
            throw PathSafetyError.escapesGrant
        }

        var current = standardizedRoot
        for component in parentComponents.dropFirst(rootComponents.count) {
            current.appendPathComponent(component, isDirectory: true)
            var fileType: FileType
            do {
                fileType = try FileInspection.fileType(at: current)
            } catch let error as POSIXError where allowMissingParents && error.code == .ENOENT {
                return
            } catch {
                throw PathSafetyError.invalidComponent
            }
            if fileType == .symlink { throw PathSafetyError.containsSymbolicLink }
            guard fileType == .directory else { throw PathSafetyError.invalidComponent }
        }
    }

    /// 目录名是否被禁止用于归档子目录（避免和授权根自身或上级混淆）。
    static func isSafeDirectoryName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("."), name != ".." else { return false }
        guard !name.contains("/") else { return false }
        return true
    }
}
