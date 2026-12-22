import Observation

/// 让菜单栏、菜单命令把主窗口切到某一页（例如「清理 › 概览」）。
/// 主窗口可能还没打开：请求先记在这里，窗口出现时再取走。
@MainActor
@Observable
final class MainWindowRouter {
    static let shared = MainWindowRouter()

    /// 等主窗口处理的清理页请求。
    var cleanupRequest: CleanupWindow.CleanupScope?

    /// 等主窗口处理的「整理建议」页请求。每请求一次加一：
    /// 窗口本来就开着、只是停在清理页时，再点一次也要能回到整理建议。
    private(set) var reviewRequest = 0

    func showCleanup(_ scope: CleanupWindow.CleanupScope = .overview) {
        // 两个请求互斥，后来的那个说了算。
        reviewRequest = 0
        cleanupRequest = scope
    }

    /// 切回「整理建议」页（菜单栏「查看整理建议」、⌘1、重新打开应用）。
    func showReview() {
        cleanupRequest = nil
        reviewRequest += 1
    }

    /// 主窗口取走请求（取走后清空）。
    func takeCleanupRequest() -> CleanupWindow.CleanupScope? {
        defer { cleanupRequest = nil }
        return cleanupRequest
    }

    /// 主窗口取走「整理建议」请求（取走后清空）。
    func takeReviewRequest() -> Bool {
        guard reviewRequest > 0 else { return false }
        reviewRequest = 0
        return true
    }
}
