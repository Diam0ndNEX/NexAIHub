# PROGRESS



## Milestones
- [x] M0 - Pipeline proof (repo + Build IPA green + Tests green)
- [x] M1 - Bridge core (auth, pairing, status, system, models, chat jobs + resume, fake mode, tests)
- [x] M2 - Bridge extras (files, conversation sync, keep-awake, scripts, tests)
- [x] M3 - App foundation (design system, client, SSE, connection manager, onboarding, tab shell)
- [x] M4 - Chat core (list, streaming jobs, markdown, code, thinking, stats, persistence)
- [x] M5 - Chat power features (actions, presets, attachments, context meter, search, voice)
- [ ] M6 - Models, Dashboard, Stats, Benchmark  (chunk 1 Models DONE; Dashboard, Stats, Benchmark next)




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
- ChatView: paperclip menu (FileÔÇª via fileImporter text types, Paste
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










M6 - Models, Dashboard, Stats, Benchmark (plan chunked like M4/M5):
1. Models tab: DONE (chunk 1) - ModelsView + LoadModelSheet, green.
2. Dashboard tab: WRITTEN (chunk 2) - DashboardView with LiveTilesGrid (GPU %, VRAM, temp,
   power, CPU %, RAM, battery, speed) + HistoryChartsView (Swift Charts)
   + WarningsBanner + keep-awake toggle + StatsRootView link.
   SystemMonitor polls /v1/system every 2 s while Dashboard is visible.
   Build 49459967002 failed (SystemSample not Identifiable) -> fix committed.
3. Stats tab: WRITTEN (chunk 3) - StatsRootView (tabbed: Stats | Benchmark),
   StatsView with real data (counters today/week, per-model averages, speed
   summary), BenchmarkView placeholder. StatsStore now persists generation
   history (last 5000 entries) with aggregations (averageTokensPerS,
   averageTTFT, tokensToday, tokensThisWeek, perModelStats).
   Awaiting build check on fix (SystemSample Identifiable).
