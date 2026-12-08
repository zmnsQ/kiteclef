//! Native Windows seamless windows, scoped to the current interactive logon.
use crate::{
    AppTarget, BackendError, Bounds, Frame, NativeWindow, Operation, WindowBackend, WindowState,
};
use ::windows::{
    core::{Error, BOOL, PWSTR},
    Win32::{
        Foundation::*,
        Graphics::Dwm::*,
        System::Threading::*,
        UI::{HiDpi::*, Input::KeyboardAndMouse::*, WindowsAndMessaging::*},
    },
};
use std::{
    collections::HashMap,
    ffi::OsStr,
    mem::size_of,
    path::{Component, Path, Prefix},
    process::Command,
    thread,
    time::{Duration, Instant},
};
mod capture;
mod identity;
mod lifetime;

type Result<T> = std::result::Result<T, BackendError>;

fn win_error(e: Error) -> BackendError {
    if e.code() == E_ACCESSDENIED {
        BackendError::PermissionDenied
    } else if e.code() == ERROR_INVALID_WINDOW_HANDLE.to_hresult() {
        BackendError::NotFound
    } else {
        BackendError::Failed(e.to_string())
    }
}
fn denied<T>(_: T) -> BackendError {
    BackendError::PermissionDenied
}

struct DpiScope(DPI_AWARENESS_CONTEXT);
impl DpiScope {
    fn enter() -> Result<Self> {
        let old =
            unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
        if old.0.is_null() {
            Err(win_error(Error::from_win32()))
        } else {
            Ok(Self(old))
        }
    }
}
impl Drop for DpiScope {
    fn drop(&mut self) {
        unsafe {
            SetThreadDpiAwarenessContext(self.0);
        }
    }
}

#[derive(Default)]
pub struct WinBackend {
    listed: HashMap<u64, (HWND, identity::WindowIdentity)>,
    watch: Option<lifetime::Watch>,
    device: Option<capture::CaptureDevice>,
}

unsafe extern "system" fn collect(hwnd: HWND, param: LPARAM) -> BOOL {
    let handles = &mut *(param.0 as *mut Vec<HWND>);
    handles.push(hwnd);
    true.into()
}

fn visual_rect(hwnd: HWND) -> Result<RECT> {
    let mut rect = RECT::default();
    unsafe {
        if DwmGetWindowAttribute(
            hwnd,
            DWMWA_EXTENDED_FRAME_BOUNDS,
            (&mut rect as *mut RECT).cast(),
            size_of::<RECT>() as u32,
        )
        .is_err()
        {
            GetWindowRect(hwnd, &mut rect).map_err(win_error)?;
        }
    }
    Ok(rect)
}

