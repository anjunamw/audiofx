use crate::config::{ConfigError, Effect};
use crate::filters::{Biquad, Frame, level_db, linear_gain};
use serde::Serialize;

const DEFAULT_START: [f64; 8] = [
    20.0, 120.0, 900.0, 4_000.0, 10_000.0, 12_000.0, 15_000.0, 18_000.0,
];
const DEFAULT_END: [f64; 8] = [
    120.0, 900.0, 4_000.0, 20_000.0, 20_000.0, 20_000.0, 20_000.0, 20_000.0,
];
const DEFAULT_ATTACK: [f64; 8] = [0.020, 0.010, 0.005, 0.002, 0.002, 0.002, 0.002, 0.002];
const DEFAULT_RELEASE: [f64; 8] = [0.200, 0.120, 0.080, 0.060, 0.060, 0.060, 0.060, 0.060];

pub fn gain_reduction(overshoot: f64, ratio: f64, knee: f64) -> f64 {
    let slope = 1.0 / ratio.max(1.0) - 1.0;
    if knee <= 0.0 {
        return slope * overshoot.max(0.0);
    }
    if overshoot <= -knee * 0.5 {
        return 0.0;
    }
    if overshoot >= knee * 0.5 {
        return slope * overshoot;
    }
    slope * (overshoot + knee * 0.5).powi(2) / (2.0 * knee)
}

#[derive(Clone, Debug, Serialize)]
pub struct BandMeters {
    pub input_db: [f64; 2],
    pub gain_reduction_db: [f64; 2],
}

#[derive(Clone, Debug)]
struct Band {
    valid: bool,
    filters: [Biquad; 4],
    envelope: [f64; 2],
    gain: [f64; 2],
    target: [f64; 2],
    threshold: f64,
    ratio: f64,
    makeup: f64,
    knee: f64,
    attack: f64,
    release: f64,
    meters: BandMeters,
}

impl Band {
    fn new() -> Self {
        Self {
            valid: true,
            filters: [Biquad::default(); 4],
            envelope: [0.0; 2],
            gain: [1.0; 2],
            target: [1.0; 2],
            threshold: -24.0,
            ratio: 2.0,
            makeup: 0.0,
            knee: 6.0,
            attack: 0.0,
            release: 0.0,
            meters: BandMeters {
                input_db: [-120.0; 2],
                gain_reduction_db: [0.0; 2],
            },
        }
    }

    fn update(&mut self, effect: &Effect, index: usize, sample_rate: f64) {
        let number = index + 1;
        let start = effect.parameter(&format!("start_{number}"), DEFAULT_START[index]);
        let end = effect.parameter(&format!("end_{number}"), DEFAULT_END[index]);
        self.valid = start < end;
        for filter in &mut self.filters[..2] {
            filter.set_butterworth(start, sample_rate, true);
        }
        for filter in &mut self.filters[2..] {
            filter.set_butterworth(end, sample_rate, false);
        }
        self.threshold = effect.parameter(&format!("threshold_{number}"), -24.0);
        self.ratio = effect.parameter(&format!("ratio_{number}"), 2.0);
        self.makeup = effect.parameter(&format!("makeup_{number}"), 0.0);
        self.knee = effect.parameter("knee", 6.0);
        let attack = (effect.parameter(&format!("attack_{number}"), DEFAULT_ATTACK[index])
            * effect.parameter("punch", 1.0).clamp(0.01, 40.0))
        .clamp(0.0005, 0.5);
        let release = (effect.parameter(&format!("release_{number}"), DEFAULT_RELEASE[index])
            * effect.parameter("speed", 1.0).clamp(0.01, 40.0))
        .clamp(0.02, 2.0);
        self.attack = 1.0 - (-1.0 / (attack * sample_rate)).exp();
        self.release = 1.0 - (-1.0 / (release * sample_rate)).exp();
    }

