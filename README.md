# Audio Effects · Native System-Wide DSP for macOS

[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-111111?logo=apple)](https://support.apple.com/macos)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-6e6e73?logo=apple)](#compatibility)
[![Swift 6.3](https://img.shields.io/badge/Swift-6.3-F05138?logo=swift&logoColor=white)](Package.swift)
[![Runtime dependencies: none](https://img.shields.io/badge/runtime%20dependencies-none-2ea44f)](#what-just-works-means)
[![MIT licensed](https://img.shields.io/badge/license-MIT-blue)](LICENSE.md)

> [!IMPORTANT]
> **One DMG. One app. No runtime dependency installer.** A person can download
> [`Audio-Effects-1.0.0.dmg`](dist/Audio-Effects-1.0.0.dmg), drag
> **Audio Effects.app** to Applications, approve macOS Gatekeeper and System
> Audio Recording when prompted, and start processing sound. They do not need
> Homebrew, Xcode, Command Line Tools, Swift, Terminal, or a virtual audio
> driver.

Audio Effects is a free, open-source, system-wide audio DSP engine for macOS. It
captures playback through Apple's native Core Audio process-tap API, sends it
through a configurable Audio Unit graph, and renders the processed stream
directly to the selected speakers, headphones, DAC, or audio interface.

> Audio Effects is not an installer wrapped around a pile of prerequisites. The
> application is the complete runtime: capture bootstrap, configuration,
> routing, DSP, editor, metering, recovery, and cleanup are one governed system.

> [!NOTE]
> This README is the end-user installation and operating guide. The complete
> configuration schema lives in [`config_README.md`](config_README.md), while
> the reproducible release pipeline lives in [`build.sh`](build.sh).

---

## 1. Install and hear processed audio

### Download

1. Download [`Audio-Effects-1.0.0.dmg`](dist/Audio-Effects-1.0.0.dmg).
2. Open the DMG.
3. Drag **Audio Effects.app** onto the **Applications** shortcut.
4. Eject the disk image.

The repository also tracks the verified
[`Audio Effects.app`](dist/Audio%20Effects.app) bundle for inspection. The DMG
is the normal installation path.

### Open it through Gatekeeper

The public build is ad-hoc signed and integrity-checked, but it is not yet
Developer ID signed or notarized. macOS therefore requires one explicit trust
decision:

1. Open **Applications** in Finder.
2. Control-click **Audio Effects.app**, choose **Open**, then choose **Open**
   again.
3. If macOS still blocks it, open **System Settings → Privacy & Security**.
4. Scroll to **Security**, click **Open Anyway** beside Audio Effects, approve
   with Touch ID or your password, and confirm **Open**.

That exception is remembered for this app. Apple documents the same flow in
[Open a Mac app from an unidentified developer](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unidentified-developer-mh40616/mac).

### Approve System Audio Recording

On the first capture read, macOS asks whether Audio Effects may record system
audio. Choose **Allow**. If macOS asks for a relaunch, quit Audio Effects and
open it once more.

If permission was denied:

1. Open **System Settings → Privacy & Security**.
2. Open **Screen & System Audio Recording**.
3. Enable **Audio Effects**.
4. Quit and reopen the app.

This is an operating-system privacy decision, not a missing dependency.
[Apple's permission guide](https://support.apple.com/guide/mac-help/control-access-to-screen-and-system-audio-recording-mchl592e5686/mac)
shows the same settings panel.

> [!TIP]
> Do not install a virtual audio driver for Audio Effects. Native
> **System Audio** capture is created privately when the app starts and removed
> when it stops.

### Choose the output and edit

The app starts with a neutral 48 kHz profile. Open **Audio I/O** to select the
physical output you want, then use the Parametric EQ, effect pages, Processing
Order, and Levels views normally. If the starter profile names an output that
is not present, Audio Effects automatically proposes the current compatible
macOS output instead of failing.

---

## 2. What “just works” means

The distributed app owns every runtime prerequisite it can legitimately own.
The only user interactions are macOS security and privacy consent.

| Concern | What the app does |
|---|---|
| System-audio capture | Creates an Apple Core Audio global stereo process tap; no third-party driver |
| Feedback prevention | Excludes the Audio Effects process from its own tap |
| Duplicate playback | Uses `mutedWhenTapped`, so original app output is suppressed while the processed path is active |
| Input endpoint | Attaches the tap to a private, process-scoped aggregate input |
| Prerequisite verification | Waits for Core Audio to publish the input and verifies it before graph preflight |
| Physical output | Writes directly to the selected device through an AUHAL output unit |
| Configuration | Seeds a neutral, editable profile into Application Support on first launch |
| Recovery | Preserves the prior working graph and hardware state if replacement startup fails |
| Repeat runs | Detects and reuses the active tap; teardown is safe to call more than once |
| Shutdown | Stops render callbacks, destroys the private aggregate, destroys the tap, and exits cleanly |
| Package managers | None at runtime |
| Network services | None |

### Native capture architecture

```mermaid
flowchart LR
    A["macOS playback apps"] --> B["Private Core Audio process tap"]
    B --> C["Private aggregate input"]
    C --> D["AVAudioEngine · Float32 DSP graph"]
    D --> E["Lock-free bridge"]
    E --> F["AUHAL physical output"]
    F --> G["Speakers · headphones · DAC · interface"]
    H["Audio Effects output process"] -. "excluded from capture" .-> B
```

The process tap and aggregate device exist only inside the running Audio
Effects process. They are not installed into `/Library`, do not register a
kernel or system extension, do not replace the selected macOS output, and are
not persistent after the app exits.

Apple's
[Capturing system audio with Core Audio taps](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)
sample describes the same public API boundary. Audio Effects wraps that
boundary in a verified lifecycle and feeds it into the existing DSP engine.

### Idempotent startup and recovery

```mermaid
flowchart TD
    A["Resolve or seed config"] --> B{"Native System Audio?"}
    B -- yes --> C{"Tap already active?"}
    C -- no --> D["Create tap"]
    C -- yes --> F["Reuse it"]
    D --> E["Create + verify private input"]
    E --> F
    B -- explicit physical input --> G["Use configured input"]
    F --> H["Preflight exact input/output formats"]
    G --> H
    H --> I["Snapshot touched hardware"]
    I --> J["Build and start candidate graph"]
    J -- success --> K["Publish ready state"]
    J -- failure --> L["Restore hardware + prior graph"]
    K --> M["Stop: graph → aggregate → tap"]
```

Every mutating step has a postcondition. A malformed edit is rejected before
the live route stops. A candidate graph that cannot start rolls back. A stale
legacy default is migrated to `System Audio` atomically. A silent desktop does
not deadlock startup; the aggregate starts immediately and supplies silence
until another process emits sound.

---

## 3. The signal chain

The checked-in profile is deliberately conservative:

- preamp at `0.0 dB`;
- ten populated parametric EQ bands from 31.25 Hz through 16 kHz;
- every EQ band at `0.0 dB` with a one-octave bandwidth;
- high-pass, low-pass, bass mono, compressors, reverb, and auto-gain disabled;
- peak limiter enabled with `0.0 dB` pre-gain as a full-scale safety catch;
- 48 kHz, Float32 internal processing, and a 512-frame requested buffer.

Nothing is hidden in a binary preset. The same values appear in
[`config.toml`](config.toml), in the native editor, and in saved documents.

### Processing features

- Unlimited parametric EQ bands with arbitrary frequency, gain, bandwidth, and
  parametric, shelf, pass, stop, or resonant filter types.
- A live draggable composite EQ response plus pre/post spectrum display.
- Apple's multiband compressor, dynamics processor, reverb, delay, pitch,
  filtering, and peak-limiter Audio Units.
- A custom true multiband compressor with four Linkwitz-Riley bands, standard
  Threshold / Ratio / Attack / Release / Makeup controls, and measured
  per-band gain reduction.
- A custom bass-mono stage and a bounded auto-gain stage.
- Arbitrary processing order from the human-readable `[order]` table.
- Live parameter updates for compatible edits and transactional graph
  replacement for topology or route changes.
- Per-stage RMS/peak meters, peak hold, clip count, dynamics reduction,
  spectra, session peak, FIFO fill, underrun/overrun counts, and clock-drift
  correction.
- Loss-preserving Open, Save, and Save As: comments and unknown TOML fields are
  retained instead of canonicalizing the entire file.

### Why the custom multiband compressor exists

Apple's multiband unit has useful character, but its controls do not map cleanly
to a conventional compressor and its crossover has measurable insertion loss
at nominally neutral settings. Audio Effects retains that unit and also ships a
separate `true_multiband_compressor` whose 1:1 mode is tested for
transparency, whose gain law uses standard terminology, and whose metering is
reported by the rendering unit itself.

---

## 4. Configuration as a portable document

The installed app keeps its live document at:

```text
$HOME/Library/Application Support/Audio Effects/config.toml
```

On first launch it creates the directory and copies the bundled neutral
template. The write is local to the current account. A corrupt or unwritable
document does not terminate the app; the window opens with a clear status and
safe built-in defaults.

The core route is intentionally portable:

```toml
[device]
input = "System Audio"
output = "MacBook Pro Speakers"
sample_rate = 48000
bit_depth = 32
buffer_size = 512
monitor_rate = 0.1
peak_hold_ms = 1500

[preamp]
gain_db = 0.0
```

`System Audio` is a capture mode owned by the app, not the name of hardware the
user needs to install. Select the output from the Audio I/O page; the exact
device name is then saved in the document.

Older audiofx documents that contain the former default loopback name are
migrated automatically to `System Audio` while preserving the output, sample
rate, effects, comments, and other settings. Explicitly configured physical
inputs remain untouched.

See [`config_README.md`](config_README.md) for every section, supported effect,
parameter name, filter type, editor behavior, and validation rule.

---

## 5. Security, permissions, and privacy

### What macOS may ask

| Prompt | Why it appears | Required for default use? |
|---|---|---|
| Gatekeeper **Open** / **Open Anyway** | The current public artifact is ad-hoc signed, not notarized | Yes, once |
| **System Audio Recording** | The native process tap reads playback from other apps | Yes, once |
| **Microphone** | A user explicitly selected a physical input instead of `System Audio` | No |
| Administrator password for installation | Not used | No |

### What Audio Effects does not do

- It does not upload, stream, record, or retain captured audio.
- It does not include analytics, telemetry, an account system, ads, or an
  updater.
- It does not install launch agents, daemons, kernel extensions, audio drivers,
  package managers, or command-line tools.
- It does not require administrator privileges.
- It does not alter the macOS default output for native capture.

Captured frames remain in memory long enough to pass through the DSP graph and
bounded ring buffer. The only persistent user data is the configuration the
user saves.

---

## 6. Day-to-day operation

### Start

Open **Audio Effects** from Applications. Reopening it while the persistent
service is already running reveals the existing control window instead of
starting a second DSP process.

### Apply changes

Parameter-only edits reach the live graph. Structural edits and Audio I/O
changes go through a preflighted replacement transaction. If the new graph
fails, Audio Effects restores the prior graph and reports the exact failure in
the window.

### Stop

Use the window's **Stop** action or press **Command-Q**. Audio Effects stops the
output callback first, then the engine, private aggregate, and process tap.
Because native capture never replaces the system output, ordinary playback
returns directly to the output selected in macOS as soon as the tap stops.

### Hot-plug behavior

- If the configured output disappears, Audio Effects uses the current
  compatible system output when safe.
- If no safe output is available, the app remains open in a waiting state.
- Core Audio topology changes trigger a debounced retry.
- The built-in microphone is never silently substituted for a missing explicit
  input.

---

## 7. Troubleshooting

### The app is blocked before it opens

Use the Gatekeeper steps in [Open it through Gatekeeper](#open-it-through-gatekeeper).
Moving the app into Applications before approving it avoids granting separate
exceptions to copies at different paths.

### The window opens but meters remain at silence

1. Confirm **Audio Effects** is enabled under **System Settings → Privacy &
   Security → Screen & System Audio Recording**.
2. Quit and reopen the app after changing that permission.
3. Play audio in another application; Audio Effects intentionally excludes its
   own output from capture.
4. Open **Audio I/O** and confirm the selected physical output is connected.
5. Check the status line for a format or route diagnostic.

### Audio is doubled

Quit any older loopback-based audio routing tool that may still be changing the
macOS output. Audio Effects itself uses `mutedWhenTapped`, which suppresses the
unprocessed path only while its native tap is actively read.

### Audio stops after an interface is unplugged

Reconnect it or select another output in **Audio I/O**. The app remains alive
and retries instead of terminating.

### The app was force-killed

The native tap and private aggregate are process-scoped, so macOS removes them
with the process. The next launch creates and verifies a fresh pair. No
persistent driver repair is needed.

---

## 8. Compatibility

| Item | Current public artifact |
|---|---|
| Minimum OS | macOS 15.0 |
| CPU | Apple Silicon (`arm64`) |
| App version | 1.0.0 |
| App identifier | `com.anjunamw.audiofx` |
| Signing | Ad-hoc signed and seal-verified |
| Notarization | Not yet notarized |
| Runtime prerequisites | None outside macOS |

The Core Audio process-tap API first appeared before this project's minimum OS,
so every supported runtime includes it. The tracked DMG is Apple Silicon only;
Intel users can build the source on an Intel Mac with a compatible Swift
toolchain, but the published 1.0.0 DMG does not claim an Intel slice.

---

## 9. Release verification

[`build.sh`](build.sh) is a fail-closed release pipeline, not a packaging
shortcut. A successful run proves:

1. the Swift test suite passes;
2. the release executable builds and its debug metadata is stripped;
3. the binary contains neither a build-account name nor a `/Users/` path;
4. the icon, resource bundle, neutral configuration, executable, and privacy
   strings are present;
5. the app's code-signature seal verifies;
6. a clean configuration home is seeded successfully;
7. the staged app creates and destroys native System Audio capture;
8. the GUI enters a stable waiting state when deliberately configured with
   nonexistent devices;
9. the DMG verifies, mounts read-only, and exposes an Applications shortcut;
10. the app inside the mounted DMG repeats the native-capture doctor;
11. the published `.app` is copied only after every earlier gate passes.

The native capture probe can additionally perform a real two-second read:

```sh
dist/Audio\ Effects.app/Contents/MacOS/audiofx --probe-system-audio
```

Success reports the private device, sample rate, linear peak, and dBFS peak,
then destroys the aggregate and tap before exiting.

---

## 10. Building from source

> [!CAUTION]
> This section is for contributors. People installing the DMG do not need any
> of these tools or commands.

Clone and build:

```sh
git clone https://github.com/anjunamw/audiofx.git
cd audiofx
swift build -c release
./build.sh
```

The release pipeline produces:

```text
dist/Audio Effects.app
dist/Audio-Effects-1.0.0.dmg
```

The test target uses Apple's Swift Testing package. On a Command Line Tools
host that lacks the `Testing` module, a swift.org toolchain can run it:

```sh
brew install swiftly
swiftly init --assume-yes --skip-install --no-modify-profile
swiftly install 6.3.3 --assume-yes
swiftly run swift test
```

That dependency belongs only to development and release construction. It is
not copied into the app and is not used on an end user's Mac.

### Focused verification

```sh
bash -n build.sh ffx.sh tools/test_*.sh
shellcheck -x build.sh ffx.sh
swiftly run swift test
./tools/test_all.sh
./tools/test_ring_buffer.sh
./tools/test_capabilities.sh
./tools/test_config_editor.sh
```

### Source controller

`ffx.sh` remains available for contributors who prefer a shell-controlled
source build:

| Command | Action |
|---|---|
| `./ffx.sh start` | Build when needed, start native capture, and open the persistent editor |
| `./ffx.sh stop` | Stop the graph and native capture |
| `./ffx.sh restart` | Stop, then start |
| `./ffx.sh reload` | Re-read `config.toml` through `SIGHUP` |
| `./ffx.sh levels` | Reveal the existing control window |
| `./ffx.sh eq-svg` | Export a timestamped composite EQ response |
| `./ffx.sh debug` | Print device, process, and recent-log diagnostics |

The default `System Audio` route does not ask `ffx.sh` to install or switch an
audio driver. Optional debug inventory and explicit legacy/custom routing may
use developer-side Homebrew utilities; none are part of the app path.

### Direct binary diagnostics

```sh
.build/release/audiofx --list-devices
.build/release/audiofx --list-formats "MacBook Pro Speakers"
.build/release/audiofx --list-params reverb
.build/release/audiofx --doctor
.build/release/audiofx --probe-system-audio
.build/release/audiofx --config config.toml --verbose
.build/release/audiofx --config config.toml --monitor
.build/release/audiofx --config config.toml --daemon
```

`SIGHUP` reloads configuration, `SIGUSR1` reveals the existing window, and
`SIGINT` or `SIGTERM` performs graceful teardown.

---

## 11. Repository map

```text
audiofx/
├── dist/
│   ├── Audio Effects.app/          # verified distributable app
│   └── Audio-Effects-1.0.0.dmg     # drag-install disk image
├── Sources/audiofx/
│   ├── SystemAudioTap.swift        # native tap, private input, idempotent registry
│   ├── AudioFXBundledApp.swift     # first-launch session, config seed, route planner
│   ├── AudioFXApplicationController.swift
│   │                               # persistent UI and graph transaction owner
│   ├── AudioPipeline.swift         # AVAudioEngine DSP and AUHAL output
│   ├── AudioPipelineReplacement.swift
│   │                               # snapshot/apply/rollback transaction
│   ├── DeviceManager.swift         # Core Audio discovery and exact format negotiation
│   ├── RealtimeAudioRingBuffer.swift
│   │                               # lock-free bridge, conversion, drift correction
│   ├── AudioFXEditor*.swift        # native editor shell, pages, model
│   ├── LevelsWindow.swift          # live meters and window lifecycle
│   └── Resources/AppIcon.png
├── Tests/audiofxTests/             # DSP, editor, routing, document, capability tests
├── tools/                          # focused shakedown and characterization tools
├── config.toml                     # portable neutral starter profile
├── config_README.md                # complete configuration reference
├── ffx.sh                          # optional contributor source controller
├── build.sh                        # fail-closed app + DMG release pipeline
└── Package.swift
```

---

## 12. Scope and non-goals

Audio Effects currently focuses on one high-integrity, system-wide stereo DSP
path. It does not yet provide:

- per-application volume mixing;
- a headphone-correction preset database;
- an iOS or Android remote;
- automatic updates;
- a notarized universal binary;
- a spatial-audio setup wizard.

Those are product features, not hidden prerequisites. Their absence does not
change the install contract described above.

---

## Credits and license

- Apple's public Core Audio tap, AVFAudio, AudioToolbox, AUHAL, and AppKit APIs
  provide the native platform boundary.
- EQ magnitude response uses the RBJ Audio EQ Cookbook biquad formulas.
- [eqMac](https://eqmac.app/) remains an important interaction benchmark,
  especially for people who prefer presets and per-app mixing.

Audio Effects is released under the [MIT License](LICENSE.md).
