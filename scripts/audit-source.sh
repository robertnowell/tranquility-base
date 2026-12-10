#!/bin/bash
# Audit exactly one committed checkout. No remote fetch, branch-freshness gate,
# or empty-diff shortcut: candidate selection belongs to the caller/merge gate.
# Usage: scripts/audit-source.sh <full-commit-sha>
set -euo pipefail
cd "$(dirname "$0")/.."

EXPECTED_COMMIT="${1:-}"
if [ "$#" -ne 1 ] || [[ ! "$EXPECTED_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
  echo "usage: scripts/audit-source.sh <full-commit-sha>" >&2
  exit 1
fi

verify_checkout() {
  if [ "$(git rev-parse HEAD)" != "$EXPECTED_COMMIT" ]; then
    echo "✗ audit checkout differs from expected commit $EXPECTED_COMMIT" >&2
    exit 1
  fi
  if [ -n "$(git status --porcelain)" ]; then
    echo "✗ audit checkout is dirty; commit changes before auditing" >&2
    git status --short >&2
    exit 1
  fi
}
verify_checkout
echo "→ source audit $EXPECTED_COMMIT"

# Exercise the boundary with disposable repositories and stubbed build tools.
python3 scripts/tests/test_source_audit.py
python3 scripts/tests/test_deployment_state.py
python3 scripts/tests/test_delivery.py
python3 scripts/tests/test_queue_measurements.py
python3 scripts/tests/test_test_gate.py
python3 scripts/tests/test_run_stage.py
python3 scripts/tests/test_prepared_dev.py
python3 scripts/tests/test_door_answers.py
python3 scripts/tests/test_hqpage.py
python3 scripts/tests/test_hqfigure.py
python3 scripts/tests/test_compat_comments.py
python3 scripts/tests/test_hq_key.py

# Cheap, and it catches a class the panel's own drills cannot: a bare modifier
# glyph in text a human reads. The existing drill guards ONE string; this
# guards every string, which is what the 26 Aug ruling actually asked for.
echo "→ key names"
python3 scripts/check-key-names.sh

# Same shape, different rule: no em dashes in copy a human reads in the
# product. Added 27 Aug after one shipped to a card and the rule turned out
# to have been fixed by hand once already (copy/no-em-dashes-and-a-tooltip).
echo "→ house copy"
python3 scripts/check-house-copy.sh

# Same shape again, but this one guards memory rather than prose. An AEDesc
# borrowed from NSAppleEventDescriptor that we copy and dispose ourselves is a
# double free, and a double free does not crash where it is written: the Aug 26
# to Aug 29 crash corpus blamed GRDB, SQLite, Swift metadata and SwiftUI in
# turn before the real line was found. Cheap to check, expensive to miss.
echo "→ borrowed descriptors"
python3 scripts/check-borrowed-descriptors.sh

# And the provider seam's rule 3 (13 Sep, docs/rulings/ruling-the-provider-seam.md):
# every compatibility shim names itself and says what ends it. It never reads
# the clock (ruled 16 Nov, after an expired date failed every pull request).
# Same shape as the three above, and the only one of the ten rules a grep can
# answer -- rule 5,
# "every declared capability is read by production code", is a test instead
# because it has to read Swift rather than comment text.
echo "→ compat comments"
python3 scripts/check-compat-comments.sh

# And the one grep that keeps the grid honest about time (15 Sep): a row's
# `lastActivity` is the conversation's clock, never the file's. #458 shipped
# the other choice and Remote Control's bookkeeping lines reordered the panel
# by the next afternoon.
echo "→ row dates"
python3 scripts/check-row-dates.sh

# And the bot's doors (23 Sep): every answer arrives wrapped as
# {"exit": ..., "data": ...}, and a caller that reads a payload key off the
# envelope gets None, which means "no voice", which is nobody's error. That one
# cost an evening in which every agent in the fleet spoke in the manager's
# voice while the app was answering correctly in 220 ms. Silent by
# construction, so it is caught here or by a person listening.
echo "→ door answers"
python3 scripts/check-door-answers.py

# And the one that keeps the panel's own fixtures honest (21 Sep): a posed row
# that carries a waiting or heard turn says the turn exists. #552 retired the
# read state as the routing proxy; two drills still posed rows by it and went
# red on the deploy, the same miss the closedRows comment records from 15 Sep.
echo "→ posed rows"
python3 scripts/check-posed-rows.sh

echo "→ notarization log parser"
# Anything that decides WHO WROTE A PAGE runs against the adversarial set
# first. Both attribution regressions of 03 Sep would have died here in seconds;
# both were written after the damage instead.
scripts/test-attribution.sh

scripts/test-notary-log-parser.sh

# The release's last line, which is where 0.3.1053 died with a signed,
# notarized, stapled, fully audited DMG beside it. Every check between here and
# there passed; the one that failed was a retry loop that could not retry.
echo "→ release tag verification"
scripts/test-release-tag-verification.sh
scripts/test-debug-symbols.sh

echo "→ building"
swift build 2>&1 | grep -E "error:|warning: .*never used" || true
swift build >/dev/null

echo "→ isolated Past Agents search UI"
scripts/test-past-agents-search.sh

echo "→ isolated saved account UI"
scripts/test-saved-accounts.sh

echo "→ isolated credits onboarding UI"
scripts/test-credits-onboarding.sh

echo "→ testing"
# Captured, never piped. `... | grep -q ...` under `set -o pipefail` reports a
# FAILED pipeline on success: grep exits the moment it matches, the writer takes
# SIGPIPE, and pipefail faithfully reports that non-zero. It cost one false
# "tests failed" on a green tree — a check that cries wolf gets deleted, so it
# is worth the extra variable.
#
# That was fixed HALF WAY the first time: the run was captured into a variable,
# and then the variable was piped into `grep -q` anyway, which is the same race
# one line further down. It reappeared on 09 Aug the moment the suite grew — the
# first "with 0 failures" sits near the top of 68KB of output, so grep matched
# and exited while printf still had most of it to write, and preflight reported
# "tests failed (exit 0)" on a tree where all 277 passed. Under `bash -x` it
# passed, which is the signature of a race and cost a while to see.
#
# So: no pipe at all. Bash can test a substring without spawning anything, and
# a check with no subprocess has no pipeline to fail.
#
# Two invocations, not one — found 24 Aug on a new machine (App-lane P9): a
# bare `swift test` here silently runs ONLY the Swift Testing suites and
# skips every XCTestCase-based test with no error, no non-zero exit, nothing
# — 31 tests reported as green while 881 XCTestCase tests never ran. Passing
# `--enable-xctest --disable-swift-testing` is what actually forces the
# XCTest bundle to run; the default/both-enabled invocation reliably drops
# it on this toolchain. `arch -arm64e` because plain `swift`/`swift test`
# resolve to the x86_64 slice in this shell, which cannot dlopen the
# arm64e-only XCTest bundle at all. Both frameworks are checked separately
# so a silent zero in either one is a hard failure, not a quiet pass.
#
# The exit STATUS is the verdict; the summary line is a corroborating check that
# the run actually happened rather than dying before it reached the tests.
# Through scripts/test.sh, which runs both invocations AND refuses to report
# success unless each half cleared a floor. The two-invocation mechanism
# was this file's, found at App-lane P9; the floor is what stops an
# "Executed 0 tests, with 0 failures" from reading as green.
# test.sh streams per-test progress and preserves complete logs and timeout
# diagnostics. Command substitution here used to hide everything until exit,
# so the hour-long stall had no last-test breadcrumb in the hosted log.
scripts/test.sh
echo "✓ build clean, tests green"

# The app target is intentionally identical between Dev and Prod, while the
# packaging envelope must be intentionally different. This builds both from
# this checkout and guards both halves of that contract, including the exact
# local-signature-at-the-Prod-path regression that reset TCC grants.
echo "→ Dev/Prod packaging lanes"
scripts/test-dev-lanes.sh

# --- the drills that were never actually wired to anything --------------------
#
# Found in the arc's closing audit (24 Aug): the arc's own rule 4 requires
# "the drills" — swift test, scripts/test-dispatch-tmux.sh, --selftest-hud —
# on every landing, but this file only ever ran the first. The other two were
# real, working, human-run-when-remembered scripts with no gate behind them:
# a regression in either could ship and nothing here would catch it before
# someone noticed by hand. Worse for Codex specifically — test-codex-
# lifecycle.sh is the ONLY thing in this repo that exercises a real Codex
# session end to end, and it wasn't run by this script even once.
#
# test-dispatch-tmux.sh is a hard gate: it drives its own tmux server on a
# dedicated socket (tbdrill-<pid>), so it stays correct whether or not a real
# Tranquility Base instance is running alongside it.
echo "→ tmux dispatch drill"
scripts/test-dispatch-tmux.sh

# --- the palette owns every colour --------------------------------------------
#
# StateLegend.swift already carries a grep contract in writing, for glyphs: the
# state characters are "defined here and nowhere else in this module". Colour
# earns the same rule, and earned it the hard way — CheckView's tick was a
# hardcoded near-white, correct against the old dark green and 1.88:1 against the
# new one. An invisible checkmark, in one state, discoverable only by hitting
# that state at runtime.
#
# The contrast drill cannot catch that class: it measures Palette tokens, and a
# literal pasted into a view is by definition not one. This is the check that
# sees it, and it costs nothing.
echo "→ colour literals"
STRAY=$(grep -rn 'NSColor(srgbRed:\|NSColor(calibratedRed:\|NSColor(red:' \
  Sources/ --include='*.swift' | grep -v 'Sources/TranquilityApp/StateLegend.swift:' || true)
if [ -n "$STRAY" ]; then
  echo "✗ colour literal outside the Palette:" >&2
  printf '%s\n' "$STRAY" >&2
  echo "  Add it to StateLegend.Palette and reference it from there — a literal" >&2
  echo "  in a view is a colour no drill can measure and no theme can move." >&2
  exit 1
fi
echo "✓ every colour comes from the Palette"


verify_checkout
echo "✓ source audit passed for $EXPECTED_COMMIT"
