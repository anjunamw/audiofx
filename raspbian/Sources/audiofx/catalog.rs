use crate::basic_effects::apple_parameter;
use crate::config::Effect;
use serde::Serialize;

#[derive(Clone, Debug, Serialize)]
pub struct Parameter {
    pub key: String,
    pub minimum: f64,
    pub maximum: f64,
    pub default: f64,
    pub unit: String,
    pub discrete: bool,
}

impl Parameter {
    pub fn constrain(&self, value: f64) -> f64 {
        let bounded = value.clamp(self.minimum, self.maximum);
        if self.discrete {
            bounded.round()
        } else {
            bounded
        }
    }
}

type Definition<'a> = (&'a str, f64, f64, f64, &'a str);

pub fn parameters(kind: &str) -> Vec<Parameter> {
    let mut definitions: Vec<Definition<'_>> = match kind {
        "auto_gain" => vec![
            ("target_db", -40.0, 0.0, -16.0, "dB"),
            ("mean_db", -40.0, 0.0, -16.0, "dB"),
            ("maximum_db", -40.0, 0.0, -2.0, "dB"),
            ("max_gain_db", 0.0, 24.0, 8.0, "dB"),
            ("min_gain_db", -60.0, 0.0, -24.0, "dB"),
            ("gate_db", -80.0, 0.0, -55.0, "dB"),
            ("speed", 0.0001, 40.0, 1.0, ""),
            ("averaging_time", 0.02, 10.0, 3.0, "s"),
        ],
        "stereo_width" => vec![
            ("width_percent", 0.0, 200.0, 125.0, "%"),
            ("enhancement_low_hz", 20.0, 5000.0, 120.0, "Hz"),
            ("enhancement_high_hz", 200.0, 40000.0, 20000.0, "Hz"),
            ("speed", 0.01, 40.0, 0.2, ""),
            ("output_db", -12.0, 12.0, -1.5, "dB"),
        ],
        "bass_mono" => vec![("cutoff_frequency", 20.0, 500.0, 120.0, "Hz")],
        "tube_warmth" => vec![
            ("drive_db", -12.0, 18.0, 2.0, "dB"),
            ("warmth_percent", 0.0, 100.0, 40.0, "%"),
            ("air_cutoff_hz", 3000.0, 20000.0, 12000.0, "Hz"),
            ("air_smoothing_percent", 0.0, 100.0, 20.0, "%"),
            ("mix_percent", 0.0, 100.0, 100.0, "%"),
            ("output_db", -12.0, 12.0, 0.0, "dB"),
        ],
        "true_multiband_compressor" => vec![
            ("band_count", 1.0, 8.0, 4.0, "integer"),
            ("knee", 0.0, 24.0, 6.0, "dB"),
            ("output_gain", -24.0, 24.0, 0.0, "dB"),
            ("speed", 0.01, 40.0, 1.0, ""),
            ("punch", 0.01, 40.0, 1.0, ""),
            ("band_1_mono", 0.0, 1.0, 1.0, "boolean"),
        ],
        "high_pass" | "low_pass" => vec![
            ("cutoff_frequency", 10.0, 22050.0, 6900.0, "Hz"),
            ("resonance", -20.0, 40.0, 0.0, "dB"),
        ],
        "band_pass_filter" => vec![
            ("center_frequency", 20.0, 22050.0, 5000.0, "Hz"),
            ("bandwidth", 100.0, 12000.0, 600.0, "cents"),
        ],
        "high_shelf_filter" => vec![
            ("cutoff_frequency", 10000.0, 22050.0, 10000.0, "Hz"),
            ("gain", -40.0, 40.0, 0.0, "dB"),
        ],
        "low_shelf_filter" => vec![
            ("cutoff_frequency", 10.0, 200.0, 80.0, "Hz"),
            ("gain", -40.0, 40.0, 0.0, "dB"),
        ],
        "parametric_eq" => vec![
            ("center_frequency", 20.0, 22050.0, 2000.0, "Hz"),
            ("q", 1.0, 20.0, 10.0, ""),
            ("gain", -20.0, 20.0, 0.0, "dB"),
        ],
        "nband_eq" => vec![("global_gain", -96.0, 24.0, 0.0, "dB")],
        "graphic_eq" => vec![("number_of_bands", 0.0, 1.0, 1.0, "integer")],
        "filter" => vec![
            ("low_filter_type", 0.0, 1.0, 0.0, "integer"),
            ("low_frequency", 10.0, 22050.0, 100.0, "Hz"),
            ("low_gain", -18.0, 18.0, 0.0, "dB"),
            ("high_filter_type", 0.0, 1.0, 0.0, "integer"),
            ("high_frequency", 10.0, 22050.0, 10000.0, "Hz"),
            ("high_gain", -18.0, 18.0, 0.0, "dB"),
        ],
        "delay" => vec![
            ("dry_wet_mix", 0.0, 100.0, 50.0, "%"),
            ("delay_time", 0.0001, 2.0, 1.0, "s"),
            ("feedback", -99.9, 99.9, 50.0, "%"),
            ("lowpass_cutoff_frequency", 10.0, 22050.0, 15000.0, "Hz"),
        ],
        "sample_delay" => vec![("in_to_out_delay", 0.0, 4410.0, 0.0, "integer")],
        "peak_limiter" => vec![
            ("attack_time", 0.0005, 0.03, 0.002, "s"),
            ("release_time", 0.001, 0.04, 0.005, "s"),
            ("pre_gain", -40.0, 40.0, 0.0, "dB"),
        ],
        "dynamics_processor" => vec![
            ("compression_threshold", -100.0, 20.0, -35.0, "dB"),
            ("headroom", 0.1, 40.0, 30.0, "dB"),
            ("expansion_ratio", 1.0, 50.0, 1.0, ":1"),
            ("expansion_threshold", -120.0, 0.0, -100.0, "dB"),
            ("attack_time", 0.001, 0.3, 0.03, "s"),
            ("release_time", 0.01, 3.0, 0.03, "s"),
            ("master_gain", -40.0, 40.0, 0.0, "dB"),
        ],
        "multiband_compressor" => vec![
            ("pre_gain", -40.0, 40.0, 0.0, "dB"),
            ("post_gain", -40.0, 40.0, 0.0, "dB"),
            ("attack_time", 0.001, 0.2, 0.02, "s"),
            ("release_time", 0.01, 3.0, 0.04, "s"),
        ],
        "reverb" => vec![
            ("dry_wet_mix", 0.0, 100.0, 100.0, "%"),
            ("small_large_mix", 0.0, 100.0, 35.0, "%"),
            ("pre_delay", 0.001, 0.03, 0.0149, "s"),
            ("modulation_rate", 0.001, 2.0, 1.2304, "Hz"),
            ("modulation_depth", 0.0, 1.0, 0.4, ""),
            ("small_size", 0.0001, 0.05, 0.0147, "s"),
            ("small_density", 0.0, 1.0, 0.655, ""),
            ("small_hifreq_absorption", 0.1, 1.0, 0.75, ""),
            ("small_delay_range", 0.0, 1.0, 0.3956, ""),
            ("large_size", 0.005, 0.15, 0.0614, "s"),
            ("large_delay", 0.001, 0.1, 0.001, "s"),
            ("large_density", 0.0, 1.0, 0.68, ""),
            ("large_delay_range", 0.0, 1.0, 0.585, ""),
            ("large_hifreq_absorption", 0.1, 1.0, 0.6405, ""),
            ("filter_frequency", 10.0, 22050.0, 800.0, "Hz"),
            ("filter_bandwidth", 0.05, 4.0, 3.0, "oct"),
            ("filter_gain", -18.0, 18.0, 0.0, "dB"),
        ],
        "reverb2" => vec![
            ("dry_wet_mix", 0.0, 100.0, 0.5, "%"),
            ("gain", -20.0, 20.0, 1.0, "dB"),
            ("min_delay_time", 0.0001, 1.0, 0.008, "s"),
            ("max_delay_time", 0.0001, 1.0, 0.05, "s"),
            ("low_freq_decay_time", 0.001, 20.0, 1.0, "s"),
            ("high_freq_decay_time", 0.001, 20.0, 0.5, "s"),
            ("randomize_reflections", 1.0, 1000.0, 1.0, ""),
        ],
        "sound_isolation" => vec![
            ("wet_dry_mix", -100.0, 100.0, 100.0, "%"),
            ("sound_to_isolate", 0.0, 1.0, 1.0, "integer"),
        ],
        "pitch" => vec![
            ("pitch", -2400.0, 2400.0, 0.0, "cents"),
            ("effect_blend", 0.0, 100.0, 100.0, "%"),
            ("smoothness", 0.0, 100.0, 50.0, "%"),
            ("tightness", 0.0, 100.0, 50.0, "%"),
            ("analysis_size", 20.0, 120.0, 60.0, "ms"),
            ("analysis_window", 2.0, 20.0, 4.0, ""),
            ("resynth_window", 0.0, 7.0, 2.0, "integer"),
            ("overlap", 0.0, 10.0, 2.0, "integer"),
            ("transient_follow", 0.0, 1.0, 0.0, ""),
            ("trigger_threshold_1", 1.0, 4.0, 1.75, ""),
            ("trigger_threshold_2", 1.0, 4.0, 1.15, ""),
            ("weak_threshold", 0.0, 1.0, 0.75, ""),
            ("reset_power", 0.1, 8.0, 1.5, ""),
            ("reset_scale", 0.25, 4.0, 1.0, ""),
            ("hard_reset_amount", 0.0, 100.0, 50.0, "%"),
            ("hard_reset_threshold", 0.0001, 1.0, 0.1, ""),
            ("locking_threshold", 1.0, 500.0, 5.0, ""),
            ("high_freq_enhance", 0.001, 40.0, 4.0, ""),
            ("quiet_enhance", 0.001, 40.0, 10.0, ""),
            ("loud_aggr_k", 0.001, 500.0, 10.0, ""),
            ("selection_freq", 10.0, 22050.0, 10.0, "Hz"),
            ("peak_locking", 0.0, 1.0, 1.0, "boolean"),
            ("peak_transients", 0.0, 1.0, 1.0, "boolean"),
            ("full_frequency", 0.0, 1.0, 1.0, "boolean"),
        ],
        _ => Vec::new(),
    };
    definitions.insert(0, ("pre_gain_db", -96.0, 24.0, 0.0, "dB"));
    let mut result: Vec<Parameter> = definitions
        .into_iter()
        .map(|(key, minimum, maximum, default, unit)| Parameter {
            key: key.to_owned(),
            minimum,
            maximum,
            default,
            unit: unit.to_owned(),
            discrete: matches!(unit, "integer" | "boolean"),
        })
        .collect();
    append_bands(kind, &mut result);
    result
}

