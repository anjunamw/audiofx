# audiofx Configuration Reference

Complete reference for `config.toml` — the portable configuration document used
by both the audiofx DSP engine and its native control app.

DSP parameter and EQ edits made in the app are applied live. Structural edits
replace the graph; output-device/format edits are staged until **Apply**. Use
**Save** or **Save As** to persist the current draft. External file edits take
effect after `ffx reload` (or `SIGHUP`).

---

## `[device]` — Audio Routing

Defines the input capture device, output playback device, and audio format.

```toml
[device]
input = "System Audio"
output = "MacBook Pro Speakers"
# mic = "USB Microphone"
sample_rate = 48000.0
bit_depth = 32
buffer_size = 512
monitor_rate = 0.1
peak_hold_ms = 1500.0
```

| Key            | Type   | Default   | Description                                                        |
|----------------|--------|-----------|--------------------------------------------------------------------|
| `input`        | string | `"System Audio"` | Native capture mode owned by Audio Effects. An advanced user may instead provide an explicit physical input-device name |
| `output`       | string | required  | Name of the output audio device (must match macOS device name)     |
| `mic`          | string | none      | Optional. After a successful bundled-app start, the macOS default input pins to this device (case-insensitive contains match). An absent device leaves the input untouched. `ffx start` reads `FFX_MIC_DEVICE` instead |
| `sample_rate`  | float  | `48000.0` | Requested sample rate in Hz. Support is validated on both devices, then applied and read back |
| `bit_depth`    | int    | `32`      | Paired bit depth for both the HAL client and physical output stream: `16`, `24`, or `32`. The selected device may supply compatible signed-integer PCM or 32-bit Float PCM; the internal Audio Unit DSP graph remains planar Float32 |
| `buffer_size`  | int    | `512`     | Requested CoreAudio buffer in frames. Each device clamps it to its advertised range; the effective value is applied and read back |
| `monitor_rate` | float  | `0.1`     | Meter snapshot interval in seconds. The native window coalesces updates and never redraws faster than 30 FPS |
| `peak_hold_ms` | float  | `1500.0`  | How long the native levels window holds a peak value/marker before it decays at 20 dB/s. `0` disables holding |

Run `audiofx --list-devices` or `ffx debug` to see available device names and
their current sample rates. `audiofx --list-formats "DEVICE NAME"` performs a
read-only query of every exact runtime-client + physical-output pair audiofx can
use on one output device.

With the default `input = "System Audio"`, the app creates a private native Core
Audio process tap and aggregate input before graph preflight. It excludes its
own output from capture, suppresses the original unprocessed path while the tap
is being read, and leaves the macOS default output unchanged. Stop destroys the
private aggregate and tap. No audio driver, package manager, administrator
access, or external routing command is involved.

When `mic` is set and connected, the app pins the macOS default input to that
device after startup. This is independent of native system-audio capture.
Advanced configurations that replace `System Audio` with an explicit physical
or external loopback input retain the legacy device-routing behavior.

`bit_depth` is one exact output-route request, not a description of the DSP
graph. `audiofx` selects a compatible 16-, 24-, or 32-bit PCM format for both
its HAL output client and the device's physical output stream. This includes
32-bit Float devices such as Bluetooth speakers as well as signed-integer DACs,
and rejects the route if the pair cannot be established. It writes a settable
physical stream; a driver-managed stream must already expose the requested
depth, and is verified after the nominal-rate change. Audio Units continue to
process stereo, deinterleaved Float32 internally; conversion happens only at
the output bridge.

The **Audio I/O** page presents output format as one indivisible choice, for
example `2 ch · 24-bit Integer · 384.0 kHz` or
`2 ch · 32-bit Float · 44.1 kHz`. It lists only compatible rate/depth/encoding
pairs discovered from the selected device and supported by audiofx's output
bridge. Changing output device or format edits the document draft but does not
interrupt audio immediately. Press **Apply** to preflight the complete route,
snapshot the affected devices, replace the graph, install the exact compatible
AUHAL client format, apply the physical format when the driver allows it, and
verify CoreAudio readback.
If any step fails, audiofx restores the captured hardware state and starts a
fresh graph from the previous working configuration. The draft remains staged
so it can be corrected or discarded.

`buffer_size` is a request, not permission to invent a larger hardware quantum.
CoreAudio drivers publish their supported frame range; `audiofx` clamps the
request independently for input and output, writes it before starting either
AudioUnit, and verifies the readback. The levels window shows the effective HAL
value, flags any difference from the configured value, and exposes live FIFO
fill, underrun/overrun frames, and clock-drift correction. For example, a
device pair advertising a maximum of 4096 frames will clamp an 8192-frame
request to 4096. At 384 kHz that is a 10.67 ms hardware quantum.

DSP cost scales roughly with sample rate: 384 kHz processes eight times as many
samples as 48 kHz through every enabled AudioUnit and meter. Choose the rate your
source material and DAC actually need; lowering it reduces sustained per-sample
work even when buffer negotiation has already reduced callback overhead.

`monitor_rate` and `peak_hold_ms` apply immediately from the Audio I/O page and
do not require a hardware transaction. Meter work is enabled only while the
Levels page is selected and its window is visible and unobscured; presentation
is always capped at 30 FPS.

---

## `[preamp]` — Global Gain

Applied before all EQ and effects processing.

```toml
[preamp]
gain_db = -10.8
```

| Key       | Type  | Default | Description                                                   |
|-----------|-------|---------|---------------------------------------------------------------|
| `gain_db` | float | `0.0`   | Gain in decibels. Negative values attenuate, positive boost   |

Use negative values to create headroom before EQ boosts to prevent clipping.

---

## `[[eq.band]]` — Parametric EQ Bands

Each `[[eq.band]]` entry adds one band to the parametric equalizer. There is no limit on the number of bands.

```toml
[[eq.band]]
type = "parametric"
frequency = 40.0
gain_db = 18.0
bandwidth = 2.150
```

| Key         | Type   | Default       | Description                               |
|-------------|--------|---------------|-------------------------------------------|
| `type`      | string | `"parametric"`| Filter type (see table below)             |
| `frequency` | float  | `1000.0`      | Center/corner frequency in Hz             |
| `gain_db`   | float  | `0.0`         | Gain in decibels (for applicable types)   |
| `bandwidth` | float  | `1.0`         | Bandwidth in octaves (Q factor equivalent)|

### EQ Filter Types

