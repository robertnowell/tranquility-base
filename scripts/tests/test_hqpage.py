import importlib.util
import re
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("hqpage", ROOT / "skills/research-hq/scripts/hqpage.py")
hqpage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hqpage)


class PagePublicationTests(unittest.TestCase):
    def test_disclosures_stop_before_move_or_open_and_keep_live_page(self):
        for markup in ['<details><summary>Claim</summary>Evidence</details>',
                       '<DETAILS open class="claim">Evidence</DETAILS>']:
            with tempfile.TemporaryDirectory() as root:
                hub = Path(root) / "session"
                draft = hub / "_drafts" / "report.html"
                draft.parent.mkdir(parents=True)
                draft.write_text(markup)
                live = hub / "report.html"
                live.write_text("previous publication")
                with patch.object(hqpage, "agents_root", return_value=Path(root)), patch.object(hqpage.subprocess, "run") as opened:
                    self.assertEqual(hqpage.publish("session", "report"), 1)
                    opened.assert_not_called()
                self.assertEqual(draft.read_text(), markup)
                self.assertEqual(live.read_text(), "previous publication")

    def test_sections_and_escaped_code_examples_publish(self):
        with tempfile.TemporaryDirectory() as root:
            draft = Path(root) / "session/_drafts/report.html"
            draft.parent.mkdir(parents=True)
            markup = '<section class="claim"><pre>&lt;details&gt;</pre></section><!-- <details> -->'
            draft.write_text(markup)
            with patch.object(hqpage, "agents_root", return_value=Path(root)), \
                 patch.object(hqpage, "rules_dir", return_value=Path(root) / "rules"), \
                 patch.object(hqpage.subprocess, "run") as opened:
                self.assertEqual(hqpage.publish("session", "report"), 0)
                opened.assert_called_once()
            self.assertFalse(draft.exists())
            self.assertTrue((draft.parent.parent / "report.html").read_text().endswith(markup))

    def test_timeline_words_do_not_trigger_diagram_warning(self):
        source = (ROOT / "hooks/artifact-hook.sh").read_text()
        start = source.index('_DRAWN = ')
        stop = source.index('\n    return flags', start) + len('\n    return flags')
        import re
        namespace = {"re": re}
        exec(source[start:stop], namespace)
        page = '<section class="claim" data-shows="text"><span class="c">Before launch, then after launch.</span><ol><li>Before</li><li>After</li></ol></section>'
        self.assertEqual(namespace['_evidence_flags'](page), [])

    def flags(self, shows, inner):
        import re
        source = (ROOT / "hooks/artifact-hook.sh").read_text()
        start = source.index('_DRAWN = ')
        stop = source.index('\n    return flags', start) + len('\n    return flags')
        namespace = {"re": re}
        exec(source[start:stop], namespace)
        return namespace['_evidence_flags']('<section class="claim" data-shows="%s"><span class="c">A claim.</span>%s</section>' % (shows, inner))

    def test_a_size_an_order_or_a_share_without_a_figure_is_named_and_with_one_is_not(self):
        for shows in ("ranking", "timeline", "share", "status"):
            self.assertEqual(self.flags(shows, "<table><tr><td>1</td></tr></table>"),
                             ['"A claim." shows %s but carries no figure (hq-figure)' % shows])
            self.assertEqual(self.flags(shows, "<svg></svg>"), [])

    def test_shares_as_text_in_a_table_are_named_and_two_are_not(self):
        table = lambda n: "<table><tr><th>Problem</th><th>Drafts</th></tr>" + "".join(
            "<tr><td>P%d</td><td>%d of 12</td></tr>" % (i, i) for i in range(n)) + "</table>"
        self.assertEqual(self.flags("lookup", table(3)), ['"A claim." gives 3 shares as text in a table: hq-figure units draws them'])
        self.assertEqual(self.flags("lookup", table(2)), [])
        self.assertEqual(self.flags("lookup", table(3) + "<svg></svg>"), [])

    def test_results_as_words_against_two_places_are_named_and_a_result_list_is_not(self):
        # The La Belle reports of 11 Nov 2026: a check against desktop and phone, and a Check and Result list.
        grid = lambda n: "<table><tr><th>Check</th><th>Desktop 1440</th><th>Phone 390</th></tr>" + (
            "<tr><td>Quiz opens</td><td>Pass</td><td>Pass. A phone uses the dots.</td></tr>" * n) + "</table>"
        self.assertEqual(self.flags("lookup", grid(3)), ['"A claim." gives 6 results as words in a table: hq-figure grid draws them'])
        self.assertEqual(self.flags("lookup", grid(2)), [])
        self.assertEqual(self.flags("lookup", grid(3) + "<svg></svg>"), [])
        listed = "<table><tr><th>Check</th><th>Result</th></tr>%s</table>" % ("<tr><td>The tile opens its page</td><td>Pass. It showed 48 products.</td></tr>" * 10)
        self.assertEqual(self.flags("lookup", listed), [])

    def test_a_time_column_is_not_named(self):
        # Replay of 11 Nov 2026: this advice sent a send calendar to a time strip, and it read worse.
        table = "<table><tr><th>Task</th><th>Started, UTC</th></tr>%s</table>" % ("<tr><td>T</td><td>04:19</td></tr>" * 3)
        self.assertEqual(self.flags("lookup", table), [])

    def test_a_figure_with_a_table_under_it_is_named_and_alone_it_is_not(self):
        figure, table = '<svg class="hqf"></svg>', "<table><tr><td>Missing</td></tr></table>"
        self.assertEqual(self.flags("share", figure), [])
        self.assertEqual(self.flags("lookup", table), [])
        self.assertEqual(len(self.flags("share", figure + table)), 1)
        self.assertIn("a figure replaces the table", self.flags("share", figure + table)[0])


