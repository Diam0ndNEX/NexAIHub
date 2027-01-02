import SwiftUI
import UIKit

/// The laptop's screen, full size, with its mouse and keyboard.
struct LaptopScreenView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @StateObject private var store = ScreenStore()
    @StateObject private var keys = ScreenKeys()
    @AppStorage("screen.trackpad") private var trackpad = false
    @AppStorage("screen.helpSeen") private var helpSeen = false
    @State private var help = false
    @State private var allowed = false
    @State private var refused = false

    init() {}
    /// With a store from outside, for the tests.
    init(store: ScreenStore) { _store = StateObject(wrappedValue: store) }

    var body: some View {
        VStack(spacing: 0) {
            top
            ZStack {
                Color.black
                if allowed {
                    ScreenCanvas(store: store, trackpad: trackpad, keys: keys)
                }
                message
            }
            keyBar
        }
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .task { await open() }
        .onDisappear { store.stop() }
        .onChange(of: phase) { _, phase in
            guard allowed else { return }
            if phase == .active { store.start(connection) } else if phase == .background { store.stop() }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .sheet(isPresented: $help, onDismiss: { helpSeen = true }) {
            ScreenHelp().modifier(SheetLook()).presentationDetents([.medium, .large])
        }
    }

    private func open() async {
        refused = false
        guard await BiometricGate.allow("See and control the laptop's screen") else {
            refused = true
            return
        }
        allowed = true
        store.onProblem = { toaster.show($0, failed: true) }
        store.start(connection)
        await store.loadScreens()
        if !helpSeen { help = true }
    }

    private var top: some View {
        HStack(spacing: Spacing.sm) {
            Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                .accessibilityLabel("Close")
            Spacer(minLength: 0)
            Text(store.rate).font(.caption2).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            Spacer(minLength: 0)
            Button { trackpad.toggle() } label: {
                Image(systemName: trackpad ? "rectangle.and.hand.point.up.left" : "hand.tap").frame(width: 44, height: 44)
            }
            .accessibilityLabel(trackpad ? "Trackpad, switch to touch" : "Touch, switch to trackpad")
            Button { keys.toggle() } label: {
                Image(systemName: keys.open ? "keyboard.chevron.compact.down" : "keyboard").frame(width: 44, height: 44)
            }
            .accessibilityLabel(keys.open ? "Hide the keyboard" : "Keyboard")
            menu
        }
        .font(.system(size: 17, weight: .medium))
        .padding(.horizontal, Spacing.xs)
        .background(Theme.surface)
    }

    private var menu: some View {
        Menu {
            if let screens = store.info?.screens, screens.count > 1 {
                Picker("Screen", selection: $store.screen) {
                    ForEach(screens) { Text("Screen \($0.id + 1) (\($0.width) x \($0.height))").tag($0.id) }
                }
            }
            Picker("Picture", selection: $store.quality) {
                ForEach(ScreenStore.Quality.allCases) { Text($0.title).tag($0) }
            }
            Section("Shortcuts") {
                shortcut("Other window", "tab", ["alt"])
                shortcut("Show the desktop", "d", ["win"])
                shortcut("All windows", "tab", ["win"])
                shortcut("Task Manager", "esc", ["ctrl", "shift"])
                shortcut("Explorer", "e", ["win"])
                shortcut("Close the window", "f4", ["alt"])
            }
            Section("Clipboard") {
                Button("Send mine to the laptop") {
                    guard let text = UIPasteboard.general.string, !text.isEmpty else { return toaster.show("There is no text in the clipboard", failed: true) }
                    attempt("It is in the laptop's clipboard") { try await laptop.setClipboard(text) }
                }
                Button("Get the laptop's") {
                    attempt("Copied") { UIPasteboard.general.string = try await laptop.clipboard() }
                }
            }
            Button("Turn the screen off", systemImage: "moon") { attempt("Screen off") { try await laptop.quick("display_off") } }
            Button("Lock the laptop", systemImage: "lock") { attempt("Locked") { try await laptop.quick("lock") } }
            Button("How to use it", systemImage: "questionmark.circle") { help = true }
        } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
            .accessibilityLabel("More")
    }

    private func shortcut(_ name: String, _ key: String, _ with: [String]) -> some View {
        Button(name) { keys.press(key, with: with, on: store) }
    }

    private func attempt(_ done: String, _ what: @escaping () async throws -> Void) {
        Task {
            do {
                try await what()
                toaster.show(done)
            } catch { toaster.show(error) }
        }
    }

    @ViewBuilder
    private var message: some View {
        if refused {
            VStack(spacing: 0) {
                note("lock", "Face ID or your passcode is needed to see the screen.")
                Button("Try again") { Task { await open() } }.buttonStyle(.nexSecondary).fixedSize()
            }
        } else if !allowed {
            note("faceid", "Waiting for Face ID")
        } else if let problem = store.problem {
            note("wifi.exclamationmark", problem)
        } else if store.sleeping {
            VStack(spacing: 0) {
                note("display", store.blocked ?? "The laptop's screen is off.")
                Button { store.wake() } label: {
                    if store.waking { ProgressView() } else { Label("Wake the screen", systemImage: "power") }
                }
                .buttonStyle(.nexPrimary)
                .fixedSize()
                .disabled(store.waking)
            }
        } else if let blocked = store.blocked {
            note("lock.laptopcomputer", blocked)
        } else if store.whole == nil {
            ProgressView().tint(.white)
        }
    }

    private func note(_ icon: String, _ text: String) -> some View {
        VStack(spacing: Spacing.sm) {
            Image(systemName: icon).font(.system(size: 30))
            Text(text).multilineTextAlignment(.center)
        }
        .foregroundStyle(.white)
        .padding(Spacing.lg)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
        .padding(Spacing.lg)
    }

    private var keyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                key("esc", "Esc")
                key("tab", "Tab")
                ForEach(ScreenKeys.order, id: \.self) { name in
                    Button(name.capitalized) {
                        if keys.held.remove(name) == nil { keys.held.insert(name) }
                    }
                    .buttonStyle(ScreenKeyStyle(on: keys.held.contains(name)))
                    .accessibilityAddTraits(keys.held.contains(name) ? .isSelected : [])
                }
                Button { keys.press("win", on: store) } label: { Image(systemName: "square.grid.2x2.fill") }
                    .buttonStyle(ScreenKeyStyle())
                    .accessibilityLabel("Start menu")
                ForEach([("left", "arrow.left"), ("up", "arrow.up"), ("down", "arrow.down"), ("right", "arrow.right")], id: \.0) { name, icon in
                    Button { keys.press(name, on: store) } label: { Image(systemName: icon) }
                        .buttonStyle(ScreenKeyStyle())
                        .buttonRepeatBehavior(.enabled)
                        .accessibilityLabel("Arrow \(name)")
                }
                key("enter", "Enter")
                key("delete", "Del")
                key("home", "Home")
                key("end", "End")
                key("pageup", "PgUp")
                key("pagedown", "PgDn")
                ForEach(1..<13) { key("f\($0)", "F\($0)") }
            }
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, 6)
        }
        .background(Theme.surface)
    }

    private func key(_ name: String, _ title: String) -> some View {
        Button(title) { keys.press(name, on: store) }.buttonStyle(ScreenKeyStyle())
    }
}