fn title(hwnd: HWND) -> String {
    unsafe {
        let size = GetWindowTextLengthW(hwnd).clamp(0, 32767) as usize + 1;
        let mut buf = vec![0; size];
        let len = GetWindowTextW(hwnd, &mut buf) as usize;
        String::from_utf16_lossy(&buf[..len])
    }
}
fn eligible(hwnd: HWND) -> bool {
    unsafe {
        let style = GetWindowLongPtrW(hwnd, GWL_STYLE) as u32;
        let extended = GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32;
        let mut cloaked = 0u32;
        let _ = DwmGetWindowAttribute(
            hwnd,
            DWMWA_CLOAKED,
            (&mut cloaked as *mut u32).cast(),
            size_of::<u32>() as u32,
        );
        IsWindowVisible(hwnd).as_bool()
            && GetAncestor(hwnd, GA_ROOT) == hwnd
            && GetShellWindow() != hwnd
            && style & WS_CHILD.0 == 0
            && extended & WS_EX_TOOLWINDOW.0 == 0
            && cloaked == 0
    }
}
fn closable(hwnd: HWND) -> bool {
    unsafe {
        let menu = GetSystemMenu(hwnd, false);
        let state = GetMenuState(menu, SC_CLOSE, MF_BYCOMMAND);
        GetClassLongW(hwnd, GCL_STYLE) & CS_NOCLOSE.0 == 0
            && !menu.is_invalid()
            && state != u32::MAX
            && state & (MF_DISABLED.0 | MF_GRAYED.0) == 0
    }
}
fn window_info(
    hwnd: HWND,
    id: u64,
    process: &identity::WindowIdentity,
    z: i32,
) -> Result<NativeWindow> {
    let title = title(hwnd);
    if title.is_empty() {
        return Err(BackendError::NotFound);
    }
    let rect = visual_rect(hwnd)?;
    let (w, h) = (
        rect.right.checked_sub(rect.left),
        rect.bottom.checked_sub(rect.top),
    );
    let (Some(w), Some(h)) = (w.filter(|n| *n > 0), h.filter(|n| *n > 0)) else {
        return Err(BackendError::NotFound);
    };
    let mut image = vec![0u16; 32768];
    let mut count = image.len() as u32;
    unsafe {
        QueryFullProcessImageNameW(
            process.handle(),
            PROCESS_NAME_FORMAT(0),
            PWSTR(image.as_mut_ptr()),
            &mut count,
        )
    }
    .map_err(win_error)?;
    let exe = String::from_utf16_lossy(&image[..count as usize]);
    let app_name = Path::new(&exe)
        .file_stem()
        .and_then(OsStr::to_str)
        .unwrap_or(&exe)
        .to_owned();
    let state = unsafe {
        if IsIconic(hwnd).as_bool() {
            WindowState::Minimized
        } else if GetForegroundWindow() == hwnd {
            WindowState::Focused
        } else if IsZoomed(hwnd).as_bool() {
            WindowState::Maximized
        } else {
            WindowState::Normal
        }
    };
    let dpi = unsafe { GetDpiForWindow(hwnd) };
    if dpi == 0 {
        return Err(BackendError::NotFound);
    }
    Ok(NativeWindow {
        id,
        pid: process.pid,
        app_name,
        bundle_or_exe: exe,
        title,
        bounds: Bounds {
            x: rect.left,
            y: rect.top,
            w: w as u32,
            h: h as u32,
        },
        scale: f64::from(dpi) / 96.0,
        state,
        z_order: z,
        closable: closable(hwnd),
    })
}

impl WinBackend {
    pub fn list_account_windows(&mut self) -> Result<Vec<NativeWindow>> {
        let mut all = self.list()?;
        all.retain(|w| unsafe {
            let Some((hwnd, _)) = self.listed.get(&w.id) else {
                return false;
            };
            let hwnd = *hwnd;
            let mut affinity = 0;
            let mut class = [0u16; 64];
            let n = GetClassNameW(hwnd, &mut class);
            let class = String::from_utf16_lossy(&class[..n.max(0) as usize]);
            GetWindow(hwnd, GW_OWNER).is_err()
                && GetWindowLongPtrW(hwnd, GWL_STYLE) as u32 & WS_DISABLED.0 == 0
                && !(GetWindowDisplayAffinity(hwnd, &mut affinity).is_ok() && affinity != 0)
                && !matches!(
                    class.as_str(),
                    "#32770" | "Credential Dialog Xaml Host" | "Credential Dialog Host"
                )
        });
        Ok(all)
    }

    fn resolve(&self, id: u64) -> Result<HWND> {
        let logon = identity::interactive()?;
        let &(hwnd, ref known) = self.listed.get(&id).ok_or(BackendError::NotFound)?;
        let watch = self.watch.as_ref().ok_or(BackendError::NotFound)?;
        watch.poll();
        if !watch.matches(hwnd, id) {
            return Err(BackendError::NotFound);
        }
        if !eligible(hwnd) {
            return Err(BackendError::NotFound);
        }
        let current = logon.identify(hwnd)?;
        if !known.same_window(&current) {
            return Err(BackendError::NotFound);
        }
        Ok(hwnd)
    }
}

