import SwiftUI
import UIKit

struct LaptopApps: Codable {
    struct App: Codable, Hashable, Identifiable {
        var name: String
        var id: String
    }
    var apps: [App]
}

struct LaptopWindows: Codable {
    struct Window: Codable, Hashable, Identifiable {
        var id: String
        var title: String
        var program: String?
        var small: Bool
        var front: Bool
    }
    var windows: [Window]
}

struct LaptopDisplay: Codable, Equatable {
    struct Mode: Codable, Hashable, Identifiable {
        var id: String
        var name: String
    }
    var brightness: Int?
    var mode: String?
    var modes: [Mode]
}

struct AppStart: Encodable { var id: String }
struct WindowAction: Encodable { var id: String; var action: String }
struct DisplayChange: Encodable { var brightness: Int?; var mode: String? }

extension BridgeClient {
    func startApp(_ id: String) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/inside/apps", requestBody: try body(AppStart(id: id)), timeoutOverride: 60)
    }
    func window(_ action: WindowAction) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/inside/windows", requestBody: try body(action), timeoutOverride: 20)
    }
    func setDisplay(_ change: DisplayChange) async throws -> QuickResult {
        try await send(QuickResult.self, method: "POST", path: "/v1/inside/display", requestBody: try body(change), timeoutOverride: 60)
    }
}

