# Changelog

Plain lines for you as the user — newest version first. This same file
is bundled into the app: Settings > What's new shows it, and after an
update the newest entry is shown once on first launch.

## 6.1.0 - 2027-01-02

- Without a connection everything stays readable: each page shows what the laptop told
  last, and how old that is. File contents and the clipboard are never kept.
- The screen viewer turns the laptop's screen on when you open it and keeps it on while
  you watch. New buttons turn it on and off. If Windows locked itself or asks for
  permission, it now says which of the two, and how to stop the locking.
- New: send files to the laptop from the share menu of any app that shares files. Choose
  NexCore, then the folder. Several at once work too, and one can be opened there.
- New: send files to your phone. On the laptop, right-click a file, then Send to, then
  "My phone (NexCore)". They wait under Now.
- The settings of Basalt and llama.cpp show the values that are really in use, and who
  chose them: you, Basalt's settings file, the model, or the standard. Every setting of
  Basalt is there now, the choices are complete, and each one is explained.
- "Save to Files" works, and is offered wherever something can be shared: reports, logs,
  chats, tables and files from the laptop. Texts are saved as real files.
- The live connection is no longer cut off each time the app looks at the network, the
  app asks for much less data, and the log of Nex Bridge shows what happened instead of
  one pairing box after the other.
- After changing a model setting, the new value always shows, also when the connection
  was gone for a moment.

## 6.0.0 - 2027-01-02

- A new look and four tabs: Now, Chat, Model and Laptop, with the search beside them.
  Nothing was taken away; everything you knew is in one of them.
- Now: what the model is doing, as one line of light, its memory, and everything that
  waits for you in one list: scripts, problems and updates.
- New: Model. Switch between presets (Everyday, Fast, Very long, Save power, and your
  own), use another model file, and see how full the memory is.
- New: all settings of Basalt and llama.cpp, exactly those your version knows, in plain
  words and with their real names. Changes are tried at once: if the model does not
  start or answer, your old settings come back by themselves.
- New: see how fast an answer is being written while it is written, and stop it. For
  other programs, use http://127.0.0.1:8090/v1 as their address instead of port 8080.
- Laptop: what you can do and how it is, on one screen.
- New: "Undo" right after moving or renaming a file.

## 5.5.0 - 2027-01-02

- New: at home it works without Tailscale. On the same Wi-Fi the app goes straight to
  the laptop, encrypted, also when Tailscale is off on the laptop or another VPN is on
  on your iPhone or iPad. The app learns the way the first time it is connected.
- It finds the laptop again when it gets a new address in your Wi-Fi.
- New: Tailscale on the laptop is opened by itself and kept on, so you don't have to
  open it there first. If it is off, turn it on from the phone: Settings > Connection.
- Windows asks once whether your phone may connect at home: click Yes on the laptop.
  Only devices on your own network get in; nothing is opened to the internet.
- The checkup now notices when Tailscale runs but is not connected, and can turn it on.
- Connecting a new phone or iPad at home needs no Tailscale either.

## 5.4.0 - 2027-01-02

- New: Days. How many hours the laptop was on, electricity and what it cost, the
  hottest moment, what the model wrote and how much internet it used, for every day
  up to a year, also as a table.
- New: folder backups. Choose folders, and the laptop zips them every day or week and
  keeps the last few. Only zips made here are ever removed again.
- New: take back. What you moved or renamed from the phone goes back where it was, and
  each text you save keeps its older versions (not files that may hold passwords).
- New: apps and windows. Start any program of the Start menu, see which windows are
  open, bring one to the front, minimise or close it.
- New: brightness and Windows' power mode from the phone.
- New: ask the model about a file, straight from the files of the laptop.
- New: devices that may only look. They see numbers, services and problems, but no
  files, chats, screen or terminal, and can't change anything. In Settings > Security.
- New: what each device did on the laptop and when, also in Settings > Security.
- The laptop's screen: held upright, the free space under the picture is now a
  trackpad instead of black.
- New look: battery, network and the laptop page begin with a large dial and the most
  important numbers, and "Inside the laptop" is sorted into groups.
- The app's own log can be searched and shows only errors if you like.

