use crate::catalog;
use crate::config::EFFECT_TYPES;
use crate::config::{Config, ConfigError};
use serde::{Deserialize, Serialize};
use toml_edit::{ArrayOfTables, DocumentMut, Item, Table, Value};

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(untagged)]
pub enum PathPart {
    Key(String),
    Index(usize),
}

#[derive(Clone, Debug)]
pub struct Document {
    tree: DocumentMut,
    crlf: bool,
    pub config: Config,
}

impl Document {
    pub fn action(
        &mut self,
        action: &str,
        id: &str,
        index: usize,
        order: &[String],
    ) -> Result<(), ConfigError> {
        let mut candidate = self.tree.clone();
        let mut processing_order = self.config.processing_order()?;
        match action {
            "order" => processing_order = order.to_vec(),
            "add_effect" => {
                if !EFFECT_TYPES.contains(&id) {
                    return Err(ConfigError(format!("Unknown effect {id}")));
                }
                let effects = candidate
                    .as_table_mut()
                    .entry("effects")
                    .or_insert(Item::Table(Table::new()))
                    .as_table_mut()
                    .ok_or_else(|| ConfigError("effects must be a table".to_owned()))?;
                let mut name = id.to_owned();
                let mut suffix = 2;
                while effects.contains_key(&name) {
                    name = format!("{id}_{suffix}");
                    suffix += 1;
                }
                let mut effect = Table::new();
                effect["enabled"] = toml_edit::value(true);
                effect["type"] = toml_edit::value(id);
                for parameter in catalog::parameters(id) {
                    effect[&parameter.key] = toml_edit::value(parameter.default);
                }
                effects.insert(&name, Item::Table(effect));
                if !processing_order.contains(&name) {
                    processing_order.push(name);
                }
            }
            "remove_effect" => {
                if let Some(effects) = candidate.get_mut("effects").and_then(Item::as_table_mut) {
                    effects.remove(id);
                }
                processing_order.retain(|stage| stage != id);
                if let Some(routes) = candidate
                    .get_mut("sidechain")
                    .and_then(Item::as_array_of_tables_mut)
                {
                    routes.retain(|route| {
                        route.get("source").and_then(Item::as_str) != Some(id)
                            && route.get("target").and_then(Item::as_str) != Some(id)
                    });
                }
            }
            "add_eq" => {
                let eq = candidate
                    .as_table_mut()
                    .entry("eq")
                    .or_insert(Item::Table(Table::new()))
                    .as_table_mut()
                    .ok_or_else(|| ConfigError("eq must be a table".to_owned()))?;
                let bands = eq
                    .entry("band")
                    .or_insert(Item::ArrayOfTables(ArrayOfTables::new()))
                    .as_array_of_tables_mut()
                    .ok_or_else(|| ConfigError("eq.band must contain tables".to_owned()))?;
                let mut band = Table::new();
                band["type"] = toml_edit::value("parametric");
                band["frequency"] = toml_edit::value(1000.0);
                band["gain_db"] = toml_edit::value(0.0);
                band["bandwidth"] = toml_edit::value(1.0);
                bands.push(band);
                if !processing_order.iter().any(|stage| stage == "eq") {
                    processing_order.push("eq".to_owned());
                }
            }
            "remove_eq" => {
                let bands = candidate
                    .get_mut("eq")
                    .and_then(Item::as_table_mut)
                    .and_then(|eq| eq.get_mut("band"))
                    .and_then(Item::as_array_of_tables_mut)
                    .ok_or_else(|| ConfigError("No EQ bands exist".to_owned()))?;
                if index >= bands.len() {
                    return Err(ConfigError("EQ band does not exist".to_owned()));
                }
                bands.remove(index);
                if let Some(routes) = candidate
                    .get_mut("sidechain")
                    .and_then(Item::as_array_of_tables_mut)
                {
                    let removed = index + 1;
                    routes.retain(|route| {
                        !((route.get("target").and_then(Item::as_str) == Some("eq")
                            && route
                                .get("parameter")
                                .and_then(Item::as_str)
                                .is_some_and(|key| key.starts_with(&format!("band_{removed}_"))))
                            || (route.get("source").and_then(Item::as_str) == Some("eq")
                                && route
                                    .get("source_metric")
                                    .and_then(Item::as_str)
                                    .is_some_and(|key| {
                                        key.starts_with(&format!("parameter:band_{removed}_"))
                                    })))
                    });
                    for route in routes.iter_mut() {
                        for (stage_key, parameter_key, prefix) in [
                            ("target", "parameter", "band_"),
                            ("source", "source_metric", "parameter:band_"),
                        ] {
                            if route.get(stage_key).and_then(Item::as_str) != Some("eq") {
                                continue;
                            }
                            let key = route
                                .get(parameter_key)
                                .and_then(Item::as_str)
                                .unwrap_or("");
                            if let Some((number, suffix)) =
                                key.strip_prefix(prefix).and_then(|key| key.split_once('_'))
                            {
                                if let Ok(number) = number.parse::<usize>() {
                                    if number > removed {
                                        route[parameter_key] = toml_edit::value(format!(
                                            "{prefix}{}_{suffix}",
                                            number - 1
                                        ));
                                    }
                                }
                            }
                        }
                    }
                }
            }
            "remove_route" => {
                let routes = candidate
                    .get_mut("sidechain")
                    .and_then(Item::as_array_of_tables_mut)
                    .ok_or_else(|| ConfigError("No sidechains exist".to_owned()))?;
                if index >= routes.len() {
                    return Err(ConfigError("Sidechain does not exist".to_owned()));
                }
                routes.remove(index);
            }
            _ => return Err(ConfigError(format!("Unknown document action {action}"))),
        }
        let mut table = candidate
            .get("order")
            .and_then(Item::as_table)
            .cloned()
            .unwrap_or_default();
        table.clear();
        for (index, stage) in processing_order.iter().enumerate() {
            table[&index.to_string()] = toml_edit::value(stage);
        }
        candidate["order"] = Item::Table(table);
        let config = Config::parse(&candidate.to_string())?;
        self.tree = candidate;
        self.config = config;
        Ok(())
    }

