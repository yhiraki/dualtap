# dualtap

Record your **microphone and your Mac's system audio at the same time** — no BlackHole, no loopback drivers, no virtual audio devices to install.

On macOS there is normally no built-in way to capture what you hear *and* what you say in one recording; the usual answer is to install a virtual audio device like BlackHole and wire up an aggregate device by hand. `dualtap` skips all of that: it taps system audio through Core Audio's native process-tap API (macOS 14.4+) and records the mic through the audio engine, then combines them into a single file.

Good for capturing meetings and interviews, podcast or remote-guest recordings, language-learning sessions, or any call you want to keep notes on.

## What you get

- **Two sources, one command.** Mic and system audio recorded together.
- **Native, no extra drivers.** Nothing to install into the system audio stack.
- **Separate channels by default.** The combined file puts your mic on the **left** and system audio on the **right**, so the two voices never mask each other and downstream tools (editors, transcribers) can split or downmix them freely.
- **Robust mic selection.** dualtap probes input devices and pins one that is actually receiving audio, so it won't silently follow a meeting app that hijacks the default input mid-call.
- **Live level meter** in the terminal and an optional **menu bar** indicator — both show whether audio is really flowing, not just whether a process is alive.

## Requirements

- macOS 14.4 or newer (system audio uses the Core Audio process-tap API). `--live` needs macOS 26 or newer and a build with the macOS 26 SDK.
- Swift toolchain (Xcode or the Swift command-line tools) to build from source.
- `afconvert` — ships with macOS.
- For the running summary: [Claude Code](https://claude.com/claude-code) (`claude` on `PATH`, signed in).

## Install

Download the signed universal binary (Apple silicon and Intel) from [Releases](https://github.com/yhiraki/dualtap/releases). Release binaries are built with the macOS 26 SDK, so `--live` works on macOS 26 and later; on macOS 14.4–15 everything else works and `--live` says it needs macOS 26.

```sh
V=v0.2.0
curl -fsSL "https://github.com/yhiraki/dualtap/releases/download/$V/dualtap-$V-macos-universal.tar.gz" | tar -xz
install -m755 dualtap ~/.local/bin/dualtap     # or anywhere on your PATH
dualtap --version
```

Or `brew install yhiraki/tap/dualtap`.

To ask Claude Code about a meeting in progress, also install the skill (see [below](#running-summary-and-questions-during-a-meeting)):

```sh
mkdir -p ~/.claude/skills/dualtap-meeting
curl -fsSL "https://raw.githubusercontent.com/yhiraki/dualtap/$V/contrib/claude-code/skills/dualtap-meeting/SKILL.md" \
  -o ~/.claude/skills/dualtap-meeting/SKILL.md
```

### First meeting

```sh
dualtap record --live --screen -o ~/meetings/weekly   # Ctrl+C to stop
```

Open `~/meetings/weekly.summary.org` in Emacs (`M-x auto-revert-mode`) to watch the summary grow, and run `dualtap claude` in another pane to ask questions. The first run asks for the Microphone, Audio recording and Screen recording permissions for your terminal, and downloads the on-device speech model for the locale.

## Build

```sh
./build.sh          # → .build/release/dualtap
```

Copy `.build/release/dualtap` somewhere on your `PATH` if you like.

## Permissions

dualtap records from the terminal it's launched in, so the first run triggers two macOS permission prompts attributed to **your terminal app**:

- **Microphone** — for the mic.
- **Audio recording / screen recording** — for the system-audio process tap.

Grant both once; no restart needed.

## Usage

```sh
dualtap record                       # record until Ctrl+C → ./dualtap-<timestamp>.wav
dualtap record -o meeting.m4a -f m4a # choose output path and container
dualtap record --tracks separate     # write mic and system audio as two files
dualtap record --transcribe -o call.m4a   # 16 kHz mono→L/R m4a, tuned for speech-to-text
dualtap record --no-system            # microphone only
dualtap record --exec 'whisper {}'    # run a command on the output once saved
dualtap record --start-at 14:00       # wait until 14:00, then start recording
dualtap record --duration 45m         # auto-stop 45 minutes after it starts
dualtap record --start-at 14:00 --stop-at 15:00   # scheduled meeting capture
dualtap record --live                 # also transcribe as you go → ./dualtap-<timestamp>.transcript.jsonl
                                      #   and keep a growing summary in ….summary.org (claude -p)
dualtap record --screen               # …and keep changed meeting-window frames + OCR in the transcript
dualtap monitor                       # live meter for a recording running elsewhere
dualtap summarize                     # the same summary for record --live --no-summary or a finished transcript
dualtap transcript --since 10m        # print the live transcript (for questions in Claude Code)
dualtap claude                        # Claude Code that receives the live transcript with every message
dualtap devices                       # list input devices (for --mic-device)
dualtap menubar                       # menu bar indicator (run in the background)
```

While `record` runs in a terminal, it shows a live meter inline. Press `Ctrl+C` to stop; dualtap finalizes and combines the tracks, then writes the output.

### record options

| Option | Default | Description |
|---|---|---|
| `-o, --output PATH` | `./dualtap-<timestamp>.<ext>` | Output file |
| `-f, --format wav\|m4a` | `wav` | Container |
| `-t, --tracks MODE` | `combined` | `combined` (L=mic, R=sys), `separate` (two files), or `both` |
| `-r, --rate HZ` | `48000` | Resample both sources to this rate |
| `--transcribe` | off | Preset for speech-to-text: 16 kHz, m4a, combined |
| `--mic-device NAME` | auto | Pin the mic by device name or UID (see `dualtap devices`) |
| `--no-mic` / `--no-system` | both | Record only one source |
| `--title NAME` | `recording` | Label shown in `monitor` / `menubar` |
| `-x, --exec CMD` | off | Run `CMD` via `/bin/sh` after saving; `{}` and `$DUALTAP_OUTPUT` expand to the output path |
| `--delay DUR` | off | Wait `DUR` before starting (`10s`, `5m`, `1h30m`) |
| `--start-at TIME` | off | Wait until wall-clock `TIME` (`HH:mm[:ss]`) to start |
| `--duration DUR` | off | Auto-stop `DUR` after recording starts (alias `--for`) |
| `--stop-at TIME` | off | Auto-stop at wall-clock `TIME` (`HH:mm[:ss]`) |
| `--live` | off | Transcribe while recording (macOS 26+); see [Live transcript](#live-transcript) |
| `--live-locale ID` | `ja_JP` | Speech locale for `--live` (implies `--live`) |

### Live transcript

`--live` runs Apple's on-device SpeechTranscriber on the mic and on system audio separately while recording. Nothing leaves the Mac; the speech model is downloaded once on first use. Each finalized utterance is appended to `<output minus extension>.transcript.jsonl`, one JSON object per line:

```json
{"at":"2026-12-03T17:16:23+09:00","end":17.921,"kind":"speech","source":"sys","speaker":"other","start":1.061,"text":"…"}
```

- `source` / `speaker`: `mic` → `self` (you), `sys` → `other` (everyone else in the call; remote speakers are not told apart).
- `start` / `end`: seconds since the recording started (`started_at` in `state.json`); `at` is the wall-clock time of `start`.
- Only finalized text is written; in-progress text is shown in the terminal meter only. An utterance is finalized at a pause, so long uninterrupted speech appears in one line after a delay.
- The file is appended as the meeting goes, so other tools can tail it while recording (`state.json` has its path under `transcript`). The combined audio file is still written on stop.

### Meeting screen capture

`record --screen` (implies `--live`) also shoots the meeting window every 3 seconds with ScreenCaptureKit: a Zoom / Teams / Webex window in a call, or a browser tab whose title names Meet, Zoom, Teams or Webex. `--screen-app NAME` picks a window by app name, bundle id or title instead, and `--screen-full` shoots the whole main display. A frame is kept only when it differs from the last kept one (a 32×32 difference hash) and then stays the same for one more shot, so new slides and pages are kept while moving video is not; very small edits (a few characters) are not detected. Kept frames go to `<name>.screens/<hh-mm-ss>.jpg` (long edge ≤ 1600 px), are read with on-device OCR (Vision, Japanese and English), and are added to the transcript as:

```json
{"app":"zoom.us","at":"…","end":754.2,"image":"<name>.screens/00-12-34.jpg","kind":"screen","start":754.2,"text":"<OCR>"}
```

The terminal needs the Screen Recording permission; if it is missing, dualtap says so and keeps recording audio. `summarize` sends the images of screens that changed since the previous update (at most 8, spread over the interval) to Claude with the transcript, so figures and tables shared on screen make it into the summary — note that this sends those images to Anthropic.

| Option | Default | Description |
|---|---|---|
| `--screen` | off | Capture the meeting window (implies `--live`) |
| `--screen-app NAME` | auto | Window to capture: app name, bundle id or title |
| `--screen-full` | off | Capture the whole main display instead |
| `--screen-every DUR` | `3s` | Capture interval |
| `--no-summary` | | With `--live`: don't keep the running summary (see below) |
| `--summary-every DUR` | `3m` | Running summary update interval |

### Running summary and questions during a meeting

`record --live` keeps a running summary by itself — no second terminal. Every 3 minutes (`--summary-every`) it sends the previous summary plus only the utterances finalized since then to `claude -p` (Claude Code's non-interactive mode, model `sonnet`) and writes `<name>.summary.org` next to the transcript:

```org
* 要約（14:21:07 更新、経過 21:03 までの発言）
** 要点 / ** 決まったこと / ** 宿題 / ** 未決の問い    ← rewritten every update
* 経過
** 00:05〜03:02（14:03:10 更新）                      ← one entry per update, appended
- リリース日を 1/27 に一週間ずらすことで合意した（02:40）
** 03:02〜06:10（14:06:12 更新）
- …
```

The 要約 part is the whole meeting so far and is rewritten each time; the 経過 part grows downward with what each interval added (topics, decisions, tasks, with the meeting time of the utterance), so you can see when things were decided. Nothing is sent when there is nothing new, and a final update runs after the recording stops. Open the file in Emacs with `M-x auto-revert-mode` (or `global-auto-revert-mode`) to watch it grow. `claude` must be on `PATH` (dualtap says so and records without a summary otherwise); it runs without hooks or session files, with only the Read tool. Each update costs one `claude -p` call (about 6 s and a few cents with Sonnet); use `--no-summary` to turn it off.

`dualtap summarize` makes the same file on its own — for a recording started with `--no-summary` (it follows the running `record --live` and stops with it; `--every`, `--model`, `--claude`), or for a finished transcript (`dualtap summarize <name>.transcript.jsonl --once`). It refuses to follow a recording that is already summarizing itself, so the two never write the same file.

To ask questions, start Claude Code through dualtap in another pane:

```sh
dualtap claude               # follows the running record --live (or pass <name>.transcript.jsonl)
dualtap claude -- --model sonnet   # options after -- go to claude
```

This is the normal interactive Claude Code, started with a `UserPromptSubmit` hook (passed with `--settings`, so your own settings are untouched) and a short system prompt. Every message you send carries the utterances and screen changes finalized since your previous message, so you can just ask 「今決まったことは」 or 「ここまでを要約して」. Nothing is sent while you are not asking, so an idle session costs nothing. The hook keeps a cursor per Claude Code session in `~/Library/Caches/dualtap/claude/`.

Without `dualtap claude`, any Claude Code can read the transcript itself. `dualtap transcript` prints the live transcript as `[mm:ss 自分|相手] text` lines (`--since 10m`, `--tail N`, or a path for a finished meeting). The skill in `contrib/claude-code/skills/dualtap-meeting` tells Claude Code how to use it; install it with:

```sh
ln -s "$PWD/contrib/claude-code/skills/dualtap-meeting" ~/.claude/skills/dualtap-meeting
```

## How it works

- **System audio** (`SysTap`): creates a system-wide Core Audio process tap and a private aggregate device, then writes the tap's stream to a WAV. Playback is not muted — you still hear everything.
- **Microphone** (`MicTap`): probes candidate input devices (explicit → built-in → physical → default), picks one that delivers non-silent audio, and pins it so a default-input change can't hijack the recording. It reconfigures automatically if a device is switched or unplugged mid-recording.
- **Combine**: on stop, each source is normalized to 16-bit mono at the target rate with `afconvert`, then interleaved into an L=mic / R=sys stereo file (or emitted separately).

The mic and system tracks run at independent clocks, so they're recorded separately and combined at the end rather than mixed in real time.

## License

MIT — see [LICENSE](LICENSE).
