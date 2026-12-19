import SwiftUI

// MARK: - CommandsView (M19 saved commands + M20 management)

/// Saved commands from the laptop's commands.json shown as buttons.
/// Tapping sends only the command's id (never the text) and shows the
/// output here. Commands flagged "confirm" ask first.
/// M20: create/edit/delete from the phone, scheduled runs and the
/// recent-runs history live here too.
struct CommandsView: View {
    @EnvironmentObject private var commandStore: CommandStore
    @State private var confirming: CommandInfo?
    @State private var editorDraft: CommandDraft?
    @State private var showScheduleEditor = false
    @State private var deletingCommand: CommandInfo?

    var body: some View {
        NavigationStack {
            Group {
                if let error = commandStore.error, commandStore.commands.isEmpty {
                    EmptyStateView(systemImage: "wifi.exclamationmark",
                                   title: "Can't reach the bridge",
                                   message: error,
                                   actionTitle: "Try again",
                                   action: { Task { await commandStore.refresh() } })
                } else {
                    content
                }
            }
            .navigationTitle("Commands")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            openEditor(CommandDraft())
                        } label: {
                            Label("New command…", systemImage: "plus")
                        }
                        .disabled(!commandStore.canEdit)
                        Button {
                            showScheduleEditor = true
                        } label: {
                            Label("New schedule…", systemImage: "calendar.badge.plus")
                        }
                        Divider()
                        Button {
                            Task { await refreshAll() }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "plus.circle")
                    }
                    .accessibilityLabel("Add or refresh")
                }
            }
        }
        .onAppear { Task { await refreshAll() } }
        .alert(item: $confirming) { command in
            Alert(
                title: Text("Run \"\(command.name)\"?"),
                message: Text("This runs on your laptop. Timeout: \(command.timeoutS) seconds."),
                primaryButton: .destructive(Text("Run")) {
                    Task { await commandStore.run(id: command.id) }
                },
                secondaryButton: .cancel()
            )
        }
        .alert(item: $deletingCommand) { command in
            Alert(
                title: Text("Delete \"\(command.name)\"?"),
                message: Text("The command is removed from the laptop's commands.json. Its run history stays."),
                primaryButton: .destructive(Text("Delete")) {
                    Task { try? await commandStore.remove(id: command.id) }
                },
                secondaryButton: .cancel()
            )
        }
        .sheet(item: $editorDraft) { draft in
            CommandEditorSheet(draft: draft)
        }
        .sheet(isPresented: $showScheduleEditor) {
            ScheduleEditorSheet()
        }
    }

    private func refreshAll() async {
        await commandStore.refresh()
        await commandStore.refreshHistory()
        await commandStore.refreshSchedules()
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: Spacing.md) {
                if let configError = commandStore.configError {
                    GlassCard {
                        Label(configError, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.warning)
                    }
                }
                if !commandStore.canEdit {
                    // M21 bug 1: the laptop-side gate, explained.
                    GlassCard {
                        Label {
                            Text("Command editing is off on the laptop. Turning the terminal off also turns command editing off — running saved commands still works. Set \"commands_editable\": true in bridge/config.json (and restart the bridge) to allow editing without the terminal.")
                                .font(.footnote)
                        } icon: {
                            Image(systemName: "lock")
                        }
                        .foregroundStyle(Theme.warning)
                    }
                }
                buttonsSection
                if let result = commandStore.lastResult,
                   let runID = commandStore.lastRunID,
                   commandStore.commands.contains(where: { $0.id == runID }) {
                    OutputCard(result: result,
                               title: commandStore.commands
                                   .first(where: { $0.id == runID })?.name ?? "Output",
                               onClear: { commandStore.clearResult() })
                }
                schedulesSection
                historySection
            }
            .padding(.horizontal)
            .padding(.bottom, Spacing.lg)
        }
    }

    // MARK: Buttons

    /// M21 phase 3 item 6: the command editor is a dangerous action —
    /// Face ID first (when the gate is on).
    private func openEditor(_ draft: CommandDraft) {
        BiometricGate.confirm("Edit commands on the laptop?", then: {
            editorDraft = draft
        })
    }

    private var buttonsSection: some View {
        Group {
            if commandStore.commands.isEmpty {
                EmptyStateView(
                    systemImage: "scroll",
                    title: "No commands yet",
                    message: commandStore.canEdit
                        ? "Add commands to commands.json on the laptop (see commands.example.json), or create one from here."
                        : "Add commands to commands.json on the laptop (see commands.example.json). Command editing is off on the laptop — see the note above.",
                    actionTitle: commandStore.canEdit ? "New command" : nil,
                    action: { openEditor(CommandDraft()) })
            } else {
                LazyVStack(spacing: Spacing.sm) {
                    ForEach(commandStore.commands) { command in
                        CommandButton(command: command,
                                      running: commandStore.runningID == command.id,
                                      onTap: {
                                          if command.confirm {
                                              confirming = command
                                          } else {
                                              Task { await commandStore.run(id: command.id) }
                                          }
                                      },
                                      // M21 bug 1: no edit/delete when
                                      // the laptop gate is off. M21
                                      // phase 3 item 6: the command
                                      // editor is a dangerous action —
                                      // Face ID first (when the gate
                                      // is on).
                                      onEdit: commandStore.canEdit ? {
                                          openEditor(CommandDraft(
                                              existing: command))
                                      } : nil,
                                      onDelete: commandStore.canEdit ? {
                                          BiometricGate.confirm(
                                              "Delete \"\(command.name)\"?",
                                              then: {
                                                  deletingCommand = command
                                              })
                                      } : nil)
                    }
                }
            }
        }
    }

    // MARK: Schedules (M20)

    private var schedulesSection: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.sm) {
                Label("Schedules", systemImage: "calendar")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Button {
                    showScheduleEditor = true
                } label: {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel("New schedule")
            }
            if let schedulesError = commandStore.schedulesError {
                Text(schedulesError)
                    .font(.caption)
                    .foregroundStyle(Theme.warning)
            }
            if commandStore.schedules.isEmpty {
                Text("No scheduled runs yet. A schedule runs a saved command on the laptop automatically — every N minutes, daily at a time, or weekly on a day.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                LazyVStack(spacing: Spacing.sm) {
                    ForEach(commandStore.schedules) { schedule in
                        ScheduleRow(schedule: schedule,
                                    onToggle: { enabled in
                                        Task {
                                            try? await commandStore.setScheduleEnabled(
                                                id: schedule.id, enabled: enabled)
                                        }
                                    },
                                    onDelete: {
                                        Task {
                                            try? await commandStore
                                                .removeSchedule(id: schedule.id)
                                        }
                                    })
                    }
                }
            }
        }
    }

    // MARK: Recent runs (M20)

    private var historySection: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.sm) {
                Label("Recent runs", systemImage: "clock")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Button {
                    Task { await commandStore.refreshHistory() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel("Refresh history")
            }
            if commandStore.history.isEmpty {
                Text("No runs recorded yet. The laptop keeps the last 50 saved-command runs in memory (they clear when the bridge restarts).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                LazyVStack(spacing: Spacing.xs) {
                    // entryId, not id: the same command can appear
                    // several times in the history.
                    ForEach(commandStore.history, id: \.entryId) { entry in
                        HistoryRow(entry: entry)
                    }
                }
            }
        }
    }
}