## 5.3.0 - 2027-01-02

- New: a look inside the laptop, in Monitor and in the search.
- Battery: how healthy it is, charge cycles, the watts going in or out, how long it
  lasts, what it held over the months, and a hint when the charger gives less than
  the laptop uses.
- What went wrong: sudden shutdowns, blue screens, hardware errors and crashed
  programs, in plain words instead of Windows' numbers.
- Programs: what is installed and how large it is, which have updates (winget),
  update one or all, remove one. It runs in a terminal where you can watch.
- Starts by itself: what comes up with Windows, with a switch for each.
- Windows services: see what they do, start, stop and restart.
- Network: Wi-Fi and its signal, a speed test of the laptop, your devices on
  Tailscale, and which program uses which port.
- About this laptop: model, processor, memory, drives and their health, graphics
  driver, version of Windows.
- Automations about numbers: for example when the GPU is over 85 °C for 5 minutes,
  or the battery is under 30 %.
- Logs: all of them on one page with how many errors each has and the newest one,
  all errors together, and warnings and errors in colour.
- A report for finding a fault: checkup, services, errors and logs as one text to
  read and share. Passwords, tokens and PINs are taken out.
- The timeline also keeps what you did to files, projects and Windows from the
  phone, with icons and a filter.
- The laptop's screen says when it waits for Face ID, and lets you try again.
- New look: a Tools card on Home that opens everything with one tap, battery, CPU,
  power and free space under the dial, coloured icons, and settings that show what is
  set without opening them.

## 5.2.0 - 2027-01-02

- All of the laptop's files: every drive and every folder, also C:\ and hidden
  files. Before, NexCore refused whole drives and your user folder.
- Work with them: new folders, rename, copy, move, delete into the Recycle Bin,
  zip and unpack, several at once. Nothing is ever replaced: a copy gets its own
  name.
- Send files, photos and videos from the phone into any folder.
- Edit text files on the phone. They keep their letters and line ends, and you
  are told when the file was changed on the laptop meanwhile.
- Find files by name or by words in them, and see what takes up the space.
- The laptop's screen, live, with mouse and keyboard: tap to click, hold for a
  right click, or use the phone as a trackpad. Zoom in for small letters.
- Projects: every Git repository on the laptop, what changed, commit, pull, push,
  branches, and changes set aside and brought back.
- Builds on GitHub: see them run, read why one failed, start, repeat or cancel.
- Files that may hold passwords ask for Face ID.
- All three are under Control, and in the search. They need the same switch as
  the terminal.
- Windows, Program Files and your user folder itself can't be deleted or moved
  from the phone.
- What comes next is in docs/ROADMAP.md on GitHub.

## 5.1.0 - 2026-12-31

- The terminal is new. Behind it is a real console on the laptop, so everything
  shows and works as it does there: questions you can answer, colours, progress
  bars, full-screen programs, Ctrl+C. There is no time limit any more.
- As many terminals as you need, in tabs, two side by side on the iPad. They go
  on when you close the app, and are the same on all your devices.
- Choose the shell: PowerShell 7, Windows PowerShell, Command Prompt, Git Bash
  or Linux (WSL). Also Python, Node.js and Hermes.
- A row of keys above the keyboard that you can arrange, eight colour schemes,
  letter size by pinching, search, links, selecting and copying.
- Send files and photos into a terminal's folder and get files from it.
- "Explain the last output" asks the model on your laptop.
- A notification when a long command is done. Tap it to open the terminal.
- New in Control: automations, a search in all logs, shutdown or sleep with a
  timer, let the laptop ring, open a link on the laptop.
- New automations: when a long command in a terminal is done, for example shut
  the laptop down.
- Monitor: live numbers, tap one to see its graph, compare two graphs, export.
- Logs: only errors, letter size, explain with the model.
- Home: your terminals, and you choose the cards and their order.
- Hold the app's icon for a new terminal. Shortcuts can run a command in one.
- Processes show what each Python is there for. NexCore itself no longer starts
  one every few seconds to ask Hermes how it is.
- The checkup says when the outdated Hermes dashboard still runs, and how to move
  to the Hermes gateway.
