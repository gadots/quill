# quill

[![ci](https://github.com/gadots/quill/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/gadots/quill/actions/workflows/ci.yml)

A minimal, fully local macOS meeting recorder + transcriber. One menu-bar
click records your mic and all system audio as two separate tracks; when you
stop, quill transcribes both on-device and writes a speaker-tagged transcript.
Nothing ever leaves the machine.

Website and install guide: https://gadots.github.io/quill/

Named for the feather. Sibling of [parrot](https://github.com/digimata/parrot), same skeleton: single
Swift binary, menu-bar tray (and a Quill.app wrapper for downloads).

## Install

### The Mac app

1. Download [Quill-macos.zip](https://github.com/gadots/quill/releases/latest/download/Quill-macos.zip)
   from the latest release. Safari unzips it to **Quill.app**.
2. Drag **Quill.app** to **Applications** and open it. The feather appears in
   the menu bar; there's no Dock icon and no window.
3. The first time, macOS says it can't check the app, because quill isn't
   signed by Apple (see below). Open System Settings → Privacy & Security,
   scroll down to the message about Quill and click **Open Anyway**, then
   open Quill again.
4. To start it at every login, click the feather → **Open at Login**.

To update, download the new zip and replace Quill.app in Applications. The
command line is inside the app if you want it:
`/Applications/Quill.app/Contents/MacOS/quill doctor`.

### In Terminal

One line:

```sh
curl -fsSL https://raw.githubusercontent.com/gadots/quill/master/scripts/install | bash
```

It downloads the latest [release](https://github.com/gadots/quill/releases)
(one binary for Apple Silicon and Intel), checks its SHA-256 and installs it
at `/usr/local/bin/quill`, asking for your password if that folder needs it.
Run the same line again to update. Add `-s -- --launch-at-login` after
`bash` to also start quill at every login, or run
`quill install --launch-at-login` later.

**Requires:** macOS 15+ (Core Audio process taps for system audio — no
virtual device, no kernel extension). Apple Silicon recommended for
transcription speed. Intel Macs transcribe with the default `parakeet-v3`
only; `parakeet-v2` crashes Core ML there and is refused (see Gotchas).

### Not signed by Apple

quill has no Apple Developer ID, so it is signed ad hoc and not notarized.
That matters in two places:

- **Downloaded with a browser** (Quill.app, or the binary), macOS blocks the
  first open ("Apple could not verify…"). Open System Settings → Privacy &
  Security, scroll to the message about Quill and click **Open Anyway**, or
  clear the flag in Terminal: `xattr -dr com.apple.quarantine
  /Applications/Quill.app`. The Terminal install never needs this: a download
  made with `curl` isn't flagged.
- **After an update**, macOS sees a new program and may ask again for
  Microphone and System Audio Recording. If a track records silence after
  updating (quill's silent-track alert says so), turn quill off and on again
  in System Settings → Privacy & Security → Screen & System Audio Recording.

### With Homebrew

```sh
brew tap gadots/quill https://github.com/gadots/quill
brew install gadots/quill/quill
```

`brew upgrade` picks up new versions once the formula is updated for them.

### From source

```sh
git clone https://github.com/gadots/quill
quill/scripts/install --from-source   # needs Xcode 16+
```

Or by hand: `swift build -c release`, then copy `.build/release/quill` to
`/usr/local/bin/quill`.

### Uninstall

The app: turn off **Open at Login** in its menu, quit it, and move Quill.app
to the Trash. The Terminal install:

```sh
quill install --uninstall      # remove the launch-at-login agent, if any
sudo rm /usr/local/bin/quill
```

Use one of the two, not both: each can start at login, and two quills would
record twice.

Recordings stay in `~/Recordings`, the config in `~/.config/quill`, and the
models in `~/Library/Application Support/FluidAudio`.

## How to use

1. **Run it** (`quill` in a terminal, or the LaunchAgent).
2. **Click the feather in the menu bar → Start recording.** First use prompts
   for microphone and System Audio Recording permissions. While recording, the
   icon turns red with a running elapsed counter, and macOS shows the purple
   recording indicator.
3. **Click → Stop recording** when the meeting ends. Transcription starts
   automatically (the menu shows progress); a notification fires when the
   transcript is ready.

Each session lands in `~/Recordings/<yyyy.MM.dd-HHmm>/`:

| File | Contents |
|---|---|
| `mic.caf` | your side (default input device; PCM while recording, AAC once transcribed) |
| `system.caf` | everything the Mac played — the other side of the call (PCM while recording, AAC once transcribed) |
| `mic-002.caf`, `system-002.caf`, … | only when a track had to restart mid-meeting (headphones connected, the input device changed, the Mac slept): the audio after the cut |
| `meta.json` | status, start/end timestamps, duration, per-track start offsets and measured sample rates, filled dropouts, and stretches where a track was silent for a minute or more |
| `transcript.json` | canonical transcript — engine provenance + timed, speaker-tagged segments |
| `transcript.md` | the same transcript rendered for reading |
| `transcribe.log` | transcription progress/errors for this session |

Both tracks are stamped from the same mach host clock as buffers arrive, and
each recorder reports the sample rate its device actually delivered. The
transcript merge uses both — the start offset to line the tracks up, and
nominal ÷ measured to undo the drift that builds up between two independent
hardware clocks over a long meeting.

When a device changes mid-meeting (AirPods connect, the default input
moves, the Mac wakes from sleep) or a track simply stops delivering audio, quill
notices within a few seconds, restarts that track on the current device and
carries on in a new numbered file. Audio already written is never touched.
`meta.json` lists every file with its offset and records each cut, the
transcript keeps the gap between them, and the menu bar says so while a track
is reconnecting or if it can't be restarted.

Two tracks on purpose: speech models do better on clean single-source audio,
and mic-vs-system is free two-party diarization — `me` vs `them` with no
speaker-identification model. CAF on purpose: unlike m4a, it needs no
finalization pass — if the process dies mid-meeting, everything already
written is still readable.

## Transcription

Built in, on-device, automatic. The engine is **Parakeet TDT 0.6B** via
[FluidAudio](https://github.com/FluidInference/FluidAudio)'s Core ML port —
roughly 20 seconds per hour of audio on Apple Silicon. Two models, picked with
`transcription.model`:

| Model | Languages | Notes |
|---|---|---|
| `parakeet-v3` (default) | 25 European languages, incl. Spanish and English | Spanish ~3.45% WER on FLEURS |
| `parakeet-v2` | English only | Slightly better on long English sessions (3.4/7.1% vs 5.1/8.9% WER) |

v3 detects the language by itself; there is nothing to set per meeting. Only
the configured model downloads (~600 MB, once, on first transcription), and
`quill doctor` tells you which model is configured and whether it's already
cached, so you're never downloading after an important meeting. Switching
models means a second ~600 MB download; the old one stays in FluidAudio's
cache until you delete it. Each `transcript.json` records the exact model that
wrote it.

Each track is transcribed separately, shifted by its start offset so both
share one clock, and merged by timestamp. Jobs run in a serial queue — you can
start a new recording while the last one transcribes. Unfinished jobs resume
on next launch (the filesystem is the queue: a session that has audio but no
`transcript.json` is pending — including one cut short by a crash or power
loss, which is the reason to record CAF). Failures append to the session's
`transcribe.log` and never block later jobs.

The engine sits behind a small protocol; a Whisper engine (WhisperKit
large-v3-turbo) is planned as the fallback / re-transcription option.

## Config

Optional, at `~/.config/quill/config.json`:

```json
{
  "recordings_dir": "~/Recordings",
  "transcription": { "enabled": true, "engine": "parakeet", "model": "parakeet-v3" },
  "on_stop": "my-hook"
}
```

- `recordings_dir` — where sessions land. Resolution order: `--out` flag >
  config > `~/Recordings`.
- `transcription.enabled` — set `false` to just record.
- `transcription.model` — `"parakeet-v3"` (default, multilingual) or
  `"parakeet-v2"` (English only). Any other value is rejected: transcription
  stops until it's fixed (sessions wait, untranscribed, and are retried on next
  launch), and `quill doctor` and the menu bar name the bad value. quill never
  falls back to the other model on its own, because that would mean a ~600 MB
  download you didn't ask for.
  On an Intel Mac, `"parakeet-v2"` is rejected the same way, because it
  crashes there; use `"parakeet-v3"`, which also transcribes English.
- `mic_voice_processing` — Apple's echo cancellation on the mic (default off).
  Set `true` when recording meetings through the speakers, so playback doesn't
  bleed into the mic track and get transcribed twice as "me". The trade: while
  the voice unit is live, macOS ducks other playback slightly (`.min` ducking
  is configured, but it can't be zeroed). On headphones there's no echo to
  cancel, so raw capture is the better default.
- `on_stop` — shell command spawned with the session directory as its
  argument, **after the transcript is written** (or right after recording if
  transcription is disabled). Wire it to whatever comes next: summarization,
  filing, indexing.

## CLI

```sh
quill                        # run the menu-bar daemon (^C to quit)
quill run --out <dir>        # custom recordings root (default ~/Recordings)
quill doctor                 # check permissions, recordings folder, models
quill --version
quill install --launch-at-login
quill install --uninstall
```

## Stack

- **Swift** — single SPM executable target
- **Core Audio process tap** (`AudioHardwareCreateProcessTap`, macOS 14.2+) —
  system audio capture via a private aggregate device
- **AVAudioEngine** — mic capture
- **AVAudioFile** — streaming PCM into CAF while recording (crash-safe), AAC once the session is done
- **FluidAudio / Parakeet** — on-device Core ML transcription
- **NSStatusItem** — the whole UI

## Gotchas

- A global tap records *everything* the Mac plays — notification dings,
  music, all of it. Don't play Spotify during meetings (or ask for a
  per-process picker if it bothers you).
- If recordings come out silent, check System Settings → Privacy & Security →
  Screen & System Audio Recording.
- `parakeet-v2` is English-only: a Spanish meeting comes out as
  English-sounding nonsense. Keep the default `parakeet-v3` unless every
  meeting is in English.
- On Intel Macs, `parakeet-v2` can't run: Apple's Core ML CPU code divides by
  zero on its first prediction and the whole process dies (#40). quill refuses
  it there — `quill doctor` and the menu bar say so, and sessions wait
  untranscribed until the config says `parakeet-v3` — instead of crashing and
  relaunching into the same session forever. `parakeet-v3` runs fine on
  Intel.
- The binary embeds its Info.plist (`__TEXT,__info_plist`) so TCC can
  attribute permissions to quill itself when running as a LaunchAgent.

## Credits

quill started as a fork of
[humanitas-labs/quill](https://github.com/humanitas-labs/quill) and is now
developed independently. The original code is used under its MIT license (see
`LICENSE`). The recovery from device changes mid-meeting (#8) is a
port of upstream's route-change recovery (`8c46659`): its design and tests,
rewritten on this fork's code.
