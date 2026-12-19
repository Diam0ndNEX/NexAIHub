import SwiftUI

/// Onboarding flow: welcome -> find laptop -> PIN entry -> done card.
/// `onFinished` flips the root to the main tab shell.
struct OnboardingFlowView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @Environment(\.colorScheme) private var colorScheme

    let onFinished: () -> Void

    private enum Step: Equatable {
        case welcome
        case find
        case pin(FoundBridge)
        case paired(PairResponse)
    }

    @State private var step: Step = .welcome
    @State private var showManual = false
    @State private var showLog = false

    var body: some View {
        ZStack {
            Theme.background(scheme: colorScheme).ignoresSafeArea()
            switch step {
            case .welcome:
                WelcomeView(onContinue: { step = .find })
            case .find:
                FindLaptopView(
                    onFound: { found in step = .pin(found) },
                    onManual: { showManual = true })
            case .pin(let bridge):
                PinEntryView(bridge: bridge) { response in
                    let endpoints = response.addresses.isEmpty
                        ? [Endpoint(kind: .lan, host: bridge.host, port: bridge.port)]
                        : response.addresses.map {
                            Endpoint.from(pairAddress: $0, port: response.port)
                        }
                    connectionManager.addConnection(name: response.name,
                                                    endpoints: endpoints,
                                                    token: response.token)
                    step = .paired(response)
                }
            case .paired(let response):
                PairedDoneView(response: response, onFinished: onFinished)
            }
        }
        .sheet(isPresented: $showManual) {
            ManualConnectView {
                showManual = false
            }
        }
        // M18: the log is reachable before pairing too — settings live
        // behind the tab shell, which does not exist yet at this point.
        .overlay(alignment: .topTrailing) {
            Button {
                showLog = true
            } label: {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(9)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(.trailing, 14)
            .padding(.top, 8)
            .accessibilityLabel("Activity log")
        }
        .sheet(isPresented: $showLog) {
            ActivityLogView()
        }
    }
}

/// Root: onboarding until a connection exists and onboarding is finished.
struct RootView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @EnvironmentObject private var settings: SettingsStore
    /// Per-window navigation state (M8): every window gets its own tab
    /// selection and one-shot "open this chat" request.
    @StateObject private var router = AppRouter()
    @AppStorage("onboarding.done") private var onboardingDone = false
    /// M17: a `nexai://pair?url=&pin=` link from onOpenURL, shown as a
    /// prefilled manual-connect sheet.
    @Binding var pendingLink: PairLink?

    var body: some View {
        Group {
            // A stored connection means the user paired at least once —
            // that IS onboarding done, even if the flag was never flipped
            // (manual connect on 2.0.1 paired but left the flag false, so
            // the app never left the onboarding screen).
            if onboardingDone || !connectionManager.connections.isEmpty {
                MainTabView()
            } else {
                OnboardingFlowView(onFinished: { onboardingDone = true })
            }
        }
        .environmentObject(router)
        .sheet(item: $pendingLink) { link in
            ManualConnectView(prefill: link) { pendingLink = nil }
        }
        // Accent color (M9): DESIGN.md accent stops, user-selectable in Settings.
        .tint(settings.accentPreset.color)
    }
}