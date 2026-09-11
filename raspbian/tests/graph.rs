use audiofx_pi::config::Config;
use audiofx_pi::graph::Graph;
use std::f64::consts::PI;

const SHIPPED: &str = include_str!("../../config.toml");

#[test]
fn shipped_chain_processes_audio_and_publishes_every_stage()
-> Result<(), Box<dyn std::error::Error>> {
    let config = Config::parse(SHIPPED)?;
    let mut graph = Graph::new(config.clone())?;
    graph.select_analysis(Some("eq"))?;
    for block in 0..300 {
        let mut frames = [[0.0; 2]; 512];
        for (index, frame) in frames.iter_mut().enumerate() {
            let sample = (0.1
                * (2.0 * PI * 1000.0 * (block * 512 + index) as f64 / config.device.sample_rate)
                    .sin()) as f32;
            *frame = [sample, sample * 0.9];
        }
        graph.process(&mut frames)?;
        assert!(
            frames
                .iter()
                .flatten()
                .all(|sample| sample.is_finite() && sample.abs() <= 1.0)
        );
    }
    let snapshot = graph.snapshot();
    assert_eq!(snapshot.stages.len(), 7);
    assert_eq!(snapshot.stages[2].bands.len(), 8);
    assert_eq!(snapshot.frames_processed, 153_600);
    assert_eq!(snapshot.output_clips, 0);
    assert_eq!(snapshot.before.len(), 8192);
    assert_eq!(snapshot.after.len(), 8192);
    assert!(snapshot.output.rms_db[0] > -120.0);
    assert_eq!(graph.config, config);
    Ok(())
}

#[test]
fn parameter_routes_add_and_invert_without_changing_saved_baselines()
-> Result<(), Box<dyn std::error::Error>> {
    let source = "[device]\ninput = \"capture\"\noutput = \"playback\"\n[preamp]\ngain_db = 0\n[order]\n1 = \"stereo_width\"\n2 = \"preamp\"\n[effects.stereo_width]\nwidth_percent = 150\noutput_db = 0\n[[sidechain]]\nsource = \"stereo_width\"\nsource_metric = \"parameter:width_percent\"\ntarget = \"preamp\"\nparameter = \"gain_db\"\namount_percent = 1\ninvert = true\nattack_ms = 0.1\n";
    let mut graph = Graph::new(Config::parse(source)?)?;
    graph.process(&mut [[0.1; 2]; 1024])?;
    assert!((graph.snapshot().stages[1].parameters["gain_db"] + 1.5).abs() < 1e-9);
    assert_eq!(graph.config.preamp.gain_db, 0.0);
    Ok(())
}

#[test]
fn failed_graph_replacement_preserves_processing_state() -> Result<(), Box<dyn std::error::Error>> {
    let mut graph = Graph::new(Config::parse(SHIPPED)?)?;
    graph.process(&mut [[0.01; 2]; 512])?;
    let config = graph.config.clone();
    let before = graph.snapshot();
    let invalid = Config::parse(&SHIPPED.replace("end_1 = 90", "end_1 = 1"))?;
    assert!(graph.apply_config(invalid).is_err());
    assert_eq!(graph.config, config);
    assert_eq!(graph.snapshot().frames_processed, before.frames_processed);
    graph.process(&mut [[0.01; 2]; 512])?;
    Ok(())
}

#[test]
fn processing_order_changes_the_actual_audio_path() -> Result<(), Box<dyn std::error::Error>> {
    let source = "[device]\ninput = \"capture\"\noutput = \"playback\"\n[preamp]\ngain_db = 12\n[effects.peak_limiter]\n[order]\n1 = \"preamp\"\n2 = \"peak_limiter\"\n";
    let mut graph = Graph::new(Config::parse(source)?)?;
    let mut first = [[0.5; 2]; 512];
    graph.process(&mut first)?;
    assert!(first.iter().flatten().all(|sample| sample.abs() <= 1.0));
    let reversed = source.replace(
        "1 = \"preamp\"\n2 = \"peak_limiter\"",
        "1 = \"peak_limiter\"\n2 = \"preamp\"",
    );
    graph.apply_config(Config::parse(&reversed)?)?;
    let mut second = [[0.5; 2]; 512];
    graph.process(&mut second)?;
    assert!(second.iter().flatten().all(|sample| *sample > 1.0));
    Ok(())
}
