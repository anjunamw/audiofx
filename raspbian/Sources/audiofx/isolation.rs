use crate::basic_effects::apple_parameter;
use crate::config::Effect;
use crate::filters::{Biquad, Frame};
use nnnoiseless::DenoiseState;
use std::collections::VecDeque;

const MODEL_RATE: f64 = 48_000.0;
const MODEL_FRAMES: usize = DenoiseState::FRAME_SIZE;

pub struct SoundIsolation {
    models: [Box<DenoiseState<'static>>; 2],
    refinement: [Box<DenoiseState<'static>>; 2],
    input: [[f32; MODEL_FRAMES]; 2],
    output: [[f32; MODEL_FRAMES]; 2],
    scratch: [f32; MODEL_FRAMES],
    input_index: usize,
    input_phase: f64,
    output_phase: f64,
    previous: [f64; 2],
    previous_output: Frame,
    low_pass: [Biquad; 3],
    queued: VecDeque<Frame>,
    dry: VecDeque<Frame>,
    sample_rate: f64,
    mix: f64,
    quality: bool,
    processed_blocks: usize,
}

impl SoundIsolation {
    pub fn new(effect: &Effect, sample_rate: f64) -> Self {
        let quality = apple_parameter(effect, "sound_to_isolate", 1.0) < 0.5;
        let latency = (sample_rate * if quality { 0.03 } else { 0.02 }).ceil() as usize;
        Self {
            models: [DenoiseState::new(), DenoiseState::new()],
            refinement: [DenoiseState::new(), DenoiseState::new()],
            input: [[0.0; MODEL_FRAMES]; 2],
            output: [[0.0; MODEL_FRAMES]; 2],
            scratch: [0.0; MODEL_FRAMES],
            input_index: 0,
            input_phase: 0.0,
            output_phase: 0.0,
            previous: [0.0; 2],
            previous_output: [0.0; 2],
            low_pass: [Biquad::low_pass(20_000.0_f64.min(sample_rate * 0.45), sample_rate); 3],
            queued: VecDeque::from(vec![[0.0; 2]; latency]),
            dry: VecDeque::from(vec![[0.0; 2]; latency]),
            sample_rate,
            mix: apple_parameter(effect, "wet_dry_mix", 100.0).clamp(-100.0, 100.0) / 100.0,
            quality,
            processed_blocks: 0,
        }
    }

    pub fn update(&mut self, effect: &Effect) {
        let quality = apple_parameter(effect, "sound_to_isolate", 1.0) < 0.5;
        if quality != self.quality {
            *self = Self::new(effect, self.sample_rate);
        } else {
            self.mix = apple_parameter(effect, "wet_dry_mix", 100.0).clamp(-100.0, 100.0) / 100.0;
        }
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        for frame in frames {
            let dry = *frame;
            let mut filtered = [f64::from(frame[0]), f64::from(frame[1])];
            for filter in &mut self.low_pass {
                filtered = filter.process(filtered);
            }
            let ratio = MODEL_RATE / self.sample_rate;
            self.input_phase += ratio;
            while self.input_phase >= 1.0 {
                self.input_phase -= 1.0;
                let fraction = (1.0 - self.input_phase / ratio).clamp(0.0, 1.0);
                for (channel, sample) in filtered.iter().enumerate() {
                    self.input[channel][self.input_index] =
                        ((self.previous[channel] + fraction * (sample - self.previous[channel]))
                            * 32768.0) as f32;
                }
                self.input_index += 1;
                if self.input_index == MODEL_FRAMES {
                    self.denoise();
                    self.input_index = 0;
                }
            }
            self.previous = filtered;
            self.dry.push_back(dry);
            let aligned = self.dry.pop_front().unwrap_or([0.0; 2]);
            let wet = self.queued.pop_front().unwrap_or([0.0; 2]);
            for channel in 0..2 {
                frame[channel] = if self.mix >= 0.0 {
                    (f64::from(aligned[channel]) * (1.0 - self.mix)
                        + f64::from(wet[channel]) * self.mix) as f32
                } else {
                    (f64::from(aligned[channel]) + f64::from(wet[channel]) * self.mix) as f32
                };
            }
        }
    }

    fn denoise(&mut self) {
        for channel in 0..2 {
            self.models[channel].process_frame(&mut self.output[channel], &self.input[channel]);
            if self.quality {
                self.refinement[channel].process_frame(&mut self.scratch, &self.output[channel]);
                self.output[channel].copy_from_slice(&self.scratch);
            }
        }
        self.processed_blocks += 1;
        let warmup = if self.quality { 2 } else { 1 };
        if self.processed_blocks <= warmup {
            return;
        }
        let ratio = self.sample_rate / MODEL_RATE;
        for index in 0..MODEL_FRAMES {
            let current = [
                self.output[0][index] / 32768.0,
                self.output[1][index] / 32768.0,
            ];
            self.output_phase += ratio;
            while self.output_phase >= 1.0 {
                self.output_phase -= 1.0;
                let fraction = (1.0 - self.output_phase / ratio).clamp(0.0, 1.0) as f32;
                self.queued.push_back([
                    self.previous_output[0] + fraction * (current[0] - self.previous_output[0]),
                    self.previous_output[1] + fraction * (current[1] - self.previous_output[1]),
                ]);
            }
            self.previous_output = current;
        }
    }
}
