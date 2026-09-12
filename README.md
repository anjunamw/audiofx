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
[Supported devices](#supported-devices) · [Configuration reference](config_README.md) · [Build your own](#distributable-build)**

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

## Supported Devices

**Bring your preset. Know your hardware. Keep your sound.**

On macOS, the ceiling belongs to **your Mac, your audio interface, and your
effects chain**. A supported 384 kHz device is one part of the equation; the
computer still has to process every frame on time. There is no universal Mac
performance promise hiding behind that sample-rate badge.

The Raspberry Pi builds give us fixed hardware to measure. Here is what the
shipped seven-stage chain actually delivered on **September 11, 2026**:

| Device | Where it stands | Current limits |
|--------|-----------------|----------------|
| **macOS · Apple Silicon or Intel** | Your hardware sets the pace. Native controls, system-audio capture, and device-supported processing rates. | macOS 15+. Rate/depth support comes from the selected interface; sustainable DSP load depends on the Mac and the chain. |
| **Raspberry Pi 5** | **Plenty of headroom.** The full shipped chain processed live iPhone AirPlay audio at 192 kHz; DSP processing at 384 kHz was also demonstrated. | Native outputs are deliberately capped at **192 kHz**. The tested board has 16 GB RAM. Physical 384 kHz output was not verified. |
| **Raspberry Pi Zero 2 W** | **The whole shipped chain, on the little board.** Live iPhone AirPlay audio ran at **96 kHz** without removing an effect. | Native outputs are capped at **96 kHz**. At 192 kHz, the same chain exceeded its processing budget and repeatedly overran capture. |
| **Raspberry Pi 3B+** | **The full chain, through both native outputs.** Live iPhone AirPlay audio ran with 192 kHz DSP through the analog and connected HDMI paths. | Native processing is capped at **192 kHz**. The analog driver accepts 192 kHz / 16-bit PCM; the tested HDMI display accepts 48 kHz / 16-bit PCM. USB audio device mode is unavailable. |

### The same chain. Three very different boards.

The [Pi 5](https://www.raspberrypi.com/products/raspberry-pi-5/) brings four
2.4 GHz Cortex-A76 cores. The
[Zero 2 W](https://www.raspberrypi.com/products/raspberry-pi-zero-2-w/) brings four
1 GHz Cortex-A53 cores and 512 MB RAM. The
[3B+](https://www.raspberrypi.com/products/raspberry-pi-3-model-b-plus/) has four
1.4 GHz Cortex-A53 cores and 1 GB RAM. **Four cores does not make them equal.**
AudioFX processes the effects chain on one worker; output clock correction runs
on another. Each worker still has to meet its own audio deadline.

- **Pi 5 at 192 kHz:** roughly **21% of one core** across the DSP, ALSA, and
  AirPlay processes, with about **45 MiB** combined resident memory in the
  recorded run. The earlier 384 kHz run reported about **33% DSP load**.
- **Zero 2 W at 192 kHz:** roughly **115% reported DSP load**, with **603 capture
  overruns** in the recorded interval—even on silence. The board ran at 1 GHz
  with no reported throttling. This rate does not sustain the shipped chain.
- **Zero 2 W at 96 kHz:** **58% average DSP load**, **61% at the 95th percentile**,
  and **71% maximum reported load** during the phone-audio measurement. It
  processed **48.45 seconds of audio over 48.60 seconds of observation**, with
  zero output clips, no runtime errors, and no capture overruns in the current
  service log. The audio processes occupied about **39 MiB** of resident memory.
- **3B+ at 192 kHz:** the full phone-fed chain averaged **83% DSP load on
  analog** and **84% on HDMI**, with 95th-percentile loads of **84% and 85%**.
  Each 60-second measurement had zero clips, no runtime errors, and no stops.
  Both hardware output paths also ran beyond two minutes without ALSA underruns
  after the clock-synchronization fix.
- **3B+ at 96 kHz:** **43% average DSP load**, **45% at the 95th percentile**,
  and **60% maximum** in the 60-second analog run. **More room for your rack.**
  The same seven effects stayed enabled, with zero clips and no runtime errors.

At 192 kHz, the 3B+ used roughly **1.8–1.9 CPU cores in total**, including the
output resampler, ALSA, and AirPlay, with about **44 MiB** combined resident
memory. It held 1.4 GHz at roughly **57°C**, with no reported throttling.
The Pi 5 and Zero figures above are their earlier recorded runs; their physical
output paths were not exercised in the 3B+ session.

DSP load is the engine's smoothed processing-time measurement against the audio
deadline; it excludes the separate output resampler. These are observations of the **shipped chain**, not a promise that
every possible rack fits at the same rate. Add effects, change the workload,
and watch the meters.

> [!IMPORTANT]
> **The preset travels. The Pi sets the working rate.** Load a TOML requesting
> 384 kHz and native processing runs at **192 kHz on Pi 5 and 3B+** or **96 kHz on Zero 2 W**.
> The original TOML rate stays intact for reuse. External DAC routes retain the
> requested rate; the DAC's formats and the board's processing budget still apply.

### What is working—and what still needs a cable

- **The 3B+ runs from a fresh image.** The tested board is a Model B Plus
  Rev 1.3 running 64-bit Debian 13. Provisioning, browser controls, preset
  import/export, and both native hardware PCM streams are verified. Analog
  distortion, electrical bandwidth, and speaker quality remain unmeasured.
- **Independent clocks stay in step.** A bounded audio queue and band-limited
  adaptive resampling keep capture and playback synchronized. At the shipped
  block size, the queue targets **100 ms** and initially fills **300 ms**;
  larger blocks increase those figures. Native analog output uses at least
  **80 ms** of driver buffering. That buffering adds latency beyond the DSP
  block size and AirPlay's own delay.
- **AirPlay into DSP is verified from an iPhone on all three boards.** The
  off-the-shelf Shairport Sync receiver feeds the chain through a 44.1 kHz,
  stereo, 16-bit ALSA bridge; AudioFX resamples to the processing rate.
- **The browser keeps the controls and live feedback.** Requests are capped at
  five updates per second and never pile up. The Zero's measured Wi-Fi run
  delivered roughly two updates per second, with a 0.79-second 95th-percentile
  response time. Expect a slower display on the smaller board.
- **USB audio device mode is configured on Pi 5 and Zero 2 W.** The Zero needed a
  reboot to switch its USB controller into peripheral mode. Both playback and
  capture interfaces are present; external-host enumeration and a physical
  USB audio round trip remain unverified.
- **The 3B and 3B+ keep their USB host ports.** Their onboard hub rules out
  USB audio device mode. The installer leaves that controller alone, preserving
  the USB and Ethernet path. See Raspberry Pi's
  [OTG hardware guide](https://pip-assets.raspberrypi.com/categories/685-app-notes-guides-whitepapers/documents/RP-009276-WP-1-Using%20OTG%20mode%20on%20Raspberry%20Pi%20SBCs).
- **Native HDMI devices are detected, not assumed to share a name.** Pi 5
  exposes `vc4hdmi0`/`vc4hdmi1`; Zero 2 W and 3B+ expose `vc4hdmi`. The 3B+
  delivered the processed stream to a connected display at **48 kHz**, matching
  its advertised PCM formats. The earlier Pi 5 and Zero measurements used
  disconnected HDMI routes and verified DSP monitoring only.
- **Some displays report malformed capabilities.** The bench display includes
  an invalid extra audio descriptor. Linux prints the informational message
  `HDMI: audio coding type 0 not expected` while retaining its valid stereo PCM
  entry. That message continued during the successful HDMI run; it did not
  prevent the verified PCM output.
- **Linux runs Linux processors.** The Pi accepts the shared TOML format, but
  Apple-only effects use Linux equivalents; bit-identical Apple Audio Unit
  output is not claimed.
- **Sender compatibility has a boundary too.** An auxiliary pyatv sender
  crashed the packaged Shairport Sync decoder before audio reached AudioFX.
  The iPhone path succeeded. That failed probe is excluded from the CPU comparison.

### Put it on your Pi

Grab [`audiofx-pi-aarch64.tar.gz`](dist/audiofx-pi-aarch64.tar.gz) for
**64-bit Debian 13**, or build the release yourself. **One controller. One
shared preset. Keep the machine-specific details private.**

Deployment settings live in the ignored `raspbian/.local/hosts.env` file as
`NAME=value` entries: `RPI_IP` selects the destination, `RPI_BUILD_IP` selects
the ARM64 Debian build host, and `RPI_USER`/`RPI_PASS` supply its login and sudo
credentials. SSH uses the operator's `~/.ssh/id_ed25519` key; `ffx.sh bootstrap`
installs the public key on a fresh target. `RPI_HOST_KEY` selects another address
entry when working with several boards. No personal path or host address is
compiled into the project.

```sh
bash raspbian/build.sh
bash raspbian/ffx.sh deploy
bash raspbian/ffx.sh status
bash raspbian/ffx.sh inspect
```

The build checks the source, builds browser assets locally, and produces the
ARM64 archive on `RPI_BUILD_IP`. **Building does not install or restart the
service.** Deployment installs the existing archive on `RPI_IP` and preserves
saved presets and routing. Use a larger Pi as the build host and send the same
release to the Zero; the Zero does not need a compiler or a browser installed.

**Fresh SD card? Package maintenance is part of deployment.** The installer
runs `apt-get update` and a noninteractive `apt-get upgrade -y` before installing
ALSA, Shairport Sync, and the other runtime dependencies. The upgrade preserves
modified package configuration files. No hand-run update step is required.

The control workstation needs Bash, OpenSSH, curl, jq, and a SHA-256 utility.
Source builds also need Node.js 22.18+, npm, Rust 1.85+, ShellCheck, and shfmt.
Browser inspection installs Playwright's bundled Chromium, so it does not depend
on a particular desktop browser installation. For the Zero's rate check, run
`AUDIOFX_NATIVE_RATE_LIMIT=96000 bash raspbian/ffx.sh inspect`.

`ffx.sh` also handles start, stop, restart, save, reload, preset loading,
hardware inspection, and measured runtime feedback. Run `bash raspbian/ffx.sh help`
for the command list. Private settings, dependency caches, browser profiles,
and measurement logs stay outside the public source and release package.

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
├── raspbian/
│   ├── Cargo.toml          # Rust package and explicit source/test targets
│   ├── Cargo.lock          # pinned Rust dependency resolution
│   ├── config.toml         # relative link to the shared preset
│   ├── Sources/
│   │   ├── audiofx/        # Linux DSP and control API
│   │   └── web/            # browser source and its npm manifests
│   ├── Tests/             # DSP and configuration compatibility checks
│   ├── tools/             # build, deployment, host control, and inspection
│   ├── build.sh            # validate and package the ARM64 release
│   └── ffx.sh              # Raspberry Pi controller
├── config.toml             # shared default listening profile
├── config_README.md        # configuration reference
├── CHANGELOG.md
├── README.md
├── LICENSE
├── dist/                   # macOS releases and Raspberry Pi install package
└── EQs/                    # optional EQ response exports
```

Both platform `config.toml` paths link to the shared root configuration,
preserving one source for the default listening profile.

The IDE project registers three modules. `audiofx.iml` owns shared root files
and excludes the platform directories. `macos.iml` owns `macos/`;
`raspbian.iml` owns `raspbian/`. The Raspbian directory contains the Rust DSP
service, browser controls, and Raspberry Pi installation and deployment scripts.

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
- [Rubato](https://github.com/HEnquist/rubato) supplies the Pi's band-limited
  adaptive resampler for keeping independent audio clocks synchronized.

This project is released under the [MIT License](LICENSE).
