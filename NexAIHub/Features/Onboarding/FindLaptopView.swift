import SwiftUI

/// Onboarding step 2: scan the local subnet for bridges.
struct FindLaptopView: View {
    let onFound: (FoundBridge) -> Void
    let onManual: () -> Void

    @State private var scanning = false
    @State private var bridges: [FoundBridge] = []
    @State private var showHelp = false

    var body: some View {
        VStack(spacing: Spacing.md) {
            VStack(spacing: Spacing.xxs) {
                Text("Find your laptop")
                    .font(.title2.bold())
                Text("Nex Bridge must be running on the same network.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, Spacing.lg)

            if scanning {
                scanningCard
            } else if bridges.isEmpty {
                EmptyStateView(systemImage: "laptopcomputer",
                               title: "No bridge found",
                               message: "Start Nex Bridge on your laptop, then scan again.",
                               actionTitle: "Scan again") {
                    Task { await scan() }
                }
            } else {
                resultList
            }

            Spacer()

            VStack(spacing: Spacing.sm) {
                Button("Enter address manually") { onManual() }
                    .font(.subheadline.weight(.medium))
                Button {
                    withAnimation(Motion.standardSpring) { showHelp.toggle() }
                } label: {
                    Label(showHelp ? "Hide help" : "Where is the PIN?",
                          systemImage: "questionmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if showHelp {
                    GlassCard {
                        Text("The 6-digit PIN is shown in the Nex Bridge window on your laptop. It rotates every 10 minutes — use the one currently displayed.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.bottom, Spacing.lg)
        }
        .padding(.horizontal)
        .task { await scan() }
    }

    private var scanningCard: some View {
        GlassCard {
            HStack(spacing: Spacing.md) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Searching your network...")
                        .font(.subheadline.weight(.medium))
                    Text("Pinging every device on this subnet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var resultList: some View {
        ScrollView {
            VStack(spacing: Spacing.sm) {
                ForEach(bridges) { bridge in
                    Button {
                        Haptics.tap()
                        onFound(bridge)
                    } label: {
                        GlassCard {
                            HStack(spacing: Spacing.md) {
                                Image(systemName: "laptopcomputer")
                                    .font(.title2)
                                    .foregroundStyle(Theme.accent)
                                    .frame(width: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bridge.displayName)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("\(bridge.host):\(bridge.port)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if bridge.pairing {
                                    PillBadge(text: "Ready to pair")
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func scan() async {
        scanning = true
        bridges = await LANScanner.scan()
        scanning = false
    }
}