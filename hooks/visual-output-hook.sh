#!/bin/bash
#
# visual-output hook — runs on Claude Code SessionStart.
#
# voice-dispatch turns the terminal into an away-channel: you HEAR sessions
# finish and answer by voice, often without looking at the tab. Terminal-
# rendered visuals — ASCII tables, box-drawn architecture diagrams, screenshot
# dumps — therefore go unseen. This hook teaches every interactive session the
# house rule: anything the user needs to SEE becomes an HTML file opened in
# the browser. Two steps, always: (1) write the file, (2) `open` it.
# (A companion skill teaching how to compose these pages comes later; the hook
# only sets the contract.)
#
# Contract (same as tbase-hook.sh):
#   1. NEVER block. This runs at session start.
#   2. NEVER fail. Always exit 0, whatever happens.
#   3. Emit the instruction on stdout; touch nothing else.
#
# Install: hooks.SessionStart in ~/.claude/settings.json (tbase install-hooks).

set -u

# Headless runs (claude -p from launchd or cron) have nobody at a browser --
# popping windows out of scheduled jobs is noise.
#
# THE TTY TEST SUPPRESSED EVERY SESSION, INCLUDING YOURS. A hook is spawned
# without a controlling terminal whoever started it, so `ps -o tty=` reports
# `??` or nothing for an interactive session exactly as it does for cron: this
# guard exited 0 every time and the instruction below has never reached a
# single session on this machine. Measured by running the hook the way Claude
# Code runs it -- zero bytes out.
#
# What that cost: sessions rendered visual work as terminal text because they
# were never told not to. A full statistical power matrix went inline into a
# terminal on 21 Aug, in a conversation whose whole point was a decision to
# put in front of a client.
#
# The same dead discriminator as open-issues item 1, which concluded "the tty
# approach is dead" and moved to the entrypoint. That conclusion shipped in
# SessionDiscovery.isHeadless and never reached this file. CLAUDE_CODE_ENTRYPOINT
# is `cli` for a terminal someone is sitting at and `sdk-cli` for `claude -p`,
# a cron job or the replay harness -- positive evidence, and the same string
# the app already filters the grid on.
#
# Unknown is treated as INTERACTIVE, deliberately: the cost of a stray
# instruction is one wasted sentence, and the cost of suppressing it is what
# this comment is about.
if [ "${CLAUDE_CODE_ENTRYPOINT:-cli}" = "sdk-cli" ]; then
  exit 0
fi

# WHERE THIS HOOK LIVES, kept LOGICAL. The app stages the rules into
# .../rules/versions/<fingerprint>/ and points .../rules/current at them; the
# harness runs this hook as .../rules/current/hooks/visual-output-hook.sh. A
# resolved path would hand agents .../versions/<fingerprint>/... paths that are
# pruned a few updates later (30 Sep 2026), so the directory is resolved only
# when this file itself is a symlink (a legacy install), never through
# `current`.
SRC="${BASH_SOURCE[0]:-$0}"
if [ -L "$SRC" ]; then SRC=$(readlink -f "$SRC" 2>/dev/null || echo "$SRC"); fi
HERE=$(cd "$(dirname "$SRC")" 2>/dev/null && pwd -L)

# THE RULES VERSION: a hash of the two files this text is made from. Sent at
# the end of the text and recorded per session, so tbase-hook can tell on any
# later prompt whether a running session holds the current rules, in any
# harness (30 Sep 2026: a session started 24 Sep never saw a later rule).
rules_version() {
  cat "$HERE/visual-output-hook.sh" "$HERE/../skills/share-as-page/references/shape-context.txt" 2>/dev/null \
    | shasum -a 256 | cut -c1-12
}
if [ -n "${TB_RULES_VERSION_ONLY:-}" ]; then
  rules_version
  exit 0
fi
RULES_VERSION=$(rules_version)