| Type                    | Description                                                         |
|-------------------------|---------------------------------------------------------------------|
| `parametric`            | Standard bell/peak filter — boosts or cuts at the center frequency  |
| `low_shelf`             | Boosts or cuts all frequencies below the corner frequency           |
| `high_shelf`            | Boosts or cuts all frequencies above the corner frequency           |
| `low_pass`              | Passes frequencies below the cutoff, attenuates above              |
| `high_pass`             | Passes frequencies above the cutoff, attenuates below              |
| `band_pass`             | Passes a band of frequencies around the center, attenuates outside |
| `band_stop`             | Attenuates a band of frequencies around the center (notch filter)  |
| `resonant_low_shelf`    | Low shelf with resonance peak at the corner frequency              |
| `resonant_high_shelf`   | High shelf with resonance peak at the corner frequency             |
| `resonant_low_pass`     | Low pass with resonance peak at the cutoff frequency               |
| `resonant_high_pass`    | High pass with resonance peak at the cutoff frequency              |

### Editing EQ in the native app

The **Parametric EQ** page shows the preamp plus every `[[eq.band]]` as a
composite response curve. Select a numbered handle or table row, then edit the
filter type, frequency, gain, and bandwidth with precise controls. Drag a handle
horizontally/vertically for frequency/gain; hold Option while dragging
horizontally to change bandwidth. Bands can be added or removed without editing
TOML by hand.

Value changes update the existing Audio Unit live. Adding/removing a band or
changing graph structure requests a transactional graph replacement. Neither
operation writes the file implicitly: use **Save** or **Save As** when the draft
is ready. `ffx eq-svg` remains available for an opt-in, timestamped static
response artifact under `EQs/`.

---

## Effects

All effects live under the `[effects.<name>]` namespace. Each effect has an `enabled` boolean that controls whether it is inserted into the signal chain. Disabled effects are skipped entirely (zero CPU cost).

Processing order is controlled by the `[order]` section: integer keys are sorted ascending and each value names a chain entry — an `[effects.*]` table label, `"preamp"`, or `"eq"`. Entries missing from `[order]` are not inserted; when the section is absent entirely, a built-in fallback order is used.

```toml
[order]
0 = "auto_gain"
1 = "bass_mono"
2 = "multiband_compressor"
3 = "preamp"
7 = "eq"
9 = "peak_limiter"
```

Effects use Apple's built-in Audio Unit (AU) components plus the custom `audiofx` units (`bass_mono`, `auto_gain`). Parameter names in TOML map to AU parameter names via normalization (underscores and hyphens become spaces, case-insensitive). Run `audiofx --list-params <effect_name>` to see every available parameter with its min, max, and default value.

The parameter tables below are a snapshot of the Audio Units on the currently
installed macOS build. Apple can change ranges, defaults, units, or exposed
parameters between OS versions, and frequency ceilings can follow the Audio
Unit's current processing sample rate. The native editor and
`audiofx --list-params` inspect the installed Audio Units at runtime and are
authoritative when they differ from this reference.

Audio Unit booleans are stored as numeric `0`/`1` values inside an effect
table, and indexed choices use the integer value shown by the editor or this
reference. Fractional boolean, indexed, and sample-frame values are rejected
rather than silently rounded by the runtime.

The native sidebar exposes a human-readable page for every supported effect
type, including types that are currently disabled or absent from the chain, and
a separate page for every configured instance. Labels such as
`dynamics_processor` are presented as **Dynamics Processor** while stable TOML
identifiers remain unchanged. Controls are generated from the live Audio Unit
parameter tree, including writable state, range, unit, choices, and defaults;
this keeps new/portable parameters from depending on hard-coded screen layouts.
Effect parameter values apply live while that effect is enabled. Controls for
a disabled or not-yet-configured effect remain fully editable, but those values
are draft-only until the effect is enabled; preparing a preset therefore never
rebuilds or interrupts the running graph. Enabling/disabling an effect,
creating an instance, or changing chain structure uses a graph-replacement
transaction.

Values outside an AU parameter's range are clamped to that range and a warning is printed at startup (and to `.audiofx.log` in daemon mode). The **Levels** page displays AU-effective values — a clamped multiband threshold is marked with a warning on its band row.

Every effect page also carries a **Live signal** section so the effect's action is visible without switching to **Levels**: an IN/OUT meter strip (stage input and output RMS/peak with the stage's Δ, GR, or AG value) and a live pre/post spectrum of exactly that stage (input signal as a dim fill, output as the teal trace). Filter and single-band EQ pages overlay their computed RBJ response (±24 dB, dashed); the compressor and limiter pages (Multiband Compressor, Dynamics Processor, Peak Limiter) add a measured input/output transfer-curve plot with a live operating dot per band and per-band gain-reduction meters, while Auto Gain reports its applied gain on the meter strip. Multiband gain-reduction readings subtract the AU's measured static band-split insertion loss (see the multiband compressor section), so GR reflects actual compression rather than the unit's plumbing. Spectrum analysis runs only for the page being displayed, so hidden pages cost nothing.

### Multiple instances of one effect — the `type` key

A table label does not have to be an effect type. Give the table any label and set `type` to the effect to instantiate; the label is what `[order]` references and what the **Levels** and effect pages display. Two peak limiters:

```toml
[order]
5 = "peak_limiter"
9 = "peak_limiter_final"

[effects.peak_limiter]
enabled = true
pre-gain = -1.0

[effects.peak_limiter_final]
type = "peak_limiter"
enabled = true
attack_time = 0.000001
release_time = 0.005
```

---

### `[effects.high_pass]` — High Pass Filter

Removes low-frequency content below the cutoff. Useful for eliminating rumble, DC offset, and sub-bass noise.

AU component: `AUHighPass` (`hpas`)

```toml
[effects.high_pass]
enabled = true
cutoff_frequency = 10.0
resonance = 0.0
```

| Key                | Type  | Min    | Max      | Default  | Description                              |
|--------------------|-------|--------|----------|----------|------------------------------------------|
| `cutoff_frequency` | float | 10.0   | 22050.0  | 6900.0   | Cutoff frequency in Hz                   |
| `resonance`        | float | -20.0  | 40.0     | 0.0      | Resonance at the cutoff in dB            |

---

### `[effects.low_pass]` — Low Pass Filter

Removes high-frequency content above the cutoff. Useful for taming harshness or limiting bandwidth.