    pub fn add_route(&mut self, route: &crate::config::Sidechain) -> Result<(), ConfigError> {
        let mut candidate = self.tree.clone();
        let routes = candidate
            .as_table_mut()
            .entry("sidechain")
            .or_insert(Item::ArrayOfTables(ArrayOfTables::new()))
            .as_array_of_tables_mut()
            .ok_or_else(|| ConfigError("sidechain must contain tables".to_owned()))?;
        let mut table = Table::new();
        table["source"] = toml_edit::value(&route.source);
        table["target"] = toml_edit::value(&route.target);
        table["source_metric"] = toml_edit::value(&route.source_metric);
        table["parameter"] = toml_edit::value(&route.parameter);
        table["amount_percent"] = toml_edit::value(route.amount_percent);
        table["attack_ms"] = toml_edit::value(route.attack_ms);
        table["release_ms"] = toml_edit::value(route.release_ms);
        table["invert"] = toml_edit::value(route.invert);
        routes.push(table);
        let config = Config::parse(&candidate.to_string())?;
        self.tree = candidate;
        self.config = config;
        Ok(())
    }
    pub fn parse(source: &str) -> Result<Self, ConfigError> {
        let config = Config::parse(source)?;
        let crlf = source.contains("\r\n");
        let normalized = source.replace("\r\n", "\n");
        let tree = normalized
            .parse::<DocumentMut>()
            .map_err(|error| ConfigError(error.to_string()))?;
        Ok(Self { tree, crlf, config })
    }

    pub fn source(&self) -> String {
        let source = self.tree.to_string();
        if self.crlf {
            source.replace('\n', "\r\n")
        } else {
            source
        }
    }

    pub fn set(&mut self, path: &[PathPart], value: &serde_json::Value) -> Result<(), ConfigError> {
        let mut candidate = self.tree.clone();
        let replacement = scalar(value)?;
        replace(candidate.as_item_mut(), path, replacement)?;
        let config = Config::parse(&candidate.to_string())?;
        self.tree = candidate;
        self.config = config;
        Ok(())
    }
}

fn scalar(value: &serde_json::Value) -> Result<Value, ConfigError> {
    match value {
        serde_json::Value::String(text) => Ok(Value::from(text.as_str())),
        serde_json::Value::Bool(flag) => Ok(Value::from(*flag)),
        serde_json::Value::Number(number) => {
            if let Some(integer) = number.as_i64() {
                return Ok(Value::from(integer));
            }
            number
                .as_f64()
                .filter(|number| number.is_finite())
                .map(Value::from)
                .ok_or_else(|| ConfigError("Expected a finite TOML number".to_owned()))
        }
        _ => Err(ConfigError(
            "Expected a TOML string, number, or boolean".to_owned(),
        )),
    }
}

fn replace(item: &mut Item, path: &[PathPart], mut value: Value) -> Result<(), ConfigError> {
    let Some((part, rest)) = path.split_first() else {
        return Err(ConfigError("The edit path is empty".to_owned()));
    };
    match part {
        PathPart::Key(key) => {
            let table = item
                .as_table_like_mut()
                .ok_or_else(|| ConfigError(format!("{key}: expected a table")))?;
            if rest.is_empty() {
                if let Some(previous) = table.get(key).and_then(Item::as_value) {
                    *value.decor_mut() = previous.decor().clone();
                }
                table.insert(key, Item::Value(value));
                Ok(())
            } else {
                if !table.contains_key(key) && matches!(rest.first(), Some(PathPart::Key(_))) {
                    table.insert(key, Item::Table(Table::new()));
                }
                let child = table
                    .get_mut(key)
                    .ok_or_else(|| ConfigError(format!("Missing table {key}")))?;
                replace(child, rest, value)
            }
        }
        PathPart::Index(index) => {
            let tables = item
                .as_array_of_tables_mut()
                .ok_or_else(|| ConfigError("Expected an array of tables".to_owned()))?;
            let table = tables
                .get_mut(*index)
                .ok_or_else(|| ConfigError(format!("Array index {index} is out of range")))?;
            let mut child = Item::Table(table.clone());
            replace(&mut child, rest, value)?;
            *table = child
                .into_table()
                .map_err(|_| ConfigError("Edit no longer contains a table".to_owned()))?;
            Ok(())
        }
    }
}