def _hook_namespace():
    import re
    source = (ROOT / "hooks/artifact-hook.sh").read_text()
    start = source.index('_DRAWN = ')
    stop = source.index('# A REPORT THAT WILL NOT WORK')
    namespace = {"re": re}
    exec(source[start:stop], namespace)
    return namespace


class ProvenanceTests(unittest.TestCase):
    """24 Oct 2026: every page says which rules its session was given, or "none"."""

    def publish_with(self, seen):
        with tempfile.TemporaryDirectory() as root:
            rules = Path(root) / "rules"
            if seen is not None:
                (rules / "seen").mkdir(parents=True)
                (rules / "seen" / "session").write_text(seen + "\n")
            draft = Path(root) / "session/_drafts/report.html"
            draft.parent.mkdir(parents=True)
            draft.write_text('<head><meta name="intranet:session" content="session"></head><p>Body.</p>')
            with patch.object(hqpage, "agents_root", return_value=Path(root)), \
                 patch.object(hqpage, "rules_dir", return_value=rules), \
                 patch.object(hqpage.subprocess, "run"):
                self.assertEqual(hqpage.publish("session", "report"), 0)
            return (Path(root) / "session/report.html").read_text()

    def test_a_page_from_a_session_with_rules_carries_the_version(self):
        page = self.publish_with("3f6d1085bd5e")
        self.assertIn('<meta name="intranet:rules" content="3f6d1085bd5e">', page)
        self.assertIn('<meta name="intranet:app" content="none">', page)

    def test_a_page_from_a_session_without_rules_says_none(self):
        page = self.publish_with(None)
        self.assertIn('<meta name="intranet:rules" content="none">', page)

    def test_restamping_replaces_rather_than_duplicates(self):
        with patch.object(hqpage, "provenance", return_value=("abc123def456", "none")):
            once = hqpage.stamp_provenance('<meta name="intranet:session" content="s">', "s")
            twice = hqpage.stamp_provenance(once, "s")
        self.assertEqual(twice.count("intranet:rules"), 1)


