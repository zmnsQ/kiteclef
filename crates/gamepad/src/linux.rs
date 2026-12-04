//! Linux evdev snapshots/force feedback and a uinput virtual controller per slot.
use crate::{button as b, dpad as d, Motors, PadState};
use evdev::{
    uinput::VirtualDevice, AbsInfo, AbsoluteAxisCode as A, AbsoluteAxisEvent, AttributeSet, Device,
    EventSummary, FFEffect, FFEffectCode, FFEffectData, FFEffectKind, FFReplay, FFTrigger,
    InputEvent, KeyCode as K, KeyEvent, UInputCode, UinputAbsSetup,
};
use nix::fcntl::{fcntl, FcntlArg, OFlag};
use std::{
    io,
    os::fd::AsRawFd,
    path::{Path, PathBuf},
};

const NAME: &str = "RemoteDesktop Virtual Gamepad";
const BUTTONS: [(K, u16); 11] = [
    (K::BTN_SOUTH, b::SOUTH),
    (K::BTN_EAST, b::EAST),
    (K::BTN_WEST, b::WEST),
    (K::BTN_NORTH, b::NORTH),
    (K::BTN_SELECT, b::BACK),
    (K::BTN_START, b::START),
    (K::BTN_MODE, b::GUIDE),
    (K::BTN_TL, b::LEFT_SHOULDER),
    (K::BTN_TR, b::RIGHT_SHOULDER),
    (K::BTN_THUMBL, b::LEFT_THUMB),
    (K::BTN_THUMBR, b::RIGHT_THUMB),
];
const STICKS: [A; 4] = [A::ABS_X, A::ABS_Y, A::ABS_RX, A::ABS_RY];

fn physical(d: &Device) -> bool {
    d.name() != Some(NAME) && d.supported_keys().is_some_and(|k| k.contains(K::BTN_SOUTH))
}

