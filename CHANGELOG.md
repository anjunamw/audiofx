# Changelog

## 2026-09-11 — Public repository refresh

- Split platform code into `macos/` and reserved `raspbian/`; shared configuration, documentation, and license remain at the root. Added three portable IDE modules with separate content roots and local-state exclusions.
- Updated build, controller, and test entry points for the platform layout; the ring-buffer harness now includes the extracted output-format source.
- Controller diagnostics stay visible or go to a local log, and EQ exports name the configuration without embedding its absolute path.
- Synced the current DSP engine, native editor, device support, tests, and tools through version 1.1.4.
- Shipped the selected listening profile as `config.toml`; release builds bundle this file unchanged and seed it on first launch.
- This snapshot uses the source engine's BlackHole capture route. Updated installation and configuration documentation to match.
- Retained the public application identifier, stripped release metadata, and app/DMG packaging.
- Excluded private automation, local state, and saved configuration experiments. Preserved the MIT license as `LICENSE`.
- Scheduled the full test suite sequentially to prevent unrelated AppKit work from exhausting editor-test deadlines; all assertions and explicit concurrency checks remain.

## 2026-09-09 — v1.1.4

- Sidechain sources now include every exposed Audio Unit parameter alongside the existing meters. Destinations include every writable parameter, dedicated Preamp Gain, Synthetic Pre Gain, and every Parametric EQ band's gain, frequency, bandwidth, and filter type.
- Each route has an Invert checkbox. Signed source values now pass through the 0.01–40× multiplier; Invert reverses the contribution before it is added to the saved destination base. Attack and Release handle positive and negative activity symmetrically. TOML persists `invert` and `parameter:<key>` source identifiers.
- Runtime writes clamp to native ranges and discrete steps, preserve ordered frequency boundaries, retain the Apple multiband −1 dB workaround, and combine aliases targeting the same native parameter. Stable Audio Unit addresses keep routes connected when display names or parameter trees change; mode-dependent unavailable controls are reported instead of displaying invented live values.
- Source readouts, destination controls, EQ curves, and compressor overlays use applied runtime values and their actual units. EQ graph edits update only the fields controlled by the gesture, preserving other modulated parameters' saved baselines.
- Added catalog-wide coverage for all 23 available effects and 267 parameters, bidirectional inversion, configuration round-trips, native UI interaction, mode changes, alias summation, tiny non-decibel modulation, coupled-frequency restoration, and an offline audio render proving the routed reduction and restoration.

## 2026-09-09 — v1.1.3

- Window width and height remain user-controlled on every page. Removed the 860×600 content minimum and isolated page layout constraints inside a scrollable viewport, so changing pages never enlarges the window. Content that exceeds the chosen dimensions remains reachable by scrolling.
- Spectrum Analyzer controls reflow to the available width, using the configured column count as their maximum. Resizing reuses the existing controls and preserves their values.
- Added native AppKit regressions for resizing and switching every navigation page at 360, 700, and 1,100 points wide, the application's window coordinator, overflow scrolling, and analyzer control reflow. Native-window screenshot capture is available during the resize test through `AUDIOFX_WINDOW_RESIZE_CAPTURE`.

## 2026-09-09 — v1.1.2

- Sidechain Source Signal now includes Band 1–8 Gain Reduction for True Multiband and Band 1–4 for Apple's Multiband Compressor. True Multiband reads its published band reduction; Apple band measurements subtract static gain and insertion loss. Band metering continues while the editor is hidden.
- Sidechain Amount now displays a multiplier and its equivalent percentage: 1× = 100%, with an active range of 0.01–40× and 0 retained as mute. Text entry, TOML parsing, configuration validation, and runtime routing enforce the range. Existing `amount_percent` saves keep their meaning; target limits still clamp summed sends.
- Auto XY Gain fits the oscilloscope using one shared gain for both channels. It zooms out immediately, zooms in gradually, and holds through silence; manual XY Gain stays saved. The toggle persists as `ui.xy_auto_gain` and defaults off.
- The scope identifies its post-effect signal. Its L→X/R→Y mapping is unchanged; non-finite sample pairs are skipped instead of reaching integer pixel conversion.
- Added per-band routing, real Audio Unit render, multiplier validation, UI interaction, configuration round-trip, and XY geometry/auto-gain coverage. Release packaging now enforces strict concurrency and compiler warnings as errors.

## 2026-09-09 — v1.1.1

Added UI-configured sidechain control routing and advanced the distributable version to 1.1.1.

- The new Sidechains editor page adds, removes, and edits multiple routes. Each route selects an enabled source stage, source signal, target effect, gain-capable target control, Attack, Release, and an independent 0–100% send amount. The source remains unchanged on the main path at 100%.
- Auto Gain routes its exact applied gain. Dynamics effects expose gain reduction, while every effect exposes stage delta, output RMS, and output peak. Positive values never drive sidechain reduction.
- Targets include the dedicated preamp, every Parametric EQ band gain, every effect's Synthetic Pre Gain, and writable decibel parameters exposed by the effect catalog. Multiple sends to one target add before target-range clamping.
- Attack and Release independently smooth every route from 0.1–2,000 ms and 1–5,000 ms. Runtime smoothing follows the selected monitor refresh rate and survives live control changes without altering the source effect.
- Runtime modulation always starts from the saved target value. A route targeting Synthetic Pre Gain keeps that node instantiated at a configured 0 dB, so modulation crossing 0 dB never inserts or removes the stage.
- Destination pages display the applied sidechain offset, saved baseline, and live effective value. Parametric EQ handles and gain controls, preamp gain, Synthetic Pre Gain, and eligible effect parameter controls animate from the same smoothed values written to DSP.
- `[[sidechain]]` TOML blocks round-trip through Open, Save, and Save As. The named working configuration now contains 100% routes from Auto Gain 2 to Parametric EQ Band 1 and the first Auto Gain's Synthetic Pre Gain.
- Added sidechain parsing, persistence, validation, fan-out, summation, clamping, smoothing, zero-dB pre-gain, source-signal selection, and AppKit destination-animation coverage. The touched configuration, pipeline, and editor-shell sources were split into focused files below the project size limit.

