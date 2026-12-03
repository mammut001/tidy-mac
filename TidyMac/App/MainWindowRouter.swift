import Observation

/// 让菜单栏、菜单命令把主窗口切到某一页（例如「清理 › 概览」）。
/// 主窗口可能还没打开：请求先记在这里，窗口出现时再取走。
@MainActor
@Observable
final class MainWindowRouter {
    static let shared = MainWindowRouter()

    /// 等主窗口处理的清理页请求。
    var cleanupRequest: CleanupWindow.CleanupScope?

    func showCleanup(_ scope: CleanupWindow.CleanupScope = .overview) {
        cleanupRequest = scope
    }

    /// 主窗口取走请求（取走后清空）。
    func takeCleanupRequest() -> CleanupWindow.CleanupScope? {
        defer { cleanupRequest = nil }
        return cleanupRequest
    }
}
