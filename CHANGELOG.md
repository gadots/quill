# Changelog

## Unreleased

### Added
- Homebrew: `brew tap gadots/quill https://github.com/gadots/quill`, then
  `brew install gadots/quill/quill`. Installs the same binary as the
  Terminal script. (#28)

## 0.2.0

### Added
- **Quill.app.** Each release now also carries `Quill-macos.zip`: download
  it, drag Quill.app to Applications and open it, no Terminal needed. It runs
  in the menu bar only, like before. Not signed by Apple, so the first open
  needs **Open Anyway** in Privacy & Security; the README shows where. (#28)
- **Open at Login** in the menu when quill runs as Quill.app, registered as a
  normal Mac login item (System Settings → General → Login Items). (#28)

## 0.1.0

First downloadable release.

### Added
- **Install without building.** Each GitHub release carries one universal
  binary (Apple Silicon and Intel), and
  `curl -fsSL https://raw.githubusercontent.com/gadots/quill/master/scripts/install | bash`
  downloads it, checks its SHA-256 and installs it. Run it again to update; a
  running launch-at-login quill restarts on the new version. The binary is
  signed ad hoc, not notarized: the README says what that means the first
  time it's opened. (#28)
- `quill --version`. (#28)
- **Recording survives device changes.** When headphones connect, the default
  input or output moves, the Mac wakes from sleep, or a track just stops
  delivering audio, quill restarts that track on the current device within a
  few seconds and continues in a new numbered file (`mic-002.caf`). Before,
  the track could stop for the rest of the meeting with no warning. The menu
  bar shows a track that is reconnecting, and a notification says if it can't
  be restarted; quill keeps trying every 30 s. `meta.json` lists every file
  under `segments` with its offset, says per track whether it was `complete`,
  `recovered` or `incomplete` (`track_status`), and records each cut under
  `interruptions`; the transcript keeps the gap. Ported from upstream
  humanitas-labs/quill `8c46659`. (#8)
- `transcription.model` config key: `parakeet-v3` (multilingual, including
  Spanish) or `parakeet-v2` (English only). Only the configured model is
  downloaded. (#4)
- `quill doctor` names the configured model and whether it is cached. (#4)
- Live level meters while recording: one bar per track next to the feather
  (mic, then system; a dot means digital silence) and a wider pair in the
  menu. (#6)
- A silent-track alert: if one track stays silent for 60 s while the other has
  sound, quill shows a warning in the menu with a link to the Privacy pane that
  usually fixes it, and sends a notification. This catches a muted system track
  from a permission reset during the meeting instead of after it. (#6)
- `meta.json` records `silent_stretches` per track (`start_ms`, `end_ms`, and
  whether the user was alerted) and `silence_alert_seconds`. (#6)

### Changed
- **The default model is now Parakeet v3**, so meetings in Spanish and other
  European languages transcribe correctly without any config. Set
  `"transcription": {"model": "parakeet-v2"}` to keep the English-only model;
  switching downloads the other model (~600 MB) on the next transcription. (#4)
- `transcript.json` records the exact model that wrote it
  (`parakeet-tdt-0.6b-v3-coreml` or `parakeet-tdt-0.6b-v2-coreml`). (#4)
- An unknown `transcription.model` value stops transcription with a clear error
  in `transcribe.log`, `quill doctor` and the menu bar, instead of guessing. (#4)

### Fixed
- `quill install --launch-at-login` run as plain `quill` from a folder
  other than `/usr/local/bin` (a custom `--prefix`, Homebrew) now finds the
  binary on `PATH` instead of failing. (#28)
- **Both channels of the system track are transcribed.** Stereo audio used to
  reach the model as its left channel only, so a voice a call app put on the
  right was lost. Each track is now converted to 16 kHz mono with its channels
  averaged before transcription, a chunk at a time, so memory stays flat on
  long meetings. `transcribe.log` shows the conversion for each track. (#7)
