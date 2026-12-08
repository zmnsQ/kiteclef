mod app_identity;

use super::{invalid, valid_frame, valid_info, LocalEvents, LocalWindow, WindowFactory};
use crate::{BackendError, Bounds, Frame, WindowInfo, WindowState};
use std::{
    cell::{Cell, RefCell},
    ffi::c_void,
    mem::size_of,
    path::{Component, Path, Prefix},
    ptr::{null, null_mut},
    rc::Rc,
    sync::OnceLock,
    time::{Duration, Instant},
};
use windows_sys::Win32::UI::HiDpi::{
    AdjustWindowRectExForDpi, GetDpiForWindow, SetThreadDpiAwarenessContext, DPI_AWARENESS_CONTEXT,
    DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows_sys::{
    core::{w, BOOL},
    Win32::{
        Foundation::*, Graphics::Gdi::*, System::LibraryLoader::GetModuleHandleW,
        UI::Input::KeyboardAndMouse::*, UI::WindowsAndMessaging::*,
    },
};
// The private surface worker handles shell file drops only when a caller
// explicitly arms this HWND. These paths never leave the native helper's
// dedicated local reply, and no file is opened here.
#[link(name = "shell32")]
extern "system" {
    fn DragAcceptFiles(hwnd: HWND, accept: BOOL);
    fn DragFinish(drop: *mut c_void);
    fn DragQueryPoint(drop: *mut c_void, point: *mut POINT) -> BOOL;
    fn DragQueryFileW(drop: *mut c_void, index: u32, name: *mut u16, cap: u32) -> u32;
}

const LOCAL_DROP_LIFETIME: Duration = Duration::from_secs(15);
const LOCAL_DROP_PATH_UNITS: u32 = 1024;
const LOCAL_DROP_FILES: u32 = 16;

struct ShellDrop(*mut c_void);
impl Drop for ShellDrop {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                DragFinish(self.0);
            }
        }
    }
}

fn local_disk_file_name(path: &str) -> bool {
    if path.contains(['\0', '\r', '\n']) {
        return false;
    }
    let mut components = Path::new(path).components();
    if !matches!(components.next(), Some(Component::Prefix(p)) if matches!(p.kind(), Prefix::Disk(_)))
        || !matches!(components.next(), Some(Component::RootDir))
    {
        return false;
    }
    let mut has_file = false;
    for part in components {
        match part {
            Component::Normal(name) if !name.to_string_lossy().contains(':') => has_file = true,
            _ => return false,
        }
    }
    has_file
}

unsafe fn collect_shell_drop(hwnd: HWND, data: &Data, handle: ShellDrop) -> Option<Vec<String>> {
    if handle.0.is_null() {
        return None;
    }
    let mut point = POINT::default();
    if DragQueryPoint(handle.0, &mut point) == 0 {
        return None;
    }
    normalized_client_point(hwnd, data, point.x, point.y, false)?;
    if ClientToScreen(hwnd, &mut point) == 0 || WindowFromPoint(point) != hwnd {
        return None;
    }
    let count = DragQueryFileW(handle.0, u32::MAX, null_mut(), 0);
    if count == 0 || count > LOCAL_DROP_FILES {
        return None;
    }
    let mut paths = Vec::with_capacity(count as usize);
    for index in 0..count {
        let len = DragQueryFileW(handle.0, index, null_mut(), 0);
        if len == 0 || len > LOCAL_DROP_PATH_UNITS {
            return None;
        }
        let mut path = vec![0u16; len as usize + 1];
        if DragQueryFileW(handle.0, index, path.as_mut_ptr(), len + 1) != len {
            return None;
        }
        let path = String::from_utf16(&path[..len as usize]).ok()?;
        if !local_disk_file_name(&path)
            || paths.iter().any(|p: &String| p.eq_ignore_ascii_case(&path))
        {
            return None;
        }
        paths.push(path);
    }
    Some(paths)
}

const CLASS: *const u16 = w!("RemoteDesktop.Seamless.Client.v1");
fn failed(action: &str) -> BackendError {
    invalid(&format!("{action}: {}", std::io::Error::last_os_error()))
}
struct DpiScope(DPI_AWARENESS_CONTEXT);
impl DpiScope {
    fn enter() -> Self {
        Self(unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) })
    }
}
impl Drop for DpiScope {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                SetThreadDpiAwarenessContext(self.0);
            }
        }
    }
}
// Minimize/detach can activate another window on this GUI thread synchronously.
thread_local! { static REMOTE_DEPTH:Cell<usize> = const {Cell::new(0)}; }
struct RemoteUpdate;
impl RemoteUpdate {
    fn begin() -> Self {
        REMOTE_DEPTH.with(|v| v.set(v.get() + 1));
        Self
    }
    fn active() -> bool {
        REMOTE_DEPTH.with(|v| v.get() != 0)
    }
}
impl Drop for RemoteUpdate {
    fn drop(&mut self) {
        REMOTE_DEPTH.with(|v| v.set(v.get() - 1));
    }
}
struct Image {
    width: i32,
    height: i32,
    pixels: Vec<u8>,
}
struct Data {
    desktop_viewer: bool,
    events: RefCell<LocalEvents>,
    input_events: RefCell<Vec<serde_json::Value>>,
    input_overflow: Cell<bool>,
    drag_button: Cell<Option<&'static str>>,
    high_surrogate: Cell<u16>,
    composing: Cell<bool>,
    local_sizing: Cell<bool>,
    frame: RefCell<Option<Image>>,
    closable: Cell<bool>,
    last_rect: Cell<Option<Bounds>>,
    remote_rect: Cell<Bounds>,
    remote_state: Cell<WindowState>,
    file_drop_armed: Cell<Option<Instant>>,
    local_file_drop: RefCell<Option<(Instant, Vec<String>)>>,
}