## 2026-08-24

Thread-safe custom AudioUnit registration.

- `BassMonoAudioUnit`, `AutoGainAudioUnit`, `TrueMultibandCompressorAudioUnit`,
  `TubeWarmthAudioUnit`, and `StereoWidthAudioUnit` guard `register()` with a
  `Synchronization.Mutex` and mark the component registered only after
  `AUAudioUnit.registerSubclass` returns. The previous check-then-set flag let
  a concurrent caller see "registered" while registration was still in
  progress; under Swift Testing's parallel execution the sibling test then hit
  AVFAudio's uncatchable `required condition is false: comp != nullptr` and
  aborted the whole test process (`build.sh` test stage, swift.org 6.3.3
  toolchain). Production registers once at startup and was not affected.
- `StereoWidthAudioUnitTests` adds a 16-way concurrent register-and-lookup
  check that fails, rather than crashes, on regression.

## 2026-08-24

Double-precision biquad state in Stereo Width and Bass Mono.

- `stereo_width` (side-signal Butterworth low-pass at `bass_mono_frequency`)
  and `bass_mono` (per-channel Butterworth low-pass at `cutoff_frequency`) now
  keep their RBJ coefficients and Direct Form II Transposed state in `Double`
  and cast to `Float` only at the buffer boundary — the change an earlier change
  made to the True Multiband Compressor. At 384 kHz a 60 Hz section has poles
  at radius 0.99931; `Float` state at that radius accumulates round-off and,
  in the multiband case, sustained a phantom sub-bass tone.
  `widened(left:right:lowSide:width:)` keeps its `Float` signature.
- The band-split meter biquads in `AudioPipeline.swift` stay `Float`: they run
  at the decimated 48 kHz meter rate and drive the display, not the signal.
- Added `StereoWidthAudioUnitTests`: an offline 384 kHz render of side-only
  tones below and above `bass_mono_frequency` verifying mid preservation,
  low-band centering, and high-band widening, plus a 20 Hz seed-then-silence
  decay regression. `BassMonoAudioUnitTests` gains the same decay regression.
  Both mirror the True Multiband 384 kHz limit-cycle check and require the
  tail below -120 dBFS.

## 2026-08-04

Fixed the `.toml` open bug for real, and reworked Auto Gain, the multiband
meter colors, and the Live Signal meters.

- `.toml` open (critical): the previous UTType filter greyed `.toml` out
  because a `.toml` file resolves to a `public.data` dynamic type that does not
  conform to `public.plain-text`. The Open panel now uses a delegate that
  enables directories and `.toml`/`.txt` files by extension, so `.toml` is
  always selectable; Save panels set `allowsOtherFileTypes` so the `.toml` name
  sticks; and the bundled app's Info.plist declares a `com.audiofx.toml` type
  (conforming to `public.plain-text`) plus a document type.
- Auto Gain is now a PID controller. `pid_kp` / `pid_ki` / `pid_kd` (with an
  anti-windup integral) drive the gain toward the loudness target instead of the
  fixed `up_db_per_s` / `down_db_per_s` / `recovery_db_per_s` rate limits, which
  are removed; `min_gain_db`, `max_gain_db`, the gate freeze, and the peak guard
  remain as safety clamps. Old rate-limit keys in a config are ignored.
- True Multiband per-band level meters use a distinct blue -> cyan -> red
  gradient (vs green -> yellow -> red elsewhere). The three stops are user
  configurable in Settings -> Appearance and persist under `[ui]`
  (`multiband_meter_low` / `_mid` / `_high`).
- Every pane with a Live Signal section (the effect pages and the Parametric
  EQ) shows the IN/OUT signal as a pair of vertical VU meters docked in a
  full-height column on the right edge of the pane, running -inf at the bottom
  to +3 dB at the top with a dB scale, a 0 dB tick, peak markers, RMS/peak
  readouts, and the stage change value (delta/GR/AG) beneath. The short inline
  meter strip is gone; the spectrum stays in the Live Signal section
 .

## 2026-08-04

Editor and Levels UI pass, plus two Auto Gain control changes and the TOML
save/open fix.

- Auto Gain: the post-gate recovery rise rate is now the live parameter
  `recovery_db_per_s` (0.001–24 dB/s, default 12) instead of a hardcoded
  12 dB/s, so how fast the gain climbs back after dropping below `gate_db` is
  adjustable.
- Auto Gain: `down_db_per_s` lower bound dropped from 6 to 0.001 dB/s
  (range 0.001–200, default 60) for very slow release.
- Save and Open use a TOML document type: the Save panel keeps the `.toml`
  name instead of appending `.txt` (no more `config.toml.txt`), and the Open
  panel selects `.toml` files. Plain text is still accepted when opening, so
  older `.txt` saves still load.
- Levels auto-scales its content to fit the window height with no vertical
  scroll. The True Multiband stage's per-band breakdown collapses behind a
  chevron (collapsed by default); each expanded band shows a green→yellow→red
  input-level bar aligned to the RMS-level column.
- Effect panes: the Live Signal meter now tops out at +3 dB (0 dB marked) and
  separates the RMS/peak readout from the change value so they no longer
  overprint. Synthetic Pre Gain (effect panes) and Global Preamp (Parametric
  EQ) collapse behind a chevron, collapsed by default, as does the Parametric
  EQ band list. The "Standard translation" and standard-compressor
  explanatory blurbs were removed.
- Multi-band tabs (True Multiband Band 1…N) are tinted with each band's stable
  color (~50 %), matching the band colors used in the meters and curves.

## 2026-08-04

