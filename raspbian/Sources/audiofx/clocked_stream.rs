use crate::config::{ConfigError, Device};
use crate::filters::Frame;
use crate::graph::Graph;
use crate::pcm::PcmFormat;
use audioadapter_buffers::direct::InterleavedSlice;
use rubato::{
    Adjustable, Async, FixedAsync, Resampler, SincInterpolationParameters, WindowFunction,
};
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};

const QUEUE_SECONDS: f64 = 0.1;
const MAX_CORRECTION: f64 = 0.01;
const PROPORTIONAL_GAIN: f64 = 0.1;
const INTEGRAL_GAIN: f64 = 0.0025;
const FILTER_SECONDS: f64 = 0.25;

struct FrameQueue {
    frames: Mutex<VecDeque<Frame>>,
    changed: Condvar,
    target: usize,
    capacity: usize,
    stop: Arc<AtomicBool>,
}

impl FrameQueue {
    fn new(rate: f64, block: usize, stop: Arc<AtomicBool>) -> Self {
        let target = ((rate * QUEUE_SECONDS).ceil() as usize).max(block * 4);
        let capacity = target * 8;
        Self {
            frames: Mutex::new(VecDeque::with_capacity(capacity)),
            changed: Condvar::new(),
            target,
            capacity,
            stop,
        }
    }

    fn push(&self, frames: &[Frame]) -> Result<(), ConfigError> {
        let queue = self
            .frames
            .lock()
            .map_err(|error| ConfigError(error.to_string()))?;
        let mut queue = self
            .changed
            .wait_while(queue, |queue| {
                queue.len() + frames.len() > self.capacity && !self.stop.load(Ordering::Acquire)
            })
            .map_err(|error| ConfigError(error.to_string()))?;
        if !self.stop.load(Ordering::Acquire) {
            queue.extend(frames.iter().copied());
            self.changed.notify_all();
        }
        Ok(())
    }

    fn take(&self, output: &mut [Frame], prime: bool) -> Result<Option<usize>, ConfigError> {
        let needed = if prime { self.target * 3 } else { output.len() };
        let queue = self
            .frames
            .lock()
            .map_err(|error| ConfigError(error.to_string()))?;
        let mut queue = self
            .changed
            .wait_while(queue, |queue| {
                queue.len() < needed && !self.stop.load(Ordering::Acquire)
            })
            .map_err(|error| ConfigError(error.to_string()))?;
        if self.stop.load(Ordering::Acquire) {
            return Ok(None);
        }
        let available = queue.len();
        let count = output.len();
        for (destination, source) in output.iter_mut().zip(queue.drain(..count)) {
            *destination = source;
        }
        self.changed.notify_all();
        Ok(Some(available))
    }

    fn cancel(&self) {
        let guard = self.frames.lock();
        if let Err(error) = &guard {
            tracing::error!(error = %error, "Audio queue was poisoned during shutdown");
        }
        self.stop.store(true, Ordering::Release);
        self.changed.notify_all();
        drop(guard);
    }
}

struct ClockRecovery {
    filtered_error: f64,
    integral: f64,
}

impl ClockRecovery {
    fn new() -> Self {
        Self {
            filtered_error: 0.0,
            integral: 0.0,
        }
    }

    fn ratio(&mut self, available: usize, target: usize, rate: f64, seconds: f64) -> f64 {
        let error = (available as f64 - target as f64) / rate;
        let alpha = 1.0 - (-seconds / FILTER_SECONDS).exp();
        self.filtered_error += alpha * (error - self.filtered_error);
        let integral = (self.integral + INTEGRAL_GAIN * self.filtered_error * seconds)
            .clamp(-MAX_CORRECTION, MAX_CORRECTION);
        let correction = PROPORTIONAL_GAIN * self.filtered_error + integral;
        if correction.abs() < MAX_CORRECTION || correction * self.filtered_error < 0.0 {
            self.integral = integral;
        }
        1.0 - (PROPORTIONAL_GAIN * self.filtered_error + self.integral)
            .clamp(-MAX_CORRECTION, MAX_CORRECTION)
    }
}

pub(crate) struct ClockedStream {
    queue: Arc<FrameQueue>,
    producer: JoinHandle<()>,
    consumer: JoinHandle<()>,
}

impl ClockedStream {
    pub(crate) fn start(
        source: impl Read + Send + 'static,
        destination: impl Write + Send + 'static,
        graph: Arc<Mutex<Graph>>,
        errors: Arc<Mutex<Option<String>>>,
        stop: Arc<AtomicBool>,
        device: &Device,
    ) -> Result<Self, ConfigError> {
        let count = device.buffer_size.clamp(64.0, 8192.0) as usize;
        let rate = device.sample_rate;
        let format = PcmFormat::from_bits(device.bit_depth)?;
        let parameters = SincInterpolationParameters::new(256, WindowFunction::BlackmanHarris2);
        let resampler =
            Async::<f32>::new_sinc(1.0, 1.02, &parameters, count, 2, FixedAsync::Output)
                .map_err(|error| ConfigError(error.to_string()))?;
        let queue = Arc::new(FrameQueue::new(rate, count, stop));
        let playback_queue = Arc::clone(&queue);
        let playback_errors = Arc::clone(&errors);
        let consumer = thread::Builder::new()
            .name("audiofx-playback".to_owned())
            .spawn(move || {
                let result = play(destination, resampler, &playback_queue, count, rate, format);
                finish(result, &playback_queue, &playback_errors);
            })
            .map_err(|error| ConfigError(format!("Cannot start playback worker: {error}")))?;
        let capture_queue = Arc::clone(&queue);
        let producer = thread::Builder::new()
            .name("audiofx-capture".to_owned())
            .spawn(move || {
                let result = capture(source, &graph, &capture_queue, count, format);
                finish(result, &capture_queue, &errors);
            });
        match producer {
            Ok(producer) => Ok(Self {
                queue,
                producer,
                consumer,
            }),
            Err(error) => {
                queue.cancel();
                consumer.join().map_err(|_| {
                    ConfigError(format!(
                        "Capture startup failed: {error}; playback cleanup panicked"
                    ))
                })?;
                Err(ConfigError(format!("Cannot start capture worker: {error}")))
            }
        }
    }

