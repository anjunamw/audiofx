use crate::config::Effect;
use crate::filters::{Frame, level_db, linear_gain};

#[derive(Clone, Debug)]
pub struct AutoGain {
    sample_rate: f64,
    target: f64,
    mean: f64,
    minimum: f64,
    maximum: f64,
    ceiling: f64,
    gate: f64,
    speed: f64,
    averaging_time: f64,
    integral: f64,
    previous_error: f64,
    was_gated: bool,
    slow_energy: f64,
    medium_energy: f64,
    peak_envelope: f64,
    linear: f64,
    pub gain_db: f64,
}

impl AutoGain {
    pub fn new(effect: &Effect, sample_rate: f64) -> Self {
        let mut gain = Self {
            sample_rate,
            target: -16.0,
            mean: -16.0,
            minimum: -24.0,
            maximum: 8.0,
            ceiling: -2.0,
            gate: -55.0,
            speed: 1.0,
            averaging_time: 3.0,
            integral: 0.0,
            previous_error: 0.0,
            was_gated: true,
            slow_energy: 0.0,
            medium_energy: 0.0,
            peak_envelope: 0.0,
            linear: 1.0,
            gain_db: 0.0,
        };
        gain.update(effect);
        gain
    }

    pub fn update(&mut self, effect: &Effect) {
        self.target = effect.parameter("target_db", -16.0).clamp(-40.0, 0.0);
        self.mean = effect.parameter("mean_db", -16.0).clamp(-40.0, 0.0);
        self.minimum = effect.parameter("min_gain_db", -24.0).clamp(-60.0, 0.0);
        self.maximum = effect.parameter("max_gain_db", 8.0).clamp(0.0, 24.0);
        self.ceiling = effect.parameter("maximum_db", -2.0).clamp(-40.0, 0.0);
        self.gate = effect.parameter("gate_db", -55.0).clamp(-80.0, 0.0);
        self.speed = effect.parameter("speed", 1.0).clamp(0.0001, 40.0);
        self.averaging_time = effect.parameter("averaging_time", 3.0).clamp(0.02, 10.0);
    }

    fn bounded_gain(&self, proposed: f64, peak_db: f64) -> f64 {
        proposed
            .clamp(self.minimum, self.maximum)
            .min(self.minimum.max(self.ceiling - peak_db))
    }

    pub fn process(&mut self, frames: &mut [Frame]) {
        if frames.is_empty() {
            return;
        }
        let mut energy = 0.0;
        let mut peak = 0.0_f64;
        let mut samples = 0_u32;
        for sample in frames
            .iter()
            .flatten()
            .copied()
            .filter(|sample| sample.is_finite())
        {
            let value = f64::from(sample);
            energy += value * value;
            peak = peak.max(value.abs());
            samples += 1;
        }
        if samples == 0 {
            return;
        }
        energy /= f64::from(samples);
        let dt = frames.len() as f64 / self.sample_rate;
        let slow_decay = (-dt / self.averaging_time).exp();
        let medium_decay = (-dt / (self.averaging_time / 10.0).max(0.02)).exp();
        let peak_decay = (-dt / (self.averaging_time / 15.0).clamp(0.02, 0.2)).exp();
        let gated = 10.0 * energy.max(1e-12).log10() < self.gate;
        if !gated {
            self.slow_energy = self.slow_energy * slow_decay + energy * (1.0 - slow_decay);
            self.medium_energy = self.medium_energy * medium_decay + energy * (1.0 - medium_decay);
        }
        self.peak_envelope = peak.max(self.peak_envelope * peak_decay);
        let peak_db = if self.peak_envelope > 1e-9 {
            20.0 * self.peak_envelope.log10()
        } else {
            -120.0
        };
        let previous_gain = self.gain_db;
        let next_gain;
        if gated {
            self.integral = 0.0;
            self.previous_error = 0.0;
            self.was_gated = true;
            next_gain = self.bounded_gain(previous_gain, peak_db);
        } else {
            let loudness = level_db(self.slow_energy.max(self.medium_energy).sqrt());
            let output = loudness + previous_gain;
            let hold = self.mean != self.target
                && output >= self.mean.min(self.target)
                && output <= self.mean.max(self.target);
            let desired = self.bounded_gain(
                if hold {
                    previous_gain
                } else {
                    self.target - loudness
                },
                peak_db,
            );
            if desired == previous_gain {
                self.integral = 0.0;
                self.previous_error = 0.0;
                next_gain = desired;
            } else {
                let error = desired - previous_gain;
                self.integral = (self.integral + error * dt).clamp(-24.0, 24.0);
                let derivative = if self.was_gated {
                    0.0
                } else {
                    (error - self.previous_error) / dt
                };
                self.was_gated = false;
                let kp = self.speed;
                let ki = 2.0 + 3.0 / (1.0 + self.speed);
                let kd = if self.speed < 1.0 { 0.00001 } else { 0.0 };
                let rate = kp * error + ki * self.integral + kd * derivative;
                next_gain = self.bounded_gain(previous_gain + rate * dt, peak_db);
                self.previous_error = error;
            }
        }
        self.gain_db = next_gain;
        if previous_gain == 0.0 && next_gain == 0.0 {
            return;
        }
        let start = self.linear;
        self.linear = linear_gain(next_gain);
        let step = (self.linear - start) / frames.len() as f64;
        for (index, frame) in frames.iter_mut().enumerate() {
            let gain = (start + step * (index + 1) as f64) as f32;
            frame[0] *= gain;
            frame[1] *= gain;
        }
    }
}
