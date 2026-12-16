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

    static func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content, trigger: nil)
        center.add(request)
    }
}
