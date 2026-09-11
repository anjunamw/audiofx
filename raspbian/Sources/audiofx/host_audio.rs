use crate::config::{Config, ConfigError};
use crate::graph::{Graph, Snapshot};
use crate::pcm::PcmFormat;
use serde::{Deserialize, Serialize};
use std::io::{Read, Write};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};

pub const NATIVE_MAX_RATE: f64 = 192_000.0;
pub const ZERO2_MAX_RATE: f64 = 96_000.0;
pub const EXTERNAL_MAX_RATE: f64 = 768_000.0;
const BUFFER_PERIODS: u64 = 8;
const BCM2835_MIN_PERIOD_US: u64 = 10_000;

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Routing {
    pub input: String,
    pub output: String,
}

impl Default for Routing {
    fn default() -> Self {
        Self {
            input: "audiofx_airplay".to_owned(),
            output: "plughw:CARD=vc4hdmi0,DEV=0".to_owned(),
        }
    }
}

impl Routing {
    pub fn sample_rate_limit(&self) -> Result<f64, ConfigError> {
        let card = output_card(&self.output)?;
        let native = matches!(
            card.as_str(),
            "default" | "sysdefault" | "hdmi" | "Headphones"
        ) || card.starts_with("vc4hdmi")
            || card.starts_with("bcm2835");
        if native {
            native_rate_limit()
        } else {
            Ok(EXTERNAL_MAX_RATE)
        }
    }

    pub fn processing_config(&self, requested: &Config) -> Result<Config, ConfigError> {
        let mut effective = requested.clone();
        let limit = self.sample_rate_limit()?;
        if limit != EXTERNAL_MAX_RATE && effective.device.sample_rate > limit {
            effective.device.sample_rate = limit;
        }
        Ok(effective)
    }
}

fn native_rate_limit() -> Result<f64, ConfigError> {
    match std::fs::read_to_string("/proc/device-tree/model") {
        Ok(model) if model.starts_with("Raspberry Pi Zero 2 ") => Ok(ZERO2_MAX_RATE),
        Ok(_) => Ok(NATIVE_MAX_RATE),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(NATIVE_MAX_RATE),
        Err(error) => Err(ConfigError(format!(
            "Cannot identify Raspberry Pi model: {error}"
        ))),
    }
}

fn output_card(output: &str) -> Result<String, ConfigError> {
    let parameters = output.split_once(':').map_or(output, |parts| parts.1);
    let card = parameters
        .split(',')
        .find_map(|part| part.strip_prefix("CARD="))
        .unwrap_or_else(|| parameters.split(',').next().unwrap_or(parameters));
    if let Ok(index) = card.parse::<u32>() {
        return std::fs::read_to_string(format!("/proc/asound/card{index}/id"))
            .map(|id| id.trim().to_owned())
            .map_err(|error| ConfigError(format!("Cannot identify output card {index}: {error}")));
    }
    Ok(card.to_owned())
}

pub struct HostAudio {
    pub graph: Arc<Mutex<Graph>>,
    error: Arc<Mutex<Option<String>>>,
    stop: Arc<AtomicBool>,
    capture: Option<Child>,
    playback: Option<Child>,
    worker: Option<JoinHandle<()>>,
    monitoring_only: bool,
}

impl HostAudio {
    pub fn new(graph: Graph) -> Self {
        Self {
            graph: Arc::new(Mutex::new(graph)),
            error: Arc::new(Mutex::new(None)),
            stop: Arc::new(AtomicBool::new(false)),
            capture: None,
            playback: None,
            worker: None,
            monitoring_only: false,
        }
    }
    pub fn snapshot(&self) -> Result<Snapshot, ConfigError> {
        Ok(self
            .graph
            .lock()
            .map_err(|error| ConfigError(error.to_string()))?
            .snapshot())
    }
    pub fn running(&self) -> bool {
        self.worker
            .as_ref()
            .is_some_and(|worker| !worker.is_finished())
    }
    pub fn error(&self) -> Option<String> {
        match self.error.lock() {
            Ok(error) => error.clone(),
            Err(error) => Some(error.to_string()),
        }
    }

