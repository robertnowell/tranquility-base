# One start function, and no file that lists open agents

Ruled 14 Nov 2026, on the page `liveness-architecture-review` (review session
8f96df4b, which read the code and changed no file). Robert answered "agree" to
both recommended options. They bind the work that follows the 11 Nov ruling:

> "If I go to interact with them and it's not alive, then it revives it, and
> then sends the message. The user shouldn't have to care about that."

Status: RULED, NOT BUILT. Both rulings apply before the microphone step.

## Ruling 1: every start goes through one function

There is one function that starts the process of an agent that has none. Every
door calls it. Nothing that starts a process is written beside it.

The callers are: the revive tap, Go to Agent, a reply, the open microphone,
and `tbase revive`. The tap keeps only its announcements.

`GoneStart` (the unmerged reply work, commit `e02a9856`) becomes that
function, and `AppDelegate.revive` calls it. The reply code does not merge as
a second copy of the tap.

**Why.** The reply code repeated the tap's gates and missed one of them. Two
doors with two definitions of "gone" is how one of them starts a second
process. Measured in the code on 14 Nov:

- `ResumeGuard.claim` reads only `inFlight`. `ResumeGuard.beginIntent` reads
  `inFlight` and `intents`. `GoneStart` does not call `beginIntent`. So a tap
  followed by a reply can both proceed, and the reply shows a false "Couldn't
  start" card. This is the 21 Sep race again (tapped 13:56:41, claimed later).
- The tap waits 8 s for the process to register. `GoneStart` waits 30 s.
- The tap records `agent_revived`. The reply records
  `reply_started_process`. A falling revive count then proves nothing.
- Only `GoneStart` checks `verifiedCurrent`.
- `GoneStart` refuses a Codex agent with "not a Claude Code session".

**What the one function must have.**

1. The intent reservation: `ResumeGuard.beginIntent` at the door, and
   `isInFlight` for a second caller, which then waits for the first start.
2. The Codex path (`attemptCodexResume`, `adoptRunningCodex`) in place of the
   refusal. Branch on what the harness can do
   (`capabilities.registersWithLiveness`), not on the harness id.
3. One registration wait, used by every caller.
4. One result event, with a `via` field that names the caller.
5. One decision on `verifiedCurrent`, applied to every caller.
6. A failed `ps` scan is "unknown". It never becomes a refusal card.

The shape the review proposed, as the smallest structural correction:
`ensureRunning(id) -> running(pane) | started(pane) | unknown(why) | refused(why)`.

**One hazard measured after the ruling (12 Nov, Claude Code 2.1.322).** A
hand-started agent (`claude`, `claude -c`) never has its session id in its
command line, so the `ps` scan in `ResumeGuard.claim` cannot see it. The
registry listed it in 4 of 4 tries, within 0.38 s of process start. A process
standing on a dialog before it registers could not be reproduced, so that
case is not measured. Before an automatic start, the function looks for a
harness process in the agent's directory that the registry does not list, and
does not start if it finds one.

## Ruling 2: no new file that lists open agents

"Open" stays derived. An agent is open when all three are true:

- its transcript exists,
- the lamp switch files do not say off,
- its last turn is inside the limit (`SessionRow.openFor`).

No step of the plan adds a persisted open-agents record. The record was in
the earlier plan, and this ruling removes it.

