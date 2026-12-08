use super::{invalid, valid_frame, valid_info, LocalEvents, LocalWindow, WindowFactory};
use crate::{BackendError, Bounds, Frame, WindowInfo, WindowState};
use std::{
    ffi::{c_char, c_void, CStr, CString},
    marker::PhantomData,
    ptr::NonNull,
    rc::Rc,
};

#[repr(C)]
#[derive(Clone, Copy)]
struct Rect {
    x: i32,
    y: i32,
    w: u32,
    h: u32,
}
impl From<&Bounds> for Rect {
    fn from(b: &Bounds) -> Self {
        Self {
            x: b.x,
            y: b.y,
            w: b.w,
            h: b.h,
        }
    }
}
#[repr(C)]
struct Events {
    bounds: Rect,
    flags: u32,
}
extern "C" {
    fn rd_client_mac_work_area(out: *mut Rect) -> bool;
    fn rd_client_mac_number(handle: *mut c_void) -> u64;
    fn rd_client_mac_ready() -> bool;
    fn rd_client_mac_pump();
    fn rd_client_mac_set_dock_badge(count: u32);
    fn rd_client_mac_create(
        title: *const c_char,
        b: Rect,
        state: u32,
        closable: bool,
    ) -> *mut c_void;
    fn rd_client_mac_update(
        handle: *mut c_void,
        title: *const c_char,
        b: Rect,
        state: u32,
        closable: bool,
    );
    fn rd_client_mac_present(
        handle: *mut c_void,
        bytes: *const u8,
        size: usize,
        width: u32,
        height: u32,
        stride: u32,
    ) -> bool;
    fn rd_client_mac_request_close(handle: *mut c_void);
    fn rd_client_mac_take_click(handle: *mut c_void, values: *mut f64) -> bool;
    fn rd_client_mac_arm_local_file_drop(handle: *mut c_void) -> bool;
    fn rd_client_mac_cancel_local_file_drop(handle: *mut c_void);
    fn rd_client_mac_take_local_file_drop(handle: *mut c_void) -> *mut c_char;
    fn rd_client_mac_take_events(handle: *mut c_void) -> *mut c_char;
    fn rd_client_mac_free_string(s: *mut c_char);
    fn rd_client_mac_viewport(handle: *mut c_void, values: *mut f64) -> bool;
    fn rd_client_mac_events(handle: *mut c_void) -> Events;
    fn rd_client_mac_set_local_bounds(handle: *mut c_void, b: Rect);
    fn rd_client_mac_surface_count() -> usize;
    fn rd_client_mac_drop(handle: *mut c_void);
    fn rd_client_mac_center_pixel(handle: *mut c_void, rgb: *mut u8) -> bool;
}

