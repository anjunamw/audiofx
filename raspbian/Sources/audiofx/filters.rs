use crate::config::{ConfigError, EQ_TYPES, EqBand};
use std::f64::consts::{LN_2, PI, SQRT_2};

pub type Frame = [f32; 2];

pub fn linear_gain(decibels: f64) -> f64 {
    10.0_f64.powf(decibels / 20.0)
}
pub fn level_db(amplitude: f64) -> f64 {
    20.0 * amplitude.max(1e-6).log10()
}

#[derive(Clone, Copy, Debug)]
pub struct TptCoefficients {
    a1: f64,
    a2: f64,
    a3: f64,
    mix: [f64; 3],
    identity: bool,
}

impl TptCoefficients {
    pub fn from_band(band: &EqBand, sample_rate: f64) -> Result<Self, ConfigError> {
        if !sample_rate.is_finite()
            || sample_rate <= 0.0
            || !band.frequency.is_finite()
            || !band.gain_db.is_finite()
            || !band.bandwidth.is_finite()
            || !EQ_TYPES.contains(&band.filter_type.as_str())
        {
            return Err(ConfigError(
                "Invalid equalizer filter parameters".to_owned(),
            ));
        }
        let frequency = band
            .frequency
            .clamp(5.0, (sample_rate * 0.49).clamp(5.0, 40_000.0));
        let w0 = 2.0 * PI * frequency / sample_rate;
        let sine = w0.sin();
        let safe_sine = if sine.abs() < 1e-12 { 1e-12 } else { sine };
        let q = (1.0
            / (2.0 * (LN_2 * 0.5 * band.bandwidth.clamp(0.05, 10.0) * w0 / safe_sine).sinh()))
        .max(0.025);
        let amplitude = 10.0_f64.powf(band.gain_db / 40.0);
        let g0 = (PI * frequency / sample_rate).tan();
        let k0 = 1.0 / q;
        let (g, k, mix) = match band.filter_type.as_str() {
            "low_shelf" | "resonant_low_shelf" => (
                g0 / amplitude.sqrt(),
                k0,
                [1.0, k0 * (amplitude - 1.0), amplitude * amplitude - 1.0],
            ),
            "high_shelf" | "resonant_high_shelf" => (
                g0 * amplitude.sqrt(),
                k0,
                [
                    amplitude * amplitude,
                    k0 * (1.0 - amplitude) * amplitude,
                    1.0 - amplitude * amplitude,
                ],
            ),
            "low_pass" | "resonant_low_pass" => (g0, k0, [0.0, 0.0, 1.0]),
            "high_pass" | "resonant_high_pass" => (g0, k0, [1.0, -k0, -1.0]),
            "band_pass" => (g0, k0, [0.0, 1.0, 0.0]),
            "band_stop" => (g0, k0, [1.0, -k0, 0.0]),
            _ => {
                let k = 1.0 / (q * amplitude);
                (g0, k, [1.0, k * (amplitude * amplitude - 1.0), 0.0])
            }
        };
        let a1 = 1.0 / (1.0 + g * (g + k));
        let a2 = g * a1;
        let identity = band.gain_db.abs() < 1e-9
            && matches!(
                band.filter_type.as_str(),
                "parametric"
                    | "low_shelf"
                    | "high_shelf"
                    | "resonant_low_shelf"
                    | "resonant_high_shelf"
            );
        let result = Self {
            a1,
            a2,
            a3: g * a2,
            mix,
            identity,
        };
        if [result.a1, result.a2, result.a3]
            .into_iter()
            .chain(result.mix)
            .all(f64::is_finite)
        {
            Ok(result)
        } else {
            Err(ConfigError(
                "Equalizer coefficients are not finite".to_owned(),
            ))
        }
    }
}

#[derive(Clone, Debug)]
struct TptSection {
    coefficients: TptCoefficients,
    state: [[f64; 2]; 2],
}

impl TptSection {
    fn process(&mut self, frame: &mut [f64; 2]) {
        let c = self.coefficients;
        if c.identity {
            return;
        }
        for (sample, state) in frame.iter_mut().zip(&mut self.state) {
            let v3 = *sample - state[1];
            let v1 = c.a1 * state[0] + c.a2 * v3;
            let v2 = state[1] + c.a2 * state[0] + c.a3 * v3;
            state[0] = 2.0 * v1 - state[0];
            state[1] = 2.0 * v2 - state[1];
            *sample = c.mix[0] * *sample + c.mix[1] * v1 + c.mix[2] * v2;
        }
    }

