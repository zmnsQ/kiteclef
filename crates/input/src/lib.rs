//! USB HID keyboard/mouse state and relative motion accumulation.
//!
//! Wire payloads follow protocol/v1/channel.schema.json:
//! - input.key    { usage: u8 (0..=255), down: bool }
//! - input.button { button: left|right|middle|back|forward, down: bool }
//! - input.state  { keys: [u8], buttons: [button] }
//! - input.motion { x_total: i32, y_total: i32 }

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MouseButton {
    Left,
    Right,
    Middle,
    Back,
    Forward,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InputStatePayload {
    pub keys: Vec<u8>,
    pub buttons: Vec<MouseButton>,
}

impl InputStatePayload {
    pub fn empty() -> Self {
        Self {
            keys: Vec::new(),
            buttons: Vec::new(),
        }
    }

    pub fn is_empty(&self) -> bool {
        self.keys.is_empty() && self.buttons.is_empty()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeyPayload {
    pub usage: u8,
    pub down: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ButtonPayload {
    pub button: MouseButton,
    pub down: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct MotionPayload {
    pub x_total: i32,
    pub y_total: i32,
}

/// Normalized point on the captured display. The host resolves the display locally.
#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct AbsolutePointer {
    pub x: f64,
    pub y: f64,
}

impl AbsolutePointer {
    pub fn checked(value: &serde_json::Value) -> anyhow::Result<Self> {
        let point: Self = serde_json::from_value(value.clone())?;
        anyhow::ensure!(
            (0.0..=1.0).contains(&point.x) && (0.0..=1.0).contains(&point.y),
            "pointer outside display"
        );
        Ok(point)
    }
}

/// Wheel movement in lines. Positive axes scroll right and down.
#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Wheel {
    pub dx: i32,
    pub dy: i32,
}

impl Wheel {
    pub fn checked(value: &serde_json::Value) -> anyhow::Result<Self> {
        let wheel: Self = serde_json::from_value(value.clone())?;
        anyhow::ensure!(
            (-120..=120).contains(&wheel.dx) && (-120..=120).contains(&wheel.dy),
            "wheel delta outside range"
        );
        Ok(wheel)
    }
}

/// Authoritative pressed set for one session generation.
#[derive(Debug, Clone)]
pub struct InputState {
    generation: u32,
    keys: BTreeSet<u8>,
    buttons: BTreeSet<MouseButton>,
}

impl InputState {
    pub fn new(generation: u32) -> Self {
        Self {
            generation,
            keys: BTreeSet::new(),
            buttons: BTreeSet::new(),
        }
    }

    pub fn generation(&self) -> u32 {
        self.generation
    }

    /// Apply a key event. Returns true if the pressed set changed.
    pub fn on_key(&mut self, usage: u8, down: bool) -> bool {
        if down {
            self.keys.insert(usage)
        } else {
            self.keys.remove(&usage)
        }
    }

    /// Apply a mouse button event. Returns true if the pressed set changed.
    pub fn on_button(&mut self, button: MouseButton, down: bool) -> bool {
        if down {
            self.buttons.insert(button)
        } else {
            self.buttons.remove(&button)
        }
    }

    pub fn is_key_down(&self, usage: u8) -> bool {
        self.keys.contains(&usage)
    }

    pub fn is_button_down(&self, button: MouseButton) -> bool {
        self.buttons.contains(&button)
    }

    /// Full pressed set, suitable for input.state.
    pub fn snapshot(&self) -> InputStatePayload {
        InputStatePayload {
            keys: self.keys.iter().copied().collect(),
            buttons: self.buttons.iter().copied().collect(),
        }
    }

    /// Clear all state. Returns the empty set that must be sent to the peer.
    pub fn release_all(&mut self) -> InputStatePayload {
        self.keys.clear();
        self.buttons.clear();
        InputStatePayload::empty()
    }

    /// Local focus loss must release everything to avoid stuck keys.
    pub fn on_focus_lost(&mut self) -> InputStatePayload {
        self.release_all()
    }

    /// Permission revoke must release everything.
    pub fn on_revoke(&mut self) -> InputStatePayload {
        self.release_all()
    }

    /// A new session generation must not inherit pressed state.
    pub fn on_generation_change(&mut self, generation: u32) -> InputStatePayload {
        self.generation = generation;
        self.release_all()
    }
}

/// Accumulates cumulative relative mouse totals and emits deltas.
///
/// The peer sends x_total/y_total from the generation origin. Packets with
/// a non-increasing seq are stale and dropped. A new generation must call
/// reset().
#[derive(Debug, Clone)]
pub struct MotionAccumulator {
    generation: u32,
    last_seq: u64,
    last_total: (i64, i64),
}

impl MotionAccumulator {
    pub fn new(generation: u32) -> Self {
        Self {
            generation,
            last_seq: 0,
            last_total: (0, 0),
        }
    }

    pub fn generation(&self) -> u32 {
        self.generation
    }

    pub fn reset(&mut self) {
        self.last_seq = 0;
        self.last_total = (0, 0);
    }

    pub fn on_generation_change(&mut self, generation: u32) {
        self.generation = generation;
        self.reset();
    }

    /// Returns the delta to inject, or None when stale/duplicate/zero.
    pub fn on_packet(&mut self, seq: u64, motion: MotionPayload) -> Option<(i32, i32)> {
        if seq <= self.last_seq {
            return None;
        }
        self.last_seq = seq;
        let x = motion.x_total as i64;
        let y = motion.y_total as i64;
        let dx = x - self.last_total.0;
        let dy = y - self.last_total.1;
        self.last_total = (x, y);
        if dx == 0 && dy == 0 {
            return None;
        }
        // Clamp to the i32 range expected by platform input APIs.
        Some((
            dx.clamp(i32::MIN as i64, i32::MAX as i64) as i32,
            dy.clamp(i32::MIN as i64, i32::MAX as i64) as i32,
        ))
    }
}
pub mod native;