fn enqueue_input(data: &Data, event: serde_json::Value) {
    let mut queue = data.input_events.borrow_mut();
    let item = serde_json::json!({"kind": "input", "event": event});
    if let Some(last) = queue.last_mut() {
        let ev_kind = item["event"]["kind"].as_str();
        let last_kind = last["event"]["kind"].as_str();
        if (ev_kind == Some("mouse_move") && last_kind == Some("mouse_move"))
            || (ev_kind == Some("mouse_drag")
                && last_kind == Some("mouse_drag")
                && item["event"]["button"] == last["event"]["button"])
        {
            *last = item;
            return;
        }
    }
    if queue.len() >= 128 {
        data.input_overflow.set(true);
        return;
    }
    queue.push(item);
}

unsafe fn normalized_client_point(
    hwnd: HWND,
    data: &Data,
    x: i32,
    y: i32,
    clamp_outside: bool,
) -> Option<(f64, f64)> {
    let mut r = RECT::default();
    if GetClientRect(hwnd, &mut r) == 0 {
        return None;
    }
    let frame = data.frame.borrow();
    let image = frame.as_ref()?;
    let video = fit(r, image);
    super::geometry::normalize(video, x, y, clamp_outside)
}

unsafe fn win_mod_mask() -> u8 {
    let mut mask = 0u8;
    if GetKeyState(VK_SHIFT as i32) < 0 {
        mask |= 1;
    }
    if GetKeyState(VK_CONTROL as i32) < 0 {
        mask |= 2;
    }
    if GetKeyState(VK_MENU as i32) < 0 {
        mask |= 4;
    }
    if GetKeyState(VK_LWIN as i32) < 0 || GetKeyState(VK_RWIN as i32) < 0 {
        mask |= 8;
    }
    mask
}

fn vk_to_hid(vk: u16) -> Option<u16> {
    match vk {
        0x41..=0x5A => Some(4 + (vk - 0x41)),  // A-Z
        0x31..=0x39 => Some(30 + (vk - 0x31)), // 1-9
        0x30 => Some(39),                      // 0
        0x0D => Some(40),                      // Return
        0x1B => Some(41),                      // Escape
        0x08 => Some(42),                      // Backspace
        0x09 => Some(43),                      // Tab
        0x20 => Some(44),                      // Space
        0xBD => Some(45),                      // -
        0xBB => Some(46),                      // =
        0xDB => Some(47),                      // [
        0xDD => Some(48),                      // ]
        0xDC => Some(49),                      // \
        0xBA => Some(51),                      // ;
        0xDE => Some(52),                      // '
        0xC0 => Some(53),                      // `
        0xBC => Some(54),                      // ,
        0xBE => Some(55),                      // .
        0xBF => Some(56),                      // /
        0x14 => Some(57),                      // CapsLock
        0x70..=0x7B => Some(58 + (vk - 0x70)), // F1-F12
        0x2D => Some(73),                      // Insert
        0x24 => Some(74),                      // Home
        0x21 => Some(75),                      // PageUp
        0x2E => Some(76),                      // Delete
        0x23 => Some(77),                      // End
        0x22 => Some(78),                      // PageDown
        0x27 => Some(79),                      // Right
        0x25 => Some(80),                      // Left
        0x28 => Some(81),                      // Down
        0x26 => Some(82),                      // Up
        _ => None,
    }
}

fn is_direct_win_vk(vk: u16, mods: u8) -> bool {
    if mods & (2 | 4 | 8) != 0 {
        return true; // Ctrl, Alt, or Win shortcut
    }
    matches!(
        vk,
        0x0D | 0x1B | 0x08 | 0x09 | 0x2D | 0x2E | 0x21..=0x28 | 0x70..=0x7B
    )
}

fn local_window_style(desktop_viewer: bool) -> u32 {
    if desktop_viewer {
        WS_OVERLAPPEDWINDOW
    } else {
        // The remote pixels already include their own title bar. Keep the native
        // resize edge and taskbar identity, but do not draw a second caption.
        WS_OVERLAPPEDWINDOW & !WS_CAPTION
    }
}

unsafe fn bounds(hwnd: HWND, desktop_viewer: bool) -> Option<Bounds> {
    let mut r = RECT::default();
    if desktop_viewer {
        if GetWindowRect(hwnd, &mut r) == 0 {
            return None;
        }
    } else {
        let mut origin = POINT::default();
        if GetClientRect(hwnd, &mut r) == 0 || ClientToScreen(hwnd, &mut origin) == 0 {
            return None;
        }
        r.right = r.right.checked_add(origin.x)?;
        r.bottom = r.bottom.checked_add(origin.y)?;
        r.left = origin.x;
        r.top = origin.y;
    }
    Some(Bounds {
        x: r.left,
        y: r.top,
        w: u32::try_from(r.right.checked_sub(r.left)?).ok()?,
        h: u32::try_from(r.bottom.checked_sub(r.top)?).ok()?,
    })
}

