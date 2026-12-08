use super::{capture::Capture, display};
// Keep the sidecar's validation in sync without linking the RTC stack into it.
#[path = "../../../../../crates/media/src/profiles.rs"]
mod profiles;
use anyhow::{bail, ensure, Context, Result};
use profiles::{bitrate_for_rate, rates_for, MAX_BITRATE, MODES};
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
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Codec {
    H264,
    Hevc,
}
impl Codec {
    pub(super) fn from_args(args: &[String]) -> Result<Self> {
        let mut options = args
            .iter()
            .enumerate()
            .filter(|(_, arg)| arg.as_str() == "--codec");
        let Some((index, _)) = options.next() else {
            return Ok(Self::H264);
        };
        ensure!(options.next().is_none(), "--codec specified more than once");
        match args.get(index + 1).map(String::as_str) {
            Some("h264") => Ok(Self::H264),
            Some("hevc") => Ok(Self::Hevc),
            _ => bail!("--codec requires h264 or hevc"),
        }
    }
    fn name(self) -> &'static str {
        match self {
            Self::H264 => "h264",
            Self::Hevc => "hevc",
        }
    }
}

fn candidates(
    monitor_vendor: u64,
    other_vendors: impl IntoIterator<Item = u64>,
    codec: Codec,
) -> Vec<String> {
    let mut apis = Vec::new();
    if monitor_vendor == 0 {
        apis.extend(["nvenc", "qsv", "amf"]);
    } else if let Some(api) = vendor_api(monitor_vendor) {
        apis.push(api);
    }
    for api in other_vendors.into_iter().filter_map(vendor_api) {
        if !apis.contains(&api) {
            apis.push(api);
        }
    }
    apis.push("mf");
    apis.into_iter()
        .map(|api| format!("{}_{api}", codec.name()))
        .collect()
}

fn mpegts_output(cmd: &mut Command) {
    // The MPEG-TS muxer converts length-prefixed H.264/HEVC to Annex B.
    // Use the same PID and muxer for the capability trial and the stream.
    cmd.args([
        "-flush_packets",
        "1",
        "-muxdelay",
        "0",
        "-mpegts_start_pid",
        "256",
        "-f",
        "mpegts",
        "pipe:1",
    ]);
}
const SOFTWARE_H264: &str = "h264_mf_software";

fn software_profile(codec: Codec, width: u32, height: u32, fps: u32) -> bool {
    codec == Codec::H264 && fps == 30 && matches!((width, height), (320, 180) | (1920, 1080))
}

fn options(cmd: &mut Command, encoder: &str, fps: u32, bitrate: u32) {
    let ffmpeg_encoder = if encoder == SOFTWARE_H264 {
        "h264_mf"
    } else {
        encoder
    };
    cmd.args([
        "-c:v",
        ffmpeg_encoder,
        "-b:v",
        &bitrate.to_string(),
        "-bf",
        "0",
        "-g",
        &fps.div_ceil(4).max(15).to_string(),
    ]);
    if encoder == SOFTWARE_H264 {
        cmd.args(["-hw_encoding", "0"]);
    } else if encoder.ends_with("_mf") {
        cmd.args(["-hw_encoding", "1"]);
    }
    if encoder.ends_with("_nvenc") {
        cmd.args(["-tune", "ull"]);
    }
    if ffmpeg_encoder.starts_with("h264") {
        // FFmpeg's Media Foundation wrapper expects the numeric profile ID
        // (eAVEncH264VProfile_Base), not the vendor encoders' named option.
        let profile = if ffmpeg_encoder == "h264_mf" {
            "66"
        } else {
            "baseline"
        };
        cmd.args(["-profile:v", profile]);
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Trial {
    Ready,
    BudgetExhausted,
    ToolUnavailable,
    LaunchFailed,
    EncoderFailed,
    TimedOut,
}

impl Trial {
    fn code(self) -> &'static str {
        match self {
            Self::Ready => "ready",
            Self::BudgetExhausted => "probe_budget_exhausted",
            Self::ToolUnavailable => "ffmpeg_unavailable",
            Self::LaunchFailed => "ffmpeg_launch_failed",
            Self::EncoderFailed => "encoder_process_failed",
            Self::TimedOut => "encoder_process_timed_out",
        }
    }

    fn inventory(self) -> Option<bool> {
        match self {
            Self::Ready => Some(true),
            Self::BudgetExhausted | Self::TimedOut => None,
            _ => Some(false),
        }
    }
}

fn trial(enc: &str, w: u32, h: u32, fps: u32, bitrate: u32, deadline: Instant) -> Trial {
    let deadline = deadline.min(Instant::now() + Duration::from_secs(4));
    if Instant::now() >= deadline {
        return Trial::BudgetExhausted;
    }
    let mut c = ffmpeg();
    c.args([
        "-nostdin",
        "-loglevel",
        "error",
        "-f",
        "lavfi",
        "-i",
        &format!("color=size={w}x{h}:rate={fps}"),
        "-vf",
        "format=nv12",
        "-frames:v",
        "1",
    ]);
    options(&mut c, enc, fps, bitrate);
    mpegts_output(&mut c);
    let mut proc = match c
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        Ok(proc) => proc,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Trial::ToolUnavailable,
        Err(_) => return Trial::LaunchFailed,
    };
    let mut failure = Trial::TimedOut;
    while Instant::now() < deadline {
        match proc.try_wait() {
            Ok(Some(s)) if s.success() => return Trial::Ready,
            Ok(Some(_)) => return Trial::EncoderFailed,
            Ok(None) => std::thread::sleep(Duration::from_millis(20)),
            Err(_) => {
                failure = Trial::EncoderFailed;
                break;
            }
        }
    }
    let _ = proc.kill();
    let _ = proc.wait();
    failure
}

