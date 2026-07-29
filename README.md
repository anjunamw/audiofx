# audiofx

A free, open-source, system-wide audio DSP engine for macOS. It captures all
system audio, runs it through a fully configurable chain of Apple AudioToolbox
effects — an unlimited-band parametric equalizer, multiband compressor,
dynamics processor, reverb, peak limiter, and a custom bass-mono unit — and
renders the result to any output device at device-supported sample rates
(including the shipped 384 kHz configuration).

The entire processing chain is defined in a single `config.toml` file and can
also be edited from the persistent native control app. There is no account, no
subscription, no telemetry, and no kernel extension. The file remains the
portable, reviewable source of truth; the UI is a first-class editor for it.

---

## Why this exists

[eqMac](https://eqmac.app/) is the de-facto system-wide equalizer for macOS. Its
free tier gives you a 3-band "basic" EQ and a 10-band fixed-frequency "advanced"
EQ. Everything an audio engineer actually wants — the **Expert** parametric EQ
(unlimited bands, arbitrary frequency / gain / Q, multiple filter types), the
**spectrum analyzer**, **AudioUnit hosting/chaining**, **separate L/R channels**,
**file rendering**, and **spatial audio** — is locked behind eqMac **Pro**, which
is a paid subscription (from ~$3/month or ~$30/year) or a ~$40 lifetime license.

`audiofx` was built to provide, for free and as open source, the capabilities
that matter most from eqMac Pro — and then to go past them in the directions a
GUI cannot:

- **Unlimited parametric EQ, free.** As many bands as you want, each with full
  control of frequency, gain, bandwidth/Q, and filter type (parametric, low/high
  shelf, low/high pass, band-pass, band-stop, and resonant variants). This is the
  eqMac Pro "Expert" feature with no paywall.
- **AudioUnit hosting and chaining, free.** Apple's `multiband_compressor`,
  `dynamics_processor`, `reverb`, `peak_limiter`, plus a custom mono-bass unit,
  composed in any order you choose. eqMac charges for AU chaining; here the whole
  chain is yours.
- **Native editing without giving up configuration as code.** The control app
  has pages for Audio I/O, a live interactive parametric EQ, every supported
  effect (including disabled effects), and Processing Order. Audio Unit
  parameter metadata supplies human-readable names, ranges, units, defaults,
  and controls without baking one-off UI logic into the engine. Open, Save, and
  Save As operate on the same human-readable `config.toml`, so it remains easy
  to diff, version in Git, copy between machines, and review line by line.
- **Shell-driven hot reload.** Edit `config.toml`, run `ffx reload`, and the
  process re-reads the chain via `SIGHUP` without manual stop/start bookkeeping.
- **Live and exportable EQ response.** The Parametric EQ page draws the composite
  RBJ response and lets you drag band handles to change frequency and gain
  (Option-drag changes bandwidth), with precise controls for every value — over a
  live pre/post spectrum of the EQ stage. `ffx eq-svg` separately exports a
  versionable SVG under `EQs/`.
- **A true multiband compressor.** Apple's `multiband_compressor` measurably
  is not one (knee-as-headroom, a ~26 dB gain-reduction cap, over-unity
  limiting at small headroom, global-only time constants, and a static
  band-split insertion loss even at neutral settings), so audiofx ships its
  own `true_multiband_compressor` unit: per-band Threshold / Ratio / Attack /
  Release / Makeup over flat-summing 24 dB/oct Linkwitz-Riley crossovers,
  transparent at 1:1, with exact per-band gain-reduction metering published by
  the unit itself — verified by offline render tests.
- **Per-effect live visualization and standard compressor vocabulary.** Every
  effect page shows its own live signal: an IN/OUT meter strip, a pre/post
  spectrum of exactly that stage, and — on the compressor and limiter pages — a
  measured input/output transfer curve with live operating dots and per-band
  gain-reduction meters. The Multiband Compressor and Dynamics Processor pages
  add standard Threshold / Ratio / Makeup controls that write Apple's native
  threshold/headroom/EQ parameters through a mapping measured from the real
  Audio Units (`tools/mbc_transfer_curve.swift`), so the confusing
  headroom-as-ratio vocabulary is translated rather than guessed.
- **Native per-node level metering.** `ffx start` launches a lightweight AppKit
  control window with live RMS and peak meters for the input, every processing
  node, and the output. It retains the TUI's per-stage delta/automatic-gain readings,
  compressor gain-reduction bars, multiband detail, clip counts, peak hold,
  dB rulers, session peak, uptime, FIFO fill, underrun/overrun counts, and drift
  correction without repainting a large terminal at 20 Hz. UI updates are
  coalesced and capped at 30 FPS away from the audio render threads. Meter DSP
  work and presentation pause while the Levels page is hidden, minimized, or
  occluded.
- **Transparent auto-gain (AGC).** The custom `auto_gain` unit normalizes volume
  by riding gain up slowly toward a loudness target (capped), collapsing the
  boost within ~half a second when a louder track arrives, guarding boosted
  peaks, and freezing during silence so pauses never pump.
- **High fidelity by default.** Device-supported rates and a selectable paired
  16/24/32-bit signed-integer or 32-bit Float HAL-client + physical-output
  format, while the Audio Unit DSP graph remains planar Float32. CoreAudio rate,
  depth, and buffer negotiation are verified, with a lock-free
  single-producer/single-consumer bridge that bulk-copies samples and compensates
  for long-term clock drift between the virtual input and physical DAC. Its
  producer runs in an `AVAudioSinkNode` I/O callback, independent of the visual
  meter-tap delivery queue.
- **No account, no telemetry, no subscription, no kernel extension.** Audio is
  bridged through the open-source [BlackHole](https://github.com/ExistentialAudio/BlackHole)
  virtual device, which `ffx.sh` installs for you.

### Honest non-goals

`audiofx` does not currently provide a headphone-correction preset database,
per-application volume mixing, an iOS/Android remote, or one-click spatial
audio. If you want those conveniences, eqMac (and eqMac Pro) is a good product
and worth supporting. `audiofx` is for people who want a native control app
without surrendering a portable, inspectable signal-chain document.

---

## How it works

macOS has no public API to insert a process into the system audio path, so
`audiofx` uses the standard virtual-loopback approach:

```
System audio output ─► BlackHole 2ch (virtual) ─► audiofx engine ─► physical output (e.g. DAC/speakers)
                          (capture bridge)          (AVAudioEngine +              (HAL output unit)
                                                      AudioToolbox AU chain)
```

1. `ffx.sh` sets the macOS **output** device to `BlackHole 2ch`, so every app's
   audio flows into the virtual device.
2. The `audiofx` binary captures from `BlackHole 2ch`, runs the configured chain
   (`[order]` in `config.toml`), and writes the processed audio directly to your
   real output device via a CoreAudio HAL output unit. The graph processes
   deinterleaved Float32 internally; its output bridge converts or copies into
   one exact compatible PCM HAL-client format paired with the physical device.
   Before starting, it validates the requested rate/depth pair, clamps the frame
   count to each driver's advertised range, applies the settings, and verifies
   readback so the runtime never assumes a format the hardware rejected.
3. Parameter-only edits are applied to the running graph. Structural and route
   changes build a replacement graph transactionally: audiofx preflights the
   request and snapshots touched hardware first, then restores the previous
   hardware state and a fresh prior graph if the candidate cannot start.
4. The UI's **Stop** button, `ffx stop`, Cmd-Q, and graceful termination tear the
   engine down and restore the system output directly to the configured physical
   device rather than leaving macOS routed through BlackHole.

The signal chain, its order, and every parameter are read from `config.toml`. See
[`config_README.md`](config_README.md) for the complete configuration reference.

---

## Requirements

- macOS 15 (Sequoia) or newer, on Apple Silicon or Intel.
- The Swift toolchain (Xcode Command Line Tools).
- [Homebrew](https://brew.sh), `SwitchAudioSource`, `jq`, and the
  [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole) virtual driver.

You do **not** need to install these by hand. `ffx.sh` detects anything missing and
installs it automatically (Homebrew, the Command Line Tools, the Homebrew CLIs, and
the BlackHole cask), then builds the release binary on first run.

### Running the test suite

Building and running `audiofx` needs only the Command Line Tools. The test
suite additionally needs the `Testing` module, which the Command Line Tools do
not ship — it comes from Xcode or a swift.org toolchain. Without Xcode:

```sh
brew install swiftly
swiftly init --assume-yes --skip-install --no-modify-profile
swiftly install 6.3.3 --assume-yes
swiftly run swift test
```

`ffx.sh` and plain `swift build` keep using the Command Line Tools toolchain;
only `swiftly run` selects the swift.org one.

---

## Quick start

```sh
git clone https://github.com/anjunamw/audiofx.git
cd audiofx

# Set [device].output to the exact name shown by the device inventory.
# The checked-in profile is deliberately neutral and names a common built-in
# output only as a starting point.
./ffx.sh debug
$EDITOR config.toml

# Start the pipeline. On a fresh machine this installs every missing
# dependency, builds the release binary, routes audio through audiofx, and
# opens the persistent native control app. The shell command then returns.
./ffx.sh start

# Re-running start reveals the existing window. `levels` is a compatibility
# alias that does the same thing; it does not start a second process.
./ffx.sh start
./ffx.sh levels

# Edit live in the app and use Save / Save As, or edit the file externally and
# reload it into the running service.
$EDITOR config.toml
./ffx.sh reload

# Export the configured composite EQ response when you want a static artifact.
./ffx.sh eq-svg

# The UI Stop button and this command both restore direct physical output.
./ffx.sh stop
```

### `ffx.sh` commands

| Command | Action |
|---------|--------|
| `./ffx.sh start` | Install/build as needed, start the persistent DSP service and native control app, and route system audio through `audiofx`. If already running, reveal the existing window. |
| `./ffx.sh stop` | Gracefully stop the service and restore macOS output directly to the configured physical device. |
| `./ffx.sh restart` | Stop (including direct-output restoration), then start. |
| `./ffx.sh levels` | Compatibility alias for `start`; reveal the same persistent control window. |
| `./ffx.sh reload` | Re-read `config.toml` via `SIGHUP`; a failed replacement leaves or restores the prior working graph. |
| `./ffx.sh eq-svg` | Render a timestamped static composite EQ response into `EQs/`. |
| `./ffx.sh debug` | Print current devices, engine status, and recent log lines. |
| `./ffx.sh` | Print current input/output/DSP status. |
| `./ffx.sh help` | Show usage. |

### Environment variables

| Variable | Effect |
|----------|--------|
| `FFX_MIC_DEVICE` | System **input** device to select on `start` (prefix-matched). Set empty to leave the input untouched. |
| `FFX_REPAIR_CLT` | Set to `1` to permit the destructive Command Line Tools reinstall recovery path. Off by default. |

The capture and output device names are read from `config.toml` (`[device] input`
and `[device] output`), so `audiofx` works with any DAC, interface, or speakers —
just set the names that match your hardware.

---

## The audiofx binary directly

`ffx.sh` is the controller; the engine itself is a Swift executable you can run
on its own:

```sh
swift build -c release
.build/release/audiofx --list-devices             # enumerate audio devices
.build/release/audiofx --list-formats "MacBook Pro Speakers" # exact runtime + output pairs
.build/release/audiofx --list-params reverb       # list AU parameters for an effect
.build/release/audiofx --doctor                   # startup dependency report
.build/release/audiofx --probe-input "BlackHole 2ch" # 2 s capture-peak probe
.build/release/audiofx --config config.toml --verbose  # foreground, verbose
.build/release/audiofx --config config.toml --monitor  # persistent native control app
.build/release/audiofx --config config.toml --daemon   # auto start/stop on device presence
```

Signals: `SIGHUP` reloads the config; `SIGUSR1` reveals the existing control
window; `SIGINT`/`SIGTERM` shut down gracefully and restore direct output.

### Runtime checks

```sh
swift build -c debug -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
swift build -c release -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
./tools/test_all.sh
./tools/test_ring_buffer.sh
./tools/test_capabilities.sh
./tools/test_config_editor.sh
```

The standalone ring harness exercises stereo fidelity, wraparound, missing
channels, underrun/overrun accounting, capacity geometry, bounded clock
correction, interleaved/planar Float32 output, and Float32-to-signed-integer
conversion (including packed, aligned, interleaved, non-interleaved, and endian
variants). The capability suite verifies paired device/rate/depth selection and
read-only live enumeration.
The editor suite covers loss-preserving TOML Open/Save/Save As behavior,
external-edit conflict detection, validation/catalog metadata, staged route
application, live-edit rollback, and structural rebuild requests.

---

## Distributable build

```sh
./build.sh
```

One command produces both `dist/Audio Effects.app` and
`dist/Audio-Effects-1.0.0.dmg`. The pipeline runs the test suite, builds the
release binary, verifies it embeds no user-specific paths, generates the
application icon from the repository artwork, assembles `Audio Effects.app`
(executable, Info.plist with the microphone usage description, SwiftPM
resource bundle, and the repository `config.toml` as the bundled default
configuration), ad-hoc signs and verifies the bundle, validates the staged
app's `--doctor` report under a clean configuration home, proves the app
launches into its waiting state and exits cleanly when the configured audio
devices are absent, packages the compressed disk image with an `/Applications`
drag-install link, validates the `--doctor` report again from the mounted
read-only image, and publishes the signed app bundle beside the DMG.
Intermediates under `.work/` are removed on success.

Install by opening the DMG and dragging `Audio Effects.app` onto the bundled
`/Applications` link. The DMG binary is arm64 (Apple Silicon); an Intel slice
requires the full Xcode toolchain, which a Command Line Tools host does not
provide, so Intel machines build from source via `ffx.sh`.

> [!IMPORTANT]
> The current DMG is not a zero-touch installer. Its app is ad-hoc signed rather
> than Developer ID signed and notarized, and it does not install the required
> BlackHole virtual audio driver. Use the repository's `ffx.sh` bootstrap path
> to install missing prerequisites, or install BlackHole before launching the
> app. macOS also requires the user to approve audio-capture permission.

### Runtime behavior after prerequisites

A double-clicked `Audio Effects.app` depends on neither the repository
checkout, nor the working directory, nor the audio hardware attached to the
host:

- Configuration lives at
  `~/Library/Application Support/Audio Effects/config.toml` and is seeded from
  the bundled default on first launch. A corrupt or unwritable configuration
  falls back to built-in defaults with a status-bar explanation; the app does
  not exit.
- `--doctor` prints the startup dependency report — resource bundle, icon,
  AudioUnit registrations, configuration source, device inventory, route
  resolution, record-permission state — and exits 0 when the app is
  launchable. `build.sh` gates on this report twice.
- When the configured input device is absent, the app opens its window in a
  read-only waiting state and starts processing automatically when the device
  appears. It never substitutes the built-in microphone: routing a live
  microphone through a high-gain DSP chain into speakers is a feedback hazard.
- When the configured output device is absent, the app routes to the current
  system-default output when that device is distinct from the capture device
  and exposes a compatible PCM format the engine drives; otherwise it waits.
  Device hot-plug and default-output changes retry automatically; `SIGHUP`
  re-reads the configuration.
- After the pipeline starts, the app applies the macOS system route itself:
  the default output switches into the capture device and the optional
  `[device] mic` key pins the default input, with every change reported in
  the status bar. Stop restores the direct output. `ffx start`/`ffx stop`
  manage the same route externally.
- On first launch macOS asks for microphone access (system-audio capture uses
  an input tap). The request appears only once a viable route exists — a host
  with no matching devices never prompts. Denied permission produces a waiting
  state with instructions, not a failed launch.

---

## Project layout

```
audiofx/
├── ffx.sh                   # start/stop/levels/reload/eq-svg/debug controller
├── build.sh                 # test/build/bundle/sign/validate/DMG pipeline
├── Package.swift            # executable and Swift Testing targets
├── config.toml              # devices, order, EQ, and effects
├── config_README.md         # complete configuration/UI reference
├── Sources/audiofx/
│   ├── main.swift                 # CLI and signal lifecycle
│   ├── AudioFXApplicationController.swift # persistent app/transaction owner
│   ├── AudioFXBundledApp.swift    # bundled-app session, --doctor, route planner
│   ├── AudioFXEditor*.swift       # native shell, model, and editor pages
│   ├── AudioFXEQResponseGraph.swift # interactive EQ response editor
│   ├── ConfigurationDocument.swift # loss-preserving TOML documents
│   ├── EffectCatalog.swift        # runtime AU metadata and labels
│   ├── AudioPipeline.swift        # AVAudioEngine graph, AUHAL, metering
│   ├── AudioPipelineReplacement.swift # apply/rollback transaction
│   ├── DeviceManager.swift        # CoreAudio capabilities and negotiation
│   ├── RealtimeAudioRingBuffer.swift # lock-free bridge/conversion
│   └── LevelsWindow.swift         # AppKit window and meter canvas
├── Tests/audiofxTests/      # document, model, catalog, and capability tests
├── tools/test_*.sh          # focused verification entry points
├── tools/icon_background.swift # icon pad-color sampler used by build.sh
├── dist/                    # published signed app bundle and DMG
└── EQs/                     # opt-in static EQ response exports
```

---

## Credits and license

- [eqMac](https://eqmac.app/) by bitgapp — the interaction and UI benchmark.
  If you want its presets and per-app mixing, support it.
- [BlackHole](https://github.com/ExistentialAudio/BlackHole) by Existential Audio —
  the virtual audio driver that makes system-wide capture possible.
- EQ magnitude plots use the RBJ Audio EQ Cookbook biquad formulas.

This project is released under the MIT License.
