# Robin

A macOS menu-bar thinking aid. It listens to one app window (its audio + what's on screen)
and your microphone, follows the conversation with Claude, and shows tiny hints in a
floating overlay — the answer to a quick fact question, a few cues to start a harder one,
or "Don't forget…" while you're answering.

```
window audio (THEM) ─┐                         ┌─ screenshot when the screen changes
                     ├─ Gemini Live transcribe ─┤
microphone (ME) ─────┘   (~0.3 s after pause)   └─► one ongoing Claude conversation ─► overlay
```

## Build & run

```
./build.sh && open build/Robin.app
```

Uses `swiftc` from the Command Line Tools (no Xcode needed). `build.sh` works around the
CLT 16.x "redefinition of module 'SwiftBridging'" bug automatically. macOS will ask for
Screen Recording and Microphone access the first time (and Speech Recognition if you use
`"stt": "apple"`). With ad-hoc signing, macOS may re-ask after each rebuild; set
`SIGN_IDENTITY="Apple Development: …"` to avoid that.

## Use

The **Session Setup** window opens at launch (also bird icon → Session Setup…, ⌘,):

1. **Situation** — Auto / Interview / Presentation / Meeting, plus an optional description
   ("Senior Backend interview at Ledgerly with Dana, 45 min, system design focus").
2. **About me** — optional free text.
3. **Context files** — a folder with your resume, job post, slides, notes (.md .txt .docx .rtf .pdf, images).
   **Prepare** reads them and has Claude build a briefing (your stories and numbers, the situation,
   likely questions with cues, key facts) plus a vocabulary list for transcription. The result is
   cached by file contents, so preparing again is instant. Expand "Briefing" to review it.
4. **Listen to** — the call/meeting window. Its audio is THEM; your mic is ME.
5. **Start** — prepares if needed, loads the briefing, pre-warms Claude's cache, starts listening.

**Screenshots are opt-in** (Setup → Screen → "Share screenshots with Claude"). When on, they follow
**whichever window you're looking at** (or just the call window), skipping Robin's own windows, and a
screenshot is sent only when the screen visibly changed. A camera icon in the overlay shows when
Claude can see your screen. Off (the default) keeps turns lean: conversation + context files only.

| Hotkey | Action |
|---|---|
| ⌃⌥Space | Hint now (never skips) |
| ⌃⌥H | Show/hide overlay |
| ⌃⌥C | Clear hints |

**New Conversation** in the menu starts a fresh Claude context (Start always does).

## Config — `~/.config/robin/config.json` (chmod 600, holds API keys)

| Key | Default | Notes |
|---|---|---|
| `apiKey` | — | Anthropic key (or `ANTHROPIC_API_KEY`) |
| `model` / `effort` | `claude-opus-5-5` / `low` | `claude-haiku-5-5` is faster/cheaper |
| `situation` | `auto` | `interview`, `presentation`, `meeting` |
| `aboutMe` | — | Default "about me" (combined with the setup window's). Claude never invents your history. |
| `screenshots` | `off` | Initial setting for the setup toggle: `off`, `active` (window you're looking at), `call` |
| `fast` | `false` | Initial setting for the setup window's **Fast mode** toggle (Opus only; ~2× price) |
| `prepModel` | `claude-opus-5-5` | Model that writes the pre-session briefing |
| `stt` | `gemini-live` | `gemini` (batch, ~4 s) or `apple` (on-device) |
| `geminiApiKey` | — | or `GEMINI_API_KEY` |
| `vocabulary` | `[]` | Jargon to bias transcription (`["GiST", "B-Tree"]`) |
| `speechLocale` | `en-US` | Transcription language |
| `triggers` | `["THEM","ME"]` | Whose speech triggers a Claude turn (others are still included as context) |
| `silenceSeconds` | `1.0` | Pause that ends an utterance |
| `showLiveTranscript` | `true` | Show the last heard line in the status pill |

## The overlay

```
● Interview · Listening              ⚡ [📷 Screen off]   ← click to share your active window (⌃⌥S)
QUESTION      short version of the interviewer's current question
ANSWER        canonical cues for it (a single fact → just the fact)
DON'T FORGET  while you answer: important points you haven't said, unanswered parts,
              or "✗ …" for a major mistake (clears itself when you've covered them)
ASK BACK      only when useful: clarifying questions before an open question,
              your questions when invited, a follow-up in a meeting
```

- Mic = **ME** (you); call audio = **THEM**. Only THEM's questions drive QUESTION/ANSWER; what you say
  feeds DON'T FORGET, and your clarifications ("so you mean…?") refine the answer.
- Claude sends only the parts that change (`Q:` `A:` `F:` `B:` or `SKIP`), so the panel updates in place.
- The Claude conversation is append-only (replies are replayed exactly as received) and cached;
  it restarts with a transcript summary if it grows past ~180k tokens.

## Evals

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
`{"pause": seconds}`, `{"hintKey": true}`. `expect.kind` is `hint`, `answer` (≤2 bullets),
`dontForget`, `correction`, `skip` or `any`; `expect.mention` lists required terms (`"a|b"` = either).
Top-level: `situation`, `situationText`, `aboutMe`, `contextFolder` (relative to the scenario file;
goes through the same prepare → briefing → pre-warm path as Start), `sttLatency` (0.8), `wordsPerSecond` (2.6), `gap` (0.7).