- Fixed: alerts from the laptop came through only when something else happened.
- Fixed: text in the chat ran one piece behind.
- Fixed: when two devices changed the same chat within a hundredth of a second,
  neither got the other's change.
- The whole list, 112 points, is in docs/IMPROVEMENTS-5.1.md on GitHub.

## 5.0.0 - 2026-12-31

- The laptop side is written anew, in Rust: one program, nexcore.exe. It
  answers faster, needs less memory and no longer needs Python (only scripts in
  the chat still do). Pairing, settings, chats and services stay as they are.
- Updates of the bridge are a finished, checked program from GitHub. If a new
  one does not run properly, the old one comes back by itself.
- New: NexCore in the browser. Open the bridge's address on any device, with
  the PIN: control, logs, terminal and the timeline.
- New: automations. For example: when a service crashes, send a push. When the
  GPU is hot, stop the model. In the browser: Automations.
- New: search in the logs of all services at once. In the browser: Logs.
- New on the laptop: Connect Phone.bat shows the address and the PIN. In a
  terminal: nexcore status, up, down, pin, doctor.
- Fixed: umlauts in the output of saved commands.
- Fixed: a mistake in config.json no longer throws your settings away. A copy
  is kept.
- Fixed: a mistake in commands.json is no longer overwritten.
- Fixed: a schedule with a time of day ran an hour off on the day after the
  clocks change.

## 4.8.1 - 2026-12-27

- After a Basalt update that works, only the new version and the one before it
  stay on the laptop. Older version folders are deleted.
- Your own .bat files next to them are pointed at the new version.

## 4.8.0 - 2026-12-27

- The bridge comes back by itself. A small guard next to it starts it again
  after a crash, and also when it still runs but has stopped answering.
- A bridge update that does not run properly is taken back by itself, so an
  update from your phone can't lock you out. Settings > Updates says so.
- Watchdog: when a service can't be started again, it now keeps trying and
  tells you, also when the limit per hour is reached. Before, it gave up after
  one failed try and said nothing.
- Watchdog: Basalt is also restarted when it runs but has not answered for
  four minutes.
- A paired device stays paired as long as you use it. Before, pairing ended
  after one year.
- The bridge's log keeps what happened before a crash or a restart.
- Checkup tells you when the watchdog is off.
- Fixed: the app could freeze when two chat syncs came at the same time.

## 4.7.0 - 2026-12-26

- Basalt's own web page opens inside the app: Control > Basalt > Open Basalt's
  page. It goes over Tailscale, so Tailscale must be on on this device. Basalt's
  settings can be looked at there, but not changed.

## 4.6.0 - 2026-12-23

- The model sees pictures: from Photos, the camera, the clipboard or Files.
  Also with "Make files" off, and in the same chat on the iPad. The chat shows
  them; tap one to open it.
- Pictures are made upright and at most 1600 pixels before they are sent. The
  newest eight of a chat go to the model.
- When the model server does not take pictures, the chat says what to do.

## 4.5.0 - 2026-12-23

- Fixed: Control could show an old list ("running", the same uptime for hours).
  The laptop asked Hermes for its status while the app was waiting; when that
  took long, the app gave up. The list now never waits for it.
- Fixed: opening a service said "cancelled".
- Services can be started, stopped and restarted at the same time, and the
  card says what is going on ("stopping", "restarting").
- Fixed: the log of Nex Bridge could not be opened (without pairing PINs).
- Fixed: a restart of Nex Bridge from the app looked like it had failed.
- "Running for" now counts from the real start of a program.
- Fixed: the model speed chart was empty. It is new: writing, reading or
  drafts for the last 40 requests, tap a bar for details, kept after a restart.
- New in Monitor: internet and disk speed, GPU clock and whether heat slows it
  down, power of GPU and CPU together, battery time left, how long the laptop
  is on, lowest/average/highest below the chart, and in Usage tokens read,
  average speed and what the electricity costs.

## 4.4.0 - 2026-12-22

- Context: a ring next to the text field shows how full the model's memory is.
  Tap it to see what takes how much, what is left and which messages are the
  biggest.
