import SwiftUI
import UIKit

/// Saved commands, schedules and the terminal, on its own.
struct RunView: View {
    var body: some View { NavigationStack { RunPage() } }
}

/// The same inside the Laptop tab.
struct RunPage: View {
    private enum Part: String, CaseIterable, Identifiable {
        case commands = "Commands", terminal = "Terminal"
        var id: String { rawValue }
    }

    @EnvironmentObject private var router: AppRouter
    @AppStorage("run.part") private var part: Part = .commands
    /// The terminal without the bars around it.
    @State private var whole = false

    var body: some View {
        Group {
            switch part {
            case .commands: CommandsPage()
            case .terminal: TerminalPage(whole: $whole)
            }
        }
            .nexCanvas()
            .navigationTitle("Run")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // In the bar itself: the terminal needs every line.
                ToolbarItem(placement: .principal) {
                    Picker("Show", selection: $part) {
                        ForEach(Part.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
            }
            .toolbar(whole && part == .terminal ? .hidden : .automatic, for: .navigationBar, .tabBar)
        .onChange(of: router.terminalDraft, initial: true) { _, draft in
            if draft != nil { part = .terminal }
        }
    }
}

// MARK: - Commands

/// A button that runs a saved command: asks first when the command says
/// so, then shows the output.
struct RunCommandButton<Label: View>: View {
    let command: CommandInfo
    @ViewBuilder var label: (Bool) -> Label

    @EnvironmentObject private var commands: CommandStore
    @EnvironmentObject private var toaster: Toaster
    @State private var asking = false
    @State private var result: ShellResult?

    var body: some View {
        Button {
            Haptics.tap()
            if command.confirm { asking = true } else { run() }
        } label: {
            label(commands.runningID == command.id)
        }
        .disabled(commands.runningID != nil)
        .confirmationDialog("Run “\(command.name)”?", isPresented: $asking,
                            titleVisibility: .visible) {
            Button("Run", action: run)
        } message: {
            Text(command.command ?? "It runs on your laptop.")
        }
        .sheet(item: $result) { result in
            CommandResultView(title: command.name, result: result).modifier(SheetLook())
        }
    }

    private func run() {
        Task {
            _ = await commands.run(id: command.id)
            if let error = commands.error {
                toaster.show(error, failed: true)
            } else if let latest = commands.lastResult {
                let text = (latest.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                // Nothing to read: a short confirmation is enough.
                if latest.ok && text.isEmpty {
                    toaster.show("\(command.name) is done")
                } else {
                    result = latest
                }
            }
        }
    }
}

private struct CommandResultView: View {
    let title: String
    let result: ShellResult
    @Environment(\.dismiss) private var dismiss

    private var output: String { TerminalText.clean(result.output ?? "") }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    HStack(spacing: Spacing.xs) {
                        StateDot(state: result.ok ? "good" : "bad")
                        Text(result.timedOut == true ? "Stopped: it took too long"
                             : result.ok ? "Finished"
                             : "Failed (exit \(result.exitCode.map(String.init) ?? "?"))")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if let seconds = result.seconds {
                            Text(String(format: "%.1f s", seconds)).foregroundStyle(.secondary)
                        }
                    }
                    Text(output.isEmpty ? "No output." : output)
                        .font(NexFont.mono)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(Spacing.md)
            }
            .nexCanvas()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { ShareLink(item: output) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct CommandsPage: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var commands: CommandStore
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var terminal: TerminalStore
    @State private var draft: CommandDraft?
    @State private var deleting: CommandInfo?
    @State private var newSchedule = false
    @State private var search = ""

    var body: some View {
        Page {
            if connection.linkState.isConnected {
                commandsCard
            } else {
                OfflineCard()
            }
        } trailing: {
            if connection.linkState.isConnected {
                schedulesCard
                historyCard
            }
        }
        .refreshable { await load() }
        .task(id: connection.linkState.isConnected) { await load() }
        .sheet(item: $draft) { CommandEditor(draft: $0).modifier(SheetLook()) }
        .sheet(isPresented: $newSchedule) { ScheduleEditor().modifier(SheetLook()) }
        .confirmationDialog("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting) { command in
                Button("Delete", role: .destructive) { delete(command) }
            } message: { _ in
                Text("Schedules that use it stop running.")
            }
    }

    private func load() async {
        guard connection.linkState.isConnected else { return }
        await commands.refresh()
        await commands.refreshSchedules()
        await commands.refreshHistory()
        if !terminal.loaded { await terminal.refresh() }
    }

    private var commandsCard: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            CardHeader(title: "Saved commands") {
                if commands.canEdit {
                    Button { edit(CommandDraft()) } label: {
                        Label("New", systemImage: "plus")
                    }
                    .font(.subheadline)
                }
            }
            if let error = commands.configError { Notice(text: error) }
            if commands.commands.isEmpty {
                Text(commands.isLoading ? "Loading" : "No commands yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44)
            }
            if commands.commands.count > 6 {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $search).autocorrectionDisabled().textInputAutocapitalization(.never)
                    if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.accessibilityLabel("Clear the search") }
                }
                .padding(.horizontal, Spacing.sm)
                .frame(minHeight: 40)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: Radii.chip, style: .continuous))
            }
            ForEach(commands.commands.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || ($0.command ?? "").localizedCaseInsensitiveContains(search) }) { command in
                HStack(spacing: Spacing.xs) {
                    RunCommandButton(command: command) { running in
                        HStack(spacing: Spacing.sm) {
                            Group {
                                if running {
                                    ProgressView()
                                } else {
                                    Image(systemName: "play.fill").foregroundStyle(Theme.accent)
                                }
                            }
                            .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(command.name).font(.body.weight(.medium))
                                if let text = command.command {
                                    Text(text)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    menu(command)
                }
                if command.id != commands.commands.last?.id { Divider() }
            }
            if !commands.canEdit {
                Notice(level: "info", text: "Editing is off on the laptop. Set \"commands_editable\": true in bridge/config.json and restart the bridge to allow it.")
            }
        }
        .nexCard()
    }

    private func menu(_ command: CommandInfo) -> some View {
        let pinned = settings.pinnedCommands.contains(command.id)
        return Menu {
            Button(pinned ? "Remove from Home" : "Pin to Home",
                   systemImage: pinned ? "pin.slash" : "pin") {
                settings.togglePin(command.id)
            }
            if let text = command.command {
                Button("Type it in the terminal", systemImage: "terminal") { router.terminalDraft = text }
                Button("Run in a new terminal", systemImage: "play.rectangle") { runInTerminal(command, text) }
            }
            if commands.canEdit {
                Button("Edit", systemImage: "pencil") { edit(CommandDraft(existing: command)) }
                Button("Duplicate", systemImage: "plus.square.on.square") {
                    var copy = CommandDraft(existing: command)
                    copy.existingID = nil
                    copy.name += " (2)"
                    edit(copy)
                }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = command }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Options for \(command.name)")
    }

    /// With a console of its own: it can ask questions and has no time limit.
    private func runInTerminal(_ command: CommandInfo, _ text: String) {
        Task {
            guard await terminal.unlock() else { return }
            do {
                // Saved commands are written for cmd.
                try await terminal.open(shell: terminal.shells.contains { $0.id == "cmd" } ? "cmd" : nil,
                                        cwd: command.cwd, name: command.name, command: text)
                router.terminalDraft = ""
            } catch { toaster.show(error) }
        }
    }

    private func edit(_ value: CommandDraft) {
        Task {
            if await BiometricGate.allow("Edit commands on the laptop") { draft = value }
        }
    }

    private func delete(_ command: CommandInfo) {
        Task {
            guard await BiometricGate.allow("Delete a command") else { return }
            do {
                try await commands.remove(id: command.id)
                settings.pinnedCommands.removeAll { $0 == command.id }
            } catch {
                toaster.show(error)
            }
        }
    }

    private var schedulesCard: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            CardHeader(title: "Schedules") {
                Button { newSchedule = true } label: { Label("New", systemImage: "plus") }
                    .font(.subheadline)
                    .disabled(commands.commands.isEmpty)
            }
            if let error = commands.schedulesError { Notice(text: error) }
            if commands.schedules.isEmpty {
                Text("Run a saved command by itself, for example every night at 3.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(commands.schedules) { ScheduleRow(schedule: $0) }
        }
        .nexCard()
    }

    @ViewBuilder
    private var historyCard: some View {
        if !commands.history.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                CardHeader(title: "Last runs")
                ForEach(commands.history.prefix(8), id: \.entryId) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        StateDot(state: entry.ok ? "good" : "bad", size: 7)
                        Text(entry.name).font(.subheadline)
                        Spacer(minLength: Spacing.xs)
                        Text(Format.ago(entry.at)).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(entry.ok ? "worked" : "failed")
                }
            }
            .nexCard()
        }
    }
}

