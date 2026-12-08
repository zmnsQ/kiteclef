use anyhow::{bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{path::PathBuf, time::Duration};
use tokio::{process::Command, sync::oneshot};

pub fn helper() -> Result<PathBuf> {
    if let Some(path) = std::env::var_os("RD_SCREEN_HELPER") {
        return Ok(path.into());
    }
    if cfg!(windows) {
        return Ok(std::env::current_exe()?.with_file_name("rd-platform.exe"));
    }
    bail!("CAPABILITY_UNAVAILABLE: screen helper unavailable")
}
pub async fn query(args: &[&str]) -> Result<Value> {
    let timeout = match args.first().copied() {
        Some("--probe") => 20,
        Some("--virtual-create" | "--virtual-remove") => 40,
        _ => 18,
    };
    let output = tokio::time::timeout(
        Duration::from_secs(timeout),
        Command::new(helper()?)
            .args(args)
            .kill_on_drop(true)
            .output(),
    )
    .await
    .context("platform query timed out")??;
    ensure!(
        output.status.success(),
        "CAPABILITY_UNAVAILABLE: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    Ok(serde_json::from_slice(&output.stdout)?)
}
#[path = "profiles.rs"]
mod profiles;
pub use profiles::{bitrate_for_rate, rates_for, MAX_BITRATE, MODES};

/// Bounds shared by the hardware capture path and both authenticated RTC peers.
/// A rotated display can be taller than 2160; pixel count bounds decoder memory.
pub fn native_raster(width: u32, height: u32) -> bool {
    bounded_raster(width, height, 4096, 3840 * 2160)
}

fn bounded_raster(w: u32, h: u32, side: u32, area: u64) -> bool {
    (180..=side).contains(&w)
        && (180..=side).contains(&h)
        && w % 2 == 0
        && h % 2 == 0
        && u64::from(w) * u64::from(h) <= area
}

pub fn native_rate(width: u32, height: u32, fps: u32) -> bool {
    native_raster(width, height)
        && (24..=240).contains(&fps)
        && u64::from(width) * u64::from(height) * u64::from(fps) <= 3840 * 2160 * 144
}

/// Extra native HEVC sizes require an explicit decoder capability in the signed offer.
pub fn retina_rate(w: u32, h: u32, fps: u32, codec: &str) -> bool {
    codec == "hevc"
        && !native_raster(w, h)
        && bounded_raster(w, h, 5120, 5120 * 2880)
        && (24..=60).contains(&fps)
}

pub fn bitrate_for_size(width: u32, height: u32, fps: u32) -> u32 {
    if MODES.contains(&(width, height)) {
        return bitrate_for_rate(width, fps);
    }
    if !native_raster(width, height) && !retina_rate(width, height, fps, "hevc") {
        return 0;
    }
    // Preserve text detail at a comparable pixel budget to the existing 4K preset.
    ((u64::from(width) * u64::from(height) * 45_000_000 / (3840 * 2160)) * u64::from(fps.max(60))
        / 60)
        .clamp(100_000, u64::from(MAX_BITRATE)) as u32
}

/// System-enumerated capture modes for macOS. Older helpers and other
/// platforms can still expose the original resizeable desktop presets.
pub fn display_has_size(d: &Value, width: u32, height: u32) -> bool {
    if (width, height) == (320, 180) || (d["width"] == width && d["height"] == height) {
        return true;
    }
    match d["capture_sizes"].as_array() {
        Some(sizes) => sizes
            .iter()
            .any(|s| s["width"] == width && s["height"] == height),
        None => MODES.contains(&(width, height)),
    }
}

const LEGACY_MODES: [(u32, u32); 4] = [(320, 180), (1920, 1080), (2560, 1440), (3840, 2160)];
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Profile {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub bitrate: u32,
    pub codec: String,
}
impl Default for Profile {
    fn default() -> Self {
        Self {
            width: 1920,
            height: 1080,
            fps: 60,
            bitrate: 18_000_000,
            codec: "h264".into(),
        }
    }
}
impl Profile {
    pub fn validate(&self) -> Result<()> {
        ensure!(
            (rates_for(self.width, self.height).contains(&self.fps)
                || native_rate(self.width, self.height, self.fps)
                || retina_rate(self.width, self.height, self.fps, &self.codec))
                && matches!(self.codec.as_str(), "h264" | "hevc")
                && (100_000..=MAX_BITRATE).contains(&self.bitrate),
            "CAPABILITY_UNAVAILABLE: unsupported RTC profile"
        );
        Ok(())
    }
    pub fn format(&self) -> Value {
        desktop_format(self.width, self.height, self.fps, &self.codec)
    }
}
pub fn formats() -> Vec<Value> {
    formats_for(false)
}
pub fn bitrate_for(width: u32) -> u32 {
    bitrate_for_rate(width, 60)
}

/// The original invitation catalog fits the v1 signed request's 16-format limit.
pub fn legacy_formats_for(hevc: bool) -> Vec<Value> {
    let mut formats = Vec::new();
    for &codec in codecs(hevc) {
        for (width, height) in LEGACY_MODES {
            for fps in [60, 30] {
                formats.push(desktop_format(width, height, fps, codec));
            }
        }
    }
    formats
}

pub fn formats_for(hevc: bool) -> Vec<Value> {
    let mut formats = legacy_formats_for(hevc);
    for &codec in codecs(hevc) {
        for (width, height) in MODES {
            for &fps in rates_for(width, height) {
                if !LEGACY_MODES.contains(&(width, height)) || fps > 60 {
                    formats.push(desktop_format(width, height, fps, codec));
                }
            }
        }
    }
    formats
}

/// Only tuples for which the platform actually opened an encoder.
/// Hardware remains preferred; the bounded Windows H.264 software fallback
/// must have its own positive trial evidence, never an unknown/on-demand row.
pub fn probed_formats(probe: &Value) -> Vec<Value> {
    let mut out = Vec::new();
    let rowsets = std::iter::once(&probe["formats"]).chain(
        probe["adapters"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|a| &a["formats"]),
    );
    for row in rowsets.filter_map(Value::as_array).flatten() {
        let fields = (
            row["codec"].as_str(),
            row["width"].as_u64(),
            row["height"].as_u64(),
            row["fps"].as_u64(),
        );
        let (Some(codec @ ("hevc" | "h264")), Some(w), Some(h), Some(f)) = fields else {
            continue;
        };
        let (Ok(w), Ok(h), Ok(f)) = (u32::try_from(w), u32::try_from(h), u32::try_from(f)) else {
            continue;
        };
        let software = row["software"] == true
            && row["probe_status"] == "tested"
            && codec == "h264"
            && f == 30
            && matches!((w, h), (320, 180) | (1920, 1080));
        if (row["hardware"] == true || software) && native_rate(w, h, f) {
            let format = desktop_format(w, h, f, codec);
            if !out.contains(&format) {
                out.push(format);
            }
        }
    }
    out.sort_by_key(|f| f["codec"] != "hevc");
    out
}

fn codecs(hevc: bool) -> &'static [&'static str] {
    if hevc {
        &["h264", "hevc"]
    } else {
        &["h264"]
    }
}

fn desktop_format(width: u32, height: u32, fps: u32, codec: &str) -> Value {
    json!({"width":width,"height":height,"fps":fps,"codec":codec,"depth":8,"chroma":"420","hdr":false})
}
fn encoder_preflight_reason(probe: &Value) -> &'static str {
    if probe["screen"] == false {
        return "desktop capture could not open";
    }
    // Do not forward subprocess stderr, paths, or unrestricted helper strings.
    let report = &probe["encoder_probe"];
    let failure = report["software"]
        .as_str()
        .or_else(|| report["hardware"].as_str());
    match failure {
        Some("ffmpeg_unavailable") => "Windows video encoder executable was not found",
        Some("ffmpeg_launch_failed") => "Windows video encoder process could not start",
        Some("encoder_process_failed") => "Windows video encoder rejected the test encode",
        Some("encoder_process_timed_out" | "probe_budget_exhausted") => {
            "Windows video encoder did not finish its test in time"
        }
        _ => "screen encoder rejected the requested profile",
    }
}
#[derive(Clone, Default, Debug)]
pub struct CaptureSettings {
    pub display: Option<String>,
    pub profile: Profile,
}
impl CaptureSettings {
    pub async fn fit(&mut self) -> Result<()> {
        self.profile.validate()?;
        let all = query(&["--displays"]).await?;
        let id = self.choose_display(&all)?;
        let probe = query(&[
            "--preflight",
            "--display",
            &id,
            "--width",
            &self.profile.width.to_string(),
            "--height",
            &self.profile.height.to_string(),
            "--codec",
            &self.profile.codec,
            "--fps",
            &self.profile.fps.to_string(),
            "--bitrate",
            &self.profile.bitrate.to_string(),
        ])
        .await?;
        ensure!(
            probe["screen"] == true
                && probe["supported"] == true
                && (self.profile.codec == "h264" || probe["codec"] == self.profile.codec),
            "CAPABILITY_UNAVAILABLE: {}",
            encoder_preflight_reason(&probe)
        );
        self.display = Some(id);
        Ok(())
    }
    fn choose_display(&self, all: &Value) -> Result<String> {
        let d = all["displays"]
            .as_array()
            .context("missing displays")?
            .iter()
            .find(|v| match &self.display {
                Some(id) => v["display_id"] == id.as_str(),
                None => v["primary"] == true,
            })
            .context("CAPABILITY_UNAVAILABLE: display disconnected")?;
        ensure!(
            d["width"].as_u64().unwrap_or(0) >= self.profile.width as u64
                && d["height"].as_u64().unwrap_or(0) >= self.profile.height as u64,
            "CAPABILITY_UNAVAILABLE: profile exceeds display pixels"
        );
        ensure!(
            MODES.contains(&(self.profile.width, self.profile.height))
                || display_has_size(d, self.profile.width, self.profile.height),
            "CAPABILITY_UNAVAILABLE: selected display does not offer this raster"
        );
        if let Some(hz) = d["refresh_hz"].as_f64().filter(|n| *n > 0.0) {
            ensure!(
                hz + (f64::from(self.profile.fps) / 1000.).max(0.1) >= f64::from(self.profile.fps),
                "CAPABILITY_UNAVAILABLE: requested frame rate exceeds display refresh"
            );
        }
        Ok(d["display_id"]
            .as_str()
            .context("missing display id")?
            .to_owned())
    }
}
pub struct SwitchCapture {
    pub automatic: bool,
    pub settings: CaptureSettings,
    pub reply: oneshot::Sender<Result<()>>,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preflight_explains_missing_windows_dependency_without_printing_raw_data() {
        assert_eq!(
            encoder_preflight_reason(&json!({"screen":false})),
            "desktop capture could not open"
        );
        assert_eq!(
            encoder_preflight_reason(&json!({"screen":true,"encoder_probe":{
                "hardware":"encoder_process_failed","software":"ffmpeg_unavailable"
            }})),
            "Windows video encoder executable was not found"
        );
        assert_eq!(
            encoder_preflight_reason(&json!({"screen":true,"encoder_probe":{
                "hardware":"encoder_process_failed","software":null
            }})),
            "Windows video encoder rejected the test encode"
        );
        for evidence in [
            json!({}),
            json!({"encoder_probe":{"hardware":"untrusted path"}}),
        ] {
            assert_eq!(
                encoder_preflight_reason(&evidence),
                "screen encoder rejected the requested profile"
            );
        }
    }
    #[test]
    fn only_report_encoders_the_hardware_probe_demonstrated() {
        let row = |codec: &str, hw: Value| json!({"width":1920,"height":1080,"fps":60,"codec":codec,"hardware":hw});
        let good = row("hevc", json!(true));
        let probe = json!({"formats":[row("h264",json!(true)),good],
            "adapters":[{"formats":[good,row("av1",json!(true)),row("vp9",json!(true)),row("hevc",Value::Null)]}]});
        let formats = probed_formats(&probe);
        assert_eq!(
            formats,
            [
                desktop_format(1920, 1080, 60, "hevc"),
                desktop_format(1920, 1080, 60, "h264")
            ]
        );
        assert!(probed_formats(
            &json!({"adapters":[{"formats":[row("hevc",json!(false)),row("h264", Value::Null)]}]})
        )
        .is_empty());
    }

