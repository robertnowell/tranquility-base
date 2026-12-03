#!/bin/bash
# "Continue work with", through the app's own path, against a REAL harness.
#
# Starts a real agent in a scratch project, puts it in a folder, and clones it
# with the menu's own action. Asserts what only a real launch can show: the
# card names the clone before it has an id, the clone registers under a new
# id as a native fork, joins its source's folder, and keeps the card's name.
#
# Isolated: its own support directory, so its own queue, folders, names and
# tmux server. It shows one panel on screen while it runs and starts two real
# agents, so it costs model calls; run by hand.
#
# Usage: scripts/test-clone-live.sh
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="/private/tmp/tb-clone-drill-$$"
export VOICE_DISPATCH_SUPPORT_DIR="$ROOT/support"
export TB_CLONE_DRILL_PROJECT="$ROOT/project"
unset CLAUDE_CONFIG_DIR
mkdir -p "$VOICE_DISPATCH_SUPPORT_DIR" "$TB_CLONE_DRILL_PROJECT"
TMUX_BIN=$(command -v tmux || echo /usr/local/bin/tmux)
OUT="$ROOT/out"

cleanup() {
  TMUX_TMPDIR="$VOICE_DISPATCH_SUPPORT_DIR/tmux" "$TMUX_BIN" -L tb kill-server 2>/dev/null
  for sid in $(grep '^SESSION ' "$OUT" 2>/dev/null | awk '{print $2}'); do
    for t in "$HOME/.claude/projects/"*"/$sid.jsonl"; do
      [ -f "$t" ] || continue
      d="$(dirname "$t")"
      rm -f "$t"
      if [ -z "$(find "$d" -name '*.jsonl' -print -quit 2>/dev/null)" ]; then rm -rf "$d"; fi
    done
  done
  rm -rf "$ROOT"
}
trap cleanup EXIT

swift build --product TranquilityApp >/dev/null 2>&1 || { echo "FAIL the app did not build"; exit 1; }
.build/debug/TranquilityApp --selftest-clone-live 2>&1 | tee "$OUT" | grep -E '^(PASS|FAIL|SESSION|Clone live app)'
exit "${PIPESTATUS[0]}"