- Shorten a long chat: the model sums up the older part and you can go on. You
  still see everything, and you can undo it.
- Select text and tap "Ask about this". Find in a chat. Chats get a title by
  themselves. Hold "Ask again" to choose how much it thinks. Duplicate a chat.
  Tap the numbers below a reply for details.
- Fixed: one short hiccup of the network showed "Can't reach your laptop" and
  could skip a sync.
- Fixed: text you had typed but not sent was lost when iOS closed the app.
- Fixed: long replies made the app slow while they were being written.
- Fixed: with a short length limit the model tried a long file up to 24 times,
  and a script could fill the disk with its output.
- A script that waits for your OK also sends a push, when push alerts are on.

## 4.3.2 - 2026-12-22

- New name and icon: Nex AI is now NexCore. It installs over the old app, and
  your chats and settings stay. Siri and Shortcuts use the new name too.

## 4.3.1 - 2026-12-22

- With "Make files" off, the chat only writes text and nothing is created on the
  laptop. Code now has a "Save countdown.html" button that puts a real file on
  this device, with the right name. Web pages can be opened right there.
- Attaching a file with "Make files" off reads it on this device only.
- .bat and .ps1 files are saved the way Windows expects, also with umlauts.

## 4.3.0 - 2026-12-22

- The chat can make files of any type. Ask for a web page, an Excel sheet, a
  PDF or a ZIP, then open it, save it or share it. Word, Excel, PDF, pictures
  and the like are made by a script on the laptop, and you approve each one.
- Attach any file and photos. The model reads text, PDF, Word, Excel and
  PowerPoint. It can't look at pictures, but it can work with them.
- Files on the laptop: open the folders you want in Control and download from
  them, for example what Hermes made. Files that may hold passwords stay hidden.
- Fixed: a long press on a reply shrank the whole chat and copied everything.
  Now it selects words.
- Edit a question and ask again, continue a reply that was cut off, read
  aloud, saved prompts, instructions for one chat, drafts that stay, and how
  full the model's memory is.
- Code blocks can be saved as a file.
- Coming back after a while no longer starts over: the app opens where you were
  and shows the last values until the new ones arrive.

## 4.2.0 - 2026-12-22

- Your chats are now the same on iPhone and iPad. The laptop keeps a copy, and
  each device matches it when it is connected. Chat settings, pinned commands
  and colours are shared too. Update the bridge for this. You can turn it off in
  Settings > Chat.
- Fixed: the app asked for your passcode instead of using Face ID. iOS asks once
  for permission.
- The graphs of the last 24 hours survive a restart of the bridge.
- Very long replies open much faster and scroll smoothly. Long code starts
  with its first 80 lines, with a button for the rest.

## 4.1.0 - 2026-12-22

- CPU power: Monitor shows how many watts the processor uses, with its own
  graph, and Usage counts it into the energy per day.
- Thinking now has levels: Off, Low, High and Extra high. Before, "on" always
  meant High. Low gives you some thinking without the long wait.
- The Hermes gateway's log is now in Control, next to its buttons.
- Fixed: Updates showed Basalt as version 0 and kept offering the version you
  already have.

## 4.0.0 - 2026-12-22

A completely new app, plus everything that was broken in 3.0.

- New design. Five tabs instead of seven: Home, Control, Monitor, Run and
  Chat. On iPad you get a sidebar and two columns. Four colours to choose
  from.
- Start everything with one button in the app, by Siri, or by double-clicking
  Start Everything.bat on the laptop. You see each service come up.
- Home shows the whole chain from your phone to the model, what needs
  attention, your pinned commands and what happened lately.
- Timeline: the laptop now remembers starts, crashes, alerts and commands,
  also while the app was closed.
- Checkup: finds what is wrong and fixes most of it with one tap.
- Usage: tokens, requests and energy of the graphics card per day.
- Updates: see the versions of Basalt, Hermes and the bridge, check all three
  for updates and install each one from the phone, with a progress bar. They
  start again by themselves. A Basalt version that doesn't work on your laptop
  is taken back automatically.
- Laptop controls: lock, screen off, volume, media keys, and the clipboard in
  both directions.
