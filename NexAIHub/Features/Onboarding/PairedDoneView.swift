import SwiftUI

/// Onboarding step 4: success + reachable addresses + "Start chatting".
struct PairedDoneView: View {
    let response: PairResponse
    let onFinished: () -> Void

    @State private var showCheck = false

    var body: some View {
        VStack(spacing: Spacing.lg) {
            Spacer()
            ZStack {
                Circle()
                    .fill(Theme.success.opacity(0.18))
                    .frame(width: 120, height: 120)
                Image(systemName: "checkmark")
                    .font(.system(size: 52, weight: .bold))
                    .foregroundStyle(Theme.success)
                    .scaleEffect(showCheck ? 1 : 0.3)
                    .opacity(showCheck ? 1 : 0)
            }
            .onAppear {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.6)) {
                    showCheck = true
                }
            }
            .accessibilityHidden(true)

            VStack(spacing: Spacing.xxs) {
                Text("Paired with \(response.name)")
                    .font(.title2.bold())
                Text("Your laptop is ready. Chat from anywhere on this network.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            GlassCard {
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    Text("Reachable at")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(response.addresses, id: \.self) { address in
                        HStack(spacing: Spacing.xs) {
                            PillBadge(
                                text: address.kind.replacingOccurrences(of: "_", with: " ")
                                    .capitalized,
                                tint: address.kind == "lan" ? Theme.success : .blue)
                            Text(address.host)
                                .font(.system(.caption, design: .monospaced))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer()

            GradientButton(title: "Start chatting",
                           systemImage: "bubble.left.and.text.bubble.right",
                           action: onFinished)
                .padding(.horizontal, Spacing.lg)
                .padding(.bottom, Spacing.xl)
        }
        .padding(.horizontal)
    }
}