# WHERE, and the reason the where matters.
#
# The instruction said to write a page and open it, and never said where. So
# sessions wrote wherever they happened to be and the hub could not find the
# result: ~/Projects/contract-proof/brief-coframe.html (168KB) and
# ~/Projects/coframe-issues/index.html (164KB) were both real reports recorded
# nowhere.
#
# The first answer to that was to glob likely directories and read the
# transcript to work out who wrote what. That is the wrong end: attribution only
# needs guessing because nothing was ever agreed. A page written to
# ~/Documents/agents/<agent-id>/<report-slug>.html states its own author in its
# own path, so there is nothing to infer -- and that is beside the agent's own
# hub, which is the page that lists it.
# NAME THE DIRECTORY. DO NOT DESCRIBE HOW TO DERIVE IT.
#
# This emitted the literal string "~/Documents/agents/$AGENT/" three times and
# then explained that $AGENT is "the first dash-separated piece of your session
# id". Nothing ever substituted it: the heredoc is quoted, and this hook had
# never once read the session id off its own payload -- zero occurrences in its
# entire history -- even though every SessionStart payload carries it.
#
# So the instruction was a rule to apply rather than a path to use, and the one
# concrete eight-hex id a session actually sees during a turn is usually
# somebody else's: whatever directory it has been reading. On 02 Sep session
# 95d165f8 wrote two of its own reports into 4394c0ec's directory, the archive
# read authorship off the path, and both hubs listed them. Robert, on the
# defensive layers that followed: "this seems a bit like a hat on a hat... we
# just need to get the mechanism right... somehow we had context that wasn't
# clear about which agent directory the current agent should put it in."
#
# It is not a rule any more. The path is resolved here, from the payload, and
# printed in full.
PAYLOAD=$(cat)
AGENT=$(printf '%s' "$PAYLOAD" | python3 -c 'import json,sys
try:
    print((json.load(sys.stdin).get("session_id") or "").strip().lower())
except Exception:
    print("")' 2>/dev/null)

# With no id there is no honest path to print, so it falls back to the rule
# rather than inventing a directory. Silence would be worse: a session with no
# instruction writes wherever it happens to be, which is the failure this hook
# was built for.
if [ -n "$AGENT" ]; then
  DIR="$HOME/Documents/agents/$AGENT"
  WHOSE="This is YOUR directory and nobody else's -- $AGENT is your own session id. NEVER write a page into another agent's directory: the archive reads authorship from the path, so a page filed under somebody else's id says THEY wrote it, lands on THEIR hub, and its Discuss button opens THEIR conversation."
else
  DIR="$HOME/Documents/agents/<your full session id>"
  WHOSE="Never write a page into another agent's directory."
fi

# WHAT THE OTHER AGENTS ARE DOING, in the session that is starting.
#
# The hub has been readable since 14 Sep: four endpoints and a command, `hq`.
# Robert, the day after: "No one's typing hq ask into the terminal. Maybe
# agents will, but how is it going to be discoverable for your future agents?"
#
# This is the answer, and it follows the rule this file learned the hard way
# about directories: NAME IT, DO NOT DESCRIBE HOW TO DERIVE IT. A session is
# not told that a searchable archive exists and left to find the verb. It is
# handed the three most recent agents and what they last said, and then the
# exact commands. The instruction arrives already useful, which is the only
# form of instruction that gets used.
#
# Silent unless this Mac is connected: no key, no hub address, no network, or
# a slow one, and this prints nothing. The hook's contract is never block,
# never fail, always exit 0, and a shared archive is not worth a hung session.
HUBLINES=""
[ -n "${TB_SKIP_HUBLINES:-}" ] && HQ_BIN="" || HQ_BIN=$(command -v hq 2>/dev/null || true)
[ -n "$HQ_BIN" ] || [ -n "${TB_SKIP_HUBLINES:-}" ] || HQ_BIN="$HOME/.local/bin/hq"
if [ -n "$HQ_BIN" ] && [ -x "$HQ_BIN" ]; then
  HUBLINES=$(HQ_TIMEOUT=2 "$HQ_BIN" ask 2d 3 2>/dev/null | python3 -c '
import json, sys
try:
    rows = json.load(sys.stdin).get("agents", [])
except Exception:
    raise SystemExit
out = []
for a in rows[:3]:
    who = (a.get("agent") or a.get("session", "")[:8] or "an agent")[:52]
    said = (a.get("headline") or "no headline yet")[:78]
    out.append("  - " + who + ": " + said)
print("\n".join(out))
' 2>/dev/null || true)
fi

# The template and its brief sit beside this hook: skills/ next to hooks/, in the
# bundle and in the repo alike. Named in full, never described (see DIR above).
SKILLDIR=$(cd "$HERE/../skills/share-as-page" 2>/dev/null && pwd -L)
BRIEF_TEMPLATE="${SKILLDIR:-$HOME/.claude/skills/share-as-page}/templates/brief.html"
BRIEF_DOC="${SKILLDIR:-$HOME/.claude/skills/share-as-page}/references/brief.md"
[ -f "$BRIEF_TEMPLATE" ] || BRIEF_TEMPLATE="$HOME/.claude/skills/share-as-page/templates/brief.html"
[ -f "$BRIEF_DOC" ] || BRIEF_DOC="$HOME/.claude/skills/share-as-page/references/brief.md"

python3 - "$DIR" "$WHOSE" "${AGENT:-<your session id>}" "$HUBLINES" "$BRIEF_TEMPLATE" "$BRIEF_DOC" "$RULES_VERSION" <<'PYCTX' 2>/dev/null || true
import json, sys
directory, whose, agent = sys.argv[1], sys.argv[2], sys.argv[3]
hublines = sys.argv[4] if len(sys.argv) > 4 else ""
brief_template = sys.argv[5] if len(sys.argv) > 5 else "~/.claude/skills/share-as-page/templates/brief.html"
brief_doc = sys.argv[6] if len(sys.argv) > 6 else "~/.claude/skills/share-as-page/references/brief.md"
rules_version = sys.argv[7] if len(sys.argv) > 7 else ""
# ONE SOURCE FOR THE SHAPE TEXT. tbase-hook.sh says the same thing to a session
# that started before this text existed (26 Sep: three pages in the old style,
# all from sessions forked before the 25 Sep deploy). Two copies of a paragraph
# drift; a file beside the template does not.
import os as _os2
_ctx = _os2.path.join(_os2.path.dirname(brief_doc), "shape-context.txt")
try:
    with open(_ctx, encoding="utf-8") as _f:
        shape_text = _f.read().strip().replace("{template}", brief_template).replace("{brief}", brief_doc).replace("{agent}", agent) + "\n\n"
except Exception:
    # No second copy of the shape text lives here any more: it drifted from
    # shape-context.txt (30 Sep 2026 audit). The file ships beside this hook in
    # every layout (store, bundle, checkout); if it is missing, say nothing
    # rather than an old version.
    shape_text = ""
# Where the page is read decides what the session is told to do after
# writing it. With a hub app configured (hq.json app.base_url), the app
# mirrors the page and announces it, so the session leaves a pointer at the
# app's address. Without one -- every machine that is not Robert's, today --
# the panel itself is the announcement: it hears the turn end and offers
# Open Report on the card. With a hub, the session opens its own page with
# hq-open, which shows it in the app's Hub window and falls back to the
# browser only where there is no such app (ruled 29 Sep 2026: "agents by
# default should open in the Mac app, falling back to browser"). That
# replaces the 10 Sep "never open" rule, which existed because a session's
# browser tab stole the reader's place; the Hub window is one window that
# does not. A machine with no hub must not be told a hub will show anything.
_base = ""
try:
    import os as _os
    with open(_os.path.expanduser("~/.claude/hq.json")) as _f:
        _base = ((json.load(_f).get("app") or {}).get("base_url") or "").rstrip("/ ")
except Exception:
    _base = ""
if _base.startswith("http"):
    after_writing = (
        "(2) open it with `hq-open <path>`, never plain `open`: it waits until the hub has "
        "the page, then shows it in Tranquility Base's Hub window, and in the browser only "
        "when this Mac has no app with that window (ruled 29 Sep 2026); (3) leave the "
        "terminal a one-line pointer "
        "at the page's hub address, " + _base + "/open?session=" + agent + "&slug=<slug>, "
        "nothing more.")
else:
    after_writing = (
        "(2) do NOT run `open` on it: Tranquility Base hears your turn end and offers "
        "Open Report on its card, and a browser tab opened from a session steals the "
        "reader's place (ruled 10 Sep 2026); (3) leave the terminal a one-line pointer "
        "at the file's path, nothing more.")
text = (
    "The user runs Tranquility Base: they hear sessions by voice and are usually "
    "NOT looking at this terminal. TREAT THE TERMINAL AS INVISIBLE. Anything you "
    "leave there, they will probably never see.\n\n"
    "HOW THEIR REPLIES REACH YOU: they never hear your turn verbatim. Tranquility "
    "Base speaks a one-sentence recap and ONE proposal ending in one question, "
    "even when you asked several or none. Their spoken answer arrives as one "
    "message: \"[assistant]:\" followed by exactly what they heard, then "
    "\"[user]:\" followed by what they said. The [assistant] line is Tranquility "
    "Base's paraphrase of you, not your words. Read \"go ahead\" against its "
    "proposal.\n\n"
    "Whenever you PRESENT A RESULT to them -- a finding, evidence, a comparison, a "
    "recommendation, numbers they are meant to weigh, anything they need in order "
    "to make a decision -- it goes on a page, not in the terminal. The test is NOT "
    "'is this visual?'. The test is 'is this FOR THEM, rather than working notes "
    "for me?'. A findings table with an argued conclusion and three options at the "
    "end is exactly this, even though it is prose and numbers rather than a chart. "
    "If you are about to end a turn by asking them to choose something, the thing "
    "they are choosing between belongs on a page.\n\n"
    "WHERE IT GOES: " + directory + "/<report-slug>.html -- one file per report, a "
    "short slug naming the subject. " + whose + " That directory is where your agent "
    "hub lives, so a page written there is listed on your hub automatically and "
    "needs nothing else from you. Do not touch index.html in it -- that is the hub "
    "itself and the app writes it.\n\n"
    "THE PAGE SAYS WHO WROTE IT. Put this in its head, first line of metadata:\n"
    "  <meta name=\"intranet:session\" content=\"" + agent + "\">\n"
    "That one line is what makes the page yours. Without it the archive falls "
    "back to assuming whoever owns the directory wrote it, which is how reports "
    "have ended up on the wrong agent's hub with the wrong Discuss button.\n\n"
    "ALWAYS ALL THREE STEPS: (1) write " + directory + "/<slug>.html, self-contained "
    "-- inline CSS/SVG, no external assets, and a favicon; " + after_writing + "\n\n"
    "If the page is also going OUTSIDE -- to a customer or a prospect -- build it "
    "with the share-as-page skill instead, which deploys it, and still write or link "
    "it under your agent directory so it is on your hub.\n\n"
    + shape_text +
    "What does NOT need a page: conversational replies, progress narration, a "
    "one-line answer, and your own intermediate reasoning. When in doubt, ask "
    "whether you would be happy for them to miss it entirely -- if not, it is a page."
)
if hublines.strip():
    text += (
        "\n\nTHE OTHER AGENTS ON THIS MAC SHARE ONE ARCHIVE, AND YOU CAN READ IT. "
        "Every page and every finished turn, searchable from here, with `hq`:\n"
        "  hq ask                     who is working on what, and what they last said\n"
        "  hq find \"<words>\"          search every page and turn, ranked\n"
        "  hq page <session> <slug>   read one page as text\n"
        "  hq share <session> <slug> link   let anyone with its link read one of YOUR pages "
        "(or a company domain such as acme.com, or private; no last word shows who can read it now)\n"
        "Change who can read a page ONLY when the user asked for that in words. When "
        "you do, hand back the `address` in the answer: it is the link a reader can open.\n"
        "Right now:\n" + hublines + "\n"
        "Search it BEFORE starting research or a design somebody may already have "
        "done: the record names what they concluded and what they rejected, which is "
        "usually cheaper than repeating it. If it holds no answer, say so rather than "
        "inventing one."
    )
if rules_version:
    text += "\n\n(Rules version " + rules_version + ".)"
    # Recorded per session so tbase-hook re-sends only when this changes.
    import re as _re
    if _re.fullmatch(r"[0-9a-f-]{1,64}", agent or ""):
        try:
            _seen = _os2.path.expanduser("~/Library/Application Support/VoiceDispatch/rules/seen")
            _os2.makedirs(_seen, exist_ok=True)
            with open(_os2.path.join(_seen, agent), "w") as _f:
                _f.write(rules_version)
        except Exception:
            pass
print(json.dumps({"hookSpecificOutput": {
    "hookEventName": "SessionStart", "additionalContext": text}}))
PYCTX

exit 0