impl WindowBackend for WinBackend {
    fn list(&mut self) -> Result<Vec<NativeWindow>> {
        let logon = identity::interactive()?;
        if self.watch.is_none() {
            self.watch = Some(lifetime::Watch::start()?);
        }
        let watch = self.watch.as_mut().expect("watch started");
        watch.poll();
        let _dpi = DpiScope::enter()?;
        let mut handles = Vec::<HWND>::new();
        unsafe {
            EnumWindows(
                Some(collect),
                LPARAM((&mut handles as *mut Vec<HWND>) as isize),
            )
        }
        .map_err(win_error)?;
        let mut info = Vec::new();
        let mut listed = HashMap::new();
        for (z, hwnd) in handles.into_iter().enumerate() {
            if !eligible(hwnd) {
                continue;
            }
            let Ok(owner) = logon.identify(hwnd) else {
                continue;
            };
            let mut id = watch.id(hwnd)?;
            if self
                .listed
                .get(&id)
                .is_some_and(|(_, old)| !old.same_window(&owner))
            {
                watch.forget(hwnd);
                id = watch.id(hwnd)?;
            }
            if let Ok(row) = window_info(hwnd, id, &owner, z as i32) {
                listed.insert(row.id, (hwnd, owner));
                info.push(row);
            }
        }
        watch.retain(|id| listed.contains_key(&id));
        self.listed = listed;
        Ok(info)
    }
    fn control(&mut self, id: u64, op: &Operation) -> Result<()> {
        let hwnd = self.resolve(id)?;
        let _dpi = DpiScope::enter()?;
        unsafe {
            match op {
                Operation::Focus => {
                    if IsIconic(hwnd).as_bool() {
                        restore(hwnd)?;
                    }
                    if GetForegroundWindow() != hwnd && !SetForegroundWindow(hwnd).as_bool() {
                        return Err(BackendError::PermissionDenied);
                    }
                }
                Operation::Minimize => {
                    if !IsIconic(hwnd).as_bool() && !ShowWindowAsync(hwnd, SW_MINIMIZE).as_bool() {
                        return Err(win_error(Error::from_win32()));
                    }
                }
                Operation::Close => {
                    if !closable(hwnd) {
                        return Err(BackendError::Unsupported);
                    }
                    PostMessageW(Some(hwnd), WM_CLOSE, WPARAM(0), LPARAM(0)).map_err(win_error)?;
                }
                Operation::Move { .. } | Operation::Resize { .. } => position(hwnd, op)?,
            }
        }
        Ok(())
    }
    fn window_input(
        &mut self,
        window: &NativeWindow,
        event: &crate::protocol::WindowInput,
    ) -> Result<()> {
        use crate::protocol::{MouseButton, WindowInput};
        let hwnd = self.resolve(window.id)?;
        let _dpi = DpiScope::enter()?;
        let needs_focus = matches!(
            event,
            WindowInput::MouseDown { .. }
                | WindowInput::Text { .. }
                | WindowInput::Key { down: true, .. }
        );
        if needs_focus {
            unsafe {
                if IsIconic(hwnd).as_bool() {
                    let _ = restore(hwnd);
                }
                if GetForegroundWindow() != hwnd {
                    let _ = SetForegroundWindow(hwnd);
                    // Foreground activation can complete asynchronously. Do not
                    // post committed input to another window while it catches up.
                    for _ in 0..10 {
                        if GetForegroundWindow() == hwnd {
                            break;
                        }
                        std::thread::sleep(std::time::Duration::from_millis(5));
                    }
                }
                if GetForegroundWindow() != hwnd || self.resolve(window.id)? != hwnd {
                    return Err(BackendError::Failed("selected window did not receive focus".into()));
                }
            }
        }
        let abs_point = |nx: f64, ny: f64| -> Result<(i32, i32)> {
            let rect = visual_rect(hwnd)?;
            let w = (rect.right - rect.left).max(1);
            let h = (rect.bottom - rect.top).max(1);
            let px = f64::from(rect.left) + nx.clamp(0.0, 1.0) * f64::from((w - 1).max(0));
            let py = f64::from(rect.top) + ny.clamp(0.0, 1.0) * f64::from((h - 1).max(0));
            unsafe {
                let vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
                let vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
                let vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
                let vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
                if vw <= 1 || vh <= 1 {
                    return Err(BackendError::Failed("virtual desktop bounds unavailable".into()));
                }
                let ax = ((px - f64::from(vx)) * 65535.0 / f64::from(vw - 1))
                    .round()
                    .clamp(0.0, 65535.0) as i32;
                let ay = ((py - f64::from(vy)) * 65535.0 / f64::from(vh - 1))
                    .round()
                    .clamp(0.0, 65535.0) as i32;
                Ok((ax, ay))
            }
        };
        match event {
            WindowInput::MouseMove { nx, ny } | WindowInput::MouseDrag { nx, ny, .. } => {
                let (ax, ay) = abs_point(*nx, *ny)?;
                send_mouse(
                    MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                    ax,
                    ay,
                    0,
                )?;
            }
            WindowInput::MouseDown {
                nx, ny, button, ..
            } => {
                let (ax, ay) = abs_point(*nx, *ny)?;
                let flag = match button {
                    MouseButton::Left => MOUSEEVENTF_LEFTDOWN,
                    MouseButton::Right => MOUSEEVENTF_RIGHTDOWN,
                    MouseButton::Middle => MOUSEEVENTF_MIDDLEDOWN,
                };
                send_mouse(
                    MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | flag,
                    ax,
                    ay,
                    0,
                )?;
            }
            WindowInput::MouseUp {
                nx, ny, button, ..
            } => {
                let (ax, ay) = abs_point(*nx, *ny)?;
                let flag = match button {
                    MouseButton::Left => MOUSEEVENTF_LEFTUP,
                    MouseButton::Right => MOUSEEVENTF_RIGHTUP,
                    MouseButton::Middle => MOUSEEVENTF_MIDDLEUP,
                };
                send_mouse(
                    MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | flag,
                    ax,
                    ay,
                    0,
                )?;
            }
            WindowInput::Scroll {
                nx,
                ny,
                dx,
                dy,
                precise,
            } => {
                let (ax, ay) = abs_point(*nx, *ny)?;
                send_mouse(
                    MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                    ax,
                    ay,
                    0,
                )?;
                let scale = if *precise { 5.0 } else { 120.0 };
                let vy = (dy * scale).round().clamp(-32760.0, 32760.0) as i32;
                let vx = (-dx * scale).round().clamp(-32760.0, 32760.0) as i32;
                if vy != 0 {
                    send_mouse(MOUSEEVENTF_WHEEL, 0, 0, vy as u32)?;
                }
                if vx != 0 {
                    send_mouse(MOUSEEVENTF_HWHEEL, 0, 0, vx as u32)?;
                }
            }
            WindowInput::Key {
                hid,
                down,
                modifiers,
            } => {
                send_hid_key(*hid as u8, *down, *modifiers)?;
            }
            WindowInput::Text { text } => {
                for unit in text.encode_utf16() {
                    send_unicode(unit, true)?;
                    send_unicode(unit, false)?;
                }
            }
        }
        Ok(())
    }
    fn capture(&mut self, id: u64) -> Result<Frame> {
        let hwnd = self.resolve(id)?;
        if unsafe { IsIconic(hwnd).as_bool() } {
            return Err(BackendError::Unsupported);
        }
        let mut affinity = 0;
        if unsafe { GetWindowDisplayAffinity(hwnd, &mut affinity) }.is_ok() && affinity != 0 {
            return Err(BackendError::PermissionDenied);
        }
        if self.device.is_none() {
            self.device = Some(capture::CaptureDevice::open()?);
        }
        let frame = match self
            .device
            .as_ref()
            .expect("capture device open")
            .frame(hwnd)
        {
            Ok(frame) => frame,
            Err(err) => {
                self.device = None;
                return Err(err);
            }
        };
        // A lock, logout or HWND replacement during frame delivery revokes this result.
        self.resolve(id)?;
        Ok(frame)
    }
    fn launch(&mut self, app: &AppTarget) -> Result<()> {
        identity::interactive()?;
        let AppTarget::WindowsExe(path) = app else {
            return Err(BackendError::Unsupported);
        };
        // AppTarget comes from the local application catalog. Only native executables
        // on an absolute drive path can be passed through to CreateProcess.
        let local = matches!(path.components().next(),Some(Component::Prefix(p)) if matches!(p.kind(),Prefix::Disk(_)|Prefix::VerbatimDisk(_)));
        if !local
            || !path.is_absolute()
            || !path
                .extension()
                .is_some_and(|s| s.eq_ignore_ascii_case("exe"))
        {
            return Err(BackendError::PermissionDenied);
        }
        if !path.is_file() {
            return Err(BackendError::NotFound);
        }
        Command::new(path)
            .spawn()
            .map_err(|e| BackendError::Failed(e.to_string()))?;
        Ok(())
    }
}