Fixed a phantom low-frequency (~10-20 Hz) tone the True Multiband Compressor
emitted with no program material, most audible on Band 1 at 10-40 Hz and the
384 kHz device rate.

- Root cause: the LR4 crossover biquads held their coefficients and recursive
  state in `Float`. At 384 kHz a 10 Hz cutoff (sample-rate-to-cutoff ratio
  ~38,400:1) places the biquad poles at radius ~0.9999, where `Float` state
  rounding continuously re-excites the resonance into a permanent limit-cycle
  self-oscillation. A single impulse into the Band-1 chain left a tone
  sustained at -72.2 dBFS (unchanged at 2.0 s and 2.9 s); Band 1's fast 0.5 ms
  attack, 2 s release, and 20:1 ratio then pumped it into audible bumps, and
  independent per-channel state made one channel dominate.
- Fix: the biquad coefficient array, the per-band filter state, and the
  render-time recurrence now run in `Double`. The same impulse decays to
  -802 dBFS — dead, as the filter math requires. Unity-ratio transparency is
  preserved bit-for-bit (the dry path round-trips through `Double` exactly).
- Added a flush-to-zero / denormals-are-zero guard on the render thread
  (`CAudioFXDenormal`, a small C target setting FPCR.FZ on arm64 and
  MXCSR FTZ/DAZ on x86) so no band can incur denormal CPU cost or residual
  denormal tails.
- Regression coverage: a 384 kHz Band-1 (10-40 Hz) render seeds a 20 Hz burst
  then renders 2.5 s of silence with the threshold set below the oscillation
  floor so the band is always routed to the output; the tail must fall below
  -120 dBFS.

## 2026-08-03

Fixed live editor updates failing with "Parameter 'band_2_release' is
unavailable on effect 'true_multiband_compressor'" and collapsed the three
coexisting parameter-key namespaces down to one definition per parameter.

- audiofx-manufactured Audio Units (True Multiband, Auto Gain, Bass Mono) now
  use their registered AU parameter identifiers (`start_1`, `release_2`,
  `band_count`, `target_db`, `cutoff_frequency`, …) as their only config key
  form. `EffectCatalog` derives canonical keys from `parameter.identifier` for
  these units and emits zero aliases; the display-name-derived form
  (`band_1_start`) resolves nowhere — catalog, validator, editor, or runtime.
  The True Multiband reverse-alias patch this replaced is deleted.
- The actual live-update defect: `setEffectParameter` stored the edited value
  under the existing config key while the AU-parameter target carried the
  display-name-derived catalog key, so the runtime value lookup missed and the
  nil value was misreported as a missing parameter. The target now names the
  exact storage key the edit wrote, making that divergence structurally
  impossible, and the pipeline reports a genuinely absent value as
  "No configured value for parameter …" instead of blaming the parameter.
- Runtime resolution for audiofx units is identifiers-only, so the pipeline,
  validator, and catalog agree on what a key is. Apple units keep their
  display-name-derived single form and documented legacy aliases unchanged.
- Regression coverage: canonical keys equal AU identifiers with empty aliases
  across all three custom units (display-name form asserted unresolvable), the
  editor-model live-update target always names a stored key, and the pipeline
  resolves all 59 True Multiband identifier keys while rejecting the dead form.

Follow-up validation corrected these additional defects:

- Key matching for audiofx units is exact — no case or punctuation folding.
  Variants like `start-1` or `Start_1` previously resolved through the
  catalog and runtime, persisted verbatim into config.toml, silently bypassed
  the True Multiband range validation (which reads exact keys), and let a
  duplicate canonical key materialize beside the variant with nondeterministic
  application order. A variant now resolves nowhere and the validator flags it
  as an unknown parameter.
- The True Multiband validator resolves absent band keys to the AU's
  registered per-band defaults instead of literal 20 Hz / 20 kHz. A config
  setting `end_5 = 8000` without `start_5` previously validated clean while
  the AU (whose band 5 default start is 10 kHz) marked the band unordered and
  silently skipped it — a measured 11.6 dB of intended compression vanishing
  with zero diagnostics. The same divergent literals in the editor's
  band-count splitter now also read the catalog defaults.
- Edits made while a validation error stands were dropped from the runtime but
  recorded as runtime-confirmed, desynchronizing the editor, the saved file,
  and the running DSP until restart. The error path now marks the runtime
  stale, so the first clean edit afterwards applies the complete
  configuration.
- The 8-band rewrite's `[BandParameters]` array made every live-edit render
  prelude free a copy-on-write heap buffer on the audio thread — an unbounded
  malloc-lock hazard that broke the documented no-allocation invariant.
  Fixed-capacity inline tuple storage restores a trivial (POD) parameter
  snapshot, pinned by a `_isPOD` regression test.
- config_README's `start_n`/`end_n` bounds corrected to the registered
  10–40000 Hz; the stale 20–20000 table contradicted the AU, the validator's
  error text, and the shipped default config's `end_6 = 40000`.

## 2026-07-29

Made the distributed DMG self-contained at runtime and replaced the virtual
loopback prerequisite with Apple's native Core Audio process-tap API.

- `Audio Effects.app` now creates a private global stereo tap, excludes its own
  process to prevent feedback, attaches the tap to a verified private aggregate
  input, and uses `mutedWhenTapped` so the unprocessed and processed paths never
  play simultaneously. Native capture preserves the user's macOS output route.
- A process-wide registry makes preparation and teardown idempotent across
  bundled, monitor, daemon, direct CLI, doctor, reload, and signal paths.
  Pipeline replacement prepares the prospective tap before stopping the
  working route and retains it during rollback; Stop destroys the render graph,
  aggregate, and tap in dependency order.
- The portable default is now `System Audio`. Existing documents carrying the
  former default loopback value migrate atomically while preserving every
  other setting. The built-in emergency profile now carries the same neutral
  ten-band EQ layout as the bundled template.