class WritingStandardCheckTests(unittest.TestCase):
    """Both sides, on headlines from the 24 Oct audit: a checker that passes
    everything, or flags everything, is worse than none. Since 5 Dec 2026 the
    title is a name, so the verb test feeds only the telemetry field."""

    def test_the_verb_test_tells_a_fragment_from_a_sentence(self):
        has_verb = _hook_namespace()["_ste_headline_has_verb"]
        for bad in ["Seat, not viewer.", "Four tiers, every cell filled.", "Three built, none live.",
                    "Proven by API, unseen by you.", "Ready for review.", "Backfill, then plan.",
                    "Four fixes, five checks.", "Wave 5 in, holdout set."]:
            self.assertFalse(has_verb(bad), bad)
        for good in ["You are right.", "The rules took hold.", "Gate 3 passes.", "K2 picks the empty metric.",
                     "Half of it still matters.", "We print both numbers, never the gap.",
                     "Repeat the early-bird week.", "Two chips moved.", "The delete cannot fire"]:
            self.assertTrue(has_verb(good), good)

    def test_prose_breaks_are_quoted_and_evidence_is_not_read(self):
        flags = _hook_namespace()["_ste_flags"]
        clean = ('<h1>Two chips moved.</h1><p class="lede">We moved two chips. The tests pass.</p>'
                 '<pre>a; b; c; d; e; f; g; h; i; j; k; l; m; n; o; p; q; r; s; t; u; v</pre>'
                 '<table><tr><td>x; y</td></tr></table>')
        self.assertEqual(flags(clean), [])
        dirty = ('<h1>Four fixes, five checks.</h1>'
                 '<p class="lede">The sync fails; the alert stays green. '
                 'This sentence keeps going well past the twenty word limit because it adds one more clause '
                 'and then another one after that.</p>')
        found = flags(dirty)
        self.assertEqual([rule for rule, _ in found], ["semicolon", "22 words"])

    def test_the_ask_tells_the_agent_to_rewrite_and_never_blocks(self):
        ask = _hook_namespace()["_ste_ask"]('<p class="lede">The sync fails; the alert stays green.</p>')
        self.assertIn("Rewrite these sentences under brief.md, Writing standard, then publish again.", ask)
        self.assertIn('"The sync fails; the alert stays green."', ask)

    def test_a_title_is_a_name_and_is_never_quoted_as_a_broken_sentence(self):
        ns = _hook_namespace()
        page = ('<h1>Nav menu Contentful schema: design proposal</h1>'
                '<p class="lede">Sean asked how the menu fits Contentful. <b>We propose three types.</b></p>')
        self.assertEqual(ns["_ste_flags"](page), [])
        self.assertEqual(ns["_ste_ask"](page), "")


class TitleAndPurposeCheckTests(unittest.TestCase):
    """5 Dec 2026: the title names the subject and the kind of page, and the
    lede starts with the purpose. Both sides, on real titles."""

    LEDE = '<p class="lede">Sean asked how the menu fits Contentful. <b>We propose three types.</b></p>'

    def flags(self, page):
        return _hook_namespace()["_title_flags"](page)

    def test_a_title_that_names_its_page_passes(self):
        for good in ["Nav menu Contentful schema: design proposal",
                     "Page headline rule: cause and proposed fix",
                     "Legendairy SB 646 page: QA report"]:
            self.assertEqual(self.flags("<h1>%s</h1>%s" % (good, self.LEDE)), [], good)

    def test_a_message_headline_is_flagged_for_its_full_stop_and_its_length(self):
        found = self.flags("<h1>Three new navigation types.</h1>" + self.LEDE)
        self.assertEqual(len(found), 1)
        self.assertIn("the title ends in a full stop", found[0])
        found = self.flags("<h1>Two chips moved.</h1>" + self.LEDE)
        self.assertEqual(len(found), 2)
        self.assertIn("the title is 3 words; it is four to nine", found[1])
        long = "A very long title that keeps going well past the nine word limit"
        self.assertIn("the title is 13 words", self.flags("<h1>%s</h1>%s" % (long, self.LEDE))[0])

    def test_a_lede_that_opens_on_the_bold_answer_is_asked_for_its_purpose(self):
        old = '<h1>Nav menu Contentful schema: design proposal</h1><p class="lede"><b>We propose three types.</b> Two decisions wait.</p>'
        found = self.flags(old)
        self.assertEqual(len(found), 1)
        self.assertIn("who the page is for", found[0])

    def test_a_page_with_no_title_and_no_lede_is_not_flagged(self):
        self.assertEqual(self.flags("<p>Plain text.</p>"), [])

    def test_the_scaffold_fills_the_placeholders_the_template_holds(self):
        """hqpage.py replaced an h1 placeholder that the template had dropped, so
        --title filled the tag and left the headline empty."""
        template = (ROOT / "skills/share-as-page/templates/brief.html").read_text()
        source = (ROOT / "skills/research-hq/scripts/hqpage.py").read_text()
        holders = re.findall(r"""["'](<(?:title|h1)><!-- TITLE: .*? --></(?:title|h1)>)["'],""", source)
        self.assertEqual(len(holders), 2)
        for holder in holders:
            self.assertIn(holder, template)


