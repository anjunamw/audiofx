use audiofx_pi::basic_effects::{Delay, PeakLimiter, apple_parameter, filter_effect};
use audiofx_pi::config::{Config, Effect};

fn effect(kind: &str, parameters: &str) -> Result<Effect, Box<dyn std::error::Error>> {
    let source = format!(
        "[device]\ninput = \"capture\"\noutput = \"playback\"\n[preamp]\n[effects.{kind}]\n{parameters}\n"
    );
    Config::parse(&source)?
        .effects
        .remove(kind)
        .ok_or_else(|| "Missing test effect".into())
}

#[test]
fn apple_aliases_match_legacy_toml_keys() -> Result<(), Box<dyn std::error::Error>> {
    let settings = effect(
        "delay",
        "wet_dry_mix = 25\nlopass_cutoff = 4000\nPre-Gain = -3\n",
    )?;
    assert_eq!(apple_parameter(&settings, "dry_wet_mix", 0.0), 25.0);
    assert_eq!(
        apple_parameter(&settings, "lowpass_cutoff_frequency", 0.0),
        4_000.0
    );
    assert_eq!(apple_parameter(&settings, "pre_gain", 0.0), -3.0);
    Ok(())
}

#[test]
fn sample_delay_is_exact_across_audio_blocks() -> Result<(), Box<dyn std::error::Error>> {
    let mut delay = Delay::new(
        &effect("sample_delay", "delay_frames = 5\n")?,
        48_000.0,
        true,
    );
    let mut first = [[0.5, -0.25], [0.0, 0.0], [0.0, 0.0]];
    delay.process(&mut first);
    assert_eq!(first, [[0.0; 2]; 3]);
    let mut second = [[0.0; 2]; 5];
    delay.process(&mut second);
    assert_eq!(
        second,
        [[0.0, 0.0], [0.0, 0.0], [0.5, -0.25], [0.0, 0.0], [0.0, 0.0]]
    );
    Ok(())
}

#[test]
fn zero_delay_retains_history_for_live_changes() -> Result<(), Box<dyn std::error::Error>> {
    let settings = effect("sample_delay", "in_to_out_delay = 0\n")?;
    let mut delay = Delay::new(&settings, 48_000.0, true);
    let original = [[0.125, -0.25]; 512];
    let mut frames = original;
    delay.process(&mut frames);
    assert_eq!(frames, original);
    delay.update(&effect("sample_delay", "in_to_out_delay = 5\n")?);
    let mut next = [[0.0; 2]; 5];
    delay.process(&mut next);
    assert_eq!(next, [[0.125, -0.25]; 5]);
    Ok(())
}

#[test]
fn limiter_preserves_stereo_ratio_and_caps_transients() -> Result<(), Box<dyn std::error::Error>> {
    let mut limiter = PeakLimiter::new(&effect("peak_limiter", "pre-gain = 20\n")?, 48_000.0);
    let mut frames = [[0.25, -0.125]; 1000];
    limiter.process(&mut frames);
    for frame in frames {
        assert!(frame[0].abs() <= 1.0 && frame[1].abs() <= 1.0);
        assert_eq!(frame[0], -2.0 * frame[1]);
    }
    assert!(limiter.reduction_db < -7.0);
    Ok(())
}

#[test]
fn bypassed_nband_and_flat_graphic_filters_are_transparent()
-> Result<(), Box<dyn std::error::Error>> {
    for kind in [
        "nband_eq",
        "graphic_eq",
        "filter",
        "high_shelf_filter",
        "low_shelf_filter",
        "parametric_eq",
    ] {
        let mut filter = filter_effect(kind, &effect(kind, "")?, 48_000.0)?;
        let original = [[0.125, -0.25]; 512];
        let mut frames = original;
        filter.process(&mut frames);
        assert_eq!(frames, original, "{kind}");
    }
    Ok(())
}

#[test]
fn time_delay_outputs_the_requested_delayed_impulse() -> Result<(), Box<dyn std::error::Error>> {
    let settings = effect(
        "delay",
        "dry_wet_mix = 100\ndelay_time = 0.01\nfeedback = 0\n",
    )?;
    let mut delay = Delay::new(&settings, 48_000.0, false);
    let mut frames = [[0.0; 2]; 1024];
    frames[0] = [0.5, -0.5];
    delay.process(&mut frames);
    assert!(
        frames[..480]
            .iter()
            .flatten()
            .all(|sample| sample.abs() < 1e-12)
    );
    assert!(frames[480..490].iter().any(|frame| frame[0].abs() > 0.1));
    Ok(())
}
