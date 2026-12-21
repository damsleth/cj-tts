"""python3 -m unittest discover -s tests"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from speaktext import MAX_SEG, detect, segments, spoken  # noqa: E402

LONG = ("Two things from the build: the Contoso importer still fails on empty rows and the fix lands on 03.11. "
        "Bob moved the demo in Lillestrøm to 14:15, and the borgermester joins for the last 20 minutes. "
        "Four checks are red for more than 3 days: QRS 40213, the font cache, and Alice's review of the schema.")


class Detect(unittest.TestCase):
    def test_english_with_norwegian_names_is_english(self):
        self.assertEqual(detect(LONG), "en")

    def test_brackets_become_asides_in_english(self):
        self.assertEqual(spoken("The build works (mostly) on every machine.", "en"),
                         "The build works, mostly, on every machine.")
        self.assertEqual(spoken("Alice signed it off (the new lead).", "en"), "Alice signed it off, the new lead.")
        self.assertEqual(spoken("(half of an aside", "en"), "half of an aside")
        self.assertEqual(spoken("Bygget virker (stort sett).", "no"), "Bygget virker (stort sett).")

    def test_norwegian(self):
        self.assertEqual(detect("Hei Kari, klokka er halv tre og strømmingen fungerer nå."), "no")
        self.assertEqual(detect("Ferdig, alt er pushet."), "no")

    def test_contractions_count_as_english(self):
        for text in ("I'm heading to Lillestrøm, don't wait.", "We're going to Ålesund.", "That's mine."):
            self.assertEqual(detect(text), "en", text)

    def test_no_evidence_takes_the_default(self):
        self.assertEqual(detect("Done."), "en")
        self.assertEqual(detect("12345", default="no"), "no")


class Segments(unittest.TestCase):
    def test_short_line_is_untouched(self):
        self.assertEqual(segments("Good morning. <p:200> It is Wednesday."), ["Good morning. <p:200> It is Wednesday."])

    def test_long_line_splits_at_sentences(self):
        parts = segments(LONG)
        self.assertEqual(" ".join(parts), LONG)
        self.assertGreater(len(parts), 1)
        self.assertTrue(all(len(p) <= MAX_SEG for p in parts))
        self.assertTrue(all(p[-1] in ".:," for p in parts), parts)

    def test_abbreviations_and_norwegian_dates_do_not_end_a_sentence(self):
        text = "Møtet er kl. 14 den 17. desember, og " + "det blir et langt møte " * 8 + "til slutt. Neste sak."
        self.assertFalse(any(p.endswith(("kl.", "17.")) for p in segments(text)))

    def test_one_endless_word_still_fits(self):
        parts = segments("see " + "x" * 400 + " for more, " + "and so on " * 20)
        self.assertTrue(all(len(p) <= MAX_SEG for p in parts))
        self.assertEqual("".join(parts).count("x"), 400)

    def test_one_endless_sentence_still_fits(self):
        parts = segments("word " * 120)
        self.assertTrue(all(len(p) <= MAX_SEG for p in parts))
        self.assertEqual(sum(len(p.split()) for p in parts), 120)


class Spoken(unittest.TestCase):
    def test_english_numbers(self):
        for text, want in [
            ("at 09:50", "at nine fifty"), ("at 10:00", "at ten o'clock"), ("at 9:05", "at nine oh five"),
            ("due 17.12.", "due December seventeenth."), ("on 2026-12-18", "on December eighteenth, twenty twenty six"),
            ("QRS 40213", "Q R S four zero two one three"), ("7 days", "seven days"), ("15%", "fifteen percent"),
            ("3.5 GB", "three point five G B"), ("12,500 rows", "twelve thousand five hundred rows"),
            ("the 3rd run", "the third run"), ("in 2005", "in two thousand five"), ("in 1999", "in nineteen ninety nine"),
            ("T3 & omp", "T three and omp"), ("a -> b", "a to b"),
        ]:
            self.assertEqual(spoken(text, "en"), want)

    def test_decimals_and_prices_are_not_dates(self):
        for text, want in [
            ("$19.05", "nineteen point zero five dollars"), ("12.05%", "twelve point zero five percent"),
            ("10.05s", "ten point zero five s"), ("1,234.56", "one thousand two hundred thirty four point five six"),
            ("v1.2.3", "v one point two point three"), ("1,500,000,000", "one billion five hundred million"),
            ("14:30:05", "fourteen thirty"), ("the 42nd", "the forty two"), ("DON'T stop", "DON'T stop"),
        ]:
            self.assertEqual(spoken(text, "en"), want)

    def test_acronyms(self):
        self.assertEqual(spoken("the HTTP PR is NOT done", "en"), "the H T T P P R is not done")
        self.assertEqual(spoken("YAML and JSON", "en"), "yaml and json")

    def test_pause_hints_survive(self):
        self.assertEqual(spoken("Wait <p:500> 2 more", "en"), "Wait <p:500> two more")

    def test_norwegian(self):
        self.assertEqual(spoken("Møtet er 14:30, 15 % ferdig", "no"), "Møtet er fjorten tretti, 15 prosent ferdig")
        self.assertEqual(spoken("kl. 09:05 & HTTP", "no"), "kl. ni null fem og H T T P")


if __name__ == "__main__":
    unittest.main()