class PageMetricsLineTests(unittest.TestCase):
    """The hook's half of page_published: one line per live page, none for drafts."""

    def run_hook_on(self, home, rel, page):
        import json, os, re
        ns = _hook_namespace()
        source = (ROOT / "hooks/artifact-hook.sh").read_text()
        start = source.index("def _record_page_metrics(path):")
        stop = source.index("\n_record_page_metrics(path)", start)
        ns.update({"os": os, "json": json, "re": re})
        target = Path(home) / "Documents/agents" / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(page)
        with patch.dict(os.environ, {"HOME": home, "TB_PAGE_HARNESS": "codex"}):
            exec(source[start:stop], ns)
            ns["_record_page_metrics"](str(target))
        log = Path(home) / "Library/Application Support/VoiceDispatch/rules/pages.jsonl"
        return [json.loads(l) for l in log.read_text().splitlines()] if log.exists() else []

    PAGE = ('<head><meta name="intranet:session" content="s"><meta name="intranet:type" content="audit">'
            '<meta name="intranet:brand" content="U Vape"></head><h1>Four fixes, five checks.</h1>'
            '<p class="lede">The sync fails; the alert stays green.</p>'
            '<section class="claim" data-shows="text"><span class="c">One claim holds.</span></section>')

    def test_a_live_page_writes_one_line_with_its_counts_and_none_without_a_record(self):
        with tempfile.TemporaryDirectory() as home:
            lines = self.run_hook_on(home, "abcdef12-3456/report.html", self.PAGE)
        self.assertEqual(len(lines), 1)
        line = lines[0]
        self.assertEqual((line["session"], line["harness"], line["type"], line["rules"]),
                         ("abcdef12-3456", "codex", "audit", "none"))
        self.assertEqual((line["claims"], line["semicolons"], line["headline_has_verb"], line["ste_flags"]),
                         (1, 1, False, 1))

    def test_a_page_stamped_with_rules_reports_them(self):
        with tempfile.TemporaryDirectory() as home:
            page = self.PAGE.replace("</head>", '<meta name="intranet:rules" content="3f6d1085bd5e"></head>')
            self.assertEqual(self.run_hook_on(home, "abcdef12-3456/r.html", page)[0]["rules"], "3f6d1085bd5e")

    def test_drafts_and_hubs_are_not_pages(self):
        with tempfile.TemporaryDirectory() as home:
            self.assertEqual(self.run_hook_on(home, "abcdef12-3456/_drafts/report.html", self.PAGE), [])
            self.assertEqual(self.run_hook_on(home, "abcdef12-3456/index.html", self.PAGE), [])


