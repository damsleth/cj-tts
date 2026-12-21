"""speakd: keeps Caramel-2 (English) and Phonon (Norwegian) warm and plays lines on the Mac speakers.

POST /say      {"lines":[{"text","voice","tone","lang"}], "gap":0.4, "interrupt":false, "lang", "source", "reply"}
               -> 202 {"job":n} or 200 {"skipped":"disabled"|"duplicate"}; jobs queue
POST /render   same body plus "out": "/abs/path.wav"; renders into one file, blocks until done -> 200 {"path","seconds"}
POST /stop     stop playback, clear the queue
POST /pause    silence now; POST /resume starts again at the sentence that was cut off
POST /load     {"lang"} load that language's model now; POST /unload {"lang"} frees it -> 202
POST /model    {"lang","model"} switch a language to other weights: a folder, a Hugging Face repo, or "" for the default
GET  /status   {"enabled","speaking","paused","queued","loaded":{"en","no"},"models":{"en","no"},"job"}
GET|POST /settings   the speech settings in ~/.config/cj-skills/cj-tts.md
GET|POST /vocabulary how to say what is written, per language: {"lang","terms":[{"match","say"}]}
GET  /events   server-sent events for a UI: what is being said and when it becomes audible

Each line is cut into segments of a sentence or two and spelled out (speaktext.py) before a model sees it.
/say streams: audio reaches the speakers in 320 ms chunks as the model makes them. Only /render uses best_of and
full mastering. The models unload after --idle seconds without work and reload on the next request.
AGENTS.md has the full API; run this with the Caramel-2 checkout's venv (CARAMEL_HOME, default ~/code/caramel-2).
"""

import argparse
import gc
import itertools
import json
import os
import queue
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import mlx.core as mx
import numpy as np
import soundfile as sf
from scipy.signal import resample_poly

import speaktext

sys.path.insert(0, os.path.expanduser(os.environ.get("CARAMEL_HOME", "~/code/caramel-2")))
from caramel import SAMPLE_RATE, STYLES, CaramelEngine  # noqa: E402

MAX_REQUEST_BYTES = 1_000_000
MAX_LINES = 200
MAX_LINE_CHARS = 2000
PHONON_MODEL = "hf://gradium/phonon-40m-no"
CARAMEL_FILES = ("config.json", "tokenizer.json", "voices.safetensors", "model.safetensors", "vocoder.safetensors")
# Runs in a child, because huggingface_hub reads HF_HUB_OFFLINE once, at import. It looks before it fetches:
# a repo of some other kind of model is refused before its gigabytes are downloaded.
FETCH = """
import json, sys
from huggingface_hub import HfApi, hf_hub_download, snapshot_download
repo, rev, files = sys.argv[1], sys.argv[2] or None, sys.argv[3:]
if files:
    missing = sorted(set(files) - set(HfApi().list_repo_files(repo, revision=rev)))
    if missing:
        sys.exit(f"not Caramel-2 weights: {repo} has no {', '.join(missing)}")
elif not {"flow_lm", "mimi"} & set(json.load(open(hf_hub_download(repo, "config.json", revision=rev)))):
    sys.exit(f"not a Phonon model: the config.json of {repo} describes another kind")
snapshot_download(repo, revision=rev, allow_patterns=files or None)
"""
# The app has no HF token for the gated repo, so read the cache setup fills from a logged-in shell.
os.environ.setdefault("HF_HUB_OFFLINE", "1")
VOICES = {"f": "f", "female": "f", "caramel-2-female": "f", "m": "m", "male": "m", "caramel-2-male": "m"}
CARAMEL_VOICES = {"f": "caramel-2-female", "m": "caramel-2-male"}
PHONON_VOICES = {"f": "Hanne", "m": "Morten"}
PHONON_EDGE = 16  # input samples of context the streaming resampler keeps on each side of a chunk
SEGMENT_GAP = 0.15  # seconds between the segments of one line; the request's gap separates lines
DUPLICATE_WINDOW = 600  # seconds a source's last reply is remembered
TMP = Path(tempfile.gettempdir()) / "speakd"
CONFIG = Path(os.environ.get("SPEAKD_CONFIG") or Path.home() / ".config/cj-skills/cj-tts.md")
# An app's PATH lacks Homebrew, hence the fallback.
FFPLAY = [shutil.which("ffplay") or "/opt/homebrew/bin/ffplay", "-stats", "-nodisp", "-autoexit", "-loglevel", "error",
          "-f", "f32le", "-sample_rate", str(SAMPLE_RATE), "-ch_layout", "mono"]
PLAYER_CLOCK = re.compile(rb"\s*(nan|-?\d+\.\d+)\s+M-A")  # ffplay -stats: the position of the audio being heard
# shortcut: one fixed gain lifts raw vocoder output (about -20 LUFS) to near the -16 LUFS /render masters to;
# master per line if loudness drifts audibly between lines.
GAIN = {"en": 10 ** (4 / 20), "no": 10 ** (5 / 20)}  # Phonon's raw output is about -23 dBFS RMS, 3 dB quieter


def log(msg: str):
    print(f"{time.strftime('%H:%M:%S')} {msg}", file=sys.stderr, flush=True)


