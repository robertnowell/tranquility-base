# Reports that show the point

The reader hears agents by voice and opens about a hundred pages a day. A page is a work instrument, not reading. It has one job: let them find the message in seconds, find what needs them, and check any claim they doubt without reading the rest. Detail exists for trust, not for completeness.

Ruled 25 Sep 2026 after a deep research pass (agent a8e3f054, `2026-09-25-information-design-for-decisions`). The rules below are what the evidence supports; the discipline is what Robert asked for in his own words.

## The shape: three levels, far apart

1. **The head.** Four parts, and each part has one job.
   - **The title names the subject and the kind of page.** "Nav menu Contentful schema: design proposal". Four to nine words, at four times body size, with no full stop. It is a name, not a sentence. Use the name that the reader uses for the subject, then the kind: proposal, plan, QA report, audit, status, runbook, answer. Put a colon between the two when the nouns pile up. Test: in a list of a hundred pages, the title alone says what the page is about and what kind of page it is. The `<title>` tag holds the same words.
   - **The purpose starts the lede.** One or two sentences that say who the page is for and which question or request it answers: "Sean at Cash App asked how the redesigned navigation fits Contentful. This page shows the schema that Coframe proposes, before any PR."
   - **The answer is the bold sentence of the lede.** One sentence with a verb: the finding, the proposal or the request. One more sentence at most.
   - **The dark block** says what needs them, or "nothing to decide".

   Ruled 5 Dec 2026, on a count. From 27 Sep the title was the message in three to six words ("Two chips moved."), because a sentence at 54px over 16px body was called "relatively indistinguished". A message that short dropped its subject: on 5 Dec, 120 of the 141 pages written in four days had a headline that did not hold the first word of their own file name (`page-headline-rule`, agent 592ef6d6). Robert, on a page headed "Three new navigation types.": "what is this supposed to mean to anyone", "I'm often wondering: what's the point?". That page said what it was for only in its description tag, which no reader sees. The size jump stays, smaller: a title of six words does not fit at seven times body size.
2. **The claims.** One row per claim, a full sentence each, with a status dot. A figure and a sub-line are there only when each adds a fact that the sentence does not hold (see One idea, one statement). Read only the rows and the argument survives. Five to seven rows; a second, smaller list for what deliberately did not change.
3. **The artifacts.** Under their claim, never in a separate section, and never collapsed: no accordion, no toggle (ruled 5 Oct 2026; an accordion that starts open hides nothing, and a click on it hides what you were reading). The thing itself: the screenshot, the diff hunk, the raw rows, the literal prompt, or a figure or diagram when the question asks for one. A one-line caption saying what to look at. See Evidence rules below.

Start with `hq-page new <slug> --session=<your full session id>` (add `--brand=NAME` for a brand page). It writes `templates/brief.html` as a draft, `<hub>/_drafts/<slug>.html`, with the session line, the kicker and the `:root` tokens filled in, binds the brand to your session, and refuses to overwrite. Nothing publishes, announces or opens a draft. When the page is finished, `hq-page publish <slug> --session=<id>` moves it to `<hub>/<slug>.html` and opens it; it refuses unfilled placeholders and disclosure markup before moving the draft. Ruled 29 Sep 2026, after an empty scaffold was announced to Robert while its agent waited on a deploy. Use the generated draft as the current markup example. Older published reports can predate the section-only rule; do not copy their disclosure markup.

## The six rules, each with what it rests on

