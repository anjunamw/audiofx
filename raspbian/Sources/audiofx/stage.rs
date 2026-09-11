use crate::auto_gain::AutoGain;
use crate::basic_effects::{Delay, PeakLimiter, filter_effect};
use crate::catalog::{Parameter, effective_parameter, parameters};
use crate::config::{Config, ConfigError, EFFECT_TYPES, EQ_TYPES, Effect, EqBand};
use crate::dynamics::{DynamicsProcessor, MultibandCompressor};
use crate::filters::{Equalizer, Frame, level_db, linear_gain};
use crate::isolation::SoundIsolation;
use crate::multiband::{BandMeters, TrueMultiband};
use crate::pitch::Pitch;
use crate::reverb::Reverb;
use crate::spatial::{BassMono, StereoWidth, TubeWarmth};
use serde::Serialize;
use std::collections::BTreeMap;

#[derive(Clone, Debug, Serialize)]
pub struct Levels {
    pub rms_db: [f64; 2],
    pub peak_db: [f64; 2],
}

impl Default for Levels {
    fn default() -> Self {
        Self {
            rms_db: [-120.0; 2],
            peak_db: [-120.0; 2],
        }
    }
}

impl Levels {
    pub fn measure(frames: &[Frame]) -> Self {
        if frames.is_empty() {
            return Self::default();
        }
        let mut energy = [0.0; 2];
        let mut peak = [0.0_f64; 2];
        for frame in frames {
            for channel in 0..2 {
                let sample = f64::from(frame[channel]);
                energy[channel] += sample * sample;
                peak[channel] = peak[channel].max(sample.abs());
            }
        }
        Self {
            rms_db: energy.map(|sum| level_db((sum / frames.len() as f64).sqrt())),
            peak_db: peak.map(level_db),
        }
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct StageMeters {
    pub id: String,
    pub name: String,
    pub input: Levels,
    pub output: Levels,
    pub change_db: f64,
    pub gain_reduction_db: f64,
    pub automatic_gain_db: f64,
    pub bands: Vec<BandMeters>,
    pub parameters: BTreeMap<String, f64>,
}

enum Node {
    Preamp(f64),
    Eq(Equalizer),
    AutoGain(AutoGain),
    BassMono(BassMono),
    StereoWidth(StereoWidth),
    TubeWarmth(TubeWarmth),
    TrueMultiband(TrueMultiband),
    Delay(Delay),
    PeakLimiter(PeakLimiter),
    Dynamics(DynamicsProcessor),
    Multiband(MultibandCompressor),
    Reverb(Box<Reverb>),
    Pitch(Pitch),
    Isolation(Box<SoundIsolation>),
}

pub struct Stage {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub controls: Vec<Parameter>,
    pub baseline: Vec<f64>,
    pub values: Vec<f64>,
    applied: Vec<f64>,
    effect: Effect,
    eq_bands: Vec<EqBand>,
    sample_rate: f64,
    node: Node,
    input: Levels,
    output: Levels,
}

impl Stage {
    pub fn new(id: &str, config: &Config) -> Result<Option<Self>, ConfigError> {
        let sample_rate = config.device.sample_rate;
        let pseudo = Effect {
            enabled: true,
            pre_gain_db: 0.0,
            effect_type: None,
            name: None,
            parameters: BTreeMap::new(),
        };
        let effect = if matches!(id, "preamp" | "eq") {
            &pseudo
        } else if let Some(effect) = config.effects.get(id) {
            effect
        } else if EFFECT_TYPES.contains(&id) {
            return Ok(None);
        } else {
            return Err(ConfigError(format!("Unknown processing stage {id}")));
        };
        if !effect.enabled {
            return Ok(None);
        }
        let kind = effect.type_id(id);
        let controls = if id == "preamp" {
            vec![control(
                "gain_db".to_owned(),
                -96.0,
                24.0,
                config.preamp.gain_db,
                "dB",
                false,
            )]
        } else if id == "eq" {
            config
                .eq
                .band
                .iter()
                .enumerate()
                .flat_map(|(index, band)| {
                    let number = index + 1;
                    let filter_index = EQ_TYPES
                        .iter()
                        .position(|kind| *kind == band.filter_type)
                        .unwrap_or(0) as f64;
                    [
                        control(
                            format!("band_{number}_frequency"),
                            5.0,
                            40_000.0,
                            band.frequency,
                            "Hz",
                            false,
                        ),
                        control(
                            format!("band_{number}_gain_db"),
                            -24.0,
                            24.0,
                            band.gain_db,
                            "dB",
                            false,
                        ),
                        control(
                            format!("band_{number}_bandwidth"),
                            0.05,
                            10.0,
                            band.bandwidth,
                            "oct",
                            false,
                        ),
                        control(
                            format!("band_{number}_filter_type"),
                            0.0,
                            10.0,
                            filter_index,
                            "integer",
                            true,
                        ),
                    ]
                })
                .collect()
        } else {
            parameters(kind)
        };
        let baseline: Vec<f64> = controls
            .iter()
            .map(|parameter| {
                if matches!(id, "preamp" | "eq") {
                    parameter.default
                } else {
                    effective_parameter(kind, effect, parameter)
                }
            })
            .collect();
        let mut normalized = effect.clone();
        for (parameter, value) in controls.iter().zip(&baseline) {
            if parameter.key == "pre_gain_db" {
                normalized.pre_gain_db = *value;
            } else {
                normalized.parameters.insert(parameter.key.clone(), *value);
            }
        }
        let node = match kind {
            "preamp" => Node::Preamp(linear_gain(config.preamp.gain_db)),
            "eq" => Node::Eq(Equalizer::new(&config.eq.band, 0.0, sample_rate)?),
            "auto_gain" => Node::AutoGain(AutoGain::new(&normalized, sample_rate)),
            "bass_mono" => Node::BassMono(BassMono::new(&normalized, sample_rate)),
            "stereo_width" => Node::StereoWidth(StereoWidth::new(&normalized, sample_rate)),
            "tube_warmth" => Node::TubeWarmth(TubeWarmth::new(&normalized, sample_rate)),
            "true_multiband_compressor" => {
                Node::TrueMultiband(TrueMultiband::new(&normalized, sample_rate)?)
            }
            "delay" => Node::Delay(Delay::new(&normalized, sample_rate, false)),
            "sample_delay" => Node::Delay(Delay::new(&normalized, sample_rate, true)),
            "peak_limiter" => Node::PeakLimiter(PeakLimiter::new(&normalized, sample_rate)),
            "dynamics_processor" => {
                Node::Dynamics(DynamicsProcessor::new(&normalized, sample_rate))
            }
            "multiband_compressor" => {
                Node::Multiband(MultibandCompressor::new(&normalized, sample_rate))
            }
            "reverb" => Node::Reverb(Box::new(Reverb::new(&normalized, sample_rate, false)?)),
            "reverb2" => Node::Reverb(Box::new(Reverb::new(&normalized, sample_rate, true)?)),
            "pitch" => Node::Pitch(Pitch::new(&normalized, sample_rate)),
            "sound_isolation" => {
                Node::Isolation(Box::new(SoundIsolation::new(&normalized, sample_rate)))
            }
            "high_pass" | "low_pass" | "band_pass_filter" | "high_shelf_filter"
            | "low_shelf_filter" | "parametric_eq" | "nband_eq" | "graphic_eq" | "filter" => {
                Node::Eq(filter_effect(kind, &normalized, sample_rate)?)
            }
            _ => {
                return Err(ConfigError(format!(
                    "No Linux processor is registered for {kind}"
                )));
            }
        };
        Ok(Some(Self {
            id: id.to_owned(),
            name: effect.name.clone().unwrap_or_else(|| id.replace('_', " ")),
            kind: kind.to_owned(),
            controls,
            applied: baseline.clone(),
            values: baseline.clone(),
            baseline,
            effect: normalized,
            eq_bands: config.eq.band.clone(),
            sample_rate,
            node,
            input: Levels::default(),
            output: Levels::default(),
        }))
    }

    pub fn apply_values(&mut self) -> Result<(), ConfigError> {
        for (parameter, value) in self.controls.iter().zip(&mut self.values) {
            *value = parameter.constrain(*value);
        }
        if self.values == self.applied {
            return Ok(());
        }
        if self.kind == "eq" {
            for (band, values) in self.eq_bands.iter_mut().zip(self.values.chunks_exact(4)) {
                band.frequency = values[0];
                band.gain_db = values[1];
                band.bandwidth = values[2];
                band.filter_type = EQ_TYPES[values[3] as usize].to_owned();
            }
        } else {
            for (parameter, value) in self.controls.iter().zip(&self.values) {
                if parameter.key == "pre_gain_db" {
                    self.effect.pre_gain_db = *value;
                } else {
                    self.effect.parameters.insert(parameter.key.clone(), *value);
                }
            }
        }
        match &mut self.node {
            Node::Preamp(gain) => *gain = linear_gain(self.values[0]),
            Node::Eq(eq) if self.kind == "eq" => {
                for (index, band) in self.eq_bands.iter().enumerate() {
                    eq.set_band(index, band, self.sample_rate)?;
                }
            }
            Node::Eq(eq) => *eq = filter_effect(&self.kind, &self.effect, self.sample_rate)?,
            Node::AutoGain(gain) => gain.update(&self.effect),
            Node::BassMono(bass) => bass.update(&self.effect),
            Node::StereoWidth(width) => width.update(&self.effect),
            Node::TubeWarmth(tube) => tube.update(&self.effect),
            Node::TrueMultiband(compressor) => compressor.apply_modulation(&self.effect),
            Node::Delay(delay) => delay.update(&self.effect),
            Node::PeakLimiter(limiter) => limiter.update(&self.effect),
            Node::Dynamics(processor) => processor.update(&self.effect),
            Node::Multiband(processor) => processor.update(&self.effect),
            Node::Reverb(processor) => processor.update(&self.effect)?,
            Node::Pitch(processor) => processor.update(&self.effect),
            Node::Isolation(processor) => processor.update(&self.effect),
        }
        self.applied.clone_from(&self.values);
        Ok(())
    }

    pub fn process(&mut self, frames: &mut [Frame]) -> Result<(), ConfigError> {
        self.input = Levels::measure(frames);
        if self.effect.pre_gain_db != 0.0 {
            let gain = linear_gain(self.effect.pre_gain_db) as f32;
            for sample in frames.iter_mut().flatten() {
                *sample *= gain;
            }
        }
        match &mut self.node {
            Node::Preamp(gain) => {
                for sample in frames.iter_mut().flatten() {
                    *sample *= *gain as f32;
                }
            }
            Node::Eq(eq) => eq.process(frames),
            Node::AutoGain(gain) => gain.process(frames),
            Node::BassMono(bass) => bass.process(frames),
            Node::StereoWidth(width) => width.process(frames),
            Node::TubeWarmth(tube) => tube.process(frames),
            Node::TrueMultiband(compressor) => compressor.process(frames),
            Node::Delay(delay) => delay.process(frames),
            Node::PeakLimiter(limiter) => limiter.process(frames),
            Node::Dynamics(processor) => processor.process(frames),
            Node::Multiband(processor) => processor.process(frames),
            Node::Reverb(processor) => processor.process(frames),
            Node::Pitch(processor) => processor.process(frames),
            Node::Isolation(processor) => processor.process(frames),
        }
        if frames.iter().flatten().any(|sample| !sample.is_finite()) {
            return Err(ConfigError(format!(
                "{} produced non-finite audio",
                self.id
            )));
        }
        self.output = Levels::measure(frames);
        Ok(())
    }

    pub fn activity(&self, metric: &str) -> f64 {
        match metric {
            "automatic_gain_db" => match &self.node {
                Node::AutoGain(gain) => gain.gain_db,
                _ => 0.0,
            },
            "gain_reduction_db" => match &self.node {
                Node::TrueMultiband(compressor) => compressor
                    .meters()
                    .map(|meter| meter.gain_reduction_db[0].min(meter.gain_reduction_db[1]))
                    .fold(0.0, f64::min),
                Node::PeakLimiter(limiter) => limiter.reduction_db,
                Node::Dynamics(processor) => {
                    processor.meters.gain_reduction_db[0].min(processor.meters.gain_reduction_db[1])
                }
                Node::Multiband(processor) => processor
                    .meters()
                    .map(|meter| meter.gain_reduction_db[0].min(meter.gain_reduction_db[1]))
                    .fold(0.0, f64::min),
                _ => 0.0,
            },
            "output_rms_db" => self.output.rms_db[0].max(self.output.rms_db[1]),
            "output_peak_db" => self.output.peak_db[0].max(self.output.peak_db[1]),
            "stage_delta_db" => {
                self.output.rms_db[0].max(self.output.rms_db[1])
                    - self.input.rms_db[0].max(self.input.rms_db[1])
            }
            _ => {
                if let Node::TrueMultiband(compressor) = &self.node {
                    compressor
                        .meters()
                        .enumerate()
                        .find_map(|(index, meter)| {
                            (metric == format!("band_{}_gain_reduction_db", index + 1)).then_some(
                                meter.gain_reduction_db[0].min(meter.gain_reduction_db[1]),
                            )
                        })
                        .unwrap_or(0.0)
                } else if let Node::Multiband(compressor) = &self.node {
                    compressor
                        .meters()
                        .enumerate()
                        .find_map(|(index, meter)| {
                            (metric == format!("band_{}_gain_reduction_db", index + 1)).then_some(
                                meter.gain_reduction_db[0].min(meter.gain_reduction_db[1]),
                            )
                        })
                        .unwrap_or(0.0)
                } else {
                    0.0
                }
            }
        }
    }

    pub fn snapshot(&self) -> StageMeters {
        StageMeters {
            id: self.id.clone(),
            name: self.name.clone(),
            input: self.input.clone(),
            output: self.output.clone(),
            change_db: self.activity("stage_delta_db"),
            gain_reduction_db: self.activity("gain_reduction_db"),
            automatic_gain_db: self.activity("automatic_gain_db"),
            bands: match &self.node {
                Node::TrueMultiband(compressor) => compressor.meters().cloned().collect(),
                Node::Multiband(compressor) => compressor.meters().cloned().collect(),
                _ => Vec::new(),
            },
            parameters: self
                .controls
                .iter()
                .zip(&self.values)
                .map(|(parameter, value)| (parameter.key.clone(), *value))
                .collect(),
        }
    }
}

fn control(
    key: String,
    minimum: f64,
    maximum: f64,
    default: f64,
    unit: &str,
    discrete: bool,
) -> Parameter {
    Parameter {
        key,
        minimum,
        maximum,
        default,
        unit: unit.to_owned(),
        discrete,
    }
}
