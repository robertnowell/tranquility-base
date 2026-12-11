# Project folders: activity order and explicit pins

## Current ruling: 11 December 2026

Robert reported that moving agents between folders required dragging below
roughly 150 agents and folders. A loose agent then disappeared below every
folder. He rejected a menu for moving between folders already on screen.
He approved this replacement after reviewing the activity-order proposal:

> "individual agents shoudl order by recent activity, imo so should folders,
> excpet pins"

> "pins are fixed order for folders only regardless of activity ... only way
> pins reorder is if i reorder them manually"

- Only folders can be pinned. Pins stay at the top in saved manual order.
  Pinning appends to that section. Dragging a pinned folder changes its order.
- Unpinned folders and loose active agents share recent activity order.
  A folder uses its newest displayed member. Members also sort by activity.
  Lamp urgency still selects the collapsed header's indicator.
- The existing lamp-off history remains flat below the active list. Switching
  a lamp off still removes that agent from its active folder display.
- A visible gap between groups accepts an agent dragged out of a folder.
  The agent follows activity order. The list reveals its resulting position.
- A folder header or any of its members accepts another agent into that folder.
  A short hold on a loose agent makes a folder containing exactly those two.
- During a drag, refreshes wait and the list scrolls at its edges. A text
  preview names the operation before release. Drops outside the list cancel.
- Clicking an agent still opens it. Folder changes retain the existing Undo.

This supersedes rules 1–3 below and the old requirement to reach the loose
section for an extraction. Explicit pins resolve the September conflict:
activity never undoes a manual pin reorder. Session: 01a265f6.

## Historical ruling

**Ruled 29 September 2026**, by voice and by switch: Robert set the three
switches on the mockup page (`agent-project-folders`, session 441562dc) and
said "yes looks great proceed". Nothing earlier ruled on grouping; this adds
to the grid rather than reversing anything.

> *"I just click and drag an agent onto another agent and it becomes, you know,
> goes underneath that folder. That's only for the live grid. The past grid can
> have the chip of the project."*

> *"I guess you just have your projects at the top. And they have their own
> order for the lamps. And they're expanded by default, but you can collapse
> them if you want. And then below that, you would have your other, your
> row-level agents."*

---

## The rules

1. **Folders sit above the loose rows.** No loose row is ever drawn above a
   folder.

2. **Inside a folder, the lamp order is the grid's order, unchanged.**
   `SessionRow.quietRowsLast` runs per folder: green and amber by recency, then
   blue. A lamp turning blue drops to the bottom of its folder, never out of it.
   Read state still never moves a row.

3. **Folders keep the order the user drags them into, and it is sticky.**
   A lamp lighting never moves a folder; only the rows inside it move.
   RE-RULED 29 Sep 2026, the same day, after using it on Dev: *"yes folders
   orders are sticky."* See "Why rule 3 changed" below.

4. **A collapsed folder shows one lamp and a count.** Switch 2, "Lamp and
   count". The header wears its most urgent member's lamp (green or amber, then
   blue) and the number of lit members. Its rows stay hidden: nothing
   uncollapses a folder but the user.

5. **A folder whose agents all finish hides and waits.** Switch 3, "Hide and
   wait". A folder with no member on the grid is not drawn, and is not deleted.
   It goes away only when the user drags its last agent out or deletes it.
   Deleting a folder never ends an agent.

6. **Create by drop.** Dropping a loose agent on the middle of another loose
   agent, and holding, makes a folder of the two. Dropping anywhere on a folder
   joins it; dropping on the loose rows leaves it. Rows are never reordered by
   hand: position is computed.

7. **A fast model names it, and the user can rename it.** Two or three words
   for the most specific thing the agents in the folder share. Never a name
   another folder already wears, and a product or codebase name alone only
   when the agents share nothing narrower. Double-click the name to edit it.

   RE-RULED 11 Nov 2026, on a measurement. This rule read "one or two words,
   naming the project, not the topic", and the namer was told to reuse an
   existing folder name when one fit. Robert: "half the time it just gets
   named Tranquility Base, which is dumb. It should choose just the best two
   or three word name for the unique combination of things that those two
   agents share." All 14 recorded naming calls were read back
   (`model-calls.jsonl`): two folders were named for a directory, three for
   an existing folder that did not fit, and three replies that were not names
   at all were cut to their first two words and kept ("These sessions",
   "Session A:"). The namer is now shown what each agent is working toward,
   is told which names are taken, and a reply that is not one short line is
   refused whole. See `ProjectNamer`.

8. **Past Agents stays one flat list.** Each row carries its folder's chip.
   Reviving an agent returns it to its folder if the folder still exists.

## Why rule 3 changed

Rule 3 first said a folder with a green or amber lamp rises above the others,
chosen on the mockup's switch against the recommendation to keep folders
still. Used on Dev the same afternoon, it collided with the ask to "drag
folders above and below other folders easily": a folder dragged above another
snapped back the moment the other lit up, so the drag could not be trusted.
The observed conflict, not an argument, is what reversed it. It also brings
folders under the 14 Sep ruling that a row which moves is hard to find twice.
