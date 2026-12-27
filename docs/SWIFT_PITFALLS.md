# Swift / SwiftUI pitfalls (read before writing Swift; check when a build fails)

The CI runs on `macos-latest` (Swift 5 language mode, iOS 18+ target). Runner images
drift: pick the simulator via `xcodebuild -showdestinations` (see test.yml), not a
hard-coded device — simctl may boot device types xcodebuild's resolver rejects.
These are real errors seen in earlier projects by this same agent setup, plus common traps.

## Seen before (fix exactly like this)
1. `navigationDestination(item:)` / `sheet(item:)` -> the item type must be `Hashable`/`Identifiable`.
   Make model structs `Hashable` (hash by `id`).
2. "Cannot find type 'View' in scope" -> every SwiftUI file needs `import SwiftUI`
   (and `import WebKit`, `import Charts`, `import PhotosUI`, `import Speech`, `import AVFoundation`,
   `import Network`, `import AppIntents`, `import UniformTypeIdentifiers` where used).
3. "self used before all stored properties are initialized" in a View `init` ->
   create objects as local constants first, then assign `_x = StateObject(wrappedValue: local)`.
4. Memberwise init argument order must match property declaration order.
5. Do not invent APIs. If unsure an API exists in iOS 18 SDK, use a simpler known one.
   Examples of APIs that do NOT exist / do not compile here: `URLResponse.download(with:)`,
   `.glassEffect`/`WebView` without `if #available(iOS 26.0, *)`; `@Observable` macros are
   allowed by SDK but this project uses ObservableObject only - do not mix.
6. Content sitting under the status bar / Dynamic Island: do not put `.ignoresSafeArea()` on
   content that has text or controls. Only backgrounds ignore safe areas.

## The bridge contract in Swift (bugs that shipped in 3.0)
- `.convertFromSnakeCase` turns `job_id` into `jobId`. A property named `jobID` never decodes.
- Milliseconds and speeds are floats. `Int?` fails on `812.3`, and `try?` then hides it.
- `nil` in an Encodable body is left out. To clear a field, send `""`.
- Add a call for every new route to `LiveBridgeTests.testEveryAnswerDecodes`.
- A `Task` stored in a view dies with it: long work belongs in a store.

## Common traps
- `while let task { await task.value }`: only when the task sets that property to nil itself,
  as its last step. Awaiting a finished task does not give way, so if the caller clears it, a
  waiter that wakes up first loops forever and the app freezes (happened in `ChatStore.sync()`).
- `onChange(of:)`: use the iOS 17+ form `.onChange(of: value) { oldValue, newValue in }` or
  `.onChange(of: value) { }` (zero-parameter). The one-parameter closure is deprecated (warning only).
- `@MainActor` stores: call them from `Task { @MainActor in ... }` inside callbacks
  (URLSession delegates, NWPathMonitor handler, AVSpeech callbacks).
- `Task.detached` closures cannot capture main-actor state directly: copy values into locals first.
- `TabView` iOS 18 syntax:
  ```swift
  TabView(selection: $tab) {
      Tab("Chats", systemImage: "bubble.left.and.text.bubble.right", value: AppTab.chats) { ChatsRoot() }
      Tab("Models", systemImage: "cpu", value: AppTab.models) { ModelsView() }
  }
  .tabViewStyle(.sidebarAdaptable)
  ```
- `MeshGradient(width: 3, height: 3, points: [SIMD2<Float>], colors: [Color])` needs exactly 9 points and 9 colors.
- Swift Charts: `import Charts`; `Chart(samples) { LineMark(x: .value("Time", $0.date), y: .value("GPU", $0.gpu)) }`.
  Optional values must be unwrapped/filtered first.
- `AttributedString(markdown:options:)` throws -> use `try?` with a plain fallback. For inline only:
  `AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)`.