- Chat keeps many conversations, reads text files, and picks up where it was
  when the connection drops.
- The terminal remembers its folder and keeps running when you switch tabs.
- Search for any service, command or setting (Command-K on a keyboard).
- New alerts for a hot graphics card and a full disk. The app can lock itself
  with Face ID. More widget sizes, also for the lock screen.
- Fixed: Restart bridge lost your services, commands and settings until the
  next normal start.
- Fixed: the terminal showed an error instead of the output.
- Fixed: the watchdog restarted services you had stopped yourself.
- Fixed: slow answers from the model were requested again and again, and a
  short pause could cut a reply off.
- Fixed: a backup could bring in commands while editing was off, and old
  schedules in it ran at once.
- Fixed: the access key was written to the bridge's log, and Siri could run
  saved commands on a locked phone.
- Fixed: QR pairing over Tailscale, restoring a backup from Files, long logs
  that stopped following, the keep-awake switch, and the list of programs on
  the graphics card.

## 3.0.0 - 2026-12-19

M21 — the giant update, now released. App and bridge are both 3.0.0.
It landed in phases (each phase committed, CI-checked and logged
under an intermediate 2.2.0); this is the consolidated 3.0.0 entry:
Phase 0+1 (full review + your bug list), Phase 2 (making what exists
better), then Phase 3 (new features):

- Full review of the app and bridge: the code matched its docs; the
  real findings are the fixes below, plus a settle delay after
  "Restart bridge" so the app does not show a false error while the
  new bridge copy comes up.
- Fixed: the command editor ignored the terminal switch. Creating and
  editing saved commands now needs "terminal_enabled" or the new
  "commands_editable" switch in bridge/config.json (both off by
  default). Running existing saved commands still works; the app
  hides the editor and explains why when the switch is off.
- Fixed: starting Basalt no longer reports a false "did not come
  up". Basalt opens its port before the model is loaded and takes
  20-25 s+ to be ready; the card now shows a Loading state with the
  elapsed time (the bridge waits up to 2 minutes), plus the model,
  context and load-progress details from Basalt's health page. Any
  service with a health_url behaves the same; a service that dies
  before becoming ready shows Crashed instead of silently stopping.
- Fixed: the Hermes gateway card counted any hermes.exe (the
  dashboard and chat windows are hermes.exe too). It now asks the
  Hermes CLI ("hermes gateway status") and gets Start/Stop/Restart
  buttons that go through the CLI. The dashboard card keeps checking
  its port 9119 only.
- Fixed: model speed works when you start Basalt from your own
  "Start Basalt.bat" — the bridge reads Basalt's JSON stats endpoint
  on 8080 (/metrics) whether the bridge or your .bat started it; the
  log-tail parsing stays as the fallback.
- New: "Restart bridge" on the bridge's card. The bridge relaunches
  itself through ops/start-bridge.ps1 (the same hidden start the
  Startup folder uses) and the app reconnects by itself. Tailscale is
  now a status-only card: stopping it from the phone used to cut the
  connection the phone itself uses.
- New: ops\install-startup-task.ps1 (plus its uninstall script)
  registers the bridge as a Windows scheduled task that starts
  at boot, before login — a restart from the phone no longer leaves
  you at a login screen with nothing running. You run it yourself
  (it needs admin and asks your Windows password once; Windows stores
  it inside the task, never in the repo). Settings > Health shows
  whether this bridge copy was started before or after login, and the
  restart/shutdown confirmations say so plainly.
- Fixed: Sleep asks first and says plainly that you can't wake the
  laptop from the phone (press a key or open the lid). It uses a
  clean suspend call that does not turn into hibernate when
  hibernation is enabled, and the confirmation tells you if Windows
  might still hibernate it after a while.
- Honest: Settings > Alerts now says that iOS suspends the events
  stream seconds after the app goes to the background — alerts only
  arrive while the app is open. Real push for a closed app (ntfy)
  comes with a later phase of M21.

Phase 2 (making what exists better):

- Services cards are honest about time: a service that is starting
  or loading shows "Loading… 0m 12s" with the elapsed time instead
  of looking broken, Basalt's card shows the model, context and load
  progress from its health page, and a service that died before
  becoming ready shows Crashed.