AU component: `AULowPass` (`lpas`)

```toml
[effects.low_pass]
enabled = true
cutoff_frequency = 20000.0
resonance = 0.0
```

| Key                | Type  | Min    | Max      | Default  | Description                              |
|--------------------|-------|--------|----------|----------|------------------------------------------|
| `cutoff_frequency` | float | 10.0   | 21829.5  | 6900.0   | Cutoff frequency in Hz                   |
| `resonance`        | float | -20.0  | 40.0     | 0.0      | Resonance at the cutoff in dB            |

---

### `[effects.multiband_compressor]` — Multiband Compressor

Splits the signal into four frequency bands at three crossover points and applies independent compression to each band. Each band has its own threshold, headroom, and EQ trim.

AU component: `AUMultibandCompressor` (`mcmp`)

```toml
[effects.multiband_compressor]
enabled = false
pre-gain = 0.0
post-gain = 0.0
attack_time = 0.1
release_time = 2.0
crossover_1 = 200.0
crossover_2 = 900.0
crossover_3 = 4000.0
threshold_1 = -30.0
headroom_1 = 30.0
eq_1 = 0.0
threshold_2 = -32.5
headroom_2 = 30.0
eq_2 = 0.0
threshold_3 = -40.0
headroom_3 = 30.0
eq_3 = 0.0
threshold_4 = -42.5
headroom_4 = 30.0
eq_4 = 0.0
```

| Key            | Type  | Min     | Max     | Default | Description                                     |
|----------------|-------|---------|---------|---------|-------------------------------------------------|
| `pre-gain`     | float | -40.0   | 40.0    | 0.0     | Gain applied before compression (dB)            |
| `post-gain`    | float | -40.0   | 40.0    | 0.0     | Gain applied after compression (dB)             |
| `attack_time`  | float | 0.001   | 0.2     | 0.02    | Attack time in seconds                          |
| `release_time` | float | 0.01    | 3.0     | 0.04    | Release time in seconds                         |
| `crossover_1`  | float | 20.0    | 22050.0 | 200.0   | Crossover frequency between bands 1 and 2 (Hz) |
| `crossover_2`  | float | 20.0    | 22050.0 | 900.0   | Crossover frequency between bands 2 and 3 (Hz) |
| `crossover_3`  | float | 20.0    | 22050.0 | 4000.0  | Crossover frequency between bands 3 and 4 (Hz) |
| `threshold_1`  | float | -100.0  | 0.0     | -30.0   | Compression threshold for band 1 (dB)           |
| `headroom_1`   | float | 0.1     | 40.0    | 30.0    | Headroom for band 1 (dB)                        |
| `eq_1`         | float | -20.0   | 20.0    | 0.0     | Output EQ trim for band 1 (dB)                  |
| `threshold_2`  | float | -100.0  | 0.0     | -32.5   | Compression threshold for band 2 (dB)           |
| `headroom_2`   | float | 0.1     | 40.0    | 30.0    | Headroom for band 2 (dB)                        |
| `eq_2`         | float | -20.0   | 20.0    | 0.0     | Output EQ trim for band 2 (dB)                  |
| `threshold_3`  | float | -100.0  | 0.0     | -40.0   | Compression threshold for band 3 (dB)           |
| `headroom_3`   | float | 0.1     | 40.0    | 30.0    | Headroom for band 3 (dB)                        |
| `eq_3`         | float | -20.0   | 20.0    | 0.0     | Output EQ trim for band 3 (dB)                  |
| `threshold_4`  | float | -100.0  | 0.0     | -42.5   | Compression threshold for band 4 (dB)           |
| `headroom_4`   | float | 0.1     | 40.0    | 30.0    | Headroom for band 4 (dB)                        |
| `eq_4`         | float | -20.0   | 20.0    | 0.0     | Output EQ trim for band 4 (dB)                  |

**Band layout:** Band 1 covers frequencies below `crossover_1`. Band 2 covers `crossover_1` to `crossover_2`. Band 3 covers `crossover_2` to `crossover_3`. Band 4 covers frequencies above `crossover_3`.

**Standard compressor translation.** Apple's per-band vocabulary maps onto the standard threshold/ratio/makeup vocabulary, and the Multiband Compressor page exposes both views (the standard controls write the native parameters):

| Standard control | Native parameter | Measured relationship |
|---|---|---|
| Threshold | `threshold_n` | Identical. Compression begins exactly at `threshold_n`; the gain-reduction curve depends only on the overshoot above it (curves measured at −40 dB and −20 dB thresholds are identical) |
| Ratio | `headroom_n` | `headroom_n` selects the above-threshold transfer curve. The UI's Ratio is the measured slope at a 10 dB overshoot: headroom 40 ≈ 1.05:1, 20 ≈ 1.19:1, 10 ≈ 1.63:1, 5 ≈ 2.96:1, 2.5 ≈ 8.1:1; at and below ≈ 1.3 dB of headroom the band limits at or beyond unity and the Ratio reads ∞:1 |
| Makeup gain | `eq_n` | Identical: post-compression band trim. A written −1.0 dB is remapped to −0.99 dB because of the sentinel defect below |

**Measured behavior (offline characterization of the real AU by `tools/mbc_characterize.swift` and the input-level sweep `tools/mbc_transfer_curve.swift`, steady sines, −60…0 dBFS, identical results at 48 kHz and 384 kHz):**

| Observation | Detail |
|---|---|
| Thresholds act above the threshold only | With signal below threshold, the applied gain is level-independent — no compression, no expansion, regardless of `headroom` |
| Threshold-invariant curve | Gain reduction is a function of overshoot only: sweeps at thresholds −40 dB and −20 dB produce identical GR-vs-overshoot curves for every headroom |
| Static band-split insertion loss | Even fully neutral (thresholds 0, headroom 40, EQ 0) the AU is not transparent: its band split/recombine imposes a level-invariant, frequency-dependent loss measured by `tools/mbc_insertion_loss.swift` — dips of ≈ −1.4 dB at `crossover_1`, ≈ −4.6 dB at `crossover_2`, ≈ −2.7 dB at `crossover_3` (identical at −30 and −15 dBFS; the curve tracks the configured crossover frequencies). Crossover phase rotation also reshapes waveforms, so output peaks can read higher than input peaks with no added energy. The per-band GR displays subtract the modeled per-band average of this loss (validated ≤ 0.3 dB against an independent crossover set), so a neutral compressor reads ≈ 0 dB GR; the physical loss remains visible in the IN/OUT levels |
| ≈ 26 dB maximum gain reduction | Gain reduction saturates at a measured ≈ 26.1 dB. Past the overshoot where the cap is reached the curve relaxes again (output slope temporarily exceeds 1:1), producing an S-shaped upper curve that the transfer-curve display draws faithfully |
| Over-unity limiting at small headroom | Below ≈ 1.3 dB of headroom the band's output at +10 dB overshoot is squeezed below the threshold itself — harder than a brickwall limiter |
| `eq_n = -1.0` DEFECT | Setting any band's EQ trim to exactly −1.0 dB silences that band (an internal Apple sentinel collision): measured −30 dB on band 1, −13.5 dB on band 2, −14 dB with an 18 dB/oct slope on band 4. Neighboring values (−0.9, −1.5, −3.0, +10) all behave correctly. audiofx guards every parameter write — startup and live edits — replacing −1.0 with −0.99 and warning |

