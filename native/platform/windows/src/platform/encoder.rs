use super::{capture::Capture, display};
use anyhow::{bail, ensure, Context, Result};
use serde_json::{json, Value};
use std::{
    io::{self, Write},
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};
use windows::Win32::Graphics::Dxgi::{
    DXGI_ERROR_ACCESS_LOST, DXGI_ERROR_DEVICE_REMOVED, DXGI_ERROR_DEVICE_RESET,
};

fn ffmpeg() -> Command {
    let executable = std::env::var_os("RD_FFMPEG").or_else(|| {
        let bundled = std::env::current_exe().ok()?.with_file_name("ffmpeg.exe");
        bundled.is_file().then(|| bundled.into_os_string())
    });
    Command::new(executable.unwrap_or_else(|| "ffmpeg.exe".into()))
}
fn vendor_api(vendor: u64) -> Option<&'static str> {
    match vendor {
        0x10de => Some("nvenc"),
        0x8086 => Some("qsv"),
        0x1002 | 0x1022 => Some("amf"),
        _ => None,
    }
}
fn candidates(vendor: u64, codec: &str) -> Vec<String> {
    let mut c = vec![];
    let prefix = if codec == "hevc" { "hevc" } else { "h264" };
    if let Some(api) = vendor_api(vendor) {
        c.push(format!("{prefix}_{api}"));
    }
    if vendor == 0 {
        for api in ["nvenc", "qsv", "amf"] {
            c.push(format!("{prefix}_{api}"));
        }
    }
    c.push(format!("{prefix}_mf"));
    c
}
fn options(cmd: &mut Command, encoder: &str, bitrate: u32) {
    cmd.args([
        "-c:v",
        encoder,
        "-b:v",
        &bitrate.to_string(),
        "-bf",
        "0",
        "-g",
        "15",
    ]);
    if encoder.ends_with("_mf") {
        cmd.args(["-hw_encoding", "1"]);
    }
    if encoder.ends_with("_nvenc") {
        cmd.args(["-tune", "ull"]);
    }
    if encoder.starts_with("h264") {
        cmd.args(["-profile:v", "baseline"]);
    }
}
fn trial(enc: &str, w: u32, h: u32, fps: u32) -> bool {
    let mut c = ffmpeg();
    c.args([
        "-nostdin",
        "-loglevel",
        "error",
        "-f",
        "lavfi",
        "-i",
        &format!("color=size={w}x{h}:rate={fps}"),
        "-frames:v",
        "1",
    ]);
    options(&mut c, enc, 12_000_000);
    let Ok(mut proc) = c
        .args(["-f", "null", "-"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        match proc.try_wait() {
            Ok(Some(s)) => return s.success(),
            Ok(None) => std::thread::sleep(Duration::from_millis(20)),
            Err(_) => break,
        }
    }
    let _ = proc.kill();
    let _ = proc.wait();
    false
}
pub fn preflight(id: Option<&str>, profile: Option<(u32, u32, u32)>) -> Result<Value> {
    let capture = Capture::automatic(id);
    let screen = capture.is_ok();
    drop(capture);
    let mut r = json!({"screen":screen});
    if let Some((w, h, fps)) = profile {
        ensure!(
            (16..=7680).contains(&w) && (16..=4320).contains(&h) && (1..=240).contains(&fps),
            "invalid profile"
        );
        r["supported"] = json!(
            screen
                && display::selected(id).is_ok_and(|o| {
                    encoders_for_monitor(o.info["vendor_id"].as_u64().unwrap_or(0))
                        .is_ok_and(|list| list.iter().any(|enc| trial(enc, w, h, fps)))
                })
        );
    }
    Ok(r)
}
const PROBE_MODES: [(u32, u32, u32); 7] = [
    (1920, 1080, 30),
    (1920, 1080, 60),
    (2560, 1440, 30),
    (2560, 1440, 60),
    (3840, 2160, 30),
    (3840, 2160, 60),
    (3840, 2160, 120),
];
fn probe_backend(api: &str) -> Vec<Value> {
    let mut rows = Vec::new();
    for codec in ["h264", "hevc"] {
        let encoder = format!("{codec}_{api}");
        for (w, h, fps) in PROBE_MODES {
            let hardware = trial(&encoder, w, h, fps);
            rows.push(json!({"codec":codec,"width":w,"height":h,"fps":fps,"depth":8,"chroma":"420","hdr":false,"encoder":encoder,"hardware":hardware,"throughput_measured":false}));
        }
    }
    rows
}
pub fn capabilities() -> Result<Value> {
    let adapters = display::adapters()?;
    let mut workers = std::collections::HashMap::new();
    for d in &adapters {
        if let Some(api) = vendor_api(d.VendorId as u64) {
            workers
                .entry(api)
                .or_insert_with(|| std::thread::spawn(move || probe_backend(api)));
        }
    }
    let mut results = std::collections::HashMap::new();
    for (api, thread) in workers {
        results.insert(
            api,
            thread
                .join()
                .map_err(|_| anyhow::anyhow!("hardware probe interrupted"))?,
        );
    }
    // Media Foundation may select any GPU. Probe it after vendor-specific sessions close.
    let mf = if adapters.is_empty() {
        vec![]
    } else {
        probe_backend("mf")
    };
    let mut list = Vec::new();
    for d in adapters {
        let mut formats = vendor_api(d.VendorId as u64)
            .and_then(|api| results.get(api))
            .cloned()
            .unwrap_or_default();
        formats.extend_from_slice(&mf);
        list.push(json!({"adapter":display::wide(&d.Description),"vendor_id":d.VendorId,"encoder_device":"auto","formats":formats}));
    }
    Ok(
        json!({"screen":Capture::automatic(None).is_ok(),"backend":"DXGI/WGC","input":super::input::interactive().is_ok(),"adapters":list}),
    )
}
fn encoders_for_monitor(vendor: u64) -> Result<Vec<String>> {
    let mut list = candidates(vendor, "h264");
    list.retain(|e| e != "h264_mf");
    for g in display::adapters()? {
        for enc in candidates(g.VendorId as u64, "h264") {
            if enc != "h264_mf" && !list.contains(&enc) {
                list.push(enc);
            }
        }
    }
    list.push("h264_mf".into());
    Ok(list)
}
struct Encoder {
    proc: Child,
    reader: Option<std::thread::JoinHandle<Result<()>>>,
    geometry: (u32, u32, i64),
}
impl Drop for Encoder {
    fn drop(&mut self) {
        self.proc.stdin.take();
        let _ = self.proc.kill();
        let _ = self.proc.wait();
        if let Some(t) = self.reader.take() {
            let _ = t.join();
        }
    }
}
pub fn stream(id: Option<&str>, width: u32, height: u32, fps: u32, bitrate: u32) -> Result<()> {
    ensure!(
        [(320, 180), (1920, 1080), (2560, 1440), (3840, 2160)].contains(&(width, height))
            && [30, 60].contains(&fps)
            && (100_000..=100_000_000).contains(&bitrate),
        "invalid profile"
    );
    let target = display::selected(id)?;
    let vendor = target.info["vendor_id"].as_u64().unwrap_or(0);
    let id = target.info["display_id"]
        .as_str()
        .context("missing monitor ID")?;
    let encoder = encoders_for_monitor(vendor)?
        .into_iter()
        .find(|s| trial(s, width, height, fps))
        .context("no usable hardware H.264 encoder (check RD_FFMPEG)")?;
    let open = || Capture::automatic(Some(id));
    let mut cap = open()?;
    let (mut child, mut previous) = (None::<Encoder>, None);
    let period = Duration::from_nanos(1_000_000_000 / u64::from(fps));
    let mut last = Instant::now() - Duration::from_secs(1);
    let mut started = false;
    loop {
        let captured = match cap.frame() {
            Ok(f) => f,
            Err(e)
                if e.downcast_ref::<windows::core::Error>().is_some_and(|w| {
                    [
                        DXGI_ERROR_ACCESS_LOST,
                        DXGI_ERROR_DEVICE_REMOVED,
                        DXGI_ERROR_DEVICE_RESET,
                    ]
                    .contains(&w.code())
                }) =>
            {
                let mut restored = None;
                for _ in 0..40 {
                    std::thread::sleep(Duration::from_millis(125));
                    if let Ok(c) = open() {
                        restored = Some(c);
                        break;
                    }
                }
                previous = None;
                child.take();
                cap = restored.context("display access could not be restored")?;
                continue;
            }
            Err(e) => return Err(e),
        };
        if let Some(frame) = captured {
            previous = Some(frame)
        }
        let Some((w, h, bytes)) = previous.as_ref() else {
            continue;
        };
        let now = Instant::now();
        if now - last < period {
            std::thread::sleep(period - (now - last));
        }
        last = Instant::now();
        let geometry = (*w, *h, cap.rotation);
        if child.as_ref().is_some_and(|c| c.geometry != geometry) {
            child.take();
        }
        if child.is_none() {
            let mut c = ffmpeg();
            let rotate = match cap.rotation {
                90 => "transpose=clock,",
                180 => "hflip,vflip,",
                270 => "transpose=cclock,",
                _ => "",
            };
            c.args(["-hide_banner","-loglevel","error","-f","rawvideo","-pixel_format","bgra","-video_size",&format!("{w}x{h}"),"-framerate",&fps.to_string(),"-i","pipe:0","-vf",&format!("{rotate}scale={width}:{height}:force_original_aspect_ratio=decrease:force_divisible_by=2,pad={width}:{height}:(ow-iw)/2:(oh-ih)/2,format=nv12")]);
            options(&mut c, &encoder, bitrate);
            let mut proc = c
                .args([
                    "-flush_packets",
                    "1",
                    "-muxdelay",
                    "0",
                    "-mpegts_start_pid",
                    "256",
                    "-f",
                    "mpegts",
                    "pipe:1",
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()?;
            let pipe = proc.stdout.take().unwrap();
            let header = !started;
            started = true;
            let reader = std::thread::spawn(move || {
                rd_platform::transport::demux(pipe, io::stdout().lock(), header)
            });
            child = Some(Encoder {
                proc,
                geometry,
                reader: Some(reader),
            });
        }
        let enc = child.as_mut().unwrap();
        if enc.reader.as_ref().is_some_and(|t| t.is_finished()) {
            let thread = enc.reader.take().unwrap();
            thread
                .join()
                .map_err(|_| anyhow::anyhow!("encoder output thread panicked"))??;
            bail!("encoder output closed");
        }
        let proc = &mut enc.proc;
        if proc.try_wait()?.is_some() {
            bail!("hardware encoder stopped")
        }
        proc.stdin.as_mut().unwrap().write_all(bytes)?;
    }
}
