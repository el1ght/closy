<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
    <img src="docs/logo-light.svg" width="88" height="88" alt="Closy">
  </picture>
</p>

<h1 align="center">Closy</h1>

<p align="center">
  <b>A live call assistant for macOS.</b><br>
  It transcribes the call on your Mac and, while the conversation goes on, suggests what to say next,<br>
  built from your own notes about yourself and the context. In Screen mode it also sees your screen: code and diagrams.
</p>

<p align="center">
  <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-required-333333">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
  <img alt="Claude Agent SDK" src="https://img.shields.io/badge/Claude-Agent%20SDK-D97757">
  <img alt="MIT license" src="https://img.shields.io/badge/license-MIT-3B82F6">
</p>

https://github.com/user-attachments/assets/503d7817-f222-4c8f-b62e-1e5d8974b48b

## What it does

- **Transcribes the call on your Mac.** System audio through a Core Audio process tap (no virtual audio driver), your microphone optionally. Phonon-2.5 on MLX takes 60–90 ms per phrase on an M2 Pro; Whisper is the alternative engine. Ukrainian, Russian and English.
- **Suggests what to say.** Key points plus a ready answer in the first person, built from your profile: your experience, the stories behind it, the context of the call and your notes. It follows the language of the conversation and avoids the usual AI phrasing.
- **Sees the screen in Screen mode.** Switch the top bar from Auto to Screen, and every hint, spoken or typed, goes with a screenshot: the task and your code (an editor, a shared coding pad) or a whiteboard. The question and the screen arrive together, so you get the solution, the next step or the fix for the line that is wrong. The model tells code from system design by itself.
- **Live coding in steps** (Settings → Assistant → “Code in steps”, on by default). The first hint on a task gives the clarifying questions, the approach, a plan of 3–5 build stages and only stage 1; each next `⌥⌘↩` reads your editor on the screenshot and adds the next stage (“Stage 2 of 4: what it adds and why”) right after where you stopped, so you can follow how the solution is built. A wrong line you typed comes first as “Fix”, and a finished solution gets “Done” with test cases to walk through and the complexity.
- **You choose whether it is in your screen share.** The eye on the overlay: green and crossed out, the overlay stays out of Zoom, Google Meet and Teams captures while you see it as usual; a red eye, it is shared like any window, and a thin red edge runs around the overlay as a reminder. Every launch starts hidden, showing it takes ⌥-click, and a screen share that starts while it is shown hides it again.
- **Never steals focus.** Its buttons work without activating the window, the browser keeps the keyboard, and everything has a global hotkey.
- **Runs on your own Claude account,** through your Claude Code sign-in. A small meter shows how much of your plan is used, so it does not run out mid-call.
- **Fact check** of the latest topic (and of the screen in Screen mode): who got what wrong and how to put it right politely.
- **One profile per company or project,** session logs, and the full transcript in its own tab.

**Interface in Ukrainian (default), Russian or English:** switch it at the top of Settings, it applies at once.

## Requirements

| | |
|---|---|
| Mac | macOS 15 or later, Apple Silicon |
| Swift | Xcode or the Command Line Tools (`./install.sh` offers to install them) |
| Claude | a Claude subscription with Claude Code (Pro, Max, Team, Enterprise) or a Claude Console account |

That is all. `./install.sh` sets up the rest: Claude Code; Node.js for the Claude Agent SDK, bundled into the app; and uv, also bundled, which fetches Python for the speech engine on first launch. Nothing goes through Homebrew.

## Quick start

The repository is private: ask for access first, then clone it with your GitHub account (`gh auth login` once, or a personal access token as the password).

```sh
git clone https://github.com/el1ght/closy.git
cd closy
./install.sh
```

`./install.sh` skips whatever is already done:

