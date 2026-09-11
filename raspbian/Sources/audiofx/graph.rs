use crate::config::{Config, ConfigError, Sidechain};
use crate::filters::Frame;
use crate::stage::{Levels, Stage, StageMeters};
use serde::Serialize;
use std::collections::VecDeque;
use std::time::Instant;

const SIDECHAIN_INTERVAL: f64 = 1.0 / 120.0;
const ANALYSIS_FRAMES: usize = 8192;

#[derive(Clone, Debug, PartialEq)]
enum Source {
    Parameter(usize),
    Meter(String),
}

#[derive(Clone, Debug)]
struct Route {
    source_stage: usize,
    source: Source,
    target_stage: usize,
    target_parameter: usize,
    amount: f64,
    attack: f64,
    release: f64,
    smoothed: f64,
    current: f64,
}

#[derive(Clone, Debug, Serialize)]
pub struct Snapshot {
    pub stages: Vec<StageMeters>,
    pub input: Levels,
    pub output: Levels,
    pub sample_rate: f64,
    pub frames_processed: u64,
    pub output_clips: u64,
    pub processing_load: f64,
    pub analysis_stage: Option<String>,
    pub before: Vec<Frame>,
    pub after: Vec<Frame>,
}

pub struct Graph {
    pub config: Config,
    pub stages: Vec<Stage>,
    routes: Vec<Route>,
    elapsed: f64,
    input: Levels,
    output: Levels,
    frames_processed: u64,
    clips: u64,
    load: f64,
    selected: Option<usize>,
    before: VecDeque<Frame>,
    after: VecDeque<Frame>,
}

impl Graph {
    pub fn new(config: Config) -> Result<Self, ConfigError> {
        if !(8_000.0..=768_000.0).contains(&config.device.sample_rate) {
            return Err(ConfigError(
                "The audio runtime supports sample rates from 8000 through 768000 Hz".to_owned(),
            ));
        }
        let mut stages = Vec::new();
        for id in config.processing_order()? {
            if let Some(stage) = Stage::new(&id, &config)? {
                stages.push(stage);
            }
        }
        let routes = config
            .sidechain
            .iter()
            .filter(|route| {
                !config
                    .effects
                    .get(&route.source)
                    .is_some_and(|effect| !effect.enabled)
                    && !config
                        .effects
                        .get(&route.target)
                        .is_some_and(|effect| !effect.enabled)
            })
            .map(|route| compile_route(route, &stages))
            .collect::<Result<Vec<_>, ConfigError>>()?;
        Ok(Self {
            config,
            stages,
            routes,
            elapsed: 0.0,
            input: Levels::default(),
            output: Levels::default(),
            frames_processed: 0,
            clips: 0,
            load: 0.0,
            selected: None,
            before: VecDeque::with_capacity(ANALYSIS_FRAMES),
            after: VecDeque::with_capacity(ANALYSIS_FRAMES),
        })
    }

    pub fn apply_config(&mut self, config: Config) -> Result<(), ConfigError> {
        self.adopt(Self::new(config)?)
    }

    pub fn adopt(&mut self, mut candidate: Self) -> Result<(), ConfigError> {
        let same_topology = self.config.device.sample_rate == candidate.config.device.sample_rate
            && self.stages.len() == candidate.stages.len()
            && self
                .stages
                .iter()
                .zip(&candidate.stages)
                .all(|(active, next)| {
                    active.id == next.id
                        && active.kind == next.kind
                        && active.controls.len() == next.controls.len()
                });
        if same_topology {
            for (active, next) in self.stages.iter_mut().zip(&candidate.stages) {
                active.name.clone_from(&next.name);
                active.baseline.clone_from(&next.baseline);
                active.values.clone_from(&next.baseline);
                active.apply_values()?;
            }
            for route in &mut candidate.routes {
                if let Some(previous) = self.routes.iter().find(|previous| {
                    previous.source_stage == route.source_stage
                        && previous.source == route.source
                        && previous.target_stage == route.target_stage
                        && previous.target_parameter == route.target_parameter
                }) {
                    route.smoothed = previous.smoothed;
                }
            }
            self.routes = candidate.routes;
            self.config = candidate.config;
        } else {
            let selected_id = self
                .selected
                .and_then(|index| self.stages.get(index))
                .map(|stage| stage.id.clone());
            candidate.selected =
                selected_id.and_then(|id| candidate.stages.iter().position(|stage| stage.id == id));
            candidate.frames_processed = self.frames_processed;
            candidate.clips = self.clips;
            *self = candidate;
        }
        Ok(())
    }

    pub fn select_analysis(&mut self, stage_id: Option<&str>) -> Result<(), ConfigError> {
        self.selected = match stage_id {
            Some(id) => Some(
                self.stages
                    .iter()
                    .position(|stage| stage.id == id)
                    .ok_or_else(|| ConfigError(format!("No active stage named {id}")))?,
            ),
            None => None,
        };
        self.before.clear();
        self.after.clear();
        Ok(())
    }