---

### `[effects.true_multiband_compressor]` — True Multiband

audiofx's own four-band compressor, built because the measured Apple unit above does not behave like a textbook multiband compressor. Independent per-band Threshold / Ratio / Attack / Release / Makeup over 24 dB/oct Linkwitz-Riley crossovers whose bands sum magnitude-flat (each branch is phase-compensated with the allpass of the crossover it skipped), so ratio 1:1 is genuinely transparent — no insertion loss, no hidden knee, no gain-reduction cap. Per-band detector levels and applied gain reduction are published exactly by the unit itself, so the Levels band rows and the effect page's meters are readings, not estimates.

AU component: custom `audiofx` unit (`tmbc`)

```toml
[effects.true_multiband_compressor]
enabled = false
crossover_1 = 120.0
crossover_2 = 900.0
crossover_3 = 4000.0
threshold_1 = -24.0
ratio_1 = 2.0
attack_1 = 0.02
release_1 = 0.2
makeup_1 = 0.0
threshold_2 = -24.0
ratio_2 = 2.0
attack_2 = 0.01
release_2 = 0.12
makeup_2 = 0.0
threshold_3 = -24.0
ratio_3 = 2.0
attack_3 = 0.005
release_3 = 0.08
makeup_3 = 0.0
threshold_4 = -24.0
ratio_4 = 2.0
attack_4 = 0.002
release_4 = 0.06
makeup_4 = 0.0
knee = 6.0
output_gain = 0.0
```

| Key            | Type  | Min     | Max     | Default | Description                                          |
|----------------|-------|---------|---------|---------|------------------------------------------------------|
| `crossover_1`  | float | 20.0    | 2000.0  | 120.0   | Crossover between bands 1 and 2 (Hz)                 |
| `crossover_2`  | float | 100.0   | 8000.0  | 900.0   | Crossover between bands 2 and 3 (Hz)                 |
| `crossover_3`  | float | 1000.0  | 18000.0 | 4000.0  | Crossover between bands 3 and 4 (Hz)                 |
| `threshold_n`  | float | -100.0  | 0.0     | -24.0   | Band n level where compression begins (dB)           |
| `ratio_n`      | float | 1.0     | 30.0    | 2.0     | Band n compression ratio (`:1`); 1.0 is transparent  |
| `attack_n`     | float | 0.0005  | 0.5     | per band| Band n attack time in seconds (faster for high bands)|
| `release_n`    | float | 0.02    | 2.0     | per band| Band n release time in seconds                       |
| `makeup_n`     | float | -24.0   | 24.0    | 0.0     | Band n post-compression makeup gain (dB)             |
| `knee`         | float | 0.0     | 24.0    | 6.0     | Soft-knee width shared by all bands (dB)             |
| `output_gain`  | float | -24.0   | 24.0    | 0.0     | Final output trim (dB)                               |

**Verified behavior (offline render tests in `Tests/audiofxTests/TrueMultibandCompressorTests.swift`, run by `tools/test_all.sh`):** ratio 1:1 is transparent within 0.15 dB from 50 Hz to 15 kHz at every level; a 4:1 band tracks the standard gain law (10 dB overshoot → 7.5 dB reduction) within 0.8 dB; signal below threshold is untouched; makeup and output gain apply exactly; the published per-band meters match the rendered audio. Parameter edits apply live without a graph rebuild.

---

### `[effects.dynamics_processor]` — Dynamics Processor

A combined compressor and expander. Compresses signals above the compression threshold and expands (gates) signals below the expansion threshold.

AU component: `AUDynamicsProcessor` (`dcmp`)

```toml
[effects.dynamics_processor]
enabled = false
compression_threshold = -35.0
headroom = 30.0
expansion_ratio = 1.0
expansion_threshold = -100.0
attack_time = 0.001
release_time = 3.0
master_gain = 6.0
```

| Key                       | Type  | Min     | Max    | Default | Description                                      |
|---------------------------|-------|---------|--------|---------|--------------------------------------------------|
| `compression_threshold`   | float | -100.0  | 20.0   | -35.0   | Level above which compression engages (dB)       |
| `headroom`                | float | 0.1     | 40.0   | 30.0    | Dynamic range above threshold before limiting (dB)|
| `expansion_ratio`         | float | 1.0     | 50.0   | 1.0     | Expansion ratio below the threshold (`:1`)       |
| `expansion_threshold`     | float | -120.0  | 0.0    | -100.0  | Level below which expansion/gating engages (dB)  |
| `attack_time`             | float | 0.001   | 0.3    | 0.03    | Attack time in seconds                           |
| `release_time`            | float | 0.01    | 3.0    | 0.03    | Release time in seconds                          |
| `master_gain`             | float | -40.0   | 40.0   | 0.0     | Output gain in dB                                |

**expansion_ratio = 1.0** disables the expander/gate. Values above 1.0 progressively reduce signal below the expansion threshold.

**Standard compressor translation.** The Dynamics Processor page exposes standard Threshold / Ratio / Makeup controls that write `compression_threshold`, `headroom`, and `master_gain`. The measured input-level sweep (`tools/mbc_transfer_curve.swift`) shows the same model as the multiband compressor with a cleaner curve: compression begins exactly at `compression_threshold` (the curve depends on overshoot only), below-threshold gain is exactly 0 dB, and `headroom` is the ratio control — output rises `headroom` dB above the threshold before limiting, so at a 10 dB overshoot headroom 40 ≈ 1.05:1, 10 ≈ 1.54:1, 5 ≈ 2.41:1, 1 ≈ 9:1, 0.1 ≈ 40:1. Unlike the multiband unit, gain reduction does not cap: the curve keeps limiting cleanly through the full measured range.