unsafe fn place_window(hwnd: HWND, b: Bounds, desktop_viewer: bool) -> Result<(), BackendError> {
    let dpi = GetDpiForWindow(hwnd);
    // WindowManager already maps each remote rectangle into physical local
    // desktop coordinates and reverses geometry intents. Do not scale that
    // rectangle a second time here (especially on a negative-origin monitor).
    let mut r = RECT {
        left: 0,
        top: 0,
        right: b.w as i32,
        bottom: b.h as i32,
    };
    if desktop_viewer && AdjustWindowRectExForDpi(&mut r, local_window_style(true), 0, 0, dpi) == 0
    {
        return Err(failed("AdjustWindowRectExForDpi"));
    }
    let x =
        b.x.checked_add(r.left)
            .ok_or_else(|| invalid("invalid window x"))?;
    let y =
        b.y.checked_add(r.top)
            .ok_or_else(|| invalid("invalid window y"))?;
    if SetWindowPos(
        hwnd,
        null_mut(),
        x,
        y,
        r.right - r.left,
        r.bottom - r.top,
        SWP_NOACTIVATE | SWP_NOZORDER,
    ) == 0
    {
        return Err(failed("SetWindowPos"));
    }
    Ok(())
}

fn fit(r: RECT, f: &Image) -> (i32, i32, i32, i32) {
    super::geometry::fit_rect(r.right, r.bottom, f.width, f.height)
}
unsafe fn paint(hwnd: HWND, dc: HDC, data: &Data) {
    let mut r = RECT::default();
    if GetClientRect(hwnd, &mut r) == 0 {
        return;
    }
    FillRect(dc, &r, GetStockObject(BLACK_BRUSH) as HBRUSH);
    if let Some(f) = data.frame.borrow().as_ref() {
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: f.width,
                biHeight: -f.height,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB,
                ..Default::default()
            },
            ..Default::default()
        };
        SetStretchBltMode(dc, COLORONCOLOR);
        let (x, y, w, h) = fit(r, f);
        StretchDIBits(
            dc,
            x,
            y,
            w,
            h,
            0,
            0,
            f.width,
            f.height,
            f.pixels.as_ptr().cast(),
            &info,
            DIB_RGB_COLORS,
            SRCCOPY,
        );
    }
}
unsafe extern "system" fn wnd_proc(
    hwnd: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    if message == WM_NCCREATE {
        let create = &*(lparam as *const CREATESTRUCTW);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, create.lpCreateParams as isize);
    }
    let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const Data;
    if ptr.is_null() {
        return DefWindowProcW(hwnd, message, wparam, lparam);
    }
    let data = &*ptr;
    if data.desktop_viewer
        && matches!(
            message,
            WM_MOUSEMOVE
                | WM_MOUSEWHEEL
                | WM_MOUSEHWHEEL
                | WM_LBUTTONDOWN
                | WM_LBUTTONUP
                | WM_LBUTTONDBLCLK
                | WM_RBUTTONDOWN
                | WM_RBUTTONUP
                | WM_RBUTTONDBLCLK
                | WM_MBUTTONDOWN
                | WM_MBUTTONUP
                | WM_MBUTTONDBLCLK
        )
        && GetForegroundWindow() != hwnd
    {
        return DefWindowProcW(hwnd, message, wparam, lparam);
    }
    match message {
        WM_DROPFILES => {
            let dropped = ShellDrop(wparam as *mut c_void);
            let now = Instant::now();
            if let Some(expires) = data.file_drop_armed.take() {
                DragAcceptFiles(hwnd, 0);
                if now < expires {
                    *data.local_file_drop.borrow_mut() =
                        collect_shell_drop(hwnd, data, dropped).map(|paths| (expires, paths));
                }
            }
            return 0;
        }
        WM_PAINT => {
            let mut p = PAINTSTRUCT::default();
            let dc = BeginPaint(hwnd, &mut p);
            if !dc.is_null() {
                paint(hwnd, dc, data);
            }
            EndPaint(hwnd, &p);
            return 0;
        }
        WM_PRINTCLIENT => {
            paint(hwnd, wparam as HDC, data);
            return 0;
        }
        WM_ERASEBKGND => return 1,
        WM_CLOSE => {
            if !RemoteUpdate::active() && data.closable.get() {
                data.events.borrow_mut().close = true;
            }
            return 0;
        }
        WM_NCCALCSIZE if !data.desktop_viewer && wparam != 0 => {
            // No native caption or visible frame: the client area is the whole
            // window. A maximized window keeps the default inset so it cannot
            // cover the taskbar.
            if IsZoomed(hwnd) != 0 {
                return DefWindowProcW(hwnd, message, wparam, lparam);
            }
            return 0;
        }
        WM_NCHITTEST if !data.desktop_viewer => {
            let mut r = RECT::default();
            if GetClientRect(hwnd, &mut r) == 0 {
                return DefWindowProcW(hwnd, message, wparam, lparam);
            }
            let mut pt = POINT {
                x: (lparam & 0xffff) as i16 as i32,
                y: ((lparam >> 16) & 0xffff) as i16 as i32,
            };
            if ScreenToClient(hwnd, &mut pt) == 0 {
                return DefWindowProcW(hwnd, message, wparam, lparam);
            }
            let video = match data.frame.borrow().as_ref() {
                Some(image) => fit(r, image),
                None => (0, 0, 0, 0),
            };
            let hit = super::geometry::hit_test(
                r.right, r.bottom, GetDpiForWindow(hwnd), video, pt.x, pt.y,
            );
            return match hit {
                super::geometry::Hit::Left => HTLEFT,
                super::geometry::Hit::Right => HTRIGHT,
                super::geometry::Hit::Top => HTTOP,
                super::geometry::Hit::Bottom => HTBOTTOM,
                super::geometry::Hit::TopLeft => HTTOPLEFT,
                super::geometry::Hit::TopRight => HTTOPRIGHT,
                super::geometry::Hit::BottomLeft => HTBOTTOMLEFT,
                super::geometry::Hit::BottomRight => HTBOTTOMRIGHT,
                super::geometry::Hit::Caption => HTCAPTION,
                super::geometry::Hit::Client => HTCLIENT,
            } as LRESULT;
        }
        WM_GETMINMAXINFO if !data.desktop_viewer => {
            let info = &mut *(lparam as *mut MINMAXINFO);
            let dpi = GetDpiForWindow(hwnd) as i32;
            info.ptMinTrackSize.x = 320 * dpi / 96;
            info.ptMinTrackSize.y = 200 * dpi / 96;
            return 0;
        }
        WM_DPICHANGED if !data.desktop_viewer => {
            // The suggested rectangle is already in local physical pixels.
            // Applying this local DPI-only transition is not a remote resize.
            let _local_dpi = RemoteUpdate::begin();
            let suggested = &*(lparam as *const RECT);
            SetWindowPos(
                hwnd,
                null_mut(),
                suggested.left,
                suggested.top,
                suggested.right - suggested.left,
                suggested.bottom - suggested.top,
                SWP_NOACTIVATE | SWP_NOZORDER,
            );
            if !data.local_sizing.get() {
                data.last_rect.set(bounds(hwnd, false));
            }
            return 0;
        }
        WM_ACTIVATE if !RemoteUpdate::active() && (wparam & 0xffff) != WA_INACTIVE as usize => {
            data.events.borrow_mut().focused = true;
        }
        WM_SIZE if wparam == SIZE_MINIMIZED as usize => {
            if !RemoteUpdate::active() {
                data.events.borrow_mut().minimized = true;
            }
        }
        WM_ENTERSIZEMOVE => data.local_sizing.set(true),
        WM_MOVE | WM_SIZE | WM_EXITSIZEMOVE if !RemoteUpdate::active() && IsIconic(hwnd) == 0 => {
            if message == WM_EXITSIZEMOVE {
                data.local_sizing.set(false);
            }
            if let Some(b) = bounds(hwnd, data.desktop_viewer) {
                if data.last_rect.replace(Some(b)) != Some(b) {
                    data.events.borrow_mut().geometry = Some(b);
                }
            }
        }
        WM_LBUTTONDOWN | WM_LBUTTONDBLCLK | WM_RBUTTONDOWN | WM_RBUTTONDBLCLK | WM_MBUTTONDOWN
        | WM_MBUTTONDBLCLK
            if !RemoteUpdate::active() =>
        {
            SetFocus(hwnd);
            let x = (lparam & 0xffff) as i16 as i32;
            let y = ((lparam >> 16) & 0xffff) as i16 as i32;
            let (button, clicks) = match message {
                WM_LBUTTONDOWN => ("left", 1u8),
                WM_LBUTTONDBLCLK => ("left", 2u8),
                WM_RBUTTONDOWN => ("right", 1u8),
                WM_RBUTTONDBLCLK => ("right", 2u8),
                WM_MBUTTONDOWN => ("middle", 1u8),
                _ => ("middle", 2u8),
            };
            if let Some((nx, ny)) = normalized_client_point(hwnd, data, x, y, false) {
                SetCapture(hwnd);
                data.drag_button.set(Some(button));
                enqueue_input(
                    data,
                    serde_json::json!({
                        "kind": "mouse_down",
                        "nx": nx,
                        "ny": ny,
                        "button": button,
                        "clicks": clicks
                    }),
                );
            }
            return 0;
        }
        WM_LBUTTONUP | WM_RBUTTONUP | WM_MBUTTONUP if !RemoteUpdate::active() => {
            let x = (lparam & 0xffff) as i16 as i32;
            let y = ((lparam >> 16) & 0xffff) as i16 as i32;
            let button = match message {
                WM_LBUTTONUP => "left",
                WM_RBUTTONUP => "right",
                _ => "middle",
            };
            if data.drag_button.get() == Some(button) {
                data.drag_button.set(None);
                ReleaseCapture();
            }
            if let Some((nx, ny)) = normalized_client_point(hwnd, data, x, y, true) {
                enqueue_input(
                    data,
                    serde_json::json!({
                        "kind": "mouse_up",
                        "nx": nx,
                        "ny": ny,
                        "button": button,
                        "clicks": 1u8
                    }),
                );
            }
            return 0;
        }
        WM_MOUSEMOVE if !RemoteUpdate::active() => {
            let x = (lparam & 0xffff) as i16 as i32;
            let y = ((lparam >> 16) & 0xffff) as i16 as i32;
            if let Some(button) = data.drag_button.get() {
                if let Some((nx, ny)) = normalized_client_point(hwnd, data, x, y, true) {
                    enqueue_input(
                        data,
                        serde_json::json!({
                            "kind": "mouse_drag",
                            "nx": nx,
                            "ny": ny,
                            "button": button
                        }),
                    );
                }
            } else if let Some((nx, ny)) = normalized_client_point(hwnd, data, x, y, false) {
                enqueue_input(
                    data,
                    serde_json::json!({"kind": "mouse_move", "nx": nx, "ny": ny}),
                );
            }
            return 0;
        }
        WM_MOUSEWHEEL | WM_MOUSEHWHEEL if !RemoteUpdate::active() => {
            let mut pt = POINT {
                x: (lparam & 0xffff) as i16 as i32,
                y: ((lparam >> 16) & 0xffff) as i16 as i32,
            };
            ScreenToClient(hwnd, &mut pt);
            let delta = ((wparam >> 16) & 0xffff) as i16 as f64 / 120.0;
            if delta != 0.0 {
                if let Some((nx, ny)) = normalized_client_point(hwnd, data, pt.x, pt.y, false) {
                    let (dx, dy) = if message == WM_MOUSEWHEEL {
                        (0.0, delta)
                    } else {
                        (-delta, 0.0)
                    };
                    enqueue_input(
                        data,
                        serde_json::json!({
                            "kind": "scroll",
                            "nx": nx,
                            "ny": ny,
                            "dx": dx,
                            "dy": dy,
                            "precise": false
                        }),
                    );
                }
            }
            return 0;
        }
        // Default IME processing maintains the local candidate UI. Its
        // composition messages are not themselves sent to the remote app.
        WM_IME_STARTCOMPOSITION => data.composing.set(true),
        WM_IME_ENDCOMPOSITION => data.composing.set(false),
        WM_KILLFOCUS => {
            data.composing.set(false);
            data.high_surrogate.set(0);
            if data.desktop_viewer {
                enqueue_input(data, serde_json::json!({"kind":"release"}));
            }
        }
        // Preserve the system menu for keyboard move/size even when video
        // fills every client pixel. Never forward this local shortcut.
        WM_SYSKEYDOWN | WM_SYSKEYUP
            if !data.desktop_viewer && !data.composing.get() && GetFocus() == hwnd
                && wparam == VK_SPACE as usize && lparam & (1 << 29) != 0 =>
        {
            return DefWindowProcW(hwnd, message, wparam, lparam);
        }
        WM_KEYDOWN | WM_SYSKEYDOWN | WM_KEYUP | WM_SYSKEYUP
            if !RemoteUpdate::active() && !data.composing.get() && GetFocus() == hwnd =>
        {
            let vk = (wparam & 0xffff) as u16;
            if !data.desktop_viewer && vk == 0x73 && matches!(message, WM_SYSKEYDOWN | WM_SYSKEYUP)
            {
                // The frameless proxy still honors the local Windows close shortcut.
                if message == WM_SYSKEYDOWN && data.closable.get() {
                    data.events.borrow_mut().close = true;
                }
                return 0;
            }
            let down = matches!(message, WM_KEYDOWN | WM_SYSKEYDOWN);
            let mods = win_mod_mask();
            if data.desktop_viewer || is_direct_win_vk(vk, mods) {
                let physical_modifier = if data.desktop_viewer {
                    match vk {
                        0x11 | 0xA2 | 0xA3 => Some(224),
                        0x10 | 0xA0 | 0xA1 => Some(225),
                        0x12 | 0xA4 | 0xA5 => Some(226),
                        0x5B | 0x5C => Some(227),
                        _ => None,
                    }
                } else {
                    None
                };
                if let Some(hid) = physical_modifier.or_else(|| vk_to_hid(vk)) {
                    enqueue_input(
                        data,
                        serde_json::json!({
                            "kind": "key",
                            "hid": hid,
                            "down": down,
                            "modifiers": mods
                        }),
                    );
                    return 0;
                }
            }
        }
        // Handle committed IME UTF-16 once. Consuming WM_IME_CHAR here also
        // avoids DefWindowProcW translating the same result again.
        WM_CHAR | WM_IME_CHAR if !RemoteUpdate::active() => {
            // Plain desktop control forwards physical keys; never re-send a
            // second character from the local IME on that path.
            if data.desktop_viewer {
                return 0;
            }
            let unit = (wparam & 0xffff) as u16;
            let mods = win_mod_mask();
            if GetFocus() == hwnd
                && (message == WM_IME_CHAR || data.composing.get() || mods & (2 | 4 | 8) == 0)
                && unit >= 0x20
                && unit != 0x7f
            {
                if (0xD800..=0xDBFF).contains(&unit) {
                    data.high_surrogate.set(unit);
                    return 0;
                }
                let text = if (0xDC00..=0xDFFF).contains(&unit) {
                    let high = data.high_surrogate.replace(0);
                    if high != 0 {
                        String::from_utf16(&[high, unit]).ok()
                    } else {
                        None
                    }
                } else {
                    data.high_surrogate.set(0);
                    String::from_utf16(&[unit]).ok()
                };
                if let Some(text) = text {
                    if !text.is_empty() {
                        enqueue_input(data, serde_json::json!({"kind": "text", "text": text}));
                    }
                }
                return 0;
            }
            if message == WM_IME_CHAR {
                return 0;
            }
        }
        WM_CAPTURECHANGED => {
            data.drag_button.set(None);
        }
        WM_NCDESTROY => {
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        }
        _ => (),
    }
    DefWindowProcW(hwnd, message, wparam, lparam)
}