    pub fn process(&mut self, frames: &mut [Frame]) -> Result<(), ConfigError> {
        if frames.is_empty() {
            return Ok(());
        }
        if frames.iter().flatten().any(|sample| !sample.is_finite()) {
            return Err(ConfigError(
                "The audio input contains non-finite samples".to_owned(),
            ));
        }
        let started = Instant::now();
        let duration = frames.len() as f64 / self.config.device.sample_rate;
        self.elapsed += duration;
        if !self.routes.is_empty() && self.elapsed >= SIDECHAIN_INTERVAL {
            self.modulate()?;
        }
        self.input = Levels::measure(frames);
        for (index, stage) in self.stages.iter_mut().enumerate() {
            if self.selected == Some(index) {
                append_history(&mut self.before, frames);
            }
            stage.process(frames)?;
            if self.selected == Some(index) {
                append_history(&mut self.after, frames);
            }
        }
        self.output = Levels::measure(frames);
        self.clips += frames
            .iter()
            .filter(|frame| frame[0].abs() > 1.0 || frame[1].abs() > 1.0)
            .count() as u64;
        self.frames_processed += frames.len() as u64;
        let load = started.elapsed().as_secs_f64() / duration;
        self.load += 0.05 * (load - self.load);
        Ok(())
    }

    fn modulate(&mut self) -> Result<(), ConfigError> {
        for route in &mut self.routes {
            let stage = &self.stages[route.source_stage];
            route.current = match &route.source {
                Source::Parameter(index) => stage.values[*index],
                Source::Meter(metric) => stage.activity(metric),
            };
        }
        for stage in &mut self.stages {
            stage.values.clone_from(&stage.baseline);
        }
        for route in &mut self.routes {
            let increasing =
                route.current.abs() > route.smoothed.abs() || route.current * route.smoothed < 0.0;
            let tau = if increasing {
                route.attack
            } else {
                route.release
            };
            route.smoothed +=
                (1.0 - (-self.elapsed / tau).exp()) * (route.current - route.smoothed);
            self.stages[route.target_stage].values[route.target_parameter] +=
                route.smoothed * route.amount;
        }
        for stage in &mut self.stages {
            stage.apply_values()?;
        }
        self.elapsed = 0.0;
        Ok(())
    }

    pub fn snapshot(&self) -> Snapshot {
        Snapshot {
            stages: self.stages.iter().map(Stage::snapshot).collect(),
            input: self.input.clone(),
            output: self.output.clone(),
            sample_rate: self.config.device.sample_rate,
            frames_processed: self.frames_processed,
            output_clips: self.clips,
            processing_load: self.load,
            analysis_stage: self
                .selected
                .and_then(|index| self.stages.get(index))
                .map(|stage| stage.id.clone()),
            before: self.before.iter().copied().collect(),
            after: self.after.iter().copied().collect(),
        }
    }
}

fn append_history(history: &mut VecDeque<Frame>, frames: &[Frame]) {
    for frame in frames {
        if history.len() == ANALYSIS_FRAMES {
            history.pop_front();
        }
        history.push_back(*frame);
    }
}

fn compile_route(route: &Sidechain, stages: &[Stage]) -> Result<Route, ConfigError> {
    let source_stage = stages
        .iter()
        .position(|stage| stage.id == route.source)
        .ok_or_else(|| ConfigError(format!("Sidechain source {} is not active", route.source)))?;
    let target_stage = stages
        .iter()
        .position(|stage| stage.id == route.target)
        .ok_or_else(|| ConfigError(format!("Sidechain target {} is not active", route.target)))?;
    let source = if let Some(key) = route.source_metric.strip_prefix("parameter:") {
        Source::Parameter(parameter_index(&stages[source_stage], key)?)
    } else {
        Source::Meter(route.source_metric.clone())
    };
    let target_parameter = parameter_index(&stages[target_stage], &route.parameter)?;
    Ok(Route {
        source_stage,
        source,
        target_stage,
        target_parameter,
        amount: route.amount_percent / 100.0 * if route.invert { -1.0 } else { 1.0 },
        attack: route.attack_ms / 1000.0,
        release: route.release_ms / 1000.0,
        smoothed: 0.0,
        current: 0.0,
    })
}

fn parameter_index(stage: &Stage, key: &str) -> Result<usize, ConfigError> {
    let custom = matches!(
        stage.kind.as_str(),
        "preamp"
            | "eq"
            | "auto_gain"
            | "true_multiband_compressor"
            | "stereo_width"
            | "bass_mono"
            | "tube_warmth"
    );
    let normalized = if custom {
        key.to_owned()
    } else {
        key.replace(['-', '/', ' '], "_").to_lowercase()
    };
    let canonical = match normalized.as_str() {
        "wet_dry_mix" if stage.kind == "delay" => "dry_wet_mix",
        "lopass_cutoff" | "lowpass_cutoff" if stage.kind == "delay" => "lowpass_cutoff_frequency",
        "delay_frames" if stage.kind == "sample_delay" => "in_to_out_delay",
        _ => normalized.as_str(),
    };
    stage
        .controls
        .iter()
        .position(|parameter| parameter.key == canonical)
        .ok_or_else(|| ConfigError(format!("Unknown sidechain parameter {}.{key}", stage.id)))
}
