import Foundation
import ServiceManagement

/// 开机启动管理。
///
/// 使用 `SMAppService.mainApp`（macOS 13+）。失败时必须如实返回原因，
/// 不能把开关拨到"已开启"却不生效。
protocol LoginItemManaging: Sendable {
    var isEnabled: Bool { get }
    /// 返回 nil 表示成功，否则是给用户看的原因。
    func setEnabled(_ enabled: Bool) -> String?
}

struct SystemLoginItemManager: LoginItemManaging {
    var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    func setEnabled(_ enabled: Bool) -> String? {
        let service = SMAppService.mainApp
        do {
            if enabled {
                // 已启用时重复注册会抛错，先判断。
                if service.status == .enabled { return nil }
                try service.register()
                return Self.enableFailureMessage(for: service.status)
            } else {
                if service.status != .enabled { return nil }
                try service.unregister()
            }
            return nil
        } catch {
            // 常见原因：ad-hoc 签名或未安装到 /Applications。
            return String(localized: "无法更改开机启动：\(error.localizedDescription)")
        }
    }

    /// register() 返回后若系统还在等用户确认，如实提示去哪里允许。
    static func enableFailureMessage(for status: SMAppService.Status) -> String? {
        guard status == .requiresApproval else { return nil }
        return String(localized: "请在「系统设置 › 通用 › 登录项」中允许 Tidy Mac 登录时启动。")
    }
}

/// 隔离环境与演示用：不修改登录项。
struct NoopLoginItems: LoginItemManaging {
    var isEnabled: Bool { false }
    func setEnabled(_ enabled: Bool) -> String? { "流程验证不修改登录项" } // l10n:data — probe/isolated-run only
}

/// 测试用。
final class FakeLoginItemManager: LoginItemManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    var failureReason: String?

    var isEnabled: Bool {
        lock.withLock { enabled }
    }

    func setEnabled(_ value: Bool) -> String? {
        if let failureReason { return failureReason }
        lock.withLock { enabled = value }
        return nil
    }
}
