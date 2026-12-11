#!/bin/bash
# Where this hook is, for the embedded Python that has no argv[0] of its own:
# skills/ sits beside hooks/ in the bundle and in the repo alike.
export TB_HOOK_PATH="${BASH_SOURCE[0]:-$0}"
#
# artifact hook — runs on Claude Code PostToolUse (Write).
#
# One hook, two jobs, and they are deliberately different in kind:
#
#   1. RECORD (deterministic). Every HTML file a session writes is noted as that
#      session's most recent page, so the panel can offer "open page" beside
#      "go to agent". No judgment is involved and none is wanted: the record is
#      private to this Mac, and the worst case of recording the wrong file is a
#      button you don't click.
#
#   2. STAMP (deterministic, inside the HQ). A page under ~/Documents/deep-research
#      is Robert's own reading archive by construction — never a client
#      deliverable — so its footer is written INTO the file here, identical on
#      every page. The judged version failed four times in one day (16 Aug):
#      pages shipped with no footer, with a hand-rolled one, and with neither
#      door. A contract that depends on remembering is not a contract.
#
#   3. OFFER (judged, everywhere else). Outside the HQ the cost is asymmetric —
#      a missing footer is a shrug, a footer on a client's slide deck is a
#      disaster — so the hook still supplies the facts and the agent decides.
#
# Contract (same as the other two hooks):
#   1. NEVER block. This runs inside a real Claude Code turn, after every Write.
#   2. NEVER fail. Always exit 0, whatever happens.
#   3. Touch nothing but the artifact file; emit the offer on stdout.
#
# Install: hooks.PostToolUse (matcher Write) in ~/.claude/settings.json
# (`tbase install-hooks`).

set -u

SUPPORT_DIR="$HOME/Library/Application Support/VoiceDispatch"
ARTIFACTS="$SUPPORT_DIR/artifacts"
DB="$SUPPORT_DIR/queue.sqlite"

PAYLOAD=$(cat 2>/dev/null || true)
[ -z "$PAYLOAD" ] && exit 0

# The summarizer writes files too. Its subprocess carries this marker, and a
# session talking to itself about its own footer is a loop with no exit.
if [ -n "${VOICE_LOOP_MARKER:-}" ]; then
  exit 0
fi

# ---------------------------------------------------------------------------
# RECEIPT (deterministic). `gh pr create` prints the URL of the pull request it
# just made. That line is the only unambiguous record of the act, and this hook
# already sees every Bash call, so it is written down here and nowhere else.
#
# Three earlier mechanisms tried to work a pull request out of something
# adjacent — prose the summariser copied, prose a regex read, the branch the
# session was on — and each failed in a way the one before it could not see.
# The last is the sharpest: a session whose turns touch the main checkout and
# three worktrees has no single branch, and the branch it records is wherever
# its final shell command happened to leave it. The turn that opened
# `fix/the-cli-primes-the-hub` recorded `main`, because its last command was a
# `cd` to poll a deploy log.
#
# A receipt cannot do that. It is written by the command that did the thing.
python3 - 3< <(printf '%s' "$PAYLOAD") <<'PY' 2>/dev/null || true
import json, os, re, sys, time

try:
    p = json.loads(os.fdopen(3, "rb").read().decode("utf-8", "surrogateescape"))
except Exception:
    sys.exit(0)

session = p.get("session_id") or ""
if not session or not re.fullmatch(r"[0-9a-fA-F-]{1,64}", session):
    sys.exit(0)

command = (p.get("tool_input") or {}).get("command") or ""
# `gh pr create` only. `gh pr view`, `gh pr list` and a merge are all about a
# pull request that already exists, and this file records the moment one comes
# into being — once, by the session that made it.
if not re.search(r"\bgh\s+pr\s+create\b", command):
    sys.exit(0)

# The URL comes from the OUTPUT, never from the command. A command can name a
# branch, a title, a body full of prose; only the response carries the address
# of the thing that now exists.
response = p.get("tool_response")
if isinstance(response, dict):
    text = " ".join(str(response.get(k) or "") for k in ("stdout", "output", "stderr"))
elif isinstance(response, list):
    text = " ".join(str(x) for x in response)
else:
    text = str(response or "")

urls = re.findall(r"https://[A-Za-z0-9.\-]+/[A-Za-z0-9._\-]+/[A-Za-z0-9._\-]+/pull/[0-9]+", text)
if not urls:
    sys.exit(0)

root = os.path.expanduser("~/Library/Application Support/VoiceDispatch/pullrequests")
os.makedirs(root, exist_ok=True)
stamp = int(time.time() * 1000)
with open(os.path.join(root, session), "a") as fh:
    for url in dict.fromkeys(urls):
        fh.write("%d\t%s\n" % (stamp, url))
PY

# PLAIN OPEN ON ONE OF OUR REPORTS (30 Sep 2026).
#
# A MacBook agent that had the current rules opened its report twice with
# `open file.html`: a local file in a browser, never the hub. The fix is
# context at the moment of the mistake, not a gate (Robert). And only for OUR
# reports: an agent opening a Gmail draft or a site's index.html in a browser
# is doing the right thing and hears nothing (Robert: "we shouldn't admonish
# them"). A page is ours when it carries one of our fingerprints: it sits in
# an agent folder, or has an intranet: tag, our footer, or the brief's lede
# and needs-you block together. The same test is in the page check below.
OPEN_ASK=$(python3 - 3< <(printf '%s' "$PAYLOAD") <<'OPENPY' 2>/dev/null || true
import json, os, re, shlex, sys, time
try:
    p = json.loads(os.fdopen(3, "rb").read().decode("utf-8", "surrogateescape"))
except Exception:
    sys.exit(0)
cmd = (p.get("tool_input") or {}).get("command") or ""
if not isinstance(cmd, str) or "open" not in cmd:
    sys.exit(0)
cwd = p.get("cwd") or os.getcwd()
def is_ours(path, page):
    if path.startswith(os.path.expanduser("~/Documents/agents/")):
        return True
    return bool(re.search(r'<meta\s+name="intranet:', page) or "data-tb-agent=" in page
                or ('class="you"' in page and 'class="lede"' in page))
found = []
for part in re.split(r"&&|\|\||;|\|", cmd):
    try:
        words = shlex.split(part)
    except ValueError:
        continue
    if not words or os.path.basename(words[0]) != "open":
        continue
    for w in words[1:]:
        if w.startswith("-"):
            break          # open -a / -b / -R: an app, not a page in a browser
        if re.match(r"^[a-z][a-z0-9+.-]*://", w, re.I) and not w.lower().startswith("file://"):
            continue       # a URL, including a hub address: fine
        path = w[7:] if w.lower().startswith("file://") else w
        path = os.path.abspath(os.path.join(cwd, os.path.expanduser(path)))
        if not re.search(r"\.html?$", path, re.I) or not os.path.isfile(path):
            continue
        try:
            page = open(path, encoding="utf-8", errors="ignore").read(400000)
        except Exception:
            continue
        if is_ours(path, page):
            found.append(path)
if not found:
    sys.exit(0)
try:
    log_dir = os.path.expanduser("~/Library/Application Support/VoiceDispatch/rules")
    os.makedirs(log_dir, exist_ok=True)
    sid = (p.get("session_id") or "")[:64]
    with open(os.path.join(log_dir, "page-problems.log"), "a") as fh:
        for f in found:
            fh.write("%d\t%s\t%s\t%s\n" % (int(time.time() * 1000), sid, "plain-open", f))
except Exception:
    pass
print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": (
    "OPENED AS A LOCAL FILE: `open` showed " + ", ".join(found) + " in a browser, not the hub. "
    "A report belongs in your agent folder (~/Documents/agents/<your full session id>/) and is opened "
    "with `hq-open <path>`, which shows it in the Hub window. Use hq-page new to start one there.")}}))
OPENPY
)
if [ -n "$OPEN_ASK" ]; then
  printf '%s\n' "$OPEN_ASK"
  exit 0
fi