---

### `[effects.reverb]` — Matrix Reverb

Apple's AUMatrixReverb — a dual-tank (small + large) algorithmic reverb with modulation, density controls, and a built-in filter.

AU component: `AUMatrixReverb` (`mrev`)

```toml
[effects.reverb]
enabled = false
dry_wet_mix = 5.0
small_large_mix = 35.0
pre-delay = 0.0149
modulation_rate = 1.2304
modulation_depth = 0.4
small_size = 0.0147
small_density = 0.655
small_hifreq_absorption = 0.75
small_delay_range = 0.3956
large_size = 0.0614
large_delay = 0.001
large_density = 0.68
large_delay_range = 0.585
large_hifreq_absorption = 0.6405
filter_frequency = 800.0
filter_bandwidth = 3.0
filter_gain = 0.0
```

| Key                         | Type  | Min   | Max    | Default | Description                                        |
|-----------------------------|-------|-------|--------|---------|----------------------------------------------------|
| `dry_wet_mix`               | float | 0.0   | 100.0  | 100.0   | Percentage of wet (reverb) signal. 0 = fully dry   |
| `small_large_mix`           | float | 0.0   | 100.0  | 35.0    | Balance between small and large reverb tanks (%)   |
| `pre-delay`                 | float | 0.001 | 0.03   | 0.0149  | Delay before reverb onset in seconds               |
| `modulation_rate`           | float | 0.001 | 2.0    | 1.2304  | Rate of pitch modulation within the reverb (Hz)    |
| `modulation_depth`          | float | 0.0   | 1.0    | 0.4     | Depth of pitch modulation (0 = none, 1 = maximum)  |
| `small_size`                | float | 0.0001| 0.05   | 0.0147  | Delay time of the small reverb tank in seconds     |
| `small_density`             | float | 0.0   | 1.0    | 0.655   | Diffusion density in the small tank                |
| `small_hifreq_absorption`   | float | 0.1   | 1.0    | 0.75    | High frequency damping in the small tank (0-1)     |
| `small_delay_range`         | float | 0.0   | 1.0    | 0.3956  | Range of delay time variation in the small tank    |
| `large_size`                | float | 0.005 | 0.15   | 0.0614  | Delay time of the large reverb tank in seconds     |
| `large_delay`               | float | 0.001 | 0.1    | 0.001   | Additional delay injected into the large tank (s)  |
| `large_density`             | float | 0.0   | 1.0    | 0.68    | Diffusion density in the large tank                |
| `large_delay_range`         | float | 0.0   | 1.0    | 0.585   | Range of delay time variation in the large tank    |
| `large_hifreq_absorption`   | float | 0.1   | 1.0    | 0.6405  | High frequency damping in the large tank (0-1)     |
| `filter_frequency`          | float | 10.0  | 22050.0| 800.0   | Center frequency of the reverb output filter (Hz)  |
| `filter_bandwidth`          | float | 0.05  | 4.0    | 3.0     | Bandwidth of the reverb output filter in octaves   |
| `filter_gain`               | float | -18.0 | 18.0   | 0.0     | Gain of the reverb output filter (dB)              |

---

### `[effects.peak_limiter]` — Peak Limiter

A brickwall limiter that prevents the signal from exceeding 0 dBFS. Place this last in the chain (it is processed after other effects) to catch any peaks from EQ boosts or compression makeup gain.

AU component: `AUPeakLimiter` (`lmtr`)

```toml
[effects.peak_limiter]
enabled = true
attack_time = 0.002
release_time = 0.005
pre-gain = 0.0
```

| Key            | Type  | Min     | Max    | Default | Description                                |
|----------------|-------|---------|--------|---------|--------------------------------------------|
| `attack_time`  | float | 0.0005  | 0.03   | 0.002   | Attack time in seconds                     |
| `release_time` | float | 0.001   | 0.04   | 0.005   | Release time in seconds                    |
| `pre-gain`     | float | -40.0   | 40.0   | 0.0     | Gain applied before limiting (dB)          |

**Standard translation.** The ceiling is fixed at 0 dBFS and the ratio is brick-wall (∞:1). `pre-gain` is the drive into the limiter, so the effective standard threshold is −`pre-gain`; `attack_time` and `release_time` already match the standard vocabulary. The Peak Limiter page states this and draws the clamp line on its transfer-curve display.

---

### `[effects.auto_gain]` — Auto Gain (AGC)

Transparent volume normalizer: slowly rides gain up toward a loudness target (capped at `max_gain_db`) and quickly — but smoothly — backs the boost off when louder program material arrives. Three detectors: a ~3 s loudness ride governs how gain rises, a ~0.3 s detector only ever pushes gain down (a louder track collapses the boost within about half a second), and an instant peak guard keeps boosted peaks under `guard_ceiling_db`. Gain freezes during silence below `gate_db` so pauses never pump the level up. Place it last in `[order]` (after the peak limiter) as transparent makeup gain: its peak guard then acts as the true output ceiling, restoring loudness lost to pre-EQ headroom without ever driving the output into 0 dBFS.

AU component: custom `audiofx` unit (`agcn`)

```toml
[effects.auto_gain]
enabled = true
target_db = -16.0
max_gain_db = 8.0
gate_db = -55.0
up_db_per_s = 1.5
down_db_per_s = 60.0
guard_ceiling_db = -2.0
```

| Key                | Type  | Min   | Max   | Default | Description                                            |
|--------------------|-------|-------|-------|---------|--------------------------------------------------------|
| `target_db`        | float | -40.0 | 0.0   | -16.0   | Loudness target the gain rides toward (RMS dB)         |
| `max_gain_db`      | float | 0.0   | 24.0  | 8.0     | Hard cap on applied boost                              |
| `gate_db`          | float | -80.0 | -20.0 | -55.0   | Below this loudness the gain freezes (silence gate)    |
| `up_db_per_s`      | float | 0.1   | 12.0  | 1.5     | Maximum upward gain slew rate (dB/s)                   |
| `down_db_per_s`    | float | 6.0   | 200.0 | 60.0    | Maximum downward gain slew rate (dB/s)                 |
| `guard_ceiling_db` | float | -20.0 | 0.0   | -2.0    | Boosted peaks are kept at or below this level          |

