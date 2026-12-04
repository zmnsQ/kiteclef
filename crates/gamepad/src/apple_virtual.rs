//! A generic HID gamepad for macOS hosts signed with the virtual HID entitlement.
use crate::{button, dpad, PadSink, PadState, SLOTS};
use std::{ffi::c_void, io, ptr::NonNull};

extern "C" {
    fn rd_virtual_pad_permitted() -> bool;
    fn rd_virtual_pad_create(slot: u8) -> *mut c_void;
    fn rd_virtual_pad_report(pad: *mut c_void, report: *const u8) -> bool;
    fn rd_virtual_pad_release(pad: *mut c_void);
}

pub(crate) fn permitted() -> bool {
    unsafe { rd_virtual_pad_permitted() }
}

fn report(state: PadState) -> [u8; 13] {
    let keys = [
        button::SOUTH,
        button::EAST,
        button::WEST,
        button::NORTH,
        button::LEFT_SHOULDER,
        button::RIGHT_SHOULDER,
        button::BACK,
        button::START,
        button::LEFT_THUMB,
        button::RIGHT_THUMB,
        button::GUIDE,
    ];
    let mut buttons: u16 = 0;
    for (i, key) in keys.iter().enumerate() {
        if state.buttons & key != 0 {
            buttons |= 1 << i;
        }
    }
    let mut bytes = [0; 13];
    bytes[..2].copy_from_slice(&buttons.to_le_bytes());
    bytes[2] = match dpad::normalized(state.dpad) {
        1 => 0,
        9 => 1,
        8 => 2,
        10 => 3,
        2 => 4,
        6 => 5,
        4 => 6,
        5 => 7,
        _ => 8,
    };
    for (i, axis) in state.sticks.into_iter().enumerate() {
        let value = if i % 2 == 1 {
            axis.saturating_neg()
        } else {
            axis
        };
        bytes[3 + i * 2..5 + i * 2].copy_from_slice(&value.to_le_bytes());
    }
    bytes[11..].copy_from_slice(&state.triggers);
    bytes
}

struct Device(NonNull<c_void>);
// The owned IOKit object uses its system dispatch queue; Rust serializes
// reports/removal through the mutable slot owner. No callbacks enter Rust.
unsafe impl Send for Device {}
impl Drop for Device {
    fn drop(&mut self) {
        unsafe {
            rd_virtual_pad_report(self.0.as_ptr(), report(PadState::default()).as_ptr());
            rd_virtual_pad_release(self.0.as_ptr());
        }
    }
}

#[derive(Default)]
pub(crate) struct VirtualPads([Option<Device>; SLOTS]);
impl PadSink for VirtualPads {
    fn submit(&mut self, slot: u8, state: Option<PadState>) -> io::Result<()> {
        let entry = self
            .0
            .get_mut(usize::from(slot))
            .ok_or(io::ErrorKind::InvalidInput)?;
        let Some(state) = state else {
            *entry = None;
            return Ok(());
        };
        if entry.is_none() {
            let raw = NonNull::new(unsafe { rd_virtual_pad_create(slot) }).ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "macOS did not grant virtual gamepad access",
                )
            })?;
            *entry = Some(Device(raw));
        }
        let device = entry.as_ref().expect("created device");
        if !unsafe { rd_virtual_pad_report(device.0.as_ptr(), report(state).as_ptr()) } {
            *entry = None;
            return Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "macOS rejected the virtual gamepad report",
            ));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unentitled_process_cannot_mount_a_gamepad() {
        if !permitted() {
            let result = VirtualPads::default().submit(0, Some(PadState::default()));
            assert_eq!(result.unwrap_err().kind(), io::ErrorKind::PermissionDenied);
        }
    }

    #[test]
    fn neutral_and_directional_reports_match_the_gamepad_descriptor() {
        assert_eq!(
            report(PadState::default()),
            [0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        );
        let s = PadState {
            buttons: button::SOUTH | button::GUIDE,
            dpad: dpad::UP | dpad::RIGHT,
            sticks: [256, -1, -256, i16::MIN],
            triggers: [32, 128],
        };
        assert_eq!(report(s), [1, 4, 1, 0, 1, 1, 0, 0, 255, 255, 127, 32, 128]);
    }
}
