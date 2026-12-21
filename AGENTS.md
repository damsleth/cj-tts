# AGENTS.md

Local text-to-speech for a Mac: `speakd` keeps Caramel-2 (English) and Phonon (Norwegian) loaded and plays lines on the speakers; `speak` and `speak-reply` are its command-line clients; `Speakd.app` is a menu bar app that runs the daemon inside its own process, controls it and shows what is being said as subtitles.

## Layout and commands

- `Mac/Assets.xcassets/AppIcon.appiconset`: original waveform icon, generated with `swift scripts/make-icon.swift` (AppKit/CoreGraphics only).
- `speakd.py`: the daemon. HTTP on `127.0.0.1:7861`, one generator thread, audio streamed into one `ffplay` per job. Runs under the Caramel-2 checkout's venv (MLX, `ptts`): inside `Speakd.app` when installed, as a plain script for development.
- `speaktext.py`: pure text work with no model imports: sentence splitting, spell-out of numbers and acronyms, language detection. Runs under any `python3`.
- `speak`, `speak-reply`: clients, standard library only. `SPEAKD_URL` overrides the daemon address.
- `Mac/`: the menu bar app (SwiftUI `MenuBarExtra`, `Settings` scene, a click-through `NSPanel` for subtitles). `Engine.swift` loads the venv's libpython and runs the bundled `speakd.py` on a thread, so the models' memory is the app's and there is one process. The rest of the app only talks to the daemon over HTTP; it plays no audio. With `SPEAKD_URL` set the app starts no daemon and is a client of that one.
- `Packages/SpeakKit`: everything in the app that can be pure: event decoding, the server-sent-events parser, subtitle timing. `make test` covers it.
- `project.yml`: the XcodeGen spec; `Speakd.xcodeproj` and `Mac/Info.plist` are generated and gitignored.
- `scripts/install.sh`: the `speak` and `speak-reply` symlinks in `~/.local/bin`; removes the launchd agent older versions ran the daemon as.
- `make test` (Python and Swift tests), `make mac`, `make run-mac`, `make install-mac`, `make install`.

`speakd.py` and `speaktext.py` are copied into the app at build time: a change to them reaches the installed daemon with `make install-mac`. Develop against a second daemon so the installed one keeps working: `"$CARAMEL_HOME/.venv/bin/python" speakd.py --port 7862`, then `SPEAKD_URL=http://127.0.0.1:7862 ./speak …`. Check speech without using the speakers: `speak -o out.wav`, then transcribe the file.

## Settings

Speech settings live in `~/.config/cj-skills/cj-tts.md` as `key: value` lines; other lines in the file are kept. The daemon reads the file on every request and is its only writer besides a person or agent editing it by hand. Subtitle appearance is the app's own (`UserDefaults`).

Vocabulary (how to say what is written) is one file per language beside it, `cj-tts.vocabulary.<lang>.txt`, with `written = spoken` lines; `speaktext.VOCABULARY_HELP` is the syntax and heads each file. `spoken()` applies the terms first, then the spell-out. The daemon reads a file again when it changes, and rewrites it whole on `POST /vocabulary`.

| key | values | default | meaning |
|---|---|---|---|
| `enabled` | `on`, `off` | `on` | `off`: `/say` plays nothing (`/render` still works) |
| `replies` | `on`, `off` | `off` | `speak-reply` speaks agent replies, only while `Speakd.app` runs and never for a headless `claude -p` |
| `autoplay` | `all`, `headphones`, `none` | `all` | where `speak` may start playing by itself |
| `language` | `auto`, `en`, `no` | `auto` | language of lines that do not name one |
| `voice` | `f`, `m` | `f` | voice of lines that do not name one |
| `speed` | `0.5` to `2.0` | `1.0` | playback speed, applied when a job starts |
| `volume` | `0` to `100` | `100` | player volume, applied when a job starts; `0` runs everything silently (tests) |
| `model_en`, `model_no` | empty, `hf://owner/name[@revision]`, or an absolute path | empty | weights for that language instead of the default; written by `POST /model` only |

