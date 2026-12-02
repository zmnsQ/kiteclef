//! User-selected local output for a remote microphone uplink.
use crate::{CaptureError, Pcm, RATE, SAMPLES};
use cpal::{
    traits::{DeviceTrait, HostTrait, StreamTrait},
    FromSample, SampleFormat, SizedSample,
};
use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};

fn backend(error: impl std::fmt::Display) -> CaptureError {
    CaptureError::Backend(error.to_string())
}

pub fn device_names(input: bool) -> Result<Vec<String>, CaptureError> {
    let host = cpal::default_host();
    let devices = if input {
        host.input_devices()
    } else {
        host.output_devices()
    }
    .map_err(backend)?;
    let mut names: Vec<_> = devices.filter_map(|d| d.name().ok()).collect();
    names.sort();
    // CPAL 0.15 has no portable persistent device ID. Ambiguous names must
    // never silently route a microphone to a different device.
    let duplicates: Vec<_> = names
        .windows(2)
        .filter(|s| s[0] == s[1])
        .map(|s| s[0].clone())
        .collect();
    names.retain(|n| !duplicates.contains(n));
    Ok(names)
}

pub fn named_device(name: &str, input: bool) -> Result<cpal::Device, CaptureError> {
    let host = cpal::default_host();
    let mut all = if input {
        host.input_devices()
    } else {
        host.output_devices()
    }
    .map_err(backend)?
    .filter(|d| d.name().is_ok_and(|n| n == name));
    let dev = all.next().ok_or(CaptureError::NoDevice)?;
    if all.next().is_some() {
        return Err(backend("ambiguous audio device name"));
    }
    Ok(dev)
}

pub struct Playback {
    stream: cpal::Stream,
    queue: Arc<Mutex<VecDeque<i16>>>,
    failed: Arc<AtomicBool>,
}
impl Playback {
    pub fn open(name: &str) -> Result<Self, CaptureError> {
        let dev = named_device(name, false)?;
        let cfg = dev.default_output_config().map_err(backend)?;
        let config = cfg.config();
        if config.sample_rate.0 == 0 || config.channels == 0 {
            return Err(backend("invalid audio output format"));
        }
        let queue = Arc::new(Mutex::new(VecDeque::with_capacity(SAMPLES * 4)));
        let failed = Arc::new(AtomicBool::new(false));
        macro_rules! build {
            ($t:ty) => {
                output_stream::<$t>(&dev, &config, queue.clone(), failed.clone())
            };
        }
        let stream = match cfg.sample_format() {
            SampleFormat::F32 => build!(f32),
            SampleFormat::F64 => build!(f64),
            SampleFormat::I8 => build!(i8),
            SampleFormat::I16 => build!(i16),
            SampleFormat::I32 => build!(i32),
            SampleFormat::I64 => build!(i64),
            SampleFormat::U8 => build!(u8),
            SampleFormat::U16 => build!(u16),
            SampleFormat::U32 => build!(u32),
            SampleFormat::U64 => build!(u64),
            _ => return Err(backend("unsupported audio output format")),
        }
        .map_err(backend)?;
        stream.play().map_err(backend)?;
        Ok(Self {
            stream,
            queue,
            failed,
        })
    }
    pub fn write(&mut self, pcm: &Pcm) -> Result<(), CaptureError> {
        if self.failed.load(Ordering::Acquire) {
            return Err(backend("audio output disconnected"));
        }
        let mut q = self
            .queue
            .lock()
            .map_err(|_| backend("audio output closed"))?;
        let excess = (q.len() + SAMPLES).saturating_sub(SAMPLES * 4);
        q.drain(..excess);
        q.extend(pcm.iter().copied());
        Ok(())
    }
}
impl Drop for Playback {
    fn drop(&mut self) {
        let _ = self.stream.pause();
        if let Ok(mut q) = self.queue.lock() {
            q.clear();
        }
    }
}

fn output_stream<T: SizedSample + FromSample<f32>>(
    dev: &cpal::Device,
    config: &cpal::StreamConfig,
    audio: Arc<Mutex<VecDeque<i16>>>,
    failed: Arc<AtomicBool>,
) -> Result<cpal::Stream, cpal::BuildStreamError> {
    let rate = u64::from(config.sample_rate.0);
    let channels = usize::from(config.channels);
    let mut phase = 0u64;
    dev.build_output_stream(
        config,
        move |output: &mut [T], _| {
            let Ok(mut q) = audio.try_lock() else {
                output.fill(T::from_sample(0.));
                return;
            };
            for sample in output.chunks_exact_mut(channels) {
                let a = f32::from(q.front().copied().unwrap_or(0));
                let b = f32::from(q.get(1).copied().unwrap_or(0));
                let v = (a + (b - a) * (phase as f32 / rate as f32)) / 32768.;
                sample.fill(T::from_sample(v));
                phase += u64::from(RATE);
                while phase >= rate {
                    phase -= rate;
                    q.pop_front();
                }
            }
        },
        move |_| failed.store(true, Ordering::Release),
        None,
    )
}