- Added `NSAudioCaptureUsageDescription`, a native capture doctor gate, and
  `--probe-system-audio` for a real two-second read. The build validates native
  tap creation in both the staged app and mounted DMG.
- Replaced the README with a complete public installation and architecture
  guide covering Gatekeeper, System Audio Recording permission, first/repeat
  runs, privacy, failure recovery, verification, and the strict boundary
  between end-user installation and contributor tooling.
- Evidence: 99 Swift tests passed; the full neutral DSP route started and
  stopped against the native input; repeated source, packaged-app, and
  mounted-DMG probes all captured nonzero audio and cleaned up their private
  devices; the rebuilt app seal and DMG integrity both verified.

## 2026-07-29

Published the complete current project to the public GitHub repository.

- Added the native editor, CoreAudio runtime, custom DSP units, complete test
  suite, build tools, app artwork, configuration reference, and prior
  changelog that were missing from the original public snapshot.
- Replaced host-specific defaults with a portable 48 kHz starter profile:
  neutral ten-band EQ, zero preamp/makeup gain, disabled dynamics processors,
  and a zero-drive peak limiter as the only enabled dynamics stage.
- Removed local IDE/assistant state, private hardware profiles, runtime logs,
  build caches, and private-repository metadata from the publication set.
- `build.sh` now publishes the verified, ad-hoc-signed
  `dist/Audio Effects.app` beside the validated DMG.

## 2026-07-28

Fixed the Audio I/O format picker rejecting output devices whose compatible
CoreAudio physical stream is Float32 rather than signed-integer PCM.

- Capability selection now accepts converter-supported 32-bit Float physical
  formats and labels each choice by its real `Float` or `Integer` encoding.
  Candidate rates include advertised nominal/physical range endpoints, so
  nonstandard driver-advertised rates are not hidden behind a fixed rate list.
- The allocation-free ring output path now renders both interleaved and planar
  Float32 layouts, including deterministic underrun silence, endian handling,
  and the existing bounded drift correction. Signed-integer conversion remains
  unchanged.
- Added synthetic capability coverage, a conditional live Onyx Studio 9
  assertion, and standalone interleaved/planar Float32 ring tests.

## 2026-07-21

Fixed the two defects the first DMG install surfaced: the bundled app never
applied the macOS system route (system audio kept playing directly while the
meters sat at -infinity with climbing input underruns), and an intermittent
SIGSEGV ~3 s after LaunchServices launches during the window zoom animation's
cleanup.

- Before starting the pipeline the bundled session applies the same system
  route `ffx start` performs externally, in the same order: the macOS default
  output switches into the capture device and the optional new `[device] mic`
  key pins the default input (contains-matched; an absent microphone leaves
  the input untouched). A failed engine start restores the previous default
  output — `ffx`'s failure behavior. Every switch or refusal lands in the
  status bar once the window exists; a refused write degrades the route,
  never the launch. Stop keeps restoring the direct output. Name matching
  stays contains-based throughout, which also absorbs the LOXJIE DAC's
  CoreAudio name carrying a trailing space ("LOXJIE AUDIO ").
- `DeviceManager` gains readback-verified default-input control
  (`setDefaultInputDevice`, `findInputDevice`, input-scope channel counting
  through a shared `readChannelCount`).
- `mic` is a first-class optional config key: parsed by `TOMLParser`,
  round-tripped — written and removed — by the loss-preserving document
  editor, reported by `--doctor` (`mic-device: present/absent`), shipped in
  the repository `config.toml` (`Shure MVX2U`), and documented in
  `config_README.md`.
- Crash hardening in the exact faulting path (`_NSWindowTransformAnimation`
  over-release during CoreAnimation cleanup; two crash reports ~3 s
  post-launch): bundled launches no longer replace
  `NSApp.applicationIconImage` while the zoom-from-Dock animation is in
  flight (`CFBundleIconFile` already ships the artwork; the runtime override
  remains for bare-executable runs), the bundled session starts from
  `applicationDidFinishLaunching` through a new application delegate instead
  of ordering the window front mid-launch, and the programmatic `NSWindow`
  sets `isReleasedWhenClosed = false` (AppKit's default adds a second release
  on close). Cmd-Q routes through the delegate to the same graceful stop, and
  secure restorable state is declared.
- `build.sh` detaches the mounted-image validation volume with retry-then-
  force; `hdiutil detach` intermittently reports the volume busy immediately
  after the doctor process exits.
- New `--probe-input <device>` mode: a 2 s in-app capture-peak probe
  (`AUDIOFX_PROBE_FILE` carries the report for `open -n` runs, whose stdout
  detaches). Capture from a terminal context returns TCC-enforced silent
  zeros even when `recordPermission` reads granted — the probe exists inside
  the app precisely so measurements run under the bundle's microphone grant.
  `tools/audio_capture_probe.swift` is the standalone variant and documents
  the same caveat.
- Evidence: in-bundle probe reads live system audio inside the capture device
  with the chain running (peaks -7.8 and -4.1 dBFS during playback); five
  consecutive LaunchServices launch cycles with zero new crash reports; live
  route verified (default output `BlackHole 2ch`, default input
  `Shure MVX2U`, engine rendering at 192 kHz); 94 tests in 14 suites; strict
  concurrency warnings-as-errors builds clean; audible chain confirmed on the
  host.

## 2026-07-21

Added `build.sh`, a turnkey distributable pipeline that produces
`dist/Audio-Effects-1.0.0.dmg` containing `Audio Effects.app`, and made the
bundled app self-sufficient at runtime so the installed copy launches on any
Mac regardless of the audio hardware attached.

- `build.sh`: test suite →
  release build → user-path portability scan → icon generation from the
  repository artwork (padded square via `tools/icon_background.swift` corner
  sampling, the same rule the Dock tile uses) → bundle assembly → ad-hoc
  signing → staged `--doctor` gate → absent-device launch gate → UDZO DMG
  with an `/Applications` drag-install link → mounted read-only `--doctor`
  gate. Exit codes 3–13 name the failing stage; per-run logs land in `logs/`.