# --- settings: "key: value" lines in CONFIG, read on every request so hand edits apply at once ---------------------

def _flag(v):
    if v in (True, "on"):
        return True
    if v in (False, "off"):
        return False
    raise ValueError("must be on or off")


def _choice(*allowed):
    def parse(v):
        if v not in allowed:
            raise ValueError(f"must be one of {', '.join(allowed)}")
        return v
    return parse


def _speed(v):
    if isinstance(v, bool) or not 0.5 <= float(v) <= 2.0:
        raise ValueError("must be 0.5 to 2.0")
    return round(float(v), 2)


def _volume(v):
    if isinstance(v, bool) or not 0 <= int(v) <= 100:
        raise ValueError("must be 0 to 100")
    return int(v)


def _model_spec(v):
    """A model location: "" for the default, hf://owner/name[@revision], or an absolute path."""
    if not isinstance(v, str):  # a missing or null model must not mean "the default"
        raise ValueError("must be a string")
    v = v.strip()
    if not v:
        return ""
    if re.search(r"[\x00-\x1f]", v):
        raise ValueError("must be one line")
    if v[0] in "/~":
        try:
            return str(Path(v).expanduser())
        except RuntimeError:  # ~nobody
            raise ValueError("names a home folder that does not exist") from None
    m = re.fullmatch(r"(?:hf://|(?:https?://)?(?:www\.)?huggingface\.co/)?([\w.-]+/[\w.-]+?)"
                     r"(?:@([\w.-]+)|/(?:tree|blob|resolve)/([\w.-]+)(?:/.*)?)?/?", v)
    if not m:
        raise ValueError("must be a Hugging Face repo (owner/name or its URL) or an absolute path")
    return f"hf://{m[1]}" + (f"@{m[2] or m[3]}" if m[2] or m[3] else "")


SETTINGS = {  # key: (default, parser)
    "enabled": (True, _flag),
    "replies": (False, _flag),
    "autoplay": ("all", _choice("all", "headphones", "none")),
    "language": ("auto", _choice("auto", "en", "no")),
    "voice": ("f", _choice("f", "m")),
    "speed": (1.0, _speed),
    "volume": (100, _volume),
    "model_en": ("", _model_spec),  # written by POST /model, after the model has loaded and spoken
    "model_no": ("", _model_spec),
}
SETTING_LINE = re.compile(rf"^({'|'.join(SETTINGS)}):[ \t]*(.*)$", re.M)
SETTINGS_LOCK = threading.Lock()


def load_settings() -> dict:
    out = {k: d for k, (d, _) in SETTINGS.items()}
    try:
        text = CONFIG.read_text()
    except OSError:
        return out
    for key, raw in reversed(SETTING_LINE.findall(text)):  # the first line of a repeated key wins, as in save
        if not key.startswith("model_"):  # a path may hold spaces; the other values are one word
            raw = (raw.split() or [""])[0]
        try:
            out[key] = SETTINGS[key][1](raw)
        except ValueError:
            pass  # a bad hand edit keeps the default
    return out


def save_settings(changes: dict) -> dict:
    """Validate and write changes; raises ValueError naming the bad key."""
    parsed = {}
    for key, value in changes.items():
        if key not in SETTINGS:
            raise ValueError(f"unknown setting {key}")
        try:
            parsed[key] = SETTINGS[key][1](value)
        except (ValueError, TypeError) as exc:
            raise ValueError(f"{key} {exc}") from None
    with SETTINGS_LOCK:
        text = CONFIG.read_text() if CONFIG.is_file() else "# cj-tts: local overlay\n"
        for key, value in parsed.items():
            if value == "":  # back to the default model: no line
                text = re.sub(rf"^{key}:.*\n?", "", text, flags=re.M)
                continue
            line = f"{key}: {'on' if value is True else 'off' if value is False else value}"
            text, n = re.subn(rf"^{key}:.*$", lambda _: line, text, count=1, flags=re.M)  # a path is not a template
            if not n:
                text = text.rstrip("\n") + f"\n{line}\n"
        target = CONFIG.resolve()  # write through a dotfiles symlink, not over it
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.with_name(target.name + ".tmp")
        tmp.write_text(text)
        tmp.replace(target)
    return load_settings()


# --- vocabulary: how to say what is written, one file per language beside CONFIG, read again when it changes --------

VOCABULARY_CACHE = {}


def vocabulary_path(lang: str) -> Path:
    return CONFIG.with_name(f"{CONFIG.stem}.vocabulary.{lang}.txt")


def read_vocabulary(lang: str) -> list:
    try:
        return speaktext.parse_vocabulary(vocabulary_path(lang).read_text())
    except OSError:
        return []


def vocabulary(lang: str) -> list:
    """The language's terms compiled for speaktext.spoken(). A term that does not compile is skipped, never a job."""
    try:
        stamp = vocabulary_path(lang).stat().st_mtime_ns
    except OSError:
        return []
    if VOCABULARY_CACHE.get(lang, (None,))[0] != stamp:
        terms = []
        for match, say in read_vocabulary(lang):
            try:
                terms.append(speaktext.term(match, say))
            except ValueError as exc:
                log(f"vocabulary {lang}: {match!r} skipped, {exc}")
        VOCABULARY_CACHE[lang] = (stamp, terms)
    return VOCABULARY_CACHE[lang][1]


