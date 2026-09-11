use crate::config::Effect;
use crate::filters::{Biquad, Frame, linear_gain};
use std::f64::consts::PI;

#[derive(Clone, Debug)]
pub struct BassMono {
    low_pass: Biquad,
    sample_rate: f64,
}

impl BassMono {
    pub fn new(effect: &Effect, sample_rate: f64) -> Self {
        Self {
            low_pass: Biquad::low_pass(effect.parameter("cutoff_frequency", 120.0), sample_rate),
            sample_rate,
        }
    }
    pub fn update(&mut self, effect: &Effect) {
        self.low_pass.set_low_pass(
            effect.parameter("cutoff_frequency", 120.0),
            self.sample_rate,
        );
    }
    pub fn process(&mut self, frames: &mut [Frame]) {
        for frame in frames {
            let input = [f64::from(frame[0]), f64::from(frame[1])];
            let low = self.low_pass.process(input);
            let bass = (low[0] + low[1]) * 0.5;
            frame[0] = (input[0] - low[0] + bass) as f32;
            frame[1] = (input[1] - low[1] + bass) as f32;
        }
    }
}

#[derive(Clone, Debug)]
pub struct StereoWidth {
    low_pass: Biquad,
    high_split: Biquad,
    sample_rate: f64,
    width: f64,
    output: f64,
    speed: f64,
    compensation: f64,
}

impl StereoWidth {
    pub fn new(effect: &Effect, sample_rate: f64) -> Self {
        let mut width = Self {
            low_pass: Biquad::default(),
            high_split: Biquad::default(),
            sample_rate,
            width: 1.25,
            output: linear_gain(-1.5),
            speed: 0.2,
            compensation: 1.0,
        };
        width.update(effect);
        width
    }

    pub fn update(&mut self, effect: &Effect) {
        let low = effect
            .parameter("enhancement_low_hz", 120.0)
            .max(20.0)
            .min(self.sample_rate * 0.45);
        let high = effect
            .parameter("enhancement_high_hz", 20_000.0)
            .max(low * 1.05)
            .min(self.sample_rate * 0.45);
        self.low_pass.set_low_pass(low, self.sample_rate);
        self.high_split.set_low_pass(high, self.sample_rate);
        self.width = (effect.parameter("width_percent", 125.0) / 100.0).clamp(0.0, 2.0);
        self.output = linear_gain(effect.parameter("output_db", -1.5));
        self.speed = effect.parameter("speed", 0.2).clamp(0.01, 40.0);
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        let mut input_energy = 0.0;
        let mut output_energy = 0.0;
        for frame in frames.iter_mut() {
            let [left, right] = [f64::from(frame[0]), f64::from(frame[1])];
            if !left.is_finite() || !right.is_finite() {
                continue;
            }
            input_energy += left * left + right * right;
            let side = (left - right) * 0.5;
            let low = self.low_pass.process([side, 0.0])[0];
            let high = self.high_split.process([side, 0.0])[0];
            let output_side = side + (high - low) * (self.width - 1.0);
            let mid = (left + right) * 0.5;
            let output_left = mid + output_side;
            let output_right = mid - output_side;
            output_energy += output_left * output_left + output_right * output_right;
            *frame = [output_left as f32, output_right as f32];
        }
        if input_energy > 1e-12 && output_energy > 1e-12 {
            let target = (input_energy / output_energy).sqrt().min(1.0);
            let coefficient =
                1.0 - (-(frames.len() as f64) / self.sample_rate / (6.0 / self.speed)).exp();
            self.compensation += coefficient * (target - self.compensation);
        }
        let makeup = (self.compensation * self.output) as f32;
        for sample in frames.iter_mut().flatten() {
            *sample *= makeup;
        }
    }
}

#[derive(Clone, Debug)]
pub struct TubeWarmth {
    sample_rate: f64,
    air: [f64; 2],
    dc_input: [f64; 2],
    dc_output: [f64; 2],
    drive: f64,
    warmth: f64,
    air_blend: f64,
    mix: f64,
    output: f64,
    air_pole: f64,
    dc_pole: f64,
}

impl TubeWarmth {
    pub fn new(effect: &Effect, sample_rate: f64) -> Self {
        let mut tube = Self {
            sample_rate,
            air: [0.0; 2],
            dc_input: [0.0; 2],
            dc_output: [0.0; 2],
            drive: 1.0,
            warmth: 0.4,
            air_blend: 0.08,
            mix: 1.0,
            output: 1.0,
            air_pole: 0.2,
            dc_pole: 0.999,
        };
        tube.update(effect);
        tube
    }

    pub fn update(&mut self, effect: &Effect) {
        self.drive = linear_gain(effect.parameter("drive_db", 2.0)).max(0.001);
        self.warmth = (effect.parameter("warmth_percent", 40.0) / 100.0).clamp(0.0, 1.0);
        self.air_blend = (effect.parameter("air_smoothing_percent", 20.0) / 100.0).clamp(0.0, 1.0)
            * self.warmth
            * 0.4;
        self.mix = (effect.parameter("mix_percent", 100.0) / 100.0).clamp(0.0, 1.0);
        self.output = linear_gain(effect.parameter("output_db", 0.0));
        let cutoff = effect
            .parameter("air_cutoff_hz", 12_000.0)
            .max(3_000.0)
            .min(self.sample_rate * 0.45);
        self.air_pole = (-2.0 * PI * cutoff / self.sample_rate).exp();
        self.dc_pole = (-2.0 * PI * 5.0 / self.sample_rate).exp();
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        let bias = 0.22 * self.warmth;
        let operating_point = bias / (1.0 + bias * bias).sqrt();
        let normalization = (1.0 + bias * bias).powf(1.5);
        for frame in frames {
            for (channel, sample) in frame.iter_mut().enumerate() {
                let dry = f64::from(*sample);
                if !dry.is_finite() {
                    continue;
                }
                let biased = dry * self.drive + bias;
                let saturated = (biased / (1.0 + biased * biased).sqrt() - operating_point)
                    * normalization
                    / self.drive;
                let shaped = dry + self.warmth * (saturated - dry);
                self.air[channel] += (1.0 - self.air_pole) * (shaped - self.air[channel]);
                let softened = shaped + self.air_blend * (self.air[channel] - shaped);
                let blocked =
                    softened - self.dc_input[channel] + self.dc_pole * self.dc_output[channel];
                self.dc_input[channel] = softened;
                self.dc_output[channel] = blocked;
                *sample = ((dry + self.mix * (blocked - dry)) * self.output) as f32;
            }
        }
    }
}
