import Foundation
import UserNotifications

// MARK: - NotificationService

/// Local notification when a background generation finishes (M9, TASK.md).
/// No entitlement needed for local notifications (SWIFT_PITFALLS).
enum NotificationService {
    private static let center = UNUserNotificationCenter.current()
    private static var didRequestAuthorization = false

    /// Ask once, lazily — the first time the user sends a job.
    static func requestAuthorizationIfNeeded() {
        guard !didRequestAuthorization else { return }
        didRequestAuthorization = true
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// `terminal`: the one that opens with a tap on the notification.
    static func notify(title: String, body: String, terminal: String? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let terminal {
            content.userInfo = ["terminal": terminal]
            content.threadIdentifier = "terminal"
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content, trigger: nil)
        center.add(request)
    }
}

/// Shows notifications also while the app is open, and opens the terminal one
/// is about.
final class NotificationTaps: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationTaps()
    @MainActor var openTerminal: ((String) -> Void)?

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["terminal"] as? String
        Task { @MainActor in
            if let id { self.openTerminal?(id) }
            done()
        }
    }
}
