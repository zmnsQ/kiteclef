//! Private stdin/stdout worker. AppKit and HWND creation live on the main thread.
#![cfg_attr(windows, windows_subsystem = "windows")]
#[cfg(any(target_os = "macos", windows))]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    use rd_seamless::{
        client::{DesktopMapping, NativeWindows, WindowManager},
        protocol::FrameHeader,
        surface_io::{decode, read_record, write_record},
        Binding, Command, WindowInfo,
    };
    use serde_json::{json, Value};
    use std::{
        io,
        sync::mpsc,
        thread,
        time::{Duration, Instant},
    };
    let (tx, rx) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut input = io::stdin().lock();
        while let Ok(record) = read_record(&mut input) {
            if tx.send(record).is_err() {
                break;
            }
        }
    });
    let native = NativeWindows::new()?;
    let area = native.work_area()?;
    let mut manager = None;
    let mut out = io::stdout().lock();
    let start = Instant::now();
    let mut clicks = Vec::<Value>::new();
    let mut pending = Vec::<Command>::new();
    loop {
        if let Some(m) = manager.as_mut() as Option<&mut WindowManager<NativeWindows>> {
            for intent in m.poll(start.elapsed())? {
                let command = Command::from(intent);
                // WindowManager emits Close only once per lease. Keep it even
                // during bursts of geometry changes or scroll input.
                if pending.len() < 32 || matches!(command, Command::Close(_)) {
                    pending.push(command);
                }
            }
            #[cfg(target_os = "macos")]
            for (surface, header) in m.presented_surfaces() {
                while let Some((x, y, viewport, scroll)) = surface.take_content_event() {
                    if clicks.len() < 32 {
                        let mut point = json!({"frame":header,"viewport":viewport,"x":x,"y":y});
                        if scroll != [0., 0.] {
                            point["scroll"] = json!(scroll);
                        }
                        clicks.push(point);
                    }
                }
            }
        }
        let (meta, body) = match rx.recv_timeout(Duration::from_millis(12)) {
            Ok(v) => v,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(_) => break,
        };
        let answer = (|| -> Result<Value, Box<dyn std::error::Error>> {
            let method = meta["op"].as_str().ok_or("invalid operation")?;
            if method == "attach" && manager.is_none() {
                let info: WindowInfo = serde_json::from_value(meta["window"].clone())?;
                // Keep the remote window inside the user's actual local work area.
                let scale = (f64::from(area.w) / f64::from(info.bounds.w.max(1)))
                    .min(f64::from(area.h) / f64::from(info.bounds.h.max(1)))
                    .min(1.);
                let mapping = DesktopMapping::new(
                    (info.bounds.x, info.bounds.y),
                    (area.x + 20, area.y + 20),
                    scale,
                )?;
                manager = Some(WindowManager::with_mapping(NativeWindows::new()?, mapping));
            }
            let m = manager.as_mut().ok_or("no attached window")?;
            if method == "poll" {
                return Ok(
                    json!({"intents":std::mem::take(&mut pending),"content_presses":std::mem::take(&mut clicks)}),
                );
            }
            let b: Binding = serde_json::from_value(meta["binding"].clone())?;
            match method {
                "attach" | "update" => {
                    let mut win: WindowInfo = serde_json::from_value(meta["window"].clone())?;
                    // The local close button detaches this surface, even when the
                    // remote application disallows closing its own window.
                    win.closable = true;
                    if win.window_id != b.window_id {
                        return Err("window identity mismatch".into());
                    }
                    if method == "attach" {
                        m.attach(win, b.lease)?;
                    } else {
                        m.update(win, b.lease)?;
                    }
                }
                "detach" => {
                    m.detach(&b.window_id, b.lease)?;
                    return Ok(json!({"native_surfaces":m.factory().live_surface_count()}));
                }
                "frame" => {
                    let stamp: FrameHeader = serde_json::from_value(meta["header"].clone())?;
                    if stamp.window_id != b.window_id || stamp.lease != b.lease {
                        return Err("stale window".into());
                    }
                    let frame = decode(&stamp, &body)?;
                    m.present_captured(&stamp, &frame)?;
                }
                "map" => {}
                "inspect" => {}
                _ => return Err("unsupported operation".into()),
            }
            let surface = m.surface(&b.window_id, b.lease)?;
            let mut status = json!({"native_window_id":surface.native_id(),"native_pid":std::process::id(),"native_surfaces":m.factory().live_surface_count(),"viewport":surface.content_viewport(),"header":m.presented_stamp(&b.window_id,b.lease)?});
            #[cfg(windows)]
            {
                status["remote_focused"] = json!(surface.remote_focused());
                status["local_foreground"] = json!(surface.local_foreground());
            }
            if method == "inspect" {
                status["center_rgb"] = json!(surface.center_pixel()?);
            }
            Ok(status)
        })();
        let reply = match answer {
            Ok(v) => json!({"ok":v}),
            Err(e) => json!({"error":e.to_string()}),
        };
        write_record(&mut out, &reply, &[])?;
    }
    if let Some(mut m) = manager {
        m.disconnect();
    }
    Ok(())
}
#[cfg(not(any(target_os = "macos", windows)))]
fn main() {
    eprintln!("Native application windows require macOS or Windows.");
}
