//! Poll physical extended gamepads via GameController on the application's event-loop thread.
use crate::{Motors, PadState, SLOTS};
use std::{ffi::c_void, io, ptr::NonNull};

extern "C" {
    fn rd_pads_list(slots: *mut *mut c_void, capacity: usize) -> usize;
    fn rd_pad_describe(
        pad: *mut c_void,
        id: *mut std::ffi::c_char,
        id_len: usize,
        name: *mut std::ffi::c_char,
        name_len: usize,
    );
    fn rd_pad_poll_events();
    fn rd_pad_start_sampling(pad: *mut c_void);
    fn rd_pad_poll(pad: *mut c_void, state: *mut PadState) -> bool;
    fn rd_pad_rumble(pad: *mut c_void, left: u16, right: u16, ms: u16) -> bool;
    fn rd_pad_release(pad: *mut c_void);
}

pub struct PhysicalPad(NonNull<c_void>);
impl PhysicalPad {
    /// Each handle retains the same physical controller even when enumeration order changes.
    pub fn connected() -> Vec<Self> {
        let mut raw = [std::ptr::null_mut(); SLOTS];
        let count = unsafe { rd_pads_list(raw.as_mut_ptr(), raw.len()) };
        raw[..count]
            .iter()
            .filter_map(|p| NonNull::new(*p).map(Self))
            .collect()
    }
    pub fn enable_background_sampling(&mut self) {
        unsafe { rd_pad_start_sampling(self.0.as_ptr()) }
    }
    pub fn description(&self) -> (String, String) {
        let mut id = [0; 64];
        let mut name = [0; 256];
        unsafe {
            rd_pad_describe(
                self.0.as_ptr(),
                id.as_mut_ptr(),
                id.len(),
                name.as_mut_ptr(),
                name.len(),
            );
            (
                std::ffi::CStr::from_ptr(id.as_ptr())
                    .to_string_lossy()
                    .into_owned(),
                std::ffi::CStr::from_ptr(name.as_ptr())
                    .to_string_lossy()
                    .into_owned(),
            )
        }
    }
    pub fn pump_events() {
        unsafe { rd_pad_poll_events() }
    }
    pub fn sample(&self) -> Option<PadState> {
        let mut s = PadState::default();
        let connected = unsafe { rd_pad_poll(self.0.as_ptr(), &mut s) };
        s.dpad = crate::dpad::normalized(s.dpad);
        connected.then_some(s)
    }
    pub fn rumble(&mut self, r: Motors) -> io::Result<()> {
        if unsafe { rd_pad_rumble(self.0.as_ptr(), r.left, r.right, r.duration_ms) } {
            Ok(())
        } else {
            Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "controller haptics unavailable",
            ))
        }
    }
}

impl Drop for PhysicalPad {
    fn drop(&mut self) {
        unsafe {
            rd_pad_release(self.0.as_ptr());
        }
    }
}
