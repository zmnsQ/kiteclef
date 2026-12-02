//! Opt-in test for a dedicated interactive desktop. The cursor must hit the test
//! window before the click, and the window must own the focus before key input.
//! No screen pixels leave this process.
use super::{capture::Capture, input};
use anyhow::{ensure, Context, Result};
use serde_json::Value;
use std::{
    io::{BufRead, BufReader, Write},
    os::windows::process::CommandExt,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};
use windows::{
    core::w,
    Win32::{
        Foundation::{COLORREF, HINSTANCE, HWND, LPARAM, LRESULT, POINT, WPARAM},
        Graphics::Gdi::{CreateSolidBrush, InvalidateRect, UpdateWindow},
        System::{
            LibraryLoader::GetModuleHandleW,
            Threading::CREATE_NO_WINDOW,
            WinRT::{RoInitialize, RO_INIT_MULTITHREADED},
        },
        UI::{
            HiDpi::{SetThreadDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2},
            Input::{
                GetCurrentInputMessageSource,
                KeyboardAndMouse::{GetFocus, SetFocus, VK_F15},
                INPUT_MESSAGE_SOURCE,
            },
            WindowsAndMessaging::*,
        },
    },
};

const COLOR: COLORREF = COLORREF(0x1e509e);
const EXPECTED_BGR: [u8; 3] = [30, 80, 158];

struct Fixture {
    hwnd: HWND,
    instance: HINSTANCE,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyWindow(self.hwnd);
            let _ = UnregisterClassW(w!("RdPlatformCaptureTest"), Some(self.instance));
        }
    }
}

unsafe extern "system" fn procedure(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    DefWindowProcW(hwnd, msg, wp, lp)
}

impl Fixture {
    fn open() -> Result<Self> {
        unsafe {
            let instance = HINSTANCE(GetModuleHandleW(None)?.0);
            let class = w!("RdPlatformCaptureTest");
            let descriptor = WNDCLASSW {
                hInstance: instance,
                lpszClassName: class,
                lpfnWndProc: Some(procedure),
                hbrBackground: CreateSolidBrush(COLOR),
                ..Default::default()
            };
            ensure!(RegisterClassW(&descriptor) != 0, "register fixture class");
            let hwnd = CreateWindowExW(
                WS_EX_TOPMOST,
                class,
                w!("rd-platform display test"),
                WS_POPUP | WS_VISIBLE,
                GetSystemMetrics(SM_XVIRTUALSCREEN),
                GetSystemMetrics(SM_YVIRTUALSCREEN),
                GetSystemMetrics(SM_CXVIRTUALSCREEN),
                GetSystemMetrics(SM_CYVIRTUALSCREEN),
                None,
                None,
                Some(instance),
                None,
            )?;
            let _ = SetForegroundWindow(hwnd);
            let _ = UpdateWindow(hwnd);
            Ok(Self { hwnd, instance })
        }
    }

    fn owns_pointer(&self) -> Result<bool> {
        unsafe {
            let mut point = POINT::default();
            GetCursorPos(&mut point)?;
            Ok(WindowFromPoint(point) == self.hwnd)
        }
    }

    fn owns_focus(&self) -> bool {
        unsafe { GetForegroundWindow() == self.hwnd && GetFocus() == self.hwnd }
    }

    fn pump(&self) -> Vec<(u32, usize, i32)> {
        let mut events = Vec::new();
        unsafe {
            let mut msg = MSG::default();
            while PeekMessageW(&mut msg, Some(self.hwnd), 0, 0, PM_REMOVE).as_bool() {
                if matches!(msg.message, WM_KEYDOWN | WM_KEYUP)
                    && msg.wParam.0 == usize::from(VK_F15.0)
                    || matches!(msg.message, WM_LBUTTONDOWN | WM_LBUTTONUP)
                {
                    let mut source = INPUT_MESSAGE_SOURCE::default();
                    let _ = GetCurrentInputMessageSource(&mut source);
                    events.push((
                        msg.message,
                        GetMessageExtraInfo().0 as usize,
                        source.originId.0,
                    ));
                }
                let _ = DispatchMessageW(&msg);
            }
        }
        events
    }
}