def write_vocabulary(lang: str, pairs: list):
    notes = [f"Speakd vocabulary, {'Norwegian' if lang == 'no' else 'English'}: how to say what is written.",
             *speaktext.VOCABULARY_HELP.splitlines(),
             "Speakd's settings edit this file too, and keep only these notes and the terms."]
    with SETTINGS_LOCK:
        target = vocabulary_path(lang).resolve()  # write through a dotfiles symlink, not over it
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.with_name(target.name + ".tmp")
        tmp.write_text("".join(f"# {n}".rstrip() + "\n" for n in notes) + "\n" + speaktext.format_vocabulary(pairs))
        tmp.replace(target)


def save_vocabulary(lang, terms):
    """Validate and write one language's terms; raises ValueError naming the bad term."""
    if lang not in ("en", "no"):
        raise ValueError("lang must be en or no")
    if not isinstance(terms, list) or len(terms) > 500:
        raise ValueError("terms must be a list of at most 500")
    pairs = []
    for n, t in enumerate(terms, 1):
        if not (isinstance(t, dict) and isinstance(t.get("match"), str) and isinstance(t.get("say"), str)):
            raise ValueError(f"term {n} needs match and say strings")
        if re.search(r'["\n]', t["match"] + t["say"]):
            raise ValueError(f"term {n} ({t['match']}): no double quotes or line breaks")
        try:
            speaktext.term(t["match"], t["say"])
        except ValueError as exc:
            raise ValueError(f"term {n} ({t['match']}): {exc}") from None
        pairs.append((t["match"], t["say"]))
    write_vocabulary(lang, pairs)


def vocabulary_state() -> dict:
    for lang in ("en", "no"):
        if not vocabulary_path(lang).exists():  # so there is a file to open, with the notes on how to write one
            write_vocabulary(lang, [])
    return {**{lang: [{"match": m, "say": s} for m, s in read_vocabulary(lang)] for lang in ("en", "no")},
            "files": {lang: str(vocabulary_path(lang)) for lang in ("en", "no")}}


class Hub:
    """Fan-out of events to the /events subscribers."""

    def __init__(self):
        self.subs = set()
        self.lock = threading.Lock()

    def subscribe(self) -> queue.Queue:
        q = queue.Queue(maxsize=1000)
        with self.lock:
            self.subs.add(q)
        return q

    def unsubscribe(self, q):
        with self.lock:
            self.subs.discard(q)

    def emit(self, type_: str, **fields):
        data = json.dumps({"type": type_, **fields})
        with self.lock:
            for q in list(self.subs):
                try:
                    q.put_nowait(data)
                except queue.Full:  # a stuck client; its handler notices the closed socket on the next ping
                    self.subs.discard(q)


class Player:
    """One ffplay fed raw samples on stdin. ffplay takes 0.3 to 1.1 s to open the audio device, differently each
    time, so `offset` (the wall-clock time at which sample 0 is heard) is read from its own clock, not guessed."""

    def __init__(self, speed: float, volume: int, on_start):
        cmd = FFPLAY + ["-volume", str(volume)] + (["-af", f"atempo={speed}"] if speed != 1 else []) + ["-i", "-"]
        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
        self.offset = None
        self.on_start = on_start
        threading.Thread(target=self._read_clock, daemon=True).start()

    def _read_clock(self):
        buf = b""
        while chunk := self.proc.stderr.read(64):
            *rows, buf = re.split(rb"[\r\n]", buf + chunk)
            for row in rows:
                m = PLAYER_CLOCK.match(row)
                if m and m[1] != b"nan":
                    started, self.offset = self.offset is not None, time.time() - float(m[1])
                    if not started:
                        self.on_start()
                elif not m and row.strip() and b"fd=" not in row and b"\x1b" not in row:  # not a stats row
                    log(f"ffplay: {row.decode(errors='replace').strip()}")

    def end(self):
        self.proc.kill()
        try:
            self.proc.stdin.close()
        except OSError:
            pass
        self.proc.wait()


