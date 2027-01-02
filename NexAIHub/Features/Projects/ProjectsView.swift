import SwiftUI
import UIKit

private enum ProjectPlace: Hashable {
    case project(String)
    case diff(String, file: String)
    case commit(String, ProjectInfo.Commit)
    case builds(String)
    case build(String, ProjectBuild)
}

/// Every Git project on the laptop, and what state it is in.
struct ProjectsView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var path: [ProjectPlace] = []
    @State private var adding = false
    @State private var folder = ""

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let problem = store.problem { Notice(level: "bad", text: problem).listRowBackground(Theme.surface) }
                if let list = store.list {
                    if !list.git { Notice(text: "Git is not installed on the laptop.").listRowBackground(Theme.surface) }
                    ForEach(list.projects) { project in
                        NavigationLink(value: ProjectPlace.project(project.id)) { ProjectRow(project: project) }
                            .listRowBackground(Theme.surface)
                    }
                    Section {
                        ForEach(list.folders, id: \.self) { folder in
                            Label(folder, systemImage: "folder").lineLimit(1).truncationMode(.head)
                                .swipeActions { Button("Remove") { change(folder, add: false) }.tint(Theme.danger) }
                        }
                        Button { adding = true } label: { Label("Look in another folder too", systemImage: "plus.circle") }
                    } footer: {
                        Text("NexCore looks in C:\\AI\\Projects, in your usual project folders, and here.")
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay {
                if store.list == nil && store.problem == nil { ProgressView() }
            }
            .navigationTitle("Projects")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .navigationDestination(for: ProjectPlace.self) { place in
                switch place {
                case .project(let id): ProjectScreen(id: id, path: $path)
                case .diff(let id, let file): DiffScreen(title: LaptopPath.name(file)) { try await $0.projectDiff(id, file: file) }
                case .commit(let id, let commit): DiffScreen(title: String(commit.id.prefix(7))) { try await $0.projectCommit(id, commit.id) }
                case .builds(let id): BuildsScreen(id: id, path: $path)
                case .build(let id, let build): BuildScreen(id: id, build: build)
                }
            }
            .alert("Look in a folder", isPresented: $adding) {
                TextField("D:\\Code", text: $folder).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Add") { change(folder, add: true) }
                Button("Cancel", role: .cancel) {}
            }
            .loads { await store.load() }
            .refreshable { await store.load(fresh: true) }
        }
    }

    private func change(_ path: String, add: Bool) {
        Task {
            do {
                try await store.folder(path, add: add)
                folder = ""
            } catch { toaster.show(error) }
        }
    }
}

private struct ProjectRow: View {
    let project: ProjectInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(project.name).font(.body.weight(.medium))
                Spacer()
                if (project.conflicts ?? 0) > 0 {
                    Text("Conflict").foregroundStyle(Theme.danger)
                } else if let changes = project.changes, changes > 0 {
                    Text(changes == 1 ? "1 change" : "\(changes) changes").foregroundStyle(Theme.warning)
                }
            }
            HStack(spacing: Spacing.xs) {
                if let problem = project.problem {
                    Text(problem).foregroundStyle(Theme.danger).lineLimit(2)
                } else {
                    Label(project.branch ?? "", systemImage: "arrow.triangle.branch").lineLimit(1)
                    Arrows(project: project)
                    Spacer(minLength: 0)
                    if let last = project.last { Text(Format.ago(last.t)) }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(minHeight: 48)
        .accessibilityElement(children: .combine)
    }
}

/// How many commits are only here, and how many only on GitHub.
private struct Arrows: View {
    let project: ProjectInfo

    var body: some View {
        if let ahead = project.ahead, ahead > 0 {
            Text("↑\(ahead)").foregroundStyle(Theme.accent).accessibilityLabel("\(ahead) to push")
        }
        if let behind = project.behind, behind > 0 {
            Text("↓\(behind)").foregroundStyle(Theme.accent).accessibilityLabel("\(behind) to pull")
        }
    }
}

