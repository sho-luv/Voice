<p align="center">
  <img src="icon.png" width="128" alt="Voice app icon" />
</p>

# Voice

**Local speech-to-text for macOS. Hold fn, speak, release. Text appears wherever your cursor is.**

Voice is a menu bar app that replaces cloud-based dictation with fast, private, local transcription. It works everywhere -- terminals, browsers, editors, chat apps -- while keeping your audio and transcriptions on your Mac.

<p align="center">
  <img src="docs/images/screens.png" alt="Voice 4.0: the home screen in Midnight and Paper, the Customize Your Look screen, and Support Voice" />
</p>

Built on [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (Parakeet and Whisper speech models) and [llama.cpp](https://github.com/ggml-org/llama.cpp) (local AI cleanup), both compiled into the app. Voice is free and open source, with no accounts, usage limits, or telemetry. Audio and transcripts never leave your Mac. The only network requests are the one-time model downloads from Hugging Face and the "Check for Updates" menu item. Inspired by [Wispr Flow](https://wispr.com).

---

## Quick Start

```bash
git clone https://github.com/sho-luv/Voice.git
cd Voice
./install.sh
```

That's it. The installer builds and signs the app, installs it to `/Applications`, and sets it to start at login. On first launch Voice downloads its speech model (356 MB, plus 1.07 GB for AI cleanup if enabled). On first launch macOS will ask for two permissions -- grant both:

1. **Accessibility** -- needed to detect the hotkey and inject text
2. **Microphone** -- needed to record audio

Reinstalling over an existing copy is guarded: each build is stamped with its git commit (shown greyed in the menu bar menu), and `install.sh` stops with exit code 3 if the installed Voice was built from a commit this checkout doesn't contain, listing the commits that would be lost. `./install.sh --dry-run` runs only that check; `--force` replaces the installed copy anyway.

## Usage

| Shortcut | Action |
|----------|--------|
| **Hold fn** | Push-to-talk. Records while held, transcribes on release. |
| **Double-tap fn** | Hands-free mode. Locks recording on for dictation. Tap fn again to stop. |
| **Escape** | Cancel the current recording. |

The push-to-talk key is configurable in Settings (fn, Right Option, Left Option, or Right Cmd).

A floating pill at the top of the screen shows what's happening. Your mic stands in front of it, swells with your voice and lights its lamp while it listens:

<p align="center">
  <img src="docs/images/overlay.png" width="420" alt="The recording overlay with the vintage, podcast and ribbon mics" />
</p>

| Indicator | Meaning |
|-----------|---------|
| Solid accent dot, lamp glowing | Recording (holding the key) |
| Accent ring | Hands-free mode |
| ⏳ THINKING... | Transcribing |
| ✓ + text preview | Done, the mic hops |
| ✗ + error message | Something went wrong, the mic shakes |

The menu bar icon (a waveform) also reflects the current state. Click it for options including **Paste Last** to re-insert the most recent transcription, and to switch microphones.

### Notetaker (meetings)

For long-form capture -- a meeting, a lecture, a call -- the menu bar has **Start Notetaker** / **Stop Notetaker**. Unlike hold-fn dictation, Notetaker is a passive, hands-off mode: it does **not** type or paste anything into the focused app, so you can keep working while it records. The menu bar waveform turns red while it's live.

It streams the audio straight to disk as it records (so an hour-plus session isn't held in RAM and a crash or quit doesn't lose it) and transcribes incrementally, appending to a running transcript file. Each session gets its own folder under `~/Library/Application Support/Voice/Transcripts/Notetaker/` (or wherever you point the transcript directory), named `notetaker_<timestamp>/`, holding both the audio (`.wav`) and the transcript (`.txt`). Sessions follow the same **Keep transcripts** retention as dictation history -- when a session is pruned, its audio and transcript are removed together. Notetaker needs only the microphone (no Accessibility, since nothing is injected). v1 saves the raw transcript; it runs no AI cleanup.

### Transcription History

When transcript saving is enabled, each finished transcription is written to a local text file. The current app lets you:

- Full-text search across all transcriptions
- Copy any past transcription to clipboard
- Choose the save directory
- Turn transcript saving on or off

Browse this from **Settings... > Transcription**. Saving is off for new installs; turned on, files go in `~/Library/Application Support/Voice/Transcripts` (owner-only) and are deleted after 30 days, or after 1, 7 or 90 days, or kept until you delete them (**Keep transcripts**). Installs that predate this keep saving to `~/Documents/Voice Transcripts` with no automatic deletion until you change it; if iCloud Drive syncs Documents, that folder is synced too. Nothing dictated into a password field (or while macOS secure input is on) is saved.

## The Look

Voice 4.0 shares the design language of Lock Chimes: one tactile 3D hero (a clay microphone you can click and flick-spin), very few colors, big compressed display type, mono spec-sheet labels, press-down buttons, and a synthesized click or clunk on every interaction. The hero is also a control: click it in the main window to start or stop hands-free dictation. While you hold fn, the same mic stands in the overlay pill and swells with your voice.

**Customize Look** (menu bar, or the palette button) switches between four themes, Midnight, Paper, Electric and Hazard, and four microphones: Stage (a 3D handheld that follows the theme and spins when you flick it) plus Vintage, Podcast and Ribbon:

<p align="center">
  <img src="docs/images/mics.png" alt="The Vintage, Podcast and Ribbon microphones" />
</p>

The hero, the overlay and the menu bar follow both choices. Vintage, Podcast and Ribbon are designed renders (`Resources/Mics/*.png`), so they keep their red and charcoal in every theme. UI sounds can be turned off there.

<p align="center">
  <img src="docs/images/onboarding.png" width="320" alt="First-launch setup: Hold. Speak. Done." />
</p>

## Support Voice

Voice is free and nothing in it is locked. The **Support Voice** screen (menu bar, or the heart button) is a pay-what-you-want, one-time tip through a Stripe Payment Link that opens in your browser. After paying, Stripe's thank-you page sends you back to the app (`voice://thanks`) and Voice shows a supporter badge. There is no license check; the badge is for you. See [SUPPORT.md](SUPPORT.md) for how the link is set up.

## Settings

Open from the menu bar (click the waveform icon > "Settings...") or press **Cmd+,**. Settings live under the hero in four panels: General, Audio, AI and History.

### General

| Setting | Description | Default |
|---------|-------------|---------|
| Push-to-talk key | fn, Right Option, Left Option, or Right Cmd | fn |
| UI sounds | Synthesized clicks for the interface and for recording start/stop/done | On |
| Auto-start on login | Install/remove LaunchAgent | On |
| Hands-free timeout | Safety auto-stop for hands-free mode (1-30 min) | 5 min |
| Restore clipboard after paste | Saves and restores clipboard when using Cmd+V paste | On |

### Audio

| Setting | Description | Default |
|---------|-------------|---------|
| Microphone | Input device, or the system default | System default |
| Show overlay | Floating recording overlay, with optional app name, app icon, and timer | On |
| Background, font size | Overlay appearance; the pill uses the theme's colors | 85%, medium |
| Waveform | How tall the overlay waveform bounces. Visual only; doesn't affect recording or transcription | 30x |

### AI

| Setting | Description | Default |
|---------|-------------|---------|
| Local AI text cleanup | Enable/disable AI post-processing of transcriptions | On |
| Custom instructions | Optional rewrite guardrails appended to the cleanup prompt | Blank |
| Custom vocabulary | Names, acronyms, and technical terms. Their spelling is restored in every transcript; the Whisper model also uses them to bias recognition. `heard = written` fixes a mis-hearing (`cooper netties = Kubernetes`) for both models | Blank |

### History

| Setting | Description | Default |
|---------|-------------|---------|
| Model | Parakeet v3 (fastest) or Whisper large-v3-turbo (supports vocabulary biasing) | Parakeet v3 |
| Language | Automatic (detect) or a specific language — both models are multilingual | Automatic |
| Download Model | Download the selected model if not already on disk | -- |
| Save transcripts | Save each transcription to a local text file | On |
| Transcript directory | Folder used for saved transcript files | `~/Documents/Voice Transcripts` |
| Search | Full-text search of saved transcripts; click a row to copy it | -- |

All settings persist across restarts via `UserDefaults` (`~/Library/Preferences/com.faradaysoft.voice.plist`).

## How Text Gets Inserted

Voice automatically picks the best method for the active app:

- **Most apps** (browsers, editors, chat) -- text is injected directly via the macOS Accessibility API. Instant, no clipboard involvement.
- **Terminal apps** (iTerm2, Terminal, Alacritty, WezTerm, Kitty, Ghostty, Warp, Tabby, Hyper) -- uses clipboard paste with simulated Cmd+V, as one line: line breaks become spaces and control characters are removed. Your original clipboard is saved beforehand and restored 500 ms later (turn this off in Settings > General). Dictated text on the clipboard stays on this Mac (no Universal Clipboard) and is marked so clipboard managers don't record it.

This happens automatically. No configuration needed.

## AI Text Cleanup

Voice can clean up raw transcription before inserting it:

- Strips filler words (um, uh, like, you know, basically)
- Fixes grammar and punctuation
- Handles corrections ("scratch that", "no wait" -- keeps only the final version)
- Knows which app you're dictating into

Hesitations ("um", "uh") are always removed deterministically. The local LLM (`Qwen2.5-1.5B-Instruct Q4_0`, run in-process by llama.cpp) only runs when a transcript needs judgment — ambiguous fillers, self-corrections, repeated words — and its output is discarded if it stops being a faithful rewrite (e.g. the model answers the text instead of cleaning it). Clean dictation is pasted without touching the model.

## How It Works

Speech recognition and cleanup run **in-process**: whisper.cpp (Whisper + NVIDIA Parakeet) and llama.cpp are compiled from pinned sources into one static library (`engine/`) sharing a single ggml with Metal acceleration. Models load when you start talking, stay warm while you use Voice, and are released after 10 idle minutes.

Models are downloaded on first launch into `~/Library/Application Support/Voice/Models/` and verified against pinned SHA-256 hashes before use:

| Model | Purpose | Size |
|-------|---------|------|
| Parakeet TDT 0.6B v3 Q4_0 | Speech recognition (default) | 356 MB |
| Whisper large-v3-turbo Q5_0 | Speech recognition (optional) | 574 MB |
| Qwen2.5-1.5B-Instruct Q4_0 | AI cleanup (if enabled) | 1.07 GB |

See [MODELS.md](MODELS.md) for benchmarks and the model selection history.

## Requirements

- macOS 14 (Sonoma) or later on Apple Silicon or Intel (universal binary)
- To build: Xcode Command Line Tools (`xcode-select --install`), [Homebrew](https://brew.sh), and `cmake`

The installer installs `cmake` if needed, builds the engine, and installs the app. The app downloads its models on first launch.

## Command-Line Companion

`install.sh` also links `voice.sh` to `~/bin/voice`, a terminal tool that records until you press Enter (or `voice -s` to stop after 3 seconds of silence), transcribes locally, and copies the text to the clipboard. It uses Homebrew's `whisper-cli` and `sox` (installed for you) and the Whisper turbo model, so select **Whisper turbo** in Settings > Transcription and download it once. It does not run AI cleanup.

## Release Docs

See [RELEASING.md](RELEASING.md) for the signed, notarized release pipeline.

## Manual Build

If you prefer to build without the installer:

```bash
brew install cmake

# Build the static speech engine (first run clones pinned whisper.cpp/llama.cpp, ~1 min),
# compile the app, and assemble build.noindex/Voice.app (stamped with its git commit)
./build-app.sh

# Sign (see Code Signing section below)
codesign --force --sign - --options runtime --entitlements Voice.entitlements build.noindex/Voice.app

# Run
open build.noindex/Voice.app
```

To look at a screen without going through the app, the build has a preview mode that opens one window (the running copy of Voice can stay up) and can save a screenshot:

```bash
build.noindex/Voice.app/Contents/MacOS/Voice -screen home -tab audio -theme paper -shot home.png
# screens: home, onboarding (-step 0..3), look, support, thanks, download, overlay, overlay-popo, overlay-done, overlay-error
# -mic stage|vintage|ribbon|podcast picks the hero for the shot
```

The app icon is the vintage mic render on a charcoal tile: `swiftc -O Design/HeroModel.swift tools/icon/main.swift -o build/render_icon && build/render_icon icon.png --image Resources/Mics/vintage.png`, then `iconutil` (see `tools/icon/main.swift`).

To check the engine without the UI, run the headless self-test. It loads the installed models, transcribes the given WAV files (16 kHz mono PCM), and runs the AI cleanup test battery:

```bash
build.noindex/Voice.app/Contents/MacOS/Voice --selftest recording.wav
```

## Code Signing & Accessibility Permissions

macOS tracks Accessibility permissions by the app's code signature. With **ad-hoc signing** (`codesign --sign -`), the identity is tied to the binary hash -- so every recompile invalidates the permission and you must re-grant it.

To avoid this, create a local self-signed certificate:

```bash
# Generate certificate
openssl req -x509 -newkey rsa:2048 \
    -keyout /tmp/vc_key.pem -out /tmp/vc_cert.pem \
    -days 3650 -nodes -subj "/CN=Voice Dev" \
    -addext "keyUsage=digitalSignature" \
    -addext "extendedKeyUsage=codeSigning"

# Bundle and import to keychain
openssl pkcs12 -export -out /tmp/vc.p12 \
    -inkey /tmp/vc_key.pem -in /tmp/vc_cert.pem \
    -passout pass:temp123 -legacy
security import /tmp/vc.p12 -k ~/Library/Keychains/login.keychain-db \
    -P "temp123" -T /usr/bin/codesign

# Trust for code signing
security add-trusted-cert -d -r trustRoot -p codeSign \
    -k ~/Library/Keychains/login.keychain-db /tmp/vc_cert.pem

# Clean up
rm /tmp/vc_key.pem /tmp/vc_cert.pem /tmp/vc.p12

# Verify
security find-identity -v -p codesigning
# Should show: "Voice Dev"
```

Once created, `install.sh` automatically uses it. Accessibility permission survives recompiles.

**Re-granting Accessibility permission** (when needed):

1. Quit Voice (`pkill -f Voice.app`)
2. System Settings > Privacy & Security > Accessibility
3. Remove Voice if listed, then click **+** and add `Voice.app`
4. Toggle ON and authenticate
5. Launch Voice: `open Voice.app`

The app must **not be running** when you grant the permission.

## Troubleshooting

**fn key does nothing**
- Check System Settings > Privacy & Security > Accessibility -- Voice must be listed and enabled
- If you recompiled, you likely need to re-grant Accessibility (see above). If you set up the "Voice Dev" certificate, this is a one-time step
- If another app uses fn as a hotkey (e.g., Wispr Flow), close it or reassign the key
- Try a different push-to-talk key in Settings

**Text doesn't appear in my app**
- For terminals: Voice uses clipboard Cmd+V. If paste is disabled in your terminal settings, enable it
- For other apps: the Accessibility API is used. Make sure the app has an active text field focused

**AI cleanup not working**
- Confirm `~/Library/Application Support/Voice/Models/qwen2.5-1.5b-instruct-q4_0.gguf` exists; toggling AI cleanup off and on in Settings re-downloads it
- Clean dictation intentionally skips the model — only transcripts with fillers or corrections are sent to it
- Run `Voice --selftest` (see Manual Build) to see the model's output and whether the guardrail accepted it

## Uninstall

```bash
pkill -f Voice.app
rm -rf /Applications/Voice.app
rm ~/Library/LaunchAgents/com.faradaysoft.voice.plist
rm -f ~/bin/voice
# Optionally remove downloaded models:
rm -rf ~/Library/Application\ Support/Voice/Models
# Optionally remove settings:
defaults delete com.faradaysoft.voice
```

## License

Voice is free software: you can redistribute it and/or modify it under the terms of the [GNU General Public License](LICENSE) as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

Copyright © 2026 Enfrosec LLC (dba Faraday Soft).

Third-party components and model licenses are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
