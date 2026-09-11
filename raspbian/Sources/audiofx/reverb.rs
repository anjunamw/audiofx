use crate::basic_effects::apple_parameter;
use crate::config::{ConfigError, Effect, EqBand};
use crate::filters::{Equalizer, Frame, linear_gain};
use std::f64::consts::{FRAC_PI_2, PI};

const LINE_SPREAD: [f64; 8] = [0.713, 0.829, 0.947, 1.061, 1.173, 1.291, 1.409, 1.531];

#[derive(Clone, Debug)]
struct DelayLine {
    samples: Vec<f64>,
    cursor: usize,
}

impl DelayLine {
    fn new(capacity: usize) -> Self {
        Self {
            samples: vec![0.0; capacity],
            cursor: 0,
        }
    }
    fn read(&self, delay: f64) -> f64 {
        let position = (self.cursor as f64 - delay.clamp(1.0, self.samples.len() as f64 - 2.0))
            .rem_euclid(self.samples.len() as f64);
        let first = position.floor() as usize;
        let second = (first + 1) % self.samples.len();
        self.samples[first] + position.fract() * (self.samples[second] - self.samples[first])
    }
    fn write(&mut self, value: f64) {
        self.samples[self.cursor] = value;
        self.cursor = (self.cursor + 1) % self.samples.len();
    }
}

#[derive(Clone, Debug)]
struct Tank {
    lines: Vec<DelayLine>,
    delays: [f64; 8],
    low: [f64; 8],
    low_feedback: [f64; 8],
    high_feedback: [f64; 8],
    damping: f64,
    phase: f64,
    rate: f64,
    depth: f64,
    diffusion: f64,
}

impl Tank {
    fn new(sample_rate: f64) -> Self {
        Self {
            lines: (0..8)
                .map(|index| DelayLine::new((sample_rate * 1.1) as usize + index + 4))
                .collect(),
            delays: [1.0; 8],
            low: [0.0; 8],
            low_feedback: [0.7; 8],
            high_feedback: [0.5; 8],
            damping: 0.1,
            phase: 0.0,
            rate: 0.0,
            depth: 0.0,
            diffusion: 1.0,
        }
    }
    fn process(&mut self, input: [f64; 2]) -> [f64; 2] {
        let mut values = [0.0; 8];
        let mut feedback = [0.0; 8];
        for (index, line) in self.lines.iter().enumerate() {
            values[index] = line
                .read(self.delays[index] + self.depth * (self.phase + index as f64 * 0.731).sin());
            self.low[index] += self.damping * (values[index] - self.low[index]);
            feedback[index] = self.low[index] * self.low_feedback[index]
                + (values[index] - self.low[index]) * self.high_feedback[index];
        }
        let sum = feedback.iter().sum::<f64>() * 0.25;
        let mut output = [0.0; 2];
        for (index, line) in self.lines.iter_mut().enumerate() {
            let reflected =
                (sum - feedback[index]) * self.diffusion + feedback[index] * (1.0 - self.diffusion);
            line.write(input[index % 2] * 0.25 + reflected);
            output[index % 2] += values[index] * 0.25;
        }
        self.phase = (self.phase + self.rate).rem_euclid(2.0 * PI);
        output
    }
}

#[derive(Clone, Debug)]
pub struct Reverb {
    sample_rate: f64,
    second: bool,
    small: Tank,
    large: Tank,
    pre_delay: [DelayLine; 2],
    pre_samples: f64,
    large_mix: f64,
    dry: f64,
    wet: f64,
    output: f64,
    filter: Equalizer,
}

impl Reverb {
    pub fn new(effect: &Effect, sample_rate: f64, second: bool) -> Result<Self, ConfigError> {
        let filter = Equalizer::new(
            &[EqBand {
                filter_type: "parametric".to_owned(),
                frequency: 800.0,
                gain_db: 0.0,
                bandwidth: 3.0,
            }],
            0.0,
            sample_rate,
        )?;
        let mut result = Self {
            sample_rate,
            second,
            small: Tank::new(sample_rate),
            large: Tank::new(sample_rate),
            pre_delay: [
                DelayLine::new((sample_rate * 0.2) as usize + 4),
                DelayLine::new((sample_rate * 0.2) as usize + 4),
            ],
            pre_samples: 1.0,
            large_mix: 0.35,
            dry: 0.0,
            wet: 1.0,
            output: 1.0,
            filter,
        };
        result.update(effect)?;
        Ok(result)
    }

