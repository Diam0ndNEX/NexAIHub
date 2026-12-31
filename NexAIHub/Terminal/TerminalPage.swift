import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The terminals: tabs on top, one or two consoles, the keys below.
struct TerminalPage: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var store: TerminalStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var events: EventsStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var closing: TerminalInfo?
    @State private var naming: TerminalInfo?
    @State private var name = ""
    @State private var showAll = false
    @State private var showLook = false
    @Binding var whole: Bool

    var body: some View {
        Group {
            if store.tooOld {
                card { TerminalNote(title: "Update Nex Bridge first", text: "Real terminals need Nex Bridge 5.1 on the laptop. The update takes a few seconds.", button: "Open updates") { router.openSettings(.update) } }
            } else if store.enabled == false {
                card { TerminalNote(title: "The terminal is off", text: "With it on, a paired phone can run any command on your laptop. To allow that, open a console in the folder “bridge” on the laptop and type:", code: "nexcore terminal --on") }
            } else if !connection.linkState.isConnected && store.terminals.isEmpty {
                card { OfflineCard() }
            } else if !store.loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.terminals.isEmpty {
                card { start }
            } else {
                consoles
            }
        }
        .onAppear { store.show() }
        .onDisappear { store.hide() }
        .onChange(of: connection.linkState.isConnected) { _, on in
            if on { Task { await store.refresh() } }
        }
        .onChange(of: events.terminalVersion) { _, _ in Task { await store.refresh() } }
        .onChange(of: router.terminalDraft, initial: true) { _, draft in take(draft) }
        .onChange(of: store.loaded) { _, _ in take(router.terminalDraft) }
        .confirmationDialog("Close “\(closing?.label ?? "")”?", isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }),
                            titleVisibility: .visible, presenting: closing) { info in
            Button("Close", role: .destructive) { work { try await store.close(info.id) } }
        } message: { info in
            Text(info.command.flatMap { $0.isEmpty ? nil : "“\($0)” is still running and ends with it." } ?? "The command that is running in it ends.")
        }
        .alert("Name", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming) { info in
            TextField("Name", text: $name)
            Button("Save") { work { try await store.change(info.id, name: name.trimmingCharacters(in: .whitespaces)) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Empty: the folder or the running program is shown.") }
        .sheet(isPresented: $showAll) { TerminalOverview().modifier(SheetLook()) }
        .sheet(isPresented: $showLook) { TerminalSettings(prefs: store.prefs).modifier(SheetLook()) }
        .background { shortcuts }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView { content().padding(Spacing.md).frame(maxWidth: 620).frame(maxWidth: .infinity) }
    }
    private var start: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "Open a terminal")
            Text("It runs on your laptop and goes on when you close the app. Open as many as you need.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ForEach(store.shells) { shell in
                Button(shell.name) { open(shell.id) }.buttonStyle(.nexSecondary)
            }
        }
        .nexCard()
        .disabled(store.opening)
    }

    // MARK: Consoles

    private var consoles: some View {
        VStack(spacing: 0) {
            tabs
            HStack(spacing: 1) {
                if let id = store.selectedID, let session = store.session(id) {
                    TerminalPane(session: session, prefs: store.prefs, whole: $whole, menu: { menu(session.info) }).id(id)
                }
                if sizeClass == .regular, let id = store.splitID, id != store.selectedID, let session = store.session(id) {
                    TerminalPane(session: session, prefs: store.prefs, whole: $whole, menu: { menu(session.info) }).id(id)
                }
            }
        }
    }
    private var tabs: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.terminals) { info in
                            TerminalTab(info: info, selected: info.id == store.selectedID || info.id == store.splitID,
                                        news: store.hasNews(info), close: { close(info) }) {
                                Haptics.selection()
                                store.selectedID = info.id
                            }
                            .contextMenu { menu(info) }
                            .draggable(info.id)
                            .dropDestination(for: String.self) { ids, _ in
                                guard let id = ids.first, let index = store.terminals.firstIndex(of: info) else { return false }
                                store.move(id, to: index)
                                return true
                            }
                            .id(info.id)
                        }
                    }
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, 6)
                }
                .onChange(of: store.selectedID, initial: true) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id) } }
                }
            }
            Menu {
                ForEach(store.shells) { shell in Button(shell.name) { open(shell.id) } }
                if let info = store.selectedID.flatMap(store.info), info.cwd != store.home {
                    Divider()
                    Button("In this folder", systemImage: "folder") { work { try await store.duplicate(info) } }
                }
            } label: {
                Image(systemName: "plus").font(.body.weight(.semibold)).frame(width: 44, height: 40).contentShape(Rectangle())
            } primaryAction: {
                open(nil)
            }
            .disabled(store.opening)
            .accessibilityLabel("New terminal")
            Menu {
                Button("All terminals", systemImage: "square.grid.2x2") { showAll = true }
                Button("Look and keys", systemImage: "paintpalette") { showLook = true }
                Button(whole ? "Show the bars" : "Full screen", systemImage: whole ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") { whole.toggle() }
                if sizeClass == .regular, store.terminals.count > 1 || store.splitID != nil {
                    Button(store.splitID == nil ? "Two side by side" : "Only one", systemImage: "rectangle.split.2x1") { split() }
                }
                if store.terminals.contains(where: { !$0.running }) {
                    Button("Close the ended ones", systemImage: "xmark.circle") { work { try await store.closeEnded() } }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 40, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("Terminal options")
        }
    }

    @ViewBuilder
    private func menu(_ info: TerminalInfo) -> some View {
        Button("Name", systemImage: "pencil") {
            name = info.name
            naming = info
        }
        Menu("Colour", systemImage: "circle.fill") {
            ForEach(TerminalTint.allCases) { tint in
                Button(tint.name, systemImage: info.color == tint.rawValue ? "checkmark" : "circle.fill") {
                    work { try await store.change(info.id, color: tint.rawValue) }
                }
            }
        }
        Button("Open another one here", systemImage: "plus.square.on.square") { work { try await store.duplicate(info) } }
        if sizeClass == .regular, info.id != store.selectedID {
            Button("Show beside", systemImage: "rectangle.split.2x1") { store.splitID = info.id }
        }
        Button(info.notify ? "Don't tell when it is done" : "Tell me when it is done", systemImage: info.notify ? "bell.slash" : "bell") {
            work { try await store.change(info.id, notify: !info.notify) }
        }
        if store.terminals.count > 1 {
            Button("Move left", systemImage: "arrow.left") { store.shift(info.id, by: -1) }
            Button("Move right", systemImage: "arrow.right") { store.shift(info.id, by: 1) }
            Button("Close the others", systemImage: "xmark.square", role: .destructive) { work { try await store.closeOthers(than: info.id) } }
        }
        Button("Close", systemImage: "xmark", role: .destructive) { close(info) }
    }

    /// ⌘T, ⌘W and ⇧⌘[ ] as in every program with tabs.
    private var shortcuts: some View {
        ZStack {
            Button("New terminal") { open(nil) }.keyboardShortcut("t", modifiers: .command)
            Button("Close terminal") { if let info = store.selectedID.flatMap(store.info) { close(info) } }.keyboardShortcut("w", modifiers: .command)
            Button("Next terminal") { store.step(1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous terminal") { store.step(-1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Larger") { zoom(1) }.keyboardShortcut("+", modifiers: .command)
            Button("Smaller") { zoom(-1) }.keyboardShortcut("-", modifiers: .command)
            Button("Side by side") { split() }.keyboardShortcut("d", modifiers: .command)
            Button("Full screen") { whole.toggle() }.keyboardShortcut("f", modifiers: [.command, .shift])
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: Doing

    private func work(_ action: @escaping () async throws -> Void) {
        Task { do { try await action() } catch { toaster.show(error) } }
    }
    private func open(_ shell: String?) {
        Task {
            guard await store.unlock() else { return }
            do { try await store.open(shell: shell) } catch { toaster.show(error) }
        }
    }
    private func close(_ info: TerminalInfo) {
        if info.busy && info.running { closing = info } else { work { try await store.close(info.id) } }
    }
    private func split() {
        guard sizeClass == .regular else { return }
        if store.splitID != nil {
            store.splitID = nil
        } else if let other = store.terminals.first(where: { $0.id != store.selectedID }) {
            store.splitID = other.id
        } else {
            work { try await store.open(beside: true) }
        }
    }
    private func zoom(_ step: Double) {
        store.prefs.columns = 0
        store.prefs.fontSize = min(max(store.prefs.fontSize + step, TerminalPrefs.sizes.lowerBound), TerminalPrefs.sizes.upperBound)
    }
    /// A command from another screen is typed, not run.
    private func take(_ draft: String?) {
        guard let draft, store.loaded else { return }
        router.terminalDraft = nil
        guard !draft.isEmpty else { return }
        Task {
            guard await store.unlock() else { return }
            do {
                if let info = store.selectedID.flatMap(store.info), info.running, !info.busy, let session = store.session(info.id) {
                    session.paste(draft)
                } else {
                    let new = try await store.open()
                    // Its prompt has to be there first.
                    try await Task.sleep(nanoseconds: 1_200_000_000)
                    store.session(new.id)?.paste(draft)
                }
            } catch { toaster.show(error) }
        }
    }
}

enum TerminalTint: String, CaseIterable, Identifiable {
    case none = "", red, orange, green, blue, purple
    var id: String { rawValue }
    var name: String { self == .none ? "None" : rawValue.capitalized }
    var color: Color? {
        switch self {
        case .none: nil
        case .red: Theme.danger
        case .orange: Color(dark: 0xFF7A3D, light: 0xC2410C)
        case .green: Theme.success
        case .blue: Color(dark: 0x5CC8FF, light: 0x0369A1)
        case .purple: Color(dark: 0xA99BFF, light: 0x5B45D6)
        }
    }
}

struct TerminalNote: View {
    let title: String
    let text: String
    var code: String?
    var button: String?
    var action: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: title)
            Text(text).font(.subheadline).foregroundStyle(.secondary)
            if let code { Text(code).font(NexFont.mono).textSelection(.enabled) }
            if let button { Button(button, action: action).buttonStyle(.nexSecondary) }
        }
        .nexCard()
    }
}

