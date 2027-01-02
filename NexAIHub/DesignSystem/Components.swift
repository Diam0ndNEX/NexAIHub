import SwiftUI
import UIKit

// MARK: - Surfaces

extension View {
    /// The standard card.
    func nexCard(padding: CGFloat = Spacing.md) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface,
                        in: RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
    }

    /// For things that float above the content: Liquid Glass on iOS 26,
    /// a material before that.
    @ViewBuilder
    func nexFloating(cornerRadius: CGFloat = 24) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(Theme.cardStroke, lineWidth: 1) }
        }
    }

    func nexCanvas() -> some View {
        background(Theme.canvas.ignoresSafeArea())
    }
}

/// A scrolling page of cards: one column on iPhone, two on iPad.
struct Page<Leading: View, Trailing: View>: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    var mood: Glow.Mood = .none
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        ScrollView {
            Group {
                if sizeClass == .regular {
                    HStack(alignment: .top, spacing: Spacing.lg) {
                        VStack(spacing: Spacing.md) { leading }
                            .frame(maxWidth: .infinity)
                        VStack(spacing: Spacing.md) { trailing }
                            .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: 1200)
                } else {
                    VStack(spacing: 14) {
                        leading
                        trailing
                    }
                }
            }
            .padding(.horizontal, Spacing.md)
            .padding(.top, Spacing.xs)
            .padding(.bottom, Spacing.xl)
            .frame(maxWidth: .infinity)
        }
        .background {
            ZStack {
                Theme.canvas
                Glow(mood: mood)
            }
            .ignoresSafeArea()
        }
    }
}

/// Card title with an optional trailing control.
struct CardHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(NexFont.heading)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Spacing.xs)
            trailing
        }
    }
}

extension CardHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

/// An icon on its own little coloured field.
struct IconTile: View {
    let icon: String
    var tint: Color = Theme.accent
    var size: CGFloat = 32

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background {
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .fill(LinearGradient(colors: [tint.opacity(0.24), tint.opacity(0.12)], startPoint: .top, endPoint: .bottom))
            }
            .accessibilityHidden(true)
    }
}

/// The top of a page about one thing: a ring, the number in it, and what
/// else matters next to each other below.
struct GaugeHeader: View {
    struct Chip: Identifiable {
        var title: String
        var value: String
        var icon: String
        var id: String { title }
    }
    let share: Double
    let big: String
    let small: String
    var tint: Color = Theme.accent
    var chips: [Chip] = []

    var body: some View {
        VStack(spacing: Spacing.md) {
            ZStack {
                Circle().fill(RadialGradient(colors: [tint.opacity(0.2), .clear], center: .center, startRadius: 0, endRadius: 88))
                Circle().inset(by: 7).stroke(Theme.raised, lineWidth: 14)
                if share > 0 {
                    Circle().inset(by: 7).trim(from: 0, to: min(1, share))
                        .stroke(tint, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                VStack(spacing: 2) {
                    Text(big).font(NexFont.hero).monospacedDigit()
                    Text(small).font(.subheadline).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, 30)
            }
            .frame(width: 184, height: 184)
            .animation(Motion.standardSpring, value: share)
            if !chips.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.xs), count: min(4, chips.count)), spacing: Spacing.xs) {
                    ForEach(chips) { HeaderChip(chip: $0) }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.xs)
        .accessibilityElement(children: .combine)
    }
}

struct HeaderChip: View {
    let chip: GaugeHeader.Chip

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: chip.icon).font(.footnote).foregroundStyle(.secondary)
            Text(chip.value).font(.subheadline.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            Text(chip.title).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.sm)
        .padding(.horizontal, 6)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.cardStroke, lineWidth: 1) }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Buttons

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var tint: Color = Theme.button

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(Theme.onButton)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, Spacing.sm)
            .background(tint, in: RoundedRectangle(cornerRadius: Radii.button,
                                                   style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var tint: Color = .primary

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, Spacing.xs)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Radii.button,
                                                           style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var nexPrimary: PrimaryButtonStyle { PrimaryButtonStyle() }
}

extension ButtonStyle where Self == SecondaryButtonStyle {
    static var nexSecondary: SecondaryButtonStyle { SecondaryButtonStyle() }
    static var nexDanger: SecondaryButtonStyle { SecondaryButtonStyle(tint: Theme.danger) }
}