fn restore(hwnd: HWND) -> Result<()> {
    if !unsafe { ShowWindowAsync(hwnd, SW_RESTORE) }.as_bool() {
        return Err(win_error(Error::from_win32()));
    }
    let until = Instant::now() + Duration::from_secs(1);
    while unsafe { IsIconic(hwnd).as_bool() || IsZoomed(hwnd).as_bool() } {
        if Instant::now() >= until {
            return Err(BackendError::Failed("window did not restore".into()));
        }
        thread::sleep(Duration::from_millis(10));
    }
    Ok(())
}
fn position(hwnd: HWND, op: &Operation) -> Result<()> {
    if unsafe { IsIconic(hwnd).as_bool() || IsZoomed(hwnd).as_bool() } {
        restore(hwnd)?;
    }
    let mut outer = RECT::default();
    unsafe { GetWindowRect(hwnd, &mut outer) }.map_err(win_error)?;
    let visual = visual_rect(hwnd)?;
    let int =
        |x: i64| i32::try_from(x).map_err(|_| BackendError::Failed("geometry out of range".into()));
    let (x, y, w, h, flags) = match *op {
        Operation::Move { x, y } => (
            int(i64::from(x) + i64::from(outer.left) - i64::from(visual.left))?,
            int(i64::from(y) + i64::from(outer.top) - i64::from(visual.top))?,
            0,
            0,
            SWP_NOSIZE,
        ),
        Operation::Resize { w, h } if w > 0 && h > 0 => (
            0,
            0,
            int(i64::from(w) + i64::from(outer.right)
                - i64::from(outer.left)
                - i64::from(visual.right)
                + i64::from(visual.left))?,
            int(i64::from(h) + i64::from(outer.bottom)
                - i64::from(outer.top)
                - i64::from(visual.bottom)
                + i64::from(visual.top))?,
            SWP_NOMOVE,
        ),
        _ => return Err(BackendError::Failed("invalid window dimensions".into())),
    };
    unsafe {
        SetWindowPos(
            hwnd,
            None,
            x,
            y,
            w,
            h,
            flags | SWP_NOZORDER | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS,
        )
    }
    .map_err(win_error)
}

