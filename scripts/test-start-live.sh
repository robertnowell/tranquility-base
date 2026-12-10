#!/bin/bash
# The doors that start an agent's process, through the app's own functions,
# against a REAL harness.
#
# Starts a real agent in a scratch project, ends its process, and starts it
# again three ways: the door the open microphone calls, a reply, and two taps
# on a stopped turn. Asserts what only a real launch can show: the process
# starts, the words arrive, the word continue arrives one time, no start opens
# a terminal window, Go to Agent opens one, and Go to Agent on a second agent
# changes that one window in place of a second.
#
# Isolated: its own support directory, so its own queue and tmux server. It
# shows one panel on screen while it runs. Go to Agent opens one Terminal
# window and brings it to the front three times; the drill closes it. It
# starts one real agent four times and a second one once, so it costs model
# calls; run by hand.
#
# Usage: scripts/test-start-live.sh [--quiet]
#   --quiet runs the microphone door only. It puts nothing on screen: no
#   panel, no Terminal window.
#   TB_START_DRILL_LOG=path keeps a copy of the run's app.log.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="/private/tmp/tb-start-drill-$$"
export VOICE_DISPATCH_SUPPORT_DIR="$ROOT/support"
# The project stands outside /private/tmp: discovery leaves out an agent whose
# directory the system reaps, and the start function would not find it.
PROJECT_ROOT="$HOME/Library/Caches/TranquilityBase/tb-start-drill-$$"
export TB_START_DRILL_PROJECT="$PROJECT_ROOT/start-drill-agent"
unset CLAUDE_CONFIG_DIR
[ "${1:-}" = "--quiet" ] && export TB_START_DRILL_QUIET=1
mkdir -p "$VOICE_DISPATCH_SUPPORT_DIR" "$TB_START_DRILL_PROJECT"
TMUX_BIN=$(command -v tmux || echo /usr/local/bin/tmux)
OUT="$ROOT/out"

cleanup() {
  # The isolated app.log is the only record of why a door refused.
  if [ -n "${TB_START_DRILL_LOG:-}" ]; then
    cp "$VOICE_DISPATCH_SUPPORT_DIR/app.log" "$TB_START_DRILL_LOG" 2>/dev/null
  fi
  TMUX_TMPDIR="$VOICE_DISPATCH_SUPPORT_DIR/tmux" "$TMUX_BIN" -L tb kill-server 2>/dev/null
  for sid in $(grep '^SESSION ' "$OUT" 2>/dev/null | awk '{print $2}'); do
    for t in "$HOME/.claude/projects/"*"/$sid.jsonl"; do
      [ -f "$t" ] || continue
      d="$(dirname "$t")"
      rm -f "$t"
      if [ -z "$(find "$d" -name '*.jsonl' -print -quit 2>/dev/null)" ]; then rm -rf "$d"; fi
    done
  done
  rm -rf "$ROOT" "$PROJECT_ROOT"
}
trap cleanup EXIT

swift build --product TranquilityApp >/dev/null 2>&1 || { echo "FAIL the app did not build"; exit 1; }
.build/debug/TranquilityApp --selftest-start-live 2>&1 | tee "$OUT" | grep -E '^(PASS|FAIL|NOTE|SESSION|Start live app)'
exit "${PIPESTATUS[0]}"