    #[test]
    fn software_report_is_accepted_only_for_proven_low_rate_avc_modes() {
        let row = |codec, w, h, fps, state| {
            json!({"codec":codec,"width":w,"height":h,"fps":fps,
                "hardware":false,"software":true,"probe_status":state})
        };
        assert_eq!(
            probed_formats(&json!({"formats":[
                row("h264", 320, 180, 30, "tested"),
                row("h264", 1920, 1080, 60, "tested"),
                row("hevc", 1920, 1080, 30, "tested"),
                row("h264", 1920, 1080, 30, "on_demand")
            ]})),
            [desktop_format(320, 180, 30, "h264")]
        );
    }

    #[test]
    fn nonstandard_hidpi_modes_use_backing_pixels_and_a_desktop_bitrate() {
        let listed = json!({"displays":[{"display_id":"retina","primary":true,"logical_width":1512,
            "logical_height":982,"width":3024,"height":1964,"refresh_hz":120,
            "capture_sizes":[{"width":3024,"height":1964},{"width":2268,"height":1472}]}]});
        let mut c = CaptureSettings::default();
        c.profile.width = 3024;
        c.profile.height = 1964;
        c.profile.bitrate = bitrate_for_size(3024, 1964, 60);
        assert!(c.profile.bitrate > 30_000_000);
        assert!(c.profile.validate().is_ok() && c.choose_display(&listed).is_ok());
        c.profile.width = 2268;
        c.profile.height = 1472;
        assert!(c.choose_display(&listed).is_ok());
        c.profile.height = 1470;
        assert!(c.choose_display(&listed).is_err());
        assert!(native_rate(3456, 2234, 120) && native_rate(1964, 3024, 60));
        for (w, h, fps) in [
            (3023, 1964, 60),
            (5120, 2880, 60),
            (3840, 2160, 240),
            (1920, 1080, 0),
        ] {
            assert!(!native_rate(w, h, fps));
        }
    }
    #[test]
    fn explicit_surface_never_falls_back_to_another_monitor() {
        let listed = json!({"displays":[{"display_id":"laptop","width":1920,"height":1080,"refresh_hz":59.94,"primary":true},{"display_id":"tv","width":3840,"height":2160,"refresh_hz":30.0}]});
        let mut config = CaptureSettings::default();
        assert_eq!(config.choose_display(&listed).unwrap(), "laptop");
        config.display = Some("tv".into());
        assert!(config.choose_display(&listed).is_err());
        config.display = Some("removed".into());
        assert!(config.choose_display(&listed).is_err());
        config.display = None;
        config.profile.width = 3840;
        config.profile.height = 2160;
        assert!(config.choose_display(&listed).is_err());
    }
    #[test]
    fn fractional_display_clock_accepts_its_nominal_rate() {
        let mut config = CaptureSettings::default();
        for fps in [60, 90, 120, 144, 240] {
            config.profile.fps = fps;
            let display = |hz| json!({"displays":[{"display_id":"panel","width":2560,"height":1440,"refresh_hz":hz,"primary":true}]});
            assert!(config
                .choose_display(&display(f64::from(fps) / 1.001))
                .is_ok());
            assert!(config
                .choose_display(&display(f64::from(fps) - 1.))
                .is_err());
        }
    }
    #[test]
    fn rtc_profiles_match_negotiable_formats() {
        for (hevc, count) in [(false, 28), (true, 56)] {
            let all = formats_for(hevc);
            let legacy = legacy_formats_for(hevc);
            assert_eq!(legacy.len(), if hevc { 16 } else { 8 });
            assert!(all.starts_with(&legacy));
            assert_eq!(all.len(), count);
            assert_eq!(all[0], super::super::format());
            for (i, wire) in all.iter().enumerate() {
                let profile = Profile {
                    width: wire["width"].as_u64().unwrap() as u32,
                    height: wire["height"].as_u64().unwrap() as u32,
                    fps: wire["fps"].as_u64().unwrap() as u32,
                    codec: wire["codec"].as_str().unwrap().to_owned(),
                    ..Profile::default()
                };
                profile.validate().unwrap();
                assert_eq!(profile.format(), *wire);
                assert!(!all[..i].contains(wire));
            }
        }
        assert_eq!(rates_for(320, 180), &[60, 30]);
        assert!(rates_for(1920, 1080).contains(&240));
        assert!(!rates_for(3840, 2160).contains(&240));
        assert_eq!(rates_for(3440, 1440), &[60, 120, 144]);
        assert!(rates_for(3440, 1600).is_empty());
        assert_eq!(
            [1920, 2560, 3840].map(bitrate_for),
            [18_000_000, 28_000_000, 45_000_000]
        );
        assert_eq!(bitrate_for_rate(2560, 240), 112_000_000);
        assert_eq!(bitrate_for_rate(3840, u32::MAX), MAX_BITRATE);
        for (bps, valid) in [(150_000_000, true), (150_000_001, false), (99_999, false)] {
            assert_eq!(
                Profile {
                    bitrate: bps,
                    ..Default::default()
                }
                .validate()
                .is_ok(),
                valid
            );
        }
        assert!(Profile {
            codec: "av1".into(),
            ..Default::default()
        }
        .validate()
        .is_err());
    }
}