private struct CommitRow: View {
    let commit: ProjectInfo.Commit

    private var detail: String {
        let refs = commit.refs.isEmpty ? "" : ", \(commit.refs)"
        return "\(commit.author), \(Format.ago(commit.t))\(refs)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(commit.message).lineLimit(2)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

// MARK: - One project

private struct ProjectScreen: View {
    let id: String
    @Binding var path: [ProjectPlace]
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var toaster: Toaster
    @State private var error: String?
    @State private var words = ""
    /// Files that stay out of the next commit.
    @State private var without: Set<String> = []
    @State private var asking: ProjectAction?
    @State private var branching = false
    @State private var branch = ""

    private var project: ProjectInfo? {
        store.open[id] ?? store.list?.projects.first { $0.id == id }
    }
    private var busy: String? { store.busy[id] }

    var body: some View {
        page
            .alert("New branch", isPresented: $branching) {
                TextField("Name", text: $branch).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Create") { run(ProjectAction(action: "switch", branch: branch, new: true)) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Your changes come along.") }
            .confirmationDialog(asking?.action == "push" ? "Push to GitHub?" : "Set these changes aside?",
                                isPresented: $asking.isSet(), titleVisibility: .visible, presenting: asking) { action in
                Button(action.action == "push" ? "Push" : "Set aside") { run(action) }
            } message: { action in
                Text(action.action == "push" ? pushText : "The files go back to the last commit. You can bring the changes back any time.")
            }
            .loads { await load() }
            .refreshable { await load() }
    }

    private var page: some View {
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            if let project {
                head(project).listRowBackground(Theme.surface)
                if let files = project.files { changes(files).listRowBackground(Theme.surface) }
                if let aside = project.aside, !aside.isEmpty { putAside(aside).listRowBackground(Theme.surface) }
                if let commits = project.commits { history(commits).listRowBackground(Theme.surface) }
            }
        }
        .disabled(busy != nil)
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .scrollDismissesKeyboard(.interactively)
        .overlay { if project?.files == nil && error == nil { ProgressView() } }
        .navigationTitle(project?.name ?? "Project")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let project, let branches = project.branches { branchMenu(project, branches) }
            }
        }
    }

    private func putAside(_ aside: [ProjectInfo.Aside]) -> some View {
        Section("Set aside") {
            ForEach(aside) { item in
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.message).lineLimit(2)
                        Text(Format.ago(item.t)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Bring back") { run(ProjectAction(action: "bring_back", aside: item.id)) }
                        .buttonStyle(.borderless)
                }
            }
        }
    }

    private func history(_ commits: [ProjectInfo.Commit]) -> some View {
        Section("Commits") {
            ForEach(commits) { commit in
                NavigationLink(value: ProjectPlace.commit(id, commit)) { CommitRow(commit: commit) }
                    .contextMenu {
                        Button("Copy the number", systemImage: "number") { UIPasteboard.general.string = commit.id }
                    }
            }
        }
    }

    private func branchMenu(_ project: ProjectInfo, _ branches: [String]) -> some View {
        Menu {
            Section("Branch") {
                ForEach(branches.prefix(40), id: \.self) { name in
                    Button { run(ProjectAction(action: "switch", branch: name)) } label: {
                        if name == project.branch { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                    .disabled(name == project.branch)
                }
            }
            Button("New branch", systemImage: "plus") {
                branch = ""
                branching = true
            }
            Button("Copy the path", systemImage: "link") { UIPasteboard.general.string = project.path }
        } label: { Label("Branches", systemImage: "arrow.triangle.branch") }
    }

    private var pushText: String {
        let count = project?.ahead ?? 0
        let what = count == 1 ? "1 commit" : count > 1 ? "\(count) commits" : "This branch"
        return "\(what) on \(project?.branch ?? "") \(count > 1 ? "go" : "goes") to \(project?.github ?? "the server"). Others who have access can see it, and builds may start."
    }

    private func head(_ project: ProjectInfo) -> some View {
        Section {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack {
                    Label(project.branch ?? "", systemImage: "arrow.triangle.branch").font(.headline).lineLimit(1)
                    Arrows(project: project)
                    Spacer()
                    if let busy { ProgressView().accessibilityLabel(busy) }
                }
                Text(project.github ?? project.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                HStack(spacing: Spacing.xs) {
                    Button("Check") { run(ProjectAction(action: "fetch")) }
                    Button("Pull") { run(ProjectAction(action: "pull")) }
                    Button("Push") { asking = ProjectAction(action: "push") }
                        .disabled((project.ahead ?? 0) == 0 && project.upstream == true)
                }
                .buttonStyle(.nexSecondary)
            }
            .padding(.vertical, 4)
            if project.github != nil {
                NavigationLink(value: ProjectPlace.builds(id)) { Label("Builds on GitHub", systemImage: "hammer") }
            }
        }
    }

    @ViewBuilder
    private func changes(_ files: [ProjectInfo.Change]) -> some View {
        let picked = files.map(\.path).filter { !without.contains($0) }
        Section {
            if files.isEmpty { Text("Nothing changed since the last commit.").foregroundStyle(.secondary) }
            ForEach(files) { file in
                HStack(spacing: Spacing.sm) {
                    Button {
                        if without.remove(file.path) == nil { without.insert(file.path) }
                    } label: {
                        Image(systemName: without.contains(file.path) ? "circle" : "checkmark.circle.fill")
                            .foregroundStyle(without.contains(file.path) ? Color.secondary : Theme.accent)
                            .frame(width: 32, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(without.contains(file.path) ? "Not in the commit" : "In the commit")
                    NavigationLink(value: ProjectPlace.diff(id, file: file.path)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LaptopPath.name(file.path)).lineLimit(1)
                            Text("\(file.what), \(file.path)").font(.caption).lineLimit(1).truncationMode(.head)
                                .foregroundStyle(file.what == "conflict" ? Theme.danger : Color.secondary)
                        }
                    }
                }
            }
            if !files.isEmpty {
                TextField("What did you change?", text: $words, axis: .vertical).lineLimit(1...4)
                HStack(spacing: Spacing.xs) {
                    Button("Set aside") { asking = ProjectAction(action: "aside", files: picked) }.buttonStyle(.nexSecondary)
                    Button(picked.count == files.count ? "Commit all" : "Commit \(picked.count)") {
                        run(ProjectAction(action: "commit", message: words, files: picked.count == files.count ? nil : picked)) { words = "" }
                    }
                    .buttonStyle(.nexPrimary)
                    .disabled(words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .disabled(picked.isEmpty)
                .padding(.vertical, 4)
            }
        } header: {
            if !files.isEmpty { Text(files.count == 1 ? "1 change" : "\(files.count) changes") }
        }
    }

    private func load() async {
        do {
            try await store.load(id)
            error = nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func run(_ action: ProjectAction, then: (() -> Void)? = nil) {
        Task {
            do {
                let said = try await store.act(id, action)
                if !said.isEmpty { toaster.show(said) }
                error = nil
                without.formIntersection(project?.files?.map(\.path) ?? [])
                then?()
            } catch {
                // Git's own words can be long, so they stay on the page.
                if !error.isCancelled {
                    self.error = error.localizedDescription
                    Haptics.error()
                }
            }
        }
    }
}

// MARK: - What changed

private struct DiffScreen: View {
    let title: String
    let load: (BridgeClient) async throws -> ProjectText
    @EnvironmentObject private var connection: ConnectionManager
    @State private var lines: [Line] = []
    @State private var more = false
    @State private var loaded = false
    @State private var error: String?

    private struct Line: Identifiable {
        let id: Int
        let text: String

        var color: Color {
            if text.hasPrefix("+++") || text.hasPrefix("---") || text.hasPrefix("diff ") || text.hasPrefix("index ") { return .secondary }
            if text.hasPrefix("+") { return Theme.success }
            if text.hasPrefix("-") { return Theme.danger }
            if text.hasPrefix("@@") { return Theme.accent }
            return .primary
        }
        var back: Color {
            guard !text.hasPrefix("+++"), !text.hasPrefix("---") else { return .clear }
            return text.hasPrefix("+") ? Theme.success.opacity(0.1) : text.hasPrefix("-") ? Theme.danger.opacity(0.1) : .clear
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let error { Notice(level: "bad", text: error).padding() }
                ForEach(lines) { line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .foregroundStyle(line.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Spacing.sm)
                        .background(line.back)
                }
                if more { Text("The rest is too long to show here.").foregroundStyle(.secondary).padding() }
            }
            .font(NexFont.mono)
            .padding(.vertical, Spacing.xs)
        }
        .textSelection(.enabled)
        .nexCanvas()
        .overlay { if !loaded && error == nil { ProgressView() } }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = lines.map(\.text).joined(separator: "\n") }
            }
        }
        .task {
            guard !loaded else { return }
            do {
                let found = try await connection.call(load)
                lines = found.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                    .map { Line(id: $0.offset, text: String($0.element)) }
                more = found.more
                loaded = true
            } catch {
                if !error.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

// MARK: - Builds

private enum BuildLook {
    static func icon(_ state: String) -> String {
        switch state {
        case "done": "checkmark.circle.fill"
        case "failed": "xmark.circle.fill"
        case "working": "circle.dotted"
        case "waiting": "clock"
        case "cancelled": "slash.circle"
        default: "minus.circle"
        }
    }
    static func word(_ state: String) -> String {
        switch state {
        case "done": "Passed"
        case "working": "Running"
        default: state.capitalized
        }
    }
}

private struct BuildsScreen: View {
    let id: String
    @Binding var path: [ProjectPlace]
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @State private var builds: ProjectBuilds?
    @State private var error: String?
    @State private var starting: ProjectBuilds.Workflow?

    private var branch: String { store.open[id]?.branch ?? "main" }

    var body: some View {
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            ForEach(builds?.builds ?? []) { build in
                NavigationLink(value: ProjectPlace.build(id, build)) {
                    HStack(spacing: Spacing.sm) {
                        Image(systemName: BuildLook.icon(build.state)).foregroundStyle(Theme.color(for: build.state))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(build.title ?? "Build").lineLimit(2)
                            Text(detail(build))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(BuildLook.word(build.state))
                }
                .listRowBackground(Theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .overlay {
            if builds == nil && error == nil { ProgressView() } else if builds?.builds.isEmpty == true {
                EmptyStateView(systemImage: "hammer", title: "No builds yet", message: "This project has never been built on GitHub.")
            }
        }
        .navigationTitle("Builds")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let flows = builds?.workflows, !flows.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Start") { ForEach(flows) { flow in Button(flow.name) { starting = flow } } }
                }
            }
        }
        .confirmationDialog(starting.map { "Start \($0.name)?" } ?? "", isPresented: $starting.isSet(),
                            titleVisibility: .visible, presenting: starting) { flow in
            Button("Start") { start(flow) }
        } message: { _ in Text("On the branch \(branch), as it is on GitHub. Some workflows publish something.") }
        .task {
            while !Task.isCancelled {
                await load()
                // While something runs the list stays fresh by itself.
                let active = builds?.builds.contains { $0.active } == true
                do { try await Task.sleep(nanoseconds: active ? 15_000_000_000 : 60_000_000_000) } catch { return }
            }
        }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            builds = try await connection.call { try await $0.projectBuilds(id) }
            error = nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func detail(_ build: ProjectBuild) -> String {
        let when: String? = build.started.map { Format.ago($0) }
        let parts: [String?] = [build.workflow, build.branch, when]
        return parts.compactMap { $0 }.joined(separator: ", ")
    }

    private func start(_ flow: ProjectBuilds.Workflow) {
        let branch = branch
        Task {
            do {
                let said = try await connection.call {
                    try await $0.projectBuildAct(id, ProjectBuildAction(action: "start", workflow: String(flow.id), branch: branch))
                }
                toaster.show(said.message ?? "Done")
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await load()
            } catch { toaster.show(error) }
        }
    }
}

private struct BuildScreen: View {
    let id: String
    let build: ProjectBuild
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.openURL) private var openURL
    @State private var detail: ProjectBuildDetail?
    @State private var error: String?
    @State private var log: ProjectText?
    @State private var loadingLog = false
    @State private var open: Set<Int> = []
    @State private var cancelling = false

    private var state: String { detail?.state ?? build.state }
    private var active: Bool { state == "working" || state == "waiting" }

    var body: some View {
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            Section {
                Label(BuildLook.word(state), systemImage: BuildLook.icon(state)).foregroundStyle(Theme.color(for: state)).font(.headline)
                Text(build.title ?? "")
                if let branch = build.branch { LabeledContent("Branch", value: branch) }
                if let started = build.started { LabeledContent("Started", value: Format.ago(started)) }
                if active {
                    Button("Cancel the build", role: .destructive) { cancelling = true }
                } else {
                    Button("Run it again") { act("again") }
                    if state == "failed" { Button("Run only what failed again") { act("failed_again") } }
                }
                if let url = build.url.flatMap(URL.init) { Button("Show on GitHub") { openURL(url) } }
            }
            .listRowBackground(Theme.surface)
            ForEach(detail?.jobs ?? []) { job in
                Section {
                    Button { if open.remove(job.id) == nil { open.insert(job.id) } } label: {
                        HStack {
                            Image(systemName: BuildLook.icon(job.state)).foregroundStyle(Theme.color(for: job.state))
                            Text(job.name)
                            Spacer()
                            if let started = job.started {
                                Text(Format.span((job.ended ?? Date().timeIntervalSince1970) - started)).font(.caption).foregroundStyle(.secondary)
                            }
                            Image(systemName: open.contains(job.id) ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if open.contains(job.id) {
                        ForEach(Array(job.steps.enumerated()), id: \.offset) { _, step in
                            Label(step.name, systemImage: BuildLook.icon(step.state)).font(.subheadline)
                                .foregroundStyle(step.state == "failed" ? Theme.danger : Color.secondary)
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            if state == "failed" {
                Section("Why it failed") {
                    if let log {
                        ScrollView([.horizontal, .vertical]) {
                            Text(log.text).font(NexFont.mono).textSelection(.enabled).fixedSize(horizontal: true, vertical: false)
                        }
                        .frame(height: 380)
                        .defaultScrollAnchor(.bottomLeading)
                        Button("Copy") {
                            UIPasteboard.general.string = log.text
                            toaster.show("Copied")
                        }
                    } else if loadingLog {
                        ProgressView()
                    } else {
                        Button("Show the log") { loadLog() }
                    }
                }
                .listRowBackground(Theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .navigationTitle(build.workflow ?? "Build")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Cancel this build?", isPresented: $cancelling, titleVisibility: .visible) {
            Button("Cancel the build", role: .destructive) { act("cancel") }
            Button("Let it run", role: .cancel) {}
        }
        .task {
            while !Task.isCancelled {
                await load()
                do { try await Task.sleep(nanoseconds: active ? 10_000_000_000 : 60_000_000_000) } catch { return }
            }
        }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            let fresh = try await connection.call { try await $0.projectBuild(id, build.id) }
            if detail == nil { open = Set(fresh.jobs.filter { $0.state == "failed" || $0.state == "working" }.map(\.id)) }
            detail = fresh
            error = nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func loadLog() {
        loadingLog = true
        Task {
            do { log = try await connection.call { try await $0.projectBuildLog(id, build.id) } } catch { toaster.show(error) }
            loadingLog = false
        }
    }

    private func act(_ what: String) {
        Task {
            do {
                let said = try await connection.call { try await $0.projectBuildAct(id, ProjectBuildAction(action: what, build: String(build.id))) }
                toaster.show(said.message ?? "Done")
                log = nil
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await load()
            } catch { toaster.show(error) }
        }
    }
}
