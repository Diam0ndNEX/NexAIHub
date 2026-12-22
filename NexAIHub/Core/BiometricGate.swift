import LocalAuthentication
import UIKit

/// Face ID / Touch ID (with the passcode as fallback) before dangerous
/// actions, and the optional lock on the whole app.
@MainActor
enum BiometricGate {
    static let settingsKey = "faceid.gateEnabled"

    static var isEnabled: Bool {
        get {
            // Default ON: a missing key means "never turned off".
            UserDefaults.standard.object(forKey: settingsKey) as? Bool ?? true
        }
        set { UserDefaults.standard.set(newValue, forKey: settingsKey) }
    }

    /// For dangerous actions. True when the switch is off or the device
    /// has no passcode at all.
    static func allow(_ reason: String) async -> Bool {
        guard isEnabled else { return true }
        return await authenticate(reason)
    }

    static func authenticate(_ reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            return true
        }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication,
                                                    localizedReason: reason)
        } catch {
            return false
        }
    }
}