const REMOTE_INPUT_MARKER: usize = 0x5244_494e;

fn send_input_one(input: INPUT) -> Result<()> {
    unsafe {
        if SendInput(&[input], size_of::<INPUT>() as i32) != 1 {
            return Err(BackendError::PermissionDenied);
        }
    }
    Ok(())
}

fn send_mouse(flags: MOUSE_EVENT_FLAGS, dx: i32, dy: i32, data: u32) -> Result<()> {
    send_input_one(INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: data,
                dwExtraInfo: REMOTE_INPUT_MARKER,
                dwFlags: flags,
                ..Default::default()
            },
        },
    })
}

fn hid_scan(k: u8) -> Option<(u16, bool)> {
    let letters = [
        0x1e, 0x30, 0x2e, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32, 0x31, 0x18,
        0x19, 0x10, 0x13, 0x1f, 0x14, 0x16, 0x2f, 0x11, 0x2d, 0x15, 0x2c,
    ];
    let (code, ext) = match k {
        4..=29 => (letters[(k - 4) as usize], false),
        30..=39 => ((k - 28) as u16, false),
        40..=57 => (
            [
                0x1c, 1, 0xe, 0xf, 0x39, 0xc, 0xd, 0x1a, 0x1b, 0x2b, 0x56, 0x27, 0x28, 0x29, 0x33,
                0x34, 0x35, 0x3a,
            ][(k - 40) as usize],
            false,
        ),
        58..=67 => (0x3b + u16::from(k - 58), false),
        68 => (0x57, false),
        69 => (0x58, false),
        70 => (0x37, true),
        71 => (0x46, false),
        73..=82 => (
            [0x52, 0x47, 0x49, 0x53, 0x4f, 0x51, 0x4d, 0x4b, 0x50, 0x48][(k - 73) as usize],
            true,
        ),
        83 => (0x45, true),
        84 => (0x35, true),
        85..=87 => ([0x37, 0x4a, 0x4e][(k - 85) as usize], false),
        88 => (0x1c, true),
        89..=99 => (
            [
                0x4f, 0x50, 0x51, 0x4b, 0x4c, 0x4d, 0x47, 0x48, 0x49, 0x52, 0x53,
            ][(k - 89) as usize],
            false,
        ),
        100 => (0x56, false),
        101 => (0x5d, true),
        103 => (0x59, false),
        224..=231 => (
            [0x1d, 0x2a, 0x38, 0x5b, 0x1d, 0x36, 0x38, 0x5c][(k - 224) as usize],
            matches!(k, 227 | 228 | 230 | 231),
        ),
        _ => return None,
    };
    Some((code, ext))
}