- `URLSession.bytes(for:)` returns `(URLSession.AsyncBytes, URLResponse)`; `.lines` skips empty lines.
- Keychain: `kSecClassGenericPassword`, `kSecAttrService`, `kSecAttrAccount`, `kSecValueData`;
  add with `kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock`. Delete before add to avoid `errSecDuplicateItem`.
- `getifaddrs` in Swift: iterate `ifaddrs` linked list, check `ifa_addr.pointee.sa_family == UInt8(AF_INET)`,
  interface names `en0` (Wi-Fi). Convert with `inet_ntop`. Remember `freeifaddrs`.
- `NWPathMonitor` must be started on a queue: `monitor.start(queue: DispatchQueue(label: "net"))`.
- `PhotosPicker` -> `loadTransferable(type: Data.self)`; downscale with `UIGraphicsImageRenderer`.
- `fileImporter(isPresented:allowedContentTypes:allowsMultipleSelection:)` -> security scoped:
  `url.startAccessingSecurityScopedResource()` / `stop...`.
- `SFSpeechRecognizer.requestAuthorization` + `AVAudioSession` category `.record`, mode `.measurement`,
  `requiresOnDeviceRecognition = true` if `supportsOnDeviceRecognition`.
- App Intents in the main target: `struct AskNexIntent: AppIntent { static var title: LocalizedStringResource = "Ask NexCore"; static var openAppWhenRun = true; @Parameter(title: "Prompt") var prompt: String; func perform() async throws -> some IntentResult { ...; return .result() } }`
  plus `struct NexShortcuts: AppShortcutsProvider` with phrases that contain `\(.applicationName)`.
- `@Parameter(title:defaultValue:)` does NOT compile (no exact matches) - use an optional
  parameter (`var flag: Bool?`) and `?? false` in `perform()`.
- `AppShortcut` labels are `(intent:phrases:shortTitle:systemImageName:)` - `phrases` is an
  ARRAY of strings with `\(.applicationName)` interpolation, not a single `phrase:` label.
- `FileRepresentation(exportedContentType:)`'s content closure must return
  `SentTransferredFile`, NOT a `URL` - when unsure, skip Transferable and share a
  temp-file `URL` through `ShareLink(item: url)` (the ExportedChat pattern).
- 2-arg `.onChange(of: value) { _, new in }` fell back to the deprecated 1-arg form
  when observing an optional struct nested inside a `@MainActor` class; observing a
  plain-typed key instead (`.onChange(of: store.pending?.id)`) keeps the 2-arg form.
- The built-in presets live on **`PresetLibrary`** (`defaultPreset`, `builtIns`,
  `resolve`) - the `Preset` struct itself has no static members.
- Local notifications: `UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])`; no entitlement needed.
- Never use `fatalError`, `try!`, or force unwrap on data from the network or disk.
- Unit tests: `@testable import NexAIHub`; test only pure logic (parsers, encoders, selection); no network.
- Switch over enums must be exhaustive; add `@unknown default` for system enums.
- `String(format:)` with `%d` needs `Int32`/`CVarArg`; prefer `"\(value)"` or `.formatted()`.
- Long `body` expressions -> "the compiler is unable to type-check this expression in reasonable time":
  split into smaller computed properties / subviews.

## Reading CI errors
- The workflow prints `===== ERRORS =====` with unique `error:` lines. Fix the FIRST error
  first; later ones are often follow-ups.
- `gh run view <id> --log-failed` shows the failing step log.
- Test job: look for `Test Case ... failed` and the `XCTAssert` line, or `LAUNCH FAILED` (crash at
  start: usually a force unwrap, a missing resource, or an infinite view update loop).

## Strings: grapheme clusters
- `"\r\n"` is ONE `Character` (a CRLF pair is a single grapheme cluster), so a loop over `String`
  characters that tests `ch == "\r"` / `ch == "\n"` never sees the halves of a CRLF pair.
  Split or scan newlines over `unicodeScalars`, and write scalar comparisons with `\u{000D}` /
  `\u{000A}` escapes so the source stays free of raw control characters.