fn state(s: &WindowState) -> u32 {
    match s {
        WindowState::Normal => 0,
        WindowState::Minimized => 1,
        WindowState::Maximized => 2,
        WindowState::Focused => 3,
    }
}
pub struct NativeWindows(PhantomData<Rc<()>>);
pub struct NativeWindow(NonNull<c_void>);
impl NativeWindows {
    /// AppKit main-thread worker, no change in accessory/fallback mode.
    pub fn set_dock_badge(&self, count: u32) {
        unsafe { rd_client_mac_set_dock_badge(count) };
    }
    /// Counts native seamless windows on this AppKit desktop for lifecycle diagnostics.
    pub fn live_surface_count(&self) -> usize {
        unsafe { rd_client_mac_surface_count() }
    }
    pub fn work_area(&self) -> Result<Bounds, BackendError> {
        let mut r = Rect {
            x: 0,
            y: 0,
            w: 0,
            h: 0,
        };
        if unsafe { rd_client_mac_work_area(&mut r) } {
            Ok(Bounds {
                x: r.x,
                y: r.y,
                w: r.w,
                h: r.h,
            })
        } else {
            Err(invalid("no primary display"))
        }
    }
    pub fn new() -> Result<Self, BackendError> {
        if unsafe { rd_client_mac_ready() } {
            Ok(Self(PhantomData))
        } else {
            Err(invalid("AppKit requires the main GUI thread"))
        }
    }
}
impl WindowFactory for NativeWindows {
    type Surface = NativeWindow;
    fn create(&mut self, info: &WindowInfo) -> Result<NativeWindow, BackendError> {
        valid_info(info)?;
        let title =
            CString::new(info.title.as_str()).map_err(|_| invalid("invalid window title"))?;
        let p = unsafe {
            rd_client_mac_create(
                title.as_ptr(),
                (&info.bounds).into(),
                state(&info.state),
                info.closable,
            )
        };
        NonNull::new(p)
            .map(NativeWindow)
            .ok_or_else(|| invalid("NSWindow creation failed"))
    }
    fn pump(&mut self) {
        unsafe { rd_client_mac_pump() }
    }
}
impl LocalWindow for NativeWindow {
    fn update(&mut self, info: &WindowInfo) -> Result<(), BackendError> {
        valid_info(info)?;
        let title = CString::new(info.title.as_str()).map_err(|_| invalid("invalid title"))?;
        unsafe {
            rd_client_mac_update(
                self.0.as_ptr(),
                title.as_ptr(),
                (&info.bounds).into(),
                state(&info.state),
                info.closable,
            );
        }
        Ok(())
    }
    fn present(&mut self, frame: &Frame) -> Result<(), BackendError> {
        valid_frame(frame)?;
        if unsafe {
            rd_client_mac_present(
                self.0.as_ptr(),
                frame.bgra.as_ptr(),
                frame.bgra.len(),
                frame.width,
                frame.height,
                frame.stride,
            )
        } {
            Ok(())
        } else {
            Err(invalid("CoreGraphics rejected the BGRA frame"))
        }
    }
    fn take_events(&mut self) -> LocalEvents {
        let ev = unsafe { rd_client_mac_events(self.0.as_ptr()) };
        let b = ev.bounds;
        LocalEvents {
            geometry: (ev.flags & 1 != 0).then_some(Bounds {
                x: b.x,
                y: b.y,
                w: b.w,
                h: b.h,
            }),
            focused: ev.flags & 2 != 0,
            minimized: ev.flags & 4 != 0,
            close: ev.flags & 8 != 0,
        }
    }
}
impl NativeWindow {
    /// Local WindowServer ID for capturing just this presentation surface.
    pub fn native_id(&self) -> u64 {
        unsafe { rd_client_mac_number(self.0.as_ptr()) }
    }
    /// Integrate a custom title bar. These are local desktop bounds and produce user intents.
    pub fn set_local_bounds(&self, b: Bounds) -> Result<(), BackendError> {
        super::valid_local_bounds(b)?;
        unsafe {
            rd_client_mac_set_local_bounds(self.0.as_ptr(), (&b).into());
        }
        Ok(())
    }
    /// Route a local UI close gesture through the same delegate as the native close button.
    pub fn request_close(&self) {
        unsafe {
            rd_client_mac_request_close(self.0.as_ptr());
        }
    }
    /// Image rectangle in top-left-origin content-view coordinates, including letterboxing.
    pub fn content_viewport(&self) -> Option<crate::Viewport> {
        let mut r = [0.; 4];
        unsafe { rd_client_mac_viewport(self.0.as_ptr(), r.as_mut_ptr()) }.then_some(
            crate::Viewport {
                x: r[0],
                y: r[1],
                w: r[2],
                h: r[3],
            },
        )
    }
    pub fn take_content_event(&self) -> Option<(f64, f64, crate::Viewport, [f64; 2])> {
        let mut v = [0.; 8];
        unsafe { rd_client_mac_take_click(self.0.as_ptr(), v.as_mut_ptr()) }.then_some((
            v[0],
            v[1],
            crate::Viewport {
                x: v[2],
                y: v[3],
                w: v[4],
                h: v[5],
            },
            [v[6], v[7]],
        ))
    }
    /// Clicks and keystrokes in the exact order the native view produced them.
    pub fn arm_local_file_drop(&self) -> Result<(), BackendError> {
        if unsafe { rd_client_mac_arm_local_file_drop(self.0.as_ptr()) } {
            Ok(())
        } else {
            Err(invalid("no live native surface"))
        }
    }

    pub fn cancel_local_file_drop(&self) {
        unsafe { rd_client_mac_cancel_local_file_drop(self.0.as_ptr()) }
    }

    pub fn take_local_file_drop(&self) -> Option<Vec<String>> {
        let raw = unsafe { rd_client_mac_take_local_file_drop(self.0.as_ptr()) };
        if raw.is_null() {
            return None;
        }
        let parsed = unsafe { serde_json::from_slice(CStr::from_ptr(raw).to_bytes()) };
        unsafe { rd_client_mac_free_string(raw) };
        parsed.ok()
    }

    pub fn take_content_events(&self) -> Vec<serde_json::Value> {
        unsafe {
            let p = rd_client_mac_take_events(self.0.as_ptr());
            if p.is_null() {
                return Vec::new();
            }
            let json = CStr::from_ptr(p).to_string_lossy().into_owned();
            rd_client_mac_free_string(p);
            serde_json::from_str(&json).unwrap_or_default()
        }
    }
    /// RGB at the center of the window's rendered client area, for display diagnostics.
    pub fn center_pixel(&self) -> Result<[u8; 3], BackendError> {
        let mut rgb = [0; 3];
        if unsafe { rd_client_mac_center_pixel(self.0.as_ptr(), rgb.as_mut_ptr()) } {
            Ok(rgb)
        } else {
            Err(invalid("could not read the NSView drawing surface"))
        }
    }
}
impl Drop for NativeWindow {
    fn drop(&mut self) {
        unsafe {
            rd_client_mac_drop(self.0.as_ptr());
        }
    }
}
