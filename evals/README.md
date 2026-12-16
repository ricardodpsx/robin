# Evals

Replays a scripted conversation through the real `HintEngine` (same prompt, client, batching),
with audio replaced by text "spoken" at ~155 wpm and delivered after a simulated STT delay.
Screens are rendered from text. Prints per-line checks + latency, asks a Claude judge to grade
every hint, and writes a full trace to `evals/traces/`.

```
evals/run.sh evals/scenarios/backend-interview.json        # talk-only tech interview
evals/run.sh evals/scenarios/coding-screen-interview.json  # shared code/SQL screen
evals/run.sh evals/scenarios/ledgerly-interview-context.json  # context folder + window switching
evals/run.sh <scenario> --no-judge --speed 2
evals/run.sh <scenario> --audio      # natural TTS voices → real transcription (Gemini Live) → Claude
evals/run-all.sh [--audio] [--no-judge]   # whole suite + summary
```

**Audio mode** turns each line into speech with Gemini TTS (THEM = `Kore`, ME = `Charon`, override with
`"voices"`), lays the clips on two tracks (call audio / mic, with a faint mic noise floor), and streams
them in real time into the app's own transcribers. It adds transcription accuracy (WER per line, with
said-vs-heard diffs) and the delay from end of speech to final transcript. Clips are cached in
`evals/audio-cache/`. On the Gemini free tier, TTS is limited to 10 requests/day per model; the runner
falls back across TTS models, and a cold run of the full suite needs ~33 clips.

Scenario events: `{"who": "THEM"|"ME", "say": "…", "expect": {...}}`, `{"screen": {"title", "text"}}`,
`{"pause": seconds}`, `{"hintKey": true}`,
`{"shareScreen": true|false}`. `expect.kind` is `hint`, `answer` (≤2 bullets),
`dontForget`, `correction`, `askBack`, `skip` or `any`; `expect.mention` lists required terms (`"a|b"` = either).
Top-level: `situation`, `situationText`, `aboutMe`, `contextFolder` (relative to the scenario file;
goes through the same prepare → briefing → pre-warm path as Start), `sttLatency` (0.8), `wordsPerSecond` (2.6), `gap` (0.7).
