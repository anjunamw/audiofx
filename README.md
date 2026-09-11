# Audio Effects · Native System-Wide DSP for macOS

[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-111111?logo=apple)](#requirements)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-6e6e73?logo=apple)](#distributable-build)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](macos/Package.swift)
[![DSP at 384 kHz](https://img.shields.io/badge/DSP-384%20kHz-4db6ac)](#shipped-configuration)
[![BlackHole capture](https://img.shields.io/badge/capture-BlackHole%202ch-263238)](#how-it-works)
[![MIT licensed](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

**Your Mac. Your mix. Your signal chain.**

Turn your entire Mac into a live audio playground. Sculpt the low end, dial in
multiband compression, add tube warmth, and open up the stereo image—then watch
the signal respond through live spectra, per-stage meters, and an X-Y
oscilloscope. **Unlimited parametric EQ. Your choice of effect order. Sidechains
that make one effect drive another.** All inside a native macOS control app,
with device-supported processing rates including **384 kHz**.

The whole setup lives in one editable `config.toml`: your devices, your effects,
your parameters, your order. Tweak it live in the app, save a preset, and take
your sound with you. **Free and open source. No account, subscription, or
telemetry.**

> [!IMPORTANT]
> **Ready to shape your system audio?** Download
> [Audio Effects 1.1.4 for Apple Silicon](dist/Audio-Effects-1.1.4.dmg), or follow
> the [source quick start](#quick-start). This version uses **BlackHole 2ch** for
> capture; the source controller installs it automatically.

**[Explore the features](#features) · [Quick start](#quick-start) ·
[Configuration reference](config_README.md) · [Build your own](#distributable-build)**

---

## Features

- **An EQ without a band limit.** Add as many parametric bands as you need,
  drag the response curve, and see the result over live pre/post spectra.
- **Multiband compression under your control.** Build one to eight True
  Multiband bands, each with its own frequency range, threshold, ratio,
  attack, release, and makeup gain.
- **Build your own effects rack.** Chain Apple Audio Units with custom Auto
  Gain, Bass Mono, Tube Warmth, and Stereo Width. Add multiple instances and
  put them in the order that sounds right to you.
- **Make your effects talk to each other.** Route meters or parameters into
  other controls with independent sidechain amounts, inversion, attack, and
  release. Let compression shape an EQ band while you watch it happen.
- **See what you hear.** Per-stage level meters, pre/post spectra, an X-Y
  oscilloscope, and a configurable spectrum analyzer put the signal on display.
- **Keep every detail of your sound.** Edit live, Open/Save/Save As without
  losing TOML comments, and carry the entire setup in one portable file.
  Failed route changes restore the previous working graph.

> [!TIP]
> **Try a compressor-driven EQ.** On the Sidechains page, send a True Multiband
> band's gain reduction to an EQ band's gain. The EQ follows the compressor's
> activity while its saved baseline stays intact.

> [!NOTE]
> **The file is the preset.** The native editor and the DSP engine use the same
> human-readable configuration. Your chain stays editable, shareable, and easy
> to version alongside your other presets.

## How it works

This version uses BlackHole's virtual-loopback device to capture system playback:

```
System audio output ─► BlackHole 2ch (virtual) ─► audiofx engine ─► physical output (e.g. DAC/speakers)
                          (capture bridge)          (AVAudioEngine +              (HAL output unit)
                                                      AudioToolbox AU chain)
```

1. `macos/ffx.sh` sets the macOS **output** device to `BlackHole 2ch`, so every app's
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
4. The UI's **Stop** button, `./macos/ffx.sh stop`, Cmd-Q, and graceful termination tear the
   engine down and restore the system output directly to the configured physical
   device rather than leaving macOS routed through BlackHole.

The signal chain, its order, and every parameter are read from `config.toml`. See
[`config_README.md`](config_README.md) for the complete configuration reference.

---

## Sidechains in the UI

The **Sidechains** page selects a source effect, source signal or parameter,
destination effect, and destination control. Every exposed Audio Unit parameter
is available as a source; every writable parameter is a destination. Synthetic
Pre Gain, dedicated Preamp Gain, and each Parametric EQ band's frequency, gain,
bandwidth, and filter type participate too. Read-only parameters remain sources
only, and the UI reports parameters unavailable in the effect's current mode.

Each send adds `source value × amount` to the destination's saved base value.
**Invert** negates that contribution: positive becomes negative and negative
becomes positive. Amount is 0.01–40× (1× = 100%); 0 mutes the send. Attack and
Release smooth each route independently. Multiple sends to a destination add
before clamping to its range; switches and indexed controls snap to valid steps.
The main audio path remains unchanged by creating a send.

The mapping label states both units. For example, Width at 150%, Amount 0.01×,
and Invert produce a −1.5 dB offset when the destination is an EQ band gain.
Parameters emit their current setting, while meter sources emit measured audio
activity. A parameter without modulation remains a constant source. Destination
controls and graphs show live values without saving modulation into the baseline.

Routes persist in `[[sidechain]]` tables. `source_metric = "parameter:width_percent"`
selects Stereo Width's Width parameter; existing meter identifiers such as
`automatic_gain_db` and `band_1_gain_reduction_db` remain supported. `invert = true`
reverses the route, and omission defaults to false. `amount_percent`, `attack_ms`,
and `release_ms` retain their existing meanings.

## Requirements

- macOS 15 (Sequoia) or newer, on Apple Silicon or Intel.
- The Swift toolchain (Xcode Command Line Tools).
- [Homebrew](https://brew.sh), `SwitchAudioSource`, `jq`, and the
  [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole) virtual driver.

You do **not** need to install these by hand. `macos/ffx.sh` detects anything missing and
installs it automatically (Homebrew, the Command Line Tools, the Homebrew CLIs, and
the BlackHole cask), then builds the release binary on first run.

### Running the test suite

The runner schedules tests sequentially because native AppKit work shares the
main actor with deadline-based editor tests. Explicit concurrency tests retain
their concurrent tasks; every test and assertion still runs.

`./macos/tools/test_all.sh` (and `./macos/build.sh`, which calls it) pass the Command Line
Tools `Testing.framework` search path into SwiftPM so `import Testing` resolves.
Do not run bare `swift test`; that misses the framework and fails.

```sh
./macos/tools/test_all.sh
./macos/build.sh
```

---

## Shipped configuration

The repository [`config.toml`](config.toml) is the selected listening profile dated
2026-09-11. The build copies that file unchanged into the application's bundled
default. It uses BlackHole 2ch input, LOXJIE AUDIO output, Shure MVX2U microphone,
384 kHz / 32-bit audio, and a 512-frame buffer. Its chain is:

```text
Stereo Width → Auto Gain → True Multiband → Preamp → EQ → Auto Gain 2 → Peak Limiter
```

> [!IMPORTANT]
> **Start with your hardware.** This is a tuned profile with active EQ,
> compression, and sidechains. Set the device names and a supported sample rate
> for your hardware before starting. The installed app seeds this profile only
> when its configuration does not already exist; an existing saved configuration
> remains in use. Open `config.toml` in the app to load the shipped profile explicitly.

## Quick start

```sh
git clone https://github.com/anjunamw/audiofx.git
cd audiofx

# Start the pipeline. On a fresh machine this installs every missing
# dependency, builds the release binary, routes audio through audiofx, and
# opens the persistent native control app. The shell command then returns.
./macos/ffx.sh start

# Re-running start reveals the existing window. `levels` is a compatibility
# alias that does the same thing; it does not start a second process.
./macos/ffx.sh start
./macos/ffx.sh levels

# Edit live in the app and use Save / Save As, or edit the file externally and
# reload it into the running service.
"${EDITOR:-vi}" config.toml
./macos/ffx.sh reload

# Export the configured composite EQ response when you want a static artifact.
./macos/ffx.sh eq-svg

# The UI Stop button and this command both restore direct physical output.
./macos/ffx.sh stop
```

### `macos/ffx.sh` commands

| Command | Action |
|---------|--------|
| `./macos/ffx.sh start` | Install/build as needed, start the persistent DSP service and native control app, and route system audio through `audiofx`. If already running, reveal the existing window. |
| `./macos/ffx.sh stop` | Gracefully stop the service and restore macOS output directly to the configured physical device. |
| `./macos/ffx.sh restart` | Stop (including direct-output restoration), then start. |
| `./macos/ffx.sh levels` | Compatibility alias for `start`; reveal the same persistent control window. |
| `./macos/ffx.sh reload` | Re-read `config.toml` via `SIGHUP`; a failed replacement leaves or restores the prior working graph. |
| `./macos/ffx.sh eq-svg` | Render a timestamped static composite EQ response into `EQs/`. |
| `./macos/ffx.sh debug` | Print current devices, engine status, and recent log lines. |
| `./macos/ffx.sh` | Print current input/output/DSP status. |
| `./macos/ffx.sh help` | Show usage. |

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

`macos/ffx.sh` is the controller; the engine itself is a Swift executable you can run
on its own:

```sh
swift build --package-path macos -c release
macos/.build/release/audiofx --list-devices             # enumerate audio devices
macos/.build/release/audiofx --list-formats "LOXJIE AUDIO" # exact runtime + DAC pairs
macos/.build/release/audiofx --list-params reverb       # list AU parameters for an effect
macos/.build/release/audiofx --doctor                   # startup dependency report
macos/.build/release/audiofx --probe-input "BlackHole 2ch" # 2 s capture-peak probe
macos/.build/release/audiofx --config config.toml --verbose  # foreground, verbose
macos/.build/release/audiofx --config config.toml --monitor  # persistent native control app
macos/.build/release/audiofx --config config.toml --daemon   # auto start/stop on device presence
```

Signals: `SIGHUP` reloads the config; `SIGUSR1` reveals the existing control
window; `SIGINT`/`SIGTERM` shut down gracefully and restore direct output.

### Runtime checks

```sh
swift build --package-path macos -c debug -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
swift build --package-path macos -c release -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
./macos/tools/test_all.sh
./macos/tools/test_ring_buffer.sh
./macos/tools/test_capabilities.sh
./macos/tools/test_config_editor.sh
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
./macos/build.sh
```

One command produces `dist/Audio-Effects-1.1.4.dmg` and `dist/Audio Effects.app`. The pipeline runs the
test suite, builds the release binary, verifies it embeds no user-specific
paths after stripping debug metadata, generates the application icon from the repository artwork, assembles
`Audio Effects.app` (executable, Info.plist with the microphone usage
description, SwiftPM resource bundle, and the repository `config.toml` as the
bundled default configuration), ad-hoc signs and verifies the bundle, validates
the staged app's `--doctor` report under a clean configuration home, proves the
app launches into its waiting state and exits cleanly when the configured audio
devices are absent, packages the compressed disk image with an `/Applications`
drag-install link, and validates the `--doctor` report again from the mounted
read-only image. Intermediates under `macos/.work/` are removed on success.

> [!TIP]
> **Grab the app and make it yours.** Open the DMG and drag `Audio Effects.app`
> onto the bundled `/Applications` link. The public DMG is for Apple Silicon;
> Intel users build from source on an Intel Mac. The build targets the host
> architecture. The app is ad-hoc signed and is not notarized.

### Installed app

The app carries its compiled engine and resources. BlackHole must be installed
for the shipped input route. The app opens in a waiting state when that input
is absent:

- Configuration lives at
  `~/Library/Application Support/Audio Effects/config.toml` and is seeded from
  the bundled default on first launch. A corrupt or unwritable configuration
  falls back to built-in defaults with a status-bar explanation; the app does
  not exit.
- `--doctor` prints the startup dependency report — resource bundle, icon,
  AudioUnit registrations, configuration source, device inventory, route
  resolution, record-permission state — and exits 0 when the app is
  launchable. `macos/build.sh` gates on this report twice.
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
  the status bar. Stop restores the direct output. `./macos/ffx.sh start`/`./macos/ffx.sh stop`
  manage the same route externally.
- On first launch macOS asks for microphone access (system-audio capture uses
  an input tap). The request appears only once a viable route exists — a host
  with no matching devices never prompts. Denied permission produces a waiting
  state with instructions, not a failed launch.

---

## Project layout

```text
audiofx/
├── .idea/                  # shared project and platform modules
├── macos/
│   ├── Package.swift       # Swift executable, C helper, and test target
│   ├── Sources/            # macOS engine, DSP, and native editor
│   ├── Tests/              # all 206 Swift tests
│   ├── tools/              # test runners and DSP characterization tools
│   ├── build.sh            # test, build, sign, and package
│   └── ffx.sh              # source-build controller
├── raspbian/               # reserved platform directory; no implementation
├── config.toml             # shared default listening profile
├── config_README.md        # configuration reference
├── CHANGELOG.md
├── README.md
├── LICENSE
├── dist/                   # macOS application and disk image
└── EQs/                    # optional EQ response exports
```

`macos/config.toml` is a relative link to the shared root configuration, preserving
the package's default CLI and test lookups without a second copy.

The IDE project registers three modules. `audiofx.iml` owns shared root files
and excludes the platform directories. `macos.iml` owns `macos/`;
`raspbian.iml` owns `raspbian/`. The Raspbian directory reserves space for a
future Raspberry Pi version and contains no application code.

Build and controller scripts resolve their files relative to the repository,
so the checkout location does not affect the shared default configuration.
Local IDE workspace, account, database, and plugin state is excluded from Git;
portable module and Swift package settings are shared.

## Credits and license

- [eqMac](https://eqmac.app/) by bitgapp — the interaction and UI benchmark.
  If you want its presets and per-app mixing, support it.
- [BlackHole](https://github.com/ExistentialAudio/BlackHole) by Existential Audio —
  the virtual audio driver that makes system-wide capture possible.
- EQ magnitude plots use the RBJ Audio EQ Cookbook biquad formulas.

This project is released under the [MIT License](LICENSE).
