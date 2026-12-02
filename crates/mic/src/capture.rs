use crate::{Pcm, RATE, SAMPLES};
use cpal::{
    traits::{DeviceTrait, HostTrait, StreamTrait},
    FromSample, Sample, SampleFormat, SizedSample,
};
use std::{
    sync::{
        atomic::{AtomicU64, Ordering},
        mpsc::{self, Receiver, SyncSender},
        Arc,
    },
    time::Duration,
};

#[derive(Debug, thiserror::Error)]
pub enum CaptureError {
    #[error("no input device available")]
    NoDevice,
    #[error("microphone backend: {0}")]
    Backend(String),
    #[error("timed out waiting for microphone PCM")]
    Timeout,
    #[error("microphone stream closed")]
    Closed,
}
pub trait PcmSource {
    fn read(&mut self, timeout: Duration) -> Result<Pcm, CaptureError>;
}

struct Framer {
    source_rate: u32,
    until_next: u64,
    previous: Option<f32>,
    samples: Pcm,
    used: usize,
}
impl Framer {
    fn new(source_rate: u32) -> Self {
        Self {
            source_rate,
            until_next: 0,
            previous: None,
            samples: [0; SAMPLES],
            used: 0,
        }
    }
    fn push(&mut self, x: f32, emit: &mut impl FnMut(&Pcm)) {
        self.samples[self.used] = (x.clamp(-1., 1.) * 32768.).round() as i16;
        self.used += 1;
        if self.used == SAMPLES {
            emit(&self.samples);
            self.used = 0;
        }
    }
    fn resample(&mut self, x: f32, emit: &mut impl FnMut(&Pcm)) {
        let Some(prev) = self.previous.replace(x) else {
            self.push(x, emit);
            self.until_next = u64::from(self.source_rate);
            return;
        };
        let step = u64::from(RATE);
        while self.until_next <= step {
            let weight = self.until_next as f32 / RATE as f32;
            self.push(prev + (x - prev) * weight, emit);
            self.until_next += u64::from(self.source_rate);
        }
        self.until_next -= step;
    }
}

fn stream<T: SizedSample + Sample>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    frames: SyncSender<Pcm>,
    errors: SyncSender<String>,
    dropped: Arc<AtomicU64>,
) -> Result<cpal::Stream, cpal::BuildStreamError>
where
    f32: FromSample<T>,
{
    let mut framer = Framer::new(config.sample_rate.0);
    let channels = usize::from(config.channels);
    device.build_input_stream(
        config,
        move |data: &[T], _| {
            for channel_frame in data.chunks_exact(channels) {
                let x = channel_frame
                    .iter()
                    .map(|x| f32::from_sample(*x))
                    .sum::<f32>()
                    / channels as f32;
                framer.resample(x, &mut |pcm| {
                    if let Err(mpsc::TrySendError::Full(_)) = frames.try_send(*pcm) {
                        dropped.fetch_add(1, Ordering::Relaxed);
                    }
                });
            }
        },
        move |err| {
            let _ = errors.try_send(err.to_string());
        },
        None,
    )
}

/// Opens the native input only on explicit start. Drop closes the OS stream.
pub struct Microphone {
    _stream: cpal::Stream,
    frames: Receiver<Pcm>,
    errors: Receiver<String>,
    dropped: Arc<AtomicU64>,
}
impl Microphone {
    pub fn open_default() -> Result<Self, CaptureError> {
        let dev = cpal::default_host()
            .default_input_device()
            .ok_or(CaptureError::NoDevice)?;
        Self::open(&dev)
    }
    pub fn open(device: &cpal::Device) -> Result<Self, CaptureError> {
        let cfg = device
            .default_input_config()
            .map_err(|e| CaptureError::Backend(e.to_string()))?;
        let config = cfg.config();
        if config.channels == 0 || config.sample_rate.0 == 0 {
            return Err(CaptureError::Backend("invalid input format".into()));
        }
        let (tx, frames) = mpsc::sync_channel(3);
        let (err_tx, errors) = mpsc::sync_channel(1);
        let dropped = Arc::new(AtomicU64::new(0));
        macro_rules! build {
            ($ty:ty) => {
                stream::<$ty>(device, &config, tx, err_tx, dropped.clone())
            };
        }
        let stream = match cfg.sample_format() {
            SampleFormat::I8 => build!(i8),
            SampleFormat::I16 => build!(i16),
            SampleFormat::I32 => build!(i32),
            SampleFormat::I64 => build!(i64),
            SampleFormat::U8 => build!(u8),
            SampleFormat::U16 => build!(u16),
            SampleFormat::U32 => build!(u32),
            SampleFormat::U64 => build!(u64),
            SampleFormat::F32 => build!(f32),
            SampleFormat::F64 => build!(f64),
            f => {
                return Err(CaptureError::Backend(format!(
                    "unsupported input format {f}"
                )))
            }
        }
        .map_err(|e| CaptureError::Backend(e.to_string()))?;
        stream
            .play()
            .map_err(|e| CaptureError::Backend(e.to_string()))?;
        Ok(Self {
            _stream: stream,
            frames,
            errors,
            dropped,
        })
    }
    pub fn dropped_frames(&self) -> u64 {
        self.dropped.load(Ordering::Relaxed)
    }
}
impl PcmSource for Microphone {
    fn read(&mut self, timeout: Duration) -> Result<Pcm, CaptureError> {
        if let Ok(err) = self.errors.try_recv() {
            return Err(CaptureError::Backend(err));
        }
        self.frames.recv_timeout(timeout).map_err(|err| {
            if let Ok(s) = self.errors.try_recv() {
                return CaptureError::Backend(s);
            }
            match err {
                mpsc::RecvTimeoutError::Timeout => CaptureError::Timeout,
                mpsc::RecvTimeoutError::Disconnected => CaptureError::Closed,
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn sample_rate_conversion_preserves_timing_across_callbacks() {
        for src in [8_000, 44_100, 48_000, 96_000] {
            let mut f = Framer::new(src);
            let mut frames = 0;
            for _ in 0..=src {
                f.resample(0.5, &mut |pcm| {
                    frames += 1;
                    assert!(pcm.iter().all(|&s| s == 16384));
                });
            }
            assert_eq!(frames, 50);
            assert_eq!(f.used, 1);
        }
    }
}