fn send_scan(sc: u16, ext: bool, down: bool) -> Result<()> {
    let mut flags = KEYEVENTF_SCANCODE;
    if ext {
        flags |= KEYEVENTF_EXTENDEDKEY;
    }
    if !down {
        flags |= KEYEVENTF_KEYUP;
    }
    send_input_one(INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wScan: sc,
                dwExtraInfo: REMOTE_INPUT_MARKER,
                dwFlags: flags,
                ..Default::default()
            },
        },
    })
}

fn send_hid_key(hid: u8, down: bool, modifiers: u8) -> Result<()> {
    let Some((sc, ext)) = hid_scan(hid) else {
        return Err(BackendError::Unsupported);
    };
    let is_mod = (224..=231).contains(&hid);
    let mods: [(u8, u16, bool); 4] = [
        (1, 0x2a, false), // Shift
        (2, 0x1d, false), // Ctrl
        (4, 0x38, false), // Alt
        (8, 0x5b, true),  // Win/Meta
    ];
    if down && !is_mod {
        for (bit, msc, mext) in mods {
            if modifiers & bit != 0 {
                let _ = send_scan(msc, mext, true);
            }
        }
    }
    send_scan(sc, ext, down)?;
    if !down && !is_mod {
        for (bit, msc, mext) in mods.into_iter().rev() {
            if modifiers & bit != 0 {
                let _ = send_scan(msc, mext, false);
            }
        }
    }
    Ok(())
}

fn send_unicode(code_unit: u16, down: bool) -> Result<()> {
    let mut flags = KEYEVENTF_UNICODE;
    if !down {
        flags |= KEYEVENTF_KEYUP;
    }
    send_input_one(INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wScan: code_unit,
                dwExtraInfo: REMOTE_INPUT_MARKER,
                dwFlags: flags,
                ..Default::default()
            },
        },
    })
}