    fn detect(&mut self, channel: usize, level: f64, refresh: bool) {
        let envelope = &mut self.envelope[channel];
        let coefficient = if level > *envelope {
            self.attack
        } else {
            self.release
        };
        *envelope += coefficient * (level - *envelope);
        if refresh {
            let input_db = level_db(*envelope);
            let reduction = gain_reduction(input_db - self.threshold, self.ratio, self.knee);
            self.target[channel] = linear_gain(reduction + self.makeup);
            self.meters.input_db[channel] = input_db;
            self.meters.gain_reduction_db[channel] = reduction;
        }
        self.gain[channel] += 0.2 * (self.target[channel] - self.gain[channel]);
    }

    fn filtered(&mut self, mut input: [f64; 2]) -> [f64; 2] {
        for filter in &mut self.filters {
            input = filter.process(input);
        }
        input
    }
}

#[derive(Clone, Debug)]
pub struct TrueMultiband {
    bands: Vec<Band>,
    band_count: usize,
    sample_rate: f64,
    mono_first: bool,
    output: f64,
}

impl TrueMultiband {
    pub fn new(effect: &Effect, sample_rate: f64) -> Result<Self, ConfigError> {
        let count = validate(effect, sample_rate)?;
        let mut result = Self {
            bands: vec![Band::new(); 8],
            band_count: count,
            sample_rate,
            mono_first: true,
            output: 1.0,
        };
        result.update(effect)?;
        Ok(result)
    }

    pub fn update(&mut self, effect: &Effect) -> Result<(), ConfigError> {
        validate(effect, self.sample_rate)?;
        self.apply_modulation(effect);
        Ok(())
    }

    pub fn apply_modulation(&mut self, effect: &Effect) {
        self.band_count = effect.parameter("band_count", 4.0).clamp(1.0, 8.0).round() as usize;
        for (index, band) in self.bands.iter_mut().enumerate() {
            band.update(effect, index, self.sample_rate);
        }
        self.mono_first = effect.parameter("band_1_mono", 1.0) >= 0.5;
        self.output = linear_gain(effect.parameter("output_gain", 0.0));
    }

    pub fn meters(&self) -> impl Iterator<Item = &BandMeters> {
        self.bands
            .iter()
            .take(self.band_count)
            .map(|band| &band.meters)
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        for (frame_index, frame) in frames.iter_mut().enumerate() {
            let input = [f64::from(frame[0]), f64::from(frame[1])];
            let mut output = input;
            let refresh = frame_index % 16 == 0;
            for (band_index, band) in self.bands.iter_mut().take(self.band_count).enumerate() {
                if !band.valid {
                    continue;
                }
                let filtered = band.filtered(input);
                if band_index == 0 && self.mono_first {
                    let mid = (filtered[0] + filtered[1]) * 0.5;
                    band.detect(0, mid.abs(), refresh);
                    output[0] += mid * band.gain[0] - filtered[0];
                    output[1] += mid * band.gain[0] - filtered[1];
                    if refresh {
                        band.meters.input_db[1] = band.meters.input_db[0];
                        band.meters.gain_reduction_db[1] = band.meters.gain_reduction_db[0];
                    }
                } else {
                    for channel in 0..2 {
                        band.detect(channel, filtered[channel].abs(), refresh);
                        output[channel] += filtered[channel] * (band.gain[channel] - 1.0);
                    }
                }
            }
            *frame = [
                (output[0] * self.output) as f32,
                (output[1] * self.output) as f32,
            ];
        }
    }
}

fn validate(effect: &Effect, sample_rate: f64) -> Result<usize, ConfigError> {
    let count = effect.parameter("band_count", 4.0);
    if !sample_rate.is_finite() || sample_rate < 8_000.0 {
        return Err(ConfigError(
            "Compressor sample rate must be at least 8000 Hz".to_owned(),
        ));
    }
    if !(1.0..=8.0).contains(&count) || count.fract() != 0.0 {
        return Err(ConfigError(
            "Compressor band_count must be an integer from 1 through 8".to_owned(),
        ));
    }
    let count = count as usize;
    for index in 0..count {
        let number = index + 1;
        let start = effect.parameter(&format!("start_{number}"), DEFAULT_START[index]);
        let end = effect.parameter(&format!("end_{number}"), DEFAULT_END[index]);
        if !start.is_finite() || !end.is_finite() || start >= end {
            return Err(ConfigError(format!(
                "Compressor band {number} start must be below its end"
            )));
        }
    }
    Ok(count)
}