class OneIdeaOneStatementTests(unittest.TestCase):
    """10 Dec 2026: a figure that says the claim's number again, and a sub-line on every row."""

    def ask(self, *rows):
        page = "".join(
            '<section class="claim" data-shows="text"><div class="head"><span class="n">1</span>'
            '<span class="c">%s%s</span><span class="s"><i></i>%s</span></div></section>'
            % (claim, "<em>%s</em>" % sub if sub else "", figure)
            for claim, sub, figure in rows)
        return _hook_namespace()["_one_idea_ask"](page)

    def test_a_figure_that_repeats_the_claim_is_named_with_its_row(self):
        said = self.ask(("Three shorts are public on YouTube.", "", "3 of 3 live"))
        self.assertIn("1 of 1 figures hold only numbers", said)
        self.assertIn('"3 of 3 live" beside "Three shorts are public on YouTube."', said)

    def test_a_figure_that_repeats_the_sub_line_is_named(self):
        said = self.ask(("Email traffic grew about five times.",
                         "GA4 counts 172 engaged email sessions against 36.", "172 against 36"))
        self.assertIn("1 of 1 figures", said)

    def test_a_figure_with_a_number_the_sentence_does_not_say_is_not_named(self):
        self.assertEqual(self.ask(("No post has a response after four and a half hours.", "", "0 of 6")), "")
        self.assertEqual(self.ask(("The November emails drew 28 spam complaints from 122,335 sends.", "", "0.023%")), "")

    def test_distinct_decimal_values_do_not_trigger_a_repeat_warning(self):
        self.assertEqual(self.ask(("No delivery errors occurred.", "", "0.023% complaints")), "")
        self.assertEqual(self.ask(("The worker has 1 GB of memory.", "", "1.9 GB needed")), "")

    def test_equal_decimal_values_still_trigger_a_repeat_warning(self):
        self.assertIn("1 of 1 figures", self.ask(("The error rate is 0.023%.", "", "0.0230%")))
        self.assertIn("1 of 1 figures", self.ask(("The worker has 1 GB of memory.", "", "1.0 GB")))

    def test_a_reference_is_not_a_count_and_a_word_is_not_a_number(self):
        self.assertEqual(self.ask(("Typing on the card erases your draft.", "", "#815 · read from code")), "")
        self.assertEqual(self.ask(("Shopify asks for an identity check.", "", "blocked")), "")
        self.assertEqual(self.ask(("One claim holds.", "", "")), "")

    def test_a_sub_line_on_every_one_of_four_claims_is_named(self):
        rows = [("Claim %s holds." % name, "We read the rows and compared them.", "")
                for name in ("alpha", "beta", "gamma", "delta")]
        self.assertIn("every one of the 4 claims has a sub-line", self.ask(*rows))
        self.assertEqual(self.ask(*rows[:3]), "", "three rows are too few to call a habit")
        small = ('<section class="claim small" data-shows="text"><div class="head"><span class="n">.</span>'
                 '<span class="c">A thing did not change.</span><span class="s"><i class="o"></i></span></div></section>')
        page = "".join('<section class="claim" data-shows="text"><span class="c">%s<em>%s</em></span>'
                       '<span class="s"><i></i></span></section>' % (c, s) for c, s, _ in rows) + small
        self.assertIn("every one of the 4 claims", _hook_namespace()["_one_idea_ask"](page),
                      "the small list has no sub-lines and does not hide the habit")
        rows[2] = ("Claim gamma holds.", "", "")
        self.assertEqual(self.ask(*rows), "", "one row without a sub-line shows a choice was made")

    def test_the_ask_ends_on_the_question_and_a_page_with_no_claims_gets_nothing(self):
        said = self.ask(("Three shorts are public.", "", "3 of 3"))
        self.assertTrue(said.strip().startswith("ONE IDEA, ONE STATEMENT (advisory"))
        self.assertIn("what the reader knows or does after it", said)
        self.assertEqual(_hook_namespace()["_one_idea_ask"]("<p>No claims here.</p>"), "")

    def test_the_empty_template_is_not_named(self):
        template = (ROOT / "skills/share-as-page/templates/brief.html").read_text()
        self.assertEqual(_hook_namespace()["_one_idea_ask"](template), "")

    def test_the_template_and_the_brief_no_longer_ask_for_every_slot(self):
        template = (ROOT / "skills/share-as-page/templates/brief.html").read_text()
        brief = (ROOT / "skills/share-as-page/references/brief.md").read_text()
        shape = (ROOT / "skills/share-as-page/references/shape-context.txt").read_text()
        self.assertNotIn("how, in one line", template)
        self.assertNotIn("Optional one-line reading", template)
        self.assertNotIn("a status dot and one figure", brief + shape)
        for text in (template, brief, shape):
            self.assertIn("ONE IDEA, ONE STATEMENT".lower(), text.lower())


if __name__ == "__main__":
    unittest.main()
