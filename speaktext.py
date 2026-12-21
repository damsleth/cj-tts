"""speaktext: text work for speakd, with no model imports.

segments(text)       a line cut into pieces short enough for the models to read cleanly
spoken(text, lang)   the same words as the model should hear them: numbers, times and acronyms spelled out
term(match, say)     one vocabulary term ("MB" is said "megabytes") compiled for spoken()
detect(text)         "en" or "no" for a whole reply
"""

import re

MAX_SEG = 160  # characters; Caramel-2 starts dropping and inventing words on rows much longer than this

# Words that are common in one language and not a word in the other.
NO_WORDS = set("""og ikke jeg det som til med har av den kan skal vil men fra hva hvis også ble være meg deg noe nå hei
    takk er på et vi du de han hun seg sin sitt etter eller når bare må får blir var hadde kunne skulle dette disse
    denne der hvor hvorfor hvordan mye mange litt veldig ingen andre første siden mellom uten mot ved enn kommer
    går gjør sier vet tror ser nei ja oss dem dere din mitt mine fordi derfor allerede fortsatt igjen aldri alltid
    ferdig klar klart feil mangler gjenstår neste forrige dag morgen kveld uke""".split()) - set(
    "bare mine sin var vet".split())  # English words too
EN_WORDS = set("""the and is of that it with this you are have not was be on in your they we he she his but from or
    an will would can could should what which when where who how there their them been has were do does did if
    then than because about into more some any yes my our its these those just also only very still now out up
    as by done next still open due today tomorrow week needs need left ready failed passed fixed added changed
    don doesn didn isn aren wasn weren won wouldn couldn shouldn ll ve re""".split())  # the stems of don't, we're, I'll

SENTENCE_END = re.compile(r"([.!?…]+[\"')\]]*)\s+(?=[\"'(\[]?[A-ZÆØÅ<])")  # "kl. 14" and "17. desember" stay whole
CLAUSE_END = re.compile(r"([,;:–—])\s+")


def detect(text: str, default: str = "en") -> str:
    """Language of a whole reply. A word with æ/ø/å is weak evidence: English replies name Norwegian places."""
    words = re.findall(r"[a-zæøå]+", text.lower())
    no = sum(w in NO_WORDS for w in words) + 0.5 * sum(bool(re.search("[æøå]", w)) for w in words)
    en = sum(w in EN_WORDS for w in words)
    if no == en:
        return default
    return "no" if no > en else "en"


def _pack(parts: list, sep: str = " ") -> list:
    out = []
    for p in parts:
        if out and len(out[-1]) + len(sep) + len(p) <= MAX_SEG:
            out[-1] += sep + p
        else:
            out.append(p)
    return out


def segments(text: str) -> list:
    """Cut a line into pieces of at most MAX_SEG characters: at sentence ends, then clauses, then spaces."""
    text = " ".join(text.split())
    if len(text) <= MAX_SEG:
        return [text] if text else []
    out = []
    for sentence in SENTENCE_END.sub(r"\1\n", text).split("\n"):
        if len(sentence) <= MAX_SEG:
            out.append(sentence)
            continue
        for clause in _pack(CLAUSE_END.sub(r"\1\n", sentence).split("\n")):
            words = [w[i:i + MAX_SEG] for w in clause.split(" ") for i in range(0, len(w), MAX_SEG)]
            out.extend(_pack(words) if len(clause) > MAX_SEG else [clause])
    return _pack(out)


# --- spell-out -----------------------------------------------------------------------------------------------------

ONES = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split()
TENS = "_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()
ORDINALS = """_ first second third fourth fifth sixth seventh eighth ninth tenth eleventh twelfth thirteenth fourteenth
    fifteenth sixteenth seventeenth eighteenth nineteenth twentieth twenty-first twenty-second twenty-third twenty-fourth
    twenty-fifth twenty-sixth twenty-seventh twenty-eighth twenty-ninth thirtieth thirty-first""".split()
MONTHS = "_ January February March April May June July August September October November December".split()
NO_ONES = "null en to tre fire fem seks sju åtte ni ti elleve tolv tretten fjorten femten seksten sytten atten nitten".split()
NO_TENS = "_ _ tjue tretti førti femti".split()
VOWELS = set("AEIOUY")
CURRENCY = {"$": "dollars", "€": "euros", "£": "pounds"}
# Capitals used for emphasis, not acronyms: read them as the word.
CAPS_WORDS = set("""NO OK ON IN IS IT BE TO DO GO SO WE HE ME MY UP US OR IF OF AT BY AS AN AM AND THE NOT ALL BUT FOR YOU
    ARE WAS CAN NOW HAS HAD HER HIS HIM HOW ITS MAY NEW OLD ONE TWO OUR OUT SEE WHO WHY YES YET ANY DID GET GOT LET OFF
    OWN PUT SAY SET TOO USE WAY DAY END FEW BIG BAD ADD""".split())