| # | Rule | Evidence | How to check it |
|---|---|---|---|
| 1 | **Verdict first.** The answer is a sentence in the first screen, and it is conclusive. | Cochrane mandated a key-message slot; 80% of summaries still had no conclusion. A slot is not an answer. | Is there an answer, not a box, in the first screen? |
| 2 | **One anchor.** One element is visibly the most important. | Dashboard reading opens on the title 66% of the time; big numbers are visited early, long text late and inconsistently. | Count elements at the largest size. One. |
| 3 | **Claim rows are claims.** Every claim row is a sentence with a verb. The title is not a claim row: it names the page. | Assertion-evidence: sentence headline over visual evidence beat topic headings on comprehension and delayed recall, N=110, p<.01. | Read only the claim rows. Does the argument survive? |
| 4 | **Evidence is the artifact, beside the claim.** The screenshot, the diff, the rows, the prompt. Prose about the evidence is not evidence. | Contiguity is a measured multimedia lever; the trust half is a ruling: "editorial over the data is way less useful than the data itself." | For each claim: a checkable artifact within one screen? Artifact 2, derived table 1, prose 0. |
| 5 | **Encoding fits the task.** Trends as graphs on a common scale, lookups as tables, status as colour plus shape plus label, counts with denominators. | Cognitive fit: graphs win simple trend tasks and lose to tables as tasks get complex. Natural frequencies moved physicians from 10% correct to most correct. | Any trend told in prose? Any bare percentage without its denominator? |
| 6 | **Big jumps in hierarchy.** Three levels; detail attached to its claim, open. No paragraph over 80 words. | Readers scan: 79% scan, 20 to 28% of words get read, half a page only under about 111 words. | Words above the fold; longest paragraph; can every detail be reached from its claim without scrolling? |

Red flags that zero a page whatever else it does: a paragraph over 150 words; a decision that exists only in prose; a chart headed by a topic instead of a finding.

## One idea, one statement, ruled 10 Dec 2026

Robert, 10 Dec, on two claim rows: "it is not amount of information content communicated in a report, it is instead the amount of text used to communicate an idea." "This is about information design, not merely text quantity." An earlier plan set a word budget. A word budget passes every fault below.

The count (`page-text-per-idea`, agent caab57ea): 60 pages from 3 to 10 Dec, 20 agents, 323 claim rows. All 323 had a sub-line and all 323 had a figure, because the template offered both slots and every slot got filled. A claim of 12 words stood in a row of 70 words, artifacts not counted. In 122 rows the figure held only numbers that the sentence beside it already said. In a hand sample of 40 rows, 15 figures added nothing, 8 sub-lines told how the agent worked, 5 rows used a name the page never explained, and 4 sub-lines said the claim again.

**A claim row has one required part, the claim. Every other part earns its place.**

| Part | It is there when | It is absent when |
|---|---|---|
| Figure | It carries a number the claim does not: the denominator, the measure, the exact value behind a round word. | The claim already says the number. "Three shorts are public" with "3 of 3 live" says three twice. Leave the dot alone. |
| Sub-line | It gives a condition or a comparison that changes how the claim reads: "on two of the five stores", "last week the same runs were 8 to 21 hours late". | It says how you worked ("We read each campaign and compared it"), or it says the claim again. How you worked goes in the caption of the artifact, as its source. |
| Sentence under the artifact | It states a consequence that the reader acts on and the artifact cannot show. | It describes the artifact. The caption does that, once. |

**Test each sentence alone.** Ask: after this sentence, what does the reader know or do that they did not before? If the row already says it, delete the sentence. If the answer is "how I got here", move it to a caption or leave it in the record.

**Something that did not happen stays out.** "The watch did not need to start a run" reports that nothing happened. Keep such a sentence only when the lede asked about that thing, or the reader is waiting for it.

**A name you made in the session is a name the reader never heard.** The reader was not in the session. "The watch", "the guard", "case A", "the beat" are your words for a job, a check or a branch of the work. Say what the thing is in plain words ("the job that starts a late run"), or explain it once where it first appears. This is the same rule as Explain every name, applied to your own names.

Two rows, before and after. The first held one fact in about 50 words.

| | Before | After |
|---|---|---|
| Claim | No post has a like, a repost or a quote yet. | No post has a response after four and a half hours. |
| Figure | 0 of 6 with a response | 0 of 6 |
| Sub-line | The posts are four and a half hours old. | none |
| Under it | The echo post shows one reply. That reply is our own credit reply. All six posts went out within 20 seconds, so they sit together in a reader's feed. | none. The reply that is ours belongs in the caption of the screenshot that shows it. The 20 seconds is another idea: a claim of its own if it bears on a decision, and absent if not. |

| | Before | After |
|---|---|---|
| Claim | GitHub started all five scheduled runs on time today. | GitHub started all five scheduled runs within 13 minutes today. |
| Figure | 5 of 5 on time | none |
| Sub-line | The watch did not need to start a run. | From 3 to 9 Dec the same runs started 8 to 21 hours late. |
| Under it | A table of five runs, then the sentence about 3 to 9 Dec. | The table of five runs. |

