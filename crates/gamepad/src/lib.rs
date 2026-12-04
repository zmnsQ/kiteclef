//! Four controller slots on a session-scoped, reliable, ordered rd.gamepad.v1 channel.
//! The same slot/generation identifies returning rumble on the reverse channel.
//! Start a new Bank when establishing a new authenticated session.

use std::{fmt, io, time::Duration};

#[cfg(target_os = "linux")]
pub mod linux;
#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(any(windows, test))]
mod vigem;
#[cfg(windows)]
pub mod windows;

#[cfg(target_os = "macos")]
mod apple_virtual;

pub mod runtime;

pub const CHANNEL: &str = "rd.gamepad.v1";
pub const SLOTS: usize = 4;
pub const MAX_FRAME: usize = 23;

/// XInput positions (South/East/West/North correspond to PS cross/circle/square/triangle).
pub mod button {
    pub const START: u16 = 0x10;
    pub const BACK: u16 = 0x20;
    pub const LEFT_THUMB: u16 = 0x40;
    pub const RIGHT_THUMB: u16 = 0x80;
    pub const LEFT_SHOULDER: u16 = 0x100;
    pub const RIGHT_SHOULDER: u16 = 0x200;
    pub const GUIDE: u16 = 0x400;
    pub const SOUTH: u16 = 0x1000;
    pub const EAST: u16 = 0x2000;
    pub const WEST: u16 = 0x4000;
    pub const NORTH: u16 = 0x8000;
    pub const MASK: u16 = 0xf7f0;
}
pub mod dpad {
    pub const UP: u8 = 1;
    pub const DOWN: u8 = 2;
    pub const LEFT: u8 = 4;
    pub const RIGHT: u8 = 8;
    /// Opposing digital directions cancel each other on a single axis.
    pub fn normalized(bits: u8) -> u8 {
        let vertical = bits & 3;
        let horizontal = bits & 12;
        (if vertical == 3 { 0 } else { vertical }) | (if horizontal == 12 { 0 } else { horizontal })
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PadState {
    pub buttons: u16,
    /// LX, LY, RX, RY. Right and up are positive.
    pub sticks: [i16; 4],
    pub triggers: [u8; 2],
    pub dpad: u8,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Motors {
    pub left: u16,
    pub right: u16,
    pub duration_ms: u16,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Input {
    Connect,
    State(PadState),
    Disconnect,
    Rumble(Motors),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Frame {
    pub slot: u8,
    /// Advance on each physical reconnect. Connect starts at sequence zero.
    pub generation: u32,
    /// Independent wrapping counters for controller input and return feedback.
    pub seq: u32,
    pub input: Input,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidFrame;
impl fmt::Display for InvalidFrame {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("invalid rd.gamepad.v1 frame")
    }
}
impl std::error::Error for InvalidFrame {}

impl Frame {
    fn validate(self) -> Result<(), InvalidFrame> {
        if usize::from(self.slot) >= SLOTS
            || matches!(self.input, Input::Connect if self.seq != 0)
            || matches!(self.input, Input::State(s) if s.buttons & !button::MASK != 0 || s.dpad > 15 || s.dpad & 3 == 3 || s.dpad & 12 == 12)
        {
            return Err(InvalidFrame);
        }
        Ok(())
    }

    pub fn encode(self) -> Result<Vec<u8>, InvalidFrame> {
        self.validate()?;
        let mut out = Vec::with_capacity(MAX_FRAME);
        let tag = match self.input {
            Input::Connect => 0x10,
            Input::State(_) => 0x11,
            Input::Disconnect => 0x12,
            Input::Rumble(_) => 0x13,
        };
        out.extend([tag, self.slot]);
        out.extend(self.generation.to_be_bytes());
        out.extend(self.seq.to_be_bytes());
        match self.input {
            Input::State(s) => {
                out.extend(s.buttons.to_be_bytes());
                for v in s.sticks {
                    out.extend(v.to_be_bytes());
                }
                out.extend(s.triggers);
                out.push(s.dpad);
            }
            Input::Rumble(r) => {
                for v in [r.left, r.right, r.duration_ms] {
                    out.extend(v.to_be_bytes());
                }
            }
            _ => (),
        }
        Ok(out)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, InvalidFrame> {
        if bytes.len() < 10 {
            return Err(InvalidFrame);
        }
        let word = |i| u16::from_be_bytes([bytes[i], bytes[i + 1]]);
        let dword = |i| u32::from_be_bytes([bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]]);
        let input = match (bytes[0], bytes.len()) {
            (0x10, 10) => Input::Connect,
            (0x12, 10) => Input::Disconnect,
            (0x11, MAX_FRAME) => Input::State(PadState {
                buttons: word(10),
                sticks: [12, 14, 16, 18].map(|i| word(i) as i16),
                triggers: [bytes[20], bytes[21]],
                dpad: bytes[22],
            }),
            (0x13, 16) => Input::Rumble(Motors {
                left: word(10),
                right: word(12),
                duration_ms: word(14),
            }),
            _ => return Err(InvalidFrame),
        };
        let frame = Self {
            slot: bytes[1],
            generation: dword(2),
            seq: dword(6),
            input,
        };
        frame.validate()?;
        Ok(frame)
    }
}

#[derive(Debug, Clone, Copy, Default)]
struct Entry {
    generation: Option<u32>,
    connected: bool,
    seq: u32,
    feedback_seq: Option<u32>,
    state: PadState,
    feedback: Motors,
    deadline: Duration,
    last_input: Duration,
}

fn newer(n: u32, previous: u32) -> bool {
    (n.wrapping_sub(previous) as i32) > 0
}

/// Returned for each accepted transition, including the neutral report on disconnect.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Update {
    pub slot: u8,
    pub connected: bool,
    pub state: PadState,
    pub motors: Motors,
}
impl Entry {
    fn snapshot(&self, slot: u8) -> Update {
        Update {
            slot,
            connected: self.connected,
            state: self.state,
            motors: self.feedback,
        }
    }
    fn release(&mut self) {
        *self = Self {
            generation: self.generation,
            ..Self::default()
        };
    }
}

#[derive(Clone, Default)]
pub struct Bank {
    slots: [Entry; SLOTS],
}

impl Bank {
    /// Process a frame. Old sequences, departed generations and duplicate packets have no effect.
    pub fn apply(&mut self, frame: Frame, now: Duration) -> Result<Option<Update>, InvalidFrame> {
        frame.validate()?;
        let entry = &mut self.slots[usize::from(frame.slot)];
        if matches!(frame.input, Input::Connect) {
            if entry
                .generation
                .is_some_and(|old| !newer(frame.generation, old))
            {
                return Ok(None);
            }
            *entry = Entry {
                generation: Some(frame.generation),
                connected: true,
                last_input: now,
                ..Entry::default()
            };
        } else {
            if !entry.connected || entry.generation != Some(frame.generation) {
                return Ok(None);
            }
            if let Input::Rumble(motors) = frame.input {
                if entry.feedback_seq.is_some_and(|old| !newer(frame.seq, old)) {
                    return Ok(None);
                }
                entry.feedback_seq = Some(frame.seq);
                entry.feedback = if motors.duration_ms == 0 {
                    Motors::default()
                } else {
                    motors
                };
                entry.deadline =
                    now.saturating_add(Duration::from_millis(motors.duration_ms.into()));
            } else {
                if !newer(frame.seq, entry.seq) {
                    return Ok(None);
                }
                entry.seq = frame.seq;
                entry.last_input = now;
                match frame.input {
                    Input::State(s) => entry.state = s,
                    Input::Disconnect => entry.release(),
                    _ => unreachable!(),
                }
            }
        }
        Ok(Some(entry.snapshot(frame.slot)))
    }

    /// Send a full state heartbeat more frequently than timeout. Apply all returned updates to hardware.
    pub fn tick(&mut self, now: Duration, timeout: Duration) -> Vec<Update> {
        let mut changes = Vec::new();
        for (index, entry) in self
            .slots
            .iter_mut()
            .enumerate()
            .filter(|(_, s)| s.connected)
        {
            if now.saturating_sub(entry.last_input) >= timeout {
                entry.release();
            } else if entry.feedback != Motors::default() && now >= entry.deadline {
                entry.feedback = Motors::default();
            } else {
                continue;
            }
            changes.push(entry.snapshot(index as u8));
        }
        changes
    }

    pub fn disconnect_all(&mut self) -> Vec<Update> {
        self.tick(Duration::MAX, Duration::ZERO)
    }

    pub fn snapshot(&self, slot: u8) -> Option<Update> {
        self.slots.get(usize::from(slot)).map(|s| s.snapshot(slot))
    }
}

/// A per-session virtual-device backend. None removes the device; implementations
/// must accept repeated removal so a failed driver call can be retried.
pub trait PadSink {
    fn submit(&mut self, slot: u8, state: Option<PadState>) -> io::Result<()>;
}

/// Owns the receiving endpoint and its virtual pad lifetime. Call tick for heartbeat expiry.
pub struct RemotePads<S: PadSink> {
    bank: Bank,
    sink: S,
}
impl<S: PadSink> RemotePads<S> {
    pub fn new(sink: S) -> Self {
        Self {
            bank: Bank::default(),
            sink,
        }
    }
    pub fn connected(&self) -> [bool; SLOTS] {
        std::array::from_fn(|i| self.bank.slots[i].connected)
    }
    pub fn sink_mut(&mut self) -> &mut S {
        &mut self.sink
    }

    /// Wrap a motor update from the virtual-device driver for return to its physical controller.
    pub fn feedback_frame(
        &mut self,
        slot: u8,
        motors: Motors,
    ) -> Result<Option<Frame>, InvalidFrame> {
        let e = self
            .bank
            .slots
            .get_mut(usize::from(slot))
            .ok_or(InvalidFrame)?;
        if !e.connected {
            return Ok(None);
        }
        let seq = e.feedback_seq.map_or(0, |seq| seq.wrapping_add(1));
        e.feedback_seq = Some(seq);
        Ok(Some(Frame {
            slot,
            generation: e.generation.expect("connected generation"),
            seq,
            input: Input::Rumble(motors),
        }))
    }

    fn deliver(&mut self, u: Update) -> io::Result<()> {
        if u.connected {
            return self.sink.submit(u.slot, Some(u.state));
        }
        // Attempt removal even if the neutral report fails because the device vanished.
        let neutral = self.sink.submit(u.slot, Some(PadState::default()));
        self.sink.submit(u.slot, None)?;
        neutral
    }
    pub fn receive(&mut self, bytes: &[u8], now: Duration) -> io::Result<bool> {
        let frame =
            Frame::decode(bytes).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        if matches!(frame.input, Input::Rumble(_)) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "rumble is a return-channel command",
            ));
        }
        let mut next = self.bank.clone();
        let Some(update) = next.apply(frame, now).expect("validated frame") else {
            return Ok(false);
        };
        self.deliver(update)?;
        self.bank = next;
        Ok(true)
    }
    pub fn tick(&mut self, now: Duration, timeout: Duration) -> io::Result<()> {
        let mut next = self.bank.clone();
        let mut error = None;
        for u in next.tick(now, timeout) {
            match self.deliver(u) {
                Ok(()) => self.bank.slots[usize::from(u.slot)] = next.slots[usize::from(u.slot)],
                Err(e) => {
                    error.get_or_insert(e);
                }
            }
        }
        error.map_or(Ok(()), Err)
    }
    pub fn disconnect(&mut self) -> io::Result<()> {
        self.tick(Duration::MAX, Duration::ZERO)
    }
}
impl<S: PadSink> Drop for RemotePads<S> {
    fn drop(&mut self) {
        let _ = self.disconnect();
    }
}

/// Physical-device endpoint. Sample each assigned local slot at the heartbeat rate.
/// Send the returned messages, in order, on its authorized gamepad channel.
#[derive(Default)]
pub struct PhysicalSlots {
    bank: Bank,
}
impl PhysicalSlots {
    pub fn sample(
        &mut self,
        slot: u8,
        state: Option<PadState>,
        now: Duration,
    ) -> Result<Vec<Frame>, InvalidFrame> {
        let old = *self.bank.slots.get(usize::from(slot)).ok_or(InvalidFrame)?;
        let mut generation = old.generation.unwrap_or(0);
        let mut seq = old.seq.wrapping_add(1);
        let mut frames = Vec::with_capacity(2);
        let input = match state {
            Some(s) => {
                if !old.connected {
                    generation = generation.wrapping_add(1);
                    frames.push(Frame {
                        slot,
                        generation,
                        seq: 0,
                        input: Input::Connect,
                    });
                    seq = 1;
                }
                Input::State(s)
            }
            None if old.connected => Input::Disconnect,
            None => return Ok(frames),
        };
        let data = Frame {
            slot,
            generation,
            seq,
            input,
        };
        data.validate()?;
        frames.push(data);
        for &frame in &frames {
            self.bank.apply(frame, now)?;
        }
        Ok(frames)
    }
    /// Routes only feedback for the currently connected physical generation.
    pub fn feedback(
        &mut self,
        bytes: &[u8],
        now: Duration,
    ) -> Result<Option<(u8, Motors)>, InvalidFrame> {
        let frame = Frame::decode(bytes)?;
        if !matches!(frame.input, Input::Rumble(_)) {
            return Err(InvalidFrame);
        }
        Ok(self.bank.apply(frame, now)?.map(|u| (u.slot, u.motors)))
    }
}