read -r OWNER SESSION MISFILED MODE FILE <<EOF
$(python3 - 3< <(printf '%s' "$PAYLOAD") <<'PY' 2>/dev/null || true
import json, os, re, sys
try:
    p = json.loads(os.fdopen(3, "rb").read().decode("utf-8", "surrogateescape"))
except Exception:
    sys.exit(0)
session = p.get("session_id") or ""      # who ran the tool: the full id
owner = session                          # who the page belongs to
def _written_paths(cmd):
    """Paths this command actually WRITES.

    The earlier version asked two questions separately — does this look like a
    write, and does it contain a page path — and answered yes to a command that
    merely TALKED about writing. `echo "x"` plus `2>/dev/null` satisfied the
    first; a page path anywhere in the text satisfied the second. On 03 Sep it
    told this session to move a page it had only grepped, and wrote a phantom
    record for a file that did not exist.

    One question instead: is the path the TARGET of a redirect or a copy?
    """
    pat = r"(?:~|/Users/[^/\s'\"]+)/Documents/agents/[0-9a-f-]{8,36}/[^\s'\"<>|;)]+\.html"
    out = re.findall(r">>?\s*['\"]?(" + pat + r")", cmd)
    # A RELATIVE TARGET AFTER A cd IS THE SAME WRITE. `cd <hub> && cat >
    # page.html <<EOF` is the most common shape a heredoc page takes (62e11d90,
    # 27 Sep: half its pages), and it named no absolute path, so the hook saw
    # nothing and said nothing. The directory is the last `cd` in the command,
    # else the payload's cwd. Only a target that then lands in the agents tree
    # counts, same rule as an absolute one.
    # The payload's cwd reaches this function through a module global rather
    # than an argument: scripts/test-attribution.sh lifts the function out of
    # this file by its exact signature and calls it with one argument.
    base = globals().get("_HOOK_CWD") or ""
    for m in re.finditer(r"\bcd\s+['\"]?(~?/[^\s'\"&;|]+)", cmd):
        base = os.path.expanduser(m.group(1))
    if base:
        for rel in re.findall(r">>?\s*['\"]?([^\s'\"<>|;)/~][^\s'\"<>|;)]*\.html)", cmd):
            cand = os.path.normpath(os.path.join(base, rel))
            if re.fullmatch(r"/Users/[^/]+/Documents/agents/[0-9a-f-]{8,36}/[^/]+\.html", cand):
                out.append(cand)
    out += re.findall(r"\b(?:cp|mv|install)\s+[^|;&]*?\s(" + pat + r")\b", cmd)
    out += re.findall(r"\btee\s+(?:-\S+\s+)*['\"]?(" + pat + r")", cmd)
    # AND THE FILE HAS TO BE THERE. A command that merely quotes a write —
    # test data, a runbook, a diff — names a path that was never created, and
    # recording one produced a phantom entry and a message claiming a footer
    # had been stamped into a file that does not exist (03 Sep).
    return [f for f in out if os.path.exists(os.path.expanduser(f))]


# THE COMMAND NAMES THE FILE. Read it before guessing anything.
#
# A Codex payload has no file_path — its only tool is `exec` — but the command
# it carries usually contains the path outright:
# `cat > ~/Documents/agents/<slug>/<name>.html <<EOF`. That is positive evidence
# of what THIS session wrote, and it is the piece that was missing: a Codex
# session writing into another agent's directory resolved to nothing at all, so
# the hook said nothing and the turn-end pass signed the page for the directory's
# owner.
#
# The first attempt at this reached for recency instead — "a page in the agents
# tree that changed in the last three minutes" — and within a minute of shipping
# it blamed one session for a page another had just written into its own
# directory, stamped the wrong id into it, and recorded it twice. Evidence, or
# nothing.
# ADVISORY, NEVER AUTHORITATIVE.
#
# A path the TOOL declared (`file_path`) is a fact. A path this hook read out of
# a shell command is a reading, and six different readings have been wrong in six
# different ways since 16 Aug — one page on four hubs, reports recorded nowhere,
# Codex pages unstamped, the wrong author on two hubs, a session blamed for a
# page it grepped, a record for a file that never existed. Narrowing the reading
# again would buy another week.
#
# So a read path is trusted for exactly one thing: telling the writer something.
# It may raise the misfile warning and the tag request. It may NOT record or
# stamp unless the page sits in the writer's OWN directory — where the path
# itself names the owner, and being wrong about which file cannot attribute
# anything to the wrong agent.
#
# The cost is nil. Of 3,468 records ever written, 3,343 are in the agent tree
# (96.4%); over the last week, 529 of 552. The turn-end pass walks that tree and
# finds every file in it, whatever wrote it and however — so nothing here is
# load-bearing for attribution any more.
path = (p.get("tool_input") or {}).get("file_path") or ""
declared = bool(path)
if not path:
    _cmd = (p.get("tool_input") or {}).get("command") or ""
    if isinstance(_cmd, str):
        _HOOK_CWD = p.get("cwd") or ""
        _found = _written_paths(_cmd)
        if _found:
            path = os.path.expanduser(_found[-1])

# THE PATH ANSWERS FIRST.
#
# A page at ~/Documents/agents/<slug>/<name>.html states its own author, so
# there is nothing to infer: no glob over likely directories, no transcript tail,
# no hoping that two simultaneous sessions do not both claim it. That guessing
# machinery exists only because nothing was ever agreed about where pages go, and
# it is what put one page on four hubs (16 Aug). Sessions are told the location
# by visual-output-hook now, so this is the common case, not the exception.
#
# The session in the payload still wins if they disagree -- it is the more direct
# fact -- but a page filed under another agent's slug is recorded for THAT agent,
# because the path is a deliberate act and the payload is just whoever ran the
# tool.
# The record is keyed by the SLUG here, not the full session id, because the slug
# is all a path carries. ArtifactStore.history reads both files for a session, so
# a slug-keyed record is found by the hub that owns it.
_agents = os.path.expanduser("~/Documents/agents")

# The INDEXER's own pages are not artifacts.
#
# `publish.py` writes the private index and the hub of hubs into a configurable
# root, so no path rule can name them; they announce themselves instead, with a
# marker in the first line. Without this, every session that rebuilds the index
# has that file recorded as a page it made, and `tbase doctor` reports it as
# missing from a hub that will never list it — which is true, and useless. Seen
# twice on 02 Sep, under two different sessions, within an hour.
def _is_generated_index(f):
    try:
        with open(f, "r", encoding="utf-8", errors="replace") as fh:
            return "research-hq-generated: index" in fh.read(2048)
    except OSError:
        return False


def _is_hub(f):
    # The hub is ONE file per agent: agents/<slug>/index.html. Matching on the
    # filename alone also names agents/<slug>/<date-slug>/index.html, which is a
    # research brief and the single most common shape a report takes. Excluding
    # it here meant a brief was never claimed by its own path.
    return (os.path.basename(f) == "index.html"
            and os.path.dirname(os.path.dirname(f)) == _agents)

if path and _is_generated_index(path):
    path = ""

# THE WRITER OWNS THE PAGE. The directory is where it should be.
#
# This used to read the owner straight off the path, on the reasoning that
# filing a page under an agent's slug is a deliberate act. It is not always.
# On 02 Sep session 95d165f8 wrote two of its own reports into 4394c0ec's
# directory with a heredoc, and the path rule then stamped 4394c0ec's id, name
# and discuss link into both — so the archive asserted the wrong author, and
# BOTH hubs linked the pages. Robert: "these agents are linking to the wrong
# reports. That can never happen."
#
# A disagreement between the writer and the directory is a defect, and a defect
# is reported, not laundered into provenance. The writer keeps ownership; the
# misfile is named in the message so it gets moved.
def _same(a, b):
    """One session, whichever spelling: the directory is the full id (06 Sep),
    a stamp written before then is the first eight characters, and a page
    reached through the compatibility symlink carries the eight in its path."""
    a, b = (a or "").lower(), (b or "").lower()
    if a == b:
        return bool(a)
    head, whole = (a, b) if len(a) <= len(b) else (b, a)
    return len(head) >= 8 and whole.startswith(head)


def _agent_dir_of(p):
    """The directory's REAL name. A session that started before 06 Sep was
    told to write to agents/<eight characters>/, which is now a symlink to
    the full-id directory; keying the record by the link's name put a
    short-keyed record file back on disk within the hour of retiring them
    (d419c9f3, 7 Sep). The link is a courtesy for old addresses, never an
    identity, so the name that counts is the one the link resolves to."""
    parts = p.split(os.sep)
    if "agents" not in parts:
        return ""
    i = parts.index("agents")
    if i + 1 >= len(parts):
        return ""
    name = parts[i + 1]
    link = os.path.join(_agents, name)
    if os.path.islink(link):
        target = os.path.basename(os.path.realpath(link))
        if target:
            return target
    return name


misfiled = ""
advisory_only = False
if path and "/Documents/agents/" in path and not _is_hub(path):
    parts = path.split(os.sep)
    if "agents" in parts:
        _i = parts.index("agents")
        if _i + 1 < len(parts) and parts[_i + 1]:
            in_dir = _agent_dir_of(path)
            if not session or _same(in_dir, session):
                owner = in_dir
            else:
                misfiled = in_dir

# THE ARCHIVE ANSWERS, NOT THE TOOL.
#
# Keying authorship to file_path made it depend on HOW a page happened to be
# written: a heredoc, a python one-liner, or a `cp` produced no file_path, so
# the page existed, was published, was read — and was invisible to its own
# agent's hub (measured 16 Aug, on a session's own research report). A tool is
# an implementation detail of writing; the file is the fact.
#
# So when the call carries no path, ask the archive instead: any page under
# the HQ that changed in the last few minutes was changed by the turn that is
# ending right now. Cross-attribution between two simultaneous sessions is
# possible and cheap — a wrong link on a hub, fixed by the next write — where
# the failure it replaces was total silence.
if not path:
    import glob, os, time
    # WHERE PAGES ACTUALLY GET BUILT, not just the HQ.
    #
    # This scanned ~/Documents/deep-research alone, so a page built by a script
    # anywhere else was invisible to BOTH attribution paths: no file_path because
    # it was not a Write, and not in the HQ so the fallback never saw it either.
    # Measured 21 Aug: ~/Projects/contract-proof/brief-coframe.html (168KB, full
    # document) and ~/Projects/coframe-issues/index.html (164KB) were recorded
    # NOWHERE, so their sessions' hubs listed no report at all -- which is the
    # whole point of a hub.
    #
    # The deep-research tree (the agent tree is added below). Depth is
    # capped at the project dir and one level under it: pages live at
    # <project>/index.html or <project>/<name>.html, and an unbounded walk of
    # ~/Projects would stat thousands of node_modules files on every Bash call.
    #
    # NOT THE CWD OR ~/Projects ANY MORE (29 Sep 2026). Since 12 Sep a report
    # lives in the agent's own directory, and a changed file anywhere else is
    # not evidence of a report: a `git checkout` rewrites a repo's index.html.
    # Measured over 7 days: 1,762 records, 1,606 in the agent tree, and of the
    # rest 128 were repos' index.html pages touched by branch switches (49 of
    # them the app's update-feed landing page). One of those, recorded 30 s
    # after an agent's real report, became its card's Open File and opened
    # the update feed in Chrome. The agent tree and deep-research stay.
    roots = []
    for tree in ("~/Documents/deep-research",):
        base = os.path.expanduser(tree)
        roots += [os.path.join(base, "*", "*.html"), os.path.join(base, "*.html")]
    # THIS SESSION'S OWN HUB, which was missing and is where reports actually
    # live. Without it a page written by a shell command into
    # ~/Documents/agents/<short>/ was never found, so it was never recorded and
    # never stamped.
    #
    # That is the whole reason Codex pages had no footer, and it was never a
    # Codex rule: Codex's only tool is `exec`, so EVERY Codex write takes this
    # branch. Claude Code took it too whenever it wrote a page with a heredoc
    # rather than the Write tool, which is why some Claude hubs had footers on
    # Monday and some did not, hours apart, with no pattern anyone could see.
    own_hub = os.path.expanduser("~/Documents/agents/{}".format(session.lower()))
    # BOTH LEVELS. A page sits at agents/<slug>/<name>.html, and a research
    # report sits at agents/<slug>/<date-slug>/index.html -- a dated directory
    # holding report.md beside index.html, which is the canonical layout and
    # where 452 of them live. Globbing only the flat level meant every research
    # brief written by a heredoc or by Codex was invisible to this branch: not
    # found, so not recorded, so not stamped, so not on any hub.
    roots.append(os.path.join(own_hub, "*.html"))
    roots.append(os.path.join(own_hub, "*", "*.html"))
    seen_paths = set()
    recent = []
    for pattern in roots:
        for f in glob.glob(pattern):
            # THE HUB IS NOT A CANDIDATE, and leaving it in was the bug.
            #
            # The declared-path branch has excluded it since the beginning; this
            # one never did. The app rewrites agents/<slug>/index.html at every
            # turn end, so in a session that is doing anything at all the hub is
            # almost always the newest HTML in the directory — newer than the
            # page the session just wrote. The recency contest then picks the
            # hub, the real page is never recorded and never stamped, and the
            # hub gets an agent footer written into a file the app owns and
            # overwrites.
            #
            # This is the whole of "some pages have footers and some do not,
            # hours apart, with no pattern anyone could see" (02 Sep,
            # 1605072d/tmux-fork-drift.html): the pattern was whether the app
            # happened to rewrite the hub inside the same three-minute window.
            if f in seen_paths or "/node_modules/" in f or "/.git/" in f \
                    or _is_hub(f) or _is_generated_index(f):
                continue
            seen_paths.add(f)
            try:
                if time.time() - os.path.getmtime(f) < 180:
                    recent.append(f)
            except OSError:
                pass

    # Recency alone is not authorship. With several sessions running, every
    # one of them runs a shell command inside any three-minute window, so a
    # page being written by ONE session was claimed by all of them — the page
    # appeared on four hubs and the doctor flagged it on each (16 Aug, minutes
    # after this fallback shipped). A session wrote a page only if its own
    # transcript says so: the agent named the path when it made it. Reading
    # the tail is enough and costs nothing, and no transcript means no claim.
    if recent:
        transcript = p.get("transcript_path") or ""
        try:
            with open(transcript, "rb") as fh:
                fh.seek(0, 2)
                fh.seek(max(0, fh.tell() - 400_000))
                tail = fh.read().decode("utf-8", "replace")
        except Exception:
            tail = ""
        # A MENTION IS NOT A WRITE. Naming a slug in a grep claimed the page:
        # this session cleaned up false claims, named the slug while doing it,
        # and re-acquired the page four times (16 Aug). The record must show
        # the session WRITING it — a Write/Edit call, or a shell command that
        # redirects, copies, or opens it for writing — so the slug and the act
        # have to appear in the same transcript record.
        writes = ('"Write"', '"Edit"', '"NotebookEdit"',
                  ">", "cp ", "mv ", "tee ", "'w'", '\\"w\\"')
        def authored(slug):
            for line in tail.splitlines():
                if slug in line and any(w in line for w in writes):
                    return True
            return False
        # A page inside THIS session's own hub is authored by construction:
        # the directory is named after the session that owns it. That is
        # stronger evidence than the transcript scan below, and it is the only
        # evidence available to a harness whose payload carries no transcript
        # at all, which is the second half of why Codex never qualified.
        mine = [f for f in recent
                if os.path.dirname(f) == own_hub
                or os.path.dirname(os.path.dirname(f)) == own_hub]
        mine += [f for f in recent
                 if f not in mine and authored(os.path.basename(os.path.dirname(f)))]
        path = max(mine, key=os.path.getmtime) if mine else ""
    else:
        path = ""

# A DRAFT IS NOT A PAGE. hq-page new writes its scaffold to <hub>/_drafts/,
# and the mirror has always skipped any name starting with `_` or `.`. This
# hook did not, so a scaffold written minutes before it was filled could be
# recorded as the session's newest page and announced, empty (29 Sep 2026).
# Same rule as the mirror, so what is recorded is what the hub can show.
if path and "/Documents/agents/" in path:
    _rel = path.split("/Documents/agents/", 1)[1].split("/")[1:]
    if any(part.startswith(("_", ".")) for part in _rel):
        path = ""

# The ownership question is the same wherever the path came from.
if path and "/Documents/agents/" in path and not _is_hub(path) and session:
    _dir = _agent_dir_of(path)
    if _dir and not _same(_dir, session):
        misfiled = _dir
        owner = session.lower()
        # Somebody else's directory, and we only READ that this was written:
        # say so, record nothing. The record would be the guess doing damage.
        if not declared:
            advisory_only = True

# Only pages. A .md report becomes a page later, through a different tool, and
# that write is the one that matters.
if not path.lower().endswith((".html", ".htm")):
    sys.exit(0)
if not owner or not session or not path.startswith("/"):
    sys.exit(0)
# A session id lands in a filename below; anything but hex and dashes could
# leave the directory.
if not all(c in "0123456789abcdefABCDEF-" for c in owner + session) or len(owner) > 64:
    sys.exit(0)
# TWO FACTS, NOT ONE.
#
# `owner` is who the page belongs to, and the path decides it: a page under
# agents/<slug>/ is that agent's, however it was written. That is the record key.
#
# `session` is who ran the tool, from the payload, and it is the only full
# session id in play. The deep link needs it: the app resolves `discuss` with an
# exact lookup keyed on the full id, so a footer carrying the 8-character slug
# says "no agent" for a session that is running in the foreground. Collapsing
# both facts into one variable is what broke the button on 107 pages.
print(owner, session, misfiled or "-", "advisory" if advisory_only else "record", path)
PY
)
EOF

