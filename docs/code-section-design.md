# Code section — design proposal (M15)

Status: **proposal only, nothing built.** Two options compared, one
recommended. The decision is the user's; this document exists so the
choice can be made in one read.

Context: Nex AI Hub is one combined app (iPhone + iPad, one IPA) with a
stdlib-only Python bridge on the laptop as the single data path. The
user prefers one combined app over separate ones, so a "Code" section
has to live inside the existing tab shell and ride the same bridge
token, rate limiting and https story as everything else.

## What already exists (the free head start)

From M7/M11, the files layer is done and tested:

- `GET /v1/files/roots`, `/v1/files/list?root=&path=` — roots, folders,
  icons, sizes, dates, in-folder search.
- `GET /v1/files/read?root=&path=` — text with line numbers, language
  detection, truncation flag, 415 on binary.
- `POST /v1/files/write` — `expected_modified` conflict check (409),
  secret files blocked (403), 25 MB body cap.
- App side: `FileStore` (roots, breadcrumbs, navigation), `FilesView`
  (listing, search, drag & drop), `FileViewerView` (~450 lines: line
  numbers, **syntax highlighting**, read mode **and edit mode with
  save**), "Ask about this file" into a chat, attachments.

So Option A starts from a working single-file viewer/editor with
highlighting and conflict-checked saves. What it lacks for a "Code
section": a file tree (only one-folder-at-a-time breadcrumbs), a diff
view, git status, and multi-file comfort (tab-like switching, unsaved
change markers).

## Option A — light built-in editor (extend what exists)

**Shape.** A sixth tab (or a Files-tab mode) with:

- Sidebar tree of the repo root (lazy `files/list` per folder, cached in
  the store; the roots API already caps traversal and hides secrets).
- Editor pane = today's `FileViewerView` edit mode, promoted: unsaved
  marker, save = `files/write` with `expected_modified` (409 → reload
  or overwrite prompt), open/close via the tree.
- Diff view: read the on-disk version (`files/read`) and diff it
  against the editor buffer in-app (line-level LCS on the bridge or in
  Swift; both sides are text). Shows added/removed/changed lines
  before saving; also used for the 409 conflict ("their version vs
  yours").
- Git status: new bridge route `GET /v1/git/status` shelling
  `git status --porcelain=v2 -b` in the root (the bridge already shells
  `lms ps`, so subprocess use is established and stdlib-only), plus
  `GET /v1/git/log?path=&n=` if history is wanted later. Status badges
  on tree rows (M/??/D), branch name in the sidebar footer.
- iPad: sidebar-adaptable like Chats (M8 precedent); Cmd+S save,
  Cmd+P quick-open reusing the files search.

**Cost.** Roughly one milestone of app work (tree + diff + git route +
tests); no new servers, no new dependencies, no new auth. Everything
rides the existing bridge token, rate limiting, `tailscale serve`
https and offline/keep-awake story.

**Limits accepted.** No extensions, no integrated terminal, no
language-server intelligence (only tokenized highlighting), diff is
line-level not word-level, git is porcelain-level (no rebase UI).

## Option B — VS Code tunnel in a WKWebView

**Shape.** The laptop runs `code tunnel` (or the VS Code server
behind `tailscale serve`); the app embeds a WKWebView pointed at the
tunnel URL with a token/cookie in `NSHTTPCookieStorage`; the Code tab
is "the whole editor" and the app's own files UI stays for quick looks.

**What it buys.** The real VS Code: extensions, integrated terminal,
git graph, search across files, smart diff, language servers,
settings sync. Zero editor code in the app.

**What it costs.**

- A second always-on server on the laptop (`code tunnel`), its own
  lifecycle, its own failure modes and its own port/https story — the
  bridge stays the data path for everything else, so the app would
  depend on two laptops-side services.
- Auth: the tunnel's login cookie/token in a web view (Keychain on the
  app side, cookie jar in the web view) — one more secret to manage,
  and web-view cookies survive poorly across reinstalls.
- WKWebView realities on iPad: keyboard-shortcut capture fights the
  app's Cmd+N/Cmd+K/Cmd+1..6 shell shortcuts; selection/copy gestures
  differ from native; large files and terminal output get heavy;
  no offline (tunnel down = blank tab, needs a friendly error view).
- The combined-app promise weakens: it is a separate app embedded in
  a tab, with its own look and feel next to the design system.
- Updates: VS Code web UI changes under a pinned tunnel version.

## Comparison

| Criterion | A: built-in editor | B: VS Code tunnel |
|---|---|---|
| New laptop services | none (bridge only) | `code tunnel` + lifecycle |
| App dependencies | none | WKWebView + cookie auth |
| Works offline / tunnel down | yes (bridge local) | no |
| Editing power | highlight + save + line diff | full IDE |
| Git | status badges + diff vs disk | full git UI |
| One-app feel | native, design system | embedded web app |
| iPad shortcuts / gestures | native shell | web view captures |
| Build cost | ~1 milestone | ~1 milestone + ops burden |
| Risk | diff/tree polish | web-view quirks, second server |

## Recommendation

**Option A**, in phases, because it is the only option that keeps the
three standing constraints true: one combined app, zero dependencies,
and one laptop-side data path (the bridge). The files API and the
viewer/editor already cover ~60 % of it, so the marginal work is a
tree, a line diff and a porcelain git route — all stdlib or existing
Swift. Option B is the right answer if the user ever wants extensions
or a real terminal on the iPad; that can arrive later as a *second*
Code mode without throwing A away (the tree and git status are useful
in both).

**Phased plan if A is chosen:**

1. A1 — file tree sidebar in Files (lazy list + cache + selection
   sync with the existing breadcrumbs), unsaved-change marker.
2. A2 — diff view (buffer vs disk, line-level) used by save and by the
   409 conflict prompt.
3. A3 — `GET /v1/git/status` (+ bridge tests against a temp repo),
   status badges and branch label in the sidebar.
4. A4 — polish: Cmd+S/Cmd+P, iPad split (tree + editor), reopen-last
   file per window.

**Open questions for the user:**

- Should Code be its own tab (six tabs total) or a mode inside Files?
- Is a word-level diff needed, or is line-level enough?
- Git history (log/blame) in scope for the Code milestone, or later?

## Decision

_Waiting for the user's choice: A (built-in, phased), B (VS Code
tunnel), or A-then-B._