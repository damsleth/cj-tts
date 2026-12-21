# cj-tts

Local text-to-speech for a Mac with Apple Silicon. Nothing leaves the machine.

- **`speakd`**: a daemon, running inside Speakd.app, that keeps two models loaded and plays what it is sent: [Caramel-2](https://github.com/naklecha/caramel-2) for English, [Phonon](https://github.com/gradium-ai/xn-ptts) for Norwegian.
- **`speak`**: the command-line client. `speak "Hello there."`
- **`speak-reply`**: a Stop hook for coding agents (Claude Code, Codex, omp) that says the lead of each reply.
- **Speakd.app**: a menu bar app to pause, stop, mute and configure the daemon, with on-screen subtitles of what is being said, karaoke-style if you like.

The [cj-tts skill](https://github.com/damsleth/SKILLS/tree/main/cj-tts) teaches an agent to use it.

## Setup

Needs about 5 GB of free disk, `git`, `uv`, `ffmpeg` and, for the app, Xcode and `xcodegen` (`brew install uv ffmpeg xcodegen`).

### 1. Caramel-2 (English)

```bash
CARAMEL_HOME="$HOME/code/caramel-2"
git clone https://github.com/naklecha/caramel-2.git "$CARAMEL_HOME"
cd "$CARAMEL_HOME"
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python -r requirements.txt scipy
.venv/bin/hf download naklecha/caramel-2 config.json tokenizer.json model.safetensors vocoder.safetensors voices.safetensors --local-dir weights
```

A checkout elsewhere works when `CARAMEL_HOME` points to it while you run the installer.

### 2. Phonon (Norwegian, optional)

```bash
uv pip install --python "$CARAMEL_HOME/.venv/bin/python" ptts
```

The model is gated (CC BY-NC 4.0, non-commercial use only). Accept its terms at <https://huggingface.co/gradium/phonon-40m-no>, log in with `"$CARAMEL_HOME/.venv/bin/hf" auth login`, then download the model (about 160 MB) and both voices once from that shell; `speakd` runs offline from the cache:

```bash
"$CARAMEL_HOME/.venv/bin/python" -c 'import ptts; t = ptts.TTS("hf://gradium/phonon-40m-no", lang="no"); [t.synth("Hei.", voice=v) for v in ("Hanne", "Morten")]'
```

Without it English still works, and Norwegian lines fail in the log.

### 3. The commands

```bash
make install        # speak and speak-reply in ~/.local/bin
```

### 4. The menu bar app, which is the daemon

```bash
cp Config/Local.xcconfig.example Config/Local.xcconfig   # fill in your team id
make install-mac                                          # builds Release into /Applications and opens it
speak "It works."
```

`speakd` runs inside the app, in the Caramel-2 venv, so the models' memory shows up as Speakd's and `speak` works while the app is open; turn on Launch at Login in its settings. It listens on `127.0.0.1:7861` and unloads the models after ten idle minutes. Timings and errors go to `~/Library/Logs/speakd.log`, with the caller and the first words of each job. If Caramel-2 is not at `~/code/caramel-2`, set `CARAMEL_HOME` in `Config/Local.xcconfig` before building.

## Speaking

```bash
speak "One line."                       # the voice and language set in the app
speak -v m -t thinking "Hmm, okay."    # voice f|m; tone normal|thinking|happy|excited|serious|shout
speak -l no "Hei, dette er en test."   # Norwegian; -l auto detects (the default setting)
speak - < script.txt                    # one line per row, optionally "voice|tone|text"
speak -o briefing.wav - < script.txt    # render to a file instead of playing
speak -i "Now this."                    # interrupt what is playing and clear the queue
speak --pause | --resume | --stop | --status
```

Lines queue. The daemon cuts long lines into sentences and spells out numbers, times, dates and acronyms before a model sees them, because Caramel-2 garbles long rows and raw digits. Resume starts again at the sentence that was cut off.

## Spoken agent replies

With `replies: on`, `speak-reply` says the first paragraph of every agent reply (three sentences at most; code blocks, tables and links dropped, a path cut to its last name). Replies from several sessions queue instead of cutting each other off, each carries its source (`claude · myrepo`) into the subtitles, and a session that repeats itself is spoken once. Replies are spoken only while the menu bar app is running, and never for a headless `claude -p` run. Hook setup per harness is in the skill's `references/replies.md`.

## Settings

The app's Speech tab edits them; they live as `key: value` lines in `~/.config/cj-skills/cj-tts.md`, so an agent or an editor can change them too.

| key | values | default |
|---|---|---|
| `enabled` | `on`, `off` | `on` |
| `replies` | `on`, `off` | `off` |
| `autoplay` | `all`, `headphones`, `none` | `all` |
| `language` | `auto`, `en`, `no` | `auto` |
| `voice` | `f`, `m` | `f` |
| `speed` | `0.5` to `2.0` | `1.0` |
| `volume` | `0` to `100` | `100` |

With `autoplay: headphones` or `none`, `speak` renders to `~/Library/Caches/speak/` when it may not play and prints an `afplay` line instead.

`model_en` and `model_no` hold other weights for a language; set them from the app (Models → Choose Model, a Hugging Face URL or a folder), which has the daemon download, try and only then use them. English takes Caramel-2 weights, Norwegian a Phonon model; other kinds of model do not load. The daemon has no Hugging Face token, so for a gated repo run `hf download owner/name` in a logged-in shell first and then choose it. The same menu loads and unloads each model by hand.

### Vocabulary

When the voice says a word wrong, tell it how: the app's Vocabulary tab (or menu) keeps a list per language of what is written and how to say it, and the daemon applies it before a model sees the text. Subtitles keep the written text.

| Written | Say as | |
|---|---|---|
| `MB` | `megabytes` | plain text matches whole words, also right after a number (`89 MB`, `89MB`); capitals must match when the term has any |
| ` kr` | `kroner` | a space at the start or end means a space must be there |
| `kube*` | `cube` | `*` stands for the rest of a word |
| `/v(\d+)/` | `version \1` | between slashes it is a regular expression, with groups; `/…/i` ignores case |

The lists are the files `cj-tts.vocabulary.en.txt` and `cj-tts.vocabulary.no.txt` beside the settings file, one `written = spoken` line per term, with the same notes at the top.

Subtitle appearance (screen, position, font, colours, how many words, karaoke, sync offset) is set in the app's Subtitles tab. Subtitles show on the main screen, one named screen, the screen the mouse is on, or all of them. The highlight is spread over each sentence by letter count, since neither model reports word timings; raise the sync offset if your headphones lag.

## Development

`AGENTS.md` has the layout, the HTTP and event API, and the traps. `make test` runs the Python and Swift tests.

## License

MIT. Caramel-2 and Phonon have their own licenses; Phonon's forbids commercial use.