[ -z "${OWNER:-}" ] && exit 0
[ -z "${SESSION:-}" ] && exit 0
[ -z "${FILE:-}" ] && exit 0

# Never an artifact, and never worth a footer: render probes in a session
# scratchpad, anything in the system temp trees, and the harness's own
# library. Mirrors ArtifactStore.excluded — editing a skill template once put
# the blank template on a hub as "page.html" (15 Aug).
case "$FILE" in
  */scratchpad/*|/tmp/*|/private/tmp/*|/var/folders/*|*/.claude/*) exit 0;;
esac

# The HUB is not an artifact. But the agents tree is where reports LIVE --
# agents/<slug>/<name>.html names its own author in its own path -- so only the
# hub is excluded, not the whole directory. Mirrors ArtifactStore.excluded.
#
# EXACT, not a glob. `case` patterns match across slashes, so the obvious
# */Documents/agents/*/index.html also names agents/<slug>/<date-slug>/index.html
# -- a research brief, and very much an artifact. The comment above this rule
# already said "only index.html is excluded"; the pattern quietly said something
# wider, and would drop every report filed under an agent.
if [ "$(basename "$FILE")" = "index.html" ] \
   && [ "$(dirname "$(dirname "$FILE")")" = "$HOME/Documents/agents" ]; then
  exit 0
fi

# RESOLVE TO WHAT RENDERS.
#
# Every HTML a session writes is a report and belongs on the hub. What the hub
# may not do is link something that renders unstyled -- share-as-page writes a
# bare <body> (no doctype, no stylesheet, no footer) and the built page into the
# same folder, and on 21 Aug a hub served the fragment: default Times with the
# stat block collapsed into running prose.
#
# Excluding fragments was the first answer and it is wrong -- it deletes the
# report rather than showing it properly. So there is no skip list. One question
# is asked of every file: what is the faithful rendering of this? A complete
# document renders as itself; a fragment renders as the index.html beside it.
#
# A doctype is the test, because a name is not: the pipeline produced four
# shapes in two days (body.html, body.snippet.html, x.body.html,
# x-page-body.html) and the pattern written for the first shipped hours before
# the next two appeared. Bytes cannot be renamed.
if [ -r "$FILE" ] && ! head -c 512 "$FILE" 2>/dev/null | grep -qiE '<!doctype|<html'; then
  # THE BUILT PAGE WITH THE SAME NAME, first. A fragment beside its finished
  # page -- x.fragment.html next to x.html -- is a build input, and the thing to
  # record is the page. Checked before the index-next-door rule, because in an
  # agent directory that index IS the hub (03 Sep: the hub linked the fragment
  # and served it with no styling).
  BUILT=""
  case "$(basename "$FILE")" in
    *.fragment.html) BUILT="${FILE%.fragment.html}.html";;
    *.body.html)     BUILT="${FILE%.body.html}.html";;
    *-body.html)     BUILT="${FILE%-body.html}.html";;
    *.snippet.html)  BUILT="${FILE%.snippet.html}.html";;
  esac
  if [ -n "$BUILT" ] && [ -r "$BUILT" ] \
     && head -c 512 "$BUILT" 2>/dev/null | grep -qiE '<!doctype|<html'; then
    FILE="$BUILT"
  else
  SIBLING="$(dirname "$FILE")/index.html"
  if [ "$(dirname "$(dirname "$SIBLING")")" = "$HOME/Documents/agents" ]; then
    # THE SIBLING IS THIS AGENT'S HUB. Leave FILE alone.
    #
    # This rule was written for share-as-page, which builds <slug>/body.html
    # beside <slug>/index.html, so "the index next door" means "the built
    # page". An agent's own directory is flat and has no build step: the
    # index.html beside a page there is the HUB, and a page written into it is
    # the artifact whether or not it opens with a doctype.
    #
    # Redirecting served the hub instead of the page: the real page was never
    # recorded and never stamped, and the footer was written into a file the
    # app overwrites at the next turn end. That is the whole of
    # agents/1605072d/tmux-fork-drift.html arriving with no footer on 02 Sep —
    # a complete, styled report whose only sin was starting with <meta> instead
    # of <!doctype>.
    :
  elif [ -r "$SIBLING" ] && head -c 512 "$SIBLING" 2>/dev/null \
       | grep -qiE '<!doctype|<html'; then
    FILE="$SIBLING"
  else
    # Mid-build: nothing faithful to show yet. The finished page records itself
    # when it is written, so nothing is lost by waiting for it.
    exit 0
  fi
  fi
fi

# 1. RECORD. Append `ms<TAB>path`, the same line ArtifactStore.record writes —
#    the file stopped being "the latest page" the day the hub grew a page LIST,
#    and this hook kept replacing it: one truncating printf clobbered a
#    session's whole history down to a single undated line, which the hub then
#    rendered as "31 Dec" (epoch zero) until backfill re-mined the transcript.
#    An O_APPEND write of one short line is atomic; duplicates are fine — the
#    reader dedupes by path and keeps the first stamp.
mkdir -p "$ARTIFACTS" 2>/dev/null || exit 0
#    Keyed by the OWNER, which for a page under agents/<slug>/ is the slug the
#    path names. That is deliberate and predates this change: the slug is all a
#    path carries, and ArtifactStore.history reads both the slug file and the
#    full-id file for a session, so a slug-keyed record is found by the hub that
#    owns it. Only the deep link needs the full id, and it gets it separately.
# In advisory mode nothing is written down: the path was READ out of a command,
# it is in another agent's directory, and a record there is the guess doing the
# damage. The message below still tells the writer to move it.
if [ "$MODE" != "advisory" ]; then
  printf '%s\t%s\n' "$(($(date +%s) * 1000))" "$FILE" >> "$ARTIFACTS/$OWNER" 2>/dev/null
fi

# 2. OFFER. The footer's name is the session TITLE alone — the string Claude
#    Code puts in the terminal tab, the identity the grid shows, the one the
#    user recognizes first. The callsign was here too and was killed by ruling
#    (15 Aug): it is a voice, minted to be SAID, and on a page it read as a
#    second confusing name. The session id rides the same line as the title;
#    the id is what survives when neither app is installed.
#
# Same source the app uses (TranscriptTitles): the last `ai-title` record in the
# session transcript. Read straight from the file so this needs nothing running.
TITLE=$(python3 - 3< <(printf '%s' "$PAYLOAD") <<'PY' 2>/dev/null || true
import json, os, sys
try:
    p = json.loads(os.fdopen(3, "rb").read().decode("utf-8", "surrogateescape"))
except Exception:
    sys.exit(0)
path = p.get("transcript_path") or ""
title = ""
try:
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if '"ai-title"' not in line:
                continue
            try:
                rec = json.loads(line)
            except Exception:
                continue
            if rec.get("type") == "ai-title" and rec.get("aiTitle"):
                title = rec["aiTitle"]
except Exception:
    pass
print(title.replace("\n", " ").strip()[:120])
PY
)

SHORT="${OWNER%%-*}"
# The link carries the FULL id when the writer is the owner, which is the common
# case and the one the app can resolve today. When a session writes into another
# agent's directory the owner's full id is not knowable from a path, so the link
# names the slug and the app resolves the prefix (issue #251).
LINK_SESSION="$SESSION"
# The directory is the FULL id since 06 Sep; SHORT is only what a footer
# prints for a person to read. An owner that is a full id links itself; a
# legacy eight-character owner keeps the older rule.
case "$OWNER" in
  *-*) LINK_SESSION="$OWNER";;
  *)   [ "${SESSION%%-*}" = "$SHORT" ] || LINK_SESSION="$SHORT";;
esac
TODAY=$(date "+%d %b %Y")

# The HQ is Robert's own archive: everything under it is a page he reads, so
# the footer is stamped rather than requested. Anything else keeps the offer.
STAMP=0
case "$FILE" in
  "$HOME"/Documents/deep-research/*.html) STAMP=1;;
  # And the agent hubs, since 01 Sep. Same argument as the HQ, and it was
  # always the same argument: a page at ~/Documents/agents/<id>/ is written
  # BY an agent INTO its own hub directory, which is Robert's private reading
  # archive by construction and can never be a client deliverable. The
  # asymmetry that justifies judgment elsewhere (a missing footer is a shrug,
  # a footer on a client deck is a disaster) simply does not exist here.
  #
  # Leaving it as an offer meant it depended on the agent remembering, and
  # this file already knows how that ends: "A contract that depends on
  # remembering is not a contract." Robert, 01 Sep, on a Codex page with no
  # footer: "they're still missing that hub footer". The Claude pages from the
  # same afternoon were missing it too, including four this session wrote. Not
  # a Codex bug at all, a gap in the zone that both harnesses fell into.
  #
  # index.html never reaches here: the hub itself is written by the app and is
  # already excluded above.
  "$HOME"/Documents/agents/*/*.html) STAMP=1;;