## HTTP API

Requests must use host `127.0.0.1:<port>` or `localhost:<port>` and carry no foreign `Origin`; POST needs `Content-Type: application/json`. Anything else gets 403, so web pages cannot reach the speakers.

- `POST /say` `{"lines":[{"text","voice"?,"tone"?,"lang"?}],"gap":0.4,"interrupt":false,"lang"?,"source"?,"reply":false}` → 202 `{"job":n}`, or 200 `{"skipped":"disabled"|"duplicate"}`.
  - `voice`: `f` or `m` (`caramel-2-female` and `caramel-2-male` still work). `tone`: `normal`, `thinking`, `happy`, `excited`, `serious`, `shout` (English only).
  - Language: a line's `lang`, else the request's `lang`, else the `language` setting. `auto` detects one language for the whole request, so a reply keeps one voice.
  - The daemon cuts each line into segments of one or two sentences and spells out numbers, times and acronyms before the model sees them. Subtitles show the original words.
  - Jobs queue. `interrupt` stops everything first. `reply: true` marks an agent reply: a repeat of the last text from the same `source` is skipped, and a newer reply replaces one from the same `source` that is still waiting.
  - `source` is a short label for the caller, such as `claude · myrepo`.
- `POST /render`: the `/say` body plus `"out":"/abs/path.wav"` and optional `"best_of":1-4`; renders into the file and answers when done → 200 `{"path","seconds"}`.
- `POST /stop`: stop playback, clear the queue. `POST /pause` silences at once; `POST /resume` starts again at the beginning of the segment that was cut off. All → 200 `{"ok":true}`.
- `POST /load` `{"lang":"en"|"no"}` loads that language's model now; `POST /unload` frees it (the next line in that language loads it again). `POST /model` `{"lang","model"}` switches a language to other weights: an absolute path, a Hugging Face repo (`owner/name`, `hf://owner/name@revision`, or its `huggingface.co` URL), or `""` for the default. All three → 202 at once and report through `models` in the status; 400 on bad input, 409 while the last request for that language still runs.
  - Each language loads one kind of model only: English a folder with Caramel-2's five files (`config.json`, `tokenizer.json`, `voices.safetensors`, `model.safetensors`, `vocoder.safetensors`), Norwegian a 24 kHz Phonon model that lists `no` (a folder, its `config.json`, or a repo). Another engine needs code in `Speaker._build` and `_stream`.
  - `/model` downloads a repo first (a child process with `HF_HUB_OFFLINE=0`, off the generator thread), loads it, says a word with both voices, and only then swaps it in and writes `model_<lang>`. A failure leaves the old model and setting alone and puts the reason in `models.<lang>.error`. A saved model that no longer loads falls back to the default with the reason in `error`, so speech never goes silent over it.
- `GET /status` → `{"enabled","speaking","paused","queued","loaded":{"en":bool,"no":bool},"models":{"en":{"model","state","error"},"no":{…}},"job":{"job","source","lang","voice","text"}|null}`. `state` is `unloaded`, `loaded`, `loading`, `unloading` or `downloading`; `model` is the `model_<lang>` setting.
- `GET /settings` → `{"enabled":true,"replies":false,"autoplay":"all","language":"auto","voice":"f","speed":1.0,"volume":100,"model_en":"","model_no":""}`. `POST /settings` with any subset of those keys except the two models → the full settings; an invalid value → 400.
- `GET /vocabulary` → `{"en":[{"match","say"}],"no":[…],"files":{"en":path,"no":path}}`. `POST /vocabulary` `{"lang","terms":[{"match","say"}]}` replaces one language's list → the same object; a term that does not compile → 400 naming it, and nothing is written.
- `GET /events`: server-sent events, one JSON object per `data:` line, a `: ping` comment every 15 s.

### Events

All times are Unix seconds (float) on the daemon's clock, which is the app's clock too.

