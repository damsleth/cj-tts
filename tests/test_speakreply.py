"""python3 -m unittest discover -s tests"""
import importlib.machinery
import importlib.util
import unittest
from pathlib import Path

loader = importlib.machinery.SourceFileLoader("speak_reply", str(Path(__file__).resolve().parent.parent / "speak-reply"))
speak_reply = importlib.util.module_from_spec(importlib.util.spec_from_loader("speak_reply", loader))
loader.exec_module(speak_reply)


class Speakable(unittest.TestCase):
    def test_code_spans_keep_their_words(self):
        self.assertEqual(speak_reply.speakable("Pushed to `main` in both repos, level with `origin`."),
                         "Pushed to main in both repos, level with origin.")

    def test_a_path_keeps_its_last_name(self):
        self.assertEqual(speak_reply.speakable("The change is in `Mac/App.swift` in `~/code/example`."),
                         "The change is in App.swift in example.")

    def test_blocks_and_markup_go(self):
        self.assertEqual(speak_reply.speakable("# Title\n\n**Done.** See [the log](https://example.com/log).\n\n```\ncode\n```"),
                         "Done. See the log.")


if __name__ == "__main__":
    unittest.main()
