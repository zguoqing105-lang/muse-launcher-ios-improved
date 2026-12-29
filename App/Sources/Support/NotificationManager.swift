import Foundation
import UIKit
import UserNotifications

/// Local notifications for account events (login expiry, quota, task review/completion).
/// Defensive by design: every failure path is a silent no-op so notifications can
/// never crash or block the main multi-account flow.
@MainActor
final class NotificationManager: NSObject, ObservableObject {

    static let shared = NotificationManager()

    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    /// Per-key last-sent timestamps for throttling (in-memory only; resets on relaunch,
    /// which is fine because state-transition checks in the view model are the first gate).
    private var lastSentAt: [String: Date] = [:]

    private override init() {
        super.init()
    }

    /// Call once at launch. Safe to call repeatedly.
    func configure() {
        UNUserNotificationCenter.current().delegate = self
        refreshAuthorizationStatus()
    }

    func refreshAuthorizationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            Task { @MainActor [weak self] in
                self?.authorizationStatus = settings.authorizationStatus
            }
        }
    }

    /// Requests permission if not yet determined. Returns the resulting status.
    @discardableResult
    func requestAuthorization() async -> UNAuthorizationStatus {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        authorizationStatus = settings.authorizationStatus
        guard settings.authorizationStatus == .notDetermined else {
            return settings.authorizationStatus
        }
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        let updated = await center.notificationSettings()
        authorizationStatus = updated.authorizationStatus
        return granted ? .authorized : updated.authorizationStatus
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorized || authorizationStatus == .provisional
    }

    /// Sends a local notification, throttled per `throttleKey`.
    /// - Parameters:
    ///   - throttleKey: identical keys inside `throttleInterval` are dropped.
    ///   - accountId: carried in userInfo so tapping switches to that account.
    func notify(
        title: String,
        body: String,
        accountId: Int64?,
        throttleKey: String,
        throttleInterval: TimeInterval = 30 * 60
    ) {
        let now = Date()
        if let last = lastSentAt[throttleKey], now.timeIntervalSince(last) < throttleInterval {
            return
        }
        lastSentAt[throttleKey] = now
        // Keep the throttle table bounded.
        if lastSentAt.count > 200 {
            lastSentAt = lastSentAt.filter { now.timeIntervalSince($0.value) < 24 * 60 * 60 }
        }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let accountId {
            content.userInfo = ["accountId": NSNumber(value: accountId)]
        }
        let request = UNNotificationRequest(
            identifier: "muse-\(throttleKey)-\(Int(now.timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { _ in
            // Silent no-op on failure (permission denied, etc.).
        }
    }

    func sendTestNotification(zh: Bool) {
        notify(
            title: zh ? "通知测试" : "Notification Test",
            body: zh ? "Muse Launcher 通知已开启，账号事件会提醒你。" : "Muse Launcher notifications are on. Account events will alert you.",
            accountId: nil,
            throttleKey: "test",
            throttleInterval: 0
        )
    }
}

extension NotificationManager: UNUserNotificationCenterDelegate {

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show banner even in foreground: events usually concern a background account.
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let idNum = userInfo["accountId"] as? NSNumber {
            let id = idNum.int64Value
            Task { @MainActor in
                let vm = LauncherViewModel.shared
                vm.selectAccount(id: id)
                vm.isDrawerOpen = false
            }
        }
        completionHandler()
    }
}
