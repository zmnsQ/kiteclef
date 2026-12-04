//! Physical XInput and virtual ViGEm controllers.
//! Physical XInput capture. Drive tick on the input loop to expire motor commands.
pub use crate::vigem::ViGEmSink;
use crate::{button, Motors, PadState, SLOTS};
use std::{
    io,
    time::{Duration, Instant},
};
use windows_sys::Win32::UI::Input::XboxController::*;

pub struct XInput {
    deadlines: [Option<Instant>; SLOTS],
}

impl Default for XInput {
    fn default() -> Self {
        Self {
            deadlines: [None; SLOTS],
        }
    }
}

fn check_slot(slot: u8) -> io::Result<usize> {
    if usize::from(slot) < SLOTS {
        Ok(usize::from(slot))
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "XInput slot outside 0..4",
        ))
    }
}
impl XInput {
    pub fn connected(slot: u8) -> bool {
        let mut caps = XINPUT_CAPABILITIES::default();
        unsafe { XInputGetCapabilities(u32::from(slot), 0, &mut caps) == 0 }
    }
    pub fn sample(&self, slot: u8) -> io::Result<Option<PadState>> {
        check_slot(slot)?;
        let mut state = XINPUT_STATE::default();
        match unsafe { XInputGetState(slot.into(), &mut state) } {
            0 => {
                let s = state.Gamepad;
                Ok(Some(PadState {
                    buttons: s.wButtons & button::MASK,
                    sticks: [s.sThumbLX, s.sThumbLY, s.sThumbRX, s.sThumbRY],
                    triggers: [s.bLeftTrigger, s.bRightTrigger],
                    dpad: crate::dpad::normalized(s.wButtons as u8),
                }))
            }
            1167 => Ok(None), // ERROR_DEVICE_NOT_CONNECTED
            code => Err(io::Error::from_raw_os_error(code as i32)),
        }
    }
    pub fn rumble(&mut self, slot: u8, r: Motors) -> io::Result<()> {
        let index = check_slot(slot)?;
        let r = if r.duration_ms == 0 {
            Motors::default()
        } else {
            r
        };
        let vib = XINPUT_VIBRATION {
            wLeftMotorSpeed: r.left,
            wRightMotorSpeed: r.right,
        };
        let code = unsafe { XInputSetState(slot.into(), &vib) };
        if code != 0 && !(code == 1167 && r == Motors::default()) {
            return Err(io::Error::from_raw_os_error(code as i32));
        }
        self.deadlines[index] = (r.left != 0 || r.right != 0)
            .then(|| Instant::now() + Duration::from_millis(r.duration_ms.into()));
        Ok(())
    }
    pub fn tick(&mut self) -> io::Result<()> {
        let now = Instant::now();
        for i in 0..SLOTS {
            if self.deadlines[i].is_some_and(|end| now >= end) {
                self.rumble(i as u8, Motors::default())?;
            }
        }
        Ok(())
    }
}
impl Drop for XInput {
    fn drop(&mut self) {
        for i in 0..SLOTS {
            if self.deadlines[i].is_some() {
                let _ = self.rumble(i as u8, Motors::default());
            }
        }
    }
}

// RawGameController and Gamepad refer to the same WinRT object. This avoids
// guessing a physical product name from an unrelated HID/XInput slot index.
use windows::{
    Gaming::Input::{Gamepad, GamepadButtons as B, GamepadVibration, RawGameController},
    Win32::System::WinRT::{RoInitialize, RoUninitialize, RO_INIT_MULTITHREADED},
};

