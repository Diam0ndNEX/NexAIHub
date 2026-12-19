import SwiftUI

// MARK: - SecurityView (M21 phase 3 item 8)

/// The security page: every paired device with its last-seen time
/// and a remove button, plus "rotate token" — which logs out every
/// device (this phone gets a fresh token and keeps working; the
/// others must pair again with a new PIN).
struct SecurityView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager

    @State private var devices: [SecurityDevice] = []
    @State private var error: String?
    @State private var isLoading = false
    @State private var confirmRotate = false
    @State private var confirmRemove: SecurityDevice?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        List {
            Section {
                if devices.isEmpty && !isLoading {
                    Text("No paired devices yet, or the bridge is offline.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(devices) { device in
                    deviceRow(device)
                }
            } header: {
                Text("Paired devices")
            } footer: {
                Text("Removing a device makes its token useless immediately. Last-seen times update when a request arrives.")
                    .font(.caption2)
            }

            Section {
                Button {
                    Haptics.tap()
                    confirmRotate = true
                } label: {
                    HStack {
                        Label("Rotate token", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if busy { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(busy || devices.isEmpty)
            } footer: {
                Text("Rotation gives THIS phone a fresh token and drops every other device — they pair again with a new PIN from ops\\pin.ps1. The old token of this phone also dies with the rotation.")
                    .font(.caption2)
            }

            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(Theme.warning)
                }
            }
        }
        .navigationTitle("Security")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .onAppear { Task { await load() } }
        .confirmationDialog(
            "Rotate the token?",
            isPresented: $confirmRotate,
            titleVisibility: .visible) {
                Button("Rotate — sign out every device", role: .destructive) {
                    rotate()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every paired device is signed out. This phone keeps working with a fresh token; other devices must pair again with a new PIN.")
            }
        .confirmationDialog(
            confirmRemove.map {
                "Remove \($0.name)?"
            } ?? "",
            isPresented: Binding(
                get: { confirmRemove != nil },
                set: { if !$0 { confirmRemove = nil } }),
            titleVisibility: .visible) {
                Button("Remove device", role: .destructive) {
                    if let device = confirmRemove {
                        confirmRemove = nil
                        remove(device)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Its token stops working immediately. Removing this phone's own device logs this phone out too.")
            }
        .overlay(alignment: .bottom) {
            if let message {
                Text(message)
                    .font(.footnote)
                    .padding(10)
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 10,
                                                     style: .continuous))
                    .padding(.bottom, Spacing.md)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                            withAnimation { self.message = nil }
                        }
                    }
            }
        }
    }

    private func deviceRow(_ device: SecurityDevice) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name.isEmpty ? "Unnamed device" : device.name)
                        .font(.footnote.weight(.medium))
                    if device.current {
                        Text("this device")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.accent.opacity(0.2),
                                        in: Capsule())
                    }
                }
                Text(lastSeenText(device))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Haptics.tap()
                confirmRemove = device
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(Theme.danger)
            }
            .buttonStyle(.plain)
        }
    }

    private func lastSeenText(_ device: SecurityDevice) -> String {
        if let last = device.lastUsed {
            let seconds = Date().timeIntervalSince1970 - last
            if seconds < 60 { return "last seen just now" }
            if seconds < 3600 {
                return "last seen \(Int(seconds / 60)) min ago"
            }
            if seconds < 86400 {
                return "last seen \(Int(seconds / 3600)) h ago"
            }
            return "last seen \(Int(seconds / 86400)) d ago"
        }
        if let created = device.created {
            return "paired \(Int((Date().timeIntervalSince1970 - created) / 86400)) d ago, never used since pairing"
        }
        return "paired"
    }

    private func load() async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.localizedDescription
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await client.securityDevices()
            devices = result.devices
            error = nil
        } catch let err as BridgeError {
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func remove(_ device: SecurityDevice) {
        busy = true
        Task {
            guard let client = connectionManager.client else {
                busy = false
                error = BridgeError.offline.localizedDescription
                return
            }
            do {
                let result = try await client.securityRemove(id: device.id)
                message = result.message ?? "Device removed."
                if device.current {
                    // This phone was removed: it must pair again.
                    message = "This phone was removed — pair again with a new PIN."
                }
                await load()
            } catch let err as BridgeError {
                error = err.errorDescription ?? err.localizedDescription
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    private func rotate() {
        busy = true
        Task {
            guard let client = connectionManager.client else {
                busy = false
                error = BridgeError.offline.localizedDescription
                return
            }
            do {
                let result = try await client.securityRotate()
                if let token = result.token {
                    connectionManager.replaceActiveToken(token)
                    message = "Token rotated: \(result.removed ?? 0) other device(s) signed out. This phone reconnected with the new token."
                } else {
                    message = result.message ?? "Token rotated."
                }
                await load()
            } catch let err as BridgeError {
                error = err.errorDescription ?? err.localizedDescription
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}