# CLAUDE.md

Guidance for Claude Code sessions working in this repository.

## What quill is

A fully local macOS meeting recorder and transcriber. One menu-bar click records
the mic and all system audio as two separate tracks; on stop, both are
transcribed on-device and merged into a speaker-tagged transcript. Nothing leaves
the machine. One Swift binary, no dock icon; releases also wrap it in
Quill.app for people who don't use Terminal.

## Build and test

```sh
swift build                 # debug
swift build -c release      # what gets installed
swift test                  # QuillCore only — see below
```

Releases: `.github/workflows/release.yml` builds a universal (arm64 +
x86_64), ad hoc signed binary and wraps it in Quill.app (LSUIElement, same
identifier) when a release is published, and attaches `Quill-macos.zip`,
`quill-macos.tar.gz` + `.sha256`; the README and `scripts/install` link to
those exact names, so keep them. In the bundle, `UI/LoginItem.swift` offers
Open at Login through `SMAppService.mainApp`; the bare binary keeps the
LaunchAgent (`quill install`). Steps in `docs/releasing.md`. Sessions can't create
GitHub releases; a person clicks Publish. `quill --version` comes from
`Sources/quill/Version.swift`, stamped by the workflow.

Requires macOS 15+ and Xcode 16+ (`swift-tools-version:6.0`, Swift 6 language
mode). CI runs `swift build` + `swift test` and the integration checks on a `macos-15-intel` runner
(`.github/workflows/ci.yml`).

**Under Swift 6, `Error` implies `Sendable`.** Every associated value in a thrown
enum must be Sendable too. This is why `MicRecorder.RecorderError.formatUnsupported`
carries a `String` and not the `AVAudioFormat` — capture the rendered description
at the throw site. The repo did not build at all until this was fixed; expect the
same class of error when adding error cases that carry framework types.

## Architecture

Two targets, and the split is deliberate:

- **`Sources/QuillCore/`** — pure Foundation. No AVFoundation, no Core Audio, no
  AppKit. This is the only code the test target can import, so anything worth
  testing belongs here.
- **`Sources/quill/`** — everything that touches Apple frameworks, plus `@main`.
  Depends on `QuillCore`.

Keep that boundary. When adding logic, ask whether it can live in `QuillCore`; if
it can, put it there and test it. The `Info.plist` linker flag in `Package.swift`
must stay on the `quill` executable target — it embeds the plist into the binary
so TCC can attribute permissions to quill when it runs as a LaunchAgent.

### The capture path