pub struct NativeWindows {
    desktop_viewer: bool,
    handles: Rc<RefCell<Vec<HWND>>>,
}
pub struct NativeWindow {
    hwnd: HWND,
    data: Box<Data>,
    handles: Rc<RefCell<Vec<HWND>>>,
}
impl NativeWindows {
    /// Queries real Win32 windows belonging to this process and the seamless-window class.
    pub fn live_surface_count(&self) -> usize {
        unsafe extern "system" fn visit(hwnd: HWND, param: LPARAM) -> i32 {
            let mut pid = 0;
            GetWindowThreadProcessId(hwnd, &mut pid);
            if pid == std::process::id() {
                let mut name = [0u16; 128];
                let n = GetClassNameW(hwnd, name.as_mut_ptr(), 128);
                if n > 0
                    && name[..n as usize]
                        .iter()
                        .copied()
                        .eq("RemoteDesktop.Seamless.Client.v1".encode_utf16())
                {
                    *(param as *mut usize) += 1;
                }
            }
            1
        }
        let mut count = 0usize;
        unsafe {
            EnumWindows(Some(visit), (&mut count as *mut usize) as isize);
        }
        count
    }
    pub fn work_area(&self) -> Result<Bounds, BackendError> {
        let _dpi = DpiScope::enter();
        let mut r = RECT::default();
        if unsafe { SystemParametersInfoW(SPI_GETWORKAREA, 0, (&mut r as *mut RECT).cast(), 0) }
            == 0
        {
            return Err(failed("SPI_GETWORKAREA"));
        }
        Ok(Bounds {
            x: r.left,
            y: r.top,
            w: (r.right - r.left) as u32,
            h: (r.bottom - r.top) as u32,
        })
    }
    pub fn new() -> Result<Self, BackendError> {
        static CLASS_READY: OnceLock<Result<(), BackendError>> = OnceLock::new();
        CLASS_READY
            .get_or_init(|| unsafe {
                let instance = GetModuleHandleW(null());
                if instance.is_null() {
                    return Err(failed("GetModuleHandleW"));
                }
                let c = WNDCLASSW {
                    style: CS_HREDRAW | CS_VREDRAW | CS_DBLCLKS,
                    lpfnWndProc: Some(wnd_proc),
                    hInstance: instance,
                    hCursor: LoadCursorW(null_mut(), IDC_ARROW),
                    lpszClassName: CLASS,
                    ..Default::default()
                };
                if RegisterClassW(&c) == 0 {
                    Err(failed("RegisterClassW"))
                } else {
                    Ok(())
                }
            })
            .clone()?;
        Ok(Self {
            desktop_viewer: std::env::args_os().any(|value| value == "--desktop-viewer"),
            handles: Rc::new(RefCell::new(Vec::new())),
        })
    }
}
impl WindowFactory for NativeWindows {
    type Surface = NativeWindow;
    fn create(&mut self, info: &WindowInfo) -> Result<NativeWindow, BackendError> {
        let _dpi = DpiScope::enter();
        let _remote = RemoteUpdate::begin();
        valid_info(info)?;
        let mut data = Box::new(Data {
            desktop_viewer: self.desktop_viewer,
            events: RefCell::default(),
            input_events: RefCell::default(),
            input_overflow: Cell::new(false),
            drag_button: Cell::new(None),
            high_surrogate: Cell::new(0),
            composing: Cell::new(false),
            local_sizing: Cell::new(false),
            frame: RefCell::default(),
            closable: Cell::new(info.closable),
            last_rect: Cell::new(None),
            remote_rect: Cell::new(info.bounds),
            remote_state: Cell::new(WindowState::Normal),
            file_drop_armed: Cell::new(None),
            local_file_drop: RefCell::new(None),
        });
        let title = wide(&info.title);
        // The Box stays at a stable address until DestroyWindow clears GWLP_USERDATA.
        let hwnd = unsafe {
            CreateWindowExW(
                0,
                CLASS,
                title.as_ptr(),
                local_window_style(self.desktop_viewer),
                info.bounds.x,
                info.bounds.y,
                info.bounds.w as i32,
                info.bounds.h as i32,
                null_mut(),
                null_mut(),
                GetModuleHandleW(null()),
                (&mut *data as *mut Data).cast::<c_void>(),
            )
        };
        if hwnd.is_null() {
            return Err(failed("CreateWindowExW"));
        }
        // Apply the AppUserModelID before showing an HWND so Explorer never
        // initially groups it under the generic helper executable.
        if let Err(error) = app_identity::apply(hwnd) {
            unsafe { DestroyWindow(hwnd) };
            return Err(invalid(error));
        }
        if !self.desktop_viewer {
            // The initial position tells Windows the target monitor first, so
            // the adjusted client bounds use that monitor's window DPI.
            if let Err(error) = unsafe { place_window(hwnd, info.bounds, false) } {
                unsafe { DestroyWindow(hwnd) };
                return Err(error);
            }
        }
        self.handles.borrow_mut().push(hwnd);
        let mut window = NativeWindow {
            hwnd,
            data,
            handles: self.handles.clone(),
        };
        unsafe {
            ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        }
        window.update(info)?;
        *window.data.events.borrow_mut() = LocalEvents::default();
        Ok(window)
    }
    fn pump(&mut self) {
        for hwnd in self.handles.borrow().clone() {
            let mut msg = MSG::default();
            for _ in 0..64 {
                unsafe {
                    // Window-specific dispatch preserves the embedding application's WM_QUIT.
                    if PeekMessageW(&mut msg, hwnd, 0, 0, PM_REMOVE) == 0 {
                        break;
                    }
                    if msg.message == WM_QUIT {
                        PostQuitMessage(msg.wParam as i32);
                        return;
                    }
                    TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
            }
        }
    }
}
fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}
impl NativeWindow {
    pub fn activate_desktop(&self) {
        if self.data.desktop_viewer {
            unsafe {
                if IsIconic(self.hwnd) != 0 {
                    ShowWindow(self.hwnd, SW_RESTORE);
                }
                SetForegroundWindow(self.hwnd);
            }
        }
    }
    pub fn native_id(&self) -> u64 {
        self.hwnd as usize as u64
    }
    pub fn remote_focused(&self) -> bool {
        self.data.remote_state.get() == WindowState::Focused
    }
    pub fn local_foreground(&self) -> bool {
        unsafe { GetForegroundWindow() == self.hwnd }
    }
    fn apply(&self, info: &WindowInfo) -> Result<(), BackendError> {
        unsafe {
            if SetWindowTextW(self.hwnd, wide(&info.title).as_ptr()) == 0 {
                return Err(failed("SetWindowTextW"));
            }
            let menu = GetSystemMenu(self.hwnd, 0);
            if !menu.is_null() {
                EnableMenuItem(
                    menu,
                    SC_CLOSE,
                    MF_BYCOMMAND | if info.closable { MF_ENABLED } else { MF_GRAYED },
                );
            }
            self.data.closable.set(info.closable);
            let state_changed = self.data.remote_state.get() != info.state;
            if state_changed
                && matches!(info.state, WindowState::Normal | WindowState::Focused)
                && (IsIconic(self.hwnd) != 0 || IsZoomed(self.hwnd) != 0)
            {
                ShowWindow(self.hwnd, SW_SHOWNOACTIVATE);
            }
            let local_geometry =
                self.data.local_sizing.get() || self.data.events.borrow().geometry.is_some();
            if self.data.remote_rect.get() != info.bounds
                && !local_geometry
                && !matches!(info.state, WindowState::Maximized | WindowState::Minimized)
            {
                place_window(self.hwnd, info.bounds, self.data.desktop_viewer)?;
                self.data.events.borrow_mut().geometry = None;
            }
            if state_changed {
                match info.state {
                    WindowState::Minimized => {
                        ShowWindow(self.hwnd, SW_SHOWMINNOACTIVE);
                    }
                    WindowState::Maximized => {
                        ShowWindow(self.hwnd, SW_SHOWMAXIMIZED);
                    }
                    // Remote focus is metadata. Let Windows and the local user
                    // decide which application receives keyboard input.
                    WindowState::Normal | WindowState::Focused => (),
                }
            }
            self.data.remote_rect.set(info.bounds);
            self.data.remote_state.set(info.state);
            self.data
                .last_rect
                .set(bounds(self.hwnd, self.data.desktop_viewer));
            Ok(())
        }
    }
    pub fn set_local_bounds(&self, b: Bounds) -> Result<(), BackendError> {
        super::valid_local_bounds(b)?;
        let _dpi = DpiScope::enter();
        if unsafe {
            SetWindowPos(
                self.hwnd,
                null_mut(),
                b.x,
                b.y,
                b.w as i32,
                b.h as i32,
                SWP_NOACTIVATE | SWP_NOZORDER,
            )
        } == 0
        {
            Err(failed("SetWindowPos"))
        } else {
            Ok(())
        }
    }
    pub fn request_close(&self) {
        unsafe {
            SendMessageW(self.hwnd, WM_CLOSE, 0, 0);
        }
    }
    pub fn arm_local_file_drop(&self) -> Result<(), BackendError> {
        if self.data.frame.borrow().is_none() {
            return Err(invalid("no live native surface"));
        }
        self.cancel_local_file_drop();
        self.data
            .file_drop_armed
            .set(Some(Instant::now() + LOCAL_DROP_LIFETIME));
        // Do not allow blocked cross-integrity messages through UIPI.
        unsafe {
            DragAcceptFiles(self.hwnd, 1);
        }
        Ok(())
    }

