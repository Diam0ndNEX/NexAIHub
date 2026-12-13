# Design: Nex AI Hub

Goal: feels like a premium Apple app. Calm, dark, fast, nothing janky. Every
screen has a clear main action. Use native SwiftUI controls first and style them;
do not fight the system. iOS 18 SDK only: use `.ultraThinMaterial` / `.regularMaterial`
for glass (NOT `.glassEffect`, which is iOS 26 and does not compile here).

## 1. Brand and colors (`Theme.swift`)

- Dark default (`.preferredColorScheme` from settings: System / Dark / Light; default Dark).
- Background: deep night gradient `#0D0A28` -> `#1A0838` (top-leading to bottom-trailing),
  plus a very subtle animated `MeshGradient` (3x3, violet/indigo/cyan at 15-25% opacity,
  points drift slowly over 20 s) behind Dashboard and Onboarding only. Respect
  `accessibilityReduceMotion` (static then).
- Light mode: background `#F6F5FB` -> `#ECEAF7`, same accents.
- Accent gradient "Nex": cyan `#00D9FF` -> violet `#9E59FF`. `AccentColor` asset = `#7C6BFF`.
- Semantic: success `#3DDC97`, warning `#FFB547`, danger `#FF5C7A`, info = cyan.
- Text: primary/secondary system colors. Cards: `.ultraThinMaterial` + 1 px stroke `white.opacity(0.08)` (dark) / `black.opacity(0.06)` (light), radius 20 (continuous).
- Spacing scale 4/8/12/16/24/32. Radii: 10 (chips), 14 (buttons), 20 (cards), 24 (sheets).

## 2. Typography

- System font (SF Pro). Large titles `.largeTitle.bold()`, section headers `.headline`.
- Numbers in stats: `.system(.title2, design: .rounded).monospacedDigit().bold()`.
- Code: `.system(size: codeSize, design: .monospaced)` (setting, default 13 iPhone / 14 iPad).
- Chat text size setting (S/M/L/XL) scales message body; support Dynamic Type.

## 3. Motion and haptics

- Standard spring `.spring(response: 0.35, dampingFraction: 0.85)`; quick `.snappy`.
- New message: insert with `.move(edge: .bottom).combined(with: .opacity)`.
- Streaming: a soft pulsing caret `▍` at the end of the streaming text (opacity animation).
- Typing/connecting indicator: three dots with staggered scale animation.
- SF Symbols: use `.symbolEffect(.bounce)` on send, `.pulse` on connecting, `.variableColor` on the live dashboard icon.
- Numbers in tiles: `.contentTransition(.numericText())` with animation.
- Haptics: light impact on send, success notification on generation done, warning on errors, selection on toggles/segmented changes. Setting to disable.

## 4. Navigation

- `TabView` with `.tabViewStyle(.sidebarAdaptable)` (iOS 18) and `Tab(...)` items:
  Chats (`bubble.left.and.text.bubble.right`), Models (`cpu`), Dashboard (`gauge.with.dots.needle.67percent`),
  Files (`folder`), Settings (`gearshape`). On iPad this is a sidebar, on iPhone a tab bar.
- Chats tab: `NavigationSplitView` (conversation list | chat). On iPhone it collapses to a stack.
- A connection badge is visible in the Chats list toolbar and Dashboard header: green dot "LAN 8 ms", blue dot "Tailscale 52 ms", orange "Connecting...", red "Offline". Tap opens connection details sheet.

## 5. Screens

### Onboarding (first launch, or no connection saved)
1. Welcome: big app icon glyph (SF Symbol `sparkles` in gradient, or the "N" drawn with shapes), title "Nex AI Hub", subtitle "Your laptop's AI, on your iPhone and iPad.", button "Connect to my laptop".
2. Find laptop: explains "Make sure Nex Bridge is running on your laptop and you're on the same Wi-Fi." Live list of found bridges (name, IP) while scanning (progress ring). "Enter manually" link. "How to install the bridge" expandable help.
3. PIN entry: 6 large digit boxes, auto-advance, paste support, shake animation on wrong PIN, success checkmark animation, then "Remote access" info card (Tailscale explained in 3 short lines; shows whether a Tailscale address was received) and "Start chatting".

### Chats list
- Search field (`.searchable`), sections: Pinned, Today, Yesterday, Previous 7 days, Older.
- Row: title (1 line), preview of last message (2 lines, secondary), model chip, relative time. Streaming chats show an animated dot.
- Swipe: pin, delete (with undo toast). Context menu: rename, pin, export, delete.
- Toolbar: new chat (`square.and.pencil`), connection badge.
- Empty: illustration (stacked SF Symbols with gradient), "No chats yet", button "Start a chat".