struct Apartment(bool);
impl Apartment {
    fn open() -> Self {
        Self(unsafe { RoInitialize(RO_INIT_MULTITHREADED) }.is_ok())
    }
}
impl Drop for Apartment {
    fn drop(&mut self) {
        if self.0 {
            unsafe { RoUninitialize() };
        }
    }
}
pub struct NamedPad {
    pad: Gamepad,
    deadline: Option<Instant>,
    _apartment: Apartment,
}
impl NamedPad {
    fn list() -> windows::core::Result<Vec<(crate::runtime::Device, Option<Gamepad>)>> {
        let controllers = RawGameController::RawGameControllers()?;
        let mut out = Vec::new();
        for i in 0..controllers.Size()?.min(128) {
            let Ok(raw) = controllers.GetAt(i) else {
                continue;
            };
            let pad = Gamepad::FromGameController(&raw).ok();
            let vendor = raw.HardwareVendorId().unwrap_or(0);
            let name = raw.DisplayName().map(|s| s.to_string()).unwrap_or_default();
            let family = crate::runtime::family(&name, "", vendor);
            // Wheels, sticks and keyboards can also implement this raw API.
            if pad.is_none() && family == "generic" {
                continue;
            }
            let Ok(id) = raw.NonRoamableId() else {
                continue;
            };
            if id.is_empty() {
                continue;
            }
            out.push((
                crate::runtime::Device {
                    id: id.to_string(),
                    name: if name.is_empty() {
                        "Game controller".into()
                    } else {
                        name
                    },
                    family,
                    usable: pad.is_some(),
                },
                pad,
            ));
        }
        Ok(out)
    }
    pub fn devices() -> Vec<crate::runtime::Device> {
        let _apartment = Apartment::open();
        let found = Self::list().unwrap_or_default();
        if !found.is_empty() {
            return found.into_iter().map(|(d, _)| d).collect();
        }
        // Some Windows sessions expose only XInput; it does not publish product names.
        (0..SLOTS as u8)
            .filter(|&i| XInput::connected(i))
            .map(|slot| crate::runtime::Device {
                id: format!("xinput:{slot}"),
                name: format!("XInput controller {}", slot + 1),
                family: "generic",
                usable: true,
            })
            .collect()
    }
    pub fn open(id: &str) -> Option<Self> {
        let apartment = Apartment::open();
        let (_, pad) = Self::list().ok()?.into_iter().find(|(d, _)| d.id == id)?;
        Some(Self {
            pad: pad?,
            deadline: None,
            _apartment: apartment,
        })
    }
    pub fn sample(&mut self) -> io::Result<Option<PadState>> {
        if self.deadline.is_some_and(|t| Instant::now() >= t) {
            self.rumble(Motors::default())?;
        }
        let Ok(s) = self.pad.GetCurrentReading() else {
            return Ok(None);
        };
        let down = |b: B| s.Buttons.0 & b.0 != 0;
        let keys = [
            (B::A, button::SOUTH),
            (B::B, button::EAST),
            (B::X, button::WEST),
            (B::Y, button::NORTH),
            (B::Menu, button::START),
            (B::View, button::BACK),
            (B::LeftShoulder, button::LEFT_SHOULDER),
            (B::RightShoulder, button::RIGHT_SHOULDER),
            (B::LeftThumbstick, button::LEFT_THUMB),
            (B::RightThumbstick, button::RIGHT_THUMB),
        ];
        let buttons = keys
            .into_iter()
            .filter(|(k, _)| down(*k))
            .fold(0, |v, (_, b)| v | b);
        let axis =
            |v: f64| (v.clamp(-1., 1.) * if v < 0. { 32768. } else { 32767. }).round() as i16;
        let direction = [B::DPadUp, B::DPadDown, B::DPadLeft, B::DPadRight]
            .into_iter()
            .enumerate()
            .fold(0, |v, (i, b)| v | ((down(b) as u8) << i));
        Ok(Some(PadState {
            buttons,
            sticks: [
                s.LeftThumbstickX,
                s.LeftThumbstickY,
                s.RightThumbstickX,
                s.RightThumbstickY,
            ]
            .map(axis),
            triggers: [s.LeftTrigger, s.RightTrigger]
                .map(|v| (v.clamp(0., 1.) * 255.).round() as u8),
            dpad: crate::dpad::normalized(direction),
        }))
    }
    pub fn rumble(&mut self, r: Motors) -> io::Result<()> {
        let r = if r.duration_ms == 0 {
            Motors::default()
        } else {
            r
        };
        self.pad
            .SetVibration(GamepadVibration {
                LeftMotor: r.left as f64 / 65535.,
                RightMotor: r.right as f64 / 65535.,
                ..Default::default()
            })
            .map_err(io::Error::other)?;
        self.deadline = (r.left != 0 || r.right != 0)
            .then(|| Instant::now() + Duration::from_millis(r.duration_ms.into()));
        Ok(())
    }
}

pub enum PhysicalController {
    Named(NamedPad),
    XInput(XInput, u8),
}
impl PhysicalController {
    pub fn open(id: &str) -> Option<Self> {
        if let Some(slot) = id
            .strip_prefix("xinput:")
            .and_then(|n| n.parse::<u8>().ok())
        {
            return (slot < 4 && XInput::connected(slot))
                .then(|| Self::XInput(XInput::default(), slot));
        }
        NamedPad::open(id).map(Self::Named)
    }
    pub fn sample(&mut self) -> io::Result<Option<PadState>> {
        match self {
            Self::Named(p) => p.sample(),
            Self::XInput(p, slot) => {
                p.tick()?;
                p.sample(*slot)
            }
        }
    }
    pub fn rumble(&mut self, m: Motors) -> io::Result<()> {
        match self {
            Self::Named(p) => p.rumble(m),
            Self::XInput(p, slot) => p.rumble(*slot, m),
        }
    }
}
