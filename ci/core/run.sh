#!/usr/bin/env bash
# The crucial app tests without a simulator (Linux, about two minutes): the
# app's own models, parsers and sync rules, and every answer of a real bridge.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true' EXIT
APP=$WORK/Sources/NexAIHub
TESTS=$WORK/Tests/NexAIHubTests
mkdir -p "$APP" "$TESTS" "$WORK/answers" "$WORK/data"

# Files that only need Foundation. Everything with a screen is tested by the
# IPA build (does it compile) and by the full run on a simulator.
cp "$ROOT"/NexAIHub/Models/{APIModels,ChatContext,ChatFiles,Conversation,EngineModels}.swift \
   "$ROOT"/NexAIHub/Markdown/{InlineParser,MarkdownParser,ThinkSplitter}.swift \
   "$ROOT"/NexAIHub/Core/{SSEParser,AnswerStore}.swift "$ROOT"/NexAIHub/Stores/ChatSync.swift \
   "$ROOT"/NexAIHub/Terminal/{TerminalScreen,TerminalKeys,TerminalText}.swift "$APP"
sed -n '/^struct SharedValue/,/^}/p; /^struct SharedSettings/,/^}/p' \
   "$ROOT"/NexAIHub/Stores/SettingsSync.swift | cat <(echo "import Foundation") - > "$APP/SharedSettings.swift"
cp "$ROOT"/NexAIHubTests/{MarkdownParserTests,SSEParserTests,ThinkSplitterTests,ConversationCodecTests,TerminalScreenTests,AnswerStoreTests}.swift \
   "$ROOT"/ci/core/ContractTests.swift "$TESTS"
cat > "$WORK/Package.swift" <<'P'
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "NexAIHub", targets: [
    .target(name: "NexAIHub"),
    .testTarget(name: "NexAIHubTests", dependencies: ["NexAIHub"]),
])
P

echo '{"token": "ci-only-token", "terminal_enabled": true, "engine": "llamacpp"}' > "$WORK/data/config.json"
echo '{"services": [{"id": "basalt", "name": "Basalt", "port": 8799, "start": {"command": "basalt serve \"/tmp/Qwen4-35B.basalt\" --max-context 65536 --lazy"}}]}' > "$WORK/data/services.json"
cargo build --release --locked --manifest-path "$ROOT/nexcore/Cargo.toml"
"$ROOT/nexcore/target/release/nexcore" run --port 8798 --data-dir "$WORK/data" --fake-llm > "$WORK/bridge.log" 2>&1 &
URL=http://127.0.0.1:8798
for _ in $(seq 40); do curl -sf $URL/ping > "$WORK/answers/ping.json" && break; sleep 0.5; done
ask() { curl -sSf -H "Authorization: Bearer ci-only-token" "$@"; }
get() { ask "$URL$2" > "$WORK/answers/$1.json"; }
CHAT=11111111-2222-3333-4444-555555555555
JOB=$(ask -X POST $URL/v1/chat/jobs -d '{"messages": [{"role": "user", "content": "Make a page"}],
  "chat_id": "'$CHAT'", "tools": {"files": true}}' | python3 -c 'import json, sys; print(json.load(sys.stdin)["job_id"])')
ask "$URL/v1/chat/jobs/$JOB/stream?from=0" > "$WORK/answers/reply.txt"
get status /v1/status; get system /v1/system; get system-history "/v1/system/history?seconds=60"
get stack /v1/stack; get timeline /v1/timeline; get usage /v1/usage; get checkup /v1/checkup
get updates /v1/updates; get keepawake /v1/keepawake; get jobs /v1/chat/jobs
get terminals /v1/terminals
get engines /v1/engines; get outbox /v1/outbox; get access /v1/access
ask -X POST $URL/v1/terminals -d '{"shell": "sh"}' > "$WORK/answers/terminal-new.json"
get laptop-files /v1/laptop-files; get chat-files /v1/chat/files/$CHAT
ask -X POST $URL/v1/app-settings/sync -d '{"values": {"a": {"v": 1, "t": 5}}}' > "$WORK/answers/app-settings.json"
ask -X POST $URL/v1/chat/count -d '{"texts": ["abc"]}' > "$WORK/answers/count.json"
ask -X POST $URL/v1/chats/sync -d '{"have": {}}' > "$WORK/answers/chats.json"

[ "${1:-}" = answers ] && { ls -la "$WORK/answers"; cat "$WORK/answers/reply.txt" | tail -5; exit 0; }
cd "$WORK"
NEX_ANSWERS=$WORK/answers swift test 2>&1
