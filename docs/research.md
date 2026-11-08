# Closy: notes and measurements

How Closy works and why it works that way: research, measurements and the options that were tried and dropped. The short description and the setup are in the [README](../README.md).

## What comes from Cluely

The feature set follows the Cluely overlay as its documentation describes it ([Live Insights](https://docs.cluely.com/feature/liveinsights), [Settings](https://docs.cluely.com/feature/settings), [Changelog](https://docs.cluely.com/changelog)), adapted to job interviews:

| Cluely | Closy |
|---|---|
| Assist, ⌘↩: an answer from the conversation and the screen | ⌥⌘↩ and “What to say”; the screen goes along in Screen mode |
| Get Answer, ⌘⇧↩: solve what is on the screen | dropped (05.11.2026): it sent the screen without the question. Screen mode sends both; ⌥⌘A queues extra screens |
| Use Screen / Smart in the input field | dropped from the overlay: Screen is the mode, “Smart” lives in Settings; once with ⌥⌘⇧↩ or `!question` |
| What should I say / Follow-up questions / Fact check / Recap | “What to say” and “Fact check” on the card, ⌥⌘↩ / ⌥⌘2. Follow-ups and recap were dropped (unused; the prompt already covers questions at the end and consistency) |
| Modes (Customize Cluely) | “Auto · Screen” on the top bar, ⌥⌘M (Code and SD merged on 05.11.2026); one profile per company |
| Chat / Transcript | the “Answer / Transcript” tabs, ⌥⌘Y |
| “Sent with screenshot”: what the model saw | screenshot thumbnails next to the question |
| Reasoning in the chat | off: visible reasoning delayed the first token by about 1.7 s |
| ⌘R: clear the context | ⌥⌘R twice |
| — (Closy's own) | the eye icon on the top bar: green and crossed out (out of the share, the default at every launch) or a red eye with a thin red edge around the overlay (the usual hairline in red); the same switch at the top of Settings |
| ⌘\\ to hide, ⌘ + arrows to move, dragging | ⌥⌘\\ or ✕, ⌃⌥⌘ + arrows, drag by the top bar (anywhere except the buttons) |
| Pause, stop, session timer | listening toggle and ■ (twice: new interview); the timer was dropped |
| Meeting notes and a follow-up email | dropped: the Transcript tab and the session log keep the whole call |

Deliberately left out: “Who am I talking to” (of little use in an interview), Dynamic Insights (Cluely itself replaced them with Assist in October 2025; Closy answers automatically instead).

## How it works

```
system audio ─▶ Core Audio process tap ─▶ VAD segmentation ─▶ Phonon-2.5 (MLX) or Whisper (ANE)
                                                                   │
screen ─▶ ScreenCaptureKit (without Closy's windows) ─▶ JPEG ≤ 1568 px ┤
                                                                   ▼
        overlay (SwiftUI, NSPanel) ◀── token stream ◀── agent.mjs (Claude Agent SDK) ◀── transcript + screenshots + profile
```

- `Sources/Closy/Stealth.swift`: keeping windows out of capture, the self-test, screenshots (display or window, a fingerprint for “the screen changed”).
- `Sources/Closy/Prompt.swift`: the system prompt and the message of every turn.
- `Sources/Closy/AppState.swift`: questions made of several pieces with re-recognition, the adaptive wait, auto answers, the watchdog with retry.
- `Sources/Closy/ReplayCLI.swift`: `--replay` to test the whole chain on a recording.
- `Sources/Closy/Audio.swift`: process tap, microphone, resampling, VAD.
- `Sources/Closy/Phonon.swift` + `stt/phonon_sidecar.py`: Phonon-2.5, its venv, language detection by text.
- `Sources/Closy/Transcriber.swift`: Whisper (the alternative engine) and picking the language out of the uk/en pair.
- `Sources/Closy/Credentials.swift`: Claude Code's own sign-in status, an optional API key from `.env`, the usage numbers.
- `Sources/Closy/Localization.swift`: interface text in Ukrainian, Russian and English.
- `sidecar/agent.mjs`: Agent SDK sessions, warm-up, `interrupt()`, a shared context for both models.

### Invisibility during screen sharing (research, November 2026)

- **Measured 04.11.2026 on macOS 15.5** (`Closy --stealth-test`, captures of windows built like the overlay and of the real overlay while a ScreenCaptureKit stream was running, as during a Meet share). There are two capture paths: ScreenCaptureKit (Meet in Chrome logs `SCStream` when a share starts; the new Zoom and Teams) and the old `CGDisplayStream`, which apps built with an old SDK still get. The old path applies no exclusions at all, so its frame shows what goes to your monitor: in the “both layers” mode it showed a grey slab, exactly as on the photo of the user's screen.

  | Method | The interviewer in Meet, Zoom, Teams | Apps on the old capture path | **Your own display during a share** |
  |---|---|---|---|
  | **`sharingType = .none` (default, like Cluely)** | **no window** | window visible with its text | **normal** |
  | `CGSSetWindowCaptureExcludeShape` (like Chromium, [crrev.com/c/5982882](https://chromium-review.googlesource.com/c/chromium/src/+/5982882)) | grey rectangle | grey rectangle | **grey rectangle** |
  | both layers | no window | grey rectangle | **grey rectangle** |

  The exclusion shape does not hide the window. While any capture runs, it paints the whole window frame grey, both in the capture and on your monitor. That was the “grey square” in Discord and Meet (the shape was the default until 04.11.2026). Settings with `stealthRevision` < 2 are reset to `sharing` once. Apple calls `sharingType = .none` legacy and advises against relying on it, so this table needs re-checking after macOS updates.
- **The method is chosen in Settings → Stealth → How to hide windows from capture** and applies at once. To check: `~/Applications/Closy.app/Contents/MacOS/Closy --stealth-test` from a terminal with Screen Recording access, or the self-test in Settings. A cyan backdrop goes under the window being tested, so the test tells “hidden”, “visible” and “grey rectangle” apart (an earlier version counted grey as hidden).
- No separate GPU rendering is needed for this: WindowServer applies the exclusion while compositing. The glass is a single `NSVisualEffectView` (the blur happens in WindowServer). The only constant animation is the particles in the status strip. They are a `CAEmitterLayer`: Core Animation simulates and draws the dots, the app does no work per frame. Measured 04.11.2026: 0.00 s of Closy CPU time over 10 s. A SwiftUI `Canvas` + `TimelineView` version re-laid out the whole window 30 times a second and took about 14% of a core. With Reduce Motion on, the particles are off.
- The status strip always has the same height (two lines): a notice or the state, and the speech being recognized below it. The card does not jump when someone starts or stops talking.
- System audio capture starts off the main thread. Without the System Audio Recording permission (after every ad-hoc rebuild) creating the tap waits 90 s for it, and on the main thread that froze the whole overlay.
- The rest: the panel never activates and never becomes key on a click (`acceptsFirstMouse`, `becomesKeyOnlyIfNeeded`), so focus stays in the browser and the tab gets no blur. The cursor keeps its shape over it. No Dock icon, no ⌘Tab, no Mission Control, no menu bar icon. No menus, popovers or tooltips: each of them is a separate window that would end up in the capture.
- The window moves by its top bar: an `NSView` behind the whole bar calls `performDrag`, and the text and icons on the bar skip hit testing, so a press anywhere but a button moves the window. Checked on the real app with synthesized mouse events (04.11.2026): a drag on the word “Closy” moved the window by exactly the drag distance, a drag on the card did not move it.
- Buttons are a compromise. While the cursor is over the overlay, the page below sees the mouse leave (mouseleave), and a click there does not reach it. Hotkeys do not move the mouse. For maximum stealth: Settings → Assistant → Appearance → “The overlay lets clicks through”, then only hotkeys work.
- Sharing a **window** rather than the whole screen is the safest: then the overlay is never in the frame, whatever the API.
- Limits:
  - proctoring agents on the computer itself see processes, and the overlay does not hide from them;
  - if Apple removes the private symbol, the self-test shows that the exclusion shape is not found.

### How a question is caught (reworked 04.11.2026)

- **A question is all the pieces up to a pause.** The segmenter cuts speech after 0.7 s of silence, and an interviewer with shaky English makes such pauses mid-sentence. Pieces join into one question if the silence before the new one was at most 5 s (2.5 s if an answer is already on screen or the model decided it was not a question).
- **After every piece, the whole question is recognized again as one piece.** Measured on strongly accented English (the Milena voice): piece by piece “R8 limit.” / “Форепа обликэпи.” / “Vis Samsung like a hundred million users”, as a whole “design a rate limiter for a public app with something like a hundred million users”. Phonon takes 84–158 ms for 9–11 s of audio. The language also stops jumping: piece by piece the accent produced Cyrillic and “Ukrainian”.
- **The wait for more adapts.** 0.4 s after “?”, at least 2 s after a comma or a dangling “and / for / що / для”, 1.4 s after a short piece, 0.8 s otherwise (the “Pause before answering” setting). If the interviewer goes on after the answer has started, the answer is redone for the whole question, and the model gets a note: “this continues the question, answer it as a whole”.
- **Nothing happens silently.** The status line shows “Speaking: …”, “Waiting in case they go on · answer in 0.4 s”, “Writing the answer · 1.3 s”, “Not a question: thanks · ⌥⌘↩ answer anyway”. An answer starts with how the model understood the question, and that shows in the bubble.
- **The model answers when in doubt.** “—” only for a plain “thanks”, “ok”, or a story about the company; with a short reason.
- **Watchdog.** No first word within 7 s (12 s for the smart model): the request goes out again by itself and a stuck session is interrupted. If that does not help, the error shows in the card.
- **Testing without a call:** `Closy --replay recording.wav` runs a recording through the same chain in real time and prints a timeline. A run “a question with pauses → thanks → a question in four pieces” (35 s): both questions joined and understood as a whole, “thanks” skipped with a reason, about 2.5 s from the end of speech to the first text (0.7 s end of phrase + 0.4 s wait + 1.3–1.6 s model).
- A session pool with a spare warm session was tried and removed: interrupting the current answer costs 0.1–0.3 s, and the pool was not faster.

### Screen: live coding and system design

Screen access needs the macOS Screen & System Audio Recording permission (System Settings → Privacy & Security). Captures go through ScreenCaptureKit, and Closy's windows are never in them.

- **When the screen goes to the model.** In Screen mode: ⌥⌘↩, typed questions and the fact check always carry a fresh capture, together with anything queued with ⌥⌘A. An auto answer attaches one only when the screen has changed noticeably since the last one: 32×18 fingerprints are compared, and a couple of typed characters stay below the threshold. In Auto mode nothing is captured. (A separate “solve the screen” key and a “Screen” toggle used to send the screen without the question or the question without the screen; dropped 05.11.2026.)
- **Who answers.** In Screen mode every request goes to the deep model (sonnet), even one without a new capture: that session has the earlier screenshots, the fast one does not, and a new deep session gets a fresh capture. On coding tasks sonnet starts answering in 0.7–0.9 s, while haiku thinks first. Checked 05.11.2026 with a Two Sum screenshot: a typed question found the planted bug (`j = i` on line 3) and gave the Map solution, first token 1.7 s; the next spoken question without a new capture answered about that code, first token 1.2 s. In Auto mode spoken questions go to the fast model (haiku) unless “Smart” is on.
- **What to capture.** The display under the cursor, or only the front window: a browser window with CoderPad gives larger code, and so does a Zoom window with the interviewer's whiteboard.
- **Live coding in steps** (default since 05.11.2026, Settings toggle; off restores the whole-solution prompt byte for byte). The first answer on a task: Clarify, Approach, “### Plan” (3–5 build stages, each with what it adds and why) and Code with stage 1 only. Every next ⌥⌘↩ reads the editor on the screenshot: a wrong typed line comes first as “### Fix”, then “### Code” starts with “Stage N of M: why” and continues right after the last typed line (≤ ~10 lines); a complete solution gets “### Done” (tests to walk through, complexity). Re-checked with stages: the plan had 5 stages; when the editor was ahead of the plan the model merged stages 2–4 under “Stage 2 of 5” (numbering can drift). Checked on Two Sum in three editor states (sonnet/low): only the first lines (first token 1.0 s); the `i <= nums.length` bug fixed first, then the rest (0.55 s); Done with three walked-through tests (0.75 s).
- **Live coding.** A new task: clarifying questions → approach and complexity → code in the editor's language → what to say. A bug or a failing test on screen: the line and the fix. “Optimize it”: only the change.
- **System design.** The model tracks the stage (requirements → estimates → API → data → diagram → deep dives) and gives the next step, not the whole design again. It sends diagrams as ASCII blocks to redraw on the whiteboard; if a board is already on screen (Excalidraw, Miro), it extends that one.
- **Preparation.** Once a month macOS asks for the screen recording permission again, and that system window is visible in a share. Before an interview, press “Test a screenshot” in Settings.
- **What it does not do.** Closy does not type code for you and does not read the editor through Accessibility: proctoring scripts notice both.

### Model (measured 04.11.2026, the real system prompt, Claude Code CLI / Agent SDK, subscription token)

Three spoken questions and three coding questions with a 1568×980 screenshot, each variant in its own process, high effort twice.

| | spoken question: first token / answer | code with a screenshot: first token / answer |
|---|---|---|
| haiku-5-5, low | 0.7–1.0 s / 3.3–3.7 s | 0.6–3.3 s / 2.3–5.4 s |
| haiku-5-5, high | 0.7–1.1 s / 2.8–3.2 s | 2.5–5.6 s / 3.9–7.2 s |
| sonnet-5-5, low | 0.6–2.4 s / 4.2–6.3 s (once 6.5 / 11 s) | 0.66–0.87 s / 4.4–6.6 s |

- On spoken questions haiku does not reason at any effort: high is not slower than low, and not smarter either.
- On a screenshot haiku high reasons and starts talking 2–4 s later. Sonnet low starts in 0.7–0.9 s and writes a fuller breakdown, so screenshots go to it.
- Visible reasoning (`display: "summarized"`) delayed the first token by about another 1.7 s, so it is off.

By default fast answers come from **Haiku 5.5 at effort low**, screenshots and `!question` from **Sonnet 5.5**. Both sessions stay warm, and both see the whole interview.

### Claude access and the usage meter (04.11.2026, Claude Code 2.1.318)

- **Sign-in.** Closy runs the user's own `claude` and lets it use its own sign-in (`claude auth login`, Anthropic's browser flow). Closy reads only the status: `claude auth status --json` gave `{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"pro",…}`. It never reads or stores a token. An earlier version took a `claude setup-token` token from `.env`; that was removed because Anthropic's [Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance) page says developers "may not collect, store, or intermediate Claude.ai credentials or session tokens".
- **Optional API key.** `ANTHROPIC_API_KEY` from the environment or `.env` replaces the sign-in. Claude Code ranks `ANTHROPIC_API_KEY` above `CLAUDE_CODE_OAUTH_TOKEN` and the Keychain login (code.claude.com/docs/en/authentication), so Closy removes the competing variables and passes exactly that key.
- **Usage numbers** come from the Agent SDK's `rate_limit_event`, built from the rate-limit headers of the answers. Measured: `unifiedWindows` held both windows, `{"five_hour":{"utilization":0.31,…},"seven_day":{"utilization":0.62,…}}`, utilization as a fraction. The event came on a session's first turn and then only when the numbers changed; in a 3-turn session it came once. Closy's warm-up turn at launch therefore fills the meter within seconds of the start. Not tested with a Console API key.
- **What an answer costs at API prices** (the SDK's `total_cost_usd`, the real Closy prompt of about 9.5k tokens, one long session): Haiku 5.5 about $0.0004–0.0006 per answer; Sonnet 5.5 $0.044 for the first turn (prompt cache write), then about $0.008. Screenshot turns not measured.

### Setup and runtimes (04.11.2026)

- `./install.sh` checks the Mac and Swift, installs Claude Code with Anthropic's installer if missing, signs in, creates the local signing identity, builds, and moves the app to `~/Applications`.
- `scripts/build.sh` bundles an official Node.js (24.22.2 LTS, SHA-256 pinned) into `Contents/Helpers`: Homebrew's `node` links `/opt/homebrew` libraries and cannot be bundled, and a GUI app does not see nvm and similar setups. The SDK's own Claude Code binaries (optional npm dependencies, about 260 MB) are skipped (`npm ci --omit=optional`).
- It also bundles uv (0.13.5). On first launch uv downloads a standalone CPython 3.12 into `~/Library/Application Support/Closy/python` and installs Phonon with `stt/constraints.txt`, the exact versions of the environment that was measured. Checked: the resolution with constraints is identical to that environment, and Phonon loaded (19 s, cached model) and answered a transcribe request under uv's Python 3.12.15.

### Speech recognition (measured on an M2 Pro, 03.11.2026, the same phrases)

| Phrase | Phonon-2.5 (default) | Whisper large-v3 turbo |
|---|---|---|
| Ukrainian, 6.7 s | **84–91 ms** | 1270 ms |
| English, 5.9 s | **73–80 ms** | 944 ms |
| Ukrainian, 4.6 s | **56–65 ms** | 988–1784 ms |

Phonon-2.5 by Fermion Research is Parakeet TDT 0.6B v3 compressed to 156 MB. It runs on the GPU through MLX, with a 7.9% error rate on Ukrainian (FLEURS). The model picks the language itself, so Closy detects it from the text: і/ї/є/ґ means Ukrainian, ы/э/ъ/ё Russian, Latin script English. The engine is switched in Settings → Assistant. Offline check: `~/Applications/Closy.app/Contents/MacOS/Closy --transcribe file.wav --engine phonon|whisper`.

### Languages

Whisper detects the language of every phrase, and the result is reduced to the uk/en pair: Whisper often hears Ukrainian as Russian, so any Slavic guess counts as Ukrainian. That language is passed explicitly with every request, and the answer, key points included, comes in the language of the question. The system prompt is written in English so that a third language does not pull the answers. Interview languages and the answer language are set in Settings.

The interface itself is in Ukrainian (default), Russian or English. The strings live in the code in Russian (the source and the key), and `Localization.swift` maps each to Ukrainian and English; `scripts/check-l10n.py` compares the keys in the code with the table (294 keys, none missing, 04.11.2026). Prompt text for the model is not localized.