/// Start any program and see what is open.
struct AppsPage: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @State private var apps: [LaptopApps.App]?
    @State private var windows: [LaptopWindows.Window] = []
    @State private var error: String?
    @State private var search = ""
    @State private var busy: String?
    @State private var closing: LaptopWindows.Window?
    @AppStorage("apps.pinned") private var pinnedText = ""

    private var pinned: [String] { pinnedText.split(separator: "\n").map(String.init) }
    private func matches(_ text: String) -> Bool { search.isEmpty || text.localizedStandardContains(search) }

    var body: some View {
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            let open = windows.filter { matches($0.title + " " + ($0.program ?? "")) }
            if !open.isEmpty {
                Section { ForEach(open) { row($0) } } header: { Text("\(windows.count) open") }
                    .listRowBackground(Theme.surface)
            }
            if let apps {
                let favourites = apps.filter { pinned.contains($0.id) && matches($0.name) }
                if !favourites.isEmpty {
                    Section("Favourites") { ForEach(favourites) { row($0) } }.listRowBackground(Theme.surface)
                }
                Section("All programs") {
                    ForEach(apps.filter { !pinned.contains($0.id) && matches($0.name) }) { row($0) }
                }
                .listRowBackground(Theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .overlay { if apps == nil, error == nil { ProgressView() } }
        .searchable(text: $search, prompt: "Search programs and windows")
        .loads { await load() }
        .task {
            // Windows come and go while one looks.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await loadWindows()
            }
        }
        .refreshable { await load() }
        .confirmationDialog("Close \(closing?.title ?? "")?", isPresented: $closing.isSet(), titleVisibility: .visible, presenting: closing) { window in
            Button("Close", role: .destructive) { act(window, "close") }
        } message: { _ in Text("Like the X in its corner. If something is not saved, the program asks on the laptop.") }
    }

    private func row(_ window: LaptopWindows.Window) -> some View {
        HStack(spacing: Spacing.sm) {
            Button { act(window, "front") } label: {
                HStack(spacing: Spacing.sm) {
                    IconTile(icon: window.small ? "minus.rectangle" : "macwindow", tint: window.front ? Theme.accent : Theme.blue, size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(window.title).lineLimit(2)
                        Text([window.program, window.front ? "in front" : window.small ? "minimised" : nil].compactMap { $0 }.joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Brings it to the front")
            if busy == window.id {
                ProgressView().frame(width: 44, height: 44)
            } else {
                Menu {
                    Button("To the front", systemImage: "macwindow.on.rectangle") { act(window, "front") }
                    Button("Maximise", systemImage: "arrow.up.left.and.arrow.down.right") { act(window, "large") }
                    Button("Minimise", systemImage: "minus") { act(window, "small") }
                    Button("Close", systemImage: "xmark", role: .destructive) { closing = window }
                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                    .accessibilityLabel("Options for \(window.title)")
            }
        }
    }

    private func row(_ app: LaptopApps.App) -> some View {
        Button { start(app) } label: {
            HStack {
                Text(app.name)
                Spacer()
                if busy == app.id { ProgressView() } else { Image(systemName: "play.fill").font(.footnote).foregroundStyle(Theme.accent) }
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Starts it on the laptop")
        .swipeActions(edge: .leading) { pin(app).tint(Theme.accent) }
        .contextMenu { pin(app) }
    }

    private func pin(_ app: LaptopApps.App) -> some View {
        let on = pinned.contains(app.id)
        return Button(on ? "No favourite any more" : "Favourite", systemImage: on ? "star.slash" : "star") {
            pinnedText = (on ? pinned.filter { $0 != app.id } : pinned + [app.id]).joined(separator: "\n")
        }
    }

    private func load() async {
        await loadWindows()
        do {
            apps = try await connection.call { try await $0.inside(LaptopApps.self, "apps") }.apps
            error = nil
        } catch BridgeError.server(let code, _) where code == "not_found" {
            error = "Nex Bridge on the laptop is older than 5.4. Update it in Settings > Updates."
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func loadWindows() async {
        if let fresh = try? await connection.call({ try await $0.inside(LaptopWindows.self, "windows") }) { windows = fresh.windows }
    }

    private func start(_ app: LaptopApps.App) {
        guard busy == nil else { return }
        run(app.id) { try await $0.startApp(app.id) }
    }

    private func act(_ window: LaptopWindows.Window, _ action: String) {
        run(window.id) { try await $0.window(WindowAction(id: window.id, action: action)) }
    }

    private func run(_ id: String, _ what: @escaping (BridgeClient) async throws -> QuickResult) {
        busy = id
        Task {
            do {
                let said = try await connection.call(what)
                toaster.show(said.message ?? "Done", failed: !said.ok)
            } catch { toaster.show(error) }
            busy = nil
            try? await Task.sleep(nanoseconds: 700_000_000)
            await loadWindows()
        }
    }
}

/// Brightness and the power mode, as in the laptop's own quick settings.
struct DisplayPage: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var system: SystemMonitor
    @EnvironmentObject private var toaster: Toaster
    @State private var display: LaptopDisplay?
    @State private var level = 50.0
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.md) {
                if let error { Notice(level: "bad", text: error).nexCard() }
                if let display {
                    brightness(display)
                    modes(display)
                } else if error == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(Spacing.md)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .nexCanvas()
        .loads { await load() }
        .refreshable { await load() }
        .onAppear { system.addConsumer() }
        .onDisappear { system.removeConsumer() }
    }

    @ViewBuilder
    private func brightness(_ display: LaptopDisplay) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "Brightness") {
                if display.brightness != nil { Text("\(Int(level)) %").font(NexFont.number) }
            }
            if display.brightness != nil {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: "sun.min").foregroundStyle(.secondary)
                    Slider(value: $level, in: 0...100, step: 5) { moving in
                        if !moving { change(DisplayChange(brightness: Int(level))) }
                    }
                    .accessibilityLabel("Brightness")
                    Image(systemName: "sun.max.fill").foregroundStyle(Theme.amber)
                }
                Text("At 0 % the screen is as dark as it gets, not off.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Windows can't change the brightness of this screen. With external screens that is normal.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .nexCard()
    }

    private func modes(_ display: LaptopDisplay) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "Power mode") {
                if let watts = system.latest?.powerW { Text(String(format: "%.0f W now", watts)).font(.subheadline).foregroundStyle(.secondary).monospacedDigit() }
            }
            ForEach(display.modes) { mode in
                Button { change(DisplayChange(mode: mode.id)) } label: { row(mode, on: mode.id == display.mode) }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityAddTraits(mode.id == display.mode ? .isSelected : [])
            }
            Text(display.mode == nil ? "Windows does not say which one is set."
                 : "The same as in Windows' settings under Power. The laptop's own fan modes (on a Legion: Fn+Q) are separate.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .nexCard()
    }

    private func row(_ mode: LaptopDisplay.Mode, on: Bool) -> some View {
        HStack(spacing: Spacing.sm) {
            IconTile(icon: mode.id == "saver" ? "leaf.fill" : mode.id == "fast" ? "hare.fill" : "scalemass.fill",
                     tint: mode.id == "saver" ? Theme.success : mode.id == "fast" ? Theme.danger : Theme.blue, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(mode.name).fontWeight(.medium)
                Text(mode.id == "saver" ? "Cooler and longer on battery" : mode.id == "fast" ? "All it can, for the model and games" : "What Windows normally uses")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if on { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent) }
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }

    private func load() async {
        do {
            let fresh = try await connection.call { try await $0.inside(LaptopDisplay.self, "display", fresh: true) }
            display = fresh
            level = Double(fresh.brightness ?? 50)
            error = nil
        } catch BridgeError.server(let code, _) where code == "not_found" {
            error = "Nex Bridge on the laptop is older than 5.4. Update it in Settings > Updates."
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func change(_ change: DisplayChange) {
        busy = true
        Task {
            do {
                let said = try await connection.call { try await $0.setDisplay(change) }
                if said.ok {
                    Haptics.selection()
                    if let mode = change.mode { display?.mode = mode }
                } else {
                    toaster.show(said.message ?? "It did not work", failed: true)
                }
            } catch { toaster.show(error) }
            busy = false
            await load()
        }
    }
}
