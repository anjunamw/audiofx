use audiofx_pi::config::{EQ_TYPES, EqBand};
use audiofx_pi::filters::{Equalizer, Frame};
use std::f64::consts::PI;

fn band(kind: &str, frequency: f64, gain: f64) -> EqBand {
    EqBand {
        filter_type: kind.to_owned(),
        frequency,
        gain_db: gain,
        bandwidth: 1.0,
    }
}

#[test]
fn unlimited_flat_bands_preserve_every_sample() -> Result<(), Box<dyn std::error::Error>> {
    let bands = vec![band("parametric", 1000.0, 0.0); 96];
    let mut eq = Equalizer::new(&bands, 0.0, 384_000.0)?;
    let original: Vec<Frame> = (0..512)
        .map(|i| {
            [
                (f64::from(i) * 0.071).sin() as f32,
                (f64::from(i) * 0.12).cos() as f32,
            ]
        })
        .collect();
    let mut processed = original.clone();
    eq.process(&mut processed);
    assert_eq!(processed, original);
    Ok(())
}

#[test]
fn peaking_gain_matches_setpoint_at_384khz() -> Result<(), Box<dyn std::error::Error>> {
    for frequency in [5.0, 30.0, 1000.0, 40_000.0] {
        let mut eq = Equalizer::new(&[band("parametric", frequency, 6.0)], 0.0, 384_000.0)?;
        let mut input_power = 0.0;
        let mut output_power = 0.0;
        for block in 0..1500 {
            let mut frames = [[0.0; 2]; 512];
            for (offset, frame) in frames.iter_mut().enumerate() {
                let phase = 2.0 * PI * frequency * ((block * 512 + offset) as f64) / 384_000.0;
                *frame = [(phase.sin() * 0.1) as f32, 0.0];
            }
            if block >= 750 {
                input_power += frames
                    .iter()
                    .map(|frame| f64::from(frame[0]).powi(2))
                    .sum::<f64>();
            }
            eq.process(&mut frames);
            assert!(
                frames
                    .iter()
                    .all(|frame| frame[0].is_finite() && frame[1] == 0.0)
            );
            if block >= 750 {
                output_power += frames
                    .iter()
                    .map(|frame| f64::from(frame[0]).powi(2))
                    .sum::<f64>();
            }
        }
        let gain = 10.0 * (output_power / input_power).log10();
        assert!(
            (gain - 6.0).abs() < 0.02,
            "{frequency} Hz measured {gain} dB"
        );
    }
    Ok(())
}

#[test]
fn all_filter_types_remain_finite_at_nyquist_and_in_silence()
-> Result<(), Box<dyn std::error::Error>> {
    for kind in EQ_TYPES {
        let mut eq = Equalizer::new(&[band(kind, 40_000.0, 24.0)], 0.0, 48_000.0)?;
        let mut frames = [[0.0; 2]; 8192];
        frames[0] = [0.1, -0.1];
        eq.process(&mut frames);
        assert!(frames.iter().flatten().all(|sample| sample.is_finite()));
        assert!(
            frames
                .last()
                .is_some_and(|frame| frame[0].abs() < 1e-4 && frame[1].abs() < 1e-4)
        );
    }
    Ok(())
}

#[test]
fn changing_coefficients_retains_filter_state() -> Result<(), Box<dyn std::error::Error>> {
    let mut eq = Equalizer::new(&[band("low_pass", 1000.0, 0.0)], 0.0, 48_000.0)?;
    let mut impulse = [[0.0; 2]; 16];
    impulse[0] = [0.5, 0.5];
    eq.process(&mut impulse);
    eq.set_band(0, &band("low_pass", 1100.0, 0.0), 48_000.0)?;
    let mut continuation = [[0.0; 2]; 64];
    eq.process(&mut continuation);
    assert!(continuation.iter().any(|frame| frame[0].abs() > 1e-4));
    Ok(())
}