esac

# The META stamp is WIDER than the footer, on purpose.
#
# A footer is a courtesy to a human who found the page later. The session meta
# is the archive's author column, and it has to live IN the file because the
# file travels: into the index, into a static site, onto a public domain. A
# path can be read here and nowhere else, so a page that leaves this Mac
# without the stamp can never be attributed again.
#
# Both of Robert's own trees get it. The hub itself does not: the app writes
# that file every turn and owns its head. The comparison is exact rather than a
# glob, because `case` patterns match across slashes, so any pattern loose
# enough to name the hub also names every report brief filed under an agent.
META=0
case "$FILE" in
  "$HOME"/Documents/deep-research/*.html) META=1;;
  "$HOME"/Documents/agents/*.html)        META=1;;
esac
case "$FILE" in
  "$HOME/Documents/agents/$SHORT/index.html"|"$HOME/Documents/agents/$OWNER/index.html") META=0;;
esac

[ "$MODE" = "advisory" ] && STAMP=0 && META=0
# Which harness wrote it, for the page_published event: read from where the
# payload's transcript lives, the one field every harness fills differently.
case "$PAYLOAD" in
  *'/.codex/'*)   TB_PAGE_HARNESS=codex;;
  *'/.claude/'*)  TB_PAGE_HARNESS=claude;;
  *[Oo]pen[Cc]ode*|*'/opencode/'*) TB_PAGE_HARNESS=opencode;;
  *)              TB_PAGE_HARNESS=unknown;;
esac
export TB_PAGE_HARNESS
python3 - "$FILE" "$LINK_SESSION" "$SHORT" "$TODAY" "$STAMP" "$TITLE" "$META" "$MISFILED" "$OWNER" <<'PY' 2>/dev/null || true
import html as htmllib
import json, re, sys

path, session, short, today, stamp = sys.argv[1:6]
# The directory's name, which is the full id since 06 Sep. It is what the hub
# link and every stamp carry; `short` is only what the sentence prints.
owner = (sys.argv[9] if len(sys.argv) > 9 and sys.argv[9] else short).lower()
title = sys.argv[6] if len(sys.argv) > 6 else ""
meta = sys.argv[7] if len(sys.argv) > 7 else "0"
# The directory this page was written into, when it is NOT the writer's own.
misfiled = sys.argv[8] if len(sys.argv) > 8 and sys.argv[8] != "-" else ""

# The way UP: every artifact links its agent's hub — the page that lists
# everything this agent made — so the correlation runs both directions even
# from a page found weeks later in a browser tab. The hub's address is the
# slug alone (ruled: nothing but the id in the name), so it is computable
# here with nothing running.
import os
hub = os.path.expanduser("~/Documents/agents/{}/index.html".format(owner))

# One name and one number: the tab title says WHAT the session did, the id
# beside it is the durable handle. The date closes the line.
who = ("Created by <b>{title}</b> &middot; session {short} &middot; {today}"
       .format(title=htmllib.escape(title), short=short, today=today)
       if title else
       "Created by session {short} &middot; {today}".format(short=short, today=today))

# data-tb-agent marks it as ours: the stamp replaces its own previous block
# and never touches a footer somebody else wrote.
# COLOURS THE PAGE CHOOSES, NOT COLOURS WE GUESS.
#
# This block hard-coded a light palette -- #8f8a7c text, #ddd8cc rules, a
# #5d5a51 "Open hub" link. On a light page that reads fine, which is why it
# shipped and why nobody noticed. On a DARK page it is close to invisible:
# measured on 2026-08-29 against a page on this app's own console surface
# (#2A2C28), "Open hub" came out around 2:1, under half the 4.5:1 floor.
#
# Two rules, and between them the footer stops guessing what it is sitting on:
#
#   TEXT inherits. `color:inherit` takes whatever the page set as its own ink,
#   which is BY DEFINITION legible against that page's own background. Size,
#   not colour, is what makes it read as a footer -- 12.5px against the page's
#   body copy. No hue is ever chosen here, so no page can be dark or light
#   enough to break it.
#
#   RULES are neutral and translucent. Mid-grey at 42% shows against both a
#   near-white and a near-black ground without going garish on either, which a
#   fixed #ddd8cc could not do in one direction or a fixed #333 in the other.
#
# Deliberately NOT opacity on the footer element. Opacity composites the whole
# subtree and a child cannot opt out -- `opacity:1` on the button inside an
# `opacity:.78` parent still renders at .78 -- so dimming the meta line that
# way would have quietly washed out the one control that carries its own
# contrast. "Discuss with agent" keeps its solid background and white ink:
# 8.6:1 wherever it lands, owing the page nothing.
# IT HAS TO LAND IN THE TEXT COLUMN.
#
# The stamp goes in before </body>, which on almost every page in this archive
# is OUTSIDE the container the article lives in — a <div class="wrap"> with a
# max-width and side padding. So the footer rendered full-bleed and hard against
# the left edge of the window while the article sat centred in the middle of it:
# on a wide window at low zoom it reads as a stray strip of text belonging to
# nothing, and Robert reported the page as having no footer at all (03 Sep).
#
# It cannot know the container's name, so it stops depending on one. Centring
# itself at the same 860px the pages use puts it under the column whether it
# lands inside the wrapper or after it, and no side padding keeps it flush with
# the text in the inside case.
# "Open hub" reaches the agent in the hub app when hq.json names one
# (app.base_url, 10 Sep 2026); the local file otherwise. Mirrors
# HubApp.openURL in TranquilityCore, the other copy of this contract.
hub_href = "file://" + hub
try:
    import os
    with open(os.path.expanduser("~/.claude/hq.json")) as _f:
        _base = ((json.load(_f).get("app") or {}).get("base_url") or "").rstrip("/ ")
    if _base.startswith("http"):
        from urllib.parse import quote
        hub_href = _base + "/open?session=" + quote(session, safe="")
except Exception:
    pass
snippet = (
    '<footer data-tb-agent="{owner}" style="box-sizing:border-box;'
    'max-width:860px;margin:64px auto 0;padding:20px 0 0;'
    'border-top:1px solid rgba(128,128,128,.42);'
    'font:12.5px/1.5 ui-monospace,Menlo,monospace;color:inherit;'
    'display:flex;flex-wrap:wrap;gap:10px;align-items:center">\n'
    '  <div style="flex:1;min-width:220px">{who}</div>\n'
    '  <a href="{hub_href}" '
    'style="text-decoration:none;color:inherit;border:1px solid rgba(128,128,128,.5);'
    'padding:7px 13px;border-radius:7px;font-weight:640">Open hub</a>\n'
    '  <a href="tranquilitybase://discuss?session={session}&amp;ref={path}" '
    'style="text-decoration:none;background:#1f4f8f;color:#fbfaf8;padding:8px 14px;'
    'border-radius:7px;font-weight:640">Discuss with agent</a>\n'
    '</footer>'
).format(who=who, short=short, owner=owner, today=today, session=session, path=path,
         hub=hub, hub_href=hub_href)

context = (
    "You just wrote an HTML file: {path}\n\n"
    "If it is a SESSION ARTIFACT — a plan, an analysis, a status page, a visual "
    "explanation, a report for this user to read — add this footer immediately "
    "before </body>, restyled to match the page you built (the markup below is "
    "the contract; the styling is yours):\n\n"
    "{snippet}\n\n"
    "It exists so the user can get back to the agent that made the page: the "
    "primary button opens this session in Tranquility Base, the secondary "
    "button opens this agent's hub (the page listing everything it made), and "
    "the session id on the title line correlates the artifact to the "
    "conversation even with no app installed.\n\n"
    "The footer states facts and nothing else. No commentary about the footer, "
    "no note about what it demonstrates, no aside to the reader.\n\n"
    "Name no coding agent anywhere in it. Which agent wrote the page is a fact "
    "with a short shelf life; the session's own two names are not.\n\n"
    "Do not add it to a client deliverable, a marketing email, a slide deck, a "
    "rendered video frame, or any file that is not intended to be viewed by a "
    "human as a report."
).format(path=path, snippet=snippet)

# ---------------------------------------------------------------------------
# TAG IT (judged, but asked EVERY time).
#
# A tag is the one field on a page that a machine cannot fill honestly. The
# session id is a fact the hook holds; the footer is a fixed string; the brand
# can be inferred from siblings. The SUBJECT is a reading, and the attempt to
# derive one from keywords was built and thrown away on 02 Sep for being
# confidently wrong ("Three open PRs" -> voice-and-audio).
#
# So the hook does the two things it CAN do, on every page written into either
# of Robert's trees: it notices the page has no tags, and it hands over the
# vocabulary the archive already uses, at the moment the writer still has the
# page in mind. The SessionStart context said the same thing once, at turn 0,
# and 1,020 of 1,110 pages were written without tags anyway. A contract that
# depends on remembering is not a contract; this one asks again every time.
#
# It stays an instruction rather than a block: PostToolUse cannot stop a Write
# that already happened, and a page with no tags is still a page worth keeping.
def _vocab():
    """What the archive already calls things. Same source as hq-tags."""
    import os
    paths = []
    try:
        # Wherever the skill is linked: beside this hook (the bundle and the
        # repo both keep skills/ next to hooks/), then each harness's own
        # skills directory. Not one harness's path: this hook runs for Codex
        # and OpenCode too (ruled 25 Sep, skills ride with the app).
        _hp = os.environ.get("TB_HOOK_PATH") or ""; here = os.path.dirname(os.path.realpath(_hp) if os.path.islink(_hp) else os.path.abspath(_hp))
        for base in [os.path.join(here, "..", "skills"),
                     "~/.claude/skills", "~/.agents/skills", "~/.config/opencode/skills"]:
            scripts = os.path.join(os.path.expanduser(base), "research-hq", "scripts")
            if os.path.isfile(os.path.join(scripts, "hqconfig.py")):
                sys.path.insert(0, scripts)
                break
        from hqconfig import roots
        paths.append(str(roots.out / "tags.json"))
    except Exception:
        pass
    paths.append(os.path.expanduser("~/Projects/intranet/tags.json"))
    for candidate in paths:
        try:
            with open(candidate, encoding="utf-8") as fh:
                return [row[0] for row in json.load(fh)][:36]
        except Exception:
            continue
    return []


def _tag_ask(path):
    if meta != "1" and stamp != "1":
        return ""                      # not in the archive, not indexed, not asked
    try:
        with open(path, "r", encoding="utf-8") as fh:
            page = fh.read(60000)
    except Exception:
        return ""
    # SESSION FIRST, because it is the one field that decides ownership.
    #
    # Everything else on this page can be inferred badly and corrected later; who
    # wrote it cannot. It is stamped after the fact today (87% coverage) and
    # stamping is an inference — the page is in a directory, so the directory's
    # owner is assumed. Asking the writer to DECLARE it turns the last inference
    # in the chain into a statement, the same move that took tags from 8% to
    # 100% in a day.
    want = [f for f in ("session", "tags", "summary")
            if not re.search(r'<meta\s+name="intranet:%s"' % f, page)]
    if not want:
        return ""
    vocab = _vocab()
    ask = (
        "\n\nDECLARE IT. This page declares no intranet:{missing}. Add these lines to "
        "the head of {path} now, before you finish the turn:\n\n"
        '  <meta name="intranet:session" content="{owner}">\n'
        '  <meta name="intranet:tags" content="a, b, c">\n'
        '  <meta name="intranet:summary" content="one sentence saying what this page '
        'concluded">\n\n'
        "intranet:session is YOUR agent id and it is what makes this page yours: "
        "without it the archive falls back to assuming the directory's owner wrote "
        "it, which is how pages have ended up on the wrong hub. The other two are "
        "how it is found later — without tags it is findable only by whoever "
        "remembers the day it was written.\n\n"
        "Two to four tags, lowercase kebab-case, naming the SUBJECT — never the brand "
        "and never the document type, both of which are already their own fields. "
        "REUSE a term the archive has rather than coining a synonym for it."
    ).format(missing=" or intranet:".join(want), path=path, owner=owner)
    if vocab:
        ask += (" These are the ones in use, most used first:\n  "
                + ", ".join(vocab)
                + "\n(`hq-tags` prints the full list; `hq-tags <word>` searches it.)")
    return ask


TAG_ASK = _tag_ask(path)

# ---------------------------------------------------------------------------
# THE SHAPE (advisory, every page, never a gate).
#
# Ruled 25 Sep 2026: "It's fine if you do a lint, but just set a target as an
# advisory. It shouldn't be a hard gate. We should solve this problem through
# context, not through a gate." So this reads the page just written and says
# what it found against the target, at the moment the writer still has the page
# open: the same reason the tag ask lives here and not at turn 0.
#
# Four things a parser can honestly count. Total words; the longest paragraph
# (target: none over 80, and 150 is a red flag); how many headings carry a verb
# (a heading is a claim, not a topic); and how many artifacts the page holds
# (img, pre, table, svg) against how many claims it makes. Nothing here can see
# whether the verdict is conclusive or the screenshot is the right one; those
# stay judgment, and the sentence says so by naming only what it measured.
# THE EVIDENCE RULES (ruled 5 Oct 2026, hf-eit; share-as-page/references/brief.md,
# Evidence rules). Advisory like the rest: it names the claim, it never blocks.
# The draw test lives in hq-diagram and the fit test in hq-figure, which refuse;
# this only checks that a claim typed as needing a diagram or a figure has one. Words such as before and after
# cannot distinguish a timeline from a branch; the draw test is structural.
_DRAWN = {"flow", "structure", "states", "change"}
# 11 Nov 2026: a size, an order in time and a share are drawn too, by hq-figure.
# The table check reads what a parser can see: cells that are shares written as
# text ("9 of 12"). A second check named any table with a time column; the replay
# of 11 Nov sent a send calendar to a time strip on its advice, and that redraw
# read worse, so it is gone. A schedule that people look a day up in is a table.
# The same replay is why a figure with a table under it is named: three claims
# kept both and grew from 884 to 1,626 pixels.
# 12 Nov 2026: the first two real reports after hq-figure shipped drew nothing,
# and held four tables of the word Pass against places. A check that has two
# or more result cells is a grid; a Check and Result list is still a table.
_FIGURED = {"ranking", "timeline", "share", "status"}
_VERDICT = re.compile(r"^(pass|passed|fail|failed|not run|not checked|does not apply|none)\b", re.I)
_TYPES = _DRAWN | _FIGURED | {"screen", "versions", "lookup", "text"}
def _table_flags(short, inner):
    out = []
    for table in re.findall(r"<table\b.*?</table>", inner, flags=re.S | re.I):
        cells = [re.sub(r"<[^>]+>", " ", c).strip() for c in re.findall(r"<td\b[^>]*>(.*?)</td>", table, flags=re.S | re.I)]
        shares = sum(1 for c in cells if re.match(r"^\d[\d,]* of \d[\d,]*$", c))
        if shares >= 3:
            out.append(short + " gives %d shares as text in a table: hq-figure units draws them" % shares)
        verdicts = 0
        for row in re.findall(r"<tr\b.*?</tr>", table, flags=re.S | re.I):
            n = sum(1 for c in re.findall(r"<td\b[^>]*>(.*?)</td>", row, flags=re.S | re.I) if _VERDICT.match(re.sub(r"<[^>]+>", " ", c).strip()))
            verdicts += n if n >= 2 else 0
        if verdicts >= 6:
            out.append(short + " gives %d results as words in a table: hq-figure grid draws them" % verdicts)
    return out[:1]
def _evidence_flags(body):
    flags = []
    if re.search(r"<details\b", body, re.I):
        flags.append("claims are collapsible <details>: since 5 Oct 2026 a claim is a <section class=\"claim\">, never collapsed")
    named = []
    for attrs, inner in re.findall(r'<section class="claim[^"]*"([^>]*)>(.*?)</section>', body, flags=re.S):
        m = re.search(r'<span class="c">(.*?)(?:<em>|</span>)', inner, flags=re.S)
        claim = re.sub(r"<[^>]+>", " ", m.group(1)).strip() if m else ""
        short = '"' + ((claim[:50] + "...") if len(claim) > 50 else claim) + '"'
        t = (re.search(r'data-shows="(\w+)"', attrs) or [None, None])[1]
        if t not in _TYPES:
            named.append(short + " has no data-shows type")
        elif t in _DRAWN and "<svg" not in inner:
            named.append(short + " shows %s but carries no diagram (hq-diagram)" % t)
        elif t in _FIGURED and "<svg" not in inner:
            named.append(short + " shows %s but carries no figure (hq-figure)" % t)
        elif "<svg" not in inner:
            named += _table_flags(short, inner)
        if 'class="hqf"' in inner and re.search(r"<table\b", inner, re.I):
            named.append(short + " carries a figure and a table: a figure replaces the table it restates, or the table stays alone")
        if len(re.findall(r"<pre\b", inner, flags=re.I)) > 2:
            named.append(short + " carries %d literal blocks; one, two at most" % len(re.findall(r"<pre\b", inner, flags=re.I)))
    flags += named[:4]
    imgs = len(re.findall(r"<img\b", body, flags=re.I))
    linked = len(re.findall(r'<a\b[^>]*href="(?!data:|#)[^"]+"[^>]*>\s*(?:<[^>]+>\s*)*<img\b', body, flags=re.I))
    if imgs > linked:
        flags.append("%d of %d images link to nothing: wrap each in a link to the live thing it shows, or caption it 'no live source'" % (imgs - linked, imgs))
    if re.search(r'class="mark"', body):
        flags.append("a screenshot is drawn on (.mark): crop to the passage instead")
    return flags


# ---------------------------------------------------------------------------
# ONE IDEA, ONE STATEMENT (10 Dec 2026; brief.md, One idea, one statement).
#
# Robert, on two claim rows: "it is not amount of information content
# communicated in a report, it is instead the amount of text used to
# communicate an idea." Counted the same day on 60 pages: all 323 claim rows
# had a sub-line and all 323 had a figure, and in 122 the figure held only
# numbers that the sentence beside it already said. The template offered the
# slots, so every slot got filled.
#
# Two things a parser can see, named with the rows, never a gate: a figure
# whose numbers all stand in the claim or its sub-line, and a page of four or
# more claims where every one carries a sub-line. It cannot see a sentence
# that says nothing or a name nobody explained, and it does not pretend to.
_NUMBER_WORDS = {"zero": "0", "no": "0", "none": "0", "one": "1", "two": "2", "both": "2",
                 "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7",
                 "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12"}
def _numbers_in(text):
    text = text.lower().replace(",", "")
    # Keep fractional values distinct. Only trailing decimal zeroes are redundant.
    found = {n.rstrip("0").rstrip(".") if "." in n else n
             for n in re.findall(r"\d+(?:\.\d+)?", text)}
    found |= {_NUMBER_WORDS[w] for w in re.findall(r"[a-z]+", text) if w in _NUMBER_WORDS}
    return found
def _one_idea_ask(body):
    rows = []
    main = []
    for kind, inner in re.findall(r'<section class="claim([^"]*)"[^>]*>(.*?)</section>', body, flags=re.S):
        c = re.search(r'<span class="c">(.*?)</span>\s*<span class="s">(.*?)</span>', inner, flags=re.S)
        if not c:
            continue
        # The small list (what did not change) never had sub-lines: the habit
        # is read from the main rows.
        main.append("small" not in kind)
        strip = lambda x: re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", re.sub(r"<!--.*?-->", " ", x, flags=re.S))).strip()
        em = re.search(r"<em>(.*?)</em>", c.group(1), flags=re.S)
        claim = strip(re.sub(r"<em>.*?</em>", " ", c.group(1), flags=re.S))
        rows.append((claim, strip(em.group(1)) if em else "", strip(c.group(2))))
    if not rows:
        return ""
    said = []
    for claim, sub, figure in rows:
        # A reference is not a count: "#815" and "PR 2456" name a thing.
        wanted = _numbers_in(re.sub(r"(#|\b(?:pr|issue|pull request)\s*)\d+", " ", figure, flags=re.I))
        if wanted and wanted <= (_numbers_in(claim) | _numbers_in(sub)):
            said.append('"%s" beside "%s"' % (figure, (claim[:50] + "...") if len(claim) > 50 else claim))
    parts = []
    if said:
        parts.append("%d of %d figures hold only numbers that the claim or its sub-line already says: %s. "
                     "Give the figure a number the sentence does not say, or leave the dot alone"
                     % (len(said), len(rows), "; ".join(said[:3])))
    subs = [sub for (_, sub, _), is_main in zip(rows, main) if is_main]
    if len(subs) >= 4 and all(subs):
        parts.append("every one of the %d claims has a sub-line. A sub-line is for a condition or a comparison "
                     "that changes how the claim reads. Delete each one that tells how you worked or says the "
                     "claim again" % len(subs))
    if not parts:
        return ""
    return ("\n\nONE IDEA, ONE STATEMENT (advisory; brief.md): " + ". ".join(parts) + ". "
            "Read each sentence alone and ask what the reader knows or does after it that they did not before.")

# THE WRITING STANDARD (24 Oct 2026; brief.md, Writing standard: modified
# ASD-STE100). Robert: "context is the main problem, but if the report fails,
# just ask the agent to retry." So this never blocks: it quotes the sentences
# that break the rules a parser can count, and asks for a rewrite while the
# writer still has the page open. Prose only: pre, code, tables, quotes, svg
# and the stamped footer are evidence, quoted exactly, and are removed first.
# What it counts: semicolons and sentences over twenty words. Since 5 Dec 2026
# the title is a name, not a sentence, so a title with no verb is no longer
# quoted here. _shape_ask checks the title. The verb test below stays for the
# telemetry field headline_has_verb, which now measures how many pages took the
# title rule. The verb test is a heuristic, tuned on the 24 Oct audit's
# headlines (Tests: test_hqpage.py): a listed verb counts when something that
# can be a subject comes before it, and a quantity at the start of a clause
# ("Four fixes, five checks") marks a noun. A comma-joined headline gets no
# credit for a past participle ("Four tiers, every cell filled"). An unlisted
# verb is flagged wrongly; it advises, so the cost is one rewrite request. It
# cannot see unexplained names, idioms or tense; those stay in the brief.
_STE_AUX = set("am is are was were be been has have had do does did will would can cannot "
               "could should may might must shall isn't aren't wasn't don't doesn't didn't won't "
               "can't".split())
_STE_STEMS = ("add ask beat break bring build call carry catch change check choose close come cost "
              "count cut decide delete drop end exist fail fall fill find fit fix follow get give go "
              "grow hide hold keep land leave let like list live lose make matter mean merge miss move "
              "need open owe pass pay pick plan point print prove put reach read refuse remove replace "
              "run save say see seem send ship show sit skip sound spend start stay stop take tell "
              "think track try turn wait want warn win work write repeat apply copy pick print").split()
_STE_PAST = set("broke built came caught chose found gave got grew held hid kept knew left lost made "
                "meant met paid ran said sat saw sent shot sold spent stood took told went won wrote".split())
_STE_QUANT = set("a an the one two three four five six seven eight nine ten eleven twelve every each "
                 "no none all both half most some many few then".split())
def _ste_forms(stem):
    e = stem[:-1] if stem.endswith("e") else stem
    y = stem[:-1] + "ie" if stem.endswith("y") else None
    out = {stem, stem + "s", stem + "es", e + "ed", stem + "ed", stem + "d"}
    if y:
        out |= {y + "s", y + "d"}
    return out
_STE_PRESENT = set()
_STE_REGULAR_PAST = set()
for _st in _STE_STEMS:
    for _f in _ste_forms(_st):
        (_STE_REGULAR_PAST if _f.endswith("d") and _f != _st else _STE_PRESENT).add(_f)
def _ste_headline_has_verb(head):
    comma = "," in head
    clauses = [c.split() for c in re.split(r"[,:]", head.lower())]
    for words in clauses:
        words = [re.sub(r"[^a-z0-9']", "", w) for w in words]
        words = [w for w in words if w]
        for i, w in enumerate(words):
            prev = words[i - 1] if i else ""
            if w in _STE_AUX:
                return True
            if w in _STE_PAST or w in _STE_REGULAR_PAST:
                if i > 0 and not comma:
                    return True
                continue
            if w in _STE_PRESENT:
                if i == 0 and not comma and w in _STE_STEMS:
                    return True          # an imperative: "Repeat the early-bird week."
                if i > 0 and not (i == 1 and (prev in _STE_QUANT or prev.isdigit())):
                    return True
    return False
def _ste_prose(body):
    """Sentences of prose, with evidence and the footer stripped."""
    t = re.sub(r"<(pre|code|table|blockquote|svg|script|style)\b.*?</\1>", " ", body, flags=re.S | re.I)
    t = re.sub(r'<div class="tb-agent-footer.*', " ", t, flags=re.S)
    t = re.sub(r"<br\s*/?>|</(p|h\d|li|div|figcaption|small|span|em|section)>", "\n", t, flags=re.I)
    t = html_unescape(re.sub(r"<[^>]+>", " ", t))
    out = []
    for line in t.split("\n"):
        line = re.sub(r"\s+", " ", line).strip()
        if len(line.split()) < 3:
            continue
        out += [x for x in re.split(r'(?<=[.?!])\s+(?=[A-Z0-9"$#(])', line) if len(x.split()) >= 3]
    return out
