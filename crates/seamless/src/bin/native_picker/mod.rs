//! A private, local-only Windows picker. The parent owns all session state and
//! resolves a selected row only against the matching rendered revision.
use rd_seamless::surface_io::{read_record, write_record};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    io,
    mem::{size_of, zeroed},
    ptr::{null, null_mut},
    sync::mpsc,
    thread,
    time::Duration,
};
use windows_sys::{
    core::w,
    Win32::{
        Foundation::*,
        Graphics::Gdi::*,
        System::LibraryLoader::GetModuleHandleW,
        UI::{
            HiDpi::{
                GetDpiForWindow, SetThreadDpiAwarenessContext,
                DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
            },
            Input::KeyboardAndMouse::{
                EnableWindow, GetFocus, IsWindowEnabled, SetFocus, VK_RETURN,
            },
            WindowsAndMessaging::*,
        },
    },
};

const CLASS: *const u16 = w!("Kiteclef.SeamlessPicker");
const SS_NOPREFIX: u32 = 0x80; // WinUser.h: render ampersands literally.
const ID_LIST: u16 = 101;
const ID_OPEN: u16 = 102;
const ID_REFRESH: u16 = 103;
const ID_END: u16 = 104;
const MAX_ROWS: usize = 128;
const MAX_INTENTS: usize = 16;
const MAX_SAFE_REVISION: u64 = (1 << 53) - 1;
const INITIAL_STATUS: &str = "正在连接并读取对端共享的应用…";

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    Open {
        title: String,
    },
    Update {
        revision: u64,
        status: String,
        rows: Vec<String>,
        can_open: bool,
    },
    Poll,
    Focus,
    Shutdown,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Intent {
    Open { revision: u64, index: usize },
    Refresh,
    End,
    Closed,
}

impl Intent {
    fn value(self) -> Value {
        match self {
            Self::Open { revision, index } => json!({
                "kind": "open", "revision": revision, "index": index,
            }),
            Self::Refresh => json!({ "kind": "refresh" }),
            Self::End => json!({ "kind": "end" }),
            Self::Closed => json!({ "kind": "closed" }),
        }
    }
}

// Window objects stay on the main UI thread. Access to these cells never
// spans a potentially reentrant Win32 API call.
thread_local! {
    static PRESENTED: Cell<Option<(u64, usize)>> = const { Cell::new(None) };
    static INTENTS: RefCell<VecDeque<Intent>> = const { RefCell::new(VecDeque::new()) };
    static CLOSED: Cell<bool> = const { Cell::new(false) };
}

fn queue(intent: Intent) {
    INTENTS.with_borrow_mut(|items| {
        // Closing is terminal and must always supersede queued buttons.
        if intent == Intent::Closed {
            items.clear();
            items.push_back(intent);
        } else if !CLOSED.get() && !items.contains(&intent) && items.len() < MAX_INTENTS {
            items.push_back(intent);
        }
    });
}

