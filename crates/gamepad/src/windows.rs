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
