use anyhow::{bail, ensure, Result};
use serde_json::{json, Value};
use std::{
    collections::BTreeSet,
    io::{self, BufRead, Write},
    mem::size_of,
    sync::mpsc,
    time::{Duration, Instant},
};
use windows::Win32::{
    Foundation::*,
    Graphics::Gdi::{
        GetMonitorInfoW, MonitorFromPoint, HMONITOR, MONITORINFO, MONITOR_DEFAULTTOPRIMARY,
    },
    System::{
        RemoteDesktop::ProcessIdToSessionId,
        StationsAndDesktops::*,
        Threading::{GetCurrentProcessId, GetCurrentThreadId},
    },
    UI::Input::KeyboardAndMouse::*,
    UI::WindowsAndMessaging::{
        GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN,
        SM_YVIRTUALSCREEN,
    },
};

/// Consent UI uses this marker to discard this helper's synthetic events.
pub(super) const REMOTE_INPUT_MARKER: usize = 0x5244_494e;

fn desktop_name(d: HDESK) -> Result<Vec<u16>> {
    unsafe {
        let mut bytes = 0;
        let handle = HANDLE(d.0);
        let _ = GetUserObjectInformationW(handle, UOI_NAME, None, 0, Some(&mut bytes));
        ensure!((2..=4096).contains(&bytes), "cannot identify input desktop");
        let mut name = vec![0u16; bytes.div_ceil(2) as usize];
        GetUserObjectInformationW(
            handle,
            UOI_NAME,
            Some(name.as_mut_ptr().cast()),
            bytes,
            None,
        )?;
        Ok(name)
    }
}
pub fn interactive() -> Result<()> {
    unsafe {
        let mut session = 0;
        ProcessIdToSessionId(GetCurrentProcessId(), &mut session)?;
        ensure!(session != 0, "Session 0 has no interactive desktop");
        let input = OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, DESKTOP_READOBJECTS)?;
        let active = desktop_name(input);
        CloseDesktop(input)?;
        let name = active?;
        ensure!(
            name == desktop_name(GetThreadDesktop(GetCurrentThreadId())?)?
                && String::from_utf16_lossy(&name)
                    .trim_end_matches('\0')
                    .eq_ignore_ascii_case("default"),
            "secure or inactive desktop"
        );
        Ok(())
    }
}
fn scan(k: u8) -> Option<(u16, bool)> {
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
        70 => (0x37, true), // Print Screen
        71 => (0x46, false),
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
        117 => (0x3b, true),
        122..=125 => ([0x08, 0x17, 0x18, 0x0a][(k - 122) as usize], true),
        127..=129 => ([0x20, 0x30, 0x2e][(k - 127) as usize], true),
        133 => (0x7e, false),
        135..=139 => ([0x73, 0x70, 0x7d, 0x79, 0x7b][(k - 135) as usize], false),
        144..=147 => ([0x72, 0x71, 0x78, 0x77][(k - 144) as usize], false),
        104..=114 => (0x64 + u16::from(k - 104), false),
        115 => (0x76, false),
        73..=82 => (
            [0x52, 0x47, 0x49, 0x53, 0x4f, 0x51, 0x4d, 0x4b, 0x50, 0x48][(k - 73) as usize],
            true,
        ),
        224..=231 => (
            [0x1d, 0x2a, 0x38, 0x5b, 0x1d, 0x36, 0x38, 0x5c][(k - 224) as usize],
            matches!(k, 227 | 228 | 230 | 231),
        ),
        _ => return None,
    };
    Some((code, ext))
}
fn send(i: INPUT) -> Result<()> {
    unsafe {
        ensure!(
            SendInput(&[i], size_of::<INPUT>() as i32) == 1,
            "SendInput refused (UIPI or desktop boundary)"
        );
        Ok(())
    }
}
fn key(k: u8, down: bool) -> Result<()> {
    if k == 72 {
        return send(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VK_PAUSE,
                    dwExtraInfo: REMOTE_INPUT_MARKER,
                    dwFlags: if down {
                        KEYBD_EVENT_FLAGS(0)
                    } else {
                        KEYEVENTF_KEYUP
                    },
                    ..Default::default()
                },
            },
        });
    }
    if let Some((sc, ext)) = scan(k) {
        let mut flags = KEYEVENTF_SCANCODE;
        if ext {
            flags |= KEYEVENTF_EXTENDEDKEY
        }
        if !down {
            flags |= KEYEVENTF_KEYUP
        }
        send(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wScan: sc,
                    dwExtraInfo: REMOTE_INPUT_MARKER,
                    dwFlags: flags,
                    ..Default::default()
                },
            },
        })?;
    }
    Ok(())
}
fn mouse(flag: MOUSE_EVENT_FLAGS, dx: i32, dy: i32, data: u32) -> Result<()> {
    send(INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: data,
                dwExtraInfo: REMOTE_INPUT_MARKER,
                dwFlags: flag,
                ..Default::default()
            },
        },
    })
}
fn button(s: &str, down: bool) -> Result<()> {
    let (d, u, x) = match s {
        "left" => (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, 0),
        "right" => (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, 0),
        "middle" => (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, 0),
        "back" => (MOUSEEVENTF_XDOWN, MOUSEEVENTF_XUP, 1),
        "forward" => (MOUSEEVENTF_XDOWN, MOUSEEVENTF_XUP, 2),
        _ => bail!("unknown button"),
    };
    mouse(if down { d } else { u }, 0, 0, x)
}
#[derive(Default)]
struct Held {
    keys: BTreeSet<u8>,
    buttons: BTreeSet<String>,
    locked: bool,
}
impl Drop for Held {
    fn drop(&mut self) {
        unsafe {
            if self.locked {
                let _ = BlockInput(false);
            }
        }
        // Releases belong to the approved interactive desktop too.
        if interactive().is_err() {
            return;
        }
        for &k in &self.keys {
            let _ = key(k, false);
        }
        for b in &self.buttons {
            let _ = button(b, false);
        }
    }
}
pub fn run() -> Result<()> {
    interactive()?;
    unsafe {
        let _ = windows::Win32::UI::HiDpi::SetProcessDpiAwarenessContext(
            windows::Win32::UI::HiDpi::DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
        );
    }
    let mut state = Held::default();
    let (tx, rx) = mpsc::sync_channel(16);
    std::thread::spawn(move || {
        for s in io::stdin().lock().lines().map_while(Result::ok) {
            if tx.send(s).is_err() {
                break;
            }
        }
    });
    println!("{{\"ready\":true}}");
    io::stdout().flush()?;
    let mut deadline: Option<Instant> = None;
    let mut in_picture = true;
    let mut suppressed_buttons = BTreeSet::<String>::new();
    let mut selected: Option<(Option<String>, HMONITOR)> = None;
    loop {
        let now = Instant::now();
        if deadline.is_some_and(|at| at <= now) {
            unsafe {
                BlockInput(false)?;
            }
            state.locked = false;
            deadline = None;
        }
        let line = match deadline {
            Some(at) => match rx.recv_timeout(at.saturating_duration_since(now)) {
                Ok(v) => v,
                Err(mpsc::RecvTimeoutError::Timeout) => continue,
                Err(_) => break,
            },
            None => match rx.recv() {
                Ok(v) => v,
                Err(_) => break,
            },
        };
        let p: Value = serde_json::from_str(&line)?;
        let result = (|| -> Result<()> {
            interactive()?;
            if let Some(on) = p["lock"].as_bool() {
                if state.locked == on {
                    return Ok(());
                }
                unsafe {
                    BlockInput(on)?;
                }
                state.locked = on;
                deadline = on.then(|| Instant::now() + Duration::from_secs(15));
            } else if p["keys"].is_array() {
                let keys: BTreeSet<u8> = serde_json::from_value(p["keys"].clone())?;
                let buttons: BTreeSet<String> = serde_json::from_value(p["buttons"].clone())?;
                let mut changes: Vec<_> = state.keys.symmetric_difference(&keys).copied().collect();
                changes.sort_by_key(|k| match (keys.contains(k), (224..=231).contains(k)) {
                    (false, false) => 0,
                    (false, true) => 1,
                    (true, true) => 2,
                    (true, false) => 3,
                });
                for k in changes {
                    let down = keys.contains(&k);
                    key(k, down)?;
                    if down {
                        state.keys.insert(k);
                    } else {
                        state.keys.remove(&k);
                    }
                }
                suppressed_buttons.retain(|b| buttons.contains(b));
                for b in state
                    .buttons
                    .symmetric_difference(&buttons)
                    .cloned()
                    .collect::<Vec<_>>()
                {
                    let down = buttons.contains(&b);
                    if down && !in_picture {
                        suppressed_buttons.insert(b.clone());
                    }
                    if down && suppressed_buttons.contains(&b) {
                        continue;
                    }
                    button(&b, down)?;
                    if down {
                        state.buttons.insert(b);
                    } else {
                        state.buttons.remove(&b);
                    }
                }
            } else if let Some(point) = p.get("absolute") {
                let id = p["display_id"].as_str();
                let monitor = match &selected {
                    _ if id.is_none() => unsafe {
                        MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTOPRIMARY)
                    },
                    Some((key, monitor)) if id.is_some() && key.as_deref() == id => *monitor,
                    _ => {
                        let output = super::display::selected(id)?;
                        selected = Some((id.map(str::to_owned), output.monitor));
                        output.monitor
                    }
                };
                let mut info = MONITORINFO {
                    cbSize: size_of::<MONITORINFO>() as u32,
                    ..Default::default()
                };
                if !unsafe { GetMonitorInfoW(monitor, &mut info) }.as_bool() {
                    selected = None;
                    bail!("selected monitor disconnected");
                }
                let r = info.rcMonitor;
                let (w, h) = (f64::from(r.right - r.left), f64::from(r.bottom - r.top));
                let (fw, fh) = (
                    p["frame_width"].as_f64().unwrap_or(0.),
                    p["frame_height"].as_f64().unwrap_or(0.),
                );
                ensure!(
                    w > 0. && h > 0. && fw > 0. && fh > 0.,
                    "invalid display bounds"
                );
                let scale = (fw / w).min(fh / h);
                let normalized = |v: &Value, frame: f64, content: f64| -> Result<f64> {
                    let value = v
                        .as_f64()
                        .filter(|v| (0.0..=1.0).contains(v))
                        .ok_or_else(|| anyhow::anyhow!("invalid coordinate"))?;
                    Ok((value * frame - (frame - content) / 2.) / content)
                };
                let u = normalized(&point["x"], fw, w * scale)?;
                let v = normalized(&point["y"], fh, h * scale)?;
                in_picture = (0.0..=1.0).contains(&u) && (0.0..=1.0).contains(&v);
                if !in_picture && state.buttons.is_empty() {
                    return Ok(());
                }
                let axis = |value: f64, start, end, origin, size| -> Result<i32> {
                    ensure!(size > 1 && end > start, "monitor bounds unavailable");
                    Ok(((f64::from(start - origin)
                        + value.clamp(0., 1.) * f64::from(end - start - 1))
                        * 65535.0
                        / f64::from(size - 1))
                    .round()
                    .clamp(0., 65535.) as i32)
                };
                unsafe {
                    let x = axis(
                        u,
                        r.left,
                        r.right,
                        GetSystemMetrics(SM_XVIRTUALSCREEN),
                        GetSystemMetrics(SM_CXVIRTUALSCREEN),
                    )?;
                    let y = axis(
                        v,
                        r.top,
                        r.bottom,
                        GetSystemMetrics(SM_YVIRTUALSCREEN),
                        GetSystemMetrics(SM_CYVIRTUALSCREEN),
                    )?;
                    mouse(
                        MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                        x,
                        y,
                        0,
                    )?;
                }
            } else if let Some(wheel) = p.get("wheel") {
                if !in_picture {
                    return Ok(());
                }
                for (axis, flag, step) in [
                    ("dx", MOUSEEVENTF_HWHEEL, 120),
                    ("dy", MOUSEEVENTF_WHEEL, -120),
                ] {
                    let n = wheel[axis]
                        .as_i64()
                        .filter(|v| (-120..=120).contains(v))
                        .ok_or_else(|| anyhow::anyhow!("invalid wheel delta"))?;
                    if n != 0 {
                        mouse(flag, 0, 0, (n * step) as u32)?;
                    }
                }
            } else {
                in_picture = true;
                mouse(
                    MOUSEEVENTF_MOVE,
                    serde_json::from_value(p["dx"].clone())?,
                    serde_json::from_value(p["dy"].clone())?,
                    0,
                )?
            }
            Ok(())
        })();
        println!(
            "{}",
            match result {
                Ok(()) => json!({"ok":true}),
                Err(e) => json!({"error":e.to_string()}),
            }
        );
        io::stdout().flush()?;
    }
    Ok(())
}