- Live updates: a pushed service-state event refreshes the Services
  screen immediately, and both Services and Stats now support pull
  to refresh.
- New: full-screen log viewer per service ("Full log…" on any card
  with a log file): live tail while it is open, search, copy and
  share. The quick log preview on the card stays.
- Terminal rework: output streams while the command runs, a Stop
  button cancels it, the last 20 commands are kept for up/down-arrow
  history (and a history menu), "Save as command" puts the text into
  the command editor, and ANSI colour codes are stripped so the
  output is readable text.
- Emergency chat: copy (long-press) and Regenerate (long-press the
  newest reply), a system-prompt field, a Thinking on/off switch and
  an optional max-tokens limit — with a clear hint under an empty
  reply instead of a blank bubble (Qwen can spend a small limit
  entirely on thinking). Settings live in Chat settings (⋯ menu).
- Stats history now keeps 24 hours on the laptop (fine samples for
  the first 30 minutes, coarse beyond) and the chart zooms 30 min /
  6 h / 24 h.
- New: one backup file for everything. Settings > Data > Export
  backup writes your services.json, commands.json and schedules.json
  into a single shareable JSON file; Import backup replaces all three
  and the bridge picks the change up without a restart.
- iPad: the Services tab uses the space — a sidebar with the service
  list and the selected service's card beside it (the whole tab bar
  was already sidebar-adaptable).
- Under the hood: the engine forwards chat_template_kwargs (the
  thinking switch), the scheduler reloads schedules without a
  restart, and the bridge test suite grew to 253 checks.

Phase 3 (new features), part 1 — the laptop side:

- New: speed test + slowdown watch. The bridge can send one standard
  prompt to the model and record how fast it reads prompts and
  generates tokens (it trusts Basalt's own /metrics numbers when
  Basalt was started by you, and measures wall-clock otherwise).
  History is kept on the laptop; when generation speed drops below
  70% of your usual value the bridge warns and suggests a Basalt
  restart. An optional daily speed test at a set time.
- New: watchdog. If Basalt or the Hermes gateway stops unexpectedly,
  the bridge restarts it automatically — on/off per service, with a
  max restarts per hour so a crash loop can't spin forever, and a
  10-second grace so a stop you made from the phone is never "fixed"
  by the watchdog. Alerts when available RAM stays under 1 GB.
  All off by default; new config keys: "watchdog_enabled",
  "watchdog_services", "watchdog_ram_alert_mb".
- New: real push via ntfy (off by default). The bridge can publish
  alerts to an ntfy.sh topic so they arrive even when the app is
  closed. The topic is generated once — long and random — and lives
  only in bridge/config.json; it acts like a password and is never
  logged. ntfy.sh is an outside server and sees the alert text, so
  keep alert texts short and free of secrets. New config keys:
  "ntfy_enabled", "ntfy_topic".
- New: processes. Top processes by RAM and CPU plus what is using
  the GPU (nvidia-smi), and an "End process" action — for when RAM
  runs low.
- New: security endpoints. List paired devices (with last-seen
  time), remove one, and "rotate token": every device is signed out
  and pairs again with a new PIN; the phone that rotated keeps
  working with a fresh token.
- The bridge test suite grew to 303 checks.
- Version: app and bridge are 3.0.0. (The M21 phases shipped under
  an intermediate 2.2.0 so every commit stayed CI-consistent; this
  is the release.)

Phase 3 (new features), part 2 — the app side:

- New: Overview tab (the first tab). One glance at everything — model
  ready or not with its latest speed, Hermes gateway up/down, RAM
  available, GPU temperature, battery/charger and the recent laptop
  alerts — with the most used actions as buttons: restart Basalt,
  restart gateway, run speed test, open processes. It is the default
  tab now; pull to refresh works there too.
- New: Speed test screen (from Overview, or the "Speed test" shortcut
  in Siri/Shortcuts). Run one test, see the latest numbers, the
  history chart, your usual speed (the baseline the slowdown warning
  uses), the slowdown warning with a one-tap Basalt restart, and the
  optional daily test at a set time.
