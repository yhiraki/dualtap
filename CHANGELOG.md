# Changelog

All notable changes to this project are documented here.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-03
### Added
- `record --live`: transcribe while recording with the on-device SpeechTranscriber
  (macOS 26+, default locale `ja_JP`, change with `--live-locale`). Mic and system
  audio are transcribed separately; each finalized utterance is appended to
  `<output>.transcript.jsonl` as one JSON object with `source` (`mic`/`sys`),
  `speaker` (`self`/`other`), `start`/`end` seconds, wall-clock `at` and `text`.
  The terminal meter shows the latest utterances and in-progress text, and
  `state.json` carries the transcript path so `monitor` shows it too.
- `summarize`: keep `<name>.summary.org` (要点 / 決まったこと / 宿題 / 未決の問い)
  updated every few minutes with `claude -p`, sending only the previous summary
  and the utterances finalized since; follows the running `record --live` and
  makes a final update when it stops. `--once`, `--every`, `--model`, `--claude`.
- `record --live` keeps the running summary itself (`--no-summary` to turn off,
  `--summary-every` for the interval). The summary file now also has a 経過 section
  that grows with each update's points (topics, decisions, tasks with meeting
  times), so it shows when things were decided.
- `transcript`: print the live transcript as `[mm:ss 自分|相手] text`
  (`--since`, `--tail`), plus a Claude Code skill (`contrib/claude-code/skills/
  dualtap-meeting`) for asking questions about the meeting in progress.
- `claude`: start an interactive Claude Code whose every message carries the
  transcript lines (speech and screen) finalized since the previous message,
  through a `UserPromptSubmit` hook (`claude-hook`) passed with `--settings`.
- `record --screen` (`--screen-app`, `--screen-full`, `--screen-every`): capture the
  meeting window every 3 s with ScreenCaptureKit, keep frames whose difference
  hash changed and then settled, save them under `<name>.screens/`, OCR them with
  Vision and append `kind: screen` lines to the transcript. `summarize` sends
  the changed screens' images to Claude with each update (at most 8), and
  `transcript` shows them as `[mm:ss 画面]` lines.
### Changed
- Release binaries are built on the `macos-26` runner with the macOS 26 SDK so
  they include `--live`; the build fails if the SDK is older. A `ci` workflow
  runs the tests and the universal build on pull requests.
- With `--live`, `state.json` is cleared only after the last utterances are
  written, so followers (`summarize`) see the complete transcript.

## [0.1.4] - 2026-07-09
### Fixed
- `record -o PATH`: when PATH has no extension, the container extension
  (`.m4a`/`.wav`) is now appended, matching the default output name.
  Previously the file was written without an extension.

## [0.1.3] - 2026-07-04
### Added
- Scheduled start for `record`: `--delay DUR` (relative) and `--start-at TIME`
  (wall-clock `HH:mm[:ss]`), shown as a countdown until recording begins.
- Auto-stop for `record`: `--duration DUR` (alias `--for`) and `--stop-at TIME`;
  when both are given, recording stops at whichever comes first.

## [0.1.2] - 2026-07-04
### Added
- `-x, --exec CMD` option for `record`: run a command via `/bin/sh` after the
  recording is saved. `{}` and `$DUALTAP_OUTPUT` expand to the output path.

## [0.1.1] - 2026-07-01
### Added
- Release workflow: tag push (`v*`) builds a universal binary and attaches it to
  a GitHub Release.

## [0.1.0] - 2026-07-01
### Added
- Initial release: record microphone and system audio together on macOS via the
  Core Audio process-tap API, no BlackHole. `record`, `monitor`, `devices`, and
  `menubar` subcommands.

[Unreleased]: https://github.com/yhiraki/dualtap/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/yhiraki/dualtap/compare/v0.1.4...v0.2.0
[0.1.4]: https://github.com/yhiraki/dualtap/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/yhiraki/dualtap/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/yhiraki/dualtap/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/yhiraki/dualtap/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/yhiraki/dualtap/releases/tag/v0.1.0
