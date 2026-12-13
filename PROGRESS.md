# PROGRESS

## Milestones
- [ ] M0 - Pipeline proof (repo + Build IPA green + Tests green)
- [ ] M1 - Bridge core (auth, pairing, status, system, models, chat jobs + resume, fake mode, tests)
- [ ] M2 - Bridge extras (files, conversation sync, keep-awake, scripts, tests)
- [ ] M3 - App foundation (design system, client, SSE, connection manager, onboarding, tab shell)
- [ ] M4 - Chat core (list, streaming jobs, markdown, code, thinking, stats, persistence)
- [ ] M5 - Chat power features (actions, presets, attachments, context meter, search, voice)
- [ ] M6 - Models, Dashboard, Stats, Benchmark
- [ ] M7 - Files
- [ ] M8 - iPad excellence and polish
- [ ] M9 - Sync, offline, notifications, App Intent, full Settings
- [ ] M10 - Final quality pass + README

## Current milestone
M0 (repo created, Build IPA run 49101673337 in progress)

## Next step
When Build IPA is green: commit PROGRESS.md with `[test]` to get a green Tests run -> M0 done -> start M1 (bridge core), run `python bridge/test_bridge.py` locally.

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

## Build log
- 49101673337 Build IPA (initial push 4095d10): success, artifact NexAIHub-ipa uploaded. M0 build condition met.

## Decisions
- Repo created public via `gh repo create --source=. --push`; git identity set locally (Diam0ndNEX / diam0ndnex@users.noreply.github.com).
- Bridge split into a small package `bridge/nexbridge/` (config, sysinfo, lmstudio, jobs, handler) + `nex_bridge.py` entry, to keep files under ~400 lines.

## Dropped
- (optional features removed and why)

## BLOCKED
- (nothing)

## Final checklist (M10)
- (copy section 6 of TASK.md here and tick)
