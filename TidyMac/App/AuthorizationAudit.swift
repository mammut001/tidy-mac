import Foundation
import AppKit

/// 授权审计。
///
/// 目录授权会决定应用能读写哪些文件，因此每次授权都留一条本地记录：
/// 时间、路径、应用是否处于前台。开发与验收时用来核对"这个授权是谁给的"。
///
/// 只写本地、只含路径与应用状态，不含文件内容。
enum AuthorizationAudit {
    private struct Entry: Codable {
        var at: Date
        var path: String
        var bundleID: String
        var appWasActive: Bool
    }

    private static func logURL() -> URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        let directory = base.appendingPathComponent("TidyMac", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("authorization-audit.jsonl")
    }

    static func record(path: String, bundleID: String, appWasActive: Bool) {
        guard let url = logURL() else { return }
        let entry = Entry(at: Date(), path: path, bundleID: bundleID, appWasActive: appWasActive)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A)

        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    /// 读取审计记录（用于验收与排查）。
    static func entries() -> [String] {
        guard let url = logURL(), let content = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        return content.split(separator: "\n").map(String.init)
    }
}