- The bundle carries `Info.plist` (with `NSMicrophoneUsageDescription` —
  TCC kills a bundled app without it on first input access), the SwiftPM
  resource bundle (`audiofx_audiofx.bundle`), and the repository
  `config.toml` as `default-config.toml`.
- New `Sources/audiofx/AudioFXBundledApp.swift`: `AudioFXResources`
  (non-crashing resource lookup replacing the `Bundle.module` accessor, whose
  generated lookup aborts when the bundle is missing),
  `AudioFXBundledConfigStore` (Application Support seeding with built-in
  fallback; the `AUDIOFX_CONFIG_DIR` override keeps build validation out of
  the real home), `AudioFXRoutePlanner` (pure route decisions: configured
  route, default-output fallback restricted to distinct integer-PCM-capable
  devices, waiting otherwise; a missing input never falls back to the
  microphone), `AudioFXStartupDoctor` (the `--doctor` dependency report), and
  `AudioFXBundledAppSession` (window-always launch, CoreAudio topology and
  default-output listeners with debounced retry, SIGHUP reload, record
  permission requested only when a viable route exists).
- `main.swift`: `--doctor` flag, launcher-argument tolerance for bundled
  launches, and the bundled-session entry path; CLI, monitor, daemon, and
  `ffx.sh` behavior is unchanged.
- Tests: 16 new cases (route planner and config store) bring the suite to
  90 tests in 13 suites; strict-concurrency warnings-as-errors builds stay
  clean.

## 2026-07-20

Made the test suite runnable on a machine without Xcode. The host carried only
the Command Line Tools, which ship `libTestingMacros.dylib` but neither the
`Testing` module nor XCTest, so every test file failed with
`no such module 'Testing'` and the 74-test suite had never executed here.

- Installed `swiftly` and the swift.org Swift 6.3.3 toolchain, which provides
  `Testing.swiftmodule` and `libTesting.dylib`. `swiftly run swift test`:
  74 tests in 11 suites, all passing in 0.657 s.
- The toolchain is deliberately not linked as the default `swift`, so `ffx.sh`
  and plain `swift build` keep using the Command Line Tools unchanged.
- `README.md` documents the toolchain requirement and the exact commands.

## 2026-07-20

Fixed `ffx levels` aborting at startup with
`com.apple.coreaudio.avfaudio: required condition is false: comp != nullptr`
once `true_multiband_compressor` was enabled in `config.toml`.

- `main.swift` registers `TrueMultibandCompressorAudioUnit` with the
  AudioComponent registry alongside the other two custom AUs. Registration
  previously happened only inside the main-actor `EffectCatalog.runtime()`,
  which runs after `AudioPipeline.buildChain`, so the graph asked AVFAudio for
  an unregistered `'tmbc'`/`'affx'` component and AVFAudio killed the process.
- `AudioPipeline.makeEffectNode` probes `AudioComponentFindNext` before
  constructing the effect and throws `PipelineError.audioUnitNotAvailable`
  naming the effect, type, and four-character codes, so a missing component
  surfaces as a Swift error instead of an uncatchable Objective-C abort.
- stdout is line-buffered at startup. `ffx` redirects it to `.audiofx.log`,
  which kept the file empty until the process exited or 4 KB accumulated.
- `--list-params` usage text lists `true_multiband_compressor`.

## 2026-07-20

Shipped a true multiband compressor after the user's verdict that Apple's
unit "is just generally not behaving like a true multiband compressor", using
the Sound On Sound multiband-compression techniques article as the acceptance
spec, plus Dock-icon branding and live-metering legibility follow-ups.

- New custom AU `true_multiband_compressor` ('tmbc'):
  independent per-band Threshold / Ratio / Attack / Release / Makeup with a
  shared soft knee and output trim, over a 24 dB/oct Linkwitz-Riley crossover
  tree phase-compensated so the four bands sum magnitude-flat — ratio 1:1 is
  genuinely transparent, unlike the measured Apple unit. Per-band detector
  level and applied gain reduction publish atomically for exact metering; the
  Levels band rows, effect-page GR meters, and transfer-curve operating dots
  read the unit itself instead of estimating. Live parameter edits reach the
  render thread through an implementorValueObserver snapshot without a graph
  rebuild, and coefficient refreshes never allocate on the audio thread.
- Offline-render acceptance tests (74-test suite): 1:1 transparency within
  0.15 dB from 50 Hz to 15 kHz at every level, the standard gain law at 4:1
  within 0.8 dB, untouched below-threshold signal, exact makeup/output gain,
  published metering matching rendered audio, and shared
  `StandardCompressorMath` knee continuity/monotonicity.
- Fixed AutoGain live edits being silently ignored until a graph rebuild:
  parameters now flow through the same observer/snapshot handoff.
- The running app now installs the DSP headphones artwork as its Dock icon
  (bundled SwiftPM resource, drawn on a square canvas at AppKit startup)
  instead of the generic executable tile.