    pub fn monitoring_only(&self) -> bool {
        self.monitoring_only
    }

    pub fn refresh_output(&mut self, routing: &Routing) -> Result<(), ConfigError> {
        if self.worker.is_none() {
            return Ok(());
        }
        let disconnected = output_disconnected(&routing.output)?;
        if disconnected != self.monitoring_only || (!self.running() && disconnected) {
            self.stop()?;
            self.start(routing)?;
        }
        Ok(())
    }

    pub fn start(&mut self, routing: &Routing) -> Result<(), ConfigError> {
        if self.running() {
            return Ok(());
        }
        self.stop()?;
        self.monitoring_only = output_disconnected(&routing.output)?;
        let output_device = if self.monitoring_only {
            "null"
        } else {
            routing.output.as_str()
        };
        if self.monitoring_only {
            tracing::info!(output = %routing.output, "Output disconnected; AirPlay input and DSP monitoring remain active");
        }
        let config = self
            .graph
            .lock()
            .map_err(|error| ConfigError(error.to_string()))?
            .config
            .clone();
        let frames = config.device.buffer_size.clamp(64.0, 8192.0) as usize;
        let format = PcmFormat::from_bits(config.device.bit_depth)?;
        let rate = config.device.sample_rate.round().to_string();
        let period_us = (frames as f64 / config.device.sample_rate * 1_000_000.0).ceil() as u64;
        let period = period_us.to_string();
        let buffer = ((frames as f64 * BUFFER_PERIODS as f64 / config.device.sample_rate
            * 1_000_000.0)
            .ceil() as u64)
            .to_string();
        let card = output_card(output_device)?;
        let (playback_period, playback_buffer) = if card == "Headphones"
            || card.starts_with("bcm2835")
        {
            let period_us = period_us.max(BCM2835_MIN_PERIOD_US);
            let buffer_us = period_us * BUFFER_PERIODS;
            tracing::info!(output = %output_device, period_us, buffer_us, "Configured native output buffering");
            (period_us.to_string(), buffer_us.to_string())
        } else {
            (period.clone(), buffer.clone())
        };
        let mut capture = Command::new("arecord")
            .args([
                "-q",
                "-D",
                &routing.input,
                "-t",
                "raw",
                "-f",
                format.alsa_name(),
                "-c",
                "2",
                "-r",
                &rate,
                "--period-time",
                &period,
                "--buffer-time",
                &buffer,
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .map_err(|error| ConfigError(format!("Cannot start ALSA capture: {error}")))?;
        let playback = Command::new("aplay")
            .args([
                "-q",
                "-D",
                output_device,
                "-t",
                "raw",
                "-f",
                format.alsa_name(),
                "-c",
                "2",
                "-r",
                &rate,
                "--period-time",
                &playback_period,
                "--buffer-time",
                &playback_buffer,
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit())
            .spawn();
        let mut playback = match playback {
            Ok(playback) => playback,
            Err(error) => {
                capture.kill().map_err(|kill| {
                    ConfigError(format!(
                        "Playback failed: {error}; capture cleanup failed: {kill}"
                    ))
                })?;
                capture
                    .wait()
                    .map_err(|wait| ConfigError(wait.to_string()))?;
                return Err(ConfigError(format!("Cannot start ALSA playback: {error}")));
            }
        };
        let mut source = capture
            .stdout
            .take()
            .ok_or_else(|| ConfigError("Capture pipe is unavailable".to_owned()))?;
        let mut destination = playback
            .stdin
            .take()
            .ok_or_else(|| ConfigError("Playback pipe is unavailable".to_owned()))?;
        self.stop.store(false, Ordering::Release);
        *self
            .error
            .lock()
            .map_err(|error| ConfigError(error.to_string()))? = None;
        let stop = Arc::clone(&self.stop);
        let errors = Arc::clone(&self.error);
        let graph = Arc::clone(&self.graph);
        self.capture = Some(capture);
        self.playback = Some(playback);
        self.worker = Some(thread::spawn(move || {
            let result = stream_audio(&mut source, &mut destination, &graph, &stop, frames, format);
            if let Err(error) = result {
                if !stop.load(Ordering::Acquire) {
                    let message = error.to_string();
                    tracing::error!(error = %message, "Audio processing stopped");
                    match errors.lock() {
                        Ok(mut errors) => *errors = Some(message),
                        Err(poison) => {
                            tracing::error!(error = %poison, "Cannot publish audio failure")
                        }
                    }
                }
            }
        }));
        Ok(())
    }

    pub fn stop(&mut self) -> Result<(), ConfigError> {
        self.stop.store(true, Ordering::Release);
        for process in [&mut self.capture, &mut self.playback] {
            if let Some(mut child) = process.take() {
                if child
                    .try_wait()
                    .map_err(|error| ConfigError(error.to_string()))?
                    .is_none()
                {
                    child
                        .kill()
                        .map_err(|error| ConfigError(error.to_string()))?;
                }
                child
                    .wait()
                    .map_err(|error| ConfigError(error.to_string()))?;
            }
        }
        if let Some(worker) = self.worker.take() {
            worker
                .join()
                .map_err(|_| ConfigError("The audio worker terminated unexpectedly".to_owned()))?;
        }
        Ok(())
    }
}

impl Drop for HostAudio {
    fn drop(&mut self) {
        if let Err(error) = self.stop() {
            tracing::error!(error = %error, "Audio shutdown failed");
        }
    }
}

fn stream_audio(
    source: &mut impl Read,
    destination: &mut impl Write,
    graph: &Mutex<Graph>,
    stop: &AtomicBool,
    count: usize,
    format: PcmFormat,
) -> Result<(), ConfigError> {
    let mut bytes = vec![0_u8; count * 2 * format.sample_bytes()];
    let mut frames = vec![[0.0_f32; 2]; count];
    while !stop.load(Ordering::Acquire) {
        source
            .read_exact(&mut bytes)
            .map_err(|error| ConfigError(format!("ALSA capture ended: {error}")))?;
        format.decode(&bytes, &mut frames);
        graph
            .lock()
            .map_err(|error| ConfigError(error.to_string()))?
            .process(&mut frames)?;
        format.encode(&frames, &mut bytes);
        destination
            .write_all(&bytes)
            .map_err(|error| ConfigError(format!("ALSA playback ended: {error}")))?;
    }
    Ok(())
}

fn output_disconnected(output: &str) -> Result<bool, ConfigError> {
    let card = output_card(output)?;
    let connector = if matches!(card.as_str(), "vc4hdmi" | "vc4hdmi0") {
        Some("HDMI-A-1")
    } else if card == "vc4hdmi1" {
        Some("HDMI-A-2")
    } else {
        None
    };
    if let Some(connector) = connector {
        for entry in
            std::fs::read_dir("/sys/class/drm").map_err(|error| ConfigError(error.to_string()))?
        {
            let entry = entry.map_err(|error| ConfigError(error.to_string()))?;
            if entry.file_name().to_string_lossy().ends_with(connector) {
                return Ok(std::fs::read_to_string(entry.path().join("status"))
                    .map_err(|error| ConfigError(error.to_string()))?
                    .trim()
                    != "connected");
            }
        }
        return Ok(true);
    }
    if card == "UAC2Gadget" {
        for entry in
            std::fs::read_dir("/sys/class/udc").map_err(|error| ConfigError(error.to_string()))?
        {
            let entry = entry.map_err(|error| ConfigError(error.to_string()))?;
            if std::fs::read_to_string(entry.path().join("state"))
                .map_err(|error| ConfigError(error.to_string()))?
                .trim()
                == "configured"
            {
                return Ok(false);
            }
        }
        return Ok(true);
    }
    Ok(false)
}
