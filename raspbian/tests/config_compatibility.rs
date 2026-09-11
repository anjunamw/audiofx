use audiofx_pi::config::Config;
use audiofx_pi::document::{Document, PathPart};
use serde_json::json;

const SHIPPED: &str = include_str!("../../config.toml");
const MINIMAL: &str =
    "[device]\ninput = \"capture\"\noutput = \"playback\"\n[preamp]\ngain_db = 0\n";

#[test]
fn shipped_profile_loads_without_edits() -> Result<(), Box<dyn std::error::Error>> {
    let document = Document::parse(SHIPPED)?;
    let config = &document.config;
    assert_eq!(document.source(), SHIPPED);
    assert_eq!(config.device.sample_rate, 384_000.0);
    assert_eq!(config.eq.band.len(), 10);
    assert_eq!(config.sidechain.len(), 6);
    assert_eq!(
        config.processing_order()?,
        [
            "stereo_width",
            "auto_gain",
            "true_multiband_compressor",
            "preamp",
            "eq",
            "auto_gain_2",
            "peak_limiter"
        ]
    );
    assert_eq!(
        config.effects["auto_gain_2"].type_id("auto_gain_2"),
        "auto_gain"
    );
    assert_eq!(config.effects["auto_gain"].parameter("speed", -1.0), 1.0);
    assert!(
        !config.effects["auto_gain"]
            .parameters
            .contains_key("pid_kp")
    );
    assert_eq!(
        config.effects["stereo_width"].parameter("enhancement_low_hz", -1.0),
        1_500.0
    );
    assert_eq!(config.monitor_interval().as_secs_f64(), 0.1);
    Ok(())
}

#[test]
fn empty_order_and_absent_order_have_distinct_semantics() -> Result<(), Box<dyn std::error::Error>>
{
    assert!(
        Config::parse(MINIMAL)?
            .processing_order()?
            .contains(&"preamp".to_owned())
    );
    assert!(
        Config::parse(&format!("{MINIMAL}[order]\n"))?
            .processing_order()?
            .is_empty()
    );
    let ordered = Config::parse(&format!("{MINIMAL}[order]\n10 = \"eq\"\n2 = \"preamp\"\n"))?;
    assert_eq!(ordered.processing_order()?, ["preamp", "eq"]);
    assert!(Config::parse(&format!("{MINIMAL}[order]\n1 = \"eq\"\n2 = \"eq\"\n")).is_err());
    Ok(())
}

#[test]
fn legacy_parameters_migrate_without_modifying_the_document()
-> Result<(), Box<dyn std::error::Error>> {
    let source = format!(
        "{MINIMAL}[effects.auto_gain]\ntarget_db = -12\nguard_ceiling_db = -1\npid_kp = 2\npid_ki = 4\npid_kd = 1\n[effects.true_multiband_compressor]\ncrossover_1 = 100\ncrossover_2 = 1000\ncrossover_3 = 5000\n[effects.stereo_width]\nbass_mono_frequency = 90\n"
    );
    let document = Document::parse(&source)?;
    assert_eq!(document.source(), source);
    let effects = &document.config.effects;
    assert_eq!(effects["auto_gain"].parameter("mean_db", 0.0), -12.0);
    assert_eq!(effects["auto_gain"].parameter("maximum_db", 0.0), -1.0);
    assert_eq!(effects["auto_gain"].parameter("speed", 0.0), 2.0);
    assert_eq!(
        effects["true_multiband_compressor"].parameter("start_2", 0.0),
        100.0
    );
    assert_eq!(
        effects["true_multiband_compressor"].parameter("end_4", 0.0),
        20_000.0
    );
    assert_eq!(
        effects["stereo_width"].parameter("enhancement_low_hz", 0.0),
        90.0
    );
    Ok(())
}

#[test]
fn edits_preserve_comments_unknown_tables_and_crlf() -> Result<(), Box<dyn std::error::Error>> {
    let source = format!("{MINIMAL}# Preserve this\n[external]\nlabel = \"a#b\" # untouched\n\n[[eq.band]]\ngain_db = 2 # band gain\n").replace('\n', "\r\n");
    let mut document = Document::parse(&source)?;
    assert_eq!(document.source(), source);
    document.set(
        &[
            PathPart::Key("eq".to_owned()),
            PathPart::Key("band".to_owned()),
            PathPart::Index(0),
            PathPart::Key("gain_db".to_owned()),
        ],
        &json!(3),
    )?;
    assert_eq!(
        document.source(),
        source.replace("gain_db = 2 # band gain", "gain_db = 3 # band gain")
    );
    assert_eq!(document.config.eq.band[0].gain_db, 3.0);
    Ok(())
}

#[test]
fn failed_edit_leaves_working_document_intact() -> Result<(), Box<dyn std::error::Error>> {
    let mut document = Document::parse(SHIPPED)?;
    let original = document.source();
    assert!(
        document
            .set(
                &[
                    PathPart::Key("device".to_owned()),
                    PathPart::Key("sample_rate".to_owned())
                ],
                &json!(-1)
            )
            .is_err()
    );
    assert_eq!(document.source(), original);
    assert_eq!(document.config.device.sample_rate, 384_000.0);
    Ok(())
}

#[test]
fn invalid_numerics_and_meter_routes_are_rejected() {
    for changed in [
        SHIPPED.replace("sample_rate = 384000", "sample_rate = nan"),
        SHIPPED.replace("buffer_size = 512", "buffer_size = 1.5"),
        SHIPPED.replace("bit_depth = 32", "bit_depth = 8"),
        SHIPPED.replace(
            "source_metric = \"automatic_gain_db\"",
            "source_metric = \"band_9_gain_reduction_db\"",
        ),
    ] {
        assert!(Config::parse(&changed).is_err());
    }
}
