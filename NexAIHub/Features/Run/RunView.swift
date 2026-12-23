import SwiftUI
import UIKit

/// Saved commands, schedules and the terminal.
struct RunView: View {
    private enum Part: String, CaseIterable, Identifiable {
        case commands = "Commands", terminal = "Terminal"
        var id: String { rawValue }
    }

    @EnvironmentObject private var router: AppRouter
    @State private var part: Part = .commands

    var body: some View {
        NavigationStack {
            Group {
                switch part {
                case .commands: CommandsPage()
                case .terminal: TerminalPage()
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                Picker("Show", selection: $part) {
                    ForEach(Part.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.xs)
            }
            .nexCanvas()
            .navigationTitle("Run")
            .navigationBarTitleDisplayMode(.inline)
            .modifier(RootToolbar())
        }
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
    @State private var draft: CommandDraft?
    @State private var deleting: CommandInfo?
    @State private var newSchedule = false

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
            ForEach(commands.commands) { command in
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
                Button("Open in terminal", systemImage: "terminal") { router.terminalDraft = text }
            }
            if commands.canEdit {
                Button("Edit", systemImage: "pencil") { edit(CommandDraft(existing: command)) }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = command }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Options for \(command.name)")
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

private struct CommandEditor: View {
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

// MARK: - Terminal

private struct TerminalPage: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var terminal: TerminalStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var commands: CommandStore
    @State private var input = ""
    @State private var historyIndex: Int?
    @State private var saving: CommandDraft?
    @AppStorage("terminal.timeout") private var timeout = 60
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if terminal.enabled == false {
                ScrollView { offCard.padding(Spacing.md) }
            } else if !connection.linkState.isConnected && terminal.entries.isEmpty {
                ScrollView { OfflineCard().padding(Spacing.md) }
            } else {
                session
            }
        }
        .task(id: connection.linkState.isConnected) { await terminal.refreshEnabled() }
        .onChange(of: router.terminalDraft, initial: true) { _, draft in
            guard let draft else { return }
            input = draft
            router.terminalDraft = nil
        }
        .sheet(item: $saving) { CommandEditor(draft: $0).modifier(SheetLook()) }
    }

    private var offCard: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "The terminal is off")
            Text("With it on, a paired phone can run any command on your laptop. To allow that, set this in bridge/config.json on the laptop and restart the bridge:")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("\"terminal_enabled\": true")
                .font(NexFont.mono)
                .textSelection(.enabled)
        }
        .nexCard()
    }

    private var session: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spacing.md) {
                    if terminal.entries.isEmpty {
                        Text("PowerShell on your laptop. “cd” sticks between commands.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        suggestions
                    }
                    ForEach(terminal.entries) { entryView($0) }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(Spacing.md)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: terminal.entries) { _, _ in
                proxy.scrollTo("end", anchor: .bottom)
            }
        }
        .safeAreaInset(edge: .bottom) { inputBar }
    }

    private var suggestions: some View {
        let samples = ["nvidia-smi", "Get-ChildItem", "git status",
                       "Get-Process | Sort-Object CPU -Descending | Select-Object -First 5"]
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(samples, id: \.self) { sample in
                Button { input = sample } label: {
                    Text(sample).font(NexFont.mono).lineLimit(1)
                        .padding(.horizontal, Spacing.sm)
                        .frame(minHeight: 40)
                        .background(Theme.surface, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func entryView(_ entry: TerminalStore.Entry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let folder = entry.folder {
                Text(folder)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("❯").foregroundStyle(entry.failed ? Theme.danger : Theme.accent)
                Text(entry.command).fontWeight(.semibold)
            }
            .font(NexFont.mono)
            if !entry.output.isEmpty {
                Text(entry.output)
                    .font(NexFont.mono)
                    .textSelection(.enabled)
            }
            if let status = entry.status {
                if status != "done" {
                    Text(status).font(.caption).foregroundStyle(Theme.danger)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy output", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = entry.output
            }
            Button("Use again", systemImage: "arrow.uturn.left") { input = entry.command }
            if commands.canEdit {
                Button("Save as command", systemImage: "square.and.arrow.down") {
                    var draft = CommandDraft()
                    draft.name = String(entry.command.prefix(40))
                    // Saved commands run in cmd, this one was PowerShell.
                    draft.command = CommandText.forCmd(entry.command)
                    draft.cwd = entry.folder ?? ""
                    saving = draft
                }
            }
        }
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: Spacing.xs) {
            Menu {
                Picker("Stop after", selection: $timeout) {
                    Text("1 minute").tag(60)
                    Text("10 minutes").tag(600)
                    Text("1 hour").tag(3600)
                }
                if !terminal.history.isEmpty {
                    Menu("History") {
                        ForEach(terminal.history.prefix(15), id: \.self) { item in
                            Button(item) { input = item }
                        }
                    }
                }
                Button("Clear", systemImage: "eraser") { terminal.clear() }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Terminal options")
            TextField("Command", text: $input, axis: .vertical)
                .font(NexFont.mono)
                .lineLimit(1...6)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($focused)
                .padding(.vertical, 10)
                .onSubmit(submit)
                .onKeyPress(.upArrow) { recall(1) }
                .onKeyPress(.downArrow) { recall(-1) }
                .onKeyPress(.return) {
                    submit()
                    return .handled
                }
            if terminal.running {
                Button { Task { await terminal.stop() } } label: {
                    Image(systemName: "stop.fill").modifier(RoundIcon(tint: Theme.danger))
                }
                .accessibilityLabel("Stop")
            } else {
                Button(action: submit) {
                    Image(systemName: "return").modifier(RoundIcon(tint: Theme.accent))
                }
                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Run")
            }
        }
        .padding(6)
        .nexFloating()
        .padding(.horizontal, Spacing.sm)
        .padding(.bottom, Spacing.xs)
    }

    /// Arrow keys on a hardware keyboard, newest command first.
    private func recall(_ step: Int) -> KeyPress.Result {
        guard !terminal.history.isEmpty, !input.contains("\n") else { return .ignored }
        let next = (historyIndex ?? -1) + step
        if next < 0 {
            historyIndex = nil
            input = ""
        } else if next < terminal.history.count {
            historyIndex = next
            input = terminal.history[next]
        }
        return .handled
    }

    private func submit() {
        let command = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, !terminal.running else { return }
        Task {
            guard await terminal.unlock() else { return }
            input = ""
            historyIndex = nil
            await terminal.run(command, timeout: timeout)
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
