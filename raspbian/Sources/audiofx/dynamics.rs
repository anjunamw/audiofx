use crate::basic_effects::apple_parameter;
use crate::config::Effect;
use crate::dynamics_curves::reduction;
use crate::filters::{Biquad, Frame, level_db, linear_gain};
use crate::multiband::BandMeters;

#[derive(Clone, Debug)]
pub struct DynamicsProcessor {
    sample_rate: f64,
    threshold: f64,
    headroom: f64,
    expansion_threshold: f64,
    expansion_ratio: f64,
    makeup: f64,
    attack: f64,
    release: f64,
    energy: [f64; 2],
    gain: [f64; 2],
    target: [f64; 2],
    multiband: bool,
    pub meters: BandMeters,
}

impl DynamicsProcessor {
    pub fn new(effect: &Effect, sample_rate: f64) -> Self {
        let mut processor = Self {
            sample_rate,
            threshold: -35.0,
            headroom: 30.0,
            expansion_threshold: -100.0,
            expansion_ratio: 1.0,
            makeup: 0.0,
            attack: 0.0,
            release: 0.0,
            energy: [0.0; 2],
            gain: [1.0; 2],
            target: [1.0; 2],
            multiband: false,
            meters: BandMeters {
                input_db: [-120.0; 2],
                gain_reduction_db: [0.0; 2],
            },
        };
        processor.update(effect);
        processor
    }

    pub fn update(&mut self, effect: &Effect) {
        self.threshold = apple_parameter(effect, "compression_threshold", -35.0);
        self.headroom = apple_parameter(effect, "headroom", 30.0);
        self.expansion_threshold = apple_parameter(effect, "expansion_threshold", -100.0);
        self.expansion_ratio = apple_parameter(effect, "expansion_ratio", 1.0);
        self.makeup = apple_parameter(effect, "master_gain", 0.0);
        self.attack = 1.0
            - (-1.0 / (apple_parameter(effect, "attack_time", 0.03).max(0.001) * self.sample_rate))
                .exp();
        self.release = 1.0
            - (-1.0 / (apple_parameter(effect, "release_time", 0.03).max(0.01) * self.sample_rate))
                .exp();
    }

    fn update_band(&mut self, effect: &Effect, number: usize) {
        self.multiband = true;
        self.threshold = apple_parameter(
            effect,
            &format!("threshold_{number}"),
            [-30.0, -32.5, -40.0, -42.5][number - 1],
        );
        self.headroom = apple_parameter(effect, &format!("headroom_{number}"), 30.0);
        let makeup = apple_parameter(effect, &format!("eq_{number}"), 0.0);
        self.makeup = if (makeup + 1.0).abs() < 0.005 {
            -0.99
        } else {
            makeup
        };
        self.attack = 1.0
            - (-1.0 / (apple_parameter(effect, "attack_time", 0.02).max(0.001) * self.sample_rate))
                .exp();
        self.release = 1.0
            - (-1.0 / (apple_parameter(effect, "release_time", 0.04).max(0.01) * self.sample_rate))
                .exp();
        self.expansion_ratio = 1.0;
    }

    fn frame(&mut self, input: [f64; 2], refresh: bool) -> [f64; 2] {
        let mut output = [0.0; 2];
        for channel in 0..2 {
            let power = input[channel] * input[channel];
            let coefficient = if power > self.energy[channel] {
                self.attack
            } else {
                self.release
            };
            self.energy[channel] += coefficient * (power - self.energy[channel]);
            if refresh {
                let level = level_db(self.energy[channel].sqrt());
                let compress = reduction(level - self.threshold, self.headroom, self.multiband);
                let expand = (level - self.expansion_threshold).min(0.0)
                    * (self.expansion_ratio - 1.0).max(0.0);
                self.meters.input_db[channel] = level;
                self.meters.gain_reduction_db[channel] = compress + expand;
                self.target[channel] = linear_gain(compress + expand + self.makeup);
            }
            self.gain[channel] += 0.2 * (self.target[channel] - self.gain[channel]);
            output[channel] = input[channel] * self.gain[channel];
        }
        output
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        for (index, frame) in frames.iter_mut().enumerate() {
            let output = self.frame([f64::from(frame[0]), f64::from(frame[1])], index % 16 == 0);
            *frame = [output[0] as f32, output[1] as f32];
        }
    }
}

#[derive(Clone, Debug)]
struct SplitBand {
    filters: [Biquad; 4],
    compressor: DynamicsProcessor,
    index: usize,
}

#[derive(Clone, Debug)]
pub struct MultibandCompressor {
    bands: Vec<SplitBand>,
    sample_rate: f64,
    pre_gain: f64,
    post_gain: f64,
}

impl MultibandCompressor {
    pub fn new(effect: &Effect, sample_rate: f64) -> Self {
        let bands = (0..4)
            .map(|index| SplitBand {
                filters: [Biquad::default(); 4],
                compressor: DynamicsProcessor::new(effect, sample_rate),
                index,
            })
            .collect();
        let mut compressor = Self {
            bands,
            sample_rate,
            pre_gain: 1.0,
            post_gain: 1.0,
        };
        compressor.update(effect);
        compressor
    }

    pub fn update(&mut self, effect: &Effect) {
        let crossovers = [
            apple_parameter(effect, "crossover_1", 200.0),
            apple_parameter(effect, "crossover_2", 900.0),
            apple_parameter(effect, "crossover_3", 4000.0),
        ];
        for band in &mut self.bands {
            if band.index > 0 {
                for filter in &mut band.filters[..2] {
                    filter.set_butterworth(crossovers[band.index - 1], self.sample_rate, true);
                }
            }
            if band.index < 3 {
                for filter in &mut band.filters[2..] {
                    filter.set_butterworth(crossovers[band.index], self.sample_rate, false);
                }
            }
            band.compressor.update_band(effect, band.index + 1);
        }
        self.pre_gain = linear_gain(apple_parameter(effect, "pre_gain", 0.0));
        self.post_gain = linear_gain(apple_parameter(effect, "post_gain", 0.0));
    }

    pub fn meters(&self) -> impl Iterator<Item = &BandMeters> {
        self.bands.iter().map(|band| &band.compressor.meters)
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        for (index, frame) in frames.iter_mut().enumerate() {
            let input = [
                f64::from(frame[0]) * self.pre_gain,
                f64::from(frame[1]) * self.pre_gain,
            ];
            let mut output = [0.0; 2];
            for band in &mut self.bands {
                let mut signal = input;
                let first = if band.index == 0 { 2 } else { 0 };
                let last = if band.index == 3 { 2 } else { 4 };
                for filter in &mut band.filters[first..last] {
                    signal = filter.process(signal);
                }
                let processed = band.compressor.frame(signal, index % 16 == 0);
                output[0] += processed[0];
                output[1] += processed[1];
            }
            *frame = [
                (output[0] * self.post_gain) as f32,
                (output[1] * self.post_gain) as f32,
            ];
        }
    }
}
