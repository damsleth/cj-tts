"""speakd: keeps Caramel-2 (English) and Phonon (Norwegian) warm and plays lines on the Mac speakers.

POST /say      {"lines":[{"text","voice","tone","lang"}], "gap":0.4, "interrupt":false, "lang", "source", "reply"}
               -> 202 {"job":n} or 200 {"skipped":"disabled"|"duplicate"}; jobs queue
POST /render   same body plus "out": "/abs/path.wav"; renders into one file, blocks until done -> 200 {"path","seconds"}
POST /stop     stop playback, clear the queue
POST /pause    silence now; POST /resume starts again at the sentence that was cut off
GET  /status   {"enabled","speaking","paused","queued","loaded":{"en","no"},"job"}
GET|POST /settings   the speech settings in ~/.config/cj-skills/cj-tts.md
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
# launchd has no HF token for the gated repo, so read the cache setup fills from a logged-in shell.
os.environ.setdefault("HF_HUB_OFFLINE", "1")
VOICES = {"f": "f", "female": "f", "caramel-2-female": "f", "m": "m", "male": "m", "caramel-2-male": "m"}
CARAMEL_VOICES = {"f": "caramel-2-female", "m": "caramel-2-male"}
PHONON_VOICES = {"f": "Hanne", "m": "Morten"}
PHONON_EDGE = 16  # input samples of context the streaming resampler keeps on each side of a chunk
SEGMENT_GAP = 0.15  # seconds between the segments of one line; the request's gap separates lines
DUPLICATE_WINDOW = 600  # seconds a source's last reply is remembered
TMP = Path(tempfile.gettempdir()) / "speakd"
CONFIG = Path(os.environ.get("SPEAKD_CONFIG") or Path.home() / ".config/cj-skills/cj-tts.md")
# launchd's PATH lacks Homebrew, hence the fallback.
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
    return float(v)


def _volume(v):
    if isinstance(v, bool) or not 0 <= int(v) <= 100:
        raise ValueError("must be 0 to 100")
    return int(v)


SETTINGS = {  # key: (default, parser)
    "enabled": (True, _flag),
    "replies": (False, _flag),
    "autoplay": ("all", _choice("all", "headphones", "none")),
    "language": ("auto", _choice("auto", "en", "no")),
    "voice": ("f", _choice("f", "m")),
    "speed": (1.0, _speed),
    "volume": (100, _volume),
}
SETTING_LINE = re.compile(rf"^({'|'.join(SETTINGS)}):[ \t]*(\S*)", re.M)
SETTINGS_LOCK = threading.Lock()


def load_settings() -> dict:
    out = {k: d for k, (d, _) in SETTINGS.items()}
    try:
        text = CONFIG.read_text()
    except OSError:
        return out
    for key, raw in reversed(SETTING_LINE.findall(text)):  # the first line of a repeated key wins, as in save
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
            line = f"{key}: {'on' if value is True else 'off' if value is False else value}"
            text, n = re.subn(rf"^{key}:.*$", line, text, count=1, flags=re.M)
            if not n:
                text = text.rstrip("\n") + f"\n{line}\n"
        target = CONFIG.resolve()  # write through a dotfiles symlink, not over it
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.with_name(target.name + ".tmp")
        tmp.write_text(text)
        tmp.replace(target)
    return load_settings()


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
        self.engine = None
        self.phonon = None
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
            while True:
                try:  # the generator thread takes jobs without this lock, so empty() proves nothing
                    render = self.jobs.get_nowait()["render"]
                except queue.Empty:
                    break
                if render:  # release the waiting /render request
                    render[2]["error"] = "stopped"
                    render[1].set()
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

    def status(self) -> dict:
        job = self.current
        return {
            "enabled": load_settings()["enabled"],
            "speaking": job is not None,
            "paused": self.paused_at is not None,
            "queued": len(self.waiting),
            "loaded": {"en": self.engine is not None, "no": self.phonon is not None},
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
                if (self.engine is not None or self.phonon is not None) and time.monotonic() - last_used > self.idle:
                    self.engine = self.phonon = None
                    gc.collect()
                    mx.clear_cache()
                    log(f"unloaded after {self.idle:.0f}s idle, active memory {mx.get_active_memory() / 1e9:.2f} GB")
                    self._status_changed()
                continue
            if job["render"]:
                self._render(job)
            else:
                with self.lock:
                    if self.waiting.pop(job["id"], None) is None:
                        continue  # stopped, or replaced by a newer reply
                self._play(job)
            last_used = time.monotonic()

    def _caramel(self):
        if self.engine is None:
            t0 = time.perf_counter()
            self.engine = CaramelEngine()
            log(f"caramel loaded in {time.perf_counter() - t0:.1f}s")
            self._status_changed()
        return self.engine

    def _phonon(self):
        if self.phonon is None:
            import ptts  # only Norwegian needs it
            t0 = time.perf_counter()
            ptts.set_num_threads(4)  # the one-thread-per-core default is slower for a single stream
            self.phonon = ptts.TTS(PHONON_MODEL, lang="no")
            log(f"phonon loaded in {time.perf_counter() - t0:.1f}s")
            self._status_changed()
        return self.phonon

    def _stream_phonon(self, seg: dict):
        """Yield Phonon's 24 kHz chunks resampled to 48 kHz. Each chunk is filtered with PHONON_EDGE samples of
        its neighbours so chunk joints do not click; the last PHONON_EDGE input samples wait for the next chunk."""
        ctx, hold = np.zeros(PHONON_EDGE, np.float32), np.zeros(0, np.float32)
        with self._phonon().stream(seg["say"], voice=PHONON_VOICES[seg["voice"]]) as audio:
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

    def _stream(self, seg: dict):
        """Yield samples in 320 ms chunks. engine.stream() fixes 7 steps and the normal tone;
        this is the same loop at generate()'s defaults, so it speaks the same take as best_of=1."""
        if seg["lang"] == "no":
            return (yield from self._stream_phonon(seg))
        e, state, pending = self._caramel(), {}, []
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
                    wav = self._phonon().synth(seg["say"], voice=PHONON_VOICES[seg["voice"]])
                    wav = np.clip(resample_poly(wav, 2, 1) * GAIN["no"], -1, 1).astype(np.float32)
                    dur, took = len(wav) / SAMPLE_RATE, time.perf_counter() - t0
                else:
                    path, dur, took = self._caramel().generate(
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
            segments.append({"text": piece, "say": speaktext.spoken(piece, lang), "voice": voice, "tone": tone,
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
        if self.path not in ("/say", "/render", "/settings"):
            return self._send(404, {"error": "not found"})
        try:
            n = int(self.headers.get("Content-Length", 0))
            if not 0 < n <= MAX_REQUEST_BYTES:
                raise ValueError("empty or too large body")
            req = json.loads(self.rfile.read(n))
            if not isinstance(req, dict):
                raise ValueError("body must be a JSON object")
            if self.path == "/settings":
                settings = save_settings(req)
                speaker.hub.emit("settings", settings=settings)
                speaker._status_changed()
                return self._send(200, settings)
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