SYMBOLS = {lang: [(re.compile(p), r) for p, r in zip(
    (r"\s*(?:->|→|=>)\s*", r"\s*&\s*", r"\s*\+\s*", r"\s*=\s*", r"~(?=\d)", r"#(?=\d)", r"@", r"[_/\\|*`]+"), words)]
    for lang, words in {"en": (" to ", " and ", " plus ", " equals ", "about ", "number ", " at ", " "),
                        "no": (" til ", " og ", " pluss ", " er lik ", "omtrent ", "nummer ", " krøllalfa ", " ")}.items()}


def _int_en(n: int) -> str:
    if n < 20:
        return ONES[n]
    if n < 100:
        return TENS[n // 10] + (" " + ONES[n % 10] if n % 10 else "")
    if n < 1000:
        return ONES[n // 100] + " hundred" + (" " + _int_en(n % 100) if n % 100 else "")
    for size, name in ((1_000_000_000, "billion"), (1_000_000, "million"), (1000, "thousand")):
        if n >= size:
            return f"{_int_en(n // size)} {name}" + (" " + _int_en(n % size) if n % size else "")


def _digits_en(s: str) -> str:
    return " ".join(ONES[int(c)] for c in s)


def _bare_en(s: str) -> str:
    """A run of digits: a year, a quantity, or (five digits and up, or a leading zero) an id read digit by digit."""
    n = int(s)
    if len(s) > 4 or (len(s) > 1 and s[0] == "0"):
        return _digits_en(s)
    if len(s) == 4 and 1100 <= n <= 2099 and not 2000 <= n <= 2009 and n % 100:
        return _int_en(n // 100) + (" oh " if n % 100 < 10 else " ") + _int_en(n % 100)
    return _int_en(n)


def _time_en(m: re.Match) -> str:
    h, mi = int(m[1]), int(m[2])
    if h > 23 or mi > 59:
        return m[0]
    minutes = "o'clock" if mi == 0 else ("oh " if mi < 10 else "") + _int_en(mi)
    return f"{_int_en(h)} {minutes}"  # seconds, when given, are dropped


def _date_en(day: str, month: str, year: str, whole: str) -> str:
    d, mo = int(day), int(month)
    if not (1 <= d <= 31 and 1 <= mo <= 12):
        return whole
    return f"{MONTHS[mo]} {ORDINALS[d]}" + (f", {_bare_en(year)}" if year else "")


def _caps_en(m: re.Match) -> str:
    w = m[0]
    if w in CAPS_WORDS or (len(w) > 3 and VOWELS & set(w)):
        return w.lower()  # emphasis, or an acronym people say as a word (NATO, YAML)
    return " ".join(w)   # H T T P


def _decimal_en(whole: str, fraction: str) -> str:
    return f" {whole}" + "".join(" point " + _digits_en(p) for p in fraction.split(".") if p) + " "


def _spoken_en(t: str) -> str:
    t = re.sub(r"\b(\d{1,2}):(\d{2})(?::\d{2})?\b", _time_en, t)
    t = re.sub(r"([$€£])(\d[\d,]*(?:\.\d+)?)", lambda m: f"{m[2]} {CURRENCY[m[1]]}", t)
    t = re.sub(r"\b(\d{4})-(\d{2})-(\d{2})\b", lambda m: _date_en(m[3], m[2], m[1], m[0]), t)
    t = re.sub(r"\b(\d{1,2})\.(\d{1,2})\.(\d{4})\b", lambda m: _date_en(m[1], m[2], m[3], m[0]), t)
    # "17.12" is a date; "19.05 dollars", "12.05%", "10.05s" and "1.10.05" are not.
    t = re.sub(r"(?<![\w.,$€£])(\d{2})\.(\d{2})(?![\w%]|\.\d|\s?%|\s(?:dollars|euros|pounds))",
               lambda m: _date_en(m[1], m[2], "", m[0]), t)
    t = re.sub(r"(\d)\s?%", r"\1 percent", t)
    t = re.sub(r"\b(\d+)(?:st|nd|rd|th)\b",
               lambda m: ORDINALS[int(m[1])] if 0 < int(m[1]) < 32 else _bare_en(m[1]), t, flags=re.I)
    t = re.sub(r"\b(\d{1,3}(?:,\d{3})+)((?:\.\d+)?)\b",
               lambda m: _decimal_en(_int_en(int(m[1].replace(",", ""))), m[2]), t)
    t = re.sub(r"(?<![\d.])(\d+)((?:\.\d+)+)(?!\d)", lambda m: _decimal_en(_bare_en(m[1]), m[2]), t)
    t = re.sub(r"\d+", lambda m: f" {_bare_en(m[0])} " if len(m[0]) < 16 else f" {_digits_en(m[0])} ", t)
    return re.sub(r"(?<![\w'])[A-Z]{2,5}(?![\w'])", _caps_en, t)


def _int_no(n: int) -> str:  # 0-59, enough for clock times
    return NO_ONES[n] if n < 20 else NO_TENS[n // 10] + (NO_ONES[n % 10] if n % 10 else "")


def _time_no(m: re.Match) -> str:
    h, mi = int(m[1]), int(m[2])
    if h > 23 or mi > 59:
        return m[0]
    return _int_no(h) + ("" if mi == 0 else " " + ("null " if mi < 10 else "") + _int_no(mi))


def _spoken_no(t: str) -> str:
    # ponytail: Phonon expands dates, amounts and plain numbers itself; only what it misreads is handled here.
    t = re.sub(r"\b(\d{1,2}):(\d{2})(?::\d{2})?\b", _time_no, t)
    t = re.sub(r"(\d)\s?%", r"\1 prosent", t)
    return re.sub(r"\b[B-DF-HJ-NP-TV-XZ]{2,5}\b", lambda m: " ".join(m[0]), t)  # vowel-less acronyms, letter by letter


# --- vocabulary: how to say what is written, per language -----------------------------------------------------------

LETTER = r"[^\W\d_]"
VOCABULARY_HELP = """\
One term per line: written = spoken. Lines that start with # are notes.
  MB = megabytes          Plain text matches whole words, also right after a number: 89 MB, 89MB, not MBA.
                          Capitals must match when the term has any; a term in lower case matches either.
  " kr" = " kroner"       Quotes keep a space at an edge. A space at the start or end of the written side
                          means "a space must be here": it is not replaced.
  kube* = cube            * stands for the rest of a word.
  /v(\\d+)\\b/ = version \\1  /.../ is a regular expression (Python's), /.../i ignores case; the spoken side
                          may use \\1, \\2 for its groups.
Terms apply from the top, before numbers and acronyms are spelled out. Subtitles keep the written text."""


def term(match: str, say: str):
    """(regex, replacement) for one vocabulary term; ValueError says what is wrong with it."""
    if not match.strip():
        raise ValueError("the written side is empty")
    rx = re.fullmatch(r"/(.+)/(i?)", match)
    try:
        if rx:
            compiled = re.compile(rx[1], re.I if rx[2] else 0)
            compiled.sub(say, "")  # parses the replacement, so a bad \\3 fails here and not in a job
            return compiled, say
        core = match.strip()
        body = r"\w*".join(re.escape(p) for p in core.split("*"))
        # A space at an edge asks for a space there; a letter at an edge must not continue into a longer word.
        before = r"(?<=\s)" if match[0].isspace() else rf"(?<!{LETTER})" if core[0].isalnum() else ""
        after = r"(?=\s)" if match[-1].isspace() else rf"(?!{LETTER})" if core[-1].isalnum() else ""
        return re.compile(before + body + after, 0 if core != core.lower() else re.I), say.strip().replace("\\", r"\\")
    except re.error as exc:
        raise ValueError(f"not a valid pattern: {exc}") from None


def parse_vocabulary(text: str) -> list:
    """(written, spoken) pairs from a vocabulary file; lines that are not terms are skipped."""
    out = []
    for line in text.splitlines():
        m = re.fullmatch(r'\s*("[^"]*"|[^#\s].*?)\s+=\s+("[^"]*"|.*?)\s*', line)
        if m:
            out.append(tuple(v[1:-1] if len(v) > 1 and v[0] == v[-1] == '"' else v for v in m.groups()))
    return out


def format_vocabulary(pairs) -> str:
    def side(v: str) -> str:
        return f'"{v}"' if v != v.strip() or not v or v[0] in '#"' or " = " in v else v
    return "".join(f"{side(m)} = {side(s)}\n" for m, s in pairs)


def spoken(text: str, lang: str, vocabulary=()) -> str:
    """Text as the model should hear it. Pause hints (<p:500>) pass through untouched."""
    out = []
    for part in re.split(r"(<p:\d+>)", text):
        if not re.fullmatch(r"<p:\d+>", part):
            for rx, say in vocabulary:
                part = rx.sub(say, part)
            for rx, sub in SYMBOLS["no" if lang == "no" else "en"]:
                part = rx.sub(sub, part)
            if lang != "no":
                # Caramel-2 garbles a sentence with brackets in it; as an aside between commas it reads cleanly.
                # One by one, not in pairs: a segment can end inside a parenthesis.
                part = re.sub(r"\s*[()\[\]]\s*", ", ", part)
            part = _spoken_no(part) if lang == "no" else _spoken_en(part)
        out.append(part)
    text = re.sub(r"\s+([.,;:!?])", r"\1", " ".join("".join(out).split()))
    return re.sub(r",+(?=[.,;:!?])", "", text).strip(", ")