fn select_encoder(
    vendor: u64,
    codec: Codec,
    w: u32,
    h: u32,
    fps: u32,
    bitrate: u32,
) -> Result<(Option<String>, Trial, Option<Trial>)> {
    let can_use_software = software_profile(codec, w, h, fps);
    let deadline = Instant::now() + Duration::from_secs(12);
    // Reserve time for software when the negotiated H.264 profile allows it.
    let hardware_deadline = if can_use_software {
        deadline - Duration::from_secs(4)
    } else {
        deadline
    };
    let mut hardware = Trial::BudgetExhausted;
    for encoder in encoders_for_monitor(vendor, codec)? {
        let attempt = trial(&encoder, w, h, fps, bitrate, hardware_deadline);
        if attempt == Trial::BudgetExhausted {
            break;
        }
        hardware = attempt;
        if hardware == Trial::Ready {
            return Ok((Some(encoder), hardware, None));
        }
    }
    let software = can_use_software.then(|| trial(SOFTWARE_H264, w, h, fps, bitrate, deadline));
    let encoder = (software == Some(Trial::Ready)).then(|| SOFTWARE_H264.into());
    Ok((encoder, hardware, software))
}

fn validate_profile(w: u32, h: u32, fps: u32, bitrate: u32) -> Result<()> {
    ensure!(
        rates_for(w, h).contains(&fps) && (100_000..=MAX_BITRATE).contains(&bitrate),
        "invalid profile"
    );
    Ok(())
}
pub fn preflight_with_bitrate(
    id: Option<&str>,
    profile: Option<(u32, u32, u32)>,
    bitrate: Option<u32>,
    codec: Codec,
) -> Result<Value> {
    let profile = profile.map(|(w, h, fps)| {
        (
            w,
            h,
            fps,
            bitrate.unwrap_or_else(|| bitrate_for_rate(w, fps)),
        )
    });
    if let Some((w, h, fps, bps)) = profile {
        validate_profile(w, h, fps, bps)?;
    }
    let screen = Capture::at_rate(id, profile.map_or(60, |(_, _, fps, _)| fps)).is_ok();
    let mut r = json!({"screen":screen,"codec":codec.name()});
    if let Some((w, h, fps, bitrate)) = profile {
        // Same exact profile trial and backend selection as live capture.
        let (encoder, hardware, software) = if screen {
            let monitor = display::selected(id)?;
            select_encoder(
                monitor.info["vendor_id"].as_u64().unwrap_or(0),
                codec,
                w,
                h,
                fps,
                bitrate,
            )?
        } else {
            (None, Trial::BudgetExhausted, None)
        };
        r["supported"] = json!(encoder.is_some());
        r["encoder_probe"] = json!({
            "hardware": screen.then(|| hardware.code()),
            "software": software.map(Trial::code),
        });
        if let Some(encoder) = encoder {
            r["software"] = json!(encoder == SOFTWARE_H264);
            r["encoder"] = json!(encoder);
        }
    }
    Ok(r)
}
fn probe_backend(api: &str, deadline: Instant) -> Vec<Value> {
    let mut rows = Vec::new();
    for codec in ["h264", "hevc"] {
        let encoder = format!("{codec}_{api}");
        for (w, h) in MODES {
            for &fps in rates_for(w, h) {
                // Probe the three conventional 60 Hz resolutions up front. Every
                // other row remains unknown until this exact profile is requested.
                let hardware =
                    if fps == 60 && [(1920, 1080), (2560, 1440), (3840, 2160)].contains(&(w, h)) {
                        trial(&encoder, w, h, fps, bitrate_for_rate(w, fps), deadline).inventory()
                    } else {
                        None
                    };
                rows.push(json!({"codec":codec,"width":w,"height":h,"fps":fps,"depth":8,"chroma":"420","hdr":false,"encoder":encoder,"hardware":hardware,"probe_status":if hardware.is_some(){"tested"}else{"on_demand"},"throughput_measured":false}));
            }
        }
    }
    rows
}
pub fn capabilities() -> Result<Value> {
    let adapters = display::adapters()?;
    let mut workers = std::collections::HashMap::new();
    let vendor_deadline = Instant::now() + Duration::from_secs(6);
    for d in &adapters {
        if let Some(api) = vendor_api(d.VendorId as u64) {
            workers
                .entry(api)
                .or_insert_with(|| std::thread::spawn(move || probe_backend(api, vendor_deadline)));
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
        probe_backend("mf", Instant::now() + Duration::from_secs(6))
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
    let screen = Capture::automatic(None).is_ok();
    let mut software = Vec::new();
    let hardware_found = list.iter().any(|adapter| {
        adapter["formats"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|row| row["hardware"] == true)
    });
    if screen && !hardware_found {
        let deadline = Instant::now() + Duration::from_secs(6);
        for (w, h) in [(320, 180), (1920, 1080)] {
            let fps = 30;
            if trial(SOFTWARE_H264, w, h, fps, bitrate_for_rate(w, fps), deadline) == Trial::Ready {
                software.push(json!({
                    "codec":"h264","width":w,"height":h,"fps":fps,"depth":8,
                    "chroma":"420","hdr":false,"encoder":"h264_mf","hardware":false,"software":true,
                    "probe_status":"tested","throughput_measured":false
                }));
            }
        }
    }
    Ok(
        json!({"screen":screen,"backend":"DXGI/WGC","input":super::input::interactive().is_ok(),"adapters":list,"formats":software}),
    )
}
fn encoders_for_monitor(vendor: u64, codec: Codec) -> Result<Vec<String>> {
    Ok(candidates(
        vendor,
        display::adapters()?
            .iter()
            .map(|gpu| u64::from(gpu.VendorId)),
        codec,
    ))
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
pub fn stream(
    id: Option<&str>,
    width: u32,
    height: u32,
    fps: u32,
    bitrate: u32,
    codec: Codec,
) -> Result<()> {
    validate_profile(width, height, fps, bitrate)?;
    let target = display::selected(id)?;
    let vendor = target.info["vendor_id"].as_u64().unwrap_or(0);
    let id = target.info["display_id"]
        .as_str()
        .context("missing monitor ID")?;
    let encoder = select_encoder(vendor, codec, width, height, fps, bitrate)?
        .0
        .with_context(|| {
            format!(
                "no usable {} encoder for the negotiated profile",
                codec.name()
            )
        })?;
    let open = || Capture::at_rate(Some(id), fps);
    let mut cap = open()?;
    let (mut child, mut previous) = (None::<Encoder>, None);
    let period = Duration::from_nanos(1_000_000_000 / u64::from(fps));
    let mut next = Instant::now();
    let mut last = next - Duration::from_secs(1);
    let mut pending = false;
    let mut started = false;
    loop {
        let captured = match cap.frame_with_timeout(period.min(Duration::from_millis(8))) {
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
                pending = false;
                child.take();
                cap = restored.context("display access could not be restored")?;
                continue;
            }
            Err(e) => return Err(e),
        };
        if let Some(frame) = captured {
            previous = Some(frame);
            pending = true;
        }
        let Some((w, h, bytes)) = previous.as_ref() else {
            continue;
        };
        let now = Instant::now();
        // The last changed image must reach the viewer even if it arrived just
        // ahead of the target deadline. During an idle period one repeat per
        // second keeps the encoder and PES boundary moving.
        if (!pending && now - last < Duration::from_secs(1)) || now + period / 8 < next {
            continue;
        }
        pending = false;
        next = if now >= next + period { now } else { next } + period;
        last = now;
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
            c.args(["-hide_banner","-loglevel","error","-probesize","32","-analyzeduration","0","-f","rawvideo","-pixel_format","bgra","-video_size",&format!("{w}x{h}"),"-framerate",&fps.to_string(),"-i","pipe:0","-vf",&format!("{rotate}scale={width}:{height}:force_original_aspect_ratio=decrease:force_divisible_by=2,pad={width}:{height}:(ow-iw)/2:(oh-ih)/2,format=nv12")]);
            options(&mut c, &encoder, fps, bitrate);
            mpegts_output(&mut c);
            let mut proc = c.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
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
            bail!("screen encoder stopped")
        }
        proc.stdin.as_mut().unwrap().write_all(bytes)?;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn software_h264_is_bounded_and_uses_the_mf_software_flag() {
        assert!(software_profile(Codec::H264, 1920, 1080, 30));
        assert!(software_profile(Codec::H264, 320, 180, 30));
        assert!(!software_profile(Codec::H264, 1920, 1080, 60));
        assert!(!software_profile(Codec::H264, 3840, 2160, 30));
        assert!(!software_profile(Codec::Hevc, 1920, 1080, 30));
        let mut command = Command::new("ffmpeg");
        options(&mut command, SOFTWARE_H264, 30, 800_000);
        let flags: Vec<_> = command.get_args().map(|s| s.to_str().unwrap()).collect();
        assert!(flags.windows(2).any(|a| a == ["-c:v", "h264_mf"]));
        assert!(flags.windows(2).any(|a| a == ["-hw_encoding", "0"]));
        assert!(flags.windows(2).any(|a| a == ["-profile:v", "66"]));
    }

    #[test]
    fn only_h264_media_foundation_uses_numeric_baseline() {
        for (encoder, profile) in [
            ("h264_mf", Some("66")),
            (SOFTWARE_H264, Some("66")),
            ("h264_nvenc", Some("baseline")),
            ("h264_qsv", Some("baseline")),
            ("h264_amf", Some("baseline")),
            ("hevc_mf", None),
        ] {
            let mut command = Command::new("ffmpeg");
            options(&mut command, encoder, 30, 800_000);
            let args: Vec<_> = command
                .get_args()
                .map(|arg| arg.to_str().unwrap())
                .collect();
            let profile_arg = args
                .windows(2)
                .find(|pair| pair[0] == "-profile:v")
                .map(|pair| pair[1]);
            assert_eq!(profile_arg, profile, "{encoder}");
        }
    }

    #[test]
    fn codec_selection_is_exact_for_every_hardware_candidate() {
        let args = |xs: &[&str]| xs.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(Codec::from_args(&args(&[])).unwrap(), Codec::H264);
        for (name, codec) in [("h264", Codec::H264), ("hevc", Codec::Hevc)] {
            assert_eq!(Codec::from_args(&args(&["--codec", name])).unwrap(), codec);
            assert_eq!(
                candidates(0x8086, [0x10de, 0x8086, 0x1002], codec),
                ["qsv", "nvenc", "amf", "mf"].map(|a| format!("{name}_{a}"))
            );
            let mut command = Command::new("ffmpeg");
            options(&mut command, &format!("{name}_mf"), 90, 45_000_000);
            let flags: Vec<_> = command.get_args().map(|s| s.to_str().unwrap()).collect();
            assert!(flags.windows(2).any(|a| a == ["-hw_encoding", "1"]));
            assert_eq!(flags.contains(&"baseline"), codec == Codec::H264);
        }
        for xs in [
            vec!["--codec"],
            vec!["--codec", "vp9"],
            vec!["--codec", "hevc", "--codec", "h264"],
        ] {
            assert!(Codec::from_args(&args(&xs)).is_err());
        }
    }
}
