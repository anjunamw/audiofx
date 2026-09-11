use crate::catalog;
use crate::config::{ConfigError, EFFECT_TYPES};
use crate::document::{Document, PathPart};
use crate::graph::Graph;
use crate::host_audio::{HostAudio, Routing};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;

pub struct Application {
    pub audio: HostAudio,
    document: Document,
    path: PathBuf,
    saved: String,
    pub routing: Routing,
}

#[derive(Deserialize)]
pub struct Edit {
    pub path: Vec<PathPart>,
    pub value: Value,
}

impl Application {
    pub fn action(&mut self, value: Value) -> Result<(), ConfigError> {
        let mut candidate = self.document.clone();
        let action = value
            .get("action")
            .and_then(Value::as_str)
            .ok_or_else(|| ConfigError("An action is required".to_owned()))?;
        if action == "add_route" {
            candidate.add_route(
                &serde_json::from_value(
                    value
                        .get("route")
                        .cloned()
                        .ok_or_else(|| ConfigError("A route is required".to_owned()))?,
                )
                .map_err(|error| ConfigError(error.to_string()))?,
            )?;
        } else {
            let id = value.get("id").and_then(Value::as_str).unwrap_or("");
            let index = value.get("index").and_then(Value::as_u64).unwrap_or(0) as usize;
            let order: Vec<String> =
                serde_json::from_value(value.get("order").cloned().unwrap_or(json!([])))
                    .map_err(|error| ConfigError(error.to_string()))?;
            candidate.action(action, id, index, &order)?;
        }
        self.apply(candidate)
    }
    pub fn open(path: PathBuf, routing: Routing) -> Result<Self, ConfigError> {
        let routing_path = path.with_file_name("routing.toml");
        let routing = if routing_path.exists() {
            toml::from_str(
                &fs::read_to_string(&routing_path)
                    .map_err(|error| ConfigError(error.to_string()))?,
            )
            .map_err(|error| ConfigError(format!("Invalid saved routing: {error}")))?
        } else {
            routing
        };
        let source = fs::read_to_string(&path)
            .map_err(|error| ConfigError(format!("{}: {error}", path.display())))?;
        let document = Document::parse(&source)?;
        let effective = routing.processing_config(&document.config)?;
        if effective.device.sample_rate != document.config.device.sample_rate {
            tracing::info!(requested_hz = document.config.device.sample_rate, processing_hz = effective.device.sample_rate, output = %routing.output, "Native output sample rate limited");
        }
        let audio = HostAudio::new(Graph::new(effective)?);
        Ok(Self {
            audio,
            document,
            path,
            saved: source,
            routing,
        })
    }

    pub fn configuration(&self) -> Result<Value, ConfigError> {
        let catalog: BTreeMap<&str, Vec<catalog::Parameter>> = EFFECT_TYPES
            .iter()
            .map(|kind| (*kind, catalog::parameters(kind)))
            .collect();
        let effective = self.routing.processing_config(&self.document.config)?;
        Ok(
            json!({"config": self.document.config, "effective_sample_rate": effective.device.sample_rate, "sample_rate_limit": self.routing.sample_rate_limit()?, "source": self.document.source(), "dirty": self.document.source() != self.saved, "filename": self.path.file_name().and_then(|name| name.to_str()).unwrap_or("config.toml"), "routing": self.routing, "catalog": catalog}),
        )
    }

    pub fn state(&self) -> Result<Value, ConfigError> {
        let mut snapshot = self.audio.snapshot()?;
        let samples = self
            .document
            .config
            .ui
            .get("xy_samples")
            .and_then(|value| {
                value
                    .as_float()
                    .or_else(|| value.as_integer().map(|value| value as f64))
            })
            .filter(|value| value.is_finite())
            .unwrap_or(2048.0)
            .clamp(16.0, 8192.0) as usize;
        if snapshot.before.len() > samples {
            snapshot.before.drain(..snapshot.before.len() - samples);
        }
        if snapshot.after.len() > samples {
            snapshot.after.drain(..snapshot.after.len() - samples);
        }
        Ok(
            json!({"running": self.audio.running(), "monitoring_only": self.audio.monitoring_only(), "error": self.audio.error(), "snapshot": snapshot, "dirty": self.document.source() != self.saved}),
        )
    }