pub struct PhysicalPad {
    device: Device,
    effect: Option<FFEffect>,
}
impl PhysicalPad {
    pub fn devices() -> Vec<(PathBuf, String)> {
        Self::inventory()
            .into_iter()
            .map(|(p, d)| (p, d.name))
            .collect()
    }
    fn key(device: &Device) -> io::Result<String> {
        use std::os::unix::fs::MetadataExt;
        let meta = std::fs::metadata(format!("/proc/self/fd/{}", device.as_raw_fd()))?;
        Ok(format!("evdev:{}:{}", meta.dev(), meta.ino()))
    }
    pub(super) fn inventory() -> Vec<(PathBuf, crate::runtime::Device)> {
        evdev::enumerate()
            .filter(|(_, d)| physical(d))
            .filter_map(|(path, d)| {
                let name = d.name().unwrap_or("Gamepad").to_owned();
                Some((
                    path,
                    crate::runtime::Device {
                        id: Self::key(&d).ok()?,
                        family: crate::runtime::family(&name, "", d.input_id().vendor()),
                        name,
                        usable: true,
                    },
                ))
            })
            .collect()
    }
    pub(super) fn open_registered(id: &str) -> io::Result<Self> {
        let (path, _) = Self::inventory()
            .into_iter()
            .find(|(_, d)| d.id == id)
            .ok_or(io::ErrorKind::NotConnected)?;
        let native = Self::open(path)?;
        if Self::key(&native.device)? != id {
            return Err(io::ErrorKind::NotConnected.into());
        }
        Ok(native)
    }
    pub fn open(path: impl AsRef<Path>) -> io::Result<Self> {
        let device = Device::open(path)?;
        if !physical(&device) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "expected a physical gamepad",
            ));
        }
        Ok(Self {
            device,
            effect: None,
        })
    }
    pub fn sample(&self) -> io::Result<PadState> {
        let keys = self.device.get_key_state()?;
        let axes = self.device.get_abs_state()?;
        let axis = |a: A| axes[usize::from(a.0)];
        let normalized = |a: A| {
            let info = axis(a);
            let range = f64::from(info.maximum) - f64::from(info.minimum);
            (range > 0.)
                .then(|| ((f64::from(info.value) - f64::from(info.minimum)) / range).clamp(0., 1.))
        };
        let mut out = PadState::default();
        for (key, bit) in BUTTONS {
            if keys.contains(key) {
                out.buttons |= bit;
            }
        }
        for (i, a) in STICKS.into_iter().enumerate() {
            if let Some(n) = normalized(a) {
                let n = if i % 2 == 1 { 1. - n } else { n };
                out.sticks[i] = (n * 65535. - 32768.).round() as i16;
            }
        }
        for (i, (primary, hat, button)) in [
            (A::ABS_Z, A::ABS_HAT2Y, K::BTN_TL2),
            (A::ABS_RZ, A::ABS_HAT2X, K::BTN_TR2),
        ]
        .into_iter()
        .enumerate()
        {
            out.triggers[i] = normalized(primary)
                .or_else(|| normalized(hat))
                .map(|v| (v * 255.).round() as u8)
                .unwrap_or(if keys.contains(button) { 255 } else { 0 });
        }
        let x = axis(A::ABS_HAT0X).value;
        let y = axis(A::ABS_HAT0Y).value;
        for (key, bit, hat) in [
            (K::BTN_DPAD_UP, d::UP, y < 0),
            (K::BTN_DPAD_DOWN, d::DOWN, y > 0),
            (K::BTN_DPAD_LEFT, d::LEFT, x < 0),
            (K::BTN_DPAD_RIGHT, d::RIGHT, x > 0),
        ] {
            if keys.contains(key) || hat {
                out.dpad |= bit;
            }
        }
        out.dpad = d::normalized(out.dpad);
        Ok(out)
    }
    pub fn rumble(&mut self, r: Motors) -> io::Result<()> {
        if let Some(mut old) = self.effect.take() {
            old.stop()?;
        }
        if r.duration_ms > 0 && (r.left != 0 || r.right != 0) {
            let mut e = self.device.upload_ff_effect(FFEffectData {
                direction: 0,
                trigger: FFTrigger::default(),
                replay: FFReplay {
                    delay: 0,
                    length: r.duration_ms,
                },
                kind: FFEffectKind::Rumble {
                    strong_magnitude: r.left,
                    weak_magnitude: r.right,
                },
            })?;
            e.play(1)?;
            self.effect = Some(e);
        }
        Ok(())
    }
}

/// One virtual device accepts one simultaneously active rumble effect (two independent motors).
pub struct VirtualPad {
    device: VirtualDevice,
    effect: Option<Motors>,
}
impl VirtualPad {
    pub fn open() -> io::Result<Self> {
        let keys = AttributeSet::from_iter(BUTTONS.map(|(key, _)| key));
        let mut b = VirtualDevice::builder()?
            .name(NAME)
            .with_keys(&keys)?
            .with_ff(&AttributeSet::from_iter([FFEffectCode::FF_RUMBLE]))?
            .with_ff_effects_max(1);
        for (axis, min, max) in STICKS.map(|a| (a, -32768, 32767)).into_iter().chain([
            (A::ABS_Z, 0, 255),
            (A::ABS_RZ, 0, 255),
            (A::ABS_HAT0X, -1, 1),
            (A::ABS_HAT0Y, -1, 1),
        ]) {
            b = b.with_absolute_axis(&UinputAbsSetup::new(
                axis,
                AbsInfo::new(0, min, max, 0, 0, 0),
            ))?;
        }
        let device = b.build()?;
        let fd = device.as_raw_fd();
        let old = OFlag::from_bits_truncate(fcntl(fd, FcntlArg::F_GETFL)?);
        fcntl(fd, FcntlArg::F_SETFL(old | OFlag::O_NONBLOCK))?;
        Ok(Self {
            device,
            effect: None,
        })
    }
    pub fn submit(&mut self, s: PadState) -> io::Result<()> {
        let mut events: Vec<InputEvent> = BUTTONS
            .iter()
            .map(|(k, b)| *KeyEvent::new(*k, i32::from(s.buttons & b != 0)))
            .collect();
        for (i, a) in STICKS.into_iter().enumerate() {
            let n = i32::from(s.sticks[i]);
            let v = if i % 2 == 1 { -1 - n } else { n };
            events.push(*AbsoluteAxisEvent::new(a, v));
        }
        let pressed = |bit| i32::from(s.dpad & bit != 0);
        for (axis, value) in [
            (A::ABS_Z, i32::from(s.triggers[0])),
            (A::ABS_RZ, i32::from(s.triggers[1])),
            (A::ABS_HAT0X, pressed(d::RIGHT) - pressed(d::LEFT)),
            (A::ABS_HAT0Y, pressed(d::DOWN) - pressed(d::UP)),
        ] {
            events.push(*AbsoluteAxisEvent::new(axis, value));
        }
        self.device.emit(&events)
    }