fn text(input: &str, limit: usize) -> String {
    input
        .chars()
        .filter_map(|c| {
            if matches!(c, '\t' | '\r' | '\n') {
                Some(' ')
            } else if c.is_control()
                || matches!(c, '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
            {
                None
            } else {
                Some(c)
            }
        })
        .take(limit)
        .collect()
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}

fn selected(list: HWND) -> Option<usize> {
    let index = unsafe { SendMessageW(list, LB_GETCURSEL, 0, 0) };
    usize::try_from(index).ok()
}

fn open_selected(hwnd: HWND) {
    if CLOSED.get() {
        return;
    }
    if let Some((revision, len)) = PRESENTED.get() {
        let list = unsafe { GetDlgItem(hwnd, ID_LIST as i32) };
        if let Some(index) = selected(list).filter(|&index| index < len) {
            queue(Intent::Open { revision, index });
        }
    }
}

fn pixels(base: i32, dpi: u32) -> i32 {
    (base * dpi.clamp(96, 768) as i32 + 48) / 96
}

unsafe extern "system" fn window_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_CLOSE => {
            if !CLOSED.replace(true) {
                PRESENTED.set(None);
                queue(Intent::Closed);
                ShowWindow(hwnd, SW_HIDE);
            }
            0
        }
        WM_COMMAND => {
            let id = wparam as u16;
            let notify = ((wparam >> 16) & 0xffff) as u32;
            // Require notifications from our corresponding standard controls.
            // In particular, do not accept a command posted without its HWND.
            let source = lparam as HWND;
            if !source.is_null() && GetDlgItem(hwnd, id as i32) == source {
                match (id, notify) {
                    (ID_LIST, LBN_DBLCLK) | (ID_OPEN, BN_CLICKED) => open_selected(hwnd),
                    (ID_REFRESH, BN_CLICKED) => queue(Intent::Refresh),
                    (ID_END, BN_CLICKED) => queue(Intent::End),
                    _ => {}
                }
            }
            0
        }
        WM_GETMINMAXINFO => {
            if let Some(info) = (lparam as *mut MINMAXINFO).as_mut() {
                let dpi = GetDpiForWindow(hwnd);
                info.ptMinTrackSize.x = pixels(405, dpi);
                info.ptMinTrackSize.y = pixels(270, dpi);
            }
            0
        }
        WM_DPICHANGED => {
            if let Some(p) = (lparam as *const RECT).as_ref() {
                SetWindowPos(
                    hwnd,
                    null_mut(),
                    p.left,
                    p.top,
                    p.right - p.left,
                    p.bottom - p.top,
                    SWP_NOACTIVATE | SWP_NOZORDER,
                );
            }
            0
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

struct Picker {
    hwnd: HWND,
    status: HWND,
    label: HWND,
    list: HWND,
    open: HWND,
    refresh: HWND,
    end: HWND,
    font: HFONT,
    geometry: (i32, i32, u32),
    revision: Option<u64>,
    rows: Vec<String>,
    status_text: String,
}

impl Picker {
    fn create(title: &str) -> Result<Self, &'static str> {
        unsafe {
            SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            let instance = GetModuleHandleW(null());
            let class = WNDCLASSEXW {
                cbSize: size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: Some(window_proc),
                hInstance: instance,
                hCursor: LoadCursorW(null_mut(), IDC_ARROW),
                hbrBackground: (COLOR_WINDOW + 1) as HBRUSH,
                lpszClassName: CLASS,
                ..zeroed()
            };
            if RegisterClassExW(&class) == 0 {
                return Err("无法注册融合桌面窗口");
            }
            let hwnd = CreateWindowExW(
                WS_EX_APPWINDOW | WS_EX_CONTROLPARENT,
                CLASS,
                wide(title).as_ptr(),
                WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
                CW_USEDEFAULT,
                CW_USEDEFAULT,
                570,
                410,
                null_mut(),
                null_mut(),
                instance,
                null(),
            );
            if hwnd.is_null() {
                return Err("无法打开融合桌面窗口");
            }
            let child = |class, title: &str, style, ex_style, id: u16| {
                CreateWindowExW(
                    ex_style,
                    class,
                    wide(title).as_ptr(),
                    WS_CHILD | WS_VISIBLE | style,
                    0,
                    0,
                    0,
                    0,
                    hwnd,
                    id as usize as HMENU,
                    instance,
                    null(),
                )
            };
            let status = child(w!("STATIC"), INITIAL_STATUS, SS_NOPREFIX, 0, 0);
            let label = child(w!("STATIC"), "共享应用窗口", 0, 0, 0);
            let list = child(
                w!("LISTBOX"),
                "",
                WS_TABSTOP | WS_VSCROLL | (LBS_NOTIFY | LBS_NOINTEGRALHEIGHT) as u32,
                WS_EX_CLIENTEDGE,
                ID_LIST,
            );
            let open = child(
                w!("BUTTON"),
                "独立打开",
                WS_TABSTOP | BS_PUSHBUTTON as u32,
                0,
                ID_OPEN,
            );
            let refresh = child(
                w!("BUTTON"),
                "刷新",
                WS_TABSTOP | BS_PUSHBUTTON as u32,
                0,
                ID_REFRESH,
            );
            let end = child(
                w!("BUTTON"),
                "结束融合桌面",
                WS_TABSTOP | BS_PUSHBUTTON as u32,
                0,
                ID_END,
            );
            if [status, label, list, open, refresh, end]
                .iter()
                .any(|hwnd| hwnd.is_null())
            {
                DestroyWindow(hwnd);
                return Err("无法创建融合桌面控件");
            }
            let mut picker = Self {
                hwnd,
                status,
                label,
                list,
                open,
                refresh,
                end,
                font: null_mut(),
                geometry: (0, 0, 0),
                revision: None,
                rows: Vec::new(),
                status_text: INITIAL_STATUS.into(),
            };
            EnableWindow(open, 0);
            picker.layout();
            ShowWindow(hwnd, SW_SHOWNORMAL);
            SetForegroundWindow(hwnd);
            SetFocus(list);
            Ok(picker)
        }
    }

    fn id(&self) -> u64 {
        self.hwnd as usize as u64
    }

    fn layout(&mut self) {
        unsafe {
            if IsIconic(self.hwnd) != 0 {
                return;
            }
            let mut rect = RECT::default();
            if GetClientRect(self.hwnd, &mut rect) == 0 {
                return;
            }
            let width = rect.right - rect.left;
            let height = rect.bottom - rect.top;
            let dpi = GetDpiForWindow(self.hwnd).clamp(96, 768);
            let geometry = (width, height, dpi);
            if self.geometry == geometry {
                return;
            }
            let p = |i| pixels(i, dpi);
            if self.geometry.2 != dpi {
                let font = CreateFontW(
                    -p(15),
                    0,
                    0,
                    0,
                    FW_NORMAL as i32,
                    0,
                    0,
                    0,
                    DEFAULT_CHARSET as u32,
                    0,
                    0,
                    0,
                    0,
                    w!("Segoe UI"),
                );
                if !font.is_null() {
                    for control in [
                        self.status,
                        self.label,
                        self.list,
                        self.open,
                        self.refresh,
                        self.end,
                    ] {
                        SendMessageW(control, WM_SETFONT, font as WPARAM, 1);
                    }
                    if !self.font.is_null() {
                        DeleteObject(self.font as HGDIOBJ);
                    }
                    self.font = font;
                }
            }
            self.geometry = geometry;
            let left = p(14);
            let full = (width - 2 * left).max(1);
            let button_y = (height - p(47)).max(p(96));
            let button_h = p(33);
            // At normal widths the first two actions stay grouped and the
            // explicit End action stays visually distinct at the right.
            MoveWindow(self.status, left, p(13), full, p(47), 1);
            MoveWindow(self.label, left, p(62), full, p(21), 1);
            MoveWindow(self.list, left, p(86), full, (button_y - p(95)).max(1), 1);
            MoveWindow(self.open, left, button_y, p(103), button_h, 1);
            MoveWindow(self.refresh, left + p(111), button_y, p(76), button_h, 1);
            MoveWindow(
                self.end,
                (width - left - p(134)).max(left + p(194)),
                button_y,
                p(134),
                button_h,
                1,
            );
        }
    }

    fn update(
        &mut self,
        revision: u64,
        status: String,
        rows: Vec<String>,
        can_open: bool,
    ) -> Result<(), &'static str> {
        if revision > MAX_SAFE_REVISION || rows.len() > MAX_ROWS {
            return Err("融合桌面列表过大");
        }
        if CLOSED.get() {
            return Ok(()); // The parent will receive the final close on poll.
        }
        let status = text(&status, 180);
        let rows: Vec<_> = rows
            .into_iter()
            .map(|row| {
                let label = text(&row, 150);
                if label.trim().is_empty() {
                    "未命名应用".into()
                } else {
                    label
                }
            })
            .collect();
        if self
            .revision
            .is_some_and(|prior| prior > revision || (prior == revision && self.rows != rows))
        {
            return Err("融合桌面列表版本已过期");
        }
        unsafe {
            if self.status_text != status {
                SetWindowTextW(self.status, wide(&status).as_ptr());
                self.status_text = status;
            }
            if self.revision != Some(revision) {
                PRESENTED.set(None);
                // The same label at the same index can now be a different
                // remote window. Never carry selection to a new revision.
                if self.rows != rows {
                    SendMessageW(self.list, WM_SETREDRAW, 0, 0);
                    SendMessageW(self.list, LB_RESETCONTENT, 0, 0);
                    let mut failed = false;
                    for row in &rows {
                        if SendMessageW(self.list, LB_ADDSTRING, 0, wide(row).as_ptr() as LPARAM)
                            < 0
                        {
                            failed = true;
                            break;
                        }
                    }
                    if failed {
                        SendMessageW(self.list, LB_RESETCONTENT, 0, 0);
                    }
                    SendMessageW(self.list, WM_SETREDRAW, 1, 0);
                    InvalidateRect(self.list, null(), 1);
                    if failed {
                        self.rows.clear();
                        self.revision = None;
                        EnableWindow(self.open, 0);
                        return Err("无法显示共享应用列表");
                    }
                } else {
                    SendMessageW(self.list, LB_SETCURSEL, usize::MAX, 0);
                }
                self.revision = Some(revision);
                self.rows = rows;
            }
            let enabled = can_open && !self.rows.is_empty();
            PRESENTED.set(enabled.then_some((revision, self.rows.len())));
            if (IsWindowEnabled(self.open) != 0) != enabled {
                EnableWindow(self.open, enabled as i32);
            }
        }
        Ok(())
    }

    fn focus(&self) {
        if CLOSED.get() {
            return;
        }
        unsafe {
            if IsIconic(self.hwnd) != 0 {
                ShowWindow(self.hwnd, SW_RESTORE);
            }
            if SetForegroundWindow(self.hwnd) != 0 && GetFocus().is_null() {
                SetFocus(self.list);
            }
        }
    }

    fn pump(&mut self) {
        unsafe {
            let mut msg = MSG::default();
            for _ in 0..64 {
                if PeekMessageW(&mut msg, null_mut(), 0, 0, PM_REMOVE) == 0 {
                    break;
                }
                if msg.message == WM_KEYDOWN && msg.wParam == VK_RETURN as usize {
                    if msg.hwnd == self.list {
                        open_selected(self.hwnd);
                        continue;
                    }
                    if [self.open, self.refresh, self.end].contains(&msg.hwnd) {
                        if IsWindowEnabled(msg.hwnd) != 0 {
                            SendMessageW(msg.hwnd, BM_CLICK, 0, 0);
                        }
                        continue;
                    }
                }
                if IsDialogMessageW(self.hwnd, &msg) == 0 {
                    TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
            }
        }
        self.layout();
    }
}

impl Drop for Picker {
    fn drop(&mut self) {
        unsafe {
            DestroyWindow(self.hwnd);
            if !self.font.is_null() {
                DeleteObject(self.font as HGDIOBJ);
            }
        }
    }
}

fn handle(picker: &mut Option<Picker>, request: Request) -> Result<Value, &'static str> {
    match request {
        Request::Open { title } => {
            if picker.is_some() {
                return Err("融合桌面窗口已打开");
            }
            let title = text(&title, 90);
            let created = Picker::create(if title.trim().is_empty() {
                "融合桌面"
            } else {
                &title
            })?;
            let id = created.id();
            *picker = Some(created);
            Ok(json!({ "ok": true, "native_window_id": id }))
        }
        Request::Update {
            revision,
            status,
            rows,
            can_open,
        } => {
            picker
                .as_mut()
                .ok_or("融合桌面窗口尚未打开")?
                .update(revision, status, rows, can_open)?;
            Ok(json!({ "ok": true }))
        }
        Request::Poll => {
            let intent = INTENTS
                .with_borrow_mut(VecDeque::pop_front)
                .map(Intent::value);
            Ok(json!({ "ok": true, "intent": intent }))
        }
        Request::Focus => {
            picker.as_ref().ok_or("融合桌面窗口尚未打开")?.focus();
            Ok(json!({ "ok": true }))
        }
        Request::Shutdown => Ok(json!({ "ok": true })),
    }
}

pub(super) fn run() -> io::Result<()> {
    let (send, receive) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut input = io::stdin().lock();
        while let Ok(record) = read_record(&mut input) {
            if send.send(record).is_err() {
                break;
            }
        }
    });
    let mut output = io::stdout().lock();
    let mut picker: Option<Picker> = None;
    loop {
        if let Some(picker) = picker.as_mut() {
            picker.pump();
        }
        let (meta, body) = match receive.recv_timeout(Duration::from_millis(12)) {
            Ok(record) => record,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(mpsc::RecvTimeoutError::Disconnected) => return Ok(()),
        };
        let request = if body.is_empty() {
            serde_json::from_value::<Request>(meta).map_err(|_| "无效的融合桌面请求")
        } else {
            Err("融合桌面选择器不接收文件或画面")
        };
        let shutdown = matches!(request, Ok(Request::Shutdown));
        let response = request
            .and_then(|req| handle(&mut picker, req))
            .unwrap_or_else(|error| json!({ "ok": false, "error": error }));
        write_record(&mut output, &response, &[])?;
        if shutdown {
            return Ok(());
        }
    }
}
