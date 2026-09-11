use crate::config::ConfigError;
use crate::filters::Frame;

#[derive(Clone, Copy)]
pub enum PcmFormat {
    Signed16,
    Signed24,
    Float32,
}

impl PcmFormat {
    pub fn from_bits(bits: f64) -> Result<Self, ConfigError> {
        match bits {
            16.0 => Ok(Self::Signed16),
            24.0 => Ok(Self::Signed24),
            32.0 => Ok(Self::Float32),
            _ => Err(ConfigError(
                "PCM bit depth must be 16, 24, or 32".to_owned(),
            )),
        }
    }
    pub fn alsa_name(self) -> &'static str {
        match self {
            Self::Signed16 => "S16_LE",
            Self::Signed24 => "S24_3LE",
            Self::Float32 => "FLOAT_LE",
        }
    }
    pub fn sample_bytes(self) -> usize {
        match self {
            Self::Signed16 => 2,
            Self::Signed24 => 3,
            Self::Float32 => 4,
        }
    }
    pub fn decode(self, bytes: &[u8], frames: &mut [Frame]) {
        for (sample, input) in frames
            .iter_mut()
            .flatten()
            .zip(bytes.chunks_exact(self.sample_bytes()))
        {
            *sample = match self {
                Self::Signed16 => f32::from(i16::from_le_bytes([input[0], input[1]])) / 32768.0,
                Self::Signed24 => {
                    (i32::from_le_bytes([0, input[0], input[1], input[2]]) >> 8) as f32 / 8388608.0
                }
                Self::Float32 => f32::from_le_bytes([input[0], input[1], input[2], input[3]]),
            };
        }
    }
    pub fn encode(self, frames: &[Frame], bytes: &mut [u8]) {
        for (sample, output) in frames
            .iter()
            .flatten()
            .zip(bytes.chunks_exact_mut(self.sample_bytes()))
        {
            match self {
                Self::Signed16 => output.copy_from_slice(
                    &((f64::from(*sample) * 32768.0)
                        .round()
                        .clamp(-32768.0, 32767.0) as i16)
                        .to_le_bytes(),
                ),
                Self::Signed24 => {
                    let value = ((f64::from(*sample) * 8388608.0)
                        .round()
                        .clamp(-8388608.0, 8388607.0) as i32)
                        .to_le_bytes();
                    output.copy_from_slice(&value[..3]);
                }
                Self::Float32 => output.copy_from_slice(&sample.to_le_bytes()),
            }
        }
    }
}
