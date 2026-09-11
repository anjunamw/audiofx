use audiofx_pi::application::{Application, Edit};
use audiofx_pi::config::ConfigError;
use audiofx_pi::host_audio::Routing;
use serde_json::{Value, json};
use std::io::Read;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tiny_http::{Header, Method, Request, Response, Server, StatusCode};

fn main() -> std::process::ExitCode {
    tracing_subscriber::fmt()
        .with_ansi(false)
        .with_writer(std::io::stderr)
        .init();
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            tracing::error!(error = %error, "AudioFX stopped");
            std::process::ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let mut path = PathBuf::from("config.toml");
    let mut listen = "0.0.0.0:8080".to_owned();
    let mut routing = Routing::default();
    let mut autostart = false;
    let mut args = std::env::args().skip(1);
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "--config" => path = PathBuf::from(args.next().ok_or("--config requires a path")?),
            "--listen" => listen = args.next().ok_or("--listen requires an address")?,
            "--input" => routing.input = args.next().ok_or("--input requires an ALSA device")?,
            "--output" => routing.output = args.next().ok_or("--output requires an ALSA device")?,
            "--autostart" => autostart = true,
            "--help" | "-h" => {
                tracing::info!(
                    "audiofx-pi --config FILE --listen ADDRESS:PORT --input ALSA --output ALSA [--autostart]"
                );
                return Ok(());
            }
            _ => return Err(format!("Unknown argument {argument}").into()),
        }
    }
    let mut application = Application::open(path, routing)?;
    if autostart {
        application.audio.start(&application.routing)?;
    }
    let shutdown = Arc::new(AtomicBool::new(false));
    signal_hook::flag::register(signal_hook::consts::SIGINT, Arc::clone(&shutdown))?;
    signal_hook::flag::register(signal_hook::consts::SIGTERM, Arc::clone(&shutdown))?;
    let server = Server::http(&listen)?;
    tracing::info!(listen = %listen, "AudioFX controls are ready");
    while !shutdown.load(Ordering::Acquire) {
        application.audio.refresh_output(&application.routing)?;
        let Some(mut request) = server.recv_timeout(Duration::from_millis(200))? else {
            continue;
        };
        let result = dispatch(&mut request, &mut application);
        let (code, content_type, bytes) = match result {
            Ok(result) => result,
            Err(error) => (
                422,
                "application/json",
                serde_json::to_vec(&json!({"error": error.to_string()}))?,
            ),
        };
        let content_header = Header::from_bytes("Content-Type", content_type)
            .map_err(|_| "Invalid response content type")?;
        let cache_header = Header::from_bytes("Cache-Control", "no-store")
            .map_err(|_| "Invalid response cache policy")?;
        let response = Response::from_data(bytes)
            .with_status_code(StatusCode(code))
            .with_header(content_header)
            .with_header(cache_header);
        if let Err(error) = request.respond(response) {
            tracing::error!(error = %error, "HTTP response failed");
        }
    }
    application.audio.stop()?;
    Ok(())
}

type Reply = (u16, &'static str, Vec<u8>);

fn dispatch(request: &mut Request, application: &mut Application) -> Result<Reply, ConfigError> {
    let path = request.url().split('?').next().unwrap_or("/").to_owned();
    if request.method() == &Method::Get {
        return match path.as_str() {
            "/" => Ok((
                200,
                "text/html; charset=utf-8",
                include_bytes!("../web/index.html").to_vec(),
            )),
            "/app.js" => Ok((
                200,
                "text/javascript; charset=utf-8",
                include_bytes!(concat!(env!("CARGO_MANIFEST_DIR"), "/.work/web/app.js")).to_vec(),
            )),
            "/style.css" => Ok((
                200,
                "text/css; charset=utf-8",
                include_bytes!("../web/style.css").to_vec(),
            )),
            "/api/config" => reply(application.configuration()?),
            "/api/state" => reply(application.state()?),
            "/api/export" => Ok((
                200,
                "application/toml; charset=utf-8",
                application.source().into_bytes(),
            )),
            "/api/devices" => {
                let playback = std::process::Command::new("aplay")
                    .arg("-L")
                    .output()
                    .map_err(|error| ConfigError(error.to_string()))?;
                let capture = std::process::Command::new("arecord")
                    .arg("-L")
                    .output()
                    .map_err(|error| ConfigError(error.to_string()))?;
                reply(
                    json!({"input": String::from_utf8_lossy(&capture.stdout), "output": String::from_utf8_lossy(&playback.stdout)}),
                )
            }
            _ => Ok((
                404,
                "application/json",
                b"{\"error\":\"Not found\"}".to_vec(),
            )),
        };
    }
    if request.method() != &Method::Post {
        return Ok((
            405,
            "application/json",
            b"{\"error\":\"Method not allowed\"}".to_vec(),
        ));
    }
    let content_type = request
        .headers()
        .iter()
        .find(|header| header.field.equiv("Content-Type"))
        .map(|header| header.value.as_str())
        .unwrap_or("");
    if !content_type.starts_with("application/json") {
        return Err(ConfigError("Use an application/json request".to_owned()));
    }
    let mut body = String::new();
    request
        .as_reader()
        .take(2_097_153)
        .read_to_string(&mut body)
        .map_err(|error| ConfigError(error.to_string()))?;
    if body.len() > 2_097_152 {
        return Err(ConfigError(
            "Configuration exceeds the 2 MiB request limit".to_owned(),
        ));
    }
    let value: Value =
        serde_json::from_str(&body).map_err(|error| ConfigError(error.to_string()))?;
    match path.as_str() {
        "/api/start" => application.audio.start(&application.routing)?,
        "/api/stop" => application.audio.stop()?,
        "/api/edit" => application.edit(
            serde_json::from_value::<Edit>(value)
                .map_err(|error| ConfigError(error.to_string()))?,
        )?,
        "/api/action" => application.action(value)?,
        "/api/import" => application.import(
            value
                .get("source")
                .and_then(Value::as_str)
                .ok_or_else(|| ConfigError("source must contain TOML text".to_owned()))?,
        )?,
        "/api/save" => application.save()?,
        "/api/reload" => application.reload()?,
        "/api/routing" => application.set_routing(
            serde_json::from_value(value).map_err(|error| ConfigError(error.to_string()))?,
        )?,
        "/api/analysis" => application.select_analysis(value.get("id").and_then(Value::as_str))?,
        _ => {
            return Ok((
                404,
                "application/json",
                b"{\"error\":\"Not found\"}".to_vec(),
            ));
        }
    }
    reply(application.configuration()?)
}

fn reply(value: Value) -> Result<Reply, ConfigError> {
    Ok((
        200,
        "application/json",
        serde_json::to_vec(&value).map_err(|error| ConfigError(error.to_string()))?,
    ))
}