    pub fn source(&self) -> String {
        self.document.source()
    }
    pub fn edit(&mut self, edit: Edit) -> Result<(), ConfigError> {
        let mut candidate = self.document.clone();
        candidate.set(&edit.path, &edit.value)?;
        self.apply(candidate)
    }
    pub fn import(&mut self, source: &str) -> Result<(), ConfigError> {
        self.apply(Document::parse(source)?)
    }

    fn apply(&mut self, candidate: Document) -> Result<(), ConfigError> {
        let previous = self
            .routing
            .processing_config(&self.document.config)?
            .device;
        let effective = self.routing.processing_config(&candidate.config)?;
        let next = &effective.device;
        let route_change = previous.sample_rate != next.sample_rate
            || previous.bit_depth != next.bit_depth
            || previous.buffer_size != next.buffer_size;
        let graph = Graph::new(effective)?;
        let restart = route_change && self.audio.running();
        if restart {
            self.audio.stop()?;
        }
        self.audio
            .graph
            .lock()
            .map_err(|error| ConfigError(error.to_string()))?
            .adopt(graph)?;
        self.document = candidate;
        if restart {
            self.audio.start(&self.routing)?;
        }
        Ok(())
    }

    pub fn select_analysis(&mut self, id: Option<&str>) -> Result<(), ConfigError> {
        self.audio
            .graph
            .lock()
            .map_err(|error| ConfigError(error.to_string()))?
            .select_analysis(id)
    }

    pub fn set_routing(&mut self, routing: Routing) -> Result<(), ConfigError> {
        if routing.input.is_empty()
            || routing.output.is_empty()
            || routing.input.contains('\0')
            || routing.output.contains('\0')
        {
            return Err(ConfigError(
                "Select valid ALSA input and output devices".to_owned(),
            ));
        }
        let graph = Graph::new(routing.processing_config(&self.document.config)?)?;
        let running = self.audio.running();
        if running {
            self.audio.stop()?;
        }
        self.routing = routing;
        self.audio
            .graph
            .lock()
            .map_err(|error| ConfigError(error.to_string()))?
            .adopt(graph)?;
        if running {
            self.audio.start(&self.routing)?;
        }
        let source =
            toml::to_string(&self.routing).map_err(|error| ConfigError(error.to_string()))?;
        let path = self.path.with_file_name("routing.toml");
        let staged = self.path.with_file_name("routing.save");
        fs::write(&staged, &source).map_err(|error| ConfigError(error.to_string()))?;
        fs::rename(&staged, &path).map_err(|error| ConfigError(error.to_string()))?;
        if fs::read_to_string(&path).map_err(|error| ConfigError(error.to_string()))? != source {
            return Err(ConfigError(
                "Saved routing did not match the selection".to_owned(),
            ));
        }
        Ok(())
    }

    pub fn save(&mut self) -> Result<(), ConfigError> {
        let current =
            fs::read_to_string(&self.path).map_err(|error| ConfigError(error.to_string()))?;
        if current != self.saved {
            return Err(ConfigError(
                "The configuration changed on disk. Reload it before saving.".to_owned(),
            ));
        }
        let source = self.document.source();
        Document::parse(&source)?;
        let stage_path = self
            .path
            .with_extension(format!("save-{}", std::process::id()));
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&stage_path)
            .map_err(|error| ConfigError(error.to_string()))?;
        let result = (|| -> std::io::Result<()> {
            file.set_permissions(fs::metadata(&self.path)?.permissions())?;
            file.write_all(source.as_bytes())?;
            file.sync_all()?;
            fs::rename(&stage_path, &self.path)?;
            Ok(())
        })();
        if let Err(error) = result {
            if stage_path.exists() {
                fs::remove_file(&stage_path).map_err(|cleanup| {
                    ConfigError(format!("Save failed: {error}; cleanup failed: {cleanup}"))
                })?;
            }
            return Err(ConfigError(error.to_string()));
        }
        self.saved =
            fs::read_to_string(&self.path).map_err(|error| ConfigError(error.to_string()))?;
        if self.saved != source {
            return Err(ConfigError(
                "The saved configuration did not match the draft".to_owned(),
            ));
        }
        Ok(())
    }

    pub fn reload(&mut self) -> Result<(), ConfigError> {
        let source =
            fs::read_to_string(&self.path).map_err(|error| ConfigError(error.to_string()))?;
        self.import(&source)?;
        self.saved = source;
        Ok(())
    }
}