- Dynamics meter strips show "net Δ" beside GR so static level changes
  (makeup trims, Apple's band-split insertion loss) are never read as
  compression; GR value text highlights only beyond −0.5 dB.
- Documented the new effect, its verified behavior, and the contrast with the
  measured Apple unit in `config_README.md` and `README.md`.

## 2026-07-20

Root-caused user-reported gain reduction at fully neutral compressor settings
(thresholds 0, minimum ratio, no makeup): AUMultibandCompressor is not
transparent — its band split/recombine imposes a static, level-invariant,
frequency-dependent insertion loss the GR displays were attributing to
compression.

- Measured the neutral-settings insertion loss with a new offline sweep
  (`tools/mbc_insertion_loss.swift`, 20 Hz–20 kHz at −30 and −15 dBFS, two
  crossover placements): dips of ≈ −1.4 dB at `crossover_1`, ≈ −4.6 dB at
  `crossover_2`, ≈ −2.7 dB at `crossover_3`, identical at both levels, curve
  tracking the configured crossovers; crossover phase rotation additionally
  raises output peaks without adding energy.
- Added `MultibandInsertionLoss`: the embedded measured reference curve with a
  piecewise log-frequency warp onto arbitrary crossover configurations
  (band-average model error ≤ 0.3 dB against the independent 240/1800/8000 Hz
  sweep), unit-tested against both measured data sets.
- The per-band GR derivation (Levels band rows, effect-page GR meters, and the
  multiband row/strip GR) now subtracts the modeled per-band static loss and
  recomputes it on live crossover edits, so a neutral compressor reads ≈ 0 dB
  GR while the physical loss stays visible in the IN/OUT levels. GR value text
  highlights only beyond −0.5 dB.
- Hardened a pre-existing timing-sensitive editor test
  (`failedLiveApplyRollsBackTheExactCurrentRevision`) that flaked under the
  grown parallel suite by waiting on the observable outcome instead of a fixed
  300 ms window.
- Documented the insertion loss, the peak-rise phase effect, and the GR
  compensation in `config_README.md`.

## 2026-07-20

Translated Apple's dynamics vocabulary into standard compressor controls from
measured Audio Unit behavior, and gave every effect page a live visualization so
the Levels page no longer has to be cross-referenced while editing.

- Measured the static transfer curves of `AUMultibandCompressor` and
  `AUDynamicsProcessor` with a new offline sweep harness
  (`tools/mbc_transfer_curve.swift`, −60…0 dBFS, headroom 0.1–40 dB, thresholds
  −40/−20 dB): compression begins exactly at the threshold, the gain-reduction
  curve depends only on overshoot, below-threshold gain is level- and
  headroom-independent, `headroom` selects the curve (the ratio control), the
  multiband unit caps at ≈ 26.1 dB reduction with an S-shaped recovery, and it
  limits beyond unity below ≈ 1.3 dB headroom.
- Added `DynamicsTranslation`: a bidirectional standard Threshold / Ratio /
  Makeup ↔ native threshold/headroom/EQ mapping built from the embedded
  measured tables (ratio defined at a documented 10 dB reference overshoot),
  with monotonicity, round-trip, and measured-grid unit tests.
- The Multiband Compressor page gained per-band standard controls (Threshold,
  Ratio, Makeup Gain) with live crossover-range headers; the Dynamics Processor
  page gained the single-band equivalent writing `compression_threshold`,
  `headroom`, and `master_gain`; the Peak Limiter page documents its fixed
  0 dBFS ceiling and drive translation. Standard controls write the native
  Apple parameters, which stay visible under Parameters.
- Every effect page gained a Live signal section: IN/OUT meter strip (stage
  input/output RMS and peak plus Δ/GR/AG), a live pre/post spectrum of the
  focused stage (4096-point Hann FFT over decimated SPSC sample rings fed by
  the existing meter taps, published only for the visible page), and on the
  compressor and limiter pages a measured transfer-curve plot with live
  operating dots plus per-band gain-reduction meters. The Parametric EQ page
  draws the pre/post
  spectrum beneath its response curve; filter pages overlay their RBJ response.
- Fixed live-edit staleness in the Levels multiband detail: thresholds, band EQ
  gains, pre/post static offsets, dynamics static gains, and crossover
  band-split filters now refresh on every live parameter apply instead of only
  at graph rebuild (crossover meters rebuild behind a mutex without racing the
  tap thread).
- Moved the multiband `eq_n = −1.0` sentinel guard from graph construction into
  `applyParameter`, closing the live-edit path that could still silence a band;
  effect pages now resolve TOML alias spellings (`pre-gain`) through Audio Unit
  addresses so aliased keys display their configured values.
- Documented the translation tables, the new measured-behavior rows, and the
  Live signal section in `config_README.md`; updated the feature list in
  `README.md`.

## 2026-07-15 — Persistent native control app and exact CoreAudio output

Gold-plated the monitor, configuration workflow, output-format negotiation, and
real-time bridge after profiling system-wide UI/audio micro-stutters at 384 kHz.

- `ffx start` now launches the DSP service and persistent native AppKit control
  window together, then returns to the shell. Re-running it activates the
  existing process/window through `SIGUSR1`; `ffx levels` is a compatibility
  alias rather than a separate foreground monitor. The Stop button, window
  close, Cmd-Q, `ffx stop`, and graceful signals all tear down the graph/HAL path
  and restore macOS output directly to the configured physical device. Dirty UI
  drafts get Save & Stop / Stop Without Saving / Cancel choices. Startup now
  waits for an explicit post-HAL ready handshake; a failed or timed-out launch
  restores direct output instead of leaving macOS routed into BlackHole.
- Expanded the levels-only view into a fixed, screen-clamped control shell with
  internally scrollable pages, so multiband, Graphic EQ, and N-Band parameter
  sets no longer require manual window resizing. The palette uses `#ff8a65`,
  `#ffd54f`, `#4db6ac`, and `#263238`, with `#fafafa` restricted to text,
  borders, and outlines. Stable TOML IDs remain portable while the UI presents
  human names such as Dynamics Processor.
- Added Audio I/O, Parametric EQ, every supported/configured effect (including
  disabled types and multiple instances), and Processing Order pages. Controls
  are derived from runtime Audio Unit metadata (address, writable state, range,
  unit, choices, defaults, and aliases) rather than a closed list of hard-coded
  parameter layouts.
- Added a live composite RBJ EQ response with draggable band handles, Option-
  drag bandwidth editing, precise filter/frequency/gain/bandwidth controls, and
  band add/remove. Parameter-only EQ/effect/preamp changes update the running
  graph; enablement, band-count, and order changes request a serialized graph
  replacement. `ffx eq-svg` remains an explicit static export and is no longer
  conflated with starting or reloading the service.
- Added native Open, Save, and Save As for `config.toml`. The document writer
  round-trips before writing, preserves comments, unknown content, newline
  style, and permissions, refuses to overwrite an externally modified file, and
  never saves merely because an edit was applied to audio. Opening a document
  applies its DSP draft while keeping hardware changes staged for Apply.
- Output selection is now one paired `(channels, sample rate, signed-integer bit
  depth)` capability. The chosen 16/24/32-bit integer format is installed and
  verified on the AUHAL client input scope, applied to a settable physical
  stream (or required to match a driver-managed stream), and verified on
  readback. The Apple Audio Unit processing graph deliberately remains stereo
  deinterleaved Float32. The lock-free output bridge converts samples without
  allocation for packed/aligned, interleaved/non-interleaved, and endian
  variants rather than leaving the runtime at Float32 while changing only Audio
  MIDI Setup.
- Hardware/graph Apply and `SIGHUP` reload now preflight before teardown,
  snapshot every touched endpoint, verify configuration readback, and return a
  structured result. If a candidate fails, audiofx restores hardware state and
  creates a fresh pipeline from the prior config/route; if even fallback fails,
  the UI reports that audio is stopped instead of claiming success.
- Graph replacements and their bounded bridge-prefill wait run on a serialized
  control worker rather than AppKit's main actor, so enabling/reordering effects
  cannot freeze cursor or window updates. Initial service startup now snapshots
  and restores the exact device state too if failure occurs after CoreAudio has
  accepted a partial rate, buffer, or physical-format change.
- Disabled-effect controls are draft-only until enablement, rapid debounced
  edits roll back to the last configuration actually confirmed by the runtime,
  and document Open is transactional. External reload refuses to overwrite an
  unsaved UI draft.
- Replaced the 20 Hz full-terminal repaint with a native per-stage meter view.
  It preserves RMS/peak/delta, AG, compressor and multiband gain reduction, peak
  hold, output clip count, session peak, uptime, FIFO fill, underrun/overrun
  frames, and clock-drift correction. Snapshots are coalesced at no more than 30
  FPS, and meter DSP/presentation is gated off whenever Levels is not selected
  or the window is hidden, minimized, or occluded.
- Vectorized per-stage RMS/peak measurements with Accelerate and decimated
  display-only multiband analyzers to at most 48 kHz, removing redundant scalar
  work at 384 kHz. Meter values are atomically published instead of racing
  mutable accumulators between render and presentation threads.
- Vectorized the custom auto-gain detector/ramp, moved its slow/medium envelopes
  to closed-form block updates, and fixed anti-phase stereo material being
  misdetected as silence. Live applied gain is atomically published.
- Replaced the sample-by-sample modulo ring with power-of-two planar storage,
  monotonic producer/consumer positions, bulk copies, explicit overrun/underrun
  diagnostics, and gradual single-frame drift correction for independent
  BlackHole and DAC clocks. The producer moved from an asynchronous engine tap
  to an `AVAudioSinkNode` input-I/O callback, keeping physical HAL deadlines
  independent of visual meter delivery.
- Fixed the CoreAudio buffer mismatch: `buffer_size` previously sized only
  internal taps/storage, leaving both devices at 512 frames despite an
  ineffective 8192-frame config. Startup now validates rates, clamps frame
  requests to each driver's range, applies and verifies them, and rolls both
  endpoints back on failure. BlackHole and LOXJIE advertise 116...4096 frames on
  this route, so the shipped 4096-frame value is a real 10.67 ms quantum at
  384 kHz and one eighth as many deadlines as the observed state.
- Added strict debug/release build verification, a standalone bridge/conversion
  harness, paired-capability tests (including read-only live enumeration), and
  editor/document/catalog tests covering staged route Apply, live rollback,
  structural requests, TOML preservation, Save As, and external-edit conflicts.

## 2026-07-14

Root-caused the "multiband compressor is destroying a band" report: an Apple `AUMultibandCompressor` defect where a band EQ trim of exactly −1.0 dB silences that band.

- Offline characterization (real AU, manual rendering, per-band steady sines at −40…−10 dBFS, 48 kHz and 384 kHz) proved: gain is level-independent below threshold (no hidden compression; `headroom` acts above threshold only); the AU applies a constant ≈ +2–3 dB internal makeup per band; and setting any `eq_n` to exactly −1.0 destroys that band (−30 dB on band 1, −13.5 dB on band 2, −14 dB with an 18 dB/oct slope on band 4) while −0.9, −1.5, −3.0, and +10 all behave correctly — an internal sentinel collision.
- Startup guard: a configured multiband `eq_n` of exactly −1.0 is replaced with −0.99 and a warning names the defect. Shipped config's `eq_4` moved to −0.9 (same intended trim, off the landmine).
- The band-4 level meter is now capped at 20 kHz so ultrasonic content (SRC images, dither, AU band-limiting) never reads as gain reduction.
- Measured behavior documented in `config_README.md`; the characterization harness kept at `tools/mbc_characterize.swift` (`swift tools/mbc_characterize.swift [sampleRate] [variant]`).

## 2026-07-14

Labeled column layout for `ffx levels`, responsive gain-reduction scale, output-clipping remedy in the shipped config, and out-of-range parameter safety.

- The meter display is now a fully labeled 140-column table: header titles (`Levels │ Level Δ │ Peak dB │ Gain Reduction │ Clipping`), vertical separators on every row including the multiband band sub-rows, a gain-reduction ruler (−12/−6/−3/0), and a dedicated Clipping column.
- Gain-reduction bars rescaled from 0→−18 dB over 12 cells to 0→−12 dB over 24 cells (0.5 dB per cell) so everyday 1–3 dB compression is clearly visible.
- Clipping root cause fixed in the shipped config: the EQ's +32 dB @ 40 Hz band overran the −7 dB preamp headroom (EQ peaks reached +2.6 dBFS) and `AUPeakLimiter` — which has no sub-0 dBFS ceiling — rode exactly at full scale. Preamp is now −12 dB and `auto_gain` moved to the end of the chain as transparent makeup (`target_db` −12): its −2 dBFS peak guard is the true output ceiling, restoring loudness without touching the EQ curve.
- Config values outside an AU parameter's range are clamped to the range with a startup warning instead of being silently mis-set (`threshold_1 = 6.0` exceeds the multiband AU's max of 0.0). `ffx levels` band rows now display the AU-effective threshold, marked with `*` when the configured value was clamped.