### Chat
- Header: title (tap to rename), model picker menu (loaded models first with green dot, others "load..." which opens Load sheet), button for chat settings sheet (preset, system prompt, params with sliders + reset, context hint).
- Messages: user messages right-aligned in a gradient-tinted bubble (accent gradient at 25% over material), max width 80% (iPhone) / 640 pt (iPad); assistant messages full width, no bubble, with a small model avatar row on top ("Qwen4 35B" + time).
- Thinking block above the answer: collapsible card "Thinking... 12 s" with brain icon, expands to secondary-color monospaced text; auto-collapses when the answer starts.
- Code blocks: dark card, header with language and Copy (checkmark feedback), horizontal scroll, line wrap toggle.
- Tables: horizontal scroll, header row bold, zebra rows.
- Stats line under each finished assistant message: `0.8 s · 15.9 tok/s · 389 tok · 25 s` in caption secondary; tap -> popover with all stats.
- Error state on a message: red-tinted card with message and Retry.
- Reconnecting state: small banner on the message "Reconnecting... the laptop keeps generating".
- Composer: material bar pinned to bottom, attach button (menu: Files, Photos, Camera, Paste), growing text field (1-8 lines), mic button (hold to dictate, live waveform), send button (gradient circle, arrow.up) that becomes a stop button (square) while generating. Context meter as a thin progress ring around the attach button; colors change at 70% / 85%.
- Jump-to-bottom floating button when scrolled up during streaming.
- Empty chat: suggestion chips ("Explain this code", "Write a Python script", "Summarize a file from my laptop", "Plan my day"), model name and speed of last run.

### Models
- Header card: LM Studio server state (Running/Stopped + Start button), loaded model with context length and VRAM bar.
- List: model rows with name, `IQ4_XS · 32.2 GB · 35B`, badges (Loaded, Vision). Tap -> detail with Load/Unload.
- Load sheet: context length presets (8K, 16K, 32K, 64K, 128K, custom slider), warning "Loading replaces the current model and can take 1-3 minutes", big Load button, then progress view with elapsed seconds and spinner, success/failure result.

### Dashboard
- Grid of `StatTile`s (2 columns iPhone, 4 iPad): GPU %, VRAM (used/total GB with ring), GPU temp, GPU power, CPU %, RAM, Battery (with charging bolt), Speed (last tok/s).
- Charts (Swift Charts `LineMark` + `AreaMark` with gradient): GPU %, VRAM GB, temperature, over last 10 min; segmented control 5 / 10 / 30 min.
- Warnings banner (VRAM > 95%, temp >= 87 C, on battery: "Laptop is on battery, speed will drop").
- Keep-awake toggle card. Link "Run benchmark".

### Stats and Benchmark (pushed from Dashboard)
- Per-model averages (TTFT, tok/s, total tokens), today/this week counters, tok/s over time chart.
- Benchmark: "Run" button, live progress, result cards, history list, delta vs previous ("+4% faster").

### Files
- Roots list -> folders with breadcrumb bar; rows with SF Symbol by type (swift -> `swift`, py -> `chevron.left.forwardslash.chevron.right`, md -> `doc.richtext`, images -> `photo`, folder -> `folder.fill` in accent).
- Viewer: line numbers, highlighting, monospaced, pinch/settings for font size, toolbar: Ask about this file, Attach to chat, Edit, Share.
- Editor: plain `TextEditor` with monospaced font, Save (conflict alert: "Changed on laptop. Overwrite / Reload").

### Settings
- Sections: Connections, Appearance, Chat, Notifications & Haptics, Data, About. Native `Form` with styled headers.

## 6. iPad specifics
- Sidebar tabs, split views, `.keyboardShortcut` for actions (see TASK.md M8), hover effects (`.hoverEffect(.highlight)`) on rows and buttons, drag and drop (`.dropDestination(for: Data.self)` / `URL`) on ChatView, multiple windows (`WindowGroup` supports it; each scene has own state). Send with Return (Shift+Return newline) setting on iPad with hardware keyboard.

## 7. States (every screen must have them)
- Loading: skeleton shimmer rows/tiles, not a bare spinner.
- Empty: icon + title + one line + action button.
- Offline: card "Can't reach your laptop" + reasons (bridge not running, laptop asleep, Tailscale off when away) + Retry + "Connection settings". Cached chats stay readable.
- Error: friendly text from `BridgeError.errorDescription` + Retry. Never show raw JSON.

## 8. Accessibility
- All icon-only buttons have `.accessibilityLabel`. Tiles combine children (`.accessibilityElement(children: .combine)`).
- Minimum touch target 44x44. Contrast: secondary text on cards at least `.secondary`.
- Respect Reduce Motion (no mesh animation, no bounce) and Reduce Transparency (solid card colors).