    pub(crate) fn running(&self) -> bool {
        !self.producer.is_finished() && !self.consumer.is_finished()
    }

    pub(crate) fn cancel(&self) {
        self.queue.cancel();
    }

    pub(crate) fn join(self) -> Result<(), ConfigError> {
        let producer = self.producer.join();
        let consumer = self.consumer.join();
        if producer.is_err() || consumer.is_err() {
            return Err(ConfigError(
                "An audio transport worker terminated unexpectedly".to_owned(),
            ));
        }
        Ok(())
    }
}

fn finish(result: Result<(), ConfigError>, queue: &FrameQueue, errors: &Mutex<Option<String>>) {
    if let Err(error) = result {
        if !queue.stop.load(Ordering::Acquire) {
            let message = error.to_string();
            tracing::error!(error = %message, "Audio transport stopped");
            match errors.lock() {
                Ok(mut errors) => *errors = Some(message),
                Err(poison) => {
                    tracing::error!(error = %poison, "Cannot publish audio transport failure")
                }
            }
        }
    }
    queue.cancel();
}

fn capture(
    mut source: impl Read,
    graph: &Mutex<Graph>,
    queue: &FrameQueue,
    count: usize,
    format: PcmFormat,
) -> Result<(), ConfigError> {
    let mut bytes = vec![0_u8; count * 2 * format.sample_bytes()];
    let mut frames = vec![[0.0; 2]; count];
    while !queue.stop.load(Ordering::Acquire) {
        source
            .read_exact(&mut bytes)
            .map_err(|error| ConfigError(format!("ALSA capture ended: {error}")))?;
        format.decode(&bytes, &mut frames);
        graph
            .lock()
            .map_err(|error| ConfigError(error.to_string()))?
            .process(&mut frames)?;
        queue.push(&frames)?;
    }
    Ok(())
}

fn play(
    mut destination: impl Write,
    mut resampler: Async<f32>,
    queue: &FrameQueue,
    count: usize,
    rate: f64,
    format: PcmFormat,
) -> Result<(), ConfigError> {
    let mut input = vec![[0.0; 2]; resampler.input_frames_max()];
    let mut output = vec![[0.0; 2]; resampler.output_frames_max()];
    let mut bytes = vec![0_u8; output.len() * 2 * format.sample_bytes()];
    let mut recovery = ClockRecovery::new();
    let mut prime = true;
    while !queue.stop.load(Ordering::Acquire) {
        let needed = resampler.input_frames_next();
        let Some(available) = queue.take(&mut input[..needed], prime)? else {
            break;
        };
        prime = false;
        let input_adapter = InterleavedSlice::new(input[..needed].as_flattened(), 2, needed)
            .map_err(|error| ConfigError(error.to_string()))?;
        let output_length = output.len();
        let mut output_adapter =
            InterleavedSlice::new_mut(output.as_flattened_mut(), 2, output_length)
                .map_err(|error| ConfigError(error.to_string()))?;
        let (consumed, produced) = resampler
            .process_into_buffer(&input_adapter, &mut output_adapter, None)
            .map_err(|error| ConfigError(error.to_string()))?;
        if consumed != needed || produced != count {
            return Err(ConfigError(
                "Clock resampler returned an unexpected frame count".to_owned(),
            ));
        }
        let encoded = &mut bytes[..produced * 2 * format.sample_bytes()];
        format.encode(&output[..produced], encoded);
        destination
            .write_all(encoded)
            .map_err(|error| ConfigError(format!("ALSA playback ended: {error}")))?;
        let ratio = recovery.ratio(available, queue.target, rate, count as f64 / rate);
        resampler
            .set_resample_ratio(ratio, false)
            .map_err(|error| ConfigError(error.to_string()))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{ClockRecovery, FrameQueue};
    use std::sync::Arc;
    use std::sync::atomic::AtomicBool;

    #[test]
    fn recovery_tracks_both_clock_directions_without_emptying_the_queue() {
        let rate = 48_000.0;
        let target = 4_800;
        let block = 512.0;
        let mut queued = target as f64 * 3.0;
        let mut recovery = ClockRecovery::new();
        for step in 0..60_000 {
            let drift = if step < 30_000 { 0.002 } else { -0.002 };
            let ratio = recovery.ratio(queued.round() as usize, target, rate, block / rate);
            queued += block * (1.0 + drift) - block / ratio;
            assert!(queued > block && queued < target as f64 * 4.0);
            if step == 29_999 || step == 59_999 {
                assert!((queued - target as f64).abs() < target as f64 * 0.02);
                assert!((ratio - 1.0 / (1.0 + drift)).abs() < 0.0001);
            }
        }
    }

    #[test]
    fn cancellation_releases_an_unprimed_queue() -> Result<(), crate::config::ConfigError> {
        let queue = FrameQueue::new(48_000.0, 512, Arc::new(AtomicBool::new(false)));
        queue.cancel();
        let mut output = [[0.0; 2]; 512];
        assert_eq!(queue.take(&mut output, true)?, None);
        queue.push(&output)?;
        assert_eq!(
            queue
                .frames
                .lock()
                .map_err(|error| crate::config::ConfigError(error.to_string()))?
                .len(),
            0
        );
        Ok(())
    }
}
