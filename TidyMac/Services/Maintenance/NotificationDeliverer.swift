import Foundation
import UserNotifications

/// 摘要通知。
///
/// 默认关闭。开启后初始方案为每周最多一次，仅在出现新的可操作建议时发出。
/// 通知内容只说数量与入口，不含文件名或正文。
protocol NotificationDelivering: Sendable {
    /// 请求授权。返回 nil 表示成功。
    func requestAuthorization() async -> String?
    /// 只读查询系统是否明确拒绝了通知权限（不弹授权框）。
    func isDenied() async -> Bool
    /// 发送摘要。返回是否成功交给系统通知中心（失败时不消耗本周额度）。
    func deliverDigest(count: Int) async -> Bool
}

struct SystemNotificationDeliverer: NotificationDelivering {
    func requestAuthorization() async -> String? {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
            return granted ? nil : String(localized: "系统未允许通知，可在系统设置中开启")
        } catch {
            return String(localized: "无法请求通知权限：\(error.localizedDescription)")
        }
    }

    func isDenied() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .denied
    }

    func deliverDigest(count: Int) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = "Tidy Mac" // l10n:data — app name
        content.body = String(localized: "有 \(count) 个下载项可以检查。", comment: "Digest notification body")
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: "tidymac.digest.\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            return false
        }
    }
}

/// 隔离环境与演示用：不请求权限、不发通知。
struct SilentNotifications: NotificationDelivering {
    func requestAuthorization() async -> String? { "流程验证不请求通知权限" } // l10n:data — probe/isolated-run only
    func isDenied() async -> Bool { false }
    func deliverDigest(count: Int) async -> Bool { false }
}

/// 测试用。
final class FakeNotificationDeliverer: NotificationDelivering, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var deliveredCounts: [Int] = []
    private(set) var requestAuthorizationCallCount = 0
    private(set) var isDeniedCallCount = 0
    var authorizationFailure: String?
    var denied = false
    var shouldFailDelivery = false

    func requestAuthorization() async -> String? {
        lock.withLock {
            requestAuthorizationCallCount += 1
            return authorizationFailure
        }
    }

    func isDenied() async -> Bool {
        lock.withLock {
            isDeniedCallCount += 1
            return denied
        }
    }

    func deliverDigest(count: Int) async -> Bool {
        lock.withLock {
            guard !shouldFailDelivery else { return false }
            deliveredCounts.append(count)
            return true
        }
    }

    var deliveries: [Int] {
        lock.withLock { deliveredCounts }
    }
}