private struct ScheduleRow: View {
    let schedule: ScheduleInfo
    @EnvironmentObject private var commands: CommandStore
    @EnvironmentObject private var toaster: Toaster

    var body: some View {
        HStack {
            Toggle(isOn: Binding(get: { schedule.enabled }, set: { on in
                work { try await commands.setScheduleEnabled(id: schedule.id, enabled: on) }
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(schedule.missingCommand == true ? "Deleted command"
                         : (schedule.commandName ?? schedule.commandId))
                        .font(.body.weight(.medium))
                    Text(ScheduleText.describe(schedule))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if schedule.lastOk == false {
                        Text("The last run failed").font(.caption).foregroundStyle(Theme.danger)
                    }
                }
            }
            Menu {
                Button("Run now", systemImage: "play") {
                    Task {
                        _ = await commands.run(id: schedule.commandId)
                        if let error = commands.error { toaster.show(error, failed: true) } else {
                            let good = commands.lastResult?.ok ?? true
                            toaster.show("\(schedule.commandName ?? "It") \(good ? "is done" : "failed")", failed: !good)
                        }
                    }
                }
                .disabled(schedule.missingCommand == true)
                Button("Delete", systemImage: "trash", role: .destructive) {
                    work { try await commands.removeSchedule(id: schedule.id) }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Schedule options")
        }
        .frame(minHeight: 52)
    }

    private func work(_ action: @escaping () async throws -> Void) {
        Task {
            do { try await action() } catch { toaster.show(error) }
        }
    }
}

enum ScheduleText {
    static func describe(_ schedule: ScheduleInfo) -> String {
        var text: String
        switch schedule.mode {
        case "interval":
            let minutes = schedule.everyMinutes ?? 60
            text = minutes % 60 == 0
                ? (minutes == 60 ? "Every hour" : "Every \(minutes / 60) hours")
                : "Every \(minutes) minutes"
        case "weekly":
            let names = Calendar.current.weekdaySymbols
            let day = schedule.day ?? 0
            text = "\(names.indices.contains(day) ? names[day] : "Weekly") at \(schedule.at ?? "?")"
        default:
            text = "Every day at \(schedule.at ?? "?")"
        }
        if schedule.enabled, let next = schedule.nextRun {
            text += ", next " + Date(timeIntervalSince1970: next)
                .formatted(date: .abbreviated, time: .shortened)
        }
        return text
    }
}

struct CommandEditor: View {
    @State var draft: CommandDraft
    @EnvironmentObject private var commands: CommandStore
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    private var valid: Bool {
        !draft.name.trimmingCharacters(in: .whitespaces).isEmpty
            && !draft.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $draft.name)
                    TextField("Command", text: $draft.command, axis: .vertical)
                        .font(NexFont.mono)
                        .lineLimit(2...10)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text("Saved commands run in cmd. Start with “powershell -Command” for PowerShell.")
                }
                Section {
                    TextField("Folder (optional)", text: $draft.cwd)
                        .font(NexFont.mono)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Stepper("Stop after \(draft.timeoutS) s", value: $draft.timeoutS,
                            in: 5...600, step: 5)
                    Toggle("Ask before running", isOn: $draft.confirm)
                }
                if let error { Notice(level: "bad", text: error) }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle(draft.existingID == nil ? "New command" : "Edit command")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            do {
                                try await commands.save(draft: draft)
                                Haptics.success()
                                dismiss()
                            } catch {
                                if !error.isCancelled { self.error = error.localizedDescription }
                            }
                        }
                    }
                    .disabled(!valid || commands.isManaging)
                }
            }
        }
    }
}

