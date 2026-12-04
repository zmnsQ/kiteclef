use super::{Kind, Options, Permission};
use anyhow::{bail, ensure, Result};
use rd_gamepad::runtime::{NativeSink, Physical};
use rd_gamepad::{Frame, Input, Motors, PadSink, PadState, PhysicalSlots, RemotePads, SLOTS};
use rd_mic::{Microphone, Pcm, PcmSource, Playback};
use std::{
    io,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};
use tokio::sync::mpsc;

#[derive(Default, Debug, Clone, serde::Serialize)]
pub(super) struct Metrics {
    pub active: bool,
    pub frames: u64,
    pub rumble: u64,
    pub rumble_failed: u64,
    pub rms: f32,
    pub peak: f32,
    pub connected: [bool; SLOTS],
    pub generations: [u32; SLOTS],
    pub physical_ids: [Option<String>; SLOTS],
    // Filled only by the synthetic endpoints. Physical input stays in the data plane.
    pub fixture_axes: [Option<i16>; SLOTS],
    pub fixture_rumble: Option<(u8, u16, u16, u16)>,
}
pub(super) enum Event {
    Data(Kind, u64, Vec<u8>),
    End(Kind, u64, String),
}
pub(super) enum Incoming {
    Data(Vec<u8>),
    Bindings([Option<String>; SLOTS]),
    TestRumble(u8),
}
pub(super) struct Worker {
    pub metrics: Arc<Mutex<Metrics>>,
    cancel: Arc<AtomicBool>,
    pub tx: mpsc::Sender<Incoming>,
}
impl Drop for Worker {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Release);
    }
}
impl Worker {
    pub fn new(
        permission: Permission,
        host: bool,
        epoch: u64,
        options: Options,
        test: bool,
        events: mpsc::Sender<Event>,
        lease: Arc<Mutex<()>>,
    ) -> Result<Self> {
        let kind = permission.kind;
        let (tx, rx) = mpsc::channel(64);
        let cancel = Arc::new(AtomicBool::new(false));
        let metrics = Arc::new(Mutex::new(Metrics::default()));
        let worker = Self {
            metrics: metrics.clone(),
            cancel: cancel.clone(),
            tx,
        };
        thread::Builder::new()
            .name(format!("rd-{}", kind.name()))
            .spawn(move || {
                let io = Io {
                    kind,
                    epoch,
                    metrics,
                    cancel,
                    rx,
                    events: events.clone(),
                    permission,
                };
                // Finish releasing the old physical stream and virtual pads
                // before a newly consented epoch can reopen the same device.
                let _lease = lease
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
                if !io.running() {
                    return;
                }
                let result = match (kind, host) {
                    (Kind::Mic, false) => capture_mic(io, options, test),
                    (Kind::Mic, true) => play_mic(io, options, test),
                    (Kind::Pad, false) => capture_pads(io, options, test),
                    (Kind::Pad, true) => receive_pads(io, test),
                };
                if let Err(e) = result {
                    let _ = events.blocking_send(Event::End(kind, epoch, e.to_string()));
                }
            })?;
        Ok(worker)
    }
}
struct Io {
    kind: Kind,
    epoch: u64,
    metrics: Arc<Mutex<Metrics>>,
    cancel: Arc<AtomicBool>,
    rx: mpsc::Receiver<Incoming>,
    events: mpsc::Sender<Event>,
    permission: Permission,
}
impl Io {
    fn running(&self) -> bool {
        !self.cancel.load(Ordering::Acquire) && !self.events.is_closed() && self.permission.valid()
    }
    fn report(&self, f: impl FnOnce(&mut Metrics)) {
        if let Ok(mut m) = self.metrics.lock() {
            f(&mut m);
        }
    }
    fn start(&self) {
        self.report(|m| m.active = true);
    }
    fn send(&self, bytes: Vec<u8>) -> Result<()> {
        if !self.running() {
            return Ok(());
        }
        match self
            .events
            .try_send(Event::Data(self.kind, self.epoch, bytes))
        {
            Ok(()) => Ok(()),
            Err(mpsc::error::TrySendError::Full(_)) if self.kind == Kind::Mic => Ok(()),
            Err(_) => bail!("local transport busy or closed"),
        }
    }
}
fn capture_mic(io: Io, opts: Options, test: bool) -> Result<()> {
    let mut encoder = rd_mic::Sender::new()?;
    encoder.set_controls(opts.controls)?;
    let mut capture = if test || opts.controls.muted {
        None
    } else if opts.device.is_empty() {
        Some(Microphone::open_default()?)
    } else {
        Some(Microphone::open(&rd_mic::named_device(
            &opts.device,
            true,
        )?)?)
    };
    io.start();
    let mut seq = 0u32;
    while io.running() {
        let input: Pcm = if let Some(c) = capture.as_mut() {
            match c.read(Duration::from_millis(20)) {
                Ok(p) => p,
                Err(rd_mic::CaptureError::Timeout) => continue,
                Err(e) => return Err(e.into()),
            }
        } else {
            thread::sleep(Duration::from_millis(20));
            std::array::from_fn(|n| {
                if test && !opts.controls.muted {
                    (((n as u32 + seq) % 96) as i16 - 48) * 180
                } else {
                    0
                }
            })
        };
        seq = seq.wrapping_add(1);
        let frame = encoder.encode(&input)?;
        io.report(|m| {
            m.frames += 1;
            m.rms = frame.levels.rms;
            m.peak = frame.levels.peak;
        });
        io.send(frame.packet)?;
    }
    Ok(())
}
fn play_mic(mut io: Io, opts: Options, test: bool) -> Result<()> {
    let mut decoder = rd_mic::Receiver::new()?;
    // Only a local choice can specify where decrypted microphone audio plays.
    let mut output = if test {
        None
    } else {
        Some(Playback::open(&opts.device)?)
    };
    io.start();
    while io.running() {
        match io.rx.try_recv() {
            Ok(Incoming::Data(packet)) => {
                if let Some(pcm) = decoder.decode(&packet)? {
                    if !io.running() {
                        break;
                    }
                    if let Some(o) = &mut output {
                        o.write(&pcm)?;
                    }
                    let level = rd_mic::Levels::from_pcm(&pcm);
                    io.report(|m| {
                        m.frames += 1;
                        m.rms = level.rms;
                        m.peak = level.peak;
                    });
                }
            }
            Ok(_) => {}
            Err(mpsc::error::TryRecvError::Empty) => thread::sleep(Duration::from_millis(3)),
            Err(mpsc::error::TryRecvError::Disconnected) => break,
        }
    }
    Ok(())
}
fn capture_pads(mut io: Io, opts: Options, test: bool) -> Result<()> {
    let mut pads: [Option<Physical>; SLOTS] = std::array::from_fn(|_| None);
    let mut bound: [Option<String>; SLOTS] = Default::default();
    let mut desired = opts.bindings;
    let mut retry = [Duration::ZERO; SLOTS];
    let mut slots = PhysicalSlots::default();
    let start = Instant::now();
    let mut previous = [None; SLOTS];
    let mut sent = [None; SLOTS];
    io.start();
    while io.running() {
        let now = start.elapsed();
        while let Ok(incoming) = io.rx.try_recv() {
            let bytes = match incoming {
                Incoming::Data(bytes) => bytes,
                Incoming::Bindings(bindings) => {
                    desired = bindings;
                    continue;
                }
                Incoming::TestRumble(_) => continue,
            };
            if !io.running() {
                break;
            }
            if let Some((slot, motors)) = slots.feedback(&bytes, now)? {
                if let Some(p) = &mut pads[slot as usize] {
                    if p.rumble(motors).is_err() {
                        // A controller without actuators still forwards its input.
                        io.report(|m| m.rumble_failed += 1);
                        continue;
                    }
                }
                io.report(|m| {
                    m.rumble += 1;
                    if test {
                        m.fixture_rumble =
                            Some((slot, motors.left, motors.right, motors.duration_ms));
                    }
                });
            }
        }
        for i in 0..SLOTS {
            if bound[i] != desired[i] {
                // An unplug/replacement retires the previous generation before
                // the next pad can inherit the slot or receive its vibration.
                for frame in slots.sample(i as u8, None, now)? {
                    io.send(frame.encode()?)?;
                }
                pads[i] = None;
                previous[i] = None;
                sent[i] = None;
                retry[i] = Duration::ZERO;
                bound[i] = desired[i].clone();
                io.report(|m| {
                    m.connected[i] = false;
                    m.generations[i] = 0;
                    m.physical_ids[i] = bound[i].clone();
                });
            }
            let Some(id) = bound[i].as_deref() else {
                continue;
            };
            if !test && pads[i].is_none() && now >= retry[i] {
                pads[i] = Physical::open(id).ok();
                retry[i] = now + Duration::from_millis(500);
            }
            let sample = if test {
                Some(PadState {
                    buttons: if now.as_millis() / 100 % 2 == 0 {
                        rd_gamepad::button::SOUTH
                    } else {
                        0
                    },
                    sticks: [i as i16 * 123, 0, 0, 0],
                    ..Default::default()
                })
            } else if let Some(p) = &mut pads[i] {
                match p.sample() {
                    Ok(Some(s)) => Some(s),
                    _ => {
                        pads[i] = None;
                        None
                    }
                }
            } else {
                None
            };
            if previous[i] == sample
                && sent[i]
                    .is_some_and(|t: Duration| now.saturating_sub(t) < Duration::from_millis(180))
            {
                continue;
            }
            for frame in slots.sample(i as u8, sample, now)? {
                io.send(frame.encode()?)?;
                io.report(|m| {
                    m.frames += 1;
                    m.generations[i] = if sample.is_some() {
                        frame.generation
                    } else {
                        0
                    };
                });
            }
            previous[i] = sample;
            sent[i] = Some(now);
            io.report(|m| m.connected[i] = sample.is_some());
        }
        thread::sleep(Duration::from_millis(8));
    }
    Ok(())
}
enum Sink {
    Native(NativeSink),
    Fixture,
}
impl PadSink for Sink {
    fn submit(&mut self, s: u8, p: Option<PadState>) -> io::Result<()> {
        match self {
            Self::Native(n) => n.submit(s, p),
            Self::Fixture => Ok(()),
        }
    }
}
fn receive_pads(mut io: Io, test: bool) -> Result<()> {
    let mut pads = RemotePads::new(if test {
        Sink::Fixture
    } else {
        Sink::Native(NativeSink::open()?)
    });
    let start = Instant::now();
    io.start();
    while io.running() {
        let now = start.elapsed();
        let mut feedback = vec![];
        for _ in 0..32 {
            if !io.running() {
                break;
            }
            match io.rx.try_recv() {
                Ok(Incoming::Data(bytes)) => {
                    let frame = Frame::decode(&bytes)?;
                    if pads.receive(&bytes, now)? {
                        io.report(|m| {
                            m.frames += 1;
                            if test {
                                if let Input::State(s) = frame.input {
                                    m.fixture_axes[frame.slot as usize] = Some(s.sticks[0]);
                                }
                            }
                            let i = frame.slot as usize;
                            m.connected[i] = !matches!(frame.input, Input::Disconnect);
                            m.generations[i] = if m.connected[i] { frame.generation } else { 0 };
                        });
                    }
                }
                Ok(Incoming::Bindings(_)) => continue,
                Ok(Incoming::TestRumble(slot)) => {
                    ensure!(test, "fixture disabled");
                    feedback.push((
                        slot,
                        Motors {
                            left: 3800,
                            right: 7600,
                            duration_ms: 50,
                        },
                    ));
                }
                Err(_) => break,
            }
        }
        pads.tick(now, Duration::from_millis(650))?;
        io.report(|m| m.connected = pads.connected());
        if let Sink::Native(n) = pads.sink_mut() {
            feedback.extend(n.feedback()?);
        }
        for (slot, motors) in feedback {
            if let Some(f) = pads.feedback_frame(slot, motors)? {
                io.send(f.encode()?)?;
                io.report(|m| m.rumble += 1);
            }
        }
        thread::sleep(Duration::from_millis(4));
    }
    pads.disconnect()?;
    Ok(())
}
