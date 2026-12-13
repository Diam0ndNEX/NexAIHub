import SwiftUI

/// Connection status badge (DESIGN.md section 4): green "LAN 8 ms",
/// blue "Tailscale 52 ms", orange "Connecting...", red "Offline".
struct ConnectionBadge: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    var onTap: (() -> Void)? = nil

    var body: some View {
        if let onTap {
            Button(action: onTap) { badgeContent }
                .buttonStyle(.plain)
                .accessibilityLabel("Connection: \(statusLabel)")
        } else {
            badgeContent
        }
    }

    private var badgeContent: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusLabel)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(.quaternary.opacity(0.5)))
        .accessibilityElement(children: .combine)
    }

    private var statusColor: Color {
        switch connectionManager.linkState {
        case .connected(let endpoint, _):
            switch endpoint.kind {
            case .lan: Theme.success
            case .tailscale, .tailscaleDNS: .blue
            case .custom: Theme.accent
            }
        case .connecting:
            Theme.warning
        case .offline:
            Theme.danger
        case .unknown:
            .gray
        }
    }

    private var statusLabel: String {
        switch connectionManager.linkState {
        case .connected(let endpoint, let latencyMs):
            "\(endpoint.label) \(latencyMs) ms"
        case .connecting:
            "Connecting..."
        case .offline:
            "Offline"
        case .unknown:
            "Connecting..."
        }
    }
}