| File | Role |
|---|---|
| `Audio/MicRecorder.swift` | Default input device via `AVAudioEngine` tap, 16-bit PCM mono into CAF. Optional voice processing (echo cancellation) with a first-second liveness check and a raw fallback |
| `Audio/SystemAudioRecorder.swift` | All system output via a Core Audio process tap (macOS 14.2+) through a private aggregate device |
| `Audio/TrackFile.swift` | Recording format (PCM, crash-safe) and the post-session compaction to AAC |
| `Audio/HostClock.swift` | mach absolute-time conversions. The one clock both tracks are stamped from |
| `Audio/LevelMonitor.swift` | Meters every buffer after it is written: live levels for the menu bar and the silent-track alert (#6). The maths is `LevelMeter` and `SilenceMonitor` in QuillCore |
| `Audio/SegmentWriter.swift` | One segment's file, `TrackClock` and telemetry, bound together. Callbacks capture the writer, never the recorder, so a late callback can't reach the next segment. Also the `TrackRecorder` protocol both recorders implement |
| `Audio/AudioDevices.swift`, `Audio/ControlQueue.swift` | Default-device reads and property listeners; the per-recorder serial queue with a 5 s limit on every Core Audio graph call (#8) |
| `RecordingSession.swift` | Owns one session folder, both recorders, the level monitor, `meta.json`, and each track's health: a `TrackHealthMachine` (QuillCore) per track and a one-second watchdog that restarts a stalled track into the next numbered segment (#8) |

### The transcription path

`TranscriptionCoordinator` is a serial queue of session folders. The filesystem
*is* the queue: a folder with audio and no `transcript.json` is pending, so a
crash or quit just retries on the next launch. `ParakeetEngine` sits behind the
`TranscriptionEngine` protocol; adding an engine should not touch the
coordinator.

Before a track reaches the engine, the coordinator runs it through
`AudioPreprocessor` (#7): 16 kHz mono Float32 in a temporary CAF, converted
16 384 source frames at a time, with the channels averaged by `Downmix`
(QuillCore) before `AVAudioConverter` changes only the rate. Two findings from
FluidAudio 0.15's source drive this. Its file conversion asks the converter for
mono without setting `downmix`, so stereo is reduced to the left channel, and a
voice a call app pans right never reaches the model. And above 30 s it already
converts to a memory-mapped temp file and transcribes in ~15 s windows with
overlap and merging, so memory does not grow with the meeting; quill keeps
that windowing and does not chunk on its own. If preprocessing fails, the track
goes to the engine as recorded and `transcribe.log` says so. The temp file is
in the system temporary folder, never the session folder, which may be synced.
`quill selftest preprocess` reports levels, length and peak memory, and with
`--compare` what FluidAudio's own conversion makes of the same file.

The model is `transcription.model` (`TranscriptionModel` in QuillCore):
`parakeet-v3` by default, `parakeet-v2` for English only. `ParakeetEngine` maps it
to FluidAudio's `AsrModelVersion` and, for v3, sets `ASRConfig.melChunkContext =
false` (FluidAudio #594: the mel-context prepend at long-form chunk boundaries
drifts v3 back into English). An unknown value throws from
`Config.transcriptionModel()` rather than falling back, so a typo never downloads
the other model; `doctor` reports it as a failure.

**parakeet-v2 doesn't run on Intel (#40).** FluidAudio's v2 is a Core ML
neural-network model, and on x86_64 its first prediction hits an integer divide
by zero in Apple's `Espresso::general_padding_kernel_cpu` — SIGFPE, which no
Swift code can catch, so the daemon would crash-loop on the pending session.
Apple Silicon runs the same kernel, but arm64 division by zero yields 0 instead
of trapping. `TranscriptionModel.unsupportedReason(on:)` encodes this; config
resolution rejects the combination like an unknown value (named error, no
fallback, no download) and `ParakeetEngine.prepare` checks again before
downloading. v3 is fine on Intel. If a FluidAudio or macOS update changes this,
drop the rule and verify on the `macos-15-intel` runner.

### Invariants worth not breaking

- **Record PCM in CAF; compress only once the session is done.** A crash must
  not cost the audio already written. That holds for constant-size frames, not
  for AAC: AAC-in-CAF needs a packet table that is written only on close, so a
  killed session's AAC tracks read as empty (#39). Both recorders therefore
  write 16-bit LPCM (`Audio/TrackFile.swift`), and recovery of an interrupted
  session runs `CAFRepair` (QuillCore), which sets the `data` chunk's size to
  the whole frames on disk. After transcription (or at stop, with
  transcription off) `TrackFile.compact` re-encodes each track to AAC in CAF
  beside the original and swaps it in only if it reads back at the same
  length. Never record straight to a compressed format, and never to m4a,
  which needs a finalization pass for any codec.
- **`meta.json` is written at session start** with `"status": "recording"`, then
  rewritten with `"finished"` at stop. Both writes atomic.
- **Both tracks are aligned on `mHostTime`**, not `Date()`. The callbacks already
  receive the real stamp; use it. Per-track `measured_sample_rate` corrects the
  drift between the mic device's clock and the tap aggregate's, which accumulates
  over a long meeting.
- **A dropout is filled, not skipped.** When a callback's device sample time
  jumps past the frames already written (a missed IO cycle), `TrackClock`
  returns the gap and the recorder writes that much silence first (#41). Without
  it every later sample lands early, and the frame-count rate reads the loss as
  clock drift. `TrackAlignment` refuses any measured drift over 0.1%.
- **A live session must never be transcribed.** The coordinator tracks the
  recording session and a claimed-set; a scan must skip both.
- **Metering never costs a sample on disk.** Recorders write a buffer first and
  show it to `LevelMonitor` after. Filled dropouts are metered as silence so the
  monitor's timeline matches the file's.
- **A restarted track continues in a new file; nothing written is
  reopened (#8).** Segments are `mic.caf`, `mic-002.caf`, … Each has its own
  `TrackClock`, offset and measured rate in `meta.json` `segments`, all on the
  timeline `start_offset_ms` always used (zero = the earliest first buffer),
  so the transcript merge keeps the gap. The `files`/`start_offset_ms`/rate
  keys still describe each track's first segment for older readers. The
  "recording" meta.json is rewritten when a new segment gets its first audio,
  so a crash after a restart still places it. A recorder's start/stop is one
  segment; recovery policy lives in `TrackHealthMachine`, not the recorders.
  A device change *forces* a restart (an engine still running on the old
  input passes every callback check); a route notification restarts only if
  callbacks stopped. The gap before a segment is metered as silence so
  `SilenceMonitor`'s timeline keeps up with the session.
- **`run` never exits non-zero on a failed check.** The LaunchAgent uses
  `KeepAlive{SuccessfulExit: false}`, so a non-zero exit is an infinite respawn
  loop. Surface problems in the menu bar instead. `doctor` keeps its non-zero exit.

## Conventions

- Comments explain *why*, especially where the code looks odd — most of the odd
  parts are load-bearing (see `.issues/rca-001` for the voice-processing graph).
- Config accessors in `QuillCore/Config.swift` keep their signatures; the typed
  `QuillConfig` is an implementation detail behind them.
- Do not accept a config key that nothing reads. An ignored key is
  indistinguishable from a typo, which is the failure the typed config exists to
  prevent. Add the key when the code honours it.
- New thresholds go in as named constants with a comment, not literals.

## Testing reality

`swift test` covers `QuillCore` only: segment grouping, transcript rendering and
schema, session metadata parsing and recovery, config precedence and unknown
keys, the alignment maths, CAF repair after an interrupted write, and the downmix
and length arithmetic of the audio preprocessor. That is real coverage of real logic, and it is
also the whole of the automated safety net.

**It proves nothing about audio.** No test exercises `MicRecorder`,
`SystemAudioRecorder`, the menu bar, or the LaunchAgent. Changes there are
verified by recording on a real Mac — there is no substitute. If you are working
from an environment without a Mac (or without a Swift toolchain at all), CI is
your only compiler: land changes in small commits and let each one go green
before building on it.

`.github/workflows/ci.yml` closes part of that gap on a hosted Mac
(`macos-15-intel` by default; arm64 is rarely available, and
`ci-retry.yml` re-runs a job GitHub drops without a runner and posts the
result as a sticky PR comment). It drives the real binary through the hidden `quill selftest`
commands (`Sources/quill/SelfTest.swift`: `record`, `transcribe`, `analyze`):
`run` surviving failed startup checks, recovery and transcription of interrupted
sessions, and — through a BlackHole loopback set as default input and output —
capture on both tracks, the `meta.json` lifecycle, click alignment within ±50 ms
and `kill -9` recovery. The onset and level maths is in `QuillCore`
(`SignalAnalysis`) and unit-tested. Track restarts (#8) are checked two ways:
`selftest record --simulate-change mic@9` drives the restart path on demand,
and a second BlackHole (16ch) lets CI switch the default input and output
mid-session. What a VM can't show stays manual: real microphones and
speakers, TCC prompts and a denied mic, acoustic echo, and Bluetooth
headsets (AirPods switching profiles).

Highest-risk unexercised code, in order:

1. `UI/MenuBarController.swift` → `showProblems` — computes insertion indices into
   an `NSMenu` that already holds fixed items, and only runs when a doctor check
   fails, so the happy path never reaches it.
2. The host-clock observation in both recorders — never seen a real buffer.
3. `Problem.settingsPane` deep links — the Settings anchors are unverified on
   macOS 15.

## Roadmap

Phases 0 and 1 are merged (PR #1): CI, the `QuillCore` split and first tests, the
typed config, and the three data-loss fixes (interrupted sessions never being
transcribed, the launchd respawn loop, and `Date()`-based track alignment).

The audit these came from is in PR #1's description: 25 findings, `P0` = data loss
or silent failure, `P1` = a real user-facing bug, `P2` = quality.

### Blocking everything below

Manual verification on a Mac of what Phase 1 landed. The alignment fix has never
run on real hardware, and the echo suppression below is built directly on top of
it — if alignment is wrong, that work rests on nothing. Roughly 15 minutes: a
short recording, then confirm the same event lands within ±50 ms on both tracks,
and that neither track is digitally silent.

### Recommended order

This reorders the original plan. The original put capture robustness first, to
protect the raw data before building on it — still sound in the abstract, but
Spanish is unusable *today*, and echo doubling is visible in the default config.

**1 · P1-7 — level metering and a silent-track alert.** Done in #6. Continuous RMS/peak per
track (100 ms windows). Feeds a meter in the menu bar and an alert when one track
is silent for >60 s while the other has signal. Small, immediately visible, and
it is what automatically catches the silent-track failure that a TCC/cdhash
change produces after every rebuild.

**2 · P1-14 + A1 — preprocessing and Spanish.** Done: #4 (`transcription.model`,
v3 by default) and #7 (`AudioPreprocessor`, see the transcription path). Of the
two open unknowns, memory turned out fine (FluidAudio already streams long files
from disk) and the downmix did not: stereo was folded to its left channel. The
original plan to carry `TdtDecoderState` across quill's own chunks was dropped,
since it would replace FluidAudio's tested long-form windowing and merging. A language setting is still open: FluidAudio's v3 takes an optional
`Language` hint, but it only filters tokens by script, so it does little for
Spanish vs English, and v3 detects the language on its own.

Parakeet v2 vs v3, measured: v2 is English-only and better on English long-form
(3.4/7.1% WER vs 5.1/8.9%) — which is quill's actual case, hour-long meetings.
v3 covers 25 European languages plus Japanese, with Spanish at 3.45% WER on
FLEURS. So make it selectable rather than choosing: default v3, keep v2 for
English. Both are `AsrModels.downloadAndLoad(version:)` in FluidAudio; the
version is a value, not a different library. Each model is ~600 MB in cache, so
`doctor` should report which is present and only the configured one should
download.

**3 · P1-13 — cross-track echo suppression.** With voice processing off (the
default since `8ab6ebb`), recording through speakers puts the far end in both
tracks, so the transcript carries it twice: once as `them`, once as reverberated
`me`. Mark a mic segment as echo when it overlaps a system segment in time *and*
has high fuzzy token similarity, preserving segments with substantial unique mic
words so interruptions and double-talk survive. `.issues/rca-001` sketches this.
A sturdier variant correlates energy envelopes to estimate echo delay and gain
instead of deciding on text alone. Depends on the alignment fix being verified.

**4 · The rest of Phase 2 — capture robustness.**
- **P1-4** Data races (#9). Mostly closed by #8: `SegmentWriter` owns each
  segment's `AVAudioFile` and clock behind locks, callbacks capture the
  writer rather than the recorder, and the voice-processing fallback runs on
  the recorder's control queue after teardown, so it no longer deletes a file
  a callback may be writing. What remains is that the encode and disk write
  still run on the capture thread (P1-5).
- **P1-5** No dropout accounting. Encode and disk write happen on the capture
  callback; a stall silently loses buffers and a failed write prints one stderr
  line and continues. Ring buffer plus counters surfaced in the menu bar and
  `meta.json`.
- **P1-6** No survival of device changes or sleep. Nothing observes
  `AVAudioEngineConfigurationChange`, default-output changes, or
  `NSWorkspace.willSleepNotification`, and the tap format is read once and
  captured in the IO proc — a sample-rate change makes the buffer list mismatch
  the format. Close the current file cleanly, open a new segment, record the cut
  in `meta.json`. Done in #8: a port of upstream `8c46659` (watchdog,
  numbered segments, per-segment metadata) onto our layout, see the capture
  path and invariants above.
- **P1-8** Honest failure. When the raw mic fallback fails, the session continues
  with no mic track and says so only on stderr.

### Later

- **Phase 3 remainder** — diarization of the system track (`them-1`/`them-2`, and
  FluidAudio ships it), VAD to skip silence, inverse text normalization, custom
  vocabulary, a Whisper fallback engine, per-word confidence.
- **Phase 4** — `quill transcribe <file>` for arbitrary audio, `quill sessions
  list/show/export`, full-text search across transcripts, `quill summarize` with a
  local LLM **on demand only** (never automatic; local only), a per-process tap
  instead of the global one, audio retention policy.
- **Plumbing** — a stable code-signing identity so TCC stops treating each rebuild
  as a new program (P2-21), a real system-audio check in `doctor` (P2-24),
  single-instance enforcement (P2-25), `on_stop` hook timeouts and output capture
  (P2-19), `0700` session directories (P2-12).

### Upstream (humanitas-labs/quill)

Decided in #5 (2026-12-29): this fork is an **independent product**. We do not
merge upstream; we port specific fixes by hand when they earn it. A wholesale
merge of upstream `master` into ours conflicts in 15 files, because both sides
rewrote the same capture and transcription code differently (we split
`QuillCore` out and changed `SessionMeta`; upstream moved everything under
`macos/` and wrote its own metadata v2).

Upstream had 13 commits we lack as of `aad60f9` (merge base `855869e`):

| Upstream commit | What it is | Decision |
|---|---|---|
| `8c46659` | macOS route-change recovery: AirPods/Bluetooth churn silently stopped the mic 28 min into a 36 min meeting; watchdog restarts the track into a new segment, metadata v2, degraded states in the menu bar | **Ported** in #8: `CaptureHealth`'s reducer is in `QuillCore` with its tests; segments fit #39's PCM tracks and repair and #41's dropout padding and `rateScale`. Our additions: a device change forces a restart, a degraded track keeps retrying every 30 s, and #6's silence alert replaces upstream's exact-silence diagnostic. Metadata keeps our schema plus `segments`, `track_status`, `interruptions` rather than upstream's v2 |
| `9f00df5` | Repo reorg into `macos/`, `windows/`, `linux/` | **Skip.** Moves every file and conflicts with every open PR and the CI paths. Only worth it if quill ships on another OS, which is not on the roadmap |
| `69ad1b4`, `f4e7c38`, `3d8f1e8` | Windows capture probe (Rust) | **Skip.** macOS only |
| `aeb4ab6` | `.swift-format` config + reformat of 4 files | **Skip the commit, adopt the idea later**: one reformat of all sources when no PRs are open (#48) |
| `e8e5427`, `46b95ec`, `103852f`, `aad60f9` | `.plan/` and `.issues/` notes, later untracked upstream | **Skip.** The bug write-up behind `8c46659` is summarized in #8 |
| `77a4c5e`, `9684cba` | README icon (upstream's feather) | **Skip.** Upstream branding |
| `554350d` | LICENSE holder renamed to Humanitas Labs | **Taken** (#5): our LICENSE matches upstream's notice |

What we have that upstream lacks: the `QuillCore` split and its tests, the typed
config, interrupted-session recovery, host-clock track alignment and dropout
padding (#41), selectable Parakeet with v3 by default (#4), and macOS CI with an
Intel fallback.

Before starting new capture work, check upstream for new commits
(`git fetch upstream && git log master..upstream/master`) and add any that
matter to this table. The name stays `quill` for now; the README credits
upstream as the MIT license requires.

### Decisions already taken

- quill stays a **meeting recorder**. Global push-to-talk dictation (the Wispr
  Flow/Superwhisper shape) is out of scope. Custom vocabulary is the one idea
  borrowed from there.
- Any LLM work is **local only** and **on demand** — no automatic summaries.
- The Parakeet model is **selectable**, not chosen for the user.
- This fork **does not track upstream**; fixes are ported one by one (see
  "Upstream" above).
