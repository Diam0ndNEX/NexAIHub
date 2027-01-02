import SwiftUI

/// First start and "connect a laptop": the address, the PIN, done. Also
/// looks for bridges on the same Wi-Fi.
struct ConnectView: View {
    let onDone: (() -> Void)?

    @EnvironmentObject private var connection: ConnectionManager
    @State private var address: String
    @State private var pin: String
    @State private var found: [FoundBridge] = []
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focus: Field?

    private enum Field { case address, pin }

    init(prefill: PairLink?, onDone: (() -> Void)?) {
        self.onDone = onDone
        _address = State(initialValue: prefill.map {
            "\($0.https ? "https" : "http")://\($0.host):\($0.port)"
        } ?? "")
        _pin = State(initialValue: prefill?.pin ?? "")
    }

    private var ready: Bool {
        pin.count == 6 && PairLink.fromTyped(address, pin: pin) != nil && !busy
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.lg) {
                    if onDone == nil { intro }
                    form
                    help
                }
                .frame(maxWidth: 520)
                .padding(Spacing.md)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .nexCanvas()
            .navigationTitle(onDone == nil ? "" : "Connect a laptop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onDone {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onDone)
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink { ActivityLogView() } label: {
                            Label("Activity log", systemImage: "doc.text.magnifyingglass")
                        }
                    }
                }
            }
        }
        .task {
            found = await LANScanner.scan()
            if address.isEmpty, let only = found.first, found.count == 1 {
                address = only.address
            }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CoreDial(rings: [.init(name: "", short: "a", value: 0.82, text: "", strength: 1),
                             .init(name: "", short: "b", value: 0.6, text: "", strength: 0.7),
                             .init(name: "", short: "c", value: 0.35, text: "", strength: 0.45)],
                     headline: "NexCore", caption: "", state: "ready")
                .frame(width: 180)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Spacing.md)
                .accessibilityHidden(true)
            Text("Your laptop's AI, in your hand").font(NexFont.hero)
            Text("Start it, watch it and talk to it from anywhere.")
                .foregroundStyle(.secondary)
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Address").font(.subheadline.weight(.medium))
            TextField("legion.tailnet.ts.net", text: $address)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .address)
                .submitLabel(.next)
                .onSubmit { focus = .pin }
                .modifier(InputLook())
            ForEach(found) { bridge in
                Button { address = bridge.address } label: {
                    Label("\(bridge.displayName) on this Wi-Fi", systemImage: "laptopcomputer")
                        .font(.subheadline)
                        .frame(minHeight: 36)
                }
            }
            Text("PIN").font(.subheadline.weight(.medium)).padding(.top, Spacing.xs)
            TextField("6 digits", text: $pin)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.title2.monospacedDigit().weight(.semibold))
                .kerning(4)
                .focused($focus, equals: .pin)
                .onChange(of: pin) { _, value in
                    let digits = String(value.filter(\.isNumber).prefix(6))
                    if digits != value { pin = digits }
                }
                .modifier(InputLook())
            if let error { Notice(level: "bad", text: error) }
            Button(action: connect) {
                if busy { ProgressView().tint(Theme.onButton) } else { Text("Connect") }
            }
            .buttonStyle(.nexPrimary)
            .disabled(!ready)
            .padding(.top, Spacing.xs)
        }
        .nexCard()
    }

    private var help: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Where do I find these?").font(.subheadline.weight(.semibold))
            Text("Double-click Start Everything.bat on the laptop, then Connect Phone.bat. It shows both. A PIN works for about 10 minutes. On the same Wi-Fi no Tailscale is needed. Away from home, turn it on on this device first.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, Spacing.xs)
    }

    private func connect() {
        guard let link = PairLink.fromTyped(address, pin: pin) else { return }
        focus = nil
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await Pairing.connect(link, using: connection)
                Haptics.success()
                onDone?()
            } catch {
                Haptics.error()
                self.error = error.localizedDescription
                ActivityLog.shared.log("connect failed: \(error.localizedDescription)", level: "err")
            }
        }
    }
}

private struct InputLook: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .frame(minHeight: 50)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
