import SwiftUI

/// Versions of everything on the laptop, a check for new ones, and an
/// update button for each with live progress.
struct UpdatesView: View {
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var terminal: TerminalStore
    @State private var asking: Ask?

    /// What the confirmation is about: one component or all of them.
    private struct Ask: Identifiable {
        var components: [UpdateComponent]
        var id: String { components.map(\.id).joined(separator: "+") }
        var title: String {
            components.count == 1 ? "Update \(components[0].name)?" : "Update all \(components.count)?"
        }
    }

    private var state: UpdatesState? { laptop.updates }
    private var working: Bool { state?.job?.running == true }

    var body: some View {
        List {
            if let job = state?.job { UpdateJobSection(job: job) }
            Section {
                ForEach(state?.components ?? []) { component in
                    UpdateRow(component: component, busy: working || state?.checking == true) {
                        asking = Ask(components: [component])
                    }
                }
                Button(action: check) {
                    if state?.checking == true {
                        HStack(spacing: Spacing.xs) {
                            ProgressView()
                            Text("Checking Basalt, Hermes and the bridge")
                        }
                    } else {
                        Text("Check for updates")
                    }
                }
                .disabled(working || state?.checking == true || !connection.linkState.isConnected)
                if let available = state?.available, available.count > 1 {
                    Button("Update all") { asking = Ask(components: available) }
                        .disabled(working || state?.checking == true)
                }
            } footer: {
                if let checked = state?.checkedAt {
                    Text("Last checked \(Format.ago(checked)). The laptop also looks once a day.")
                } else {
                    Text("Not checked yet.")
                }
            }
            .listRowBackground(Theme.surface)
            Section {
                LabeledContent("This app", value: Versioning.appVersionBuild)
            } footer: {
                Text("The app itself you install as before.")
            }
            .listRowBackground(Theme.surface)
        }
        .refreshable { await laptop.refreshUpdates() }
        .task {
            await laptop.refreshUpdates()
            if laptop.status?.terminalEnabled == true { await terminal.refresh() }
            if laptop.updates?.checkedAt == nil { check() }
        }
        .confirmationDialog(asking?.title ?? "", isPresented: Binding(
            get: { asking != nil }, set: { if !$0 { asking = nil } }),
            titleVisibility: .visible, presenting: asking) { ask in
                Button("Update") { install(ask.components.map(\.id)) }
            } message: { ask in
                Text((ask.components.map(Self.explain) + [terminals(ask)].compactMap { $0 }).joined(separator: "\n\n"))
            }
    }

    /// The terminals live in the bridge.
    private func terminals(_ ask: Ask) -> String? {
        guard ask.components.contains(where: { $0.id == "bridge" }), !terminal.terminals.isEmpty else { return nil }
        let busy = terminal.terminals.filter(\.busy).count
        return "Your open terminals end with it" + (busy == 0 ? "." : ", also the \(busy == 1 ? "command that is" : "\(busy) commands that are") running in them.")
    }

    static func explain(_ component: UpdateComponent) -> String {
        switch component.id {
        case "basalt":
            var text = "The model is off for a minute or two while the new version loads. If it doesn't work, your current version comes back by itself."
            if !component.reports.isEmpty {
                let count = component.reports.count
                text = "\(count == 1 ? "One open bug report names" : "\(count) open bug reports name") this version. Have a look at them first.\n\n" + text
            }
            return text
        case "hermes":
            return "The Hermes services stop during the update, so running agent work is interrupted. Hermes can't go back to an older version by itself."
        default:
            return "The bridge restarts, and the app reconnects after a few seconds. If the new version doesn't run properly, the old one comes back by itself."
        }
    }

    private func check() {
        Task {
            do { try await laptop.checkForUpdates() } catch { toaster.show(error) }
        }
    }

    private func install(_ ids: [String]) {
        Task {
            guard await BiometricGate.allow("Install updates on the laptop") else { return }
            do { try await laptop.install(ids) } catch { toaster.show(error) }
        }
    }
}