1. checks the Mac and Swift;
2. installs [Claude Code](https://code.claude.com/docs/en/setup) with Anthropic's official installer if it is missing (it asks first), then signs you in: a browser window opens, Anthropic's own sign-in;
3. creates a local code-signing identity, so macOS remembers Closy's permissions across updates (macOS asks for your login password once);
4. builds Closy (the first build downloads Node.js and uv, a few minutes);
5. puts it into `~/Applications` and starts it.

Then, once:

1. **Profile.** Settings open by themselves the first time: Profile → **New** (see [Profiles](#profiles)).
2. **Speech engine.** The first start installs Phonon-2.5 (about 1.3 GB plus a 156 MB model, a few minutes). Later starts take about 5 s.
3. **Permissions.** macOS asks for **System Audio Recording** (and the microphone, if you turn it on). Screenshots need **Screen & System Audio Recording**: System Settings → Privacy & Security → Screen & System Audio Recording → Closy.

**Starting it later:** Spotlight → “Closy”, or open `~/Applications/Closy.app`. While it runs, `⌥⌘\` shows and hides the overlay and `⌥⌘,` opens Settings. Opening Closy again also brings the overlay back.

**Updating:** `git pull && ./install.sh`.

## Claude access

Closy has no login of its own. It runs your installed Claude Code through the [Claude Agent SDK](https://code.claude.com/docs/en/agent-sdk/overview), and Claude Code uses **its own sign-in** (`claude auth login`, done by `./install.sh`). Closy never sees or stores a password or a token; it only reads whether Claude Code is signed in.

**Settings → Assistant → Claude access** shows where Claude Code is and whether it is signed in, and **Check** re-reads the status and reconnects. If Claude Code is missing or not signed in, run `./install.sh` again: it installs Claude Code and opens the sign-in in your browser.

**A Console API key instead** (pay as you go, [platform.claude.com](https://platform.claude.com)): put `ANTHROPIC_API_KEY=…` into `.env` in this repository (`cp .env.example .env`; it is git-ignored) or into `~/.config/closy/.env`, then press **Check**. With a key set, Closy passes exactly that key to Claude Code.

> [!NOTE]
> Closy uses the sign-in of your own Claude Code on your own Mac, at your discretion. For products built on the Agent SDK, Anthropic's [Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance) page recommends API keys; that option is above.

### Usage meter

The top bar of the overlay shows how much of your plan is used, for the window closest to its limit: `◔ 5h 31%` (5 hours) or `◔ 7d 63%` (the week).

- **Grey** under 80%, **amber** from 80%, **red** from 95% or when Claude refuses. Crossing 80% also flashes a one-line notice with the reset time.
- Settings → Assistant lists every window with its reset time.
- The numbers come from the rate-limit headers that arrive with every answer (the Agent SDK's `rate_limit_event`). Closy warms up its session at launch, so the meter appears a few seconds after the start and then updates whenever the numbers change.
- With an API key there are no plan windows, so the meter is expected to stay hidden (not tested).

## Profiles

A profile is everything Closy knows about you for one company or project. The active profile goes into every suggestion.

| Field | File | What to put there |
|---|---|---|
| Resume | `resume.md` | your experience, exactly as you presented it to this company. It is the canon: suggestions never contradict its dates, companies, stack or numbers |
| Backstory | `backstory.md` | the story behind the resume: projects, architecture, numbers, conflicts and how you solved them, failures, why you left. The more concrete, the more alive the answers |
| Job | `job.md` | the context of the calls: the company, product, role, stack and team |
| Notes | `notes.md` | salary expectations, notice period, what not to say, tone |

**Kind:** each profile is a **Job interview** (the default) or a **Work defense**: defending your own lab, coursework or project before a teacher. The kinds have separate system prompts. A defense gets no resume, vacancy, salary or "invent the experience" rules. The four tabs become Work, How I did it, Assignment and Notes, and the files of the work are the canon. Both kinds share the injection rules, the answer format and the request modes. Facts never cross profiles: the prompt is built from the active profile only, each profile has its own text copy of its folders, and switching the profile or its kind starts a new session with an empty history.

**Answer language:** each profile has its own. **As in the question** (the default) answers in the language the question was recognized in, for calls that switch between languages. A fixed language (Українська, English, Русский) answers only in that one, even when speech recognition writes the question in another language. Phonon picks the language itself and cannot be told one, so a Ukrainian question sometimes comes out as English words. Saved in `profile.json` as `"answerLanguage"`.

**In the app:** Settings (`⌥⌘,`) → Profile → **New**. Fill in the four tabs; **Import file…** takes PDF, DOCX, RTF, TXT and Markdown. **Duplicate** starts a new company from the same story. Changes save themselves and apply from the next question.

**As files:** each profile is a folder in `~/Library/Application Support/Closy/profiles/`, holding `profile.json` (`{"name", "role", "kind", "folders"}`, kind `interview` or `defense`) and the four Markdown files. Start from the template in [`examples/profile`](examples/profile):

```sh
cp -R examples/profile ~/Library/Application\ Support/Closy/profiles/acme
open ~/Library/Application\ Support/Closy/profiles/acme      # edit the four .md files
```

Then open Settings (`⌥⌘,`): the profile list is re-read every time Settings opens. Edits to the Markdown files apply from the next question, even mid-call.

### Folders

When your material does not fit into four text fields (stories, notes, project docs, interview prep, a pile of CV versions), point the profile at whole folders instead: Settings → Profile → **Folders** → **Add folder or file…**. The paths are saved in `profile.json` as `"folders": ["/Users/you/notes", …]`.

- **What is read:** Markdown, plain text, PDF, DOCX/DOC/RTF/ODT, HTML and source code. Images, spreadsheets and scanned PDFs without a text layer are skipped. Hidden files and folders such as `node_modules` or `build` are ignored. Closy never writes to your folders.
- **Text copy:** the extracted text goes into `~/Library/Application Support/Closy/knowledge/<profile id>/`. Only changed files are read again, and edits apply from the next question.
- **What goes into the prompt:** files are added until the size set under **Straight into the prompt** is reached (200K characters by default). The order is:
  - entries in list order, so put the most important folder or file on top;
  - within a folder, notes (md, txt, docx) before PDF and HTML, newest first;
  - code and data last.

  A file whose text is mostly in the prompt already, such as a PDF and the HTML it was printed from, is skipped as a copy.
- **The rest:** the deep model (screenshots, `!question`, **Smart**) can search the text copy itself with Read/Grep/Glob, at most 4 calls per answer, and only inside that copy. The overlay shows `searching the files: …` meanwhile. Fast spoken answers only see what is in the prompt, because a search would add seconds before the first word.
- **Cost:** a bigger prompt makes fast answers more accurate. The first answer after a change takes longer while the prompt is cached again, and the plan limit runs out faster. Measured with haiku and the prompt cached: first token 0.67–0.69 s without folders, 0.74–0.87 s with 450K characters. The first answer after a change: 1.6 s without folders, 3.5 s with 450K characters.

**What makes answers good:** real numbers and names in the backstory, your own wording (answers borrow it), and short stories for the classic behavioral questions (conflict, failure, proudest project). Without such a story Closy invents a plausible one and marks the invented parts with ⚠.

## Hotkeys

All shortcuts use `⌥⌘`, so they clash neither with `⌘↩` (run code in CoderPad and the like) nor with `⌘⇧` + arrows (text selection). The system takes them before the browser sees them.

| Keys | Action |
|---|---|
| `⌥⌘\` | show / hide the overlay (`\` is the key above Return; launching Closy again also shows it) |
| `⌥⌘↩` | what to say now: from the conversation, even while the other side is still talking; in Screen mode from the screen too |
| `⌥⌘⇧↩` | one answer from the deep model (Settings → Assistant → “Smart” sends all of them there) |
| `⌥⌘A` | queue a screenshot (a task over several screens): the queue goes with the next hint |
| `⌥⌘2` | fact check of the latest topic (in Screen mode, of the screen too): who got it wrong and how to correct yourself |
| `⌥⌘M` | mode: Auto ↔ Screen (in Screen mode a screenshot goes with every hint) |
| `⌥⌘Y` | transcript / answers |
| `⌥⌘L` | listening on / off |
| `⌥⌘T` | ask in text: "shorter", "in English", any question; a leading `!` sends it to the deep model. Takes the keyboard, Esc gives it back |
| `⌥⌘↑` / `⌥⌘↓` | scroll the answer or the transcript |
| `⌥⌘←` / `⌥⌘→` | previous / next answer |
| `⌃⌥⌘` + arrows | move the overlay (or drag it by its top bar) |
| `⌥⌘⌫` | stop the answer and clear the screen |
| `⌥⌘R` twice | new conversation: forget the context (the first press only warns) |
| `⌥⌘,` | profiles and settings |

Navigation and action shortcuts are registered only while the overlay is on screen: hide it, and other apps get those keys back.

## Screen-share visibility

The eye on the top bar answers one question: **is Closy in my screen share right now?**

| The eye | Others in the call | You |
|---|---|---|
| green, crossed out (every launch starts here) | do not see the overlay or Settings in Zoom, Google Meet, Teams | see everything as usual |
| red | see the overlay and Settings like any other window | see a thin red edge around the overlay |

A click hides Closy; **showing it takes ⌥-click**, and in Settings a second click. The eye sits on the bar that drags the window, so a press meant to drag used to switch Closy into the share without the window moving. On 02.12.2026 a teacher saw the overlay in a Zoom share that ran through ScreenCaptureKit, where a hidden window is left out. That switch was not logged then, so this is the likeliest cause, not a proven one. A one-line notice confirms every change, and the session log records it. There is no hotkey for it on purpose.

**Closy also watches for shares.** When any app starts streaming the screen (Zoom, Meet, Teams, a recorder), the overlay says “Screen share in progress: Closy is hidden”. If Closy was shown at that moment, it hides itself first.

How “hidden” works, measured on macOS 15.5 (04.11.2026; Zoom 7.1.9 checked 02.12.2026 from its own log: it shares through ScreenCaptureKit):

| Method (Settings → Stealth) | Zoom, Meet, Teams (ScreenCaptureKit) | Apps on the legacy capture API | Your own display during a share |
|---|---|---|---|
| **`sharingType = .none`** (default) | **not visible** | visible | **normal** |
| `CGSSetWindowCaptureExcludeShape` | grey rectangle | grey rectangle | **grey rectangle** |
| both | not visible | grey rectangle | **grey rectangle** |

- Apple calls `sharingType = .none` legacy, so re-check after macOS updates: Settings → Stealth → self-test, or `~/Applications/Closy.app/Contents/MacOS/Closy --stealth-test` from a terminal with Screen Recording access.
- Sharing a **window** instead of the whole screen keeps the overlay out of the frame whatever API the app uses.
- Every window of the app is kept out of capture, not only the overlay and Settings: pop-up menus (the pickers in Settings), tooltips, the folder picker and alerts are windows of their own and are shared by default. A guard checks them every 0.1 s, catches a menu about 1 ms after it opens, and, while someone captures, asks WindowServer directly. `--share-guard-test` checks all of this.
- The overlay itself has no menus, popovers or tooltips.

The full research, including why the grey rectangle happened, is in [docs/research.md](docs/research.md).

## How it works

```
system audio ─▶ Core Audio process tap ─▶ VAD ─▶ Phonon-2.5 (MLX) or Whisper (ANE)
                                                        │
screen ─▶ ScreenCaptureKit (without Closy's windows) ───┤
                                                        ▼
  overlay (SwiftUI, NSPanel) ◀── token stream ◀── agent.mjs (Claude Agent SDK) ◀── transcript + screenshots + profile
                                                        │
                                   your `claude` with its own sign-in (or an API key)
```

| File | What it does |
|---|---|
| `Sources/Closy/AppState.swift` | multi-part questions with re-recognition, adaptive wait, auto answers, watchdog with retry |
| `Sources/Closy/Prompt.swift` | the system prompt and the message of every turn |
| `Sources/Closy/Credentials.swift` | Claude Code's sign-in status, an optional API key, the usage numbers |
| `Sources/Closy/Agent.swift` + `sidecar/agent.mjs` | Agent SDK sessions (prewarmed, interruptible, shared context for both models) |
| `Sources/Closy/Audio.swift` | process tap, microphone, resampling, VAD |
| `Sources/Closy/Phonon.swift` + `stt/` | Phonon-2.5, its Python environment (uv, pinned versions), language detection by text |
| `Sources/Closy/Transcriber.swift` | Whisper (the alternative engine) |
| `Sources/Closy/Stealth.swift` | keeping windows out of capture (or not, the eye), the guard over every window and share detection, self-test, screenshots |
| `Sources/Closy/ShareGuardTest.swift` | `--share-guard-test` |
| `Sources/Closy/Overlay.swift` | the overlay |
| `Sources/Closy/Localization.swift` | interface text in Ukrainian, Russian and English |
| `install.sh`, `scripts/build.sh` | setup, the build, the bundled Node.js and uv |

By default, spoken answers come from **Haiku** (fast, first word in about 1 s) and screenshots and `!questions` from **Sonnet**. Both sessions stay warm and both see the whole conversation. Change the models in Settings → Assistant.

## Data

Everything stays on your Mac, in `~/Library/Application Support/Closy/`:

- `profiles/<id>/` — profiles (see above);
- `knowledge/<id>/` — the text copy of a profile's folders, rebuilt from them at any time;
- `sessions/*.md` — call logs: what was said, the suggestions, and timings;
- `phonon-venv/`, `python/` — the speech engine's Python environment;
- `settings.json`.

Closy sends only what Claude needs for a suggestion (the transcript, screenshots and your profile), through your own Claude account. The first launch downloads the speech engine and its model.

## Troubleshooting

| Symptom | Fix |
|---|---|
| “How do I start it?” | Spotlight → “Closy”, or `~/Applications/Closy.app`. Already running: `⌥⌘\` shows the overlay |
| `Claude Code not found` | run `./install.sh` again: it installs Claude Code |
| `Not logged in`, `401`, “Claude Code is not signed in” | run `./install.sh` again (it opens the sign-in), then Settings → Assistant → **Check** |
| macOS asks for permissions again after every update | let `./install.sh` create the signing identity (or run `scripts/make-cert.sh` once) |
| Nothing is recognized | allow **System Audio Recording** for Closy; the first start after an update can wait up to 90 s for it |
| Phonon does not install | check the network and the notice on the overlay; meanwhile Closy works on Whisper |
| The overlay is a grey box in the share | Settings → Stealth → the default `sharingType` mode, then the self-test |

Command-line checks without a call:

```sh
APP=~/Applications/Closy.app/Contents/MacOS/Closy
$APP --stealth-test                              # what each capture path sees
$APP --share-guard-test                          # menus and stray windows hidden; a share hides Closy
$APP --replay recording.wav                      # the whole chain on a recording, in real time
$APP --transcribe phrase.wav --engine phonon     # or --engine whisper
$APP --snapshot /tmp/closy                       # the overlay as PNGs (screenshots never show it)
```

For development: `scripts/build.sh --run` builds into `build/Closy.app` and starts it from there.

## Legal

Closy is legal, general-purpose software: it runs on your own Mac, transcribes the audio your Mac plays, and shows text only to you. It is provided as is, without warranty of any kind, under the [MIT license](LICENSE).

**Any use of Closy is at the user's own risk and responsibility.** You decide how and where to use it, and you alone are responsible for complying with the laws that apply to you (for example, rules on recording or transcribing calls, which differ between countries), the terms of the services you use, and the rules of each conversation. The authors and contributors accept no liability for how Closy is used.

## License

[MIT](LICENSE) © 2026 Closy contributors