The page check names two of these faults, because a parser can see them: a figure whose numbers are all in the claim or the sub-line, and a page where every claim has a sub-line. It cannot see a sentence that says nothing or a name nobody explained. Those stay with the writer.

## Artifacts: whitespace first, a rule second, a box only for code

Ruled 27 Sep 2026 after the beige boxes were called "not doing it": the reader could not tell a quote from a table from a code block, and the labels were muted uppercase above a fill the same colour as the page. The evidence (Palmer 1992, NN/g on common region, Material's divider rule, GOV.UK inset text, Primer's diff tokens, the display-polarity studies) is in `2026-09-27-artifact-blocks-contrast/report.md`.

| Artifact | Treatment |
|---|---|
| Any block | Whitespace separates it. A single rule when whitespace is not enough. A filled box only for code, where the boundary means "verbatim". |
| Quote | A 3px left rule and an indent, one size step down, no quotation marks, no fill. Under fifty words. Who, where and when in the caption. |
| Code, diff, raw rows, prompts | Dark text on the light neutral panel (`--panel`), hairline, radius 4. Never dark on light: dark-on-light wins for precision reading in every polarity study. Diff rows use Primer's tints, contrast in the text colour. |
| Screenshot | A hairline, no shadow, no device frame. Never drawn on: to point at a passage, crop to it (`.crop`, `--ar`, `--pos`), so what is shown is what was shot. The image is a link to the live thing it shows. A sentence caption below saying what the crop shows, where, when. |
| Before and after | Two screenshots side by side, captions carrying Before and After, each linked to its source. |
| Diagram | Inline SVG from `hq-diagram`, between hairlines, no box. Only when the draw test passes; see Evidence rules. |
| Figure | Inline SVG from `hq-figure`, between hairlines, no box: bars, unit dots, a time strip or a status grid. One accent for the row that matters, grey for the rest. Only when the fit test passes; see Evidence rules. |
| Table | Hairlines only, title above as the caption, header sentence case at full weight, numbers right-aligned in tabular figures. Stripes only when rows are long. |
| Caption, not label | Every artifact carries a caption below, in a sentence, at full ink. No label bar above. Uppercase tracked mono is for the kicker, the section labels and the status figure, nothing longer. |
| Gap | Plain italic text with a faint left rule, where the artifact would sit. |

Three page rules came with it. The kicker is two items, brand and date; refs and "follows" go in the tail as links. The lede is under 50 words with one bold sentence, after the purpose. Options in the needs-you block are regular weight, one line each; the recommendation is marked with a filled dot and the word, not bolded.

## The screenshot discipline

"Showing is always better than telling. If there's a QA element to this, show it. Open up the browser, take a screenshot." That is a process rule as much as a design one.

- **A claim about a UI carries a screenshot of that UI**, taken this session, labelled with where and when. A change carries a before and an after.
- **A claim about data carries the rows**, verbatim, from the live system, with the call that produced them named.
- **A claim about code carries the hunk**, from the merged diff, with the file and PR named. Mark the load-bearing value.
- **A claim about a prompt carries the prompt**, the literal compiled text, before and after.
- **A login is not a reason to skip it.** For Kopi: `promotions/scripts/render-authed.ts` on `origin/main` signs in as a real user with a Firebase custom token and screenshots any `trykopi.ai` path (`TARGET_URL`, `TARGET_PATH`, `TARGET_EMAIL`, `TARGET_BRAND_ID`, `CLICK_SELECTOR`, `SCROLL_TO`, `TYPE_SELECTOR`). Run it from a worktree that has `node_modules`, on Node 22. Use exact selectors (`text=/^Products$/`); a loose one clicks something else. For local pages: headless Chrome with `--screenshot`. For hub pages: `hq page <session> <slug>`.
- **The only honest gap is a "before" nobody shot at the time.** Say so where the screenshot would sit, and show the nearest raw substitute.
- **Look at what you shot before you embed it.** A crop can miss the popover; a selector can open the wrong panel.

## The page wears the brand it is about

The shape never changes. The skin is one `:root` block, and it belongs to the subject of the page, not to the agent. Ruled 26 Sep 2026.