// MARK: - CommandButton

private struct CommandButton: View {
    let command: CommandInfo
    let running: Bool
    let onTap: () -> Void
    /// M20: long-press actions (nil when offline management is pointless).
    var onEdit: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil

    var body: some View {
        Button(action: {
            Haptics.tap()
            onTap()
        }) {
            HStack(spacing: Spacing.sm) {
                Image(systemName: command.confirm
                      ? "questionmark.circle" : "play.circle")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(command.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(command.confirm
                         ? "asks before running · \(command.timeoutS)s timeout"
                         : "\(command.timeoutS)s timeout")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if running {
                    ProgressView()
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(Spacing.md)
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: Radii.card,
                                            style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .disabled(running)
        .contextMenu {
            if let onEdit {
                Button {
                    Haptics.tap()
                    onEdit()
                } label: {
                    Label("Edit…", systemImage: "pencil")
                }
            }
            if let onDelete {
                Button(role: .destructive) {
                    Haptics.tap()
                    onDelete()
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        .accessibilityLabel("\(command.name)\(command.confirm ? ", asks before running" : "")")
    }
}

// MARK: - CommandEditorSheet (M20)

/// Create/edit a saved command. Saves through CommandStore (POST/PUT
/// /v1/commands); the bridge writes commands.json on the laptop.
private struct CommandEditorSheet: View {
    @EnvironmentObject private var commandStore: CommandStore
    @Environment(\.dismiss) private var dismiss

    let draft: CommandDraft
    @State private var name: String
    @State private var command: String
    @State private var cwd: String
    @State private var timeoutS: Double
    @State private var confirm: Bool
    @State private var saving = false
    @State private var saveError: String?

    init(draft: CommandDraft) {
        self.draft = draft
        _name = State(initialValue: draft.name)
        _command = State(initialValue: draft.command)
        _cwd = State(initialValue: draft.cwd)
        _timeoutS = State(initialValue: Double(draft.timeoutS))
        _confirm = State(initialValue: draft.confirm)
    }

    private var isNew: Bool { draft.existingID == nil }

    var body: some View {
        NavigationStack {
            Form {
                Section("Command") {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                    TextField("Shell command", text: $command, axis: .vertical)
                        .lineLimit(1...4)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                    TextField("Working folder (optional)", text: $cwd)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("Behaviour") {
                    Stepper("Timeout: \(Int(timeoutS)) s",
                            value: $timeoutS, in: 1...600, step: 5)
                    Toggle("Ask before running", isOn: $confirm)
                }
                Section {
                    Text("Runs on the laptop through the bridge. When it runs, only the command's id travels — the text above stays on the laptop.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let saveError {
                    Section {
                        Label(saveError, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.danger)
                    }
                }
            }
            .navigationTitle(isNew ? "New command" : "Edit command")
            .navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(!canSave || saving)
                }
            }
        }
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !command.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func save() async {
        saving = true
        saveError = nil
        var updated = draft
        updated.name = name
        updated.command = command
        updated.cwd = cwd
        updated.timeoutS = Int(timeoutS)
        updated.confirm = confirm
        do {
            try await commandStore.save(draft: updated)
            Haptics.success()
            dismiss()
        } catch {
            saveError = (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription
        }
        saving = false
    }
}

// MARK: - ScheduleEditorSheet (M20)

/// Create a schedule: which saved command runs, and when
/// (every N minutes / daily at a time / weekly on a day).
private struct ScheduleEditorSheet: View {
    @EnvironmentObject private var commandStore: CommandStore
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case interval, daily, weekly
        var id: String { rawValue }
        var label: String {
            switch self {
            case .interval: "Every N minutes"
            case .daily: "Daily at a time"
            case .weekly: "Weekly on a day"
            }
        }
    }

    @State private var mode: Mode = .interval
    @State private var commandId = ""
    @State private var everyMinutes = 60
    @State private var atTime = Date()
    @State private var day = 1
    @State private var saving = false
    @State private var saveError: String?

    private let dayNames = ["Sunday", "Monday", "Tuesday", "Wednesday",
                            "Thursday", "Friday", "Saturday"]

    private var atString: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: atTime)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Command") {
                    Picker("Runs", selection: $commandId) {
                        Text("Choose…").tag("")
                        ForEach(commandStore.commands) { command in
                            Text(command.name).tag(command.id)
                        }
                    }
                    if commandStore.commands.isEmpty {
                        Text("No saved commands yet — create one first.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("When") {
                    Picker("Mode", selection: $mode) {
                        ForEach(Mode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    switch mode {
                    case .interval:
                        Stepper("Every \(everyMinutes) min",
                                value: $everyMinutes, in: 1...1440, step: 5)
                    case .daily:
                        DatePicker("At", selection: $atTime,
                                   displayedComponents: .hourAndMinute)
                    case .weekly:
                        Picker("Day", selection: $day) {
                            ForEach(dayNames.indices, id: \.self) { index in
                                Text(dayNames[index]).tag(index)
                            }
                        }
                        DatePicker("At", selection: $atTime,
                                   displayedComponents: .hourAndMinute)
                    }
                }
                if let saveError {
                    Section {
                        Label(saveError, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.danger)
                    }
                }
            }
            .navigationTitle("New schedule")
            .navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { Task { await save() } }
                        .disabled(commandId.isEmpty || saving)
                }
            }
            .onAppear {
                if commandId.isEmpty {
                    commandId = commandStore.commands.first?.id ?? ""
                }
            }
        }
    }

    private func save() async {
        saving = true
        saveError = nil
        do {
            switch mode {
            case .interval:
                try await commandStore.addSchedule(commandId: commandId,
                                                   mode: "interval",
                                                   everyMinutes: everyMinutes,
                                                   at: nil, day: nil)
            case .daily:
                try await commandStore.addSchedule(commandId: commandId,
                                                   mode: "daily",
                                                   everyMinutes: nil,
                                                   at: atString, day: nil)
            case .weekly:
                try await commandStore.addSchedule(commandId: commandId,
                                                   mode: "weekly",
                                                   everyMinutes: nil,
                                                   at: atString, day: day)
            }
            Haptics.success()
            dismiss()
        } catch {
            saveError = (error as? BridgeError)?.errorDescription
                ?? error.localizedDescription
        }
        saving = false
    }
}

// MARK: - ScheduleRow (M20)

private struct ScheduleRow: View {
    let schedule: ScheduleInfo
    let onToggle: (Bool) -> Void
    let onDelete: () -> Void
    @State private var showDeleteConfirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.sm) {
                Image(systemName: "calendar")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(schedule.commandName ?? schedule.commandId)
                        .font(.body.weight(.semibold))
                    Text(describe)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if schedule.enabled, let next = schedule.nextRun {
                        Text("Next: \(Self.shortDate(next))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if schedule.missingCommand == true {
                        Text("Command was deleted — this schedule stays skipped until it points at an existing command.")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.warning)
                    }
                }
                Spacer(minLength: 0)
                Toggle("", isOn: Binding(get: { schedule.enabled },
                                         set: { onToggle($0) }))
                    .labelsHidden()
                Button(action: { showDeleteConfirm = true }) {
                    Image(systemName: "trash")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete schedule")
            }
            if let lastOk = schedule.lastOk {
                HStack(spacing: 6) {
                    PillBadge(text: lastOk ? "last run ok" : "last run failed",
                              systemImage: lastOk ? "checkmark.circle.fill"
                                                  : "xmark.circle.fill",
                              tint: lastOk ? Theme.success : Theme.danger)
                    if let at = schedule.lastRun {
                        Text(timeAgo(at))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(Spacing.md)
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: Radii.card,
                                         style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
                .strokeBorder(Theme.cardStroke, lineWidth: 1)
        }
        .confirmationDialog("Delete this schedule?",
                            isPresented: $showDeleteConfirm) {
            Button("Delete schedule", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        }
    }

    private var describe: String {
        switch schedule.mode {
        case "interval":
            if let minutes = schedule.everyMinutes {
                return (minutes >= 60 && minutes % 60 == 0)
                    ? "Every \(minutes / 60) h"
                    : "Every \(minutes) min"
            }
            return "Every interval"
        case "daily":
            return "Daily at \(schedule.at ?? "--:--")"
        case "weekly":
            let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
            let dayName: String = {
                guard let day = schedule.day, days.indices.contains(day)
                else { return "?" }
                return days[day]
            }()
            return "Weekly on \(dayName) at \(schedule.at ?? "--:--")"
        default:
            return schedule.mode
        }
    }

    static func shortDate(_ timestamp: Double) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    private func timeAgo(_ timestamp: Double) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: Date(timeIntervalSince1970: timestamp),
                                         relativeTo: Date())
    }
}

// MARK: - HistoryRow (M20)

/// One recent saved-command run. Tap to expand its output head
/// (the first 300 chars — the only part of an output the laptop keeps).
private struct HistoryRow: View {
    let entry: CommandHistoryEntry
    @State private var expanded = false

    var body: some View {
        Button {
            withAnimation(.snappy) { expanded.toggle() }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: entry.ok
                          ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(entry.ok ? Theme.success : Theme.danger)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        HStack(spacing: 6) {
                            Text(timeAgo(entry.at))
                            if let seconds = entry.seconds {
                                Text("· \(String(format: "%.1f", seconds)) s")
                            }
                            if let exit = entry.exitCode, !entry.ok {
                                Text("· exit \(exit)")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if expanded, let head = entry.outputHead, !head.isEmpty {
                    Text(head)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            }
            .padding(Spacing.sm)
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: Radii.card,
                                             style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func timeAgo(_ timestamp: Double) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: Date(timeIntervalSince1970: timestamp),
                                         relativeTo: Date())
    }
}

// MARK: - OutputCard (shared with Terminal)

struct OutputCard: View {
    let result: ShellResult
    let title: String
    var onClear: (() -> Void)? = nil

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack {
                    Label(title, systemImage: "terminal")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    HStack(spacing: 6) {
                        if result.timedOut == true {
                            PillBadge(text: "timed out",
                                      systemImage: "clock.badge.exclamationmark",
                                      tint: Theme.warning)
                        } else if result.ok {
                            PillBadge(text: "ok",
                                      systemImage: "checkmark.circle.fill",
                                      tint: Theme.success)
                        } else {
                            PillBadge(text: "exit \(result.exitCode.map(String.init) ?? "?")",
                                      systemImage: "xmark.circle.fill",
                                      tint: Theme.danger)
                        }
                        if result.truncated == true {
                            PillBadge(text: "trimmed", tint: Theme.warning)
                        }
                        // M20: share the output (Commands + Terminal).
                        ShareLink(item: result.output ?? "") {
                            Label("Share output",
                                  systemImage: "square.and.arrow.up")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Share output")
                        if let onClear {
                            Button(action: onClear) {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear output")
                        }
                    }
                }
                ScrollView {
                    Text(result.output ?? "(no output)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 240)
                .padding(8)
                .background(.quaternary.opacity(0.4),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                if let seconds = result.seconds {
                    Text("ran in \(String(format: "%.1f", seconds)) s")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}