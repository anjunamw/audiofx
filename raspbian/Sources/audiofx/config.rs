use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

pub const EFFECT_TYPES: &[&str] = &[
    "auto_gain",
    "high_pass",
    "low_pass",
    "bass_mono",
    "tube_warmth",
    "band_pass_filter",
    "high_shelf_filter",
    "low_shelf_filter",
    "multiband_compressor",
    "true_multiband_compressor",
    "parametric_eq",
    "nband_eq",
    "graphic_eq",
    "filter",
    "dynamics_processor",
    "delay",
    "sample_delay",
    "pitch",
    "reverb",
    "reverb2",
    "stereo_width",
    "sound_isolation",
    "peak_limiter",
];
pub const EQ_TYPES: &[&str] = &[
    "parametric",
    "low_pass",
    "high_pass",
    "resonant_low_pass",
    "resonant_high_pass",
    "band_pass",
    "band_stop",
    "low_shelf",
    "high_shelf",
    "resonant_low_shelf",
    "resonant_high_shelf",
];
const FALLBACK_ORDER: &[&str] = &[
    "auto_gain",
    "high_pass",
    "low_pass",
    "preamp",
    "bass_mono",
    "tube_warmth",
    "eq",
    "band_pass_filter",
    "high_shelf_filter",
    "low_shelf_filter",
    "multiband_compressor",
    "parametric_eq",
    "nband_eq",
    "graphic_eq",
    "filter",
    "dynamics_processor",
    "delay",
    "sample_delay",
    "pitch",
    "reverb",
    "reverb2",
    "stereo_width",
    "sound_isolation",
    "peak_limiter",
];

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct ConfigError(pub String);

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Device {
    pub input: String,
    pub output: String,
    #[serde(default)]
    pub mic: Option<String>,
    #[serde(default = "default_sample_rate")]
    pub sample_rate: f64,
    #[serde(default = "default_bit_depth")]
    pub bit_depth: f64,
    #[serde(default = "default_buffer_size")]
    pub buffer_size: f64,
    #[serde(default = "default_monitor_rate")]
    pub monitor_rate: f64,
    #[serde(default = "default_peak_hold")]
    pub peak_hold_ms: f64,
}

