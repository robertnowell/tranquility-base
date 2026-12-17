#!/bin/bash
# Native row click, real account refusal and durable brief read. No agent launches.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -n "$(git status --porcelain)" ]; then
  echo "FAIL commit the worktree before launching the test app"
  exit 1
fi
DRILL_ROOT=$(mktemp -d /private/tmp/tb-refused-tap-XXXXXX)
PROJECT_ROOT="$HOME/Library/Caches/TranquilityBase/tb-refused-tap-$$"
export VOICE_DISPATCH_SUPPORT_DIR="$DRILL_ROOT/support"
export TB_REFUSED_TAP_PROJECT="$PROJECT_ROOT/project"
export TB_REFUSED_TAP_OUTPUT="${TB_REFUSED_TAP_OUTPUT:-$PROJECT_ROOT/evidence}"
mkdir -p "$VOICE_DISPATCH_SUPPORT_DIR" "$TB_REFUSED_TAP_PROJECT" "$TB_REFUSED_TAP_OUTPUT"
cleanup() {
  cp "$VOICE_DISPATCH_SUPPORT_DIR/app.log" "$TB_REFUSED_TAP_OUTPUT/app.log" 2>/dev/null || true
  rm -rf "$DRILL_ROOT" "$TB_REFUSED_TAP_PROJECT"
}
trap cleanup EXIT
swift build --product TranquilityApp >"$TB_REFUSED_TAP_OUTPUT/build.log" 2>&1
git rev-parse HEAD >"$TB_REFUSED_TAP_OUTPUT/source-sha.txt"
.build/debug/TranquilityApp --allow-second-instance --selftest-refused-tap 2>&1 | tee "$TB_REFUSED_TAP_OUTPUT/run.log"
