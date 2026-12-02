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
            rates_for(self.width, self.height).contains(&self.fps)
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
            "CAPABILITY_UNAVAILABLE: hardware encoder rejected the requested profile"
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
    pub settings: CaptureSettings,
    pub reply: oneshot::Sender<Result<()>>,
}

#[cfg(test)]
mod tests {
    use super::*;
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
        for (bps, valid) in [(120_000_000, true), (120_000_001, false), (99_999, false)] {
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