private struct ScheduleEditor: View {
    @EnvironmentObject private var commands: CommandStore
    @Environment(\.dismiss) private var dismiss
    @State private var commandID = ""
    @State private var mode = "daily"
    @State private var minutes = 60
    @State private var time = ClockTime.date("03:00")
    @State private var day = 1
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Picker("Command", selection: $commandID) {
                    ForEach(commands.commands) { Text($0.name).tag($0.id) }
                }
                Section {
                    Picker("Repeat", selection: $mode) {
                        Text("Every day").tag("daily")
                        Text("Every week").tag("weekly")
                        Text("Every few minutes").tag("interval")
                    }
                    if mode == "interval" {
                        Stepper("Every \(minutes) minutes", value: $minutes, in: 5...1440, step: 5)
                    } else {
                        if mode == "weekly" {
                            Picker("Day", selection: $day) {
                                ForEach(0..<7, id: \.self) { index in
                                    Text(Calendar.current.weekdaySymbols[index]).tag(index)
                                }
                            }
                        }
                        DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                    }
                } footer: {
                    Text(mode == "interval"
                         ? "The first run starts right away. It runs without asking, as long as the bridge is on."
                         : "The laptop's clock counts. It runs without asking, as long as the bridge is on.")
                }
                if let error { Notice(level: "bad", text: error) }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("New schedule")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { commandID = commands.commands.first?.id ?? "" }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add", action: add)
                        .disabled(commandID.isEmpty || commands.isManaging)
                }
            }
        }
    }

    private func add() {
        Task {
            do {
                try await commands.addSchedule(
                    commandId: commandID, mode: mode,
                    everyMinutes: mode == "interval" ? minutes : nil,
                    at: mode == "interval" ? nil : ClockTime.text(time),
                    day: mode == "weekly" ? day : nil)
                Haptics.success()
                dismiss()
            } catch {
                if !error.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

enum CommandText {
    /// Wraps a PowerShell line so that cmd runs it unchanged.
    static func forCmd(_ powershell: String) -> String {
        "powershell -NoProfile -Command \""
            + powershell.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

struct RoundIcon: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    let tint: Color

    func body(content: Content) -> some View {
        content
            .font(.system(size: 15, weight: .bold))
            .foregroundStyle(Theme.onAccent)
            .frame(width: 40, height: 40)
            .background(isEnabled ? tint : Color.secondary.opacity(0.5), in: Circle())
    }
}
