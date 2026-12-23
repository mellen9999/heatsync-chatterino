#!/usr/bin/env bash
# re-vendor the site's contract vectors into test/fixtures, byte for byte, and rewrite
# test/fixtures/vectors.sha256 (the pin the harness checks). the files only ever change on
# the site side: never edit the copies.
#   scripts/sync-vectors.sh [path-to-site-checkout]
# then run: lua5.4 test/harness.lua
set -euo pipefail
site="${1:-${HS_SITE_DIR:-$HOME/projects/heatsync}}"
root="$(cd "$(dirname "$0")/.." && pwd)"
dst="$root/test/fixtures"
names="emote-law emote-mark emote-mods emote-notice emote-ticket kick-leg kick-refusal mention-match"
for n in $names; do
  for ext in json history; do
    src="$site/shared/$n.vectors.$ext"
    [ -f "$src" ] || { echo "not found: $src" >&2; exit 1; }
    cp "$src" "$dst/$n.vectors.$ext"
  done
done
(cd "$dst" && for n in $names; do sha256sum "$n.vectors.json"; done > vectors.sha256)
cat "$dst/vectors.sha256"