    pub fn cancel_local_file_drop(&self) {
        self.data.file_drop_armed.set(None);
        self.data.local_file_drop.borrow_mut().take();
        unsafe {
            DragAcceptFiles(self.hwnd, 0);
        }
    }

    pub fn take_local_file_drop(&self) -> Option<Vec<String>> {
        if self
            .data
            .file_drop_armed
            .get()
            .is_some_and(|deadline| Instant::now() >= deadline)
        {
            self.cancel_local_file_drop();
        }
        self.data
            .local_file_drop
            .borrow_mut()
            .take()
            .and_then(|(deadline, paths)| (Instant::now() < deadline).then_some(paths))
    }

    /// Drain queued mouse, scroll, keyboard shortcut and IME/Unicode text events.
    pub fn take_content_events(&self) -> Vec<serde_json::Value> {
        let mut out = self.data.input_events.take();
        if self.data.input_overflow.replace(false) {
            out.push(serde_json::json!({"kind": "overflow"}));
        }
        out
    }
    /// Image rectangle in top-left-origin client pixels, including letterboxing.
    pub fn content_viewport(&self) -> Option<crate::Viewport> {
        let _dpi = DpiScope::enter();
        let mut r = RECT::default();
        if unsafe { GetClientRect(self.hwnd, &mut r) } == 0 {
            return None;
        }
        let image = self.data.frame.borrow();
        let (x, y, w, h) = fit(r, image.as_ref()?);
        (w > 0 && h > 0).then_some(crate::Viewport {
            x: x.into(),
            y: y.into(),
            w: w.into(),
            h: h.into(),
        })
    }
    /// Uses WM_PRINTCLIENT and the actual HWND's GDI drawing path, including when occluded.
    pub fn center_pixel(&self) -> Result<[u8; 3], BackendError> {
        unsafe {
            let mut r = RECT::default();
            if GetClientRect(self.hwnd, &mut r) == 0 || r.right < 1 || r.bottom < 1 {
                return Err(failed("GetClientRect"));
            }
            let display = GetDC(self.hwnd);
            if display.is_null() {
                return Err(failed("GetDC"));
            }
            let dc = CreateCompatibleDC(display);
            let bitmap = CreateCompatibleBitmap(display, r.right, r.bottom);
            ReleaseDC(self.hwnd, display);
            if dc.is_null() || bitmap.is_null() {
                if !bitmap.is_null() {
                    DeleteObject(bitmap);
                }
                if !dc.is_null() {
                    DeleteDC(dc);
                }
                return Err(failed("create readback surface"));
            }
            let old = SelectObject(dc, bitmap);
            SendMessageW(self.hwnd, WM_PRINTCLIENT, dc as usize, 0);
            let c = GetPixel(dc, r.right / 2, r.bottom / 2);
            SelectObject(dc, old);
            DeleteObject(bitmap);
            DeleteDC(dc);
            if c == CLR_INVALID {
                Err(failed("GetPixel"))
            } else {
                Ok([c as u8, (c >> 8) as u8, (c >> 16) as u8])
            }
        }
    }
}
impl LocalWindow for NativeWindow {
    fn update(&mut self, info: &WindowInfo) -> Result<(), BackendError> {
        let _dpi = DpiScope::enter();
        valid_info(info)?;
        let _remote = RemoteUpdate::begin();
        self.apply(info)
    }
    fn present(&mut self, f: &Frame) -> Result<(), BackendError> {
        valid_frame(f)?;
        let row = (f.width as usize) * 4;
        let mut pixels = Vec::with_capacity(row * (f.height as usize));
        for line in f.bgra.chunks_exact(f.stride as usize) {
            pixels.extend_from_slice(&line[..row]);
        }
        *self.data.frame.borrow_mut() = Some(Image {
            width: f.width as i32,
            height: f.height as i32,
            pixels,
        });
        if unsafe { InvalidateRect(self.hwnd, null(), 0) } == 0 {
            return Err(failed("InvalidateRect"));
        }
        unsafe {
            UpdateWindow(self.hwnd);
        }
        Ok(())
    }
    fn take_events(&mut self) -> LocalEvents {
        self.data.events.take()
    }
}
impl Drop for NativeWindow {
    fn drop(&mut self) {
        self.handles.borrow_mut().retain(|&h| h != self.hwnd);
        let _remote = RemoteUpdate::begin();
        unsafe {
            DestroyWindow(self.hwnd);
        }
    }
}

#[cfg(test)]
mod window_chrome_tests {
    use super::*;

    #[test]
    fn seamless_uses_the_remote_title_bar_but_ordinary_viewer_keeps_its_caption() {
        assert_eq!(local_window_style(true) & WS_CAPTION, WS_CAPTION);
        assert_eq!(local_window_style(false) & WS_CAPTION, 0);
        assert_ne!(local_window_style(false) & WS_THICKFRAME, 0);
        assert_ne!(local_window_style(false) & WS_SYSMENU, 0);
    }
}