    pub fn update(&mut self, effect: &Effect) -> Result<(), ConfigError> {
        let p = |key: &str, default| apple_parameter(effect, key, default);
        let mix = p("dry_wet_mix", if self.second { 0.5 } else { 100.0 }).clamp(0.0, 100.0) / 100.0;
        self.dry = (mix * FRAC_PI_2).cos();
        self.wet = (mix * FRAC_PI_2).sin();
        self.output = linear_gain(if self.second { p("gain", 1.0) } else { 0.0 });
        self.pre_samples = if self.second {
            1.0
        } else {
            p("pre_delay", 0.0149).clamp(0.001, 0.03) * self.sample_rate
        };
        self.large_mix = if self.second {
            1.0
        } else {
            p("small_large_mix", 35.0).clamp(0.0, 100.0) / 100.0
        };
        for (large, tank) in [(false, &mut self.small), (true, &mut self.large)] {
            let size = if large {
                p("large_size", 0.0614)
            } else {
                p("small_size", 0.0147)
            };
            let spread = if large {
                p("large_delay_range", 0.585)
            } else {
                p("small_delay_range", 0.3956)
            };
            let density = if large {
                p("large_density", 0.68)
            } else {
                p("small_density", 0.655)
            }
            .clamp(0.0, 1.0);
            let absorption = if large {
                p("large_hifreq_absorption", 0.6405)
            } else {
                p("small_hifreq_absorption", 0.75)
            }
            .clamp(0.1, 1.0);
            let extra = if large { p("large_delay", 0.001) } else { 0.0 };
            tank.damping = 1.0 - (-2.0 * PI * 1500.0 / self.sample_rate).exp();
            tank.diffusion = density;
            tank.rate = 2.0 * PI * p("modulation_rate", 1.2304) / self.sample_rate;
            tank.depth = p("modulation_depth", 0.4).clamp(0.0, 1.0) * self.sample_rate * 0.0008;
            for (index, spread_factor) in LINE_SPREAD.into_iter().enumerate() {
                let delay = if self.second {
                    let low = p("min_delay_time", 0.008).clamp(0.0001, 1.0);
                    let high = p("max_delay_time", 0.05).clamp(low, 1.0);
                    let seed = p("randomize_reflections", 1.0);
                    let position = ((index as f64 + 1.0) * 1.61803398875 + seed * 0.137).fract();
                    low + (high - low) * position
                } else {
                    size * (1.0 + (spread_factor - 1.0) * spread) + extra
                };
                tank.delays[index] = delay * self.sample_rate;
                if self.second {
                    tank.low_feedback[index] = 10.0_f64
                        .powf(-3.0 * delay / p("low_freq_decay_time", 1.0).clamp(0.001, 20.0));
                    tank.high_feedback[index] = 10.0_f64
                        .powf(-3.0 * delay / p("high_freq_decay_time", 0.5).clamp(0.001, 20.0));
                    tank.diffusion = 1.0;
                } else {
                    tank.low_feedback[index] = 0.25 + 0.72 * density;
                    tank.high_feedback[index] =
                        tank.low_feedback[index] * (1.0 - 0.65 * absorption);
                }
            }
        }
        self.filter.set_band(
            0,
            &EqBand {
                filter_type: "parametric".to_owned(),
                frequency: p("filter_frequency", 800.0),
                gain_db: if self.second {
                    0.0
                } else {
                    p("filter_gain", 0.0)
                },
                bandwidth: p("filter_bandwidth", 3.0),
            },
            self.sample_rate,
        )
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        for frame in frames {
            let dry = [f64::from(frame[0]), f64::from(frame[1])];
            let mut input = [0.0; 2];
            for channel in 0..2 {
                input[channel] = self.pre_delay[channel].read(self.pre_samples);
                self.pre_delay[channel].write(dry[channel]);
            }
            let small = if self.second {
                [0.0; 2]
            } else {
                self.small.process(input)
            };
            let large = self.large.process(input);
            let mut wet = [[
                (small[0] * (1.0 - self.large_mix) + large[0] * self.large_mix) as f32,
                (small[1] * (1.0 - self.large_mix) + large[1] * self.large_mix) as f32,
            ]];
            self.filter.process(&mut wet);
            for channel in 0..2 {
                frame[channel] = ((dry[channel] * self.dry + f64::from(wet[0][channel]) * self.wet)
                    * self.output) as f32;
            }
        }
    }
}