## 2026-07-14

Fixed a crash (`Trace/BPT trap` / `EXC_BAD_ACCESS`) in `ffx levels` introduced with the per-band multiband metering.

- `BandSplitMeter` kept its per-band energy in a Swift `Array` that the audio tap thread mutated per sample while the display thread's `consume()` reassigned it. Swift arrays are copy-on-write reference-counted containers — unlike plain scalars, concurrent mutation races the COW machinery and corrupts the heap (crash stack: `Array._makeMutableAndUnique` ← `Array.subscript.modify` ← `BandSplitMeter.process`).
- All shared metering state is now fixed-layout scalars and inline structs (`LR4Band` with fixed biquad storage, per-band scalar accumulators): torn values remain metering-tolerable and nothing on the realtime path is reference counted or allocates.
- Verified with a 90 s monitor soak (the crash previously reproduced within ~10 s): process survives, exits cleanly on SIGINT, renders all rows, and produces no new crash reports.

## 2026-07-14

`ffx levels` compressor detail, per-band multiband breakdown, amber GR bars, multi-instance effects, and the new `auto_gain` AGC effect.

- Clipping is now counted and displayed only at the device output (row `×n` latch and footer `clips`) — upstream stages are float math with headroom, so intermediate overs are not clips.
- Multiband compressor rows expand into four indented sub-rows showing each band's frequency range, live input level, configured threshold, and measured gain reduction. Band levels are measured by running the node's input and output signals through matched Linkwitz-Riley band-splits at the configured crossovers; the configured band EQ and pre/post gain are subtracted so the number isolates compression.
- Every compressor row (multiband, dynamics processor, peak limiter) and each band sub-row carries a right-anchored amber gain-reduction bar (0 at the right edge, full scale −18 dB), vertically aligned across all rows.
- GR readings mean actual dynamic reduction everywhere: the multiband row's GR cell/bar reads the deepest per-band measurement (consistent with its sub-rows), and limiter/dynamics-processor rows subtract their configured static gain (`pre-gain` / `master_gain`) from the measured stage delta. The auto_gain detectors skip non-finite samples (one NaN cannot poison the loudness accumulators) and the unit processes any channel count (mono through multichannel), not just stereo.
- New `type` key in `[effects.<label>]` tables: any table label can instantiate any effect type, enabling multiple instances of one effect (e.g. two `peak_limiter`s at different chain positions). Labels are what `[order]` references and what the meters display.
- New `auto_gain` effect (custom `agcn` AudioUnit): transparent AGC that ramps gain up slowly (`up_db_per_s`) toward `target_db`, capped at `max_gain_db`, collapses the boost within ~0.5 s when louder program arrives (0.3 s downward loudness detector + `down_db_per_s` slew), keeps boosted peaks under `guard_ceiling_db` via an instant peak guard, and freezes gain below `gate_db` so silence never pumps. Live applied gain shows as the `AG` column in `ffx levels`. Verified offline via manual-rendering harness asserting all gain laws (gate freeze, rate-limited ramp, cap, fast collapse ≤1.5 s, settle).
- Fixed SIGINT/SIGTERM handling: shutdown ran `print`/`engine.stop()` directly inside a `signal(2)` handler (not async-signal-safe) and could deadlock, leaving the process ignoring Ctrl+C; both signals are now routed through `DispatchSource` signal sources on the main queue, matching the existing SIGHUP pattern.
- Documented the `[order]`-driven chain (the old "fixed order" list in `config_README.md` was stale), the `type` key, and the `auto_gain` section.