private struct UpdateRow: View {
    let component: UpdateComponent
    let busy: Bool
    let onUpdate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(component.name).font(.body.weight(.semibold))
                Spacer()
                Text(component.current ?? "–")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                StateDot(state: UpdateWords.level(component), size: 7)
                Text(UpdateWords.status(component)).font(.subheadline)
                if component.state == "available", let size = component.size {
                    Text("\(size / 1_000_000) MB").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !component.detail.isEmpty {
                Text(component.detail).font(.caption).foregroundStyle(.secondary)
            }
            if !component.reports.isEmpty {
                DisclosureGroup {
                    ForEach(component.reports, id: \.self) { report in
                        if let url = report.url.flatMap(URL.init(string:)) {
                            Link(report.title, destination: url).font(.caption)
                        } else {
                            Text(report.title).font(.caption)
                        }
                    }
                } label: {
                    Notice(text: component.reports.count == 1
                           ? "1 open bug report about this version"
                           : "\(component.reports.count) open bug reports about this version")
                }
            }
            if !component.notes.isEmpty && component.state == "available" {
                DisclosureGroup("What's new") {
                    MarkdownView(blocks: MarkdownParser.parse(component.notes),
                                 bodyFontSize: 13, codeFontSize: 12)
                }
                .font(.subheadline)
            }
            // "unknown" too: the check may be unclear while the update works.
            if component.state == "available"
                || (component.state == "unknown" && component.id == "hermes") {
                Button(component.state == "available" ? "Update" : "Update anyway", action: onUpdate)
                    .buttonStyle(.nexSecondary)
                    .disabled(busy)
            }
        }
        .padding(.vertical, 4)
    }
}

enum UpdateWords {
    static func status(_ component: UpdateComponent) -> String {
        switch component.state {
        case "current": "Up to date"
        case "available": component.latest.map { "\($0) available" } ?? "Update available"
        case "missing": "Not found"
        default: "Could not tell"
        }
    }

    static func level(_ component: UpdateComponent) -> String {
        switch component.state {
        case "current": "ok"
        case "available": component.reports.isEmpty ? "working" : "warn"
        default: "unknown"
        }
    }
}

private struct UpdateJobSection: View {
    let job: UpdateJob
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var toaster: Toaster

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                if job.running {
                    HStack(alignment: .firstTextBaseline) {
                        Text(job.currentStep?.title ?? "Working").font(NexFont.heading)
                        Spacer()
                        Text(job.progress.formatted(.percent.precision(.fractionLength(0))))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    MeterBar(value: job.progress)
                        .accessibilityHidden(false)
                        .accessibilityLabel("Progress")
                        .accessibilityValue(job.progress.formatted(.percent.precision(.fractionLength(0))))
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        StateDot(state: job.ok == true ? "ok" : "bad")
                        Text(job.message.isEmpty ? (job.ok == true ? "Done" : "It did not work")
                                                 : job.message)
                            .font(.subheadline)
                            .textSelection(.enabled)
                    }
                }
                ForEach(job.steps) { step in
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        StateDot(state: step.state, size: 7)
                        Text(step.title)
                            .font(.subheadline)
                            .foregroundStyle(step.state == "pending" || step.state == "skipped"
                                             ? Color.secondary : Color.primary)
                        Spacer(minLength: Spacing.xs)
                        Text(step.state == "skipped" ? "skipped" : step.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .accessibilityElement(children: .combine)
                }
                if job.running && job.canCancel {
                    Button("Cancel") {
                        Task {
                            do { try await laptop.cancelInstall() } catch { toaster.show(error) }
                        }
                    }
                    .buttonStyle(.nexSecondary)
                }
            }
            .padding(.vertical, 6)
        } header: {
            Text(job.running ? "Updating" : "Last update"
                 + (job.finished.map { ", \(Format.ago($0))" } ?? ""))
        } footer: {
            if job.running { Text("You can close the app. The laptop carries on.") }
        }
        .listRowBackground(Theme.surface)
    }
}

/// Control: every version at a glance.
struct VersionsCard: View {
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "Versions")
            if let job = laptop.updates?.job, job.running {
                Text(job.currentStep?.title ?? "Updating").font(.subheadline)
                MeterBar(value: job.progress)
            }
            ForEach(laptop.updates?.components ?? []) { component in
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    StateDot(state: UpdateWords.level(component), size: 7)
                    Text(component.name)
                    Text(component.current ?? "–").foregroundStyle(.secondary).monospacedDigit()
                    Spacer(minLength: Spacing.xs)
                    Text(UpdateWords.status(component))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
            }
            Button("Updates") { router.openSettings(.update) }
                .buttonStyle(.nexSecondary)
        }
        .nexCard()
        .task { await laptop.refreshUpdates() }
    }
}

/// Home: only there while something is new or being installed.
struct UpdatesHomeCard: View {
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        if let job = laptop.updates?.job, job.running {
            card(title: "Updating") {
                Text(job.currentStep?.title ?? "Working").font(.subheadline)
                MeterBar(value: job.progress)
            }
        } else if let available = laptop.updates?.available, !available.isEmpty {
            card(title: available.count == 1 ? "Update available" : "Updates available") {
                ForEach(available) { component in
                    Text("\(component.name) \(component.latest ?? "")").font(.subheadline)
                }
            }
        }
    }

    private func card<Content: View>(title: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        Button { router.openSettings(.update) } label: {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                CardHeader(title: title) {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                content()
            }
            .nexCard()
        }
        .buttonStyle(.plain)
    }
}
