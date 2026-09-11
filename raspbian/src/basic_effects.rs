use crate::config::{ConfigError, EQ_TYPES, Effect, EqBand};
use crate::filters::{Biquad, Equalizer, Frame, linear_gain};
use std::f64::consts::{FRAC_1_SQRT_2, FRAC_PI_2, LN_2};

pub fn apple_parameter(effect: &Effect, key: &str, default: f64) -> f64 {
    if let Some(value) = effect.parameters.get(key) {
        return *value;
    }
    let aliases: &[&str] = match key {
        "dry_wet_mix" => &["wet_dry_mix"],
        "lowpass_cutoff_frequency" => &["lopass_cutoff", "lowpass_cutoff"],
        "in_to_out_delay" => &["delay_frames"],
        _ => &[],
    };
    effect
        .parameters
        .iter()
        .find_map(|(candidate, value)| {
            let normalized = candidate
                .split(|character: char| !character.is_alphanumeric())
                .filter(|part| !part.is_empty())
                .collect::<Vec<_>>()
                .join("_")
                .to_lowercase();
            if normalized == key || aliases.contains(&normalized.as_str()) {
                Some(*value)
            } else {
                None
            }
        })
        .unwrap_or(default)
}

#[derive(Clone, Debug)]
pub struct Delay {
    ring: Vec<Frame>,
    cursor: usize,
    sample_rate: f64,
    sample_delay: bool,
    delay: f64,
    feedback: f64,
    dry: f64,
    wet: f64,
    low_pass: Biquad,
}

impl Delay {
    pub fn new(effect: &Effect, sample_rate: f64, sample_delay: bool) -> Self {
        let capacity = if sample_delay {
            4_412
        } else {
            (2.0 * sample_rate).ceil() as usize + 2
        };
        let mut delay = Self {
            ring: vec![[0.0; 2]; capacity],
            cursor: 0,
            sample_rate,
            sample_delay,
            delay: 0.0,
            feedback: 0.0,
            dry: 0.0,
            wet: 1.0,
            low_pass: Biquad::low_pass(15_000.0, sample_rate),
        };
        delay.update(effect);
        delay
    }

    pub fn update(&mut self, effect: &Effect) {
        if self.sample_delay {
            self.delay = apple_parameter(effect, "in_to_out_delay", 0.0)
                .clamp(0.0, 4_410.0)
                .round();
            return;
        }
        self.delay =
            apple_parameter(effect, "delay_time", 1.0).clamp(0.0001, 2.0) * self.sample_rate;
        self.feedback = apple_parameter(effect, "feedback", 50.0).clamp(-99.9, 99.9) / 100.0;
        let mix = apple_parameter(effect, "dry_wet_mix", 50.0).clamp(0.0, 100.0) / 100.0;
        self.dry = (mix * FRAC_PI_2).cos();
        self.wet = (mix * FRAC_PI_2).sin();
        self.low_pass.set_low_pass(
            apple_parameter(effect, "lowpass_cutoff_frequency", 15_000.0),
            self.sample_rate,
        );
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        for frame in frames {
            if self.sample_delay && self.delay == 0.0 {
                self.ring[self.cursor] = *frame;
                self.cursor = (self.cursor + 1) % self.ring.len();
                continue;
            }
            let read_position =
                (self.cursor as f64 - self.delay).rem_euclid(self.ring.len() as f64);
            let first = read_position.floor() as usize;
            let second = (first + 1) % self.ring.len();
            let fraction = read_position.fract();
            let delayed = [
                f64::from(self.ring[first][0]) * (1.0 - fraction)
                    + f64::from(self.ring[second][0]) * fraction,
                f64::from(self.ring[first][1]) * (1.0 - fraction)
                    + f64::from(self.ring[second][1]) * fraction,
            ];
            if self.sample_delay {
                self.ring[self.cursor] = *frame;
                *frame = [delayed[0] as f32, delayed[1] as f32];
            } else {
                let delayed = self.low_pass.process(delayed);
                for channel in 0..2 {
                    let input = f64::from(frame[channel]);
                    self.ring[self.cursor][channel] =
                        (input + delayed[channel] * self.feedback) as f32;
                    frame[channel] = (input * self.dry + delayed[channel] * self.wet) as f32;
                }
            }
            self.cursor = (self.cursor + 1) % self.ring.len();
        }
    }
}

#[derive(Clone, Debug)]
pub struct PeakLimiter {
    sample_rate: f64,
    drive: f64,
    attack: f64,
    release: f64,
    gain: f64,
    pub reduction_db: f64,
}

impl PeakLimiter {
    pub fn new(effect: &Effect, sample_rate: f64) -> Self {
        let mut limiter = Self {
            sample_rate,
            drive: 1.0,
            attack: 0.0,
            release: 0.0,
            gain: 1.0,
            reduction_db: 0.0,
        };
        limiter.update(effect);
        limiter
    }