    /// Call regularly on the input loop to acknowledge kernel requests and send reverse rumble frames.
    pub fn feedback(&mut self) -> io::Result<Vec<Motors>> {
        let events: Vec<_> = match self.device.fetch_events() {
            Ok(e) => e.collect(),
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(Vec::new()),
            Err(e) => return Err(e),
        };
        let mut result = Vec::new();
        for event in events {
            match event.destructure() {
                EventSummary::UInput(e, UInputCode::UI_FF_UPLOAD, _) => {
                    let mut upload = self.device.process_ff_upload(e)?;
                    let effect = upload.effect();
                    if let FFEffectKind::Rumble {
                        strong_magnitude,
                        weak_magnitude,
                    } = effect.kind
                    {
                        if effect.replay.delay == 0 && effect.replay.length > 0 {
                            self.effect = Some(Motors {
                                left: strong_magnitude,
                                right: weak_magnitude,
                                duration_ms: effect.replay.length,
                            });
                            upload.set_effect_id(0);
                            upload.set_retval(0);
                            continue;
                        }
                    }
                    upload.set_retval(-nix::libc::EINVAL);
                }
                EventSummary::UInput(e, UInputCode::UI_FF_ERASE, _) => {
                    let mut erase = self.device.process_ff_erase(e)?;
                    self.effect = None;
                    erase.set_retval(0);
                    result.push(Motors::default());
                }
                EventSummary::ForceFeedback(_, FFEffectCode(0), n) => {
                    if n == 0 {
                        result.push(Motors::default());
                    } else if let Some(mut m) = self.effect {
                        m.duration_ms = m
                            .duration_ms
                            .saturating_mul(u16::try_from(n).unwrap_or(u16::MAX));
                        result.push(m);
                    }
                }
                _ => (),
            }
        }
        Ok(result)
    }
}

#[derive(Default)]
pub struct VirtualSlots {
    slots: [Option<VirtualPad>; crate::SLOTS],
}
impl crate::PadSink for VirtualSlots {
    fn submit(&mut self, slot: u8, state: Option<PadState>) -> io::Result<()> {
        let p = self
            .slots
            .get_mut(usize::from(slot))
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "invalid gamepad slot"))?;
        if let Some(s) = state {
            if p.is_none() {
                *p = Some(VirtualPad::open()?);
            }
            p.as_mut().expect("device opened").submit(s)
        } else {
            *p = None;
            Ok(())
        }
    }
}
impl VirtualSlots {
    pub fn feedback(&mut self, slot: u8) -> io::Result<Vec<Motors>> {
        self.slots
            .get_mut(usize::from(slot))
            .and_then(Option::as_mut)
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotConnected, "no such active slot"))?
            .feedback()
    }
}