fn default_sample_rate() -> f64 {
    48_000.0
}
fn default_bit_depth() -> f64 {
    32.0
}
fn default_buffer_size() -> f64 {
    512.0
}
fn default_monitor_rate() -> f64 {
    1.0 / 120.0
}
fn default_peak_hold() -> f64 {
    1_500.0
}
fn default_frequency() -> f64 {
    1_000.0
}
fn one() -> f64 {
    1.0
}
fn enabled() -> bool {
    true
}
fn parametric() -> String {
    "parametric".to_owned()
}
fn default_amount() -> f64 {
    100.0
}
fn default_attack() -> f64 {
    20.0
}
fn default_release() -> f64 {
    250.0
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
pub struct Preamp {
    #[serde(default)]
    pub gain_db: f64,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct EqBand {
    #[serde(default = "parametric", rename = "type")]
    pub filter_type: String,
    #[serde(default = "default_frequency")]
    pub frequency: f64,
    #[serde(default)]
    pub gain_db: f64,
    #[serde(default = "one")]
    pub bandwidth: f64,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
pub struct Equalizer {
    #[serde(default)]
    pub band: Vec<EqBand>,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Effect {
    #[serde(default = "enabled")]
    pub enabled: bool,
    #[serde(default)]
    pub pre_gain_db: f64,
    #[serde(default, rename = "type")]
    pub effect_type: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(flatten)]
    pub parameters: BTreeMap<String, f64>,
}

impl Effect {
    pub fn type_id<'a>(&'a self, instance_id: &'a str) -> &'a str {
        self.effect_type.as_deref().unwrap_or(instance_id)
    }
    pub fn parameter(&self, key: &str, default: f64) -> f64 {
        self.parameters.get(key).copied().unwrap_or(default)
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Sidechain {
    pub source: String,
    pub target: String,
    pub parameter: String,
    #[serde(default)]
    pub source_metric: String,
    #[serde(default = "default_amount")]
    pub amount_percent: f64,
    #[serde(default = "default_attack")]
    pub attack_ms: f64,
    #[serde(default = "default_release")]
    pub release_ms: f64,
    #[serde(default)]
    pub invert: bool,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Config {
    pub device: Device,
    pub preamp: Preamp,
    #[serde(default)]
    pub eq: Equalizer,
    #[serde(default)]
    pub effects: BTreeMap<String, Effect>,
    #[serde(default)]
    pub order: Option<BTreeMap<String, String>>,
    #[serde(default)]
    pub sidechain: Vec<Sidechain>,
    #[serde(default)]
    pub ui: BTreeMap<String, toml::Value>,
}

fn require(condition: bool, message: impl Into<String>) -> Result<(), ConfigError> {
    if condition {
        Ok(())
    } else {
        Err(ConfigError(message.into()))
    }
}

pub fn safe_identifier(value: &str) -> bool {
    !value.is_empty()
        && value
            .chars()
            .all(|c| c.is_alphanumeric() || c == '_' || c == '-')
}

impl Config {
    pub fn parse(source: &str) -> Result<Self, ConfigError> {
        let mut config: Self =
            toml::from_str(source).map_err(|error| ConfigError(error.to_string()))?;
        config.migrate();
        config.validate()?;
        Ok(config)
    }

    pub fn processing_order(&self) -> Result<Vec<String>, ConfigError> {
        let Some(order) = &self.order else {
            return Ok(FALLBACK_ORDER.iter().map(|id| (*id).to_owned()).collect());
        };
        let mut indexed = Vec::with_capacity(order.len());
        for (position, id) in order {
            let index = position.parse::<u64>().map_err(|_| {
                ConfigError(format!(
                    "order.{position}: expected a non-negative integer position"
                ))
            })?;
            require(
                !id.is_empty(),
                format!("order.{position}: expected a non-empty stage identifier"),
            )?;
            indexed.push((index, id.clone()));
        }
        indexed.sort_by_key(|entry| entry.0);
        let names: Vec<String> = indexed.into_iter().map(|entry| entry.1).collect();
        require(
            names.iter().collect::<BTreeSet<_>>().len() == names.len(),
            "order: each stage appears at most once",
        )?;
        Ok(names)
    }

    pub fn monitor_interval(&self) -> std::time::Duration {
        std::time::Duration::from_secs_f64(self.device.monitor_rate.clamp(0.1, 1.0))
    }

    fn migrate(&mut self) {
        for (key, value) in [
            ("columns", 2.0),
            ("xy_gain", 1.0),
            ("xy_decay", 0.88),
            ("xy_beam_fade", 0.02),
            ("xy_beam", 1.6),
            ("xy_intensity", 0.35),
            ("xy_samples", 2048.0),
            ("spectrum_decay_db", 2.2),
            ("spectrum_peak_decay_db", 0.35),
            ("vfd_bars", 64.0),
        ] {
            self.ui
                .entry(key.to_owned())
                .or_insert(toml::Value::Float(value));
        }
        for (key, value) in [
            ("accent_coral", "#ff5d8a"),
            ("accent_yellow", "#7eb6ff"),
            ("accent_teal", "#2ee6c8"),
            ("accent_charcoal", "#0a0c14"),
            ("accent_off_white", "#c5d2e8"),
            ("multiband_meter_low", "#4d7cff"),
            ("multiband_meter_mid", "#2ee6c8"),
            ("multiband_meter_high", "#ff5d8a"),
            ("xy_trail_color", "#3dff6a"),
            ("xy_beam_color", "#4d9fff"),
            ("vfd_bar_color", "#7cffc8"),
            ("vfd_peak_color", "#f2fff8"),
        ] {
            self.ui
                .entry(key.to_owned())
                .or_insert_with(|| toml::Value::String(value.to_owned()));
        }
        for key in ["xy_connect", "xy_auto_gain"] {
            self.ui
                .entry(key.to_owned())
                .or_insert(toml::Value::Boolean(false));
        }
        for (id, effect) in &mut self.effects {
            let effect_type = effect.type_id(id).to_owned();
            let p = &mut effect.parameters;
            match effect_type.as_str() {
                "auto_gain" => {
                    if let Some(value) = p.remove("guard_ceiling_db") {
                        p.entry("maximum_db".to_owned()).or_insert(value);
                    }
                    if let Some(value) = p.get("target_db").copied() {
                        p.entry("mean_db".to_owned()).or_insert(value);
                    }
                    if let Some(value) = p.remove("pid_kp") {
                        p.entry("speed".to_owned()).or_insert(value);
                    }
                    p.remove("pid_ki");
                    p.remove("pid_kd");
                    p.entry("averaging_time".to_owned()).or_insert(3.0);
                }
                "stereo_width" => {
                    if let Some(value) = p.remove("bass_mono_frequency") {
                        p.entry("enhancement_low_hz".to_owned()).or_insert(value);
                    }
                    p.entry("enhancement_high_hz".to_owned())
                        .or_insert(20_000.0);
                    p.entry("speed".to_owned()).or_insert(0.2);
                }
                "true_multiband_compressor"
                    if (1..=3).any(|i| p.contains_key(&format!("crossover_{i}"))) =>
                {
                    let c1 = p.remove("crossover_1").unwrap_or(120.0);
                    let c2 = p.remove("crossover_2").unwrap_or(900.0);
                    let c3 = p.remove("crossover_3").unwrap_or(4_000.0);
                    p.entry("band_count".to_owned()).or_insert(4.0);
                    for (index, (start, end)) in [(20.0, c1), (c1, c2), (c2, c3), (c3, 20_000.0)]
                        .into_iter()
                        .enumerate()
                    {
                        p.entry(format!("start_{}", index + 1)).or_insert(start);
                        p.entry(format!("end_{}", index + 1)).or_insert(end);
                    }
                }
                _ => {}
            }
            effect.name = effect
                .name
                .take()
                .map(|name| name.trim().to_owned())
                .filter(|name| !name.is_empty());
        }
        for route in &mut self.sidechain {
            if route.source_metric.is_empty() {
                let kind = self
                    .effects
                    .get(&route.source)
                    .map(|effect| effect.type_id(&route.source))
                    .unwrap_or(&route.source);
                route.source_metric = match kind {
                    "auto_gain" => "automatic_gain_db",
                    "multiband_compressor"
                    | "true_multiband_compressor"
                    | "dynamics_processor"
                    | "peak_limiter" => "gain_reduction_db",
                    _ => "stage_delta_db",
                }
                .to_owned();
            }
        }
    }

    fn validate(&self) -> Result<(), ConfigError> {
        let d = &self.device;
        require(
            d.sample_rate.is_finite() && d.sample_rate > 0.0,
            "device.sample_rate: expected a positive finite number",
        )?;
        require(
            [16.0, 24.0, 32.0].contains(&d.bit_depth),
            "device.bit_depth: expected 16, 24, or 32",
        )?;
        require(
            d.buffer_size.is_finite()
                && d.buffer_size.fract() == 0.0
                && (1.0..=f64::from(u32::MAX)).contains(&d.buffer_size),
            "device.buffer_size: expected a positive whole number",
        )?;
        require(
            d.monitor_rate.is_finite() && d.monitor_rate > 0.0,
            "device.monitor_rate: expected a positive finite interval",
        )?;
        require(
            d.peak_hold_ms.is_finite() && d.peak_hold_ms >= 0.0,
            "device.peak_hold_ms: expected a non-negative finite duration",
        )?;
        require(
            self.preamp.gain_db.is_finite(),
            "preamp.gain_db: expected a finite number",
        )?;
        for (index, band) in self.eq.band.iter().enumerate() {
            require(
                EQ_TYPES.contains(&band.filter_type.as_str()),
                format!("eq.band[{index}].type: unknown filter"),
            )?;
            require(
                band.frequency.is_finite() && band.frequency > 0.0,
                format!("eq.band[{index}].frequency: expected a positive finite frequency"),
            )?;
            require(
                band.bandwidth.is_finite() && band.bandwidth > 0.0,
                format!("eq.band[{index}].bandwidth: expected a positive finite bandwidth"),
            )?;
            require(
                band.gain_db.is_finite(),
                format!("eq.band[{index}].gain_db: expected a finite number"),
            )?;
        }
        for (id, effect) in &self.effects {
            require(
                safe_identifier(id),
                format!("effects.{id}: invalid instance identifier"),
            )?;
            require(
                safe_identifier(effect.type_id(id)),
                format!("effects.{id}.type: invalid effect identifier"),
            )?;
            require(
                effect.pre_gain_db.is_finite(),
                format!("effects.{id}.pre_gain_db: expected a finite number"),
            )?;
            for (key, value) in &effect.parameters {
                require(
                    value.is_finite(),
                    format!("effects.{id}.{key}: expected a finite number"),
                )?;
            }
        }
        self.processing_order()?;
        for (index, route) in self.sidechain.iter().enumerate() {
            for id in [&route.source, &route.target, &route.parameter] {
                require(
                    safe_identifier(id),
                    format!("sidechain[{index}]: invalid identifier {id}"),
                )?;
            }
            require(
                route.amount_percent == 0.0 || (1.0..=4_000.0).contains(&route.amount_percent),
                format!("sidechain[{index}].amount_percent: expected 0 or 1..4000"),
            )?;
            require(
                (0.1..=2_000.0).contains(&route.attack_ms),
                format!("sidechain[{index}].attack_ms: expected 0.1..2000"),
            )?;
            require(
                (1.0..=5_000.0).contains(&route.release_ms),
                format!("sidechain[{index}].release_ms: expected 1..5000"),
            )?;
            require(
                self.source_metric_available(route),
                format!("sidechain[{index}].source_metric: unavailable source metric"),
            )?;
        }
        Ok(())
    }

    fn source_metric_available(&self, route: &Sidechain) -> bool {
        let kind = self
            .effects
            .get(&route.source)
            .map(|effect| effect.type_id(&route.source))
            .unwrap_or(&route.source);
        match route.source_metric.as_str() {
            "stage_delta_db" | "output_rms_db" | "output_peak_db" => true,
            "automatic_gain_db" => kind == "auto_gain",
            "gain_reduction_db" => matches!(
                kind,
                "multiband_compressor"
                    | "true_multiband_compressor"
                    | "dynamics_processor"
                    | "peak_limiter"
            ),
            metric => {
                if let Some(parameter) = metric.strip_prefix("parameter:") {
                    return safe_identifier(parameter);
                }
                let count = match kind {
                    "true_multiband_compressor" => 8,
                    "multiband_compressor" => 4,
                    _ => 0,
                };
                (1..=count).any(|band| metric == format!("band_{band}_gain_reduction_db"))
            }
        }
    }
}