// MARK: - Status

/// Coloured dot; it pulses while something is on its way.
struct StateDot: View {
    let state: String
    var size: CGFloat = 9
    @State private var pulse = false

    private var moving: Bool {
        ["loading", "starting", "working"].contains(state)
    }

    var body: some View {
        Circle()
            .fill(Theme.color(for: state))
            .frame(width: size, height: size)
            .opacity(moving && pulse ? 0.35 : 1)
            .animation(moving ? Motion.dotsPulse : nil, value: pulse)
            .onAppear { pulse = true }
            .accessibilityHidden(true)
    }
}

struct Notice: View {
    /// warn, bad or info.
    var level = "warn"
    let text: String

    var body: some View {
        Label {
            Text(text).font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
        } icon: {
            Image(systemName: level == "info" ? "info.circle" : "exclamationmark.triangle.fill")
        }
        .foregroundStyle(level == "info" ? Color.secondary : Theme.color(for: level))
    }
}

struct EmptyStateView: View {
    let systemImage: String
    let title: String
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: Spacing.sm) {
            Image(systemName: systemImage)
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text(title).font(NexFont.heading)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.nexSecondary)
                    .frame(maxWidth: 240)
                    .padding(.top, Spacing.xs)
            }
        }
        .padding(Spacing.lg)
        .frame(maxWidth: .infinity)
    }
}

/// Shown instead of a page's content while the laptop can't be reached.
struct OfflineCard: View {
    /// On the first page: what the model did when it was last heard of.
    var model: ServiceInfo?
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var router: AppRouter
    @State private var why = false
    @State private var trying = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            if case .offline(let message) = connection.linkState {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: "wifi.slash").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Not connected").font(.subheadline.weight(.semibold))
                        Text(age).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: Spacing.xs)
                    Button {
                        trying = true
                        Task {
                            await connection.probe()
                            trying = false
                        }
                    } label: { if trying { ProgressView() } else { Text("Try again") } }
                        .buttonStyle(.nexRow)
                        .disabled(trying)
                }
                DisclosureGroup("What helps", isExpanded: $why) {
                    VStack(alignment: .leading, spacing: Spacing.sm) {
                        Text(message)
                        Text("It may be asleep or off. Away from home, Tailscale has to be on, also on this device. At the laptop, Start Everything.bat brings it all back.")
                        Button("Connection settings") { router.openSettings(.connections) }.buttonStyle(.nexSecondary)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, Spacing.xs)
                }
                .font(.footnote)
            } else {
                HStack(spacing: Spacing.sm) {
                    ProgressView()
                    Text("Connecting to your laptop").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(minHeight: 32)
            }
        }
        .nexCard(padding: 14)
    }

    private var age: String {
        guard let time = connection.lastContact else { return "Nothing was loaded from this laptop yet" }
        let was = model.map { ", the model was \($0.running ? "on" : "off") then" } ?? ""
        return "You see what it was \(Format.ago(time.timeIntervalSince1970))\(was)"
    }
}

/// The same in one line, for pages that open over the others.
struct OfflineNote: ViewModifier {
    @EnvironmentObject private var connection: ConnectionManager

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom) {
            if case .offline = connection.linkState {
                Label(connection.lastContact.map { "Not connected, from \(Format.ago($0.timeIntervalSince1970))" } ?? "Not connected", systemImage: "wifi.slash")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, Spacing.xs)
            }
        }
    }
}

extension View {
    /// Loads now, and again as soon as the laptop comes back.
    func loads(_ work: @escaping () async -> Void) -> some View {
        modifier(Loads(id: AnyHashable(0), work: work))
    }
    func loads<ID: Hashable>(_ id: ID, _ work: @escaping () async -> Void) -> some View {
        modifier(Loads(id: AnyHashable(id), work: work))
    }
}
private struct Loads: ViewModifier {
    @EnvironmentObject private var connection: ConnectionManager
    let id: AnyHashable
    let work: () async -> Void
    private struct Key: Hashable {
        var connected: Bool
        var id: AnyHashable
    }

    func body(content: Content) -> some View {
        content.task(id: Key(connected: connection.linkState.isConnected, id: id)) { await work() }
    }
}