- New: Processes screen (from Overview). Top processes by memory and
  CPU plus what is using the GPU (nvidia-smi), with End process behind
  a confirmation — for when RAM runs low.
- New: Settings > Security. Lists every paired device with its
  last-seen time, a remove button per device, and "Rotate token":
  every device is signed out, this phone keeps working with a fresh
  token, the others pair again with a new PIN.
- New: Face ID for dangerous actions (Settings > Security, on by
  default). Terminal, laptop power, end process, the command editor
  and stopping services ask for Face ID first. Turning the setting
  off does not turn the laptop-side switches off.
- New: Siri / Shortcuts app intents — "Laptop status", "Restart
  Basalt", "Restart Hermes gateway", "Run speed test" and "Run saved
  command" (with the command's name). They work even when the app has
  never been opened in this session.
- Settings > Push alerts (ntfy): turn ntfy push on or off, see the
  topic to subscribe the ntfy app to, send a test alert, and read
  plainly that ntfy.sh is an outside server that sees the alert text.
- Settings > Watchdog: turn the watchdog on, per-service auto-restart
  switches with max restarts per hour, and the RAM alert threshold —
  all stored in the laptop's config.
- Settings > Alerts gained a "Watchdog restarts + low RAM" toggle,
  and the alerts text now points at ntfy for a closed app.
- Fixed: command history with a hardware keyboard on iOS
  (onMoveCommand is macOS-only; the arrow keys are intercepted with
  onKeyPress, and the "Command history" menu is the guaranteed path
  either way).
- New: home-screen widget ("Nex AI status"): model ready or not with
  the latest speed, RAM available and battery. The widget cannot
  reach the laptop itself, so the app writes a snapshot to the shared
  App Group container when it launches and whenever it goes to the
  background; the widget shows when that snapshot is stale. It needs
  the app to have been opened at least once.
- Docs: BRIDGE_API.md gained the new contract sections (speed test +
  slowdown watch, watchdog, ntfy, processes, security/rotate,
  chat_template_kwargs), docs/connect.md covers the startup task,
  and PROGRESS.md records the milestone.

## 2.1.0 - 2026-12-19

The big M20 update: the laptop now talks back, and the phone can do
a lot more with it.

- New: Alerts. When a service on the laptop starts or stops, when the
  battery goes low or the charger comes out, or when a scheduled
  command finishes, your phone gets a notification. Toggle each type
  in Settings > Alerts.
- New: Schedules. Run saved commands automatically — every N minutes,
  daily at a time, or weekly on a day. Create, pause and delete them
  in the Commands tab; results show up there too.
- New: Command editor. Create, edit and delete saved commands from
  your phone (they live in commands.json on the laptop). Long-press a
  command button for Edit/Delete.
- New: Recent runs. The last 50 saved-command runs (result, duration,
  output preview) are listed in the Commands tab.
- New: Laptop power. Sleep, restart or shut down the laptop from
  Settings > Laptop power — with confirmations and a cancel button
  before the timer runs out. Uptime is shown as well.
- New: Pairing QR code. Settings > Connection > "Pairing QR code"
  turns the pair link into a QR code — scan it on another phone to
  pair it instantly.
- New: The Stats chart plots CPU, GPU temperature, VRAM and battery
  too, not just RAM — pick the series in the chart's menu.
- New: The emergency chat survives closing the app now. "New chat"
  clears it.
- New: Share button on command and terminal output.
- Under the hood: the bridge (also 2.1.0 now) pushes live events —
  service state, battery thresholds, schedule results — to the phone
  over one connection instead of the app polling.

## 2.0.3 - 2026-12-19

- Added: Settings > "Pair or re-pair a laptop". Re-pairing no longer
  needs onboarding or deleting the app — if the bridge ever rejects
  your stored token, re-pairing the same laptop refreshes it in place.
- If your phone currently shows "token rejected" (401) everywhere:
  that is the bug below. Update to this build, then re-pair once from
  Settings (you will get a fresh PIN from the laptop).
- Fixed (behind the scenes): the bridge's test suite shared the real
  data folder and one test run wiped the phone's pairing. Tests now
  run in a temporary folder; the real pairings survive every run.