class Speaker:
    def __init__(self, idle: float):
        self.idle = idle
        self.hub = Hub()
        self.jobs = queue.Queue()   # job dicts; "render" None means play
        self.lock = threading.Lock()
        self.epoch = 0              # bumped by stop(); a job from an older epoch is dropped
        self.waiting = {}           # job id -> job, accepted for playback and not yet started
        self.current = None         # the job being played, with "index" of the segment in the model
        self.replies = {}           # source -> (text, time) of its last reply
        self.ids = itertools.count(1)
        self.models = {"en": None, "no": None}  # CaramelEngine, ptts.TTS; owned by the generator thread
        self.busy = {"en": "", "no": ""}        # "downloading", "loading" or "unloading" while a model request runs
        self.errors = {"en": "", "no": ""}      # why the last model request failed
        self.player = None
        self.paused_at = None
        self.pause_pos = 0.0        # seconds of the player's audio that had been heard when it was paused
        self.pauses = 0             # count of pause() calls, so a job can tell a pause from a dead player
        self.wake = threading.Event()  # set by resume() and stop() for a paused job
        self.cps = {"en": 15.0, "no": 15.0}  # characters per second of speech, learned as it speaks
        TMP.mkdir(parents=True, exist_ok=True)
        threading.Thread(target=self._generate_loop, daemon=True).start()

    # --- requests ---------------------------------------------------------------------------------------------------

    def say(self, job: dict, interrupt: bool) -> dict:
        if not load_settings()["enabled"]:
            return {"skipped": "disabled"}
        text = " ".join(s["text"] for s in job["segments"])
        if interrupt:
            self.stop()
        with self.lock:
            if job["reply"]:
                last = self.replies.get(job["source"])
                if last and last[0] == text and time.time() - last[1] < DUPLICATE_WINDOW:
                    return {"skipped": "duplicate"}
                self.replies[job["source"]] = (text, time.time())
                for old in [j for j in self.waiting.values() if j["reply"] and j["source"] == job["source"]]:
                    del self.waiting[old["id"]]  # the newer reply from the same session replaces it
            job.update(id=next(self.ids), epoch=self.epoch, render=None)
            self.waiting[job["id"]] = job
            self.jobs.put(job)
        log(f"job {job['id']} from {job['source'] or '?'} ({job['segments'][0]['lang']}): {text[:70]!r}")
        self._status_changed()
        return {"job": job["id"]}

    def render(self, job: dict, best_of: int, out: Path) -> float:
        done, result = threading.Event(), {}
        with self.lock:
            job.update(id=next(self.ids), epoch=self.epoch, render=(out, done, result), best_of=best_of)
            self.jobs.put(job)
        done.wait()
        if "error" in result:
            raise RuntimeError(result["error"])
        return result["seconds"]

    def stop(self):
        with self.lock:
            self.epoch += 1
            self.waiting.clear()
            ops = []
            while True:
                try:  # the generator thread takes jobs without this lock, so empty() proves nothing
                    job = self.jobs.get_nowait()
                except queue.Empty:
                    break
                if "op" in job:
                    ops.append(job)  # a model request is not speech: it outlives a stop
                elif job["render"]:  # release the waiting /render request
                    job["render"][2]["error"] = "stopped"
                    job["render"][1].set()
            for job in ops:
                self.jobs.put(job)
            if self.player:
                self.player.proc.kill()
            self.paused_at = None
            self.wake.set()
        self.hub.emit("stopped")
        self._status_changed()

    def pause(self):
        """ffplay cannot hold its place (stopped with SIGSTOP it skips ahead on SIGCONT), so pausing ends the
        player and resume() starts a new one at the segment that was being heard."""
        with self.lock:
            p = self.player
            if self.current is not None and self.paused_at is None and p and p.proc.poll() is None:
                self.pauses += 1
                self.paused_at = time.time()
                self.pause_pos = self.paused_at - p.offset if p.offset is not None else 0.0
                self.wake.clear()
                p.proc.kill()
                self.hub.emit("paused")
        self._status_changed()

    def resume(self):
        with self.lock:
            if self.paused_at is not None:
                shift, self.paused_at = time.time() - self.paused_at, None
                self.wake.set()
                self.hub.emit("resumed", shift=round(shift, 3))
        self._status_changed()

    def model_op(self, op: str, lang: str, spec: str = ""):
        """Queue a load, unload or model change for the generator thread; the outcome arrives in the status.
        Raises ValueError on bad input and RuntimeError while that language's last request still runs."""
        if lang not in self.models:
            raise ValueError("lang must be en or no")
        path = Path(spec)
        if path.is_absolute() and path.is_file() and not (lang == "no" and path.name == "config.json"):
            spec = str(path.parent)  # a file picked inside the model's folder
        fetch = op == "model" and spec.startswith("hf://")
        with self.lock:
            if self.busy[lang]:
                raise RuntimeError(f"still {self.busy[lang]} the {lang} model")
            self.busy[lang] = "downloading" if fetch else "unloading" if op == "unload" else "loading"
            self.errors[lang] = ""
        self._status_changed()
        job = {"op": op, "lang": lang, "spec": spec, "render": None}
        if not fetch:
            return self.jobs.put(job)

        def download():  # not on the generator thread: speech goes on meanwhile
            # shortcut: the whole repo, no progress. Fetch only the files the runtime reads if repos grow large.
            repo, _, rev = spec[5:].partition("@")
            try:
                r = subprocess.run([sys.executable, "-c", FETCH, repo, rev, *(CARAMEL_FILES if lang == "en" else ())],
                                   env={**os.environ, "HF_HUB_OFFLINE": "0"}, capture_output=True, text=True)
                why = "" if r.returncode == 0 else "the download was stopped" if r.returncode < 0 else \
                    (r.stderr.strip().splitlines() or ["download failed"])[-1]
            except OSError as exc:
                why = f"could not start the download: {exc}"
            if re.search(r"gated|restricted|log in|password|401|403", why, re.I):
                # The app gives this daemon no Hugging Face token; a logged-in shell fills the same cache.
                why += f" Run `hf download {repo}` in a logged-in shell, then choose the model again."
            if why:  # the load still gets its try: the repo may be in the cache already
                job["fetch_error"] = why
            self.busy[lang] = "loading"
            self.jobs.put(job)  # first: the job is what clears busy
            self._status_changed()
        threading.Thread(target=download, daemon=True).start()

    def status(self) -> dict:
        job, settings = self.current, load_settings()
        return {
            "enabled": settings["enabled"],
            "speaking": job is not None,
            "paused": self.paused_at is not None,
            "queued": len(self.waiting),
            "loaded": {lang: m is not None for lang, m in self.models.items()},
            "models": {lang: {"model": settings[f"model_{lang}"], "error": self.errors[lang],
                              "state": self.busy[lang] or ("loaded" if m is not None else "unloaded")}
                       for lang, m in self.models.items()},
            "job": job and {"job": job["id"], "source": job["source"], "lang": job["segments"][0]["lang"],
                            "voice": job["segments"][0]["voice"], "text": job["segments"][job.get("index", 0)]["text"]},
        }

    def _status_changed(self):
        self.hub.emit("status", status=self.status())

    # --- generation: MLX arrays belong to the thread that made them, so this thread alone loads, runs and frees the models

    def _generate_loop(self):
        last_used = time.monotonic()
        while True:
            try:
                job = self.jobs.get(timeout=5)
            except queue.Empty:
                if any(m is not None for m in self.models.values()) and time.monotonic() - last_used > self.idle:
                    self.models = dict.fromkeys(self.models)
                    gc.collect()
                    mx.clear_cache()
                    log(f"unloaded after {self.idle:.0f}s idle, active memory {mx.get_active_memory() / 1e9:.2f} GB")
                    self._status_changed()
                continue
            if "op" in job:
                self._op(job)
            elif job["render"]:
                self._render(job)
            else:
                with self.lock:
                    if self.waiting.pop(job["id"], None) is None:
                        continue  # stopped, or replaced by a newer reply
                self._play(job)
            last_used = time.monotonic()

    def _op(self, job: dict):
        op, lang, spec = job["op"], job["lang"], job["spec"]
        try:
            if op == "load":
                self._model(lang)
            elif op == "unload":
                self.models[lang], self.errors[lang] = None, ""
            else:
                model = self._build(lang, spec)
                # Say a word with both voices: weights that lack them must fail here, not in the middle of a reply.
                for voice in "fm":
                    for _ in self._stream({"lang": lang, "say": "Hi.", "voice": voice, "tone": "normal"}, model):
                        pass
                settings = save_settings({f"model_{lang}": spec})  # before the swap: a file that cannot be written fails it
                self.models[lang], self.errors[lang] = model, ""  # also an error a job left meanwhile
                self.hub.emit("settings", settings=settings)
            gc.collect()
            mx.clear_cache()
            log(f"{lang} model: {op} {spec}".rstrip())
        except Exception as exc:  # the model that was there stays, and so does the setting
            self.errors[lang] = " ".join(str(job.get("fetch_error") or exc).split())[:400]  # the download's reason is the cause
            log(f"{lang} model: {op} {spec} failed: {self.errors[lang]}" + (f" ({exc})" if "fetch_error" in job else ""))
        self.busy[lang] = ""
        self._status_changed()

    def _build(self, lang: str, spec: str):
        """Load the model `spec` names ("" is the default); raises with a message meant for the user."""
        if lang == "en":
            if not spec:
                return CaramelEngine()
            if spec.startswith("hf://"):
                from huggingface_hub import snapshot_download
                repo, _, rev = spec[5:].partition("@")
                spec = snapshot_download(repo, revision=rev or None, local_files_only=True)
            missing = [f for f in CARAMEL_FILES if not (Path(spec) / f).is_file()]
            if missing:  # also what a folder macOS keeps this daemon out of looks like
                raise ValueError(f"not Caramel-2 weights: cannot read {', '.join(missing)} in {spec}")
            return CaramelEngine(Path(spec))
        import ptts  # only Norwegian needs it
        ptts.set_num_threads(4)  # the one-thread-per-core default is slower for a single stream
        model = ptts.TTS(spec or PHONON_MODEL, lang="no")
        if model.sample_rate * 2 != SAMPLE_RATE:
            raise ValueError(f"a {model.sample_rate} Hz model; this daemon resamples 24 kHz Phonon output only")
        if model.languages and "no" not in model.languages:
            raise ValueError(f"speaks {', '.join(model.languages)}, not Norwegian")
        return model

    def _model(self, lang: str):
        if self.models[lang] is None:
            t0, spec = time.perf_counter(), load_settings()[f"model_{lang}"]
            try:
                self.models[lang] = self._build(lang, spec)
            except Exception as exc:
                if not spec:
                    raise
                # A chosen model that has since gone missing must not silence speech.
                self.errors[lang] = f"{exc}; speaking with the default model"[:400]
                log(f"{lang} model {spec} failed: {exc}")
                self.models[lang] = self._build(lang, "")
            log(f"{lang} model loaded in {time.perf_counter() - t0:.1f}s")
            self._status_changed()
        return self.models[lang]

    def _stream_phonon(self, seg: dict, model):
        """Yield Phonon's 24 kHz chunks resampled to 48 kHz. Each chunk is filtered with PHONON_EDGE samples of
        its neighbours so chunk joints do not click; the last PHONON_EDGE input samples wait for the next chunk."""
        ctx, hold = np.zeros(PHONON_EDGE, np.float32), np.zeros(0, np.float32)
        with model.stream(seg["say"], voice=PHONON_VOICES[seg["voice"]]) as audio:
            for chunk in audio:
                x = np.concatenate([hold, chunk])
                if len(x) <= PHONON_EDGE:
                    hold = x
                    continue
                done, hold = x[:-PHONON_EDGE], x[-PHONON_EDGE:]
                y = resample_poly(np.concatenate([ctx, done, hold]), 2, 1)
                yield y[2 * len(ctx):2 * (len(ctx) + len(done))].astype(np.float32)
                ctx = done[-PHONON_EDGE:] if len(done) >= PHONON_EDGE else np.concatenate([ctx, done])[-PHONON_EDGE:]
        yield resample_poly(np.concatenate([ctx, hold]), 2, 1)[2 * len(ctx):].astype(np.float32)

    def _stream(self, seg: dict, model=None):
        """Yield samples in 320 ms chunks. engine.stream() fixes 7 steps and the normal tone;
        this is the same loop at generate()'s defaults, so it speaks the same take as best_of=1."""
        e = model or self._model(seg["lang"])
        if seg["lang"] == "no":
            return (yield from self._stream_phonon(seg, e))
        state, pending = {}, []
        for patch in e._patches(seg["say"], CARAMEL_VOICES[seg["voice"]], 697, 16, seg["tone"], "cosine125_180"):
            pending.append(patch)
            if len(pending) == 2:
                yield e.vocoder.decode(mx.concatenate(pending, axis=1), state)
                pending.clear()
        if pending:
            yield e.vocoder.decode(pending[0], state)

    def _play(self, job: dict):
        segs, settings = job["segments"], load_settings()
        with self.lock:
            if job["epoch"] != self.epoch:
                return
            self.current = job
        self.hub.emit("job", job=job["id"], source=job["source"], lang=segs[0]["lang"], voice=segs[0]["voice"],
                      segments=[s["text"] for s in segs])
        first = 0
        while first is not None:  # one player per stretch between pauses
            first = self._play_from(job, first, settings["speed"], settings["volume"])
        mx.clear_cache()
        with self.lock:
            self.current = self.paused_at = None
        self._status_changed()

    def _play_from(self, job: dict, first: int, speed: float, volume: int):
        """Stream segments from `first` into one ffplay; writes block once ffplay holds about a second, which paces
        generation. Returns the segment to start again at after a pause, else None."""
        segs, rate = job["segments"], SAMPLE_RATE * speed
        starts, pending, announcing = {}, [], threading.Lock()  # starts: segment -> samples written before it
        durations = {}  # segments finished before they could be announced: a short first one beats ffplay's start

        def announce():  # a segment's "at" needs the player's clock, which starts with the first sound
            with announcing, self.lock:
                if interrupted():  # the clock thread can outlive a stop or a pause by a moment
                    pending.clear()
                while pending and player.offset is not None:
                    i = pending.pop(0)
                    self.hub.emit("segment", job=job["id"], index=i, text=segs[i]["text"],
                                  at=round(player.offset + starts[i] / rate, 3),
                                  estimate=round(len(segs[i]["say"]) / self.cps[segs[i]["lang"]] / speed, 2))
                    if i in durations:
                        self.hub.emit("segment_done", job=job["id"], index=i, duration=durations.pop(i))

        def interrupted() -> bool:  # stopped, or paused since this player started (even if resumed already)
            return job["epoch"] != self.epoch or self.pauses != pauses

        with self.lock:
            pauses, player = self.pauses, None
            if job["epoch"] != self.epoch:
                return None
            if self.paused_at is None:
                self.player = player = Player(speed, volume, announce)
        written = 0
        try:
            if player is None:  # paused again before this stretch began
                raise BrokenPipeError
            for i in range(first, len(segs)):
                seg = segs[i]
                if i > first:
                    gap = np.zeros(int(seg["gap"] * SAMPLE_RATE), dtype=np.float32)  # covers the next prefill
                    player.proc.stdin.write(gap.tobytes())
                    written += gap.size
                job["index"], starts[i] = i, written
                with announcing:
                    pending.append(i)
                announce()
                self._status_changed()
                t0, first_sound, samples = time.perf_counter(), None, 0
                try:
                    for chunk in self._stream(seg):
                        if interrupted():
                            raise BrokenPipeError
                        first_sound = first_sound or time.perf_counter() - t0
                        out = np.clip(chunk.reshape(-1) * GAIN[seg["lang"]], -1, 1).astype(np.float32)
                        player.proc.stdin.write(out.tobytes())
                        samples += out.size
                        written += out.size  # per chunk: a segment that fails halfway has still used the time
                except BrokenPipeError:
                    raise
                except Exception as exc:
                    log(f"job {job['id']} segment {i + 1} failed: {exc}")
                    continue
                if interrupted():
                    raise BrokenPipeError
                seconds = samples / SAMPLE_RATE
                if seconds > 0.5:
                    self.cps[seg["lang"]] = 0.8 * self.cps[seg["lang"]] + 0.2 * len(seg["say"]) / seconds
                with announcing:
                    if i in pending:
                        durations[i] = round(seconds / speed, 3)
                    else:
                        self.hub.emit("segment_done", job=job["id"], index=i, duration=round(seconds / speed, 3))
                log(f"job {job['id']} segment {i + 1}/{len(segs)} ({seg['lang']}): {seconds:.1f}s audio, "
                    f"first chunk after {first_sound or 0:.2f}s, done in {time.perf_counter() - t0:.1f}s")
            player.proc.stdin.close()
            player.proc.wait()
            if interrupted():
                raise BrokenPipeError
            self.hub.emit("done", job=job["id"])
            return None
        except BrokenPipeError:  # pause() or stop() killed the player, or ffplay died
            code = player and player.proc.poll()
            if player:
                player.end()
        with self.lock:
            was_paused = self.paused_at is not None or self.pauses != pauses
        if not was_paused:
            if job["epoch"] == self.epoch:
                log(f"job {job['id']}: player exited early ({code})")
                self.hub.emit("done", job=job["id"])
            return None
        restart = max((i for i, n in starts.items() if n / rate <= self.pause_pos), default=first)
        while True:  # until resume() or stop()
            with self.lock:
                if job["epoch"] != self.epoch:
                    return None
                if self.paused_at is None:
                    return restart  # say the interrupted segment again from its start
            self.wake.wait(1)

    def _render(self, job: dict):
        parts, segs = [], job["segments"]
        for i, seg in enumerate(segs):
            if job["epoch"] != self.epoch:
                break
            try:
                if seg["lang"] == "no":
                    t0 = time.perf_counter()
                    wav = self._model("no").synth(seg["say"], voice=PHONON_VOICES[seg["voice"]])
                    wav = np.clip(resample_poly(wav, 2, 1) * GAIN["no"], -1, 1).astype(np.float32)
                    dur, took = len(wav) / SAMPLE_RATE, time.perf_counter() - t0
                else:
                    path, dur, took = self._model("en").generate(
                        seg["say"], voice=CARAMEL_VOICES[seg["voice"]], style=seg["tone"],
                        best_of=job["best_of"], output=TMP / f"{job['id']}-{i}.wav")
                    wav = sf.read(str(path), dtype="float32")[0]
                    path.unlink()
                if parts:
                    parts.append(np.zeros(int(seg["gap"] * SAMPLE_RATE), dtype=np.float32))
                parts.append(wav)
                log(f"job {job['id']} segment {i + 1}/{len(segs)} ({seg['lang']}): {dur:.1f}s audio in {took:.1f}s")
            except Exception as exc:
                log(f"job {job['id']} segment {i + 1} failed: {exc}")
        out, done, result = job["render"]
        try:
            if job["epoch"] != self.epoch or not parts:
                raise RuntimeError("stopped" if job["epoch"] != self.epoch else "no line rendered")
            wav = np.concatenate(parts)
            out.parent.mkdir(parents=True, exist_ok=True)
            sf.write(str(out), wav, SAMPLE_RATE, subtype="PCM_24")
            result["seconds"] = len(wav) / SAMPLE_RATE
            log(f"rendered {result['seconds']:.1f}s to {out}")
        except Exception as exc:
            result["error"] = str(exc)
        finally:
            done.set()


