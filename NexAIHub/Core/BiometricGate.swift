import LocalAuthentication

// MARK: - BiometricGate (M21 phase 3 item 6)

/// Dangerous actions ask for Face ID / Touch ID first: terminal,
/// power, end process, the command editor, stopping services. The
/// setting lives in Settings > Security (default ON). When the
/// device has no biometry (or none is enrolled), actions proceed
/// without blocking — the passcode fallback is handled by
/// .deviceOwnerAuthentication.
@MainActor
enum BiometricGate {
    static let settingsKey = "faceid.gateEnabled"

    static var isEnabled: Bool {
        get {
            // Default ON: a missing key means "never turned off".
            if UserDefaults.standard.object(forKey: settingsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: settingsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: settingsKey)
        }
    }

    /// Runs `action` after the user approves. When the gate is off
    /// (or biometry is unavailable) the action runs immediately.
    static func confirm(_ reason: String, then action: @escaping () -> Void) {
        guard isEnabled else {
            action()
            return
        }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication,
                                        error: &error) else {
            action()   // no biometry and no passcode: do not block
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: reason) { success, _ in
            DispatchQueue.main.async {
                if success { action() }
            }
        }
    }
}