## 2026-07-13

`ffx levels` TUI: per-stage gain delta column, configurable peak hold, general meter display improvements.

- Added a live per-stage gain column between `rms` and `pk` on every meter row: the RMS delta relative to the previous chain node, labeled `GR` on dynamics rows (`multiband_compressor`, `dynamics_processor`, `peak_limiter`) and `Δ` elsewhere, color-coded (green boost, yellow cut, red ≥6 dB reduction, dim ≈0).
- Added `peak_hold_ms` to `[device]` in `config.toml` (default `1500.0`, `0` disables): the displayed peak value and bar marker hold at the most recent maximum for that duration, then decay at 20 dB/s instead of snapping.
- Meters now accumulate between display frames (sum-of-squares RMS, running max peak), so transients and clips landing between refreshes are no longer dropped.
- Added a per-row clip latch (`×n`, red) counting buffers that reached ≥ −0.1 dBFS, and a session-wide clip total.
- Added a dB scale ruler (−60/−40/−20/−6/0) aligned under the bars.
- Added a summary footer: net chain gain (output − input RMS), session max peak, total clips, and monitor uptime.
- Rendering is now flicker-free: each frame is composed into a single write with per-line erase, and the cursor is hidden while the monitor runs and restored on every exit path; `ffx.sh`'s exit trap additionally restores the cursor defensively so abnormal termination of the binary (crash, SIGKILL) cannot leave the terminal cursor hidden.
- Fixed a pre-existing `ffx.sh` defect: `was_running` was `local` to `cmd_levels` but read by the script-level EXIT trap, which aborted under `set -u` — so the system output device was left on the BlackHole bridge (and a previously running daemon was not restarted) every time `ffx.sh levels` exited. The variable is now script-scoped and the trap restores state correctly.
- Documented `monitor_rate` and `peak_hold_ms` in `config_README.md`; updated the metering feature description in `README.md`.