- Faster Services screen: the bridge checks all processes in one
  system call instead of one per service (3-6 s down to ~1 s).
- Fixed: the "Disk free space" button used wmic, which Windows 11
  removed — it returned exit 1 with no output. It now uses
  PowerShell/CIM and shows free/total GB per drive.
- Terminal is ON, and the real services.json / commands.json were
  created — the "services.json is missing" note is gone.
- Pairing no longer advertises a duplicate endpoint.

## 2.0.2 - 2026-12-19

- Fixed: after a successful manual connect the app stayed on the
  onboarding screen ("it said it worked but nothing changed"). Manual
  pairing now finishes onboarding, and a stored connection is treated
  as onboarding done — so your existing pairing takes you straight to
  the Services screen with this build, no re-pairing needed.
- Note: connect with HTTPS on. Plain HTTP to the Tailscale port
  (8443) answers "HTTP 400" — that is the Tailscale proxy, not the
  bridge.
- The bridge now reports the same version as the app (2.0.2), so the
  "bridge is outdated" warning goes away — the bridge on the laptop
  had to be restarted once to pick this up (done: ops\start-bridge.ps1).

## 2.0.1 - 2026-12-19

- Fixed: every connection attempt failed with "BAD URL" before reaching
  the laptop — the app built request addresses without the leading
  slash, which iOS rejects when a host is set. That is why pairing
  never worked. Pairing, connecting and every screen now actually
  reach the bridge.
- Connecting reminder: the bridge only listens on 127.0.0.1:8765, so
  the LAN scan (10.0.0.x) still finds 0 bridges — by design, not a
  bug. Run ops\pin.ps1 on the laptop and use the address + PIN it
  prints: host legion15ahp10.tail625cd0.ts.net, port 8443, HTTPS on
  (the phone needs Tailscale running).

## 2.0.0 - 2026-12-19

- Nex AI has a new job: the control panel for your laptop. The chat,
  files, models and agent screens are gone — the Hermes app does chat
  and agent work better.
- New Services screen (the main screen): start, stop and restart
  Basalt, llama-server, the Hermes gateway and dashboard, Tailscale
  and the bridge itself, with running state, port, PID, uptime and the
  last lines of each service's log. Stop and Restart ask first and say
  what they will interrupt.
- Basalt and llama-server share port 8080: starting one while the
  other runs explains that and offers to stop the other first.
- New Stats screen: available RAM big and colour-coded (warns under
  1.5 GB, red under 1 GB), GPU temperature and VRAM, CPU, and
  battery — with a "running on battery" warning, because your charger
  is unreliable.
- Model speed is now visible: prompt-read and generation t/s plus
  drafts-accepted, read from Basalt's log, with a small history chart.
- New Commands screen: your saved laptop commands as buttons. The app
  only ever sends the command's id, never its text, and shows the
  output. Commands marked "confirm" ask before running.
- New Terminal tab: type a PowerShell command from your phone and see
  the output. It stays off until you set terminal_enabled in the
  laptop config, it asks before every command, and it only runs behind
  your token over Tailscale — nothing is exposed to the internet.
- Emergency chat: one conversation straight to the model on your
  laptop for when the Hermes app is down. Streaming, t/s under each
  reply, a "New chat" button, nothing saved long-term, and the
  thinking-text handling from the old chat is kept.
- Real version numbers: the app is 2.0.0 and every CI build gets its
  own build number, so two IPAs can always be told apart. Settings
  shows "version (build)" for the app and the bridge, and tells you in
  plain words which one to update when they don't fit together.
- The service list, saved commands and the terminal switch live in
  config files on the laptop (services.json, commands.json,
  config.json) — change them without a new app build. Example files
  are committed; the real ones are git-ignored.
- The bridge reports its own version, and the app's end-of-milestone
  routine now bumps versions and writes a changelog entry.

## 1.0.0 - 2026-12-13

- First release: chat with your laptop's model, file and code
  browsing, a system dashboard, an agent relay, pairing with a 6-digit
  PIN over Tailscale or the LAN, rate-limited tokens, and a shareable
  activity log.