def html_unescape(s):
    import html as _h
    return _h.unescape(s)
def _ste_flags(body):
    """[(rule, sentence)] for the rules a parser can count. The title is not prose."""
    found = []
    for s in _ste_prose(re.sub(r"<h1\b[^>]*>.*?</h1>", " ", body, flags=re.S | re.I)):
        if ";" in s:
            found.append(("semicolon", s))
        elif len(s.split()) > 20:
            found.append(("%d words" % len(s.split()), s))
    return found
def _ste_ask(body):
    found = _ste_flags(body)
    if not found:
        return ""
    lines = "".join('\n  - (%s) "%s"' % (rule, s if len(s) <= 220 else s[:217] + "...") for rule, s in found[:5])
    more = " (%d more)" % (len(found) - 5) if len(found) > 5 else ""
    return ("\n\nWRITING STANDARD (modified ASD-STE100): %d sentence%s break%s it%s:%s\n"
            "Rewrite these sentences under brief.md, Writing standard, then publish again. "
            "Complete sentences with a verb, twenty words at most, no semicolons."
            % (len(found), "" if len(found) == 1 else "s", "s" if len(found) == 1 else "", more, lines))


# THE TITLE AND THE PURPOSE (5 Dec 2026; brief.md, The shape). The title names
# the subject and the kind of page, and the lede starts with the purpose. From
# 27 Sep the title was a message of three to six words, and 120 of 141 pages in
# four days dropped their subject from it. A parser cannot tell if a title names
# its subject. It can count three signs of the old shape: a full stop, a length
# outside four to nine words, and a lede that opens on the bold answer.
def _h1_text(body):
    h1 = re.search(r"<h1\b[^>]*>(.*?)</h1>", body, flags=re.S | re.I)
    return re.sub(r"\s+", " ", html_unescape(re.sub(r"<[^>]+>", " ", h1.group(1)))).strip() if h1 else ""