The live applied gain is visible on the **Levels** page as the `AG` value on the
**Auto Gain** row.

---

### `[effects.band_pass_filter]` — Band Pass Filter

Passes a band of frequencies around the center frequency and attenuates everything outside that band.

AU component: `AUBandPassFilter` (`bpas`)

```toml
[effects.band_pass_filter]
enabled = false
center_frequency = 5000.0
bandwidth = 600.0
```

| Key                 | Type  | Min   | Max      | Default  | Description                          |
|---------------------|-------|-------|----------|----------|--------------------------------------|
| `center_frequency`  | float | 20.0  | 22050.0  | 5000.0   | Center frequency of the passband (Hz)|
| `bandwidth`         | float | 100.0 | 12000.0  | 600.0    | Passband width in cents              |

---

### `[effects.high_shelf_filter]` — High Shelf Filter

Boosts or cuts all frequencies above the cutoff frequency.

AU component: `AUHighShelfFilter` (`hshf`)

```toml
[effects.high_shelf_filter]
enabled = false
cutoff_frequency = 10000.0
gain = 0.0
```

| Key                | Type  | Min     | Max      | Default  | Description                          |
|--------------------|-------|---------|----------|----------|--------------------------------------|
| `cutoff_frequency` | float | 10000.0 | 22050.0  | 10000.0  | Shelf corner frequency in Hz         |
| `gain`             | float | -40.0   | 40.0     | 0.0      | Gain above the cutoff in dB          |

---

### `[effects.low_shelf_filter]` — Low Shelf Filter

Boosts or cuts all frequencies below the cutoff frequency.

AU component: `AULowShelfFilter` (`lshf`)

```toml
[effects.low_shelf_filter]
enabled = false
cutoff_frequency = 80.0
gain = 0.0
```

| Key                | Type  | Min   | Max     | Default | Description                          |
|--------------------|-------|-------|---------|---------|--------------------------------------|
| `cutoff_frequency` | float | 10.0  | 200.0   | 80.0    | Shelf corner frequency in Hz         |
| `gain`             | float | -40.0 | 40.0    | 0.0     | Gain below the cutoff in dB          |

---

### `[effects.bass_mono]` — Bass Mono

Centers bass below a configurable crossover while leaving higher-frequency
stereo content unchanged.

AU component: custom `audiofx` unit (`bmno`)

```toml
[effects.bass_mono]
enabled = true
cutoff_frequency = 120.0
```

| Key                | Type  | Min  | Max   | Default | Description                    |
|--------------------|-------|------|-------|---------|--------------------------------|
| `cutoff_frequency` | float | 20.0 | 500.0 | 120.0   | Mono crossover frequency (Hz)  |

---

### `[effects.parametric_eq]` — Parametric EQ (Single Band)

A standalone single-band parametric EQ effect. Useful for a surgical cut or boost independent of the main `[[eq.band]]` section.

AU component: `AUParametricEQ` (`pmeq`)

```toml
[effects.parametric_eq]
enabled = false
center_frequency = 2000.0
q = 10.0
gain = 0.0
```

| Key                | Type  | Min   | Max      | Default | Description                          |
|--------------------|-------|-------|----------|---------|--------------------------------------|
| `center_frequency` | float | 20.0  | 21829.5  | 2000.0  | Center frequency in Hz               |
| `q`                | float | 1.0   | 20.0     | 10.0    | Q factor (bandwidth)                 |
| `gain`             | float | -20.0 | 20.0     | 0.0     | Gain at the center frequency in dB   |

---

### `[effects.nband_eq]` — N-Band EQ

An eight-filter equalizer. Each band exposes a numbered bypass, filter type,
frequency, gain, and bandwidth parameter.

AU component: `AUNBandEQ` (`nbeq`)

```toml
[effects.nband_eq]
enabled = false
```

| Key pattern       | Type    | Min   | Max     | Default | Description                                      |
|-------------------|---------|-------|---------|---------|--------------------------------------------------|
| `global_gain`     | float   | -96.0 | 24.0    | 0.0     | Output gain shared by all filters (dB)           |
| `bypass_1`…`_8`  | boolean | 0     | 1       | 1       | Per-filter bypass                                |
| `type_1`…`_8`    | choice  | 0     | 10      | 0       | Filter type listed below                         |
| `frequency_1`…`_8` | float | 10.0  | 21609.0 | varies  | Per-filter center/corner frequency (Hz)          |
| `gain_1`…`_8`    | float   | -96.0 | 24.0    | 0.0     | Per-filter gain (dB)                             |
| `bandwidth_1`…`_8` | float | 0.05  | 5.0     | 0.5     | Per-filter bandwidth (octaves)                   |

Filter-type values are `0` Parametric, `1` Butterworth Low Pass, `2`
Butterworth High Pass, `3` Resonant Low Pass, `4` Resonant High Pass, `5`
Band Pass, `6` Band Stop, `7` Low Shelf, `8` High Shelf, `9` Resonant Low
Shelf, and `10` Resonant High Shelf. The eight factory frequency defaults are
40.0, 57.7993, 83.5190, 120.6835, 174.3856, 251.9842, 364.1129, and 526.1368
Hz. Numbered suffixes are part of the stable TOML keys because the Audio Unit
publishes the same display names eight times.

---

### `[effects.graphic_eq]` — Graphic EQ

A 10-band or 31-band graphic equalizer with fixed frequency bands.

AU component: `AUGraphicEQ` (`greq`)

```toml
[effects.graphic_eq]
enabled = false
```

| Key               | Type   | Min   | Max  | Default | Description                          |
|-------------------|--------|-------|------|---------|--------------------------------------|
| `number_of_bands` | choice | 0     | 1    | 1       | `0` selects 10 bands; `1` selects 31 |
| `<frequency>_hz`  | float  | -20.0 | 20.0 | 0.0     | Gain for one fixed band (dB)         |

The installed unit publishes fixed bands at 20, 25, 31.5, 40, 50, 63, 80,
100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000,
2500, 3150, 4000, 5000, 6300, 8000, 10000, 12000, 16000, and 20000 Hz. Decimal
points normalize to underscores in stable TOML keys, for example `31_5_hz`.

---

### `[effects.filter]` — Five-Band Filter

A multi-filter unit combining 5 different filters (low, 3 mids, high). Useful for complex filtering independent of the main EQ section.