private struct ScreenKeyStyle: ButtonStyle {
    var on = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(on ? Theme.onAccent : Color.primary)
            .padding(.horizontal, 11)
            .frame(minWidth: 42, minHeight: 38)
            .background(on ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

private struct ScreenHelp: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Touch") {
                    row("hand.tap", "Tap", "Click there. Twice for a double click.")
                    row("hand.point.up.left", "Hold", "Right click")
                    row("hand.draw", "Hold, then move", "Drag, or select text")
                    row("arrow.up.and.down", "Move one finger", "Scroll")
                }
                .listRowBackground(Theme.surface)
                Section {
                    row("cursorarrow.motionlines", "Move one finger", "Moves the pointer, for small things")
                    row("hand.tap", "Tap", "Click where the pointer is")
                    row("arrow.up.and.down", "Move two fingers", "Scroll")
                } header: { Text("Trackpad") } footer: {
                    Text("Held upright, the space under the picture always works like this. The button at the top makes the whole picture a trackpad.")
                }
                .listRowBackground(Theme.surface)
                Section("Always") {
                    row("plus.magnifyingglass", "Pinch", "Zoom in. Zoomed in, two fingers move the picture.")
                    row("hand.raised", "Tap with two fingers", "Right click")
                    row("keyboard", "Ctrl, Alt, Shift, Win", "Tap one, then the key that goes with it")
                }
                .listRowBackground(Theme.surface)
                Section {
                    Text("The lock screen and windows that run as administrator can't be seen or controlled. Windows protects them.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("The laptop's screen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func row(_ icon: String, _ title: String, _ text: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(text).font(.footnote).foregroundStyle(.secondary)
            }
        } icon: { Image(systemName: icon).foregroundStyle(Theme.accent) }
    }
}