- **Decide the brand once per session**, from the conversation, at the first page: `hq-theme <session> --brand=NAME`. That binds it; every later `hq-theme <session>` resolves the same brand. A page about you, or about nobody, wears the house theme and takes the agent's ink.
- **An unknown brand falls to the house, and says so.** The header reads `NO THEME ON RECORD FOR 'X', this is the house fallback`. That is a correct page, not a failure.
- **Then do the quick research yourself, and record it.** A Kopi customer has a brand record (`set_active_brand` then `get_context`: `colors.primary`, `colors.textHeading`); a site may declare `theme-color`; a logo gives one or two real colours. `hq-theme --learn=NAME --accent=#hex [--brand=#hex] --from='the source' [--url=…]` writes the row. Colours only: a font the site names is recorded as seen and never applied, because a face without its file renders system sans.
- **Tell the user in one line, do not ask.** "Recorded U Vape from its Kopi brand record, accent #FF6699" or "Coframe declares no colour; its pages stay on the house theme." Permission is not needed; a wrong colour is one `--learn` away from right and the source is on the row.
- **Never invent a token.** The frequency of hexes in a stylesheet is not a brand. If no source gives a colour, the house is the honest answer.

## Writing standard: modified ASD-STE100, ruled 16 Oct 2026

The layout rules above say where words go. This section says how to write them. The spoken updates already follow a modified ASD-STE100 (`contracts/gateway/v1/summary.prompt.txt`, Writing standard). Pages use the same grammar, without the spoken word caps. Robert, 16 Oct: the reports are "honestly sometimes quite hard to follow".

It applies to every sentence you write: the lede, the needs-you block, each claim row, each caption. The title is a name, not a sentence, and follows the rule in The shape. It does not apply to artifacts. Quote code, rows, logs and prompts exactly.

From ASD-STE100:

- **Complete sentences.** Every sentence has a subject and a verb, and keeps its articles. "Wave 5 in, holdout set." is wrong. "We imported wave 5 and kept a holdout." is right. The title is the one exception: it names the page.
- **Short sentences, one idea each.** Twenty words at most. If a sentence holds "and", "so" or "but" between two facts, think about two sentences.
- **Simple tenses, active voice.** Name who did it: "We merged it", "Sunset suppressed them", not "it was merged" or "having been suppressed".
- **No semicolons.** Use a full stop. A colon may introduce a list or an example.
- **One word for one thing.** Choose one name for each thing and keep it on the whole page. If you call it "K2" in the lede, do not call it "the new account" in a claim.
- **No more than three nouns in a row.** "the Sunset-to-K2 hand-off step" becomes "a step that moves people from Sunset to K2".
- **No idioms or metaphors.** Not "the catch", "the payoff", "housekeeping", "closes the loop", "moves the needle". Say the literal fact.
- **Instructions are commands, condition first.** In the needs-you block each option is one action: "If you agree, merge PR 2456." Say what happens next in a second sentence.

Modified for pages:

- **Explain every name the first time.** An account, segment, flow, script or code name gets a few words that say what it is: "K2, the second Klaviyo account". Do this once, where the name first appears on the page, usually the lede. After that, use the bare name. Ruled 16 Oct: explaining it again in every claim row made a test report 41% longer, and half of that growth was the same explanation repeated.
- **Identifiers go in captions and artifacts.** Segment IDs, hashes, file paths and function names are evidence. Keep them out of the title, the lede and the claim rows. The name of the subject is not an identifier: the title uses it.
- **Numbers keep digits.** Give each one a unit and, for a share, its denominator: "646 of 1,311 people".
- **Say why with "because".** When a sentence gives a cause, use the word.
- **Clear references.** "It", "this" and "that" point to a thing named in the same sentence or the sentence before. If not, repeat the name.

Check it before you publish: read each sentence alone. If a reader who missed the turn cannot say who did what, rewrite it.

## What stays out

Methodology, agent counts, source tiers, the order you did the work in, and findings that are true but bear on no decision. They belong in the record (a `report.md` beside the page, or the transcript), not on the page. The page cites the record in one line at the bottom.

## Vocabulary, so the shape is chosen before the writing

Brief (one reader, one decision) · status board (many items, one state each) · annotated chart (one finding, the chart carries it) · small multiples · before/after pair · comparison matrix · postmortem (impact, cause, actions, timeline) · lead plus infobox · table (exact lookups, wins as complexity rises) · checklist · timeline. A report is usually two or three of these stacked, not one long one.

## Editorial patterns, ruled 28 Sep 2026

