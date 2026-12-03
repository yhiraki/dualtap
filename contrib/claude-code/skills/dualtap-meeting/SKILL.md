---
name: dualtap-meeting
description: Answer questions about the meeting that is being recorded right now with `dualtap record --live`, from its live transcript (and its running summary). Use when the user asks about the current or just-finished meeting, e.g. 「今の会議で決まったことは」「さっき相手は何て言った」「宿題を洗い出して」「この 10 分の要点」「今の議論を踏まえて返答案を」, or mentions dualtap's transcript.jsonl / summary.org. Not for transcribing audio files after the fact.
---

# Questions during a live meeting (dualtap)

`dualtap record --live` appends every finalized utterance to `<name>.transcript.jsonl` while the meeting runs, and keeps `<name>.summary.org` up to date (unless started with `--no-summary`). Answer from those files; never guess what was said.

If the session was started with `dualtap claude`, new lines already arrive with each user message as `[dualtap: 会議の文字起こし …]`; read the file only for earlier parts.

## Read the transcript

1. Print it with the dualtap CLI (it finds the running recording through `~/Library/Caches/dualtap/state.json`):
   - `dualtap transcript --since 10m` — the last 10 minutes (use a window that fits the question)
   - `dualtap transcript` — the whole meeting so far
   - `dualtap transcript <path>.transcript.jsonl` — a finished meeting, or when no recording is running
   Output lines look like `[12:34 相手] …`: elapsed time since the recording started, then the speaker.
2. If the running summary exists next to the transcript (`<name>.summary.org`), read it for the big picture, but quote the transcript for specifics. Its `* 要約` part is the meeting so far; its `* 経過` part lists, per update interval (`** 00:05〜03:02`), what came up then — use it for "when was X decided" questions.

## Shared screens

If the recording runs with `--screen`, lines like `[12:30 画面] (画像 <name>.screens/00-12-30.jpg) …` mark moments when the shared screen changed, followed by the text read from it (OCR, may contain errors). For questions about slides, figures or numbers on screen, open the image with Read (the path is relative to the transcript's folder) rather than trusting the OCR text. Images are kept only for frames where the screen changed and stayed.

## Speakers

- `自分` = the user (the person recording, from the microphone).
- `相手` = everyone else in the call (system audio). Remote participants are **not** told apart; do not attribute a line to a named person unless the text itself makes it clear (e.g. someone is addressed by name).

## Answering

- Cite the time of the lines you rely on, e.g. 「（12:34 相手）」, so the user can find them in the recording.
- The text is speech recognition: expect misheard words, especially names and jargon. Correct only what context makes obvious, and say so when an answer hinges on an unclear word.
- Keep answers short; the user is in a meeting. Lead with the answer, then the supporting lines.
- If the transcript does not cover the question (not said yet, or said before recording started), say that plainly.
- Do not edit the transcript or summary files.
