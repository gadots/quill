# Changelog

## Unreleased

### Added
- `transcription.model` config key: `parakeet-v3` (multilingual, including
  Spanish) or `parakeet-v2` (English only). Only the configured model is
  downloaded. (#4)
- `quill doctor` names the configured model and whether it is cached. (#4)

### Changed
- **The default model is now Parakeet v3**, so meetings in Spanish and other
  European languages transcribe correctly without any config. Set
  `"transcription": {"model": "parakeet-v2"}` to keep the English-only model;
  switching downloads the other model (~600 MB) on the next transcription. (#4)
- `transcript.json` records the exact model that wrote it
  (`parakeet-tdt-0.6b-v3-coreml` or `parakeet-tdt-0.6b-v2-coreml`). (#4)
- An unknown `transcription.model` value stops transcription with a clear error
  in `transcribe.log`, `quill doctor` and the menu bar, instead of guessing. (#4)