#[test]
#[ignore = "needs a dedicated unlocked Windows desktop and RD_PLATFORM_TEST_HELPER"]
fn owned_window_bgra_and_sendinput() -> Result<()> {
    input::interactive()?;
    let helper = std::env::var_os("RD_PLATFORM_TEST_HELPER")
        .context("set RD_PLATFORM_TEST_HELPER to matching rd-platform.exe")?;
    let mode = std::env::var("RD_WINDOWS_CAPTURE")?;
    ensure!(
        matches!(mode.as_str(), "dxgi" | "wgc"),
        "choose dxgi or wgc"
    );
    unsafe {
        RoInitialize(RO_INIT_MULTITHREADED)?;
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    let fixture = Fixture::open()?;
    let mut capture = Capture::automatic(None)?;
    // Primary monitor origin is (0,0). This point is within the fixture and
    // outside the cursor by default. Check ownership before sampling it.
    let point = POINT { x: 310, y: 200 };
    let until = Instant::now() + Duration::from_secs(8);
    let (width, height, pixel) = loop {
        fixture.pump();
        unsafe {
            let _ = InvalidateRect(Some(fixture.hwnd), None, true);
            let _ = UpdateWindow(fixture.hwnd);
        }
        ensure!(
            unsafe { WindowFromPoint(point) } == fixture.hwnd,
            "fixture is occluded"
        );
        if let Some((width, height, pixels)) = capture.frame()? {
            ensure!(width > point.x as u32 && height > point.y as u32);
            ensure!(pixels.len() == width as usize * height as usize * 4);
            let offset = (point.y as usize * width as usize + point.x as usize) * 4;
            if pixels[offset..offset + 3] == EXPECTED_BGR {
                break (width, height, pixels[offset..offset + 4].to_vec());
            }
        }
        ensure!(
            Instant::now() < until,
            "timed out waiting for known BGR in {mode}"
        );
    };
    drop(capture);
    println!(
        "arch={} backend={mode} display={width}x{height} fixture_bgra={pixel:?}",
        std::env::consts::ARCH
    );

    let mut helper = Command::new(helper)
        .arg("--input")
        .creation_flags(CREATE_NO_WINDOW.0)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let mut ready = String::new();
    BufReader::new(helper.stdout.as_mut().unwrap()).read_line(&mut ready)?;
    ensure!(
        serde_json::from_str::<Value>(&ready)?["ready"] == true,
        "input helper did not become ready"
    );
    let mut pipe = helper.stdin.take().unwrap();
    // Activate with a click only when the existing cursor hits our own window.
    // Neither the cursor nor the focus of any third-party window is moved.
    ensure!(fixture.owns_pointer()?, "cursor is outside the fixture");
    pipe.write_all(b"{\"keys\":[],\"buttons\":[\"left\"]}\n{\"keys\":[],\"buttons\":[]}\n")?;
    let mut events = Vec::new();
    let until = Instant::now() + Duration::from_secs(4);
    while events.len() < 2 {
        events.extend(fixture.pump());
        ensure!(Instant::now() < until, "missing fixture click {events:?}");
        thread::sleep(Duration::from_millis(5));
    }
    unsafe {
        let _ = SetFocus(Some(fixture.hwnd));
    }
    ensure!(
        fixture.owns_focus(),
        "fixture did not acquire keyboard focus"
    );
    // F15 (USB HID 0x6a) does not type text into the fixture.
    pipe.write_all(b"{\"keys\":[106],\"buttons\":[]}\n{\"keys\":[],\"buttons\":[]}\n")?;
    drop(pipe);
    let result = helper.wait_with_output()?;
    ensure!(
        result.status.success(),
        "input helper: {}",
        String::from_utf8_lossy(&result.stderr)
    );
    let replies = String::from_utf8(result.stdout)?
        .lines()
        .map(serde_json::from_str)
        .collect::<Result<Vec<Value>, _>>()?;
    ensure!(
        replies.len() == 4 && replies.iter().all(|r| r["ok"] == true),
        "input replies {replies:?}"
    );
    let until = Instant::now() + Duration::from_secs(2);
    while events.len() < 4 {
        events.extend(fixture.pump());
        ensure!(Instant::now() < until, "missing F15 input {events:?}");
        thread::sleep(Duration::from_millis(5));
    }
    let expected = [WM_KEYDOWN, WM_LBUTTONDOWN, WM_KEYUP, WM_LBUTTONUP];
    println!("owned_F15_left_events={events:?}");
    for message in expected {
        ensure!(
            events
                .iter()
                .any(|&(msg, marker, _)| msg == message && marker == input::REMOTE_INPUT_MARKER),
            "missing tagged message {message} in {events:?}"
        );
    }
    Ok(())
}