/// Thin labelled bar for a share of something.
struct MeterBar: View {
    let value: Double
    var tint: Color = Theme.accent

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.raised)
                Capsule().fill(tint)
                    .frame(width: max(4, geo.size.width * min(1, max(0, value))))
            }
        }
        .frame(height: 6)
        .animation(Motion.standardSpring, value: value)
        .accessibilityHidden(true)
    }
}

/// Soft pulsing caret at the end of streaming text.
struct StreamingCaretView: View {
    @State private var pulse = false

    var body: some View {
        Capsule()
            .fill(Theme.accent)
            .frame(width: 22, height: 5)
            .opacity(pulse ? 1 : 0.25)
            .animation(Motion.caretPulse, value: pulse)
            .accessibilityLabel("Writing")
            .onAppear { pulse = true }
    }
}

// MARK: - Toasts

/// Short confirmations at the bottom of the screen.
@MainActor
final class Toaster: ObservableObject {
    struct Toast: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var failed: Bool
        /// Takes it back; the button goes with the message.
        var undo: (@MainActor () -> Void)?
        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    @Published private(set) var toast: Toast?

    func show(_ text: String, failed: Bool = false, undo: (@MainActor () -> Void)? = nil) {
        let next = Toast(text: text, failed: failed, undo: undo)
        toast = next
        failed ? Haptics.error() : Haptics.success()
        UIAccessibility.post(notification: .announcement, argument: text)
        Task {
            try? await Task.sleep(nanoseconds: failed || undo != nil ? 6_000_000_000 : 3_000_000_000)
            if toast?.id == next.id { toast = nil }
        }
    }

    func show(_ error: Error) {
        guard !error.isCancelled else { return }
        show(error.localizedDescription, failed: true)
    }

    func dismiss() { toast = nil }
}

struct ToastOverlay: ViewModifier {
    @EnvironmentObject private var toaster: Toaster

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let toast = toaster.toast {
                HStack(spacing: Spacing.sm) {
                    Label(toast.text, systemImage: toast.failed
                          ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(toast.failed ? Theme.danger : Color.primary)
                    if let undo = toast.undo {
                        Button("Undo") {
                            toaster.dismiss()
                            undo()
                        }
                        .foregroundStyle(Theme.accent)
                    }
                }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, Spacing.md)
                    .padding(.vertical, Spacing.sm)
                    .nexFloating()
                    .padding(.horizontal, Spacing.md)
                    .padding(.bottom, 72)
                    .onTapGesture { toaster.dismiss() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.standardSpring, value: toaster.toast)
    }
}

extension Binding {
    /// For alerts and dialogs about one thing: open while there is one.
    func isSet<T>() -> Binding<Bool> where Value == T? {
        Binding<Bool>(get: { wrappedValue != nil }, set: { if !$0 { wrappedValue = nil } })
    }
}

// MARK: - Formatting

enum Format {
    static func ago(_ epoch: Double, now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince1970 - epoch
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) h ago" }
        return "\(Int(seconds / 86_400)) d ago"
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds)
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    /// With seconds, for things that are over soon.
    static func span(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return total < 60 ? "\(total) s" : total < 3600 ? "\(total / 60) min \(total % 60) s" : duration(seconds)
    }

    /// Bytes per second.
    static func rate(_ bytes: Double?) -> String {
        guard let bytes else { return "–" }
        if bytes >= 1_000_000_000 { return String(format: "%.1f GB/s", bytes / 1_000_000_000) }
        if bytes >= 10_000_000 { return String(format: "%.0f MB/s", bytes / 1_000_000) }
        if bytes >= 100_000 { return String(format: "%.1f MB/s", bytes / 1_000_000) }
        return String(format: "%.0f KB/s", bytes / 1000)
    }

    static func gigabytes(_ megabytes: Double?) -> String {
        guard let megabytes else { return "–" }
        return String(format: "%.1f GB", megabytes / 1024)
    }

    static func count(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 10_000 { return "\(value / 1000)K" }
        return value.formatted()
    }

    /// "Basalt (model server)" -> "Basalt"
    static func shortName(_ name: String) -> String {
        name.components(separatedBy: " (").first ?? name
    }
}
