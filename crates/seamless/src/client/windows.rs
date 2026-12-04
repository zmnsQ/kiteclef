use super::{invalid, valid_frame, valid_info, LocalEvents, LocalWindow, WindowFactory};
use crate::{BackendError, Bounds, Frame, WindowInfo, WindowState};
use std::{
    cell::{Cell, RefCell},
    ffi::c_void,
    mem::size_of,
    ptr::{null, null_mut},
    rc::Rc,
    sync::OnceLock,
};
use windows_sys::Win32::UI::HiDpi::{
    SetThreadDpiAwarenessContext, DPI_AWARENESS_CONTEXT, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows_sys::{
    core::w,
    Win32::{
        Foundation::*, Graphics::Gdi::*, System::LibraryLoader::GetModuleHandleW,
        UI::WindowsAndMessaging::*,
    },
};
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
    events: RefCell<LocalEvents>,
    frame: RefCell<Option<Image>>,
    closable: Cell<bool>,
    last_rect: Cell<Option<Bounds>>,
    remote_rect: Cell<Bounds>,
    remote_state: Cell<WindowState>,
}

unsafe fn bounds(hwnd: HWND) -> Option<Bounds> {
    let mut r = RECT::default();
    if GetWindowRect(hwnd, &mut r) == 0 {
        return None;
    }
    Some(Bounds {
        x: r.left,
        y: r.top,
        w: u32::try_from(r.right.checked_sub(r.left)?).ok()?,
        h: u32::try_from(r.bottom.checked_sub(r.top)?).ok()?,
    })
}

fn fit(r: RECT, f: &Image) -> (i32, i32, i32, i32) {
    let scale =
        (f64::from(r.right) / f64::from(f.width)).min(f64::from(r.bottom) / f64::from(f.height));
    let w = (f64::from(f.width) * scale).round() as i32;
    let h = (f64::from(f.height) * scale).round() as i32;
    ((r.right - w) / 2, (r.bottom - h) / 2, w, h)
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
    match message {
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
        WM_ACTIVATE if !RemoteUpdate::active() && (wparam & 0xffff) != WA_INACTIVE as usize => {
            data.events.borrow_mut().focused = true;
        }
        WM_SIZE if wparam == SIZE_MINIMIZED as usize => {
            if !RemoteUpdate::active() {
                data.events.borrow_mut().minimized = true;
            }
        }
        WM_MOVE | WM_SIZE | WM_EXITSIZEMOVE if !RemoteUpdate::active() && IsIconic(hwnd) == 0 => {
            if let Some(b) = bounds(hwnd) {
                if data.last_rect.replace(Some(b)) != Some(b) {
                    data.events.borrow_mut().geometry = Some(b);
                }
            }
        }
        WM_NCDESTROY => {
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        }
        _ => (),
    }
    DefWindowProcW(hwnd, message, wparam, lparam)
}

pub struct NativeWindows {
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
                    style: CS_HREDRAW | CS_VREDRAW,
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
            events: RefCell::default(),
            frame: RefCell::default(),
            closable: Cell::new(info.closable),
            last_rect: Cell::new(None),
            remote_rect: Cell::new(info.bounds),
            remote_state: Cell::new(WindowState::Normal),
        });
        let title = wide(&info.title);
        // The Box stays at a stable address until DestroyWindow clears GWLP_USERDATA.
        let hwnd = unsafe {
            CreateWindowExW(
                0,
                CLASS,
                title.as_ptr(),
                WS_OVERLAPPEDWINDOW,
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
            if self.data.remote_rect.get() != info.bounds
                && !matches!(info.state, WindowState::Maximized | WindowState::Minimized)
            {
                let b = info.bounds;
                if SetWindowPos(
                    self.hwnd,
                    null_mut(),
                    b.x,
                    b.y,
                    b.w as i32,
                    b.h as i32,
                    SWP_NOACTIVATE | SWP_NOZORDER,
                ) == 0
                {
                    return Err(failed("SetWindowPos"));
                }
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
            self.data.last_rect.set(bounds(self.hwnd));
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
