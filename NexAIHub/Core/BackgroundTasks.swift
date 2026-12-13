import UIKit

/// UIApplication.beginBackgroundTask helper (keeps work alive after
/// backgrounding; e.g. a running generation resume or a conversation save).
@MainActor
enum BackgroundTasks {
    private static var handles: [String: UIBackgroundTaskIdentifier] = [:]

    static func begin(_ name: String = "nex-task") {
        guard handles[name] == nil else { return }
        let id = UIApplication.shared.beginBackgroundTask(withName: name) {
            if let handle = handles[name] {
                UIApplication.shared.endBackgroundTask(handle)
                handles[name] = nil
            }
        }
        handles[name] = id
    }

    static func end(_ name: String = "nex-task") {
        if let handle = handles.removeValue(forKey: name), handle != .invalid {
            UIApplication.shared.endBackgroundTask(handle)
        }
    }
}