    pub fn update(&mut self, effect: &Effect) {
        self.drive = linear_gain(apple_parameter(effect, "pre_gain", 0.0).clamp(-40.0, 40.0));
        self.attack = (-1.0
            / (apple_parameter(effect, "attack_time", 0.002).clamp(0.0005, 0.03)
                * self.sample_rate))
            .exp();
        self.release = (-1.0
            / (apple_parameter(effect, "release_time", 0.005).clamp(0.001, 0.04)
                * self.sample_rate))
            .exp();
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        for frame in frames {
            let left = f64::from(frame[0]) * self.drive;
            let right = f64::from(frame[1]) * self.drive;
            let peak = left.abs().max(right.abs());
            let target = if peak > 1.0 { 1.0 / peak } else { 1.0 };
            let coefficient = if target < self.gain {
                self.attack
            } else {
                self.release
            };
            self.gain = target + coefficient * (self.gain - target);
            let applied = self.gain.min(target);
            *frame = [(left * applied) as f32, (right * applied) as f32];
            self.reduction_db = 20.0 * applied.max(1e-12).log10();
        }
    }
}

pub fn filter_effect(
    kind: &str,
    effect: &Effect,
    sample_rate: f64,
) -> Result<Equalizer, ConfigError> {
    let (bands, gain) = filter_bands(kind, effect)?;
    Equalizer::new(&bands, gain, sample_rate)
}

pub fn filter_bands(kind: &str, effect: &Effect) -> Result<(Vec<EqBand>, f64), ConfigError> {
    let p = |key: &str, default| apple_parameter(effect, key, default);
    let band = |kind: &str, frequency, gain, bandwidth| EqBand {
        filter_type: kind.to_owned(),
        frequency,
        gain_db: gain,
        bandwidth,
    };
    let bandwidth_q =
        |q: f64| ((2.0 / LN_2) * (1.0 / (2.0 * q.max(0.025))).asinh()).clamp(0.05, 10.0);
    let result = match kind {
        "high_pass" | "low_pass" => vec![band(
            kind,
            p("cutoff_frequency", 6_900.0),
            0.0,
            bandwidth_q(FRAC_1_SQRT_2 * linear_gain(p("resonance", 0.0))),
        )],
        "band_pass_filter" => vec![band(
            "band_pass",
            p("center_frequency", 5_000.0),
            0.0,
            p("bandwidth", 600.0) / 1_200.0,
        )],
        "high_shelf_filter" => vec![band(
            "high_shelf",
            p("cutoff_frequency", 10_000.0),
            p("gain", 0.0),
            bandwidth_q(FRAC_1_SQRT_2),
        )],
        "low_shelf_filter" => vec![band(
            "low_shelf",
            p("cutoff_frequency", 80.0),
            p("gain", 0.0),
            bandwidth_q(FRAC_1_SQRT_2),
        )],
        "parametric_eq" => vec![band(
            "parametric",
            p("center_frequency", 2_000.0),
            p("gain", 0.0),
            bandwidth_q(p("q", 10.0)),
        )],
        "nband_eq" => {
            let defaults = [
                40.0, 57.7993, 83.5190, 120.6835, 174.3856, 251.9842, 364.1129, 526.1368,
            ];
            let mut bands = Vec::with_capacity(8);
            for (index, frequency) in defaults.into_iter().enumerate() {
                let number = index + 1;
                let kind_index = p(&format!("type_{number}"), 0.0).clamp(0.0, 10.0) as usize;
                if p(&format!("bypass_{number}"), 1.0) == 0.0 {
                    bands.push(band(
                        EQ_TYPES[kind_index],
                        p(&format!("frequency_{number}"), frequency),
                        p(&format!("gain_{number}"), 0.0),
                        p(&format!("bandwidth_{number}"), 0.5),
                    ));
                }
            }
            return Ok((bands, p("global_gain", 0.0)));
        }
        "graphic_eq" => {
            let frequencies = [
                20.0, 25.0, 31.5, 40.0, 50.0, 63.0, 80.0, 100.0, 125.0, 160.0, 200.0, 250.0, 315.0,
                400.0, 500.0, 630.0, 800.0, 1000.0, 1250.0, 1600.0, 2000.0, 2500.0, 3150.0, 4000.0,
                5000.0, 6300.0, 8000.0, 10000.0, 12000.0, 16000.0, 20000.0,
            ];
            let octave = p("number_of_bands", 1.0) == 0.0;
            frequencies
                .into_iter()
                .enumerate()
                .filter(|entry| !octave || entry.0 % 3 == 2)
                .map(|entry| {
                    band(
                        "parametric",
                        entry.1,
                        p(&format!("{}_hz", entry.1).replace('.', "_"), 0.0),
                        if octave { 1.0 } else { 1.0 / 3.0 },
                    )
                })
                .collect()
        }
        "filter" => {
            let mut bands = vec![band(
                if p("low_filter_type", 0.0) == 0.0 {
                    "low_shelf"
                } else {
                    "high_pass"
                },
                p("low_frequency", 100.0),
                p("low_gain", 0.0),
                bandwidth_q(FRAC_1_SQRT_2),
            )];
            for (index, frequency) in [625.0, 2_500.0, 5_000.0].into_iter().enumerate() {
                let number = index + 1;
                bands.push(band(
                    "parametric",
                    p(&format!("center_freq_{number}"), frequency),
                    p(&format!("center_gain_{number}"), 0.0),
                    p(&format!("bandwidth_{number}"), 2.0),
                ));
            }
            bands.push(band(
                if p("high_filter_type", 0.0) == 0.0 {
                    "high_shelf"
                } else {
                    "low_pass"
                },
                p("high_frequency", 10_000.0),
                p("high_gain", 0.0),
                bandwidth_q(FRAC_1_SQRT_2),
            ));
            bands
        }
        _ => return Err(ConfigError(format!("{kind} is not a filter effect"))),
    };
    Ok((result, 0.0))
}
