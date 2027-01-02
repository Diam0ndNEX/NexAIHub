import SwiftUI

/// Search for anything the app can do. ⌘K on a keyboard.
struct CommandPalette: View {
    /// Its own tab, or a sheet (⌘K).
    var inTab = false
    struct Item: Identifiable {
        var id: String
        var title: String
        var group: String
        var icon: String
        /// Extra words that should find it.
        var keywords = ""
        var action: () -> Void
    }

    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var commands: CommandStore
    @EnvironmentObject private var chat: ChatStore
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var terminal: TerminalStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var askRun: CommandInfo?

    /// Every word of the query has to appear somewhere, in any order.
    static func matches(_ query: String, title: String, keywords: String) -> Bool {
        let text = title + " " + keywords
        return query.split(separator: " ").allSatisfy {
            text.localizedStandardContains(String($0))
        }
    }

    private var items: [Item] {
        var result: [Item] = [
            Item(id: "start", title: "Start everything", group: "Laptop", icon: "power",
                 keywords: "on basalt hermes gateway") { act { try await laptop.run("start") } },
            Item(id: "lock", title: "Lock the laptop", group: "Laptop", icon: "lock") {
                act("Laptop locked") { try await laptop.quick("lock") }
            },
            Item(id: "checkup", title: "Checkup", group: "Laptop", icon: "stethoscope",
                 keywords: "doctor health problem") { open { router.showCheckup = true } },
            Item(id: "updates", title: "Check for updates", group: "Laptop", icon: "arrow.down.circle",
                 keywords: "version basalt hermes bridge") {
                open { router.openSettings(.update) }
                Task { try? await laptop.checkForUpdates() }
            },
            Item(id: "controls", title: "Controls", group: "Laptop", icon: "switch.2",
                 keywords: "volume mute lock sleep restart shut down power clipboard ring link") { open { go(.controls) } },
            Item(id: "graphs", title: "Graphs and heat", group: "Laptop", icon: "chart.xyaxis.line",
                 keywords: "monitor temperature gpu cpu ram history usage") { open { go(.monitor) } },
            Item(id: "services", title: "All services", group: "Laptop", icon: "server.rack",
                 keywords: "basalt hermes bridge start stop") { open { go(.services) } },
            Item(id: "model", title: "Model, presets and its settings", group: "Go to", icon: "cube",
                 keywords: "basalt llama context vram preset switch") { open { router.tab = .model } },
            Item(id: "speed", title: "Speed test", group: "Laptop", icon: "speedometer",
                 keywords: "benchmark tokens") { open { router.showSpeedTest = true } },
            Item(id: "processes", title: "Processes", group: "Laptop", icon: "list.bullet.rectangle",
                 keywords: "task manager kill memory") { open { router.showProcesses = true } },
            Item(id: "files", title: "Files on the laptop", group: "Laptop", icon: "folder",
                 keywords: "download upload documents folder drive explorer edit zip") { open { router.showLaptopFiles = true } },
            Item(id: "screen", title: "The laptop's screen", group: "Laptop", icon: "display",
                 keywords: "remote desktop mouse keyboard control see") { open { router.showScreen = true } },
            Item(id: "projects", title: "Projects", group: "Laptop", icon: "arrow.triangle.branch",
                 keywords: "git github commit push pull build actions") { open { router.showProjects = true } },
            Item(id: "keeps", title: "Folder backups", group: "Laptop", icon: "archivebox",
                 keywords: "zip versions save copy safety") { open { router.showKeeps = true } },
            Item(id: "automations", title: "Automations", group: "Laptop", icon: "bolt.badge.clock",
                 keywords: "when then rule push shutdown") { open { router.showAutomations = true } },
            Item(id: "logs", title: "Search all logs", group: "Laptop", icon: "doc.text.magnifyingglass",
                 keywords: "error find") { open { router.showLogSearch = true } },
            Item(id: "newchat", title: "New chat", group: "Go to", icon: "square.and.pencil") {
                open {
                    router.tab = .chat
                    AskNexRequestStore.shared.submit(prompt: "", sendNow: false)
                }
            },
            Item(id: "terminal", title: "Terminal", group: "Go to", icon: "terminal",
                 keywords: "powershell shell") {
                open {
                    router.openTerminal()
                }
            },
        ]
        if terminal.enabled == true {
            result.append(Item(id: "newterminal", title: "New terminal", group: "Go to", icon: "plus.rectangle", keywords: "powershell shell console") {
                open {
                    router.openTerminal()
                }
                Task {
                    guard await terminal.unlock() else { return }
                    _ = try? await terminal.open()
                }
            })
        }
        result += InsidePage.allCases.map { page in
            Item(id: "inside-" + page.id, title: page.title, group: "Laptop", icon: page.icon, keywords: page.detail) {
                open { router.inside = InsideStart(page: page) }
            }
        }
        result += terminal.terminals.map { info in
            Item(id: "terminal-" + info.id, title: info.label, group: "Terminals", icon: "terminal",
                 keywords: "\(info.cwd) \(info.command ?? "") \(info.shellName)") {
                open {
                    terminal.selectedID = info.id
                    router.openTerminal()
                }
            }
        }
        result += services.services.map { service in
            Item(id: "service-" + service.id, title: service.name, group: "Services",
                 icon: ServiceIcon.name(for: service), keywords: "restart stop log") {
                open { router.openService(service.id) }
            }
        }
        result += commands.commands.map { command in
            Item(id: "command-" + command.id, title: command.name, group: "Run",
                 icon: "play", keywords: command.command ?? "") {
                if command.confirm { askRun = command } else { run(command) }
            }
        }
        result += SettingsPage.allCases.map { page in
            Item(id: "settings-" + page.id, title: page.title, group: "Settings",
                 icon: page.systemImage) { open { router.openSettings(page) } }
        }
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return result }
        return result.filter { Self.matches(needle, title: $0.title, keywords: $0.keywords) }
    }

    var body: some View {
        let items = items
        let groups = items.reduce(into: [String]()) { names, item in
            if !names.contains(item.group) { names.append(item.group) }
        }
        NavigationStack {
            List {
                ForEach(groups, id: \.self) { group in
                    Section(group) {
                        ForEach(items.filter { $0.group == group }) { item in
                            Button(action: item.action) {
                                Label(item.title, systemImage: item.icon)
                                    .foregroundStyle(Color.primary)
                            }
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay {
                if items.isEmpty {
                    EmptyStateView(systemImage: "magnifyingglass", title: "No match",
                                   message: "Nothing is called “\(query)”.")
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Services, commands, settings")
            // Return runs the first match.
            .onSubmit(of: .search) { items.first?.action() }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !inTab {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
            }
            .confirmationDialog("Run “\(askRun?.name ?? "")”?", isPresented: Binding(
                get: { askRun != nil }, set: { if !$0 { askRun = nil } }),
                titleVisibility: .visible, presenting: askRun) { command in
                    Button("Run") { run(command) }
                }
        }
        .task { if commands.commands.isEmpty { await commands.refresh() } }
    }

    private func go(_ page: LaptopPage) {
        router.tab = .laptop
        router.laptopPath = [page]
    }

    /// Two sheets can't swap in one step: close this one first.
    private func open(_ action: @escaping () -> Void) {
        if inTab { return action() }
        dismiss()
        Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            action()
        }
    }

    private func act(_ done: String? = nil, _ action: @escaping () async throws -> Void) {
        if !inTab { dismiss() }
        Task {
            do {
                try await action()
                if let done { toaster.show(done) }
            } catch {
                toaster.show(error)
            }
        }
    }

    private func run(_ command: CommandInfo) {
        if !inTab { dismiss() }
        Task {
            let ok = await commands.run(id: command.id)
            toaster.show(ok ? "\(command.name) is done" : (commands.error ?? "\(command.name) failed"),
                         failed: !ok)
        }
    }
}
