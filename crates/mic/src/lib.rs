//! 48 kHz mono microphone uplink. Each negotiated rd.mic.v1 datagram is one 20 ms
//! frame: 0x10 (Opus) or 0x11 (silence), a big-endian u32 sequence, then payload.
//! Capture and transmission start only when the caller opens a source and consumes frames.
mod capture;
mod playback;
pub use capture::{CaptureError, Microphone, PcmSource};
pub use playback::{device_names, named_device, Playback};

pub const CHANNEL: &str = "rd.mic.v1";
pub const RATE: u32 = 48_000;
pub const SAMPLES: usize = 960;
pub const MAX_OPUS: usize = 1275;
pub type Pcm = [i16; SAMPLES];

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("gain must be finite and between -60 and +24 dB")]
    Gain,
    #[error("invalid microphone packet")]
    Packet,
    #[error(transparent)]
    Codec(#[from] opus::Error),
}

#[derive(Debug, Clone, Copy, Default)]
pub struct Controls {
    pub muted: bool,
    /// Suppress low-frequency rumble and expand quiet background between phrases.
    pub noise_reduction: bool,
    pub gain_db: f32,
}
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Levels {
    /// Linear full scale, measured after gain, suppression and mute.
    pub rms: f32,
    pub peak: f32,
}
impl Levels {
    pub fn from_pcm(samples: &[i16]) -> Self {
        if samples.is_empty() {
            return Self::default();
        }
        let mut sum = 0.;
        let mut peak: f32 = 0.;
        for &v in samples {
            let x = f32::from(v) / 32768.;
            sum += x * x;
            peak = peak.max(x.abs());
        }
        Self {
            rms: (sum / samples.len() as f32).sqrt(),
            peak,
        }
    }
}

#[derive(Default)]
struct Filter {
    previous_input: f32,
    high_pass: f32,
    envelope: f32,
}
impl Filter {
    fn sample(&mut self, input: f32) -> f32 {
        // One-pole 80 Hz high pass, then a downward expander with a 30 ms release.
        self.high_pass = 0.9896 * (self.high_pass + input - self.previous_input);
        self.previous_input = input;
        self.envelope = self.high_pass.abs().max(self.envelope * 0.9993);
        self.high_pass * (self.envelope / 0.012).min(1.).powi(2)
    }
}

pub struct Encoded {
    pub packet: Vec<u8>,
    pub levels: Levels,
}
pub struct Sender {
    codec: opus::Encoder,
    controls: Controls,
    gain: f32,
    filter: Filter,
    seq: u32,
}
impl Sender {
    pub fn new() -> Result<Self, Error> {
        let mut codec = opus::Encoder::new(RATE, opus::Channels::Mono, opus::Application::Voip)?;
        codec.set_bitrate(opus::Bitrate::Bits(32_000))?;
        codec.set_signal(opus::Signal::Voice)?;
        Ok(Self {
            codec,
            controls: Controls::default(),
            gain: 1.,
            filter: Filter::default(),
            seq: 0,
        })
    }
    pub fn set_controls(&mut self, controls: Controls) -> Result<(), Error> {
        if !(-60.0..=24.0).contains(&controls.gain_db) {
            return Err(Error::Gain);
        }
        if controls.muted != self.controls.muted {
            self.codec.reset_state()?;
            self.filter = Filter::default();
        }
        if controls.noise_reduction != self.controls.noise_reduction {
            self.filter = Filter::default();
        }
        self.gain = 10.0_f32.powf(controls.gain_db / 20.);
        self.controls = controls;
        Ok(())
    }
    pub fn controls(&self) -> Controls {
        self.controls
    }

    pub fn encode(&mut self, input: &Pcm) -> Result<Encoded, Error> {
        let mut packet = Vec::with_capacity(if self.controls.muted { 5 } else { 128 });
        packet.push(if self.controls.muted { 0x11 } else { 0x10 });
        packet.extend(self.seq.to_be_bytes());
        let mut samples = [0; SAMPLES];
        if !self.controls.muted {
            for (out, &v) in samples.iter_mut().zip(input) {
                let x = f32::from(v) / 32768.;
                let x = if self.controls.noise_reduction {
                    self.filter.sample(x)
                } else {
                    x
                };
                *out = (x * self.gain * 32768.).round() as i16;
            }
            let mut data = [0; MAX_OPUS];
            let bytes = self.codec.encode(&samples, &mut data)?;
            packet.extend_from_slice(&data[..bytes]);
        }
        self.seq = self.seq.wrapping_add(1);
        Ok(Encoded {
            packet,
            levels: Levels::from_pcm(&samples),
        })
    }
}

pub struct Receiver {
    codec: opus::Decoder,
    last: Option<u32>,
    muted: bool,
}
impl Receiver {
    pub fn new() -> Result<Self, Error> {
        Ok(Self {
            codec: opus::Decoder::new(RATE, opus::Channels::Mono)?,
            last: None,
            muted: true,
        })
    }

    /// Decodes a single datagram. A duplicate or reordered sequence returns None.
    pub fn decode(&mut self, packet: &[u8]) -> Result<Option<Pcm>, Error> {
        if !(5..=5 + MAX_OPUS).contains(&packet.len()) {
            return Err(Error::Packet);
        }
        let seq = u32::from_be_bytes(packet[1..5].try_into().expect("checked header"));
        let payload = &packet[5..];
        let muted = match packet[0] {
            0x10 if !payload.is_empty()
                && self.codec.get_nb_samples(payload)? == SAMPLES
                && opus::packet::get_nb_channels(payload)? == opus::Channels::Mono =>
            {
                false
            }
            0x11 if payload.is_empty() => true,
            _ => return Err(Error::Packet),
        };
        let advance = self.last.map_or(1, |last| seq.wrapping_sub(last) as i32);
        if advance <= 0 {
            return Ok(None);
        }
        let mut out = [0; SAMPLES];
        if muted != self.muted || advance > 4 {
            self.codec.reset_state()?;
        } else if !muted {
            for _ in 1..advance {
                self.codec.decode(&[], &mut out, false)?;
            }
        }
        if !muted && self.codec.decode(payload, &mut out, false)? != SAMPLES {
            return Err(Error::Packet);
        }
        self.last = Some(seq);
        self.muted = muted;
        Ok(Some(out))
    }
}
