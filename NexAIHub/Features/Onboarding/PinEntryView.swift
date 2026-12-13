import SwiftUI

/// Onboarding step 3: enter the 6-digit PIN, pair, get a token.
struct PinEntryView: View {
    let bridge: FoundBridge
    let onPaired: (PairResponse) -> Void

    @State private var pin = ""
    @State private var pairing = false
    @State private var error: String?
    @State private var shakeCount = 0
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: Spacing.lg) {
            VStack(spacing: Spacing.xxs) {
                Text("Enter the PIN")
                    .font(.title2.bold())
                Text("Shown in the Nex Bridge window on \(bridge.displayName).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, Spacing.lg)

            pinBoxes
                .phaseAnimator([CGFloat(0), -10, 10, -6, 6, 0],
                               trigger: shakeCount) { content, offset in
                    content.offset(x: offset)
                } animation: { _ in .linear(duration: 0.07) }

            // Hidden field captures digits; the boxes above render the PIN.
            TextField("PIN", text: $pin)
                .keyboardType(.numberPad)
                .focused($fieldFocused)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .onChange(of: pin) { _, newValue in
                    let filtered = String(newValue.filter(\.isNumber).prefix(6))
                    if filtered != newValue { pin = filtered }
                }

            if let error {
                Text(error)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.danger)
                    .multilineTextAlignment(.center)
            }

            if pairing {
                TypingDotsView(color: Theme.accent)
            } else {
                GradientButton(title: "Pair",
                               systemImage: "link",
                               isDisabled: pin.count != 6) {
                    Task { await pair() }
                }
                .padding(.horizontal, Spacing.lg)
            }

            Spacer()
        }
        .padding(.horizontal)
        .onAppear { fieldFocused = true }
    }

    private var pinBoxes: some View {
        HStack(spacing: Spacing.sm) {
            ForEach(0..<6, id: \.self) { index in
                let digit = pin.dropFirst(index).first
                RoundedRectangle(cornerRadius: Radii.chip, style: .continuous)
                    .fill(.quaternary.opacity(digit == nil ? 0.4 : 0.7))
                    .overlay {
                        if let digit {
                            Text(String(digit))
                                .font(.title.bold())
                                .monospacedDigit()
                        }
                    }
                    .frame(width: 44, height: 54)
            }
        }
    }

    private func pair() async {
        guard pin.count == 6, !pairing else { return }
        pairing = true
        error = nil
        defer { pairing = false }
        do {
            let response = try await BridgeClient.pair(host: bridge.host,
                                                       port: bridge.port,
                                                       pin: pin,
                                                       device: UIDevice.current.name)
            Haptics.success()
            onPaired(response)
        } catch {
            fail(with: error)
        }
    }

    private func fail(with error: Error) {
        Haptics.error()
        shakeCount += 1
        pin = ""
        switch error {
        case BridgeError.server(_, let message):
            self.error = message ?? "Wrong PIN — check the bridge window and try again."
        case BridgeError.timeout:
            self.error = "Your laptop took too long to answer. Try again."
        case BridgeError.offline:
            self.error = "Can't reach \(bridge.host). Is the bridge running?"
        default:
            self.error = error.localizedDescription
        }
    }
}