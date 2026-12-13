# App architecture (NexAIHub/)

Simple, boring, robust. SwiftUI + `ObservableObject` stores created once in
`NexAIHubApp` and passed with `.environmentObject`. async/await for networking.
No singletons except `Haptics` and `Log`. All UI state changes on the main actor
(`@MainActor` on every store class).

## 1. File layout (create files as needed, keep names)

```
NexAIHub/
  NexAIHubApp.swift            // @main, creates stores, onOpenURL (nexai://pair), scenePhase handling
  RootView.swift               // onboarding vs MainTabView
  MainTabView.swift            // TabView .sidebarAdaptable: Chats, Models, Dashboard, Files, Settings
  DesignSystem/
    Theme.swift                // colors, gradients, spacing, radii, fonts
    Components.swift           // GlassCard, StatTile, PillBadge, GradientButton, EmptyStateView, ShimmerView
    ConnectionBadge.swift
    Haptics.swift
    Motion.swift               // animation constants
  Core/
    Log.swift                  // os.Logger wrapper (never log token)
    KeychainStore.swift        // SecItemAdd/CopyMatching/Update/Delete, kSecClassGenericPassword
    SettingsStore.swift        // UserDefaults-backed @Published settings
    BridgeClient.swift         // all endpoints of BRIDGE_API.md, typed models, errors
    SSEParser.swift            // pure: feed lines -> [SSEEvent(event, data)]
    ConnectionManager.swift    // endpoints, probe, active base URL, NWPathMonitor
    LANScanner.swift           // getifaddrs -> own IPv4 + mask -> /24 hosts -> parallel /ping
    BackgroundTasks.swift      // UIApplication.beginBackgroundTask helpers
  Models/
    APIModels.swift            // Codable structs for bridge JSON (snake_case via keyDecodingStrategy)
    Conversation.swift         // Conversation, ChatMessage, Attachment, GenerationStats
    Preset.swift               // Preset + GenerationParams
  Stores/
    ConversationStore.swift    // list, load/save JSON files, search, pin, delete(undo), sync
    ChatController.swift       // one per open conversation: send, stream, stop, regenerate, edit
    ModelStore.swift           // models list, load/unload, server status
    SystemMonitor.swift        // polls /v1/system every 2 s while a consumer is visible
    StatsStore.swift           // generation history (JSON), aggregates
    PresetStore.swift
  Markdown/
    MarkdownParser.swift       // pure: String -> [MDBlock]
    MarkdownView.swift         // renders [MDBlock]
    CodeBlockView.swift        // header (lang, copy), horizontal scroll, highlighted text
    SyntaxHighlighter.swift    // pure: (code, lang) -> AttributedString
    ThinkSplitter.swift        // pure: split <think>...</think> from content
  Features/
    Onboarding/ WelcomeView, FindLaptopView, PinEntryView, ManualConnectView
    Chats/      ConversationListView, ChatView, MessageRow, ComposerView, ThinkingBlockView,
                MessageStatsView, ChatSettingsSheet, ModelPickerMenu, AttachmentChips, ContextMeter
    Models/     ModelsView, ModelRow, LoadModelSheet
    Dashboard/  DashboardView, LiveTilesGrid, HistoryChartsView, WarningsBanner
    Stats/      StatsView, BenchmarkView
    Files/      FilesView, FolderView, FileViewer, FileEditor
    Settings/   SettingsView, ConnectionsSettingsView, AppearanceSettingsView, ChatDefaultsView, AboutView
  Intents/
    AskNexIntent.swift         // AppIntent + AppShortcutsProvider (M9)
NexAIHubTests/
  SSEParserTests, MarkdownParserTests, ThinkSplitterTests, SyntaxHighlighterTests,
  ConversationCodingTests, EndpointSelectionTests, ...
```
XcodeGen picks up every file under `NexAIHub/` automatically; no project edits needed for new files.

## 2. Data models

```swift
struct Conversation: Codable, Identifiable, Hashable {
    var id: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var pinned: Bool
    var deleted: Bool              // tombstone for sync
    var model: String?             // model key
    var presetID: UUID?
    var params: GenerationParams?  // per-chat override
    var systemPrompt: String?
    var messages: [ChatMessage]
    static func == (l: Self, r: Self) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}
struct ChatMessage: Codable, Identifiable, Hashable {
    enum Role: String, Codable { case system, user, assistant }
    var id: UUID
    var role: Role
    var content: String            // final visible text (think tags removed)
    var reasoning: String?         // thinking text
    var attachments: [Attachment]
    var createdAt: Date
    var model: String?
    var stats: GenerationStats?
    var jobID: String?             // while generating / for resume
    var state: State               // .done, .streaming, .error(String) -> encode as string + errorMessage
}
struct GenerationStats: Codable, Hashable {
    var ttftMs: Int?; var tokensPerS: Double?; var completionTokens: Int?
    var promptTokens: Int?; var totalMs: Int?; var tokensEstimated: Bool
}
struct Attachment: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case text, image }
    var id: UUID; var kind: Kind; var name: String
    var text: String?              // for .text
    var imageFile: String?         // file name in Application Support/Images (jpeg, max 1600 px, quality 0.8)
}
```
Wire format for sync: the same Codable JSON, dates as `secondsSince1970` (the
bridge compares numbers), keys snake_case (`keyEncodingStrategy = .convertToSnakeCase`),
so `updatedAt` becomes the required top-level `updated_at`. Use the same
encoder settings for local files.

## 3. Persistence

- Conversations: `Application Support/Conversations/<id>.json`, one file per conversation,
  written atomically (`Data.write(options: .atomic)`), on a background `Task.detached`,
  debounced 0.5 s while streaming. Index = in-memory list built at launch (decode all; fine for < 2000 chats).
- Images: `Application Support/Images/<uuid>.jpg`.
- Stats history: `Application Support/stats.json` (cap 5000 entries).
- Presets: `Application Support/presets.json` (built-ins are added in code, not saved).
- Settings: UserDefaults. Token: Keychain only (service `com.diam0ndnex.nexaihub`, account = connection id).

## 4. Networking

- `BridgeClient(baseURL:token:)`, `URLSession` with `timeoutIntervalForRequest = 15`
  (load model: per-request timeout 620 s). Decoder `convertFromSnakeCase`, `secondsSince1970`.
- Errors: `enum BridgeError: LocalizedError { offline, unauthorized, server(code, message), decoding, timeout }`
  with friendly `errorDescription`.
- Streaming: `let (bytes, response) = try await session.bytes(for: request)`; iterate
  `bytes.lines`; feed `SSEParser`. Note: `lines` drops empty lines, so the parser
  must treat a new `event:` line as the start of a new event and dispatch when it
  has both event and data (bridge always sends `event:` then one `data:` line).
- `ChatController.send()` flow:
  1. append user message + empty assistant message (`.streaming`), save;
  2. `POST /v1/chat/jobs` -> store `jobID` in the assistant message;
  3. stream from `from = deltasReceived`; append deltas into a buffer; flush buffer to the
     published message at most every 50 ms;
  4. on network error/app background: keep `jobID`, mark "reconnecting", retry with
     backoff (0.5, 1, 2, 4 s, max 8 s) using `from` = count of deltas received; on
     foreground or path change retry immediately;
  5. on `done`: run `ThinkSplitter` on content, set stats, save, `StatsStore.add`, haptic;
  6. Stop: `POST /cancel`, mark done with what we have.
- On app launch, any message still `.streaming` with a `jobID` is resumed (GET job;
  if done, take its content; if running, stream).
- Request messages: system prompt (preset/chat) first, then history. Text attachments
  appended to the user content as "File: name\n```lang\n...\n```". Image attachments
  become `image_url` parts (base64 JPEG data URL).

## 5. ConnectionManager

```swift
struct Endpoint: Codable, Hashable { var kind: Kind; var host: String; var port: Int }  // kind: lan, tailscale, tailscaleDNS, custom
struct BridgeConnection: Codable, Identifiable { var id: UUID; var name: String; var endpoints: [Endpoint] }
enum LinkState { case unknown, connecting, connected(Endpoint, latencyMs: Int), offline(String) }
```
- `probe()`: ping all endpoints in parallel (`withTaskGroup`, 2.5 s timeout each);
  choose by priority lan < tailscaleDNS < tailscale < custom among the ones that answered,
  ties by latency. Pure function `chooseEndpoint(results:)` (unit tested).
- Re-probe on: launch, scenePhase active, `NWPathMonitor` change, any request failing
  with a connection error, and every 30 s while offline.
- `client` property returns a `BridgeClient` for the active endpoint or throws `.offline`.
- Supports several saved laptops (one active).

## 6. Performance rules

- Chat list and message list: `List`/`LazyVStack`, stable ids.
- Markdown: parse finished messages once and cache `[MDBlock]` by message id + content hash.
  While streaming, re-parse only the streaming message, max every 100 ms.
- Syntax highlighting: on finished code blocks only (streaming code shows plain monospaced).
- SystemMonitor polls only while Dashboard or a stats tile is visible (`onAppear`/`onDisappear` counter).
- Images: downscale before saving and sending.
- No work on the main thread for file IO or JSON encoding of big conversations.
