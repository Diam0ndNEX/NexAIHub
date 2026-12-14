# PROGRESS

## Milestones
- [x] M0 - Pipeline proof (repo + Build IPA green + Tests green)
- [x] M1 - Bridge core (auth, pairing, status, system, models, chat jobs + resume, fake mode, tests)
- [x] M2 - Bridge extras (files, conversation sync, keep-awake, scripts, tests)
- [x] M3 - App foundation (design system, client, SSE, connection manager, onboarding, tab shell)
- [x] M4 - Chat core (list, streaming jobs, markdown, code, thinking, stats, persistence)
- [x] M5 - Chat power features (actions, presets, attachments, context meter, search, voice)
- [ ] M6 - Models, Dashboard, Stats, Benchmark
- [ ] M7 - Files
- [ ] M8 - iPad excellence and polish
- [ ] M9 - Sync, offline, notifications, App Intent, full Settings
- [ ] M10 - Final quality pass + README

## Current milestone
M5 - Chat power features. M4 is DONE (fix4 -> Tests 49238788667 green,
Build 49238788736 green - both verified on disk). M5 chunk 1 written and
pushed: message actions (long-press context menu: copy, share, edit &
resend, regenerate, delete, read aloud via MessageSpeaker/
AVSpeechSynthesizer), Markdown export (ChatExporter + ExportedChat +
ShareLink sheet + Export entry in the chats-list context menu),
ChatController refactor (send -> startJob + regenerate/editResend/
deleteMessage), PresetLibrary.resolve, ChatExporterTests.

Chunk 1 is now GREEN: fix2 Build IPA 49262114364 SUCCESS (export via
temp .md file URL + ShareLink(item: URL, preview: SharePreview) - no
Transferable needed).

M5 chunk 2 (attachments) is DONE - Build IPA 49271041995 SUCCESS
(9d15dc5):
- Features/Chats/Attachments.swift: AttachmentVault (image JPEG storage
  in Application Support/Images, 1024 px downscale via UIGraphicsImageRenderer),
  ChatRequestBuilder (pure: text attachments -> fenced blocks with the
  file name, images -> image_url data-URL parts, skipped when data is
  gone), PendingAttachmentsRow chips with remove.
- ChatController: send(..., attachments:), title seed falls back to the
  attachment name; makeRequest builds attachment content via
  ChatRequestBuilder.
- ChatView: paperclip menu (File… via fileImporter text types, Paste
  text), PhotosPicker (max 4), staged-attachment chip row, vision
  warning banner when the effective model has vision == false, send
  enabled with attachments only.
- MessageRowView: user messages render image thumbnails + file chips.
- NexAIHubTests/ChatRequestBuilderTests.swift: 6 tests, all green.
M5 chunks left: 3) chat settings sheet (preset + params) + context
meter, 4) voice input (SFSpeechRecognizer) - droppable per escape rule,
then the final M5 [test] commit.

M5 chunk 3 (settings sheet + context meter) is DONE - Build IPA
49315729960 SUCCESS (e9247b9):
- Features/Chats/ContextMeter.swift: pure enum (estimate = chars/4 per
  message + system prompt + 64 per image attachment; contextLimit =
  loadedContext when loaded else maxContext, nil = hidden; fraction;
  overThreshold at 0.85; trimmed drops oldest whole exchanges but keeps
  at least the last exchange; effectiveSystemPrompt; summaryRequest =
  the model writes the summary, no local heuristic) + ContextMeterBanner
  (meter + "Trim oldest" / "New chat with summary" buttons) +
  ContextMeterRow (settings-sheet row, colors at 70% / 85%).