    fn flush_subnormals(&mut self) {
        for value in self.state.iter_mut().flatten() {
            if value.abs() < 1e-250 {
                *value = 0.0;
            }
        }
    }
}

#[derive(Clone, Debug)]
pub struct Equalizer {
    sections: Vec<TptSection>,
    gain: f64,
}

impl Equalizer {
    pub fn new(bands: &[EqBand], gain_db: f64, sample_rate: f64) -> Result<Self, ConfigError> {
        let sections = bands
            .iter()
            .map(|band| {
                Ok(TptSection {
                    coefficients: TptCoefficients::from_band(band, sample_rate)?,
                    state: [[0.0; 2]; 2],
                })
            })
            .collect::<Result<Vec<_>, ConfigError>>()?;
        let gain = linear_gain(gain_db);
        if !gain.is_finite() {
            return Err(ConfigError("Equalizer gain is not finite".to_owned()));
        }
        Ok(Self { sections, gain })
    }

    pub fn set_band(
        &mut self,
        index: usize,
        band: &EqBand,
        sample_rate: f64,
    ) -> Result<(), ConfigError> {
        let coefficients = TptCoefficients::from_band(band, sample_rate)?;
        let section = self
            .sections
            .get_mut(index)
            .ok_or_else(|| ConfigError(format!("Equalizer band {index} does not exist")))?;
        section.coefficients = coefficients;
        Ok(())
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        for frame in frames {
            let mut samples = [f64::from(frame[0]), f64::from(frame[1])];
            for section in &mut self.sections {
                section.process(&mut samples);
            }
            frame[0] = (samples[0] * self.gain) as f32;
            frame[1] = (samples[1] * self.gain) as f32;
        }
        for section in &mut self.sections {
            section.flush_subnormals();
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Biquad {
    b: [f64; 3],
    a: [f64; 2],
    state: [[f64; 2]; 2],
}

impl Biquad {
    pub fn low_pass(cutoff: f64, sample_rate: f64) -> Self {
        let mut filter = Self::default();
        filter.set_low_pass(cutoff, sample_rate);
        filter
    }

    pub fn set_low_pass(&mut self, cutoff: f64, sample_rate: f64) {
        self.set_butterworth(cutoff.max(20.0).min(sample_rate * 0.45), sample_rate, false);
    }

    pub fn butterworth(cutoff: f64, sample_rate: f64, high_pass: bool) -> Self {
        let mut filter = Self::default();
        filter.set_butterworth(cutoff, sample_rate, high_pass);
        filter
    }

    pub fn set_butterworth(&mut self, cutoff: f64, sample_rate: f64, high_pass: bool) {
        let cutoff = cutoff.clamp(5.0, (sample_rate * 0.49).clamp(5.0, 40_000.0));
        let w0 = 2.0 * PI * cutoff / sample_rate;
        let cosine = w0.cos();
        let alpha = w0.sin() / SQRT_2;
        let inverse = 1.0 / (1.0 + alpha);
        self.b = if high_pass {
            [
                (1.0 + cosine) * 0.5 * inverse,
                -(1.0 + cosine) * inverse,
                (1.0 + cosine) * 0.5 * inverse,
            ]
        } else {
            [
                (1.0 - cosine) * 0.5 * inverse,
                (1.0 - cosine) * inverse,
                (1.0 - cosine) * 0.5 * inverse,
            ]
        };
        self.a = [-2.0 * cosine * inverse, (1.0 - alpha) * inverse];
    }

    pub fn process(&mut self, input: [f64; 2]) -> [f64; 2] {
        let mut output = [0.0; 2];
        for ((sample, state), result) in input.into_iter().zip(&mut self.state).zip(&mut output) {
            *result = self.b[0] * sample + state[0];
            state[0] = self.b[1] * sample - self.a[0] * *result + state[1];
            state[1] = self.b[2] * sample - self.a[1] * *result;
        }
        output
    }
}