**Why.** A second record of the same fact drifts from the first. The grid
change (PR #788, `e3a2ca3b`) shows the derived rule is enough: before it, the
grid after a restart held 8 agents aged 37.7 to 42.0 days. After it, the grid
held 8 agents aged 0.0 to 0.6 days. No new file was needed.

## Not ruled yet. Do not guess these.

- The 7 day limit itself. Release 0.3.1508 uses it as a default.
- The lamp for an agent whose turn a restart stopped. The review recommended
  green.
- What the speech queue does for an agent that has no process.
- Removing the words "revive" and "gone" from what the user sees and hears.

## Repairs owed before the reply change merges

From the page `liveness-progress-audit` (session 8f96df4b):

- The switch is reversed, so the change is off by default.
- A sound plays when a start begins.
- A drill covers the empty grid after 8 or more days.

## Corrections to the record

The 12 Nov page said the grid after a restart draws "newest first". That is
true of which agents are picked (`ProjectLayout.gridRows`). The panel then
draws them in the user's folder order (`ProjectLayout.arrange`).

## Two more rulings, 16 Nov 2026, and one on delivery, 17 Nov 2026

These reached the building session on 17 Nov. They were ruled on a review page
and stayed there for a day, which is the failure the last section of this file
names.

### Ruling 3: 7 days is the limit, and it must be changeable later

Robert: "Yes, 7 days ... sure i guess but i'd like to be able to change at
some point."

`SessionRow.openFor` stays at 7 days. It becomes a stored value that the grid
reads, so he can change it without a code change. No screen is asked for.

### Ruling 4: an agent whose turn a Mac restart stopped wears amber

A restart or shutdown of the Mac while an agent works ends its process in the
middle of a turn. That cannot be prevented in general.

Robert: "if green we wld need to generate summary from the stopped turn which
could be misleading, so i lean amber if we can't avoid", and "we want to make
it easy for user to resume it".

- The lamp is amber. It is not green and not blue.
- The app writes no summary from the unfinished turn. The card states the
  fact: the restart stopped this turn.
- One act resumes it: a reply such as "continue", or a tap. That act starts
  the process through the one start function.
- This applies only where the transcript shows a turn that began and did not
  finish. An agent that was idle at the restart keeps its lamp.

The review first recommended green. Robert's reason against it, that a summary
of half a turn misleads, stands, and the recommendation was withdrawn.

### Ruling 5: the rest of the goal ships in one pull request

Robert, 17 Nov, on a plan of six pull requests: "do it in one pr, make sure it
all fucking works correctly please".

The start function, the reply start, the start at microphone open, the lamp
after a restart, the stored limit, and the removal of the words "revive" and
"gone" land together in pull request 798. Each part keeps its own proof: a
live run for each door, a restart drill for the grid, and a drill or
screenshot for each card and chip.

### Ruling 6: one list, and a lamp that is on or off

Robert, 30 Nov: "there's no notion of like current and former or revived or
not revived. These are just your agents in your sidebar." "we want to get rid
of the past agents screen. Completely, and now we just scroll in our grid."
"all we keep basically is like lamp on, lamp off ... as soon as a new message
comes in, like, obviously that turns the lamp on. But if you get tired of an
agent or whatever, you can turn the lamp off."

- The Past Agents screen leaves the app. The grid is the one list of agents,
  and it scrolls.
- A row never shows whether a process exists. Rule 7 of
  `ruling-three-lamps.md` (14 Sep: greyed out means the process is gone and
  revival is the tap) is withdrawn. Rules 1 to 5 and 8 to 10 stand.
- A finished turn turns the lamp on. The user's click turns it off. Turning a
  lamp off still stops nothing.
- The 18 Aug rule that the grid and the list are two faces of one ordered
  list becomes one face. Rule 8 of `ruling-project-folders.md` (the list
  stays flat) now describes the rows whose lamp is off.

Measured 14 Sep 2026 on the real panel: 201 of the 223 green rows had no live
process, so the lamp already ignored the process for most rows. Measured 30
Nov 2026 (`tbase discover`): 17 of the 17 interactive agents inside the 7-day
window had a process.

### Ruling 7: no lamp turns off by itself, and a restart changes nothing

Robert, 30 Nov, asked whether 7 quiet days turn a lamp off: "no theyu should
not auto turn off -- when computer restarts view should be identical and
functionality identical to before trning off computer". And: "all agents are
alive, even if the process was lost behind the scenes, user experience is
identical".

- No age turns a lamp off. This replaces ruling 3: the 7-day limit and
  `SessionRow.openFor` leave. Rule 6 of `ruling-three-lamps.md` stands as
  written: only the user's click makes a lamp grey.
- After a restart of the Mac the panel shows the same rows, in the same
  order, with the same lamps.
- After a restart every act on a row works as before. The app starts the
  process behind the act, through the one start function.
- Ruling 4 stands until ruled again: a turn in flight at the restart cannot
  be the same after it, and its row wears amber.

Measured 30 Nov 2026: `tbase revive 2f418551` started an agent whose process
the 17 Nov restart had ended, in 8.7 s, live as pid 20078. The 7 days existed
because a row with no process could not answer. It can now.

### Built 30 Nov 2026, in pull request 798

- The Past Agents screen is removed. The grid is one scrolling list: lamps on
  first, then one rule, then lamps off, newest first. The window keeps its
  place when a lamp changes.
- Search is a field over the grid. With no words the grid's rows stay. With
  words the answers take their place. It is not a screen.
- The lamp column reads one fact: on turns off, off turns on.
- The same right-click menu is on every row that can be opened.
- A tap on a row whose turn a restart stopped sends "continue" through the
  reply code, which starts the process (ruling 4).
- End Session ends the process and turns the lamp off. A row does not show a
  process, so ending one alone would change nothing on screen.
- The words revive, resumed, gone and past agents are removed from chips,
  cards and notices.

### Ruling 8: the limit of 200 rows is repaired in pull request 798

Robert, 2 Dec 2026, to the review session (8f96df4b), which asked "Should we
put the query repair into pull request 798?": "sure".

The list of owed turns took the newest 200 rows of every kind before the
filter ran. Measured 1 Dec 2026 on Robert's Mac (page `waiting-filter-audit`):
189 of the 200 were scheduled runs, row 200 was 6.8 days old, and 4 of 15 lit
agents with an owed turn were at ranks 291 to 3047. A lit agent left the list
about 7 days after its last turn, which ruling 7 forbids.

Built 2 Dec: `QueueStore.litWaitingSessions` takes the lamp rule as its
condition. An agent in the on file has no limit. Turns since the first day
are read newest first, and the limit counts only a person's agents. One test
stores 300 scheduled runs after one lit agent. The three lamp files are
written atomically.

### Ruling 9: only Go to Agent opens a terminal

Robert, 2 Dec 2026, in the second live test: "i wuld like to not open the
terminal window whne \"reviving\" an agent, only go to agent shuld open the
temrinal".

- A start of an agent that already exists opens no window. That covers a
  reply, the open microphone, and a tap on a row whose turn a restart stopped.
- A card about such a start says what the pane asks. It does not open the
  pane.
- Go to Agent opens the terminal, as before.
- A new agent is not covered: its launch can still open a window on a
  question that only a person answers (ruled 23 Aug).

Measured 2 Dec in `app.log`: 14 of 33 trust watches ended on "a screen this
launcher does not know" and opened a window. For a resumed agent that screen
is its own finished turn.

Asked the same day and not built: "i would like to pen a new tab not a new
window for every goto agent if possible". Terminal has no script command for
a new tab (measured 18 Aug). See the still-not-ruled list.

### Ruling 10: one window, and Go to Agent changes it

Robert, 9 Dec 2026, asked "How does Go to Agent show an agent?" with three
options (one window, a key press of Command-T, no change): "Sure, I guess. It
seems fine." to the first.

- This app keeps one Terminal window for agents. Go to Agent on an agent
  changes that window to it (`tmux switch-client`) and raises it.
- A window opens only when none is alive: the first time, or after the
  person closed it.
- Whether the window is alive is tmux's answer. The app records the window
  id and the pid of the tmux client when it opens the window
  (`TerminalViewer`), and `tmux list-clients` lists only clients that run.
- A window from before this ruling stays until its agent is asked for or the
  person closes it. It is not adopted, because this app did not record which
  Terminal window it is.
- No tty is matched against Terminal (the rule of 13 Sep stands).

Measured 3 Dec 2026: the Terminal setting that opens new windows as tabs did
not change a window that a script opens (three of three opened as windows).
A key press of Command-T was refused on 18 Aug as brittle and is not built.

### One stopped turn gets one continue

Found 2 Dec 2026 in the second live test, not ruled: five taps in seven
seconds on one amber row sent the word "continue" five times. The start took
27 s, and the row stayed amber for 4 s after the first word arrived. A tap
now sends nothing while the first word is on its way, or within 30 s of its
arrival (`ContinueTaps`).

### Still not ruled

- What the app reads aloud after a restart of the Mac. The building session
  reads nothing: each row shows an unread turn and a tap reads it.
- Which lamps are on when this change ships. Age and the process gave the
  answer until now. The building session keeps the lamps that the grid shows
  lit on that day and starts every other agent off.
- Whether rows whose lamp is off fill a quiet panel up to 8 rows. The building
  session fills it, so the list always has a window to scroll.
- Whether End Session should turn the lamp off, as built, or leave it on.
- Whether a list older than 30 days draws without a search. It does not:
  search reaches every agent, and the list draws 30 days plus every lamp
  that is on.