AU component: `AUFilter` (`filt`)

```toml
[effects.filter]
enabled = false
low_filter_type = 0
low_frequency = 100.0
low_gain = 0.0
center_freq_1 = 625.0
center_gain_1 = 0.0
bandwidth_1 = 2.0
center_freq_2 = 2500.0
center_gain_2 = 0.0
bandwidth_2 = 2.0
center_freq_3 = 5000.0
center_gain_3 = 0.0
bandwidth_3 = 2.0
high_filter_type = 0
high_frequency = 10000.0
high_gain = 0.0
```

| Key                | Type   | Min   | Max     | Default | Description                                      |
|--------------------|--------|-------|---------|---------|--------------------------------------------------|
| `low_filter_type`  | choice | 0     | 1       | 0       | `0` Low Shelf; `1` High Pass                     |
| `low_frequency`    | float  | 10.0  | 21829.5 | 100.0   | Low-section corner frequency (Hz)                |
| `low_gain`         | float  | -18.0 | 18.0    | 0.0     | Low-section gain (dB)                            |
| `center_freq_1`    | float  | 10.0  | 21829.5 | 625.0   | First center-band frequency (Hz)                 |
| `center_gain_1`    | float  | -18.0 | 18.0    | 0.0     | First center-band gain (dB)                      |
| `bandwidth_1`      | float  | 0.05  | 3.0     | 2.0     | First center-band width (octaves)                |
| `center_freq_2`    | float  | 10.0  | 21829.5 | 2500.0  | Second center-band frequency (Hz)                |
| `center_gain_2`    | float  | -18.0 | 18.0    | 0.0     | Second center-band gain (dB)                     |
| `bandwidth_2`      | float  | 0.05  | 3.0     | 2.0     | Second center-band width (octaves)               |
| `center_freq_3`    | float  | 10.0  | 21829.5 | 5000.0  | Third center-band frequency (Hz)                 |
| `center_gain_3`    | float  | -18.0 | 18.0    | 0.0     | Third center-band gain (dB)                      |
| `bandwidth_3`      | float  | 0.05  | 3.0     | 2.0     | Third center-band width (octaves)                |
| `high_filter_type` | choice | 0     | 1       | 0       | `0` High Shelf; `1` Low Pass                     |
| `high_frequency`   | float  | 10.0  | 21829.5 | 10000.0 | High-section corner frequency (Hz)               |
| `high_gain`        | float  | -18.0 | 18.0    | 0.0     | High-section gain (dB)                           |

---

### `[effects.delay]` — Delay

A time-based delay effect with feedback and mix controls.

AU component: `AUDelay` (`dely`)

```toml
[effects.delay]
enabled = false
dry_wet_mix = 50.0
delay_time = 1.0
feedback = 50.0
lowpass_cutoff_frequency = 15000.0
```

| Key                        | Type  | Min   | Max      | Default | Description                              |
|----------------------------|-------|-------|----------|---------|------------------------------------------|
| `dry_wet_mix`              | float | 0.0   | 100.0    | 50.0    | Equal-power dry/wet blend (%)            |
| `delay_time`               | float | 0.0001| 2.0      | 1.0     | Delay time in seconds                    |
| `feedback`                 | float | -99.9 | 99.9     | 50.0    | Feedback amount; negative inverts phase (%) |
| `lowpass_cutoff_frequency` | float | 10.0  | 22050.0  | 15000.0 | Low-pass cutoff on the delayed signal (Hz) |

Legacy aliases `wet_dry_mix` and `lopass_cutoff` remain accepted when loading
existing documents; newly created controls use the canonical keys above.

---

### `[effects.sample_delay]` — Sample Delay

A delay measured in individual samples rather than time. Useful for precise phase alignment between channels or tracks.

AU component: `AUSampleDelay` (`sdly`)

```toml
[effects.sample_delay]
enabled = false
in_to_out_delay = 0
```

| Key               | Type    | Min | Max  | Default | Description                      |
|-------------------|---------|-----|------|---------|----------------------------------|
| `in_to_out_delay` | integer | 0   | 4410 | 0       | Number of sample frames to delay |

The legacy `delay_frames` alias remains accepted.

---

### `[effects.pitch]` — Pitch Shift

Changes the pitch of audio without changing its speed.

AU component: `AUPitch` (`tmpt`)

```toml
[effects.pitch]
enabled = false
```

| Key                    | Type    | Min     | Max     | Default | Unit / choices                     |
|------------------------|---------|---------|---------|---------|------------------------------------|
| `pitch`                | float   | -2400.0 | 2400.0  | 0.0     | cents                              |
| `effect_blend`         | float   | 0.0     | 100.0   | 100.0   | equal-power blend (%)              |
| `smoothness`           | float   | 0.0     | 100.0   | 50.0    | percent                            |
| `tightness`            | float   | 0.0     | 100.0   | 50.0    | percent                            |
| `analysis_size`        | float   | 20.0    | 120.0   | 60.0    | milliseconds                       |
| `analysis_window`      | float   | 2.0     | 20.0    | 4.0     | unitless                           |
| `resynth_window`       | choice  | 0       | 7       | 2       | Linear 1–4, then Equal Power 1–4   |
| `overlap`              | choice  | 0       | 10      | 2       | labels 4, 6, 8, …, 24              |
| `transient_follow`     | float   | 0.0     | 1.0     | 0.0     | unitless                           |
| `trigger_threshold_1`  | float   | 1.0     | 4.0     | 1.75    | unitless                           |
| `trigger_threshold_2`  | float   | 1.0     | 4.0     | 1.15    | unitless                           |
| `weak_threshold`       | float   | 0.0     | 1.0     | 0.75    | unitless                           |
| `reset_power`          | float   | 0.1     | 8.0     | 1.5     | unitless                           |
| `reset_scale`          | float   | 0.25    | 4.0     | 1.0     | unitless                           |
| `hard_reset_amount`    | float   | 0.0     | 100.0   | 50.0    | percent                            |
| `hard_reset_threshold` | float   | 0.0001  | 1.0     | 0.1     | ratio                              |
| `locking_threshold`    | float   | 1.0     | 500.0   | 5.0     | unitless                           |
| `high_freq_enhance`    | float   | 0.001   | 40.0    | 4.0     | unitless                           |
| `quiet_enhance`        | float   | 0.001   | 40.0    | 10.0    | unitless                           |
| `loud_aggr_k`          | float   | 0.001   | 500.0   | 10.0    | unitless                           |
| `selection_freq`       | float   | 10.0    | 22050.0 | 10.0*   | Hz                                 |
| `peak_locking`         | boolean | 0       | 1       | 1       | off/on                             |
| `peak_transients`      | boolean | 0       | 1       | 1       | off/on                             |
| `full_frequency`       | boolean | 0       | 1       | 1       | off/on                             |

