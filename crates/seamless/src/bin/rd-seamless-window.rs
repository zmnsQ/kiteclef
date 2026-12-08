//! Private stdin/stdout worker. AppKit and HWND creation live on the main thread.
#![cfg_attr(windows, windows_subsystem = "windows")]
#[cfg(windows)]
mod native_picker;

#[cfg(any(target_os = "macos", windows))]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    #[cfg(windows)]
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("--seamless-picker")) {
        return native_picker::run().map_err(Into::into);
    }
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
    #[cfg(target_os = "macos")]
    let mut dock_badges = std::collections::BTreeMap::<(String, u64), u32>::new();
    let mut active_mapping: Option<DesktopMapping> = None;
    let mut out = io::stdout().lock();
    let start = Instant::now();
    let mut events = Vec::<Value>::new();
    let mut pending = Vec::<Command>::new();
    loop {
        if let Some(m) = manager.as_mut() as Option<&mut WindowManager<NativeWindows>> {
            for intent in m.poll(start.elapsed())? {
                let command = Command::from(intent);
                if let Command::Resize {
                    window_id, lease, ..
                } = &command
                {
                    pending.retain(|older| {
                        !matches!(older, Command::Resize { window_id: id, lease: l, .. }
                            if id == window_id && l == lease)
                    });
                    // Final sizes cannot disappear while waiting for the next IPC poll.
                    // There is at most one retained size per attached window.
                    pending.push(command);
                    continue;
                }
                // WindowManager emits Close only once per lease. Keep it even
                // during bursts of geometry changes or scroll input.
                if pending.len() < 32 || matches!(command, Command::Close(_)) {
                    pending.push(command);
                }
            }
            for (surface, header) in m.presented_surfaces() {
                // Drained from one ordered queue: clicks, drags, scrolls and keystrokes
                // preserve exact user order.
                let mut saturated = false;
                for mut item in surface.take_content_events() {
                    if events.len() >= 96 {
                        if !saturated {
                            // Explicit saturation feedback, never silent truncation.
                            events.push(json!({"kind":"overflow"}));
                            saturated = true;
                        }
                        continue;
                    }
                    if item["kind"] == "click" {
                        let viewport =
                            json!({"x":item["vx"],"y":item["vy"],"w":item["vw"],"h":item["vh"]});
                        let mut point =
                            json!({"frame":header,"viewport":viewport,"x":item["x"],"y":item["y"]});
                        let dx = item["dx"].as_f64().unwrap_or(0.);
                        let dy = item["dy"].as_f64().unwrap_or(0.);
                        if dx != 0. || dy != 0. {
                            point["scroll"] = json!([dx, dy]);
                        }
                        events.push(point);
                    } else {
                        item["window_id"] = json!(header.window_id);
                        item["lease"] = json!(header.lease);
                        events.push(item);
                    }
                }
            }
        }
        let (meta, body) = match rx.recv_timeout(Duration::from_millis(8)) {
            Ok(v) => v,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(_) => break,
        };
        let answer = (|| -> Result<Value, Box<dyn std::error::Error>> {
            let method = meta["op"].as_str().ok_or("invalid operation")?;
            if method == "attach" && manager.is_none() {
                let info: WindowInfo = serde_json::from_value(meta["window"].clone())?;
                // Keep the remote window comfortably inside the user's actual local work area.
                let usable_w = area.w.saturating_sub(48).max(320);
                let usable_h = area.h.saturating_sub(48).max(240);
                let scale = (f64::from(usable_w) / f64::from(info.bounds.w.max(1)))
                    .min(f64::from(usable_h) / f64::from(info.bounds.h.max(1)))
                    .min(1.);
                let mapping = DesktopMapping::new(
                    (info.bounds.x, info.bounds.y),
                    (area.x + 24, area.y + 24),
                    scale,
                )?;
                active_mapping = Some(mapping);
                manager = Some(WindowManager::with_mapping(NativeWindows::new()?, mapping));
            }
            let m = manager.as_mut().ok_or("no attached window")?;
            if method == "poll" {
                return Ok(json!({
                    "intents":std::mem::take(&mut pending),
                    "content_events":std::mem::take(&mut events),
                }));
            }
            let b: Binding = serde_json::from_value(meta["binding"].clone())?;
            // These operations are private helper IPC only. The regular
            // poll never contains file paths, nor can a peer IPC message arm it.
            if matches!(
                method,
                "arm_local_file_drop" | "cancel_local_file_drop" | "take_local_file_drop"
            ) {
                let surface = m.surface(&b.window_id, b.lease)?;
                return match method {
                    "arm_local_file_drop" => {
                        m.presented_stamp(&b.window_id, b.lease)?
                            .ok_or("no current presented frame")?;
                        surface.arm_local_file_drop()?;
                        Ok(json!({"armed":true}))
                    }
                    "cancel_local_file_drop" => {
                        surface.cancel_local_file_drop();
                        Ok(json!({"armed":false}))
                    }
                    _ => Ok(json!({
                        "binding": b,
                        "local_paths": surface.take_local_file_drop(),
                    })),
                };
            }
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
                        if let Some(mapping) = active_mapping {
                            if let Ok(local) = mapping.to_local(win.bounds) {
                                let off_x = local.x < area.x
                                    || local.x + local.w as i32 > area.x + area.w as i32;
                                let off_y = local.y < area.y
                                    || local.y + local.h as i32 > area.y + area.h as i32;
                                if off_x || off_y {
                                    let step = (m.len() as i32) * 28;
                                    let clamped = rd_seamless::Bounds {
                                        x: area.x + 24 + step,
                                        y: area.y + 24 + step,
                                        w: local.w.min(area.w.saturating_sub(48).max(320)),
                                        h: local.h.min(area.h.saturating_sub(48).max(240)),
                                    };
                                    if let Ok(remapped) = mapping.to_remote(clamped) {
                                        win.bounds = remapped;
                                    }
                                }
                            }
                        }
                        m.attach(win, b.lease)?;
                    } else {
                        m.update(win, b.lease)?;
                    }
                    #[cfg(target_os = "macos")]
                    {
                        let key = (b.window_id.clone(), b.lease);
                        if let Some(n) = meta["window"]["dock_badge"]
                            .as_u64()
                            .filter(|&n| n <= 99_999)
                        {
                            dock_badges.insert(key, n as u32);
                        } else {
                            dock_badges.remove(&key);
                        }
                        // Multiple windows for one app share its one Dock tile.
                        m.factory()
                            .set_dock_badge(dock_badges.values().copied().max().unwrap_or(0));
                    }
                }
                "detach" => {
                    m.detach(&b.window_id, b.lease)?;
                    #[cfg(target_os = "macos")]
                    {
                        dock_badges.remove(&(b.window_id.clone(), b.lease));
                        m.factory()
                            .set_dock_badge(dock_badges.values().copied().max().unwrap_or(0));
                    }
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
                #[cfg(windows)]
                "activate_desktop" => m.surface(&b.window_id, b.lease)?.activate_desktop(),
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