def parse_say(req: dict) -> tuple:
    """(job, interrupt, best_of) from a /say or /render body; raises ValueError on bad input."""
    lines = req.get("lines")
    if not isinstance(lines, list) or not 0 < len(lines) <= MAX_LINES:
        raise ValueError(f"lines must be a list of 1 to {MAX_LINES} items")
    settings = load_settings()
    default_lang = req.get("lang") or settings["language"]
    if default_lang not in ("auto", "en", "no"):
        raise ValueError("lang must be auto, en or no")
    gap = float(req.get("gap", 0.4))
    best_of = int(req.get("best_of", 1))
    if not 0 <= gap <= 5 or not 1 <= best_of <= 4:
        raise ValueError("gap must be 0-5 seconds and best_of 1-4")
    rows = []
    for ln in lines:
        if not isinstance(ln, dict):
            raise ValueError("each line must be an object")
        if not isinstance(ln.get("text"), str):
            raise ValueError("each line needs a text string")
        text = ln["text"].strip()
        voice = VOICES.get(str(ln.get("voice") or settings["voice"]).lower())
        tone, lang = ln.get("tone") or "normal", ln.get("lang") or default_lang
        if not 0 < len(text) <= MAX_LINE_CHARS:
            raise ValueError(f"each line needs text of 1 to {MAX_LINE_CHARS} characters")
        if voice is None:
            raise ValueError("voice must be f or m")
        if tone not in STYLES:
            raise ValueError(f"tone must be one of {', '.join(STYLES)}")
        if lang not in ("auto", "en", "no"):
            raise ValueError("lang must be auto, en or no")
        rows.append((text, voice, tone, lang))
    # One language for everything left on auto, so a reply keeps one voice.
    detected = speaktext.detect(" ".join(text for text, _, _, lang in rows if lang == "auto"))
    segments = []
    for text, voice, tone, lang in rows:
        lang = detected if lang == "auto" else lang
        for n, piece in enumerate(speaktext.segments(text)):
            segments.append({"text": piece, "say": speaktext.spoken(piece, lang, vocabulary(lang)), "voice": voice, "tone": tone,
                             "lang": lang, "gap": SEGMENT_GAP if n else gap})
    job = {"segments": segments, "source": str(req.get("source") or "")[:80], "reply": bool(req.get("reply", False))}
    return job, bool(req.get("interrupt", False)), best_of


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, code: int, obj: dict):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _local(self) -> bool:
        # Websites in the browser must not reach the speakers (CSRF, DNS rebinding).
        host = self.headers.get("Host")
        port = self.server.server_port
        # A page's <img> or <iframe> GET carries no Origin, but browsers mark it with Sec-Fetch-Site.
        return (host in (f"127.0.0.1:{port}", f"localhost:{port}")
                and self.headers.get("Origin") in (None, f"http://{host}")
                and self.headers.get("Sec-Fetch-Site") in (None, "same-origin", "none"))

    def _events(self):
        speaker = self.server.speaker
        q = speaker.hub.subscribe()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            hello = json.dumps({"type": "hello", "status": speaker.status(), "settings": load_settings()})
            self.wfile.write(f"data: {hello}\n\n".encode())
            self.wfile.flush()
            while q in speaker.hub.subs:  # dropped for falling 1000 events behind: close, so the client reconnects
                try:
                    msg = f"data: {q.get(timeout=15)}\n\n"
                except queue.Empty:
                    msg = ": ping\n\n"
                self.wfile.write(msg.encode())
                self.wfile.flush()
        except OSError:  # the client went away
            pass
        finally:
            speaker.hub.unsubscribe(q)

    def do_GET(self):
        if not self._local():
            return self._send(403, {"error": "local clients only"})
        if self.path == "/status":
            return self._send(200, self.server.speaker.status())
        if self.path == "/settings":
            return self._send(200, load_settings())
        if self.path == "/vocabulary":
            return self._send(200, vocabulary_state())
        if self.path == "/events":
            return self._events()
        self._send(404, {"error": "not found"})

    def do_POST(self):
        speaker = self.server.speaker
        if not self._local() or self.headers.get_content_type() != "application/json":
            return self._send(403, {"error": "local JSON clients only"})
        if self.path in ("/stop", "/pause", "/resume"):
            getattr(speaker, self.path[1:])()
            return self._send(200, {"ok": True})
        if self.path not in ("/say", "/render", "/settings", "/vocabulary", "/load", "/unload", "/model"):
            return self._send(404, {"error": "not found"})
        try:
            n = int(self.headers.get("Content-Length", 0))
            if not 0 < n <= MAX_REQUEST_BYTES:
                raise ValueError("empty or too large body")
            req = json.loads(self.rfile.read(n))
            if not isinstance(req, dict):
                raise ValueError("body must be a JSON object")
            if self.path in ("/load", "/unload", "/model"):
                try:
                    speaker.model_op(self.path[1:], req.get("lang"), _model_spec(req.get("model")) if self.path == "/model" else "")
                except RuntimeError as exc:
                    return self._send(409, {"error": str(exc)})
                return self._send(202, {"ok": True})
            if self.path == "/settings":
                if any(str(k).startswith("model_") for k in req):
                    raise ValueError("models change with POST /model, which tries them first")
                settings = save_settings(req)
                speaker.hub.emit("settings", settings=settings)
                speaker._status_changed()
                return self._send(200, settings)
            if self.path == "/vocabulary":
                save_vocabulary(req.get("lang"), req.get("terms"))
                return self._send(200, vocabulary_state())
            job, interrupt, best_of = parse_say(req)
            out = Path(str(req.get("out", "")))
            if self.path == "/render" and not (out.is_absolute() and out.suffix == ".wav"):
                raise ValueError("out must be an absolute path ending in .wav")
        except (ValueError, TypeError, AttributeError) as exc:
            return self._send(400, {"error": str(exc)})
        if self.path == "/say":
            result = speaker.say(job, interrupt)
            return self._send(202 if "job" in result else 200, result)
        try:
            seconds = speaker.render(job, best_of, out)
        except RuntimeError as exc:
            return self._send(500, {"error": str(exc)})
        self._send(200, {"path": str(out), "seconds": seconds})


def main():
    p = argparse.ArgumentParser(description="Caramel-2 and Phonon speech daemon.")
    p.add_argument("--port", type=int, default=7861)
    p.add_argument("--idle", type=float, default=600, help="Seconds without work before the models unload (default 600).")
    args = p.parse_args()
    if not os.access(FFPLAY[0], os.X_OK):
        sys.exit(f"speakd: {FFPLAY[0]} not found; brew install ffmpeg")
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.speaker = Speaker(args.idle)
    log(f"listening on 127.0.0.1:{args.port}, unload after {args.idle:.0f}s idle")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
