# Changelog

## Unreleased

<!-- DRAFT for 4.0.4: version number and wording still to be confirmed by Leon. -->

### 4.0.4 (draft) - merges the voice2 recording-accuracy work into the 4.0.2 line

#### Fixed

- Voice no longer freezes when recording starts. Capture moved from AVAudioEngine to an AudioQueue
  (`AudioCapture.swift`) that runs off the main thread, with 5 s start and 3 s stop watchdogs. The old
  `AVAudioEngine.inputNode` call could hang the main thread inside CoreAudio and take the hotkey down
  with it (2026-10-14, 2026-10-28, 2026-11-18).
- Overlay fonts are cached, which fixes a crash mid-recording on macOS 26 (NSInvalidArgumentException
  while measuring overlay text).
- The 4.0.2 "recording write failed" path is gone: the recording no longer goes through a file.
- If the microphone can't be restarted after it changes mid-recording (a Bluetooth headset connecting
  or dropping), what was already recorded is transcribed instead of discarded.

#### Security and privacy (audit of 2026-11-22)

- The recording is kept in memory and never written to disk. Before, it was appended to
  `$TMPDIR/voice_<id>.wav` while you spoke, so any process running as you could read the
  microphone audio without microphone permission, or swap the file so Voice transcribed and
  typed its audio instead. `--bench --prep old` no longer makes a temporary copy either.
- Models (speech, cleanup and the bundled voice activity model) are opened once without
  following symlinks, read into memory, checked against their pinned SHA-256 and loaded from
  those same bytes (`ve_blob_load_verified`), so a file swapped or rewritten after the check
  is never parsed. The cleanup model is no longer memory-mapped from its file.
- `VOICE_VAD_MODEL` is honored only by `Voice --bench` (and DEBUG builds), and the voice
  activity model is checksum-verified like the others.
- Nothing dictated into a password field (AXSecureTextField) or while secure input is on is
  saved, kept for Paste Last or shown in the overlay.
- New installs don't save transcripts; if turned on they go in
  `~/Library/Application Support/Voice/Transcripts` and are kept 30 days. New "Keep
  transcripts" setting (1, 7, 30, 90 days, or until deleted); it only ever deletes files named
  like Voice's own. Existing installs keep saving to `~/Documents/Voice Transcripts` with no
  automatic deletion until changed; nothing is moved or deleted by the upgrade. Transcript
  files are created owner-only from the start.
- Dictated text on the clipboard is limited to this Mac (no Universal Clipboard) and marked
  `org.nspasteboard.TransientType` + `ConcealedType` so clipboard managers skip it: paste
  fallback, Paste Last and history Copy.
- Text pasted into terminals (now also Ghostty, Warp and Tabby) is one printable line: line
  breaks become spaces; other C0/C1 control characters and DEL are dropped.
- Updates: the appcast `url` must be under `https://github.com/sho-luv/Voice/releases/download/`;
  an optional `sha256` field makes Voice download and verify the DMG itself (RELEASING.md).
- The duplicate-instance check quits only for a process whose signature satisfies Voice's
  own designated requirement, not anything claiming the bundle ID.
- Release workflow: pinned `macos-15` image, create-dmg pinned by version and SHA-256, no
  Homebrew installs, signing keychain created only around the two codesign steps and deleted
  right after each, notary credentials passed per step instead of stored.
- Privacy policy (website `privacy.html`) rewritten to match: saved transcripts, clipboard,
  password fields, network use, Stripe tips.

#### Recording quality

- Voice activity detection (bundled Silero v6.2.0) trims silence and splits long recordings at pauses
  into pieces of at most 28 s. Whisper on recordings over 30 s: 28.7% -> 3.2% word errors.
- Capture keeps running 250 ms after the key is released, so the last word isn't clipped.
- A mic that sends only zeros for 2 s is swapped for the built-in mic.
- Custom vocabulary accepts "heard = written" corrections, with the 4.0.2 compiled-rule cache kept.
- `Voice --bench` and `tools/bench` measure word error rate.

## 4.0.2 - 2026-11-10

### Security

- Update whisper.cpp from 1.9.4 to 1.9.5, which includes the upstream model-loader bounds-check fix, and pin both native inference dependencies to immutable commit hashes.
- Recheck every installed model against its pinned SHA-256 before loading it. Invalid downloaded models are rejected and removed, while model and transcript storage now uses private owner-only permissions.
- Pin GitHub Actions to full commit hashes, limit signing and notarization secrets to the exact steps that need them, and publish releases from a separate least-privilege job with no signing secrets.
- Accept update downloads only from approved HTTPS hosts, reject credentials and nonstandard ports, and validate update-server response status, origin, and size before parsing it.
- Store CLI coordination files in the user's private temporary directory instead of shared predictable `/tmp` paths.
- Make stapled-ticket and Gatekeeper checks mandatory for Developer ID release images, and verify the installed app's signature after copying it into `/Applications`.

### Performance and responsiveness

- Cache compiled custom-vocabulary rules until vocabulary changes, with synchronized access for concurrent cleanup calls.
- Move recording file writes onto a background queue and reuse eight audio buffers. Drain pending writes before closing recordings; report buffer overruns or write failures instead of transcribing incomplete capture.
- Normalize audio in memory, avoiding the intermediate WAV rewrite and reread.
- Search transcript history off the UI thread, reuse unchanged file contents, and prevent stale search results from replacing newer results. Integrated with the Voice 4.0 history panel.
- Reuse the cleanup model's common prompt-token prefix between requests, discarding the changed suffix and clearing cached state on decode failure.
- Skip the 150 ms focus delay when the intended destination app is already frontmost.

### Measured vocabulary improvement

On an Apple M4 Max, macOS 26.6.2, Swift 6.4 with `swiftc -O`, the production cache (including its lock) reduced repeated vocabulary processing per pass:

| Vocabulary | Previous | Cached | Saved per pass |
| --- | ---: | ---: | ---: |
| 10 terms | 1.2262 ms | 0.0088 ms | 1.2174 ms |
| 100 terms | 12.3116 ms | 0.0633 ms | 12.2483 ms |
| 500 terms | 61.4737 ms | 0.3005 ms | 61.1732 ms |

Measured on 2026-11-10 using seven alternating batches of 20 calls; values are median batch averages on a short transcript. Initial rule compilation still has its original cost. These are component measurements, not end-to-end dictation speedups. No measured speedup is claimed for the other changes above.

### Verification

- Universal arm64/x86_64 build and headless cleanup self-tests on both architectures.
- Twenty vocabulary output-equivalence comparisons covering empty input, Unicode, punctuation, word boundaries, and long text.
- Persistent self-test cases cover vocabulary edits, clearing, boundaries, escaped terms, and 100 concurrent calls with alternating vocabularies.
- Live microphone stress testing and end-to-end latency comparisons remain unverified.
