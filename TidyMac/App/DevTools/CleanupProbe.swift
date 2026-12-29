#if DEV_TOOLS
// 开发／验收探针：只在定义了 DEV_TOOLS 的构建（Debug）里编译，用户用的试用包不含这些代码。
import AppKit
import Foundation

/// 清理功能的真实沙盒验证：用已经授权的个人文件夹，只读地扫一遍模拟器和项目构建产物，
/// 再在自己建的探针文件夹里真的删一次，证明沙盒允许删除。不碰任何别的文件。
///
/// 运行：`"Tidy Mac Preview.app/Contents/MacOS/TidyMac" --cleanup-probe`
enum CleanupProbe {
    static func runIfRequested() -> Bool {
        guard CommandLine.arguments.contains("--cleanup-probe") else { return false }
        Task.detached {
            probe()
            await MainActor.run { NSApp.terminate(nil) }
        }
        return true
    }

    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private static func probe() {
        setvbuf(stdout, nil, _IOLBF, 0)
        print("=== 清理：真实沙盒验证 ===")
        print("沙盒：\(NSHomeDirectory().contains("/Library/Containers/") ? "是" : "否")")
        guard let home = BookmarkDevRootAccess().beginHome() else {
            print("没有个人文件夹授权：先在 App 里授权一次再跑。")
            return
        }
        defer { home.end() }
        print("个人文件夹：\(home.url.path)")
        let now = Date()

        let simulators = SimulatorScanner()
        let devices = simulators.scan(home: home.url)
        let clones = simulators.testClones(home: home.url)
        let suggested = SimulatorSuggestions.reasons(for: devices, kept: SimulatorKeepList(defaults: .standard).load())
        let stale = devices.filter { suggested[$0.udid] != nil }
        let caches = devices.filter { !$0.isRemnant }.reduce(0) { $0 + $1.breakdown.cachesAndLogs }
        print("[模拟器] \(devices.count) 台，共 \(size(devices.reduce(0) { $0 + $1.size }))；建议项 \(stale.count) 台 \(size(stale.reduce(0) { $0 + $1.size }))；缓存和日志 \(size(caches))")
        print("[测试副本] \(clones.count) 个，\(size(clones.size))，有开着的：\(clones.anyBooted)")

        let artifacts = ProjectArtifactScanner().scan(home: home.url, now: now)
        let pre = artifacts.filter(\.isPreselected)
        print("[构建产物] \(artifacts.count) 项，共 \(size(artifacts.reduce(0) { $0 + $1.size }))；默认勾选 \(pre.count) 项 \(size(pre.reduce(0) { $0 + $1.size }))")

        // 在个人文件夹里建一个探针项目，真的删一次它的 target。
        let probe = home.url.appendingPathComponent("Documents/.tidymac-cleanup-probe-\(UUID().uuidString)", isDirectory: true)
        let target = probe.appendingPathComponent("target", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: probe) }
        do {
            try FileManager.default.createDirectory(at: target.appendingPathComponent("debug"), withIntermediateDirectories: true)
            try Data(count: 4_096).write(to: target.appendingPathComponent("debug/out.bin"))
            try "[package]\n".write(to: probe.appendingPathComponent("Cargo.toml"), atomically: true, encoding: .utf8)
            let old = now.addingTimeInterval(-30 * 86_400)
            for path in ["debug/out.bin", "debug", ""] {
                try FileManager.default.setAttributes([.modificationDate: old],
                                                      ofItemAtPath: path.isEmpty ? target.path : target.appendingPathComponent(path).path)
            }
            let found = ProjectArtifactScanner().artifacts(in: probe)
            let item = ProjectArtifact(project: probe.path, path: target.path, kind: .rustTarget, size: 4_096,
                                       lastBuilt: old, isRecent: false, isPreselected: true,
                                       identity: try FileInspection.version(at: target).identity)
            let result = ProjectArtifactScanner().remove([item], home: home.url, now: now, mutator: POSIXFileSystemMutator())
            let gone = !FileManager.default.fileExists(atPath: target.path)
            print("[删除] 认出探针 target：\(found.count == 1)；删除 \(result.removed.count) 项、跳过 \(result.skipped)；文件夹已不在：\(gone)")
        } catch {
            print("[删除] 建探针文件夹失败：\(error)")
        }
    }
}
#endif
