# Changelog

## Unreleased

### Added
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
- **Both channels of the system track are transcribed.** Stereo audio used to
  reach the model as its left channel only, so a voice a call app put on the
  right was lost. Each track is now converted to 16 kHz mono with its channels
  averaged before transcription, a chunk at a time, so memory stays flat on
  long meetings. `transcribe.log` shows the conversion for each track. (#7)
