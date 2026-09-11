use audiofx_pi::auto_gain::AutoGain;
use audiofx_pi::config::{Config, Effect};
use audiofx_pi::multiband::{TrueMultiband, gain_reduction};
use audiofx_pi::spatial::{BassMono, StereoWidth, TubeWarmth};
use std::f64::consts::PI;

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
fn gain_detector_is_independent_of_stereo_phase() -> Result<(), Box<dyn std::error::Error>> {
    let settings = effect(
        "auto_gain",
        "target_db = -12\nmax_gain_db = 24\nspeed = 5\n",
    )?;
    let mut correlated = AutoGain::new(&settings, 48_000.0);
    let mut antiphase = AutoGain::new(&settings, 48_000.0);
    for block in 0..500 {
        let mut left = [[0.0; 2]; 512];
        let mut right = [[0.0; 2]; 512];
        for index in 0..512 {
            let sample = (0.03
                * (2.0 * PI * 400.0 * f64::from(block * 512 + index) / 48_000.0).sin())
                as f32;
            left[index as usize] = [sample, sample];
            right[index as usize] = [sample, -sample];
        }
        correlated.process(&mut left);
        antiphase.process(&mut right);
    }
    assert_eq!(correlated.gain_db, antiphase.gain_db);
    assert!(correlated.gain_db > 0.0);
    let previous_gain = correlated.gain_db;
    correlated.process(&mut [[0.0; 2]; 512]);
    assert_eq!(correlated.gain_db, previous_gain);
    Ok(())
}

#[test]
fn unity_multiband_has_no_insertion_loss() -> Result<(), Box<dyn std::error::Error>> {
    let settings = effect(
        "true_multiband_compressor",
        "band_1_mono = 0\nratio_1 = 1\nratio_2 = 1\nratio_3 = 1\nratio_4 = 1\n",
    )?;
    let mut compressor = TrueMultiband::new(&settings, 384_000.0)?;
    let original: Vec<[f32; 2]> = (0..8192)
        .map(|index| {
            [
                (f64::from(index) * 0.02).sin() as f32,
                (f64::from(index) * 0.3).cos() as f32,
            ]
        })
        .collect();
    let mut processed = original.clone();
    compressor.process(&mut processed);
    assert_eq!(processed, original);
    assert!(
        compressor
            .meters()
            .all(|meters| meters.gain_reduction_db == [0.0; 2])
    );
    Ok(())
}

#[test]
fn compressor_channels_and_band_detectors_are_independent() -> Result<(), Box<dyn std::error::Error>>
{
    let settings = effect(
        "true_multiband_compressor",
        "band_count = 1\nstart_1 = 100\nend_1 = 3000\nband_1_mono = 0\nthreshold_1 = -20\nratio_1 = 10\nattack_1 = 0.0005\n",
    )?;
    let mut compressor = TrueMultiband::new(&settings, 48_000.0)?;
    for block in 0..100 {
        let mut frames = [[0.0; 2]; 512];
        for (index, frame) in frames.iter_mut().enumerate() {
            let sample = (2.0 * PI * 1000.0 * (block * 512 + index) as f64 / 48_000.0).sin() as f32;
            *frame = [sample * 0.5, sample * 0.001];
        }
        compressor.process(&mut frames);
    }
    let meters = compressor
        .meters()
        .next()
        .ok_or("Missing compressor meter")?;
    assert!(meters.gain_reduction_db[0] < -5.0);
    assert_eq!(meters.gain_reduction_db[1], 0.0);
    assert_eq!(gain_reduction(12.0, 4.0, 0.0), -9.0);
    assert_eq!(gain_reduction(-12.0, 4.0, 6.0), 0.0);
    Ok(())
}

#[test]
fn width_unity_and_tube_dry_mix_preserve_stereo() -> Result<(), Box<dyn std::error::Error>> {
    let settings = effect("stereo_width", "width_percent = 100\noutput_db = 0\n")?;
    let mut width = StereoWidth::new(&settings, 48_000.0);
    let mut tube = TubeWarmth::new(&effect("tube_warmth", "mix_percent = 0\n")?, 48_000.0);
    let original = [[0.125, -0.0625]; 512];
    let mut processed = original;
    width.process(&mut processed);
    tube.process(&mut processed);
    assert_eq!(processed, original);
    Ok(())
}

#[test]
fn bass_mono_removes_low_frequency_side_energy() -> Result<(), Box<dyn std::error::Error>> {
    let mut bass = BassMono::new(&effect("bass_mono", "cutoff_frequency = 500\n")?, 48_000.0);
    let mut frames = [[0.0; 2]; 48_000];
    for (index, frame) in frames.iter_mut().enumerate() {
        let sample = (2.0 * PI * 20.0 * index as f64 / 48_000.0).sin() as f32 * 0.25;
        *frame = [sample, -sample];
    }
    bass.process(&mut frames);
    let peak = frames[24_000..]
        .iter()
        .flat_map(|frame| frame.iter())
        .fold(0.0_f32, |peak, sample| peak.max(sample.abs()));
    assert!(peak < 0.02, "Remaining low-frequency side amplitude {peak}");
    Ok(())
}

#[test]
fn tube_dc_blocker_rejects_constant_input() -> Result<(), Box<dyn std::error::Error>> {
    let mut tube = TubeWarmth::new(
        &effect("tube_warmth", "drive_db = 12\nwarmth_percent = 100\n")?,
        48_000.0,
    );
    let mut frames = [[0.25, -0.125]; 48_000];
    tube.process(&mut frames);
    let last = frames.last().ok_or("Missing processed audio")?;
    assert!(last[0].abs() < 1e-6 && last[1].abs() < 1e-6);
    Ok(())
}