fn append_bands(kind: &str, result: &mut Vec<Parameter>) {
    let mut push = |key: String, minimum, maximum, default, unit: &str| {
        result.push(Parameter {
            key,
            minimum,
            maximum,
            default,
            unit: unit.to_owned(),
            discrete: matches!(unit, "integer" | "boolean"),
        })
    };
    match kind {
        "true_multiband_compressor" => {
            let starts = [
                20.0, 120.0, 900.0, 4000.0, 10000.0, 12000.0, 15000.0, 18000.0,
            ];
            let ends = [
                120.0, 900.0, 4000.0, 20000.0, 20000.0, 20000.0, 20000.0, 20000.0,
            ];
            let attacks = [0.02, 0.01, 0.005, 0.002, 0.002, 0.002, 0.002, 0.002];
            let releases = [0.2, 0.12, 0.08, 0.06, 0.06, 0.06, 0.06, 0.06];
            for index in 0..8 {
                let number = index + 1;
                for (key, minimum, maximum, default, unit) in [
                    ("start", 5.0, 40000.0, starts[index], "Hz"),
                    ("end", 5.0, 40000.0, ends[index], "Hz"),
                    ("threshold", -100.0, 0.0, -24.0, "dB"),
                    ("ratio", 1.0, 30.0, 2.0, ":1"),
                    ("attack", 0.0005, 0.5, attacks[index], "s"),
                    ("release", 0.02, 2.0, releases[index], "s"),
                    ("makeup", -24.0, 24.0, 0.0, "dB"),
                ] {
                    push(format!("{key}_{number}"), minimum, maximum, default, unit);
                }
            }
        }
        "nband_eq" => {
            for (index, frequency) in [
                40.0, 57.7993, 83.5190, 120.6835, 174.3856, 251.9842, 364.1129, 526.1368,
            ]
            .into_iter()
            .enumerate()
            {
                let number = index + 1;
                for (key, minimum, maximum, default, unit) in [
                    ("bypass", 0.0, 1.0, 1.0, "boolean"),
                    ("type", 0.0, 10.0, 0.0, "integer"),
                    ("frequency", 10.0, 22050.0, frequency, "Hz"),
                    ("gain", -96.0, 24.0, 0.0, "dB"),
                    ("bandwidth", 0.05, 5.0, 0.5, "oct"),
                ] {
                    push(format!("{key}_{number}"), minimum, maximum, default, unit);
                }
            }
        }
        "graphic_eq" => {
            for frequency in [
                20.0, 25.0, 31.5, 40.0, 50.0, 63.0, 80.0, 100.0, 125.0, 160.0, 200.0, 250.0, 315.0,
                400.0, 500.0, 630.0, 800.0, 1000.0, 1250.0, 1600.0, 2000.0, 2500.0, 3150.0, 4000.0,
                5000.0, 6300.0, 8000.0, 10000.0, 12000.0, 16000.0, 20000.0,
            ] {
                push(
                    format!("{frequency}_hz").replace('.', "_"),
                    -20.0,
                    20.0,
                    0.0,
                    "dB",
                );
            }
        }
        "filter" => {
            for (index, frequency) in [625.0, 2500.0, 5000.0].into_iter().enumerate() {
                let number = index + 1;
                push(
                    format!("center_freq_{number}"),
                    10.0,
                    22050.0,
                    frequency,
                    "Hz",
                );
                push(format!("center_gain_{number}"), -18.0, 18.0, 0.0, "dB");
                push(format!("bandwidth_{number}"), 0.05, 3.0, 2.0, "oct");
            }
        }
        "multiband_compressor" => {
            for (index, frequency) in [200.0, 900.0, 4000.0].into_iter().enumerate() {
                push(
                    format!("crossover_{}", index + 1),
                    20.0,
                    22050.0,
                    frequency,
                    "Hz",
                );
            }
            for (index, threshold) in [-30.0, -32.5, -40.0, -42.5].into_iter().enumerate() {
                let number = index + 1;
                push(format!("threshold_{number}"), -100.0, 0.0, threshold, "dB");
                push(format!("headroom_{number}"), 0.1, 40.0, 30.0, "dB");
                push(format!("eq_{number}"), -20.0, 20.0, 0.0, "dB");
            }
        }
        _ => {}
    }
}

pub fn effective_parameter(kind: &str, effect: &Effect, parameter: &Parameter) -> f64 {
    let value = if parameter.key == "pre_gain_db" {
        effect.pre_gain_db
    } else if matches!(
        kind,
        "auto_gain" | "bass_mono" | "tube_warmth" | "stereo_width" | "true_multiband_compressor"
    ) {
        effect.parameter(&parameter.key, parameter.default)
    } else {
        apple_parameter(effect, &parameter.key, parameter.default)
    };
    parameter.constrain(value)
}