`selection_freq` is marked with `*` because this Audio Unit reports a fresh
instance value of 0 Hz despite advertising a 10 Hz minimum. The catalog safely
uses 10 Hz as its reset/default value.

---

### `[effects.reverb2]` — Reverb 2

An alternative reverb algorithm to the Matrix Reverb, with different spatial characteristics.

AU component: `AUReverb2` (`rvb2`)

```toml
[effects.reverb2]
enabled = false
```

| Key                    | Type  | Min    | Max    | Default | Description                         |
|------------------------|-------|--------|--------|---------|-------------------------------------|
| `dry_wet_mix`          | float | 0.0    | 100.0  | 0.5     | Wet signal mix (%)                  |
| `gain`                 | float | -20.0  | 20.0   | 1.0     | Output gain (dB)                    |
| `min_delay_time`       | float | 0.0001 | 1.0    | 0.008   | Minimum reflection delay (seconds)  |
| `max_delay_time`       | float | 0.0001 | 1.0    | 0.05    | Maximum reflection delay (seconds)  |
| `low_freq_decay_time`  | float | 0.001  | 20.0   | 1.0     | Low-frequency decay time (seconds)  |
| `high_freq_decay_time` | float | 0.001  | 20.0   | 0.5     | High-frequency decay time (seconds) |
| `randomize_reflections`| float | 1.0    | 1000.0 | 1.0     | Reflection randomization amount     |

---

### `[effects.sound_isolation]` — Sound Isolation

Apple's voice isolation audio unit. Isolates voice from background noise. Requires macOS 13.0+.

AU component: `AUSoundIsolation` (`vois`)

```toml
[effects.sound_isolation]
enabled = false
```

| Key                | Type   | Min    | Max   | Default | Description                                      |
|--------------------|--------|--------|-------|---------|--------------------------------------------------|
| `wet_dry_mix`      | float  | -100.0 | 100.0 | 100.0   | Isolation/original blend (%)                     |
| `sound_to_isolate` | choice | 0      | 1     | 1       | `0` High Quality Voice; `1` Voice                |

---

## Signal Chain

The processing order from input to output follows the `[order]` section. With the shipped configuration:

```
Input Device → Bass Mono → Multiband Compressor → Preamp
→ EQ (all bands) → Peak Limiter → Auto Gain → Output Device
```

Only enabled effects listed in `[order]` are inserted. Disabled effects are skipped with zero overhead. Keep the peak limiter after the EQ to catch peaks from boosts, and keep the preamp cut at least as large as the biggest EQ boost's overshoot so the limiter never rides at 0 dBFS; Auto Gain last restores the loudness with its guard ceiling as the output cap.

The **Processing Order** page shows these stable stage identifiers with
human-readable labels and enabled/disabled state. Select a row and move it up or
down, or reset the draft to the complete available-stage order. Order changes
are structural and therefore use the same preflight/replacement/rollback path as
effect enablement and EQ band-count changes.

---

## Discovering Parameters

To see every parameter available for a given effect (including undocumented ones), run:

```bash
audiofx --list-params <effect_name>
```

Valid effect names: `high_pass`, `low_pass`, `band_pass_filter`,
`high_shelf_filter`, `low_shelf_filter`, `parametric_eq`, `nband_eq`,
`graphic_eq`, `filter`, `multiband_compressor`, `dynamics_processor`,
`delay`, `sample_delay`, `pitch`, `reverb`, `reverb2`, `sound_isolation`,
`bass_mono`, `peak_limiter`, `auto_gain`

This prints the full AU parameter tree with min, max, default, and the TOML key name to use.

---

## Native control app and document lifecycle

`ffx start` starts the DSP as a background service **with** the native control
window. The controller command returns, but the window and DSP process remain
alive. Running `ffx start` again activates the existing window instead of
starting another engine. `ffx levels` is retained as a compatibility alias for
that same behavior.

The app uses a screen-clamped outer window and scrollable sidebar/pages, so a
large multiband or N-band parameter set does not require manually resizing the
window. Its pages are:

- **Levels** — per-stage RMS, peak, delta/AG/gain reduction, multiband detail,
  output clips, peak hold, FIFO/clock health, and uptime.
- **Audio I/O** — output device, one paired channel/depth/rate format, hardware
  buffer request, meter interval, and peak hold.
- **Parametric EQ** — interactive composite response, band table, and precise
  preamp/filter controls.
- **Effect pages** — every supported type and configured instance, including
  disabled effects, using runtime Audio Unit metadata.
- **Processing Order** — the exact `[order]` chain.

**Open** loads another TOML document and applies its DSP settings; hardware
route differences remain staged until **Apply**. **Save** updates the active
document, while **Save As** writes a new document and makes it the subsequent
save target. Saving preserves comments, unknown sections/keys, inline comments,
blank lines, newline style, and file permissions where possible. Every rendered
document is parsed and compared to the in-memory configuration before it is
written. Save also refuses to overwrite a file changed by another editor since
it was opened.

Live editing and applying audio never saves implicitly. If the window is closed,
the Stop button is pressed, or Cmd-Q is used with an unsaved draft, audiofx asks
whether to save, stop without saving, or cancel. A completed stop tears down the
HAL/engine path and restores macOS output directly to the configured physical
device. `ffx stop` and graceful `SIGINT`/`SIGTERM` shutdown use the same direct-
output restoration path.

## Hot reload and static EQ export

Edit `config.toml` while the service is running, then apply changes:

```bash
ffx reload
```

This sends `SIGHUP` to the running process. In control-app mode, audiofx parses
and validates the file before committing the requested graph/route replacement.
Hardware state is captured before teardown; if applying the new configuration
fails, it is restored and a fresh pipeline is started from the previous working
configuration. Parse or preflight failures leave the current pipeline untouched.

To export (rather than live-edit) the configured composite EQ response:

```bash
ffx eq-svg
```

This writes a timestamped SVG under `EQs/`. It is opt-in; `start`, `levels`, and
`reload` do not generate SVG files automatically.