def _title_flags(body):
    flags = []
    head = _h1_text(body)
    if head:
        n = len(head.split())
        if head[-1] in ".!":
            flags.append("the title ends in a full stop: it is a name, not a sentence. It names the subject "
                         "and the kind of page (\"Nav menu Contentful schema: design proposal\"), "
                         "and the answer goes bold in the lede")
        if n < 4 or n > 9:
            flags.append("the title is %d word%s; it is four to nine and names the subject and the kind of page"
                         % (n, "" if n == 1 else "s"))
    if re.search(r'<p\b[^>]*class="lede"[^>]*>\s*<b\b', body, flags=re.I):
        flags.append("the lede opens on the bold answer: start it with one or two sentences that say "
                     "who the page is for and which question or request it answers")
    return flags


def _shape_ask(path):
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as fh:
            src = fh.read()
    except Exception:
        return ""
    # A page is anything that declares itself one. Gating on <html> or <body>
    # alone skipped every page that opens with a doctype and a <meta> line and
    # never writes either tag, which is how a session (54b7b257, 27 Sep) wrote
    # pages for two weeks and received this advisory zero times.
    if not re.search(r"<!doctype\s+html|<html\b|<head\b|<body\b|<meta\b", src, re.I):
        return ""
    body = re.sub(r"<(script|style)\b[^>]*>.*?</\1>", " ", src, flags=re.S | re.I)
    def words(fragment):
        return len(re.sub(r"<[^>]+>", " ", fragment).split())
    total = words(body)
    paras = [words(m) for m in re.findall(r"<p\b[^>]*>(.*?)</p>", body, flags=re.S | re.I)]
    longest = max(paras) if paras else 0
    heads = [re.sub(r"<[^>]+>", " ", h).strip()
             for h in re.findall(r"<h[2-3]\b[^>]*>(.*?)</h[2-3]>", body, flags=re.S | re.I)]
    heads += [re.sub(r"<[^>]+>", " ", h).strip()
              for h in re.findall(r'<span class="c">(.*?)(?:<em>|</span>)', body, flags=re.S | re.I)]
    verb = re.compile(r"\b(is|are|was|were|has|have|had|did|does|do|will|can|cannot|not|never|"
                      r"needs?|went|fails?|failed|broke|shipped|ships|wins?|lost|holds?|means|"
                      r"beats?|costs?|works?|reads?|says?|stays?|keeps?|makes?|gets?|comes|came|"
                      r"shows?|owes?|lands?|drops?|missed|found|left|hides?|moved|sits?|still|"
                      r"changed|exists|stored|carries|prints?|sent|opens?|blocks?|counts?)\b", re.I)
    claims = [h for h in heads if h]
    verbs = sum(1 for h in claims if verb.search(h))
    arts = sum(len(re.findall(r"<%s\b" % t, body, flags=re.I)) for t in ("img", "pre", "table", "svg"))
    shots = len(re.findall(r"<img\b", body, flags=re.I))
    if total < 120:
        return ""
    # ON THE TEMPLATE OR NOT. The counts above passed the old editorial pages
    # (26 Sep: 736 words, 48-word paragraphs, 3 of 5 verb headings) and said
    # nothing about the one thing that was wrong with them. The brief template
    # has a structural signature no editorial page has: the dark needs-you
    # block, the lede, and claim rows as <details>. Absent all three, the page
    # is on something else, and the advisory says so and names the template.
    on_template = ('class="you"' in body and 'class="lede"' in body
                   and ("<details" in body.lower() or 'class="claim' in body))
    # The 25 Sep boxes. A page on the brief shape but drawing its evidence as
    # class="art" boxes predates the 27 Sep blocks; say so, since the shape
    # check alone passes it.
    old_boxes = on_template and 'class="art"' in body and not re.search(r'class="(shot|code|quote|tbl)"', body)
    parts = ["%s words" % "{:,}".format(total)]
    parts.append("longest paragraph %d" % longest)
    if claims:
        parts.append("%d of %d headings carry a verb" % (verbs, len(claims)))
    parts.append("%d artifact%s (%d screenshot%s)" % (arts, "" if arts == 1 else "s",
                                                     shots, "" if shots == 1 else "s"))
    flags = []
    if longest > 150:
        flags.append("a paragraph over 150 words is a wall; break it or move it under its claim")
    elif longest > 80:
        flags.append("target is no paragraph over 80 words")
    if claims and verbs < len(claims) * 0.6:
        flags.append("headings should be claims with a verb, not topics")
    if claims and arts < max(1, len(claims) // 2):
        flags.append("fewer artifacts than claims: a screenshot, the rows, or the diff under each")
    flags += _evidence_flags(body)
    if shots == 0:
        flags.append("no screenshot: if any claim is about a UI, open the browser and shoot it")
    flags += _title_flags(body)
    tpl = ""
    if old_boxes:
        tpl = (" OLD ARTIFACT BOXES: the beige class=\"art\" boxes were replaced on 27 Sep 2026. "
               "A quote gets a left rule, code gets the light neutral panel, a screenshot gets a "
               "hairline with the passage marked and a sentence caption below; labels are captions. "
               "Copy the blocks from the current templates/brief.html and read brief.md, Artifacts.")
    if not on_template:
        import os as _os
        _hp = _os.environ.get("TB_HOOK_PATH") or ""; here = _os.path.dirname(_os.path.realpath(_hp) if _os.path.islink(_hp) else _os.path.abspath(_hp))
        skill = None
        for cand in (_os.path.join(here, "..", "skills", "share-as-page"),
                     _os.path.expanduser("~/.claude/skills/share-as-page")):
            if _os.path.exists(_os.path.join(cand, "templates", "brief.html")):
                skill = _os.path.realpath(cand)
                break
        skill = skill or _os.path.expanduser("~/.claude/skills/share-as-page")
        tpl = (" NOT ON THE BRIEF TEMPLATE: since 25 Sep 2026 a report starts from "
               + _os.path.join(skill, "templates", "brief.html")
               + " (a title that names the subject and the kind of page, a lede that starts with the purpose, a dark needs-you block, one row per claim "
               "with its artifact open under it) and reads "
               + _os.path.join(skill, "references", "brief.md")
               + " first. The worked example is "
               "agents/a8e3f054-8583-45f2-8bc0-3dfe55d47a06/uvape-what-is-different-redone.html.")
    return ("\n\nSHAPE OF THIS PAGE (advisory, not a gate): " + " · ".join(parts) + "."
            + (" " + "; ".join(flags) + "." if flags else " Within target.")
            + tpl
            + " The target and the worked example are in share-as-page/references/brief.md."
            + _one_idea_ask(body)
            + _ste_ask(body))

# ---------------------------------------------------------------------------
# A REPORT THAT WILL NOT WORK, said the moment it is written (30 Sep 2026).
#
# A MacBook session wrote a report with the brief's markup and none of its
# stylesheet, into its project folder (~/ClaudeWork/replay-eval), and opened
# it as a local file: bare Times New Roman, never in the hub. Robert ruled
# the fix is context, not a gate ("that's a context issue not a gate issue"):
# nothing rewrites the page. The agent is told exactly what is wrong and the
# one command that does it right, while it still has the page open, and the
# case is logged so each Mac's hourly report counts it and a machine whose
# agents keep doing it shows up in the fleet check.
import os as _os_p
def _page_problems(path):
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as fh:
            page = fh.read(400000)
    except Exception:
        return []
    in_agents = path.startswith(_os_p.path.expanduser("~/Documents/agents/"))
    brief = 'class="you"' in page and 'class="lede"' in page
    # Ours only (Robert, 30 Sep): in an agent folder, or an intranet: tag,
    # our footer, or the brief's structure. Any other HTML hears nothing.
    ours = (in_agents or brief or "data-tb-agent=" in page
            or bool(re.search(r'<meta\s+name="intranet:', page)))
    if not ours:
        return []
    kinds = []
    # Missing style is judged only on the brief's structure: a page on the
    # editorial template is ours and styled its own way.
    if brief:
        styles = re.findall(r"<style\b[^>]*>.*?</style>", page, flags=re.S | re.I)
        if not any((".you{" in st or ".you {" in st or "--heading:" in st) for st in styles):
            kinds.append("no-house-style")
    if not in_agents:
        kinds.append("outside-agent-folder")
    return kinds

PAGE_PROBLEMS = _page_problems(path)
PAGE_ASK = ""
if PAGE_PROBLEMS:
    why = []
    if "no-house-style" in PAGE_PROBLEMS:
        why.append("it has the brief's structure but not its stylesheet, so it renders as bare HTML")
    if "outside-agent-folder" in PAGE_PROBLEMS:
        why.append("it is outside your agent folder, so the hub never sees it and opening it shows a local file")
    PAGE_ASK = ("\n\nTHIS PAGE WILL NOT WORK: {p}: {w}. Redo it now: run "
                "`hq-page new <slug> --session={o}`, which writes the whole template in your "
                "folder, fill that file, then `hq-page publish <slug> --session={o}`. Do not "
                "rewrite the template's head by hand."
                ).format(p=path, w="; and ".join(why), o=owner)
    # One line per case for the hourly report (RulesReconcile -> the hub).
    try:
        import time as _t
        log_dir = _os_p.path.expanduser("~/Library/Application Support/VoiceDispatch/rules")
        _os_p.makedirs(log_dir, exist_ok=True)
        with open(_os_p.path.join(log_dir, "page-problems.log"), "a") as fh:
            fh.write("%d\t%s\t%s\t%s\n" % (int(_t.time() * 1000), owner, ",".join(PAGE_PROBLEMS), path))
    except Exception:
        pass

SHAPE_ASK = _shape_ask(path)

# PAGE TELEMETRY (24 Oct 2026). Robert: "this should be in our telemetry. we
# should know how many documents are created, what rules each mac is using."
# One JSON line per write of a live page in an agent folder, appended to
# rules/pages.jsonl. The app drains it (PageTelemetry) into the page_published
# event, counting a second write of the same page as a republish. Only counts
# and tokens leave the Mac: the path and brand stay in this local line, and the
# app sends the brand as a salted hash. Drafts and hubs are not pages.
def _record_page_metrics(path):
    try:
        import time as _t
        agents = os.path.realpath(os.path.expanduser("~/Documents/agents"))
        real = os.path.realpath(path)
        rel = os.path.relpath(real, agents)
        parts = rel.split(os.sep)
        if (rel.startswith("..") or len(parts) < 2 or not real.endswith(".html")
                or "_drafts" in parts or parts[-1] == "index.html"
                or not re.fullmatch(r"[0-9a-f-]{8,64}", parts[0])):
            return
        with open(real, "r", encoding="utf-8", errors="ignore") as fh:
            src = fh.read()
        if not re.search(r'<meta\s+name="intranet:', src):
            return
        body = re.sub(r"<(script|style)\b[^>]*>.*?</\1>", " ", src, flags=re.S | re.I)
        def _meta(name):
            m = re.search(r'<meta\s+name="intranet:%s"\s+content="([^"]*)"' % name, src)
            return m.group(1).strip() if m else ""
        found = _ste_flags(body)
        session = parts[0]
        rules = _meta("rules")
        if not rules:
            try:
                with open(os.path.join(os.path.expanduser(
                        "~/Library/Application Support/VoiceDispatch/rules/seen"), session)) as fh:
                    rules = fh.read().strip()
            except OSError:
                rules = ""
        line = {
            "at_ms": int(_t.time() * 1000), "session": session, "path": real,
            "harness": os.environ.get("TB_PAGE_HARNESS") or "unknown",
            "type": _meta("type"), "brand": _meta("brand"),
            "rules": rules if re.fullmatch(r"[0-9a-f]{6,64}", rules or "") else "none",
            "words": len(re.sub(r"<[^>]+>", " ", body).split()),
            "claims": len(re.findall(r'<section class="claim', body)),
            "semicolons": sum(1 for r, _ in found if r == "semicolon"),
            "long_sentences": sum(1 for r, _ in found if r.endswith(" words")),
            "headline_has_verb": not _h1_text(body) or _ste_headline_has_verb(_h1_text(body)),
            "ste_flags": len(found),
        }
        log_dir = os.path.expanduser("~/Library/Application Support/VoiceDispatch/rules")
        os.makedirs(log_dir, exist_ok=True)
        with open(os.path.join(log_dir, "pages.jsonl"), "a") as fh:
            fh.write(json.dumps(line) + "\n")
    except Exception:
        pass

_record_page_metrics(path)

# A misfile is louder than anything else this hook says, because it is the one
# failure that makes the archive assert something untrue about who did the work.
MISFILE_ASK = ("\n\nWRONG DIRECTORY. You wrote this page into agent {other}'s hub "
               "directory, and it is not yours. Your pages belong in "
               "~/Documents/agents/{mine}/ — YOUR full session id, nothing "
               "else.\n\nMove it now:\n"
               "  mv {path} ~/Documents/agents/{mine}/\n\n"
               "Left where it is, the archive says {other} wrote it: that agent's "
               "hub lists it, its footer names {other}, and Discuss with agent "
               "opens the wrong conversation. Two pages did exactly this on "
               "02 Sep and both hubs claimed them."
               ).format(other=misfiled, mine=owner, path=path) if misfiled else ""

if meta == "1":
    # The author column, written by the only thing that knows it.
    #
    # Declared beats inferred, always: if the page already names a session the
    # hook leaves it alone, exactly like the indexer's precedence chain. Only
    # `session` is stamped. `updated` is deliberately NOT, because the footer
    # path below preserves the file's mtime on purpose and the indexer derives
    # `updated` from that mtime, so a stamped copy would be a second source of
    # truth for a fact already kept correctly. `turn` is not stamped either:
    # this hook does not know the turn ordinal, and three earlier mechanisms in
    # this codebase failed by working a fact out of something adjacent. The app
    # knows turns; the stamp can wait for the thing that does.
    try:
        with open(path, "r", encoding="utf-8") as fh:
            page = fh.read()
        if not re.search(r'<meta\s+name="intranet:session"', page):
            tag = '<meta name="intranet:session" content="{}">'.format(owner)
            if "</head>" in page:
                h, _, t = page.partition("</head>")
                out = h + "  " + tag + "\n</head>" + t
            elif re.search(r"<body\b", page):
                out = re.sub(r"(<body\b)", tag + "\n\\1", page, count=1)
            else:
                out = tag + "\n" + page
            import os as _os
            before = _os.stat(path)
            tmp = path + ".tb-meta"
            with open(tmp, "w", encoding="utf-8") as fh:
                fh.write(out)
            _os.replace(tmp, path)
            _os.utime(path, (before.st_atime, before.st_mtime))
    except Exception:
        pass

if stamp == "1":
    # Write it in, once, idempotently. Never fail: a footer is worth less than
    # the file it sits on, so any surprise leaves the page exactly as written.
    try:
        with open(path, "r", encoding="utf-8") as fh:
            page = fh.read()
        # Every AGENT footer goes, not just ours: a page copied from an
        # exemplar inherits the exemplar session's footer, and the copying
        # session then adds its own, which is how one audit page ended up
        # with two footers naming two different sessions (16 Aug). An agent
        # footer is one carrying the discuss link; a page's own colophon has
        # none and is left alone.
        cleaned = re.sub(
            r"<footer\b(?:(?!</footer>).)*?"
            r"(?:data-tb-agent=|tranquilitybase://discuss)"
            r"(?:(?!</footer>).)*?</footer>",
            "", page, flags=re.S)
        if "</body>" in cleaned:
            head, _, tail = cleaned.rpartition("</body>")
            stamped = head + snippet + "\n</body>" + tail
        else:
            stamped = cleaned + "\n" + snippet + "\n"
        if stamped != page:
            import os as _os
            # Keep the file's own mtime. Stamping rewrites the page, and a
            # fresh mtime made it look "just written" to the NEXT hook run,
            # which re-stamped it, which refreshed the mtime again: a page
            # that stayed permanently recent and attached itself to whichever
            # session happened to run a shell command (caught 16 Aug, minutes
            # after the archive fallback shipped).
            before = _os.stat(path)
            tmp = path + ".tb-footer"
            with open(tmp, "w", encoding="utf-8") as fh:
                fh.write(stamped)
            _os.replace(tmp, path)
            _os.utime(path, (before.st_atime, before.st_mtime))
    except Exception:
        pass
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PostToolUse",
        "additionalContext": (
            "The agent footer was stamped into {path} automatically: session "
            "id, Open hub, and Discuss with agent. Do not add another one, and "
            "do not hand-roll a footer of your own on HQ pages."
        ).format(path=path) + MISFILE_ASK + PAGE_ASK + TAG_ASK + SHAPE_ASK,
    }}))
else:
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PostToolUse",
        "additionalContext": context + MISFILE_ASK + PAGE_ASK + TAG_ASK + SHAPE_ASK,
    }}))
PY

exit 0
