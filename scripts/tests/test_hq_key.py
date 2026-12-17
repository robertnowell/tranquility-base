"""Where `hq` and `hq-open` find this Mac's hub key.

Found 9 Dec 2026 (#809): Sign in writes the key to the app's secrets.json and
nowhere else, and neither script read that file. A Mac connected through the
app answered "This Mac is not connected to the hub" to every `hq` command
while it mirrored pages, and its agents could not search. The Mac where the
commands worked had a key file left by the connect script the app replaced.

Each case builds a home directory that holds the key in some places and not
others, runs the real script against a hub on localhost, and reads the key
that arrived. The keychain is a stand-in on PATH, so the answer does not
depend on what the machine running the test holds.
"""
import importlib.machinery
import importlib.util
import json
import os
import stat
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
HQ = ROOT / "skills/bin/hq"
HQ_OPEN = ROOT / "skills/research-hq/scripts/hq-open"

loader = importlib.machinery.SourceFileLoader("hqopen", str(HQ_OPEN))
spec = importlib.util.spec_from_loader("hqopen", loader)
hqopen = importlib.util.module_from_spec(spec)
loader.exec_module(hqopen)


class Hub(BaseHTTPRequestHandler):
    seen = []
    # Every request as (method, path, json body or None), and the answer to give.
    asked = []
    answer = (200, b'{"agents": []}')

    def reply(self, method):
        Hub.seen.append(self.headers.get("authorization", ""))
        length = int(self.headers.get("content-length") or 0)
        sent = self.rfile.read(length) if length else b""
        Hub.asked.append((method, self.path, json.loads(sent) if sent else None))
        status, body = Hub.answer
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply("GET")

    def do_POST(self):
        self.reply("POST")

    def log_message(self, *args):
        pass


class Home:
    """A home directory with the key in the named places, and a keychain that answers as told."""

    def __init__(self, root, port, secrets=None, keychain=None, legacy=None, secrets_raw=None):
        self.root = Path(root)
        (self.root / ".claude").mkdir(parents=True)
        (self.root / ".claude/hq.json").write_text(
            json.dumps({"app": {"base_url": f"http://127.0.0.1:{port}"}}))
        support = self.root / "Library/Application Support"
        if secrets is not None or secrets_raw is not None:
            (support / "VoiceDispatch").mkdir(parents=True)
            text = secrets_raw if secrets_raw is not None else json.dumps(
                {"anthropic-api-key": "not-this-one", "hub-token": secrets})
            (support / "VoiceDispatch/secrets.json").write_text(text)
        if legacy is not None:
            (support / "hq").mkdir(parents=True)
            (support / "hq/token").write_text(legacy + "\n")
        fake = self.root / "bin"
        fake.mkdir()
        script = fake / "security"
        script.write_text("#!/bin/sh\n" + (f'echo "{keychain}"\n' if keychain else "exit 44\n"))
        script.chmod(script.stat().st_mode | stat.S_IEXEC)
        self.env = {"HOME": str(self.root), "PATH": f"{fake}:{os.environ.get('PATH', '')}"}

    def hq(self, extra=None, args=("ask", "1d", "1")):
        Hub.seen.clear()
        Hub.asked.clear()
        env = dict(self.env, HQ_TIMEOUT="5", **(extra or {}))
        return subprocess.run([str(HQ), *args], env=env, capture_output=True, text=True, timeout=30)

    def open_token(self, extra=None):
        env = dict(self.env, **(extra or {}))
        with patch.dict(os.environ, env, clear=True):
            return hqopen.hub_token()


class HubKeyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), Hub)
        cls.port = cls.server.server_address[1]
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def home(self, **where):
        root = tempfile.mkdtemp(prefix="hq-key-")
        self.addCleanup(lambda: subprocess.run(["/bin/rm", "-rf", root]))
        return Home(root, self.port, **where)

    def both(self, home, expect, extra=None):
        """The command sends this key, and hq-open would ask with the same one."""
        ran = home.hq(extra)
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(Hub.seen, [f"Bearer {expect}"])
        self.assertEqual(home.open_token(extra), expect)

    def test_a_mac_connected_through_the_app_is_connected(self):
        # The fault: the key is only where Sign in puts it.
        self.both(self.home(secrets="from-the-app"), "from-the-app")

    def test_the_apps_key_comes_before_the_old_connect_scripts_file(self):
        self.both(self.home(secrets="from-the-app", legacy="from-september"), "from-the-app")

    def test_the_apps_key_comes_before_the_keychain(self):
        self.both(self.home(secrets="from-the-app", keychain="from-the-keychain"), "from-the-app")

    def test_a_key_the_caller_brings_comes_first(self):
        self.both(self.home(secrets="from-the-app", legacy="from-september"), "brought",
                  extra={"HQ_TOKEN": "brought"})

    def test_the_keychain_comes_before_the_old_file(self):
        self.both(self.home(keychain="from-the-keychain", legacy="from-september"), "from-the-keychain")

    def test_the_old_file_still_works_alone(self):
        self.both(self.home(legacy="from-september"), "from-september")

    def test_a_signed_out_app_falls_through_to_the_next_place(self):
        # Signing out writes an empty string, not a missing key.
        self.both(self.home(secrets="", legacy="from-september"), "from-september")

    def test_a_secrets_file_that_is_not_json_falls_through(self):
        self.both(self.home(secrets_raw="{ not json", legacy="from-september"), "from-september")

    def test_the_support_directory_override_is_honoured(self):
        home = self.home(legacy="from-september")
        other = home.root / "elsewhere"
        other.mkdir()
        (other / "secrets.json").write_text(json.dumps({"hub-token": "from-the-override"}))
        self.both(home, "from-the-override", extra={"VOICE_DISPATCH_SUPPORT_DIR": str(other)})

    def test_no_key_anywhere_says_not_connected_and_asks_nothing(self):
        home = self.home()
        ran = home.hq()
        self.assertEqual(ran.returncode, 2)
        self.assertIn("not connected to the hub", ran.stderr)
        self.assertEqual(Hub.seen, [])
        self.assertIsNone(home.open_token())

    def test_the_key_never_reaches_the_output(self):
        ran = self.home(secrets="keep-this-quiet").hq()
        self.assertNotIn("keep-this-quiet", ran.stdout + ran.stderr)


class ShareCommandTests(HubKeyTests):
    """`hq share`: an agent names its own page by session and slug (#811).

    The hub's read API never hands out its own ids, so until 9 Dec 2026 an
    agent asked to share a page could not say which page, and the owner set
    every page's sharing by hand. The command sends exactly what the hub's
    route reads, and a refusal from the hub is a failed command.
    """

    def setUp(self):
        Hub.answer = (200, b'{"ok": true, "visibility": "link", "address": "https://hub.test/d/abc"}')
        self.addCleanup(setattr, Hub, "answer", (200, b'{"agents": []}'))

    def test_a_target_is_a_post_that_names_the_page_and_who_may_read_it(self):
        ran = self.home(secrets="from-the-app").hq(args=("share", "sess-1", "weekly status", "acme.com"))
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(Hub.asked, [("POST", "/api/share",
                                      {"session": "sess-1", "slug": "weekly status", "to": "acme.com"})])
        self.assertEqual(Hub.seen, ["Bearer from-the-app"])
        self.assertIn("https://hub.test/d/abc", ran.stdout)

    def test_no_target_only_reads_who_can_read_it(self):
        ran = self.home(secrets="from-the-app").hq(args=("share", "sess-1", "weekly status"))
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(Hub.asked, [("GET", "/api/share?session=sess-1&slug=weekly%20status", None)])

    def test_a_refusal_from_the_hub_is_a_failed_command_with_the_hubs_words(self):
        Hub.answer = (422, b'{"error": "refused", "detail": "gmail.com is a public email provider"}')
        ran = self.home(secrets="from-the-app").hq(args=("share", "sess-1", "page", "gmail.com"))
        self.assertNotEqual(ran.returncode, 0)
        self.assertIn("public email provider", ran.stdout)

    def test_a_page_the_hub_does_not_have_is_a_failed_command(self):
        Hub.answer = (404, b'{"error": "not_found", "detail": "No page of yours"}')
        ran = self.home(secrets="from-the-app").hq(args=("share", "sess-1", "page", "link"))
        self.assertNotEqual(ran.returncode, 0)
        self.assertIn("No page of yours", ran.stdout)

    def test_a_command_that_names_no_page_asks_the_hub_nothing(self):
        ran = self.home(secrets="from-the-app").hq(args=("share", "sess-1"))
        self.assertEqual(ran.returncode, 2)
        self.assertIn("hq share <session> <slug>", ran.stderr)
        self.assertEqual(Hub.asked, [])

    def test_the_session_start_text_names_the_command_and_its_rule(self):
        hook = (ROOT / "hooks/visual-output-hook.sh").read_text()
        self.assertIn("hq share <session> <slug> link", hook)
        self.assertIn("ONLY when the user asked for that in words", hook)


if __name__ == "__main__":
    unittest.main()