private struct TerminalTab: View {
    let info: TerminalInfo
    let selected: Bool
    let news: Bool
    let close: () -> Void
    let select: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            TerminalStateIcon(info: info, news: news)
            Text(info.label).font(.footnote.weight(selected ? .semibold : .regular)).lineLimit(1).frame(maxWidth: 130)
                .fixedSize(horizontal: true, vertical: false)
            if selected {
                Button(action: close) {
                    Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.secondary).frame(width: 26, height: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(info.label)")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, selected ? 2 : 10)
        .frame(height: 32)
        .background(selected ? Theme.raised : Theme.surface, in: RoundedRectangle(cornerRadius: Radii.chip, style: .continuous))
        .overlay(alignment: .bottom) {
            if let tint = TerminalTint(rawValue: info.color)?.color {
                Capsule().fill(tint).frame(height: 2).padding(.horizontal, 10)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Running with its progress, done, failed, ended.
struct TerminalStateIcon: View {
    let info: TerminalInfo
    var news = false

    var body: some View {
        Group {
            if !info.running {
                Image(systemName: "stop.circle").foregroundStyle(.secondary)
            } else if let progress = info.progress, progress.state == 1 {
                ZStack {
                    Circle().stroke(Theme.cardStroke, lineWidth: 2)
                    Circle().trim(from: 0, to: Double(progress.percent) / 100).stroke(Theme.accent, lineWidth: 2).rotationEffect(.degrees(-90))
                }
                .frame(width: 12, height: 12)
            } else if info.busy {
                StateDot(state: "working", size: 8)
            } else if news {
                Image(systemName: info.lastCommand?.exitCode == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(info.lastCommand?.exitCode == 0 ? Theme.success : Theme.danger)
            } else {
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
        }
        .font(.caption2.weight(.bold))
        .accessibilityLabel(!info.running ? "ended" : info.busy ? "working" : news ? "news" : "ready")
    }
}

// MARK: - One console

struct TerminalPane<MenuItems: View>: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var prefs: TerminalPrefs
    @Binding var whole: Bool
    @ViewBuilder var menu: MenuItems

    @EnvironmentObject private var store: TerminalStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.openURL) private var openURL
    @StateObject private var control = TerminalControl()
    @State private var searching = false
    @State private var needle = ""
    @State private var line = ""
    @State private var pasting: String?
    @State private var showSaved = false
    @State private var pickFile = false
    @State private var pickPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var fetching = false
    @State private var fetchPath = ""
    @State private var fetched: SharedFile?
    @State private var uploading = false
    /// The line is really gone, not only being set up.
    @State private var lost = false

    var body: some View {
        VStack(spacing: 0) {
            if searching { searchBar }
            TerminalSurface(session: session, prefs: prefs, control: control)
                .overlay(alignment: .top) { notices }
                .overlay(alignment: .bottomTrailing) { downButton }
                .dropDestination(for: URL.self) { urls, _ in
                    urls.forEach { upload($0, $0.lastPathComponent) }
                    return !urls.isEmpty
                }
            if !session.info.running { ended } else {
                if prefs.inputLine { inputLine }
                TerminalKeyBar(prefs: prefs, control: control, press: press, saved: { showSaved = true }, more: { more })
            }
        }
        .background(Color(hex: prefs.theme.background))
        .onAppear(perform: connect)
        .task(id: session.live) {
            lost = false
            guard !session.live else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            lost = !Task.isCancelled
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: prefs.stayAwake, initial: true) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
        .sheet(isPresented: $showSaved) {
            TerminalSaved(cwd: session.info.cwd) { text, run in
                session.paste(text)
                if run { session.press(.enter) }
            }
            .modifier(SheetLook())
        }
        .confirmationDialog("Paste \(pasting?.split(whereSeparator: \.isNewline).count ?? 0) lines?", isPresented: Binding(get: { pasting != nil }, set: { if !$0 { pasting = nil } }),
                            titleVisibility: .visible, presenting: pasting) { text in
            Button("Paste") { session.paste(text) }
            Button("As one line") { session.paste(text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")) }
        } message: { text in
            Text("Each line can run at once.\n\n" + String(text.prefix(300)))
        }
        .fileImporter(isPresented: $pickFile, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { urls.forEach { upload($0, $0.lastPathComponent) } }
        }
        .photosPicker(isPresented: $pickPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            if let item { upload(item) }
        }
        .alert("Get a file", isPresented: $fetching) {
            TextField("Name or path", text: $fetchPath).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Get") { fetch() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("From \(session.info.cwd) on the laptop.") }
        .sheet(item: $fetched) { ShareSheet(items: [$0.url]).presentationDetents([.medium, .large]) }
        .background {
            Button("Find") { searching.toggle() }.keyboardShortcut("f", modifiers: .command).opacity(0).accessibilityHidden(true)
        }
    }

    private func connect() {
        control.onSwipe = { store.step($0) }
        control.onZoom = { size in
            prefs.columns = 0
            prefs.fontSize = min(max(size, TerminalPrefs.sizes.lowerBound), TerminalPrefs.sizes.upperBound)
        }
        control.onSize = { store.lastSize = ($0, $1) }
        control.onLink = { if let url = URL(string: $0) { openURL(url) } }
        control.onAsk = { ask($0) }
        control.onPaste = { text in
            let several = text.trimmingCharacters(in: .newlines).contains(where: \.isNewline)
            if several && prefs.askBeforePaste && !session.screen.bracketedPaste { pasting = text } else { session.paste(text) }
        }
        session.onProblem = { toaster.show($0, failed: true) }
        session.onCopy = { text in
            guard prefs.programsMayCopy else { return }
            UIPasteboard.general.string = text
            toaster.show("Copied by the program")
        }
        store.used()
    }

    // MARK: Parts

    @ViewBuilder
    private var notices: some View {
        VStack(spacing: 6) {
            if session.loading { ProgressView().padding(Spacing.sm).nexFloating(cornerRadius: 14) }
            if lost && !session.live && !session.loading && session.info.running {
                Label("Reconnecting", systemImage: "wifi.exclamationmark").font(.footnote).padding(.horizontal, Spacing.sm).padding(.vertical, 6).nexFloating(cornerRadius: 14)
            }
            if uploading { Label("Sending the file", systemImage: "arrow.up.circle").font(.footnote).padding(.horizontal, Spacing.sm).padding(.vertical, 6).nexFloating(cornerRadius: 14) }
        }
        .padding(.top, Spacing.xs)
    }
    @ViewBuilder
    private var downButton: some View {
        if control.away {
            Button { control.view?.scrollToEnd() } label: {
                Image(systemName: "arrow.down").font(.body.weight(.semibold)).frame(width: 44, height: 44).nexFloating(cornerRadius: 22)
            }
            .buttonStyle(.plain)
            .padding(Spacing.sm)
            .accessibilityLabel("To the newest lines")
        }
    }
    private var searchBar: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in this terminal", text: $needle)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit { control.step(-1) }
                .onChange(of: needle) { _, text in control.find(text, in: session.screen) }
            if !needle.isEmpty {
                Text(control.found == 0 ? "None" : "\(control.current + 1) of \(control.found)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button { control.step(-1) } label: { Image(systemName: "chevron.up").frame(width: 34, height: 40) }.accessibilityLabel("Previous")
            Button { control.step(1) } label: { Image(systemName: "chevron.down").frame(width: 34, height: 40) }.accessibilityLabel("Next")
            Button {
                searching = false
                needle = ""
                control.endSearch()
            } label: { Image(systemName: "xmark").frame(width: 34, height: 40) }.accessibilityLabel("End the search")
        }
        .padding(.horizontal, Spacing.sm)
        .background(Theme.surface)
    }
    private var ended: some View {
        HStack {
            Text(session.info.exitCode.map { $0 == 0 ? "This terminal has ended." : "This terminal has ended (exit \($0))." } ?? "This terminal has ended.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Start again") { work { try await store.restart(session.info) } }
            Button("Close") { work { try await store.close(session.id) } }
        }
        .font(.footnote.weight(.semibold))
        .padding(Spacing.sm)
        .background(Theme.surface)
    }
    /// For long commands: with autocorrection off but the cursor, dictation
    /// and the clipboard of a normal text field.
    private var inputLine: some View {
        HStack(alignment: .bottom, spacing: Spacing.xs) {
            TextField("Command", text: $line, axis: .vertical)
                .font(NexFont.mono)
                .lineLimit(1...6)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(.vertical, 9)
                .padding(.leading, Spacing.sm)
                .onKeyPress(.return) {
                    send()
                    return .handled
                }
            Button(action: send) { Image(systemName: "return").modifier(RoundIcon(tint: Theme.accent)) }
                .accessibilityLabel("Run")
        }
        .padding(4)
        .background(Theme.surface)
    }

    @ViewBuilder
    private var more: some View {
        Section {
            Button("Find", systemImage: "magnifyingglass") { searching = true }
            Button("Previous command", systemImage: "chevron.up") { control.view?.scrollToPrompt(-1) }
            Button("Next command", systemImage: "chevron.down") { control.view?.scrollToPrompt(1) }
        }
        Section {
            Button("Copy the last output", systemImage: "doc.on.doc") { copyLast() }
            Button("Copy everything", systemImage: "doc.on.doc.fill") {
                UIPasteboard.general.string = session.screen.allText
                toaster.show("Copied")
            }
            Button("Explain the last output", systemImage: "bubble.left.and.text.bubble.right") {
                if let text = session.screen.lastOutput, !text.isEmpty { ask(text) } else { toaster.show("There is no finished command yet", failed: true) }
            }
            Button("Share as a text file", systemImage: "square.and.arrow.up") { share() }
        }
        Section {
            Button("Send a file here", systemImage: "arrow.up.doc") { pickFile = true }
            Button("Send a photo here", systemImage: "photo") { pickPhoto = true }
            Button("Get a file from here", systemImage: "arrow.down.doc") {
                fetchPath = (control.view?.selectedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                fetching = true
            }
        }
        Section {
            Button(prefs.inputLine ? "Hide the input line" : "Show the input line", systemImage: "character.cursor.ibeam") { prefs.inputLine.toggle() }
            Menu("Width", systemImage: "arrow.left.and.right") {
                Picker("Width", selection: $prefs.columns) {
                    Text("As it fits").tag(0)
                    ForEach([80, 100, 120, 160], id: \.self) { Text("\($0) columns").tag($0) }
                }
            }
            Button("Clear all", systemImage: "eraser") { work { try await session.wipe() } }
        }
        Section { menu }
    }

    // MARK: Doing

    private func work(_ action: @escaping () async throws -> Void) {
        Task { do { try await action() } catch { toaster.show(error) } }
    }
    private func press(_ key: TerminalKey, _ mods: KeyModifiers) {
        store.used()
        control.view?.scrollToEnd()
        session.press(key, mods.union(control.takeModifiers()))
    }
    private func send() {
        session.paste(line)
        session.press(.enter)
        line = ""
    }
    private func copyLast() {
        guard let text = session.screen.lastOutput, !text.isEmpty else { return toaster.show("There is no finished command yet", failed: true) }
        UIPasteboard.general.string = text
        toaster.show("Copied")
    }
    private func ask(_ text: String) {
        AskNexRequestStore.shared.submit(prompt: "This is from a terminal on my laptop (\(session.info.shellName), in \(session.info.cwd)):\n\n```\n\(String(text.suffix(12_000)))\n```\n\nWhat does it mean, and what should I do?", sendNow: false)
        router.tab = .chat
    }
    private func share() {
        let name = session.info.label.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("terminal-\(name.isEmpty ? "output" : name).txt")
        do {
            try session.screen.allText.write(to: file, atomically: true, encoding: .utf8)
            fetched = SharedFile(url: file)
        } catch { toaster.show(error) }
    }
    private func fetch() {
        let path = fetchPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        work { fetched = SharedFile(url: try await store.download(path, from: session.id)) }
    }
    private func upload(_ file: URL, _ name: String) {
        uploading = true
        Task {
            do {
                let done = try await store.upload(file, name: name, to: session.id)
                toaster.show("\(done.name) is on the laptop")
            } catch { toaster.show(error) }
            uploading = false
        }
    }
    private func upload(_ item: PhotosPickerItem) {
        photo = nil
        uploading = true
        Task {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw BridgeError.offline }
                let end = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let name = "photo-\(Int(Date().timeIntervalSince1970)).\(end)"
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                try data.write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }
                let done = try await store.upload(file, name: name, to: session.id)
                toaster.show("\(done.name) is on the laptop")
            } catch { toaster.show(error) }
            uploading = false
        }
    }
}

struct SharedFile: Identifiable {
    let url: URL
    var id: String { url.path }
}
// MARK: - Keys

private struct TerminalKeyBar<More: View>: View {
    @ObservedObject var prefs: TerminalPrefs
    @ObservedObject var control: TerminalControl
    let press: (TerminalKey, KeyModifiers) -> Void
    let saved: () -> Void
    @ViewBuilder var more: More

    var body: some View {
        HStack(spacing: 0) {
            Button { control.toggleKeyboard() } label: {
                Image(systemName: control.focused ? "keyboard.chevron.compact.down" : "keyboard").frame(width: 44, height: 42).contentShape(Rectangle())
            }
            .accessibilityLabel(control.focused ? "Hide the keyboard" : "Show the keyboard")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(prefs.barKeys) { key in
                        TerminalKeyButton(key: key, on: key.action == .control && control.control || key.action == .alt && control.alt) { tap(key) }
                    }
                }
                .padding(.vertical, 5)
            }
            Menu { more } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 42).contentShape(Rectangle()) }
                .accessibilityLabel("More")
        }
        .background(Theme.surface)
    }
    private func tap(_ key: TerminalBarKey) {
        if prefs.keyClicks { UIDevice.current.playInputClick() }
        switch key.action {
        case .key(let code, let mods): press(code, KeyModifiers(rawValue: mods))
        case .control: control.control.toggle()
        case .alt: control.alt.toggle()
        case .paste: if let text = UIPasteboard.general.string { control.onPaste?(text) }
        case .snippets: saved()
        case .keyboard: control.toggleKeyboard()
        }
    }
}
private struct TerminalKeyButton: View {
    let key: TerminalBarKey
    let on: Bool
    let action: () -> Void
    /// Set while it repeats, so that letting go does not press it once more.
    @State private var repeated = false

    var body: some View {
        Button {
            if repeated {
                repeated = false
            } else {
                Haptics.selection()
                action()
            }
        } label: {
            Group {
                if let symbol = key.symbol { Image(systemName: symbol) } else { Text(key.label) }
            }
            .font(.footnote.weight(.semibold))
            .frame(minWidth: 38, minHeight: 32)
            .padding(.horizontal, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(RepeatingKeyStyle(on: on, repeats: key.repeats, repeated: $repeated, action: action))
        .accessibilityLabel(key.name)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
/// A key that goes on for as long as it is held.
private struct RepeatingKeyStyle: ButtonStyle {
    let on: Bool
    let repeats: Bool
    @Binding var repeated: Bool
    let action: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(on ? Theme.onAccent : Color.primary)
            .background(on ? Theme.accent : Theme.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .task(id: configuration.isPressed) {
                guard repeats, configuration.isPressed else { return }
                repeated = false
                try? await Task.sleep(nanoseconds: 400_000_000)
                // Ends by itself: letting go changes the id of this task.
                while !Task.isCancelled {
                    repeated = true
                    action()
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }
            }
    }
}

// MARK: - Saved commands and history

struct TerminalSaved: View {
    let cwd: String
    /// (text, run it at once)
    let use: (String, Bool) -> Void
    @EnvironmentObject private var commands: CommandStore
    @EnvironmentObject private var store: TerminalStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var draft: CommandDraft?

    private func fits(_ texts: String...) -> Bool {
        search.isEmpty || texts.contains { $0.localizedCaseInsensitiveContains(search) }
    }
    /// Every command once, the newest first.
    private var history: [TerminalRun] {
        var seen = Set<String>()
        return store.history.filter { fits($0.command, $0.cwd ?? "") && seen.insert($0.command).inserted }
    }

    var body: some View {
        NavigationStack {
            List {
                let saved = commands.commands.filter { fits($0.name, $0.command ?? "") }
                if !saved.isEmpty {
                    Section("Saved") {
                        ForEach(saved) { command in
                            row(title: command.name, text: command.command ?? "", detail: nil)
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
                if !history.isEmpty {
                    Section("Last commands") {
                        ForEach(history) { run in
                            row(title: nil, text: run.command, detail: "\(Format.ago(run.at ?? 0)), \(Self.took(run.seconds))" + (run.exitCode == 0 ? "" : ", exit \(run.exitCode)"))
                                .swipeActions {
                                    if commands.canEdit {
                                        Button("Save", systemImage: "star") { draft = CommandDraft(command: run.command, cwd: run.cwd ?? "") }.tint(Theme.accent)
                                    }
                                }
                        }
                    }
                }
                if saved.isEmpty && history.isEmpty {
                    Text(search.isEmpty ? "Commands from your terminals appear here." : "Nothing found.").foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle("Commands")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !store.history.isEmpty {
                        Button("Forget all") {
                            Task { do { try await store.forgetHistory() } catch { toaster.show(error) } }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                await store.loadHistory()
                await commands.refresh()
            }
            .sheet(item: $draft) { CommandEditor(draft: $0).modifier(SheetLook()) }
        }
        .presentationDetents([.medium, .large])
    }
    private func row(title: String?, text: String, detail: String?) -> some View {
        HStack {
            Button {
                use(text, false)
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    if let title { Text(title).font(.body.weight(.medium)) }
                    Text(text).font(.footnote.monospaced()).lineLimit(3).foregroundStyle(title == nil ? Color.primary : Color.secondary)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityHint("Types it")
            Button {
                use(text, true)
                dismiss()
            } label: { Image(systemName: "play.fill").foregroundStyle(Theme.accent).frame(width: 44, height: 44) }
                .accessibilityLabel("Run it now")
        }
        .buttonStyle(.plain)
    }
    static func took(_ seconds: Double) -> String {
        seconds < 60 ? String(format: "%.1f s", seconds) : Format.duration(seconds)
    }
}

// MARK: - All terminals

struct TerminalOverview: View {
    @EnvironmentObject private var store: TerminalStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.terminals) { info in
                    Button {
                        store.selectedID = info.id
                        dismiss()
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                            TerminalStateIcon(info: info, news: store.hasNews(info)).frame(width: 16)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(info.label).font(.body.weight(.medium))
                                Text(info.cwd).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                                Text(detail(info)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if info.id == store.selectedID { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button("Close", role: .destructive) {
                            Task { do { try await store.close(info.id) } catch { toaster.show(error) } }
                        }
                    }
                }
                .onMove { from, to in
                    guard let index = from.first else { return }
                    store.move(store.terminals[index].id, to: to > index ? to - 1 : to)
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("Terminals")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { EditButton() }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
    private func detail(_ info: TerminalInfo) -> String {
        if !info.running { return "\(info.shellName), ended" }
        if info.busy {
            let command = info.command.flatMap { $0.isEmpty ? nil : $0 } ?? "A command"
            return "\(command), running for \(TerminalSaved.took(info.commandS ?? 0))"
        }
        if let last = info.lastCommand { return "\(info.shellName), last command \(last.exitCode == 0 ? "worked" : "failed (exit \(last.exitCode))")" }
        return info.shellName
    }
}

// MARK: - Look and keys

struct TerminalSettings: View {
    @ObservedObject var prefs: TerminalPrefs
    @EnvironmentObject private var store: TerminalStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Group {
                Section { preview.listRowInsets(EdgeInsets()) }
                Section("Colours") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Spacing.sm) { ForEach(TerminalTheme.all) { swatch($0) } }.padding(.vertical, 4)
                    }
                    Toggle("Bold text is brighter", isOn: $prefs.boldIsBright)
                }
                Section("Letters") {
                    Picker("Font", selection: $prefs.face) { ForEach(TerminalPrefs.Face.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    Picker("Width", selection: $prefs.columns) {
                        Text("As it fits").tag(0)
                        ForEach([80, 100, 120, 160], id: \.self) { Text("\($0) columns").tag($0) }
                    }
                    if prefs.columns == 0 {
                        Stepper("Size \(prefs.fontSize.formatted())", value: $prefs.fontSize, in: TerminalPrefs.sizes, step: 0.5)
                    }
                    Picker("Line spacing", selection: $prefs.spacing) {
                        Text("Tight").tag(1.0)
                        Text("Normal").tag(1.15)
                        Text("Wide").tag(1.3)
                    }
                }
                Section("Cursor") {
                    Picker("Shape", selection: $prefs.cursor) { ForEach(TerminalPrefs.Cursor.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    Toggle("Blink", isOn: $prefs.blink)
                }
                Section("Behaviour") {
                    Picker("New terminals", selection: $prefs.shell) {
                        Text("The best one").tag("")
                        ForEach(store.shells) { Text($0.name).tag($0.id) }
                    }
                    Picker("Bell", selection: $prefs.bell) { ForEach(TerminalPrefs.Bell.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    Picker("Keep", selection: $prefs.history) {
                        ForEach([1000, 5000, 10_000, 50_000], id: \.self) { Text("\($0.formatted()) lines").tag($0) }
                    }
                    Toggle("Mark how commands ended", isOn: $prefs.showResults)
                    Toggle("Ask before pasting several lines", isOn: $prefs.askBeforePaste)
                    Toggle("Copy what is selected at once", isOn: $prefs.copyOnSelect)
                    Toggle("Programs may copy", isOn: $prefs.programsMayCopy)
                    Toggle("Keep the screen on", isOn: $prefs.stayAwake)
                }
                Section {
                    Toggle("Input line above the keys", isOn: $prefs.inputLine)
                    Toggle("Click when a key is pressed", isOn: $prefs.keyClicks)
                    Toggle("Option works as Alt", isOn: $prefs.optionIsAlt)
                    NavigationLink("Keys above the keyboard") { TerminalKeyEditor(prefs: prefs) }
                } header: { Text("Keys") } footer: {
                    Text("With Option as Alt, a real keyboard no longer types signs like @ and | with Option.")
                }
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("Look and keys")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
    private var preview: some View {
        let theme = prefs.theme
        func part(_ text: String, _ color: UInt32) -> Text { Text(text).foregroundColor(Color(hex: color)) }
        return (part("PS C:\\Users> ", theme.foreground) + part("git", theme.colors[3]) + part(" status\n", theme.foreground)
            + part("modified: ", theme.colors[1]) + part("app.swift\n", theme.colors[1]) + part("new file: ", theme.colors[2]) + part("README.md", theme.colors[2]))
            .font(Font(prefs.font(size: min(prefs.fontSize, 18)) as CTFont))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.md)
            .background(Color(hex: theme.background))
    }
    private func swatch(_ theme: TerminalTheme) -> some View {
        Button { prefs.themeID = theme.id } label: {
            VStack(spacing: 6) {
                HStack(spacing: 3) { ForEach([1, 2, 3, 4], id: \.self) { Circle().fill(Color(hex: theme.colors[$0])).frame(width: 10, height: 10) } }
                    .frame(width: 84, height: 48)
                    .background(Color(hex: theme.background), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(prefs.themeID == theme.id ? Theme.accent : Theme.cardStroke, lineWidth: prefs.themeID == theme.id ? 2 : 1) }
                Text(theme.name).font(.caption2).lineLimit(1).frame(width: 90)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(prefs.themeID == theme.id ? [.isSelected] : [])
    }
}

private struct TerminalKeyEditor: View {
    @ObservedObject var prefs: TerminalPrefs

    var body: some View {
        List {
            Section("Shown, in this order") {
                ForEach(prefs.barKeys) { key in label(key) }
                    .onMove { prefs.keys.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { prefs.keys.remove(atOffsets: $0) }
            }
            Section("More keys") {
                ForEach(TerminalBarKey.all.filter { !prefs.keys.contains($0.id) }) { key in
                    Button { prefs.keys.append(key.id) } label: {
                        HStack {
                            label(key)
                            Spacer()
                            Image(systemName: "plus.circle.fill").foregroundStyle(Theme.accent)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            Button("As at the beginning") { prefs.keys = TerminalBarKey.standard }
        }
        .environment(\.editMode, .constant(.active))
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .navigationTitle("Keys")
    }
    private func label(_ key: TerminalBarKey) -> some View {
        HStack(spacing: Spacing.sm) {
            Text(key.label).font(.footnote.weight(.semibold)).frame(minWidth: 44)
            Text(key.name).foregroundStyle(.secondary)
        }
    }
}
