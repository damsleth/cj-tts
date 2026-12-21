"""The daemon's HTTP surface, without loading a model or making a sound.

Needs the Caramel-2 venv (CARAMEL_HOME, default ~/code/caramel-2); skipped where that is missing.
"""
import json
import os
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PYTHON = Path(os.path.expanduser(os.environ.get("CARAMEL_HOME", "~/code/caramel-2"))) / ".venv/bin/python"


@unittest.skipUnless(PYTHON.exists(), "no Caramel-2 venv")
class Daemon(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.TemporaryDirectory()
        cls.config = Path(cls.dir.name) / "cj-tts.md"
        cls.config.write_text("# notes stay\nautoplay: headphones\nvolume: 0\n")
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            cls.port = s.getsockname()[1]
        cls.proc = subprocess.Popen([str(PYTHON), str(ROOT / "speakd.py"), "--port", str(cls.port)],
                                    env={**os.environ, "SPEAKD_CONFIG": str(cls.config)}, stderr=subprocess.DEVNULL)
        for _ in range(100):
            try:
                cls.call("GET", "/status")
                return
            except OSError:
                time.sleep(0.1)
        raise RuntimeError("speakd did not start")

    @classmethod
    def tearDownClass(cls):
        cls.proc.kill()
        cls.proc.wait()
        cls.dir.cleanup()

    @classmethod
    def call(cls, method, path, body=None, headers=None):
        req = urllib.request.Request(f"http://127.0.0.1:{cls.port}{path}", method=method,
                                     data=None if body is None else json.dumps(body).encode(),
                                     headers={"Content-Type": "application/json", **(headers or {})})
        try:
            with urllib.request.urlopen(req, timeout=5) as r:
                return r.status, json.load(r)
        except urllib.error.HTTPError as e:
            with e:
                return e.code, json.load(e)

    def test_settings_round_trip_keeps_the_rest_of_the_file(self):
        self.assertEqual(self.call("GET", "/settings")[1]["autoplay"], "headphones")
        code, settings = self.call("POST", "/settings", {"speed": 1.25, "replies": True, "autoplay": "all"})
        self.assertEqual((code, settings["speed"], settings["replies"], settings["autoplay"]), (200, 1.25, True, "all"))
        text = self.config.read_text()
        self.assertIn("# notes stay", text)
        self.assertIn("replies: on", text)
        self.assertEqual(text.count("autoplay:"), 1)

    def test_vocabulary_round_trip_in_a_file_beside_the_settings(self):
        terms = [{"match": " MB", "say": "megabytes"}, {"match": "/v(\\d+)/", "say": "version \\1"}]
        code, state = self.call("POST", "/vocabulary", {"lang": "en", "terms": terms})
        self.assertEqual((code, state["en"], state["no"]), (200, terms, []))
        self.assertEqual(self.call("GET", "/vocabulary")[1]["en"], terms)
        path = Path(state["files"]["en"])
        self.assertEqual(path.parent, self.config.parent)
        self.assertIn('" MB" = megabytes', path.read_text())
        code, body = self.call("POST", "/vocabulary", {"lang": "en", "terms": [{"match": "/(/", "say": "x"}]})
        self.assertEqual(code, 400)
        self.assertIn("term 1", body["error"])
        self.assertEqual(self.call("GET", "/vocabulary")[1]["en"], terms)

    def test_bad_settings_are_refused(self):
        for body in ({"speed": 9}, {"voice": "x"}, {"enabled": "maybe"}, {"nope": 1}):
            self.assertEqual(self.call("POST", "/settings", body)[0], 400, body)

    def test_web_pages_are_refused(self):
        self.assertEqual(self.call("GET", "/status", headers={"Origin": "https://example.com"})[0], 403)
        self.assertEqual(self.call("POST", "/stop", {}, headers={"Host": "example.com"})[0], 403)

    def test_disabled_plays_nothing(self):
        self.call("POST", "/settings", {"enabled": False})
        try:
            self.assertEqual(self.call("POST", "/say", {"lines": [{"text": "Hello."}]}), (200, {"skipped": "disabled"}))
        finally:
            self.call("POST", "/settings", {"enabled": True})

    def model(self, lang):
        return self.call("GET", "/status")[1]["models"][lang]

    def test_a_folder_that_is_no_model_is_refused_and_changes_nothing(self):
        folder = Path(self.dir.name) / "not a model"
        folder.mkdir()
        self.assertEqual(self.call("POST", "/model", {"lang": "en", "model": str(folder)})[0], 202)
        for _ in range(100):  # the generator thread reports through the status
            if self.model("en")["state"] == "unloaded" and self.model("en")["error"]:
                break
            time.sleep(0.05)
        self.assertIn("not Caramel-2 weights", self.model("en")["error"])
        self.assertEqual(self.model("en")["model"], "")
        self.assertNotIn("model_en", self.config.read_text())

    def test_bad_model_requests_are_refused(self):
        for path, body in (("/load", {"lang": "xx"}), ("/unload", {}), ("/model", {"lang": "en", "model": "no model"}),
                           ("/model", {"lang": "en"}), ("/model", {"lang": "en", "model": None}),
                           ("/model", {"lang": "en", "model": "~no-such-user-xyz/weights"}),
                           ("/settings", {"model_en": "/tmp"})):
            self.assertEqual(self.call("POST", path, body)[0], 400, (path, body))

    def test_a_model_path_with_spaces_is_read_back_whole(self):
        before = self.config.read_text()
        self.config.write_text(before + "model_no: /models/My Phonon\nvoice: m  # the male one\n")
        try:
            self.assertEqual(self.model("no")["model"], "/models/My Phonon")
            self.assertEqual(self.call("GET", "/settings")[1]["voice"], "m")  # other keys still read one word
        finally:
            self.config.write_text(before)

    def test_events_open_with_hello(self):
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}/events")
        with urllib.request.urlopen(req, timeout=5) as r:
            self.assertEqual(r.headers.get_content_type(), "text/event-stream")
            event = json.loads(r.readline().decode().removeprefix("data: "))
        self.assertEqual(event["type"], "hello")
        self.assertIn("loaded", event["status"])
        self.assertIn("speed", event["settings"])


if __name__ == "__main__":
    unittest.main()
