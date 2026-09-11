use crate::basic_effects::apple_parameter;
use crate::config::Effect;
use crate::filters::{Biquad, Frame};
use signalsmith_stretch::Stretch;
use std::collections::VecDeque;
use std::f64::consts::FRAC_PI_2;

pub struct Pitch {
    engine: Stretch,
    sample_rate: f64,
    settings: Effect,
    block: usize,
    interval: usize,
    input: Vec<f32>,
    output: Vec<f32>,
    dry_history: VecDeque<Frame>,
    low_history: VecDeque<Frame>,
    low_pass: Biquad,
    factor: f64,
    previous_energy: f64,
    transient_blend: f64,
}

impl Pitch {
    pub fn new(effect: &Effect, sample_rate: f64) -> Self {
        let (block, interval) = geometry(effect, sample_rate);
        let engine = Stretch::new(2, block, interval);
        let latency = engine.input_latency() + engine.output_latency();
        let mut result = Self {
            engine,
            sample_rate,
            settings: effect.clone(),
            block,
            interval,
            input: vec![0.0; 16384],
            output: vec![0.0; 16384],
            dry_history: VecDeque::from(vec![[0.0; 2]; latency]),
            low_history: VecDeque::from(vec![[0.0; 2]; latency]),
            low_pass: Biquad::low_pass(10.0, sample_rate),
            factor: 1.0,
            previous_energy: 0.0,
            transient_blend: 0.0,
        };
        result.update(effect);
        result
    }

    pub fn update(&mut self, effect: &Effect) {
        let (block, interval) = geometry(effect, self.sample_rate);
        if block != self.block || interval != self.interval {
            self.engine = Stretch::new(2, block, interval);
            self.block = block;
            self.interval = interval;
            self.dry_history = VecDeque::from(vec![
                [0.0; 2];
                self.engine.input_latency()
                    + self.engine.output_latency()
            ]);
            self.low_history = VecDeque::from(vec![
                [0.0; 2];
                self.engine.input_latency()
                    + self.engine.output_latency()
            ]);
        }
        self.low_pass.set_low_pass(
            apple_parameter(effect, "selection_freq", 10.0),
            self.sample_rate,
        );
        self.settings.clone_from(effect);
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        for chunk in frames.chunks_mut(8192) {
            let p = |key: &str, default| apple_parameter(&self.settings, key, default);
            let target = 2.0_f64.powf(p("pitch", 0.0) / 1200.0);
            let duration = chunk.len() as f64 / self.sample_rate;
            let smooth = 0.001 + p("smoothness", 50.0) * 0.0005;
            self.factor += (1.0 - (-duration / smooth).exp()) * (target - self.factor);
            let energy = chunk
                .iter()
                .flatten()
                .map(|sample| f64::from(*sample).powi(2))
                .sum::<f64>()
                / (chunk.len() * 2) as f64;
            let ratio = (energy + 1e-10) / (self.previous_energy + 1e-10);
            let flux = ((ratio - p("trigger_threshold_2", 1.15))
                / (p("trigger_threshold_1", 1.75) - 1.0).max(0.01))
            .max(0.0);
            let quiet_weight =
                (p("quiet_enhance", 10.0) / 10.0) / (1.0 + energy * p("loud_aggr_k", 10.0));
            let reset = (flux * p("reset_scale", 1.0) * quiet_weight)
                .powf(p("reset_power", 1.5))
                .clamp(0.0, 1.0);
            let reset_threshold = p("hard_reset_threshold", 0.1);
            let weak = (energy.sqrt() / p("weak_threshold", 0.75).max(0.001)).clamp(0.0, 1.0);
            let onset = if p("peak_transients", 1.0) >= 0.5 && reset > reset_threshold {
                reset * p("hard_reset_amount", 50.0) / 100.0
                    * (1.0 - p("transient_follow", 0.0))
                    * weak
            } else {
                0.0
            };
            self.transient_blend += (1.0
                - (-duration / (0.005 + p("tightness", 50.0) * 0.0002)).exp())
                * (onset - self.transient_blend);
            self.previous_energy = energy;
            let limit = if p("peak_locking", 1.0) >= 0.5 {
                Some(
                    ((p("locking_threshold", 5.0)
                        * 1000.0
                        * (p("high_freq_enhance", 4.0) / 4.0).sqrt())
                    .min(self.sample_rate * 0.49)
                        / self.sample_rate) as f32,
                )
            } else {
                None
            };
            self.engine.set_transpose_factor(self.factor as f32, limit);
            let count = chunk.len() * 2;
            let partial = p("full_frequency", 1.0) < 0.5;
            for (frame, input) in chunk.iter().zip(self.input[..count].chunks_exact_mut(2)) {
                let low = self
                    .low_pass
                    .process([f64::from(frame[0]), f64::from(frame[1])]);
                self.low_history.push_back([low[0] as f32, low[1] as f32]);
                for channel in 0..2 {
                    input[channel] = if partial {
                        frame[channel] - low[channel] as f32
                    } else {
                        frame[channel]
                    };
                }
            }
            self.engine
                .process(&self.input[..count], &mut self.output[..count]);
            let mix =
                (p("effect_blend", 100.0) / 100.0).clamp(0.0, 1.0) * (1.0 - self.transient_blend);
            let dry_gain = (mix * FRAC_PI_2).cos();
            let wet_gain = (mix * FRAC_PI_2).sin();
            for (frame, wet) in chunk.iter_mut().zip(self.output[..count].chunks_exact(2)) {
                self.dry_history.push_back(*frame);
                let dry = self.dry_history.pop_front().unwrap_or([0.0; 2]);
                let low = self.low_history.pop_front().unwrap_or([0.0; 2]);
                for channel in 0..2 {
                    let processed = if partial {
                        f64::from(wet[channel]) + f64::from(low[channel])
                    } else {
                        f64::from(wet[channel])
                    };
                    frame[channel] =
                        (f64::from(dry[channel]) * dry_gain + processed * wet_gain) as f32;
                }
            }
        }
    }
}

fn geometry(effect: &Effect, sample_rate: f64) -> (usize, usize) {
    let analysis = apple_parameter(effect, "analysis_size", 60.0).clamp(20.0, 120.0);
    let window = apple_parameter(effect, "analysis_window", 4.0).clamp(2.0, 20.0);
    let block =
        ((analysis * 0.001 * sample_rate * (window / 4.0).sqrt()) as usize).clamp(128, 131072);
    let overlap = 4 + 2 * apple_parameter(effect, "overlap", 2.0).clamp(0.0, 10.0) as usize;
    let synthesis = apple_parameter(effect, "resynth_window", 2.0).clamp(0.0, 7.0) as usize;
    let divisor = overlap + synthesis.saturating_sub(2);
    (block, (block / divisor).max(16))
}