- Features/Chats/ChatSettingsSheet.swift: preset picker (switching a
  preset resets the params override to that preset's params),
  system-prompt TextEditor override + "Clear override", parameter
  sliders (temp, topP, topK, minP, repeatPenalty, maxTokens with
  0 = Unset) via a paramSlider get/set-closure helper + "Reset to
  preset" (disabled when already equal), Context section with
  ContextMeterRow; edits persist through ConversationStore.update
  (debounced), preset switch uses debounce: false.
- ChatView: slider.horizontal.3 toolbar button opens the sheet;
  contextState computed property; ContextMeterBanner above the composer
  when >= 85%; trimOldest / newChatWithSummary actions (new chat gets
  the summary draft and sends it, then the openConversation hook
  navigates there); preset(for:) now delegates to PresetLibrary.resolve.
- ChatsView: passes openConversation { selectedConversation = $0 }
  into ChatView at both call sites.
- NexAIHubTests/ContextMeterTests.swift: 8 tests covering estimate
  (chars/4, attachments, system prompt, empty), contextLimit
  (loadedContext preference, maxContext fallback, unknown/nil keys),
  fraction/threshold edge cases and all three trimmed scenarios.

M5 chunk 4 (voice input) is DONE - Build IPA 49324875020 SUCCESS
(96558ed):
- Features/Chats/Attachments.swift: ChatView extension (attachmentMenu,
  processPhotos, importFiles, pasteText, visionWarningBanner +
  trimOldest / newChatWithSummary context actions) + VoiceInputController
  (@MainActor, SFSpeechRecognizer lazy auth via withCheckedContinuation,
  on-device preferred, AVAudioEngine tap streams partial results into
  liveText, final transcript handed to the composer on stop, stopped on
  view disappear) + VoiceInputView (mic/waveform button + live caption).
- ChatView: mic button next to send; @StateObject voice; attachment and
  context state moved out to keep the file lean; private -> internal
  where the extension needs them.
- Fix round (d05c11c -> 96558ed): missing `import PhotosUI`, `onFinal`
  stored property, `self.liveText` in the recognition closure.
All M5 chunks done: 1 actions + export, 2 attachments, 3 settings +
context meter, 4 voice input. Next: the final M5 [test] commit
(ContextMeterTests + ChatRequestBuilderTests + ChatExporterTests run in
CI) and tick M5.

## Next step
M6 - Models, Dashboard, Stats, Benchmark (plan chunked like M4/M5):
1. Models tab: ModelsView (list rows, Loaded/Vision badges) + LoadModelSheet
   (context-length presets + warning + progress + result).
2. Dashboard tab: DashboardView with LiveTilesGrid (GPU %, VRAM, temp,
   power, CPU %, RAM, battery, speed) + HistoryChartsView (Swift Charts)
   + WarningsBanner + keep-awake toggle.
3. Stats tab: StatsView (per-model averages, tokens today/week, tok/s
   chart) + BenchmarkView (short/medium fixed prompts, TTFT + tok/s,
   compare with previous runs).

## Build log
- dc037b2 [test] re-trigger (acd1fda + acd1fda pair was cancelled in
  queue): Build IPA SUCCESS (49329061466) + Tests SUCCESS (49329061371)
  - Executed 74 tests, 0 failures, LAUNCH OK after 10 s. M5 COMPLETE.
- 96558ed M5 chunk 4 fix: Build IPA SUCCESS (49324875020). M5 DONE.
- d05c11c M5 chunk 4 voice input: Build IPA FAILED (49322876547) -
  missing PhotosUI import, onFinal not a stored property, liveText
  capture, private access in the ChatView extension -> fixed by 96558ed.
- e9247b9 M5 chunk 3: ContextMeter + ChatSettingsSheet +
  ContextMeterTests + ChatView/ChatsView wiring: Build IPA SUCCESS
  (49315729960). Tests job skipped (no [test] in message).
- 9d15dc5 M5 chunk 2 attachments: Build IPA SUCCESS (49271041995).
- (pending) M5 chunk 2 attachments: AttachmentVault + ChatRequestBuilder
  + composer UI + user-message rendering + 6 unit tests. Awaiting run.
- 957896b M5 chunk 1 fix2: Build IPA SUCCESS (49262114364). Chunk 1 done.
- (pending) M5 chunk 1 fix2: export via temp .md file URL +
  ShareLink(item: URL, preview: SharePreview). Replaces both failed
  DataRepresentation attempts (49252886621, 49254754415). Awaiting run.
- 2eafe4d M5 chunk 1 fix: Build IPA FAILED (49254754415) -
  DataRepresentation(contentType:) resolved to the importing: overload;
  ShareLink(item: ExportedChat) no exact match. -> fixed by fix2 above.
- (pending) M5 chunk 1 fix: DataRepresentation(exportedContentType:
  exportedFileName:) does not exist -> DataRepresentation(contentType:) { }.
  Build 49252886621 failed on ChatExporter.swift:71 (exportedFileName
  keypath) + cascade at :87; fixed. Awaiting rerun.
- 56f64d6 M5 chunk 1: Build IPA FAILED (49252886621) - see fix above.
- 51bc19c M4 fix4 (testChatMessageRoundTrip fixed whole-second createdAt):
  Build IPA SUCCESS (49238788736) + Tests SUCCESS (49238788667). M4 DONE.
- 242b0d4 M4 [test]: Build IPA SUCCESS (49226100890); Tests FAILED
  (49226100876): Executed 55 tests, 1 failure -
  ConversationCodecTests.testChatMessageRoundTrip: XCTAssertEqual(decoded,
  message) false while both descriptions print identically -> Date() has
  sub-second precision that .secondsSince1970 JSON round-trip loses.
  -> fixed by the pending commit above.
- 2f2cfe7 M4 wiring: NexAIHubApp creates ConversationStore/StatsStore/
  ModelStore/ChatController as shared instances (local constants per
  SWIFT_PITFALLS #3), injects all as environmentObjects, loads conversations on
  launch; MainTabView uses ChatsView (placeholder deleted); ChatsView adds
  `.task { await modelStore.refresh() }`. Build IPA SUCCESS (49225049677).
  Tests skipped (no [test]).
- 257a0d1 M4 chat UI (ChatsView/ChatView/MessageRowView): Build IPA SUCCESS
  (49217109988). Tests skipped (no [test] in message).
- (pending) M4 chat UI: Features/Chats/{ChatsView,ChatView,MessageRowView}.swift
  (list + sections + search + undo-delete; streaming chat screen with composer,
  send/stop, jump-to-bottom, model picker, thinking blocks, stats sheet).
- 10f47c7 M4 fix3 (ChatJobCreateRequest memberwise init, finish(conversationID:)
  labels, Task<Void> in resume, ModelStore junk head + exhaustive catch):
  Build IPA + Tests SUCCESS (49213866570). Stores/markdown/highlighter compile.
- 6511cf1 M4 fix2 (flat table cells, String rest, heading font helper): failure
  (49211955611) -> fixed by 10f47c7.
- M4 chunk 1 (markdown + think + highlighter + unit tests): parsers were written
  last session but never committed; two files had interleaved two-part writes
  (MarkdownParser listItem tail, SyntaxHighlighter block-comment + firstIsUppercase
  tails dangling outside their enums) and ThinkSplitterTests had a stale duplicate
  tail. All repaired; pushing as the first M4 build.
- 4ed50ce M3 test fix (Endpoint.priority) + .gitignore: Build IPA success (49140386060);
  Tests success (49140385969) - Executed 29 tests, 0 failures, TEST SUCCEEDED,
  LAUNCH OK after 10 s. M3 complete.
- 05030ad M3 (missing await in path-monitor probe): Build IPA success (49139678745);
  Tests failed only on the priority-test bug (fixed in 4ed50ce).
- dba4850/e495a92 M3 compile fixes + scratch removal: Build IPA failure (one error
  left: ConnectionManager pathUpdateHandler await) -> fixed by 05030ad.
- a630389 M3 chunk D tests: Build IPA + Tests failure (app target did not compile yet).
- 49129527642 Build IPA (chunk A 27a3ca8): success.
- e925523 M3 chunk B: networking (BridgeClient + SSE streaming, Conversation
  models, ConnectionManager, LANScanner, ConnectionBadge).
- 53d387d M3 chunk C: app shell + onboarding (RootView, tab bar, pairing flow,
  manual connect, settings). project.yml needs no new entries (sources glob).
- Chunk D: unit tests (SSEParser, Preset/GenerationParams, ChatMessage/
  Conversation codec, endpoint selection + BridgeError + stream-event mapping).
- 49101673337 Build IPA (initial push 4095d10): success, artifact NexAIHub-ipa uploaded. M0 build condition met.
- e6d9d69 [test]: M0 pipeline proof recorded.
- Bridge tests (local, `python bridge/test_bridge.py`, --fake-llm): 41/41 checks PASS -> `ALL BRIDGE TESTS PASSED`. Covers: PIN pairing + 401/403, status, system + history, models list/load/unload, job submit, SSE stream, disconnect after 10 deltas, resume with from=10 (text equals GET job content), stats, cancel, files roots/list/read/write + traversal 403/404 + 409 conflict, conversations list/put/409/get/delete-tombstone, keepawake get/set, 404/400 errors, PIN lockout (rotate + 429).

## Decisions
- Export share sheet: `DataRepresentation` label roulette (exportedContentType
  vs contentType, exporting vs importing) failed twice on the iOS 18.5 SDK.
  Final approach: `ExportedChat.writeTemporaryFile()` writes a temp .md and
  `ShareLink(item: URL, preview: SharePreview(...))` shares it - real .md
  filename, stable API, no Transferable conformance needed.
- Message actions are long-press context menus only: messages live in a
  ScrollView/LazyVStack where `.swipeActions` would not work; swipe actions
  are deferred to M8 polish (TASK.md says "context menu + swipe/long-press").
- Repo created public via `gh repo create --source=. --push`; git identity set locally (Diam0ndNEX / diam0ndnex@users.noreply.github.com).
- Bridge split into a small package `bridge/nexbridge/` (config, sysinfo, lmstudio, jobs, handler) + `nex_bridge.py` entry, to keep files under ~400 lines.
- Test harness: daemon reader thread + queue so the deadline loop never blocks on readline; free port via socket.bind(0); faulthandler 120 s hang dump.
- Server fixes found by the test: `authorized()` now also accepts tokens issued by `/v1/pair` (store.check_token); `POST /v1/chat/jobs/{id}/cancel` was routed as GET-only -> 404, now routed for POST; `pin.py` lock is an RLock (check() calls rotate() under the lock).
- Default config root = parent of the repo folder ("Projects"); `bridge/data/config.json` corrected accordingly.

## Environment notes
- Python: `python` works (3.12.0). Git 2.56.1. `gh` IS on PATH (2.106.1), authed as Diam0ndNEX with scopes repo+workflow.
- Terminal shell-integration output capture is flaky; redirect long outputs to a file and read it.
- PowerShell `>` redirection writes UTF-16; lms CLI output must be decoded defensively (utf-8 first, fall back to utf-16, strip BOM) in subprocess code.
- lms real output format (from `lms ls --json` / `lms ps --json`):
  - ls entries: `modelKey, format("gguf"), displayName, publisher, path, sizeBytes, paramsString("35B-A3B"), architecture("qwen4exp"), quantization{name("IQ4_XS"),bits}, vision(bool), trainedForToolUse, maxContextLength`.
  - ps entries: same + `identifier, status("idle"), contextLength` (LOADED context), `ttlMs, lastUsedTime, parallel`.
  - `lms load <model-key> --yes [--context-length N]`; `lms unload [identifier]` or `lms unload -a/--all`.
  - Currently loaded: `openuncensored_qwen4-35b-a3b-uncensored` at context 131072 (the agent's own model - never unload it).
- Default file root = parent folder of the repo (C:\Users\dimon\Documents\Projects), name "Projects".

## Dropped
- (optional features removed and why)

## BLOCKED
- (nothing)

## Final checklist (M10)
- (copy section 6 of TASK.md here and tick)