| `type` | fields | sent when |
|---|---|---|
| `hello` | `status`, `settings` | a client connects |
| `status` | `status` | anything in `/status` changes |
| `settings` | `settings` | a setting changes |
| `job` | `job`, `source`, `lang`, `voice`, `segments` (the texts, in order) | a job starts |
| `segment` | `job`, `index`, `text`, `at`, `estimate` | the daemon starts on a segment and knows the player's clock; sent again, with a new `at`, for a segment restarted after a pause |
| `segment_done` | `job`, `index`, `duration` | the segment's audio is complete |
| `paused` | | playback pauses |
| `resumed` | `shift` | playback resumes after `shift` seconds and starts the interrupted segment again. Its `segment` event and those of every later segment follow anew: forget later segments announced before the pause |
| `done` | `job` | the job's last audio has left the speakers |
| `stopped` | | `/stop` or an interrupt; drop everything on screen |

`at` is when the segment becomes audible, taken from the player's own audio clock. It is in the future when the event arrives, because the daemon generates faster than it plays; only a job's first segment is announced as it starts (the clock does not run before the first sound). `estimate` is the daemon's guess at the segment's length from its character count; `duration` replaces it, usually well before the segment ends. Neither model gives word timings: spread a karaoke highlight over the segment by character count.

## Gotchas

- `ffplay` takes 0.3 to 1.1 s to open the audio device, differently on every start, so nothing may assume a fixed player latency: `Player.offset` comes from `ffplay -stats`. Stopped with SIGSTOP it skips ahead when continued, which is why pause ends the player and resume restarts the segment.
- Check the app as a Release build before installing it (`make install-mac` builds one). A mutable attributed string handed to `boundingRect` crashed the Release build on the first subtitle (`-[__NSSetM length]` inside string drawing) while Debug ran fine, so `Overlay.attributed` returns an immutable copy.
- MLX arrays belong to the thread that made them: the generator thread alone loads, runs and frees the models. `/load`, `/unload` and `/model` are jobs in its queue for that reason, and they survive `/stop`.
- `UserDefaults.didChangeNotification` does not fire for `defaults write` from another process. To test a subtitle setting from the shell, write it and then start the app.
- Nothing here can click the menu bar app unless the terminal has Accessibility access. Check overlay placement without it by listing the app's on-screen windows (`CGWindowListCopyWindowInfo`, layer 25) and their bounds.
- An app's PATH lacks Homebrew, and it has no Hugging Face token; `speakd` falls back to `/opt/homebrew/bin/ffplay` and loads Phonon offline from the hub cache.
- Caramel-2 garbles an English sentence with parentheses or square brackets in it, so `spoken()` turns each bracket into a comma. Phonon reads them fine.
- Caramel-2 garbles long lines (its README: long text causes most mistakes) and misreads raw digits and capital-letter acronyms. `speaktext.py` exists because of that; keep its tests green.
- The daemon is a thread in `Speakd.app`: `speak` works only while the app is open, a crash in Python or MLX takes the menu bar app with it, and restarting the daemon means starting the app again. Python is initialised once per process, so there is no stopping and starting it in place.
- `sys.exit` in a script that Python runs itself ends the process, here the app. `Engine.swift` runs `speakd.py` through `runpy` inside a `try` for that reason; what ends the daemon lands in `~/Library/Logs/speakd.log`, and its last line shows in the menu.
- The app is signed with the hardened runtime, which refuses libraries from another team. uv's libpython and the venv's extension modules are such, hence `disable-library-validation` in `project.yml`. Check this with the Release build in `/Applications`, started with `open`.
- `Engine.swift` finds libpython beside the `home` of the venv's `pyvenv.cfg` (uv, python-build-standalone). A framework Python keeps it elsewhere and is not found.

## Public repo

Tests, docs and examples use invented text: Alice and Bob, `example.com`, Contoso. No real messages, names, hostnames or `/Users/<name>` paths. Machine detail goes in the gitignored `Config/Local.xcconfig` or `AGENTS.local.md`.