From the editorial pass (`2026-09-27-editorial-design-patterns`, agent a8e3f054): what newspapers, long-form journalism, postmortems and design-led documentation do that the template did not.

- **Artifacts open, always.** GOV.UK: do not use disclosure for what most readers need; users avoid the control. Nielsen Norman: scrolling beats deciding which heading to click. The eight-claim exception was withdrawn on 5 Oct 2026: claims are sections, not accordions.
- **Text at 720px, evidence at 1000px.** Distill and Tufte hold text near 60 characters and give figures the page. A screenshot inside the text column is a click away from legible.
- **Air between claims; a rule only under the section label.** tufte-css and Distill rule only the coarsest boundary. The number and the space carry the rows.
- **The title is four to nine words and the lede answers it.** The purpose states the question. The bold sentence answers it and carries the number, as Buffett's letters open with the year's gain.
- **Figures line up.** Tabular figures in the status column and in any count (Butterick, grids of numbers).
- **The summary is one declared sentence under 160 characters** (GOV.UK's rule, for the same reason: it is what every index shows).
- **Two weights; tracked capitals only for labels.** Every text token passes 4.5:1 on the house paper and the status dots pass 3:1; a brand paper darker than the house needs the faint token re-measured.
- **A hub is a list, so it takes the postmortem's facts block and the changelog's day headers:** turns, pull requests, pages and last active under the needs-you block; a day header before the first turn of each day; no hairlines between turns.

## Evidence rules, ruled 5 Oct 2026

From three passes (`2026-10-03-diagrams-for-report-evidence`, `2026-10-03-diagram-calibration`, agent a8e3f054) and two replays: ten claims rebuilt with diagrams (four better, four mixed, two worse, and the draw test below accounts for all ten), then four reports rewritten from their agents' raw turns (the evidence improved, and three of the four originals were caught stating something the turn never showed). Robert ruled: ship it, with every number cited and one piece of literal evidence per claim.

**Claims are sections.** `<section class="claim" data-shows="TYPE">`, TYPE one of flow, structure, states, change, ranking, timeline, share, status, screen, versions, lookup, text. Never `<details>`, even with `open`. Before authoring, read this brief and the generated draft in a separate tool call whose contents reach your context. Do not suppress helper output or combine scaffolding, writing and publication. `hq-page publish` refuses disclosures before moving or opening the draft.

**The question decides the artifact.** Ruled 11 Nov 2026, on a count. From 28 Oct to 11 Nov, 794 claims on 118 pages carried no drawn figure, and in a hand sample 7 of 31 claims with evidence put a time, a size or a share in a table (`report-forms-first-principles`, agent 35b77fe6). The test of 5 Oct asked how large the data was, so every small set of numbers became a table. Ask what the reader must see:

| The reader asks | Artifact | Made with |
|---|---|---|
| What does it say, or look like? | Quote, code, raw rows, screenshot | The literal thing |
| What is the exact value? | Table | Hairlines, numbers right |
| How much, and against what limit? | Bars on one scale | `hq-figure`, form `bars` |
| How many of how many? | Unit dots | `hq-figure`, form `units` |
| When, in what order, with what gap? | Time strip | `hq-figure`, form `time` |
| Which passed, and where not? | Status grid | `hq-figure`, form `grid` |
| How do the parts connect? | Diagram | `hq-diagram` |

Three limits stay from 5 Oct. One fact is a sentence: a one-line rule drawn as a decision diamond lost to the sentence. A lookup is a table: nobody compares the cells, they find one. Nothing connected is not a diagram: three parallel sensors drawn as boxes lost to their table. And no agent places a mark by hand; the hand-drawn chart in the replay read backward. The helpers compute every position from the rows.

**Drawing a figure.** `hq-figure spec.json --png look.png > out.svg`. The spec is JSON: a `form` and the rows, exactly as the source gave them; `hq-figure -h` shows each form. Mark the row that matters `"tone": "accent"`; the rest stay grey. It runs the fit test and prints `fit test passes` or `DO NOT SHIP AS DRAWN: why`, exiting 2. Obey it: one value is a sentence, past 12 bars or 8 unit rows is a table, a colliding label is a shorter label or another lane. Bars take a whole (`of`), a limit line, a range, groups and exact columns beside the bar. A time strip cuts a gap far longer than the others and labels it. Look at look.png before embedding it. Use `--width 560` beside a table in a pair.

**A figure never sits above the table it came from.** Replayed on three real reports on 11 Nov 2026 (`figures-replayed`, agent 35b77fe6): five claims were redrawn, and the three that kept a table under the figure grew from 884 to 1,626 pixels. If the table holds a column the figure cannot carry, the figure must carry it (bars take `columns`, a unit row takes a short `note`) or the claim keeps the table and no figure. A schedule that people look a day up in is a table: the send calendar drawn as a time strip was the one redraw that read worse. A time strip is for an order or a gap that the claim itself states. And a caption never names a colour: the page wears its brand and the look picture does not, so say "the marked dots".

**A table of the word Pass is a grid.** Counted on 12 Nov 2026: the first two real reports written after `hq-figure` shipped drew nothing, and held four tables that set a check against places, such as desktop and phone (`status-grid`, agent 35b77fe6). Three more were lists with one result column. Bars, dots and a time strip did not fit them. The reader of a check table asks one thing: which cells are not a pass. Form `grid` takes `columns` and rows of `cells`, each `pass`, `fail`, `open` (nobody ran it) or `na` (it does not apply). A pass is a green check, a fail is a red cross, an open cell is an amber ring and a cell that does not apply is a grey dash. These are the signs a reader already knows: the first version drew a pass as a grey dot, and it read as nothing there. The status colours are fixed and are never the brand accent. A row with a fail or an open cell is bold. A cell takes a `note` of a few words, such as the total it showed. The key under the grid counts each state. It refuses a grid where every cell is the same: that is one sentence and a list. A list with one result column stays a table.

Three limits came from the replay of the same two reports on 12 Nov 2026. The row label says what was checked: if the table holds a column of prose that the labels and notes cannot carry, keep the table and draw no grid. A cell is a pass only when the check passed on the thing the claim names: "passed on an earlier build" is `open` with that note. A count of zero faults, such as "None" in a row of page errors, is a pass with the note. Shorten the notes before the labels.

**Drawing a diagram.** `hq-diagram in.dot --png look.png > out.svg`. Write plain Graphviz dot; the helper adds the house style. Mark the one important node or edge `tone=accent`, a broken part `tone=warn`; label every edge with what it carries or causes. It runs the draw test and prints `draw test passes` or `DO NOT SHIP AS DRAWN: why`, exiting 2. Obey it: redraw (rankdir=TB, shorter labels, split) or use what it names. The limits: one connected graph, a branch, merge or loop, at most 15 boxes, labels at 12px or more in the 700px column (ONS asks 14px for charts; 11.3px read fine in the replay, 9.6px did not), no crossing edges (Purchase 1997: "by far the most important aesthetic"). Look at look.png before embedding it.

**A figure or diagram replaces what it restates.** Its numbers go in its labels, and the table or paragraph it redraws comes out. For an expert reader the same content twice costs time and adds nothing (expertise reversal); every replayed rebuild that stacked a diagram on its table got longer, 35% across ten claims. A table stays only for values the drawing does not carry.

**One piece of literal evidence per claim.** Code, diff, rows, log or prompt: one block, two only when the claim rests on both. The rewrites that quoted everything ran 14% longer than the originals.

**Every number cites its source.** A count or figure in a claim names the row, query or log line it came from, in the caption. Writing from the rows is what caught the overstatements: ten readers that included four test accounts, six pull requests that were seven, a proof tile that was a different file.

**Every image links to the live thing it shows**: the PR, the commit, the file at a commit, the page, the dashboard. Never to the image file. No live address: no link, and the caption says so. Never invent one.

**The page check names breaks**, after every write: a claim typed flow, structure, states or change with no diagram;  a claim typed ranking, timeline, share or status with no figure; a table that holds shares as text; a table that holds six or more results as words against two or more places; a figure with a table under it; an image that links nowhere; a claim with more than two literal blocks; any `<details>`. It advises; `hq-page publish` refuses disclosure markup. A straight timeline remains a list, even when its prose says before or after.

**Measured weekly.** Three to five claims, one comprehension question each, answered from the prose and then with the diagram, plus better, mixed or worse; pooled, and read as a sign test once about twenty are not ties. Not an automated judge: the best model agrees with experts at 0.43 (VisJudge-Bench).

