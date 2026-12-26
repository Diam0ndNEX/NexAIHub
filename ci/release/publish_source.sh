#!/usr/bin/env bash
# Adds a released build to the FlareStore source on the `source` branch:
#   https://raw.githubusercontent.com/Diam0ndNEX/NexAIHub/source/source.json
# A branch of its own, so updating it never starts a build.
# usage: publish_source.sh <tag> <ipa file> <build number>
set -euo pipefail
TAG="$1"; IPA="$2"; BUILD="$3"
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
VERSION=$(grep -m1 'MARKETING_VERSION:' project.yml | cut -d'"' -f2)
SIZE=$(stat -c%s "$IPA")
WORK=$(mktemp -d)/src
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
if git ls-remote --exit-code --heads origin source >/dev/null; then
  git fetch -q --depth 1 origin source
  git worktree add -q -B source "$WORK" FETCH_HEAD
else
  git worktree add -q --detach "$WORK"
  git -C "$WORK" checkout -q --orphan source
  git -C "$WORK" rm -rqf .
fi
PYTHONDONTWRITEBYTECODE=1 python3 ci/release/update_source.py "$WORK/source.json" \
  "$VERSION" "$BUILD" "$TAG" "$(basename "$IPA")" "$SIZE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cp NexAIHub/Assets.xcassets/AppIcon.appiconset/AppIcon.png "$WORK/icon.png"
git -C "$WORK" add -A
git -C "$WORK" commit -qm "NexCore $VERSION ($BUILD) in the source"
git -C "$WORK" push -q origin source
