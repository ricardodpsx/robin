# Robin

I'm forgetful, especially during presentations, meetings and interviews. I usually know the thing, I
just don't remember to say it until the call is over.

Robin is a small Mac app that helps me with that. It listens to the call and sees the active windows and where the mouse is, and shows short hints in a
little floating window: the question I was just asked, a few keywords to get me going, and things I
may be leaving out while I talk.

<img src="docs/overlay-presentation.png" width="408" alt="The Robin overlay, showing a question, short answer hints, a don't-forget reminder and a question to ask back">

**The hints are very short and focus on keywords, so you still need to know what you're talking about.
If you want a full answer handed to you, this isn't the right app.**

## What it shows

- **Question**: a short version of what the other person just asked, for when I lose track of it.
- **Answer**: a few keywords. If the question has a single answer ("What's the capital of
  Switzerland?"), just that.
- **Don't forget**: it listens to my answer too, and points out something I haven't mentioned, a part
  of the question I skipped, or a big mistake.
- **Ask back**: sometimes, a question worth asking them.

## Getting it running

You need:

- an Apple Silicon Mac with macOS 15 or later
- the Xcode Command Line Tools (`xcode-select --install`)
- an [Anthropic API key](https://platform.claude.com/), for the hints
- a [Gemini API key](https://aistudio.google.com/apikey), for the transcription. Without one, Robin
  uses Apple's speech recognition.

Put the keys in `~/.config/robin/config.json`:

```json
{
  "apiKey": "your Anthropic key",
  "geminiApiKey": "your Gemini key"
}
```

They're stored in plain text, so make the file readable only by you:

```bash
chmod 600 ~/.config/robin/config.json
```

Then build it and open it:

```bash
./build.sh && open build/Robin.app
```

macOS will ask for Screen Recording (that's also how it hears the call's audio) and Microphone access.
It may ask again after each rebuild, unless you sign the app with your own identity:
`SIGN_IDENTITY="Apple Development: …" ./build.sh`.

## Using it

1. Pick the window of your call. What comes out of it is the other person, what goes into your mic is
   you. Headphones help keep the two apart.
2. If you want, say what the call is about, and point it to a folder with your notes, slides or
   reports. Robin reads them beforehand, so the hints can use your own facts and numbers.
3. Press **Start**.

It lives in the menu bar, under the bird icon.

| Shortcut | |
|---|---|
| ⌃⌥Space | Give me a hint now |
| ⌃⌥S | Let it see the active window, or stop |
| ⌃⌥H | Show or hide the hints |
| ⌃⌥C | Clear the hints |

Seeing the screen is off by default. When it's on, Robin looks at whichever window you're using, which
is handy if the questions are about some code or a slide.

## Good to know

- **Where things go**: audio goes to Google to be transcribed. The transcript, your context files and
  any screenshots go to Anthropic. It uses your own keys and there's no server of mine in between.
  Robin doesn't save recordings or transcripts, but it does keep the summary of your context files in
  `~/.config/robin/cache`.
- **Other people**: it listens to them too, so check the rules about that where you live, and whether
  the meeting or interview is fine with this kind of help. Robin doesn't hide from screen sharing.
- **Cost**: you pay for the API usage. Fast mode gets the hints out sooner, for about twice the price.
- **Mistakes**: it can be wrong or mishear things.

## How it works

```
call audio (them) ─┐
                   ├─ Gemini Live ─ transcript ─┐
microphone (me) ───┘                            ├─ one ongoing Claude conversation ─ hints
active window (only if turned on) ──────────────┘
```

It's plain Swift with no dependencies. Claude keeps the whole conversation in context and only sends
the parts of the window that change, or nothing if there's nothing useful to say. In my tests hints
usually show up around two seconds after someone stops talking.

Those tests are scripted interviews that run through the same code as the app. See
[evals](evals/README.md).

<details>
<summary>All the settings</summary>

In `~/.config/robin/config.json`. Only `apiKey` is required.

| Key | Default | |
|---|---|---|
| `apiKey` | | Anthropic key, or the `ANTHROPIC_API_KEY` variable |
| `geminiApiKey` | | Gemini key, or the `GEMINI_API_KEY` variable |
| `model` | `claude-opus-5-5` | Model that writes the hints |
| `effort` | `low` | Higher thinks more, but takes longer |
| `fast` | `false` | Start with fast mode on (Opus only) |
| `prepModel` | `claude-opus-5-5` | Model that reads your context files |
| `situation` | `auto` | `presentation`, `meeting` or `interview` |
| `aboutMe` | | Something about you that's always included |
| `screenshots` | `off` | `active` (the window you're using) or `call` |
| `screenshotMaxDimension` | `1280` | Longest side of the screenshots, in pixels |
| `stt` | `gemini-live` | `gemini` (slower) or `apple` |
| `geminiModel` | `gemini-3.5-transcribe` | Used with `gemini` |
| `geminiLiveModel` | `gemini-3.5-transcribe-live` | Used with `gemini-live` |
| `speechLocale` | `en-US` | Language of the call |
| `vocabulary` | `[]` | Words it tends to mishear, like `["GiST", "B-Tree"]` |
| `triggers` | `["THEM", "ME"]` | Whose speech can trigger a hint |
| `silenceSeconds` | `1.2` | How long a pause ends a sentence |
| `showLiveTranscript` | `true` | Show what it's hearing at the top of the window |

</details>

## License

[MIT](LICENSE)
