//! T049 peers bind the catalog revision to both signed SDP descriptions. The
//! legacy invitation still fits its sixteen-format limit and fixes the codecs.
use anyhow::{bail, ensure, Context, Result};
use rd_media::desktop::{self, Profile};
use serde_json::{json, Value};

const CATALOG: &str = "a=x-kiteclef-display-catalog:1";

pub(super) fn announce(sdp: &str) -> String {
    sdp.replacen("\r\nm=", &format!("\r\n{CATALOG}\r\nm="), 1)
}
pub(super) fn announced(sdp: &str) -> bool {
    sdp.lines()
        .take_while(|l| !l.starts_with("m="))
        .any(|l| l == CATALOG)
}

pub(super) fn preset(name: &str, codec: &str) -> Result<Profile> {
    let (width, height, fps) = match name {
        "smooth" => (1920, 1080, 30),
        "hd" | "fhd" => (1920, 1080, 60),
        "qhd" => (2560, 1440, 60),
        "uhd" => (3840, 2160, 60),
        _ => {
            let (prefix, digits) = name
                .split_at_checked(3)
                .context("INVALID_MESSAGE: unknown preset")?;
            let (w, h) = match prefix {
                "fhd" => (1920, 1080),
                "qhd" => (2560, 1440),
                "uhd" => (3840, 2160),
                _ => bail!("INVALID_MESSAGE: unknown preset"),
            };
            let fps: u32 = digits
                .parse()
                .context("INVALID_MESSAGE: invalid refresh rate")?;
            ensure!(
                digits == fps.to_string() && desktop::rates_for(w, h).contains(&fps),
                "INVALID_MESSAGE: unsupported preset"
            );
            (w, h, fps)
        }
    };
    Ok(Profile {
        width,
        height,
        fps,
        codec: codec.into(),
        bitrate: if name == "smooth" {
            8_000_000
        } else {
            desktop::bitrate_for_rate(width, fps)
        },
    })
}

pub(super) fn request(p: &Value, codec: &str) -> Result<Profile> {
    let fields = p
        .as_object()
        .context("INVALID_MESSAGE: expected profile object")?;
    if let Some(name) = p.get("preset") {
        ensure!(
            fields.len() == 1,
            "INVALID_MESSAGE: choose a preset or explicit format"
        );
        return preset(
            name.as_str()
                .context("INVALID_MESSAGE: expected preset name")?,
            codec,
        );
    }
    ensure!(
        fields
            .keys()
            .all(|k| matches!(k.as_str(), "width" | "height" | "fps" | "codec" | "bitrate")),
        "INVALID_MESSAGE: unknown profile field"
    );
    let number = |k: &str| {
        p[k].as_u64()
            .and_then(|n| u32::try_from(n).ok())
            .context("INVALID_MESSAGE: invalid profile number")
    };
    let width = number("width")?;
    let height = number("height")?;
    let fps = number("fps")?;
    let bitrate = if fields.contains_key("bitrate") {
        number("bitrate")?
    } else {
        desktop::bitrate_for_rate(width, fps)
    };
    let codec = p
        .get("codec")
        .map(|v| v.as_str().context("INVALID_MESSAGE: invalid codec"))
        .transpose()?
        .unwrap_or(codec);
    let profile = Profile {
        width,
        height,
        fps,
        bitrate,
        codec: codec.into(),
    };
    profile.validate()?;
    Ok(profile)
}

pub(super) fn catalog(signed: &[Value], all: &[Value], extended: bool) -> Vec<Value> {
    if !extended {
        return signed.to_vec();
    }
    all.iter()
        .filter(|f| signed.iter().any(|s| s["codec"] == f["codec"]))
        .cloned()
        .collect()
}

pub(super) fn profiles(formats: &[Value], display: Option<&Value>) -> Vec<Value> {
    formats.iter().filter_map(|f| {
        let width = u32::try_from(f["width"].as_u64()?).ok()?;
        let height = f["height"].as_u64()?;
        let rate = u32::try_from(f["fps"].as_u64()?).ok()?;
        if let Some(d) = display {
            if d["width"].as_u64()? < u64::from(width) || d["height"].as_u64()? < height {
                return None;
            }
            if d["refresh_hz"].as_f64().is_some_and(|hz| hz > 0.0 && hz + 0.01 < f64::from(rate) * 1000.0 / 1001.0) {
                return None;
            }
        }
        Some(json!({"width":width,"height":height,"fps":rate,"codec":f["codec"],"bitrate":desktop::bitrate_for_rate(width,rate)}))
    }).collect()
}

/// The monitor can have an aspect ratio absent from the negotiated video catalog.
/// Use the largest fitting raster, then its highest compatible refresh rate.
pub(super) fn for_monitor(formats: &[Value], mode: crate::virtual_display::Mode) -> Result<Value> {
    profiles(
        formats,
        Some(&json!({"width":mode.width,"height":mode.height,"refresh_hz":mode.fps})),
    )
    .into_iter()
    .max_by_key(|p| {
        (
            p["width"].as_u64().unwrap() * p["height"].as_u64().unwrap(),
            p["fps"].as_u64().unwrap(),
        )
    })
    .context("CAPABILITY_UNAVAILABLE: no negotiated video format fits this display")
}

/// Adjust only bitrate. Manual selections establish a new ceiling. Retain the
/// current dimensions and refresh rate while the nominated pair sees queuing.
#[derive(Default)]
pub(super) struct AdaptiveBitrate {
    path: String,
    baseline: Option<f64>,
    ceiling: u32,
    congested: u8,
    clear: u8,
    last_attempt: Option<std::time::Instant>,
}
impl AdaptiveBitrate {
    pub(super) fn reset(&mut self, target: u32) {
        *self = Self {
            ceiling: target,
            ..Self::default()
        };
    }

    pub(super) fn sample(
        &mut self,
        path: &Value,
        profile: &Profile,
        now: std::time::Instant,
    ) -> Option<u32> {
        if profile.fps < 90 || self.ceiling == 0 {
            return None;
        }
        let kind = path["kind"].as_str()?;
        if kind != self.path {
            self.path = kind.to_owned();
            self.baseline = None;
            self.clear = 0;
            self.congested = 0;
        }
        let Some(rtt) = path["rtt_ms"].as_f64().filter(|r| r.is_finite() && *r > 0.) else {
            self.clear = 0;
            self.congested = 0;
            return None;
        };
        let base = self.baseline.map_or(rtt, |v| v.min(rtt));
        self.baseline = Some(base);
        let high = rtt > (base * 1.8).max(base + 25.);
        let healthy = rtt <= (base * 1.25).max(base + 10.);
        self.congested = if high {
            self.congested.saturating_add(1)
        } else {
            0
        };
        self.clear = if healthy {
            self.clear.saturating_add(1)
        } else {
            0
        };
        if self
            .last_attempt
            .is_some_and(|at| now.duration_since(at) < std::time::Duration::from_secs(10))
        {
            return None;
        }
        let floor = (self.ceiling / 4).max(100_000);
        let next = if self.congested >= 3 {
            (profile.bitrate / 4 * 3).max(floor)
        } else if self.clear >= 12 {
            (profile.bitrate + self.ceiling / 10).min(self.ceiling)
        } else {
            return None;
        };
        if next == profile.bitrate {
            return None;
        }
        self.last_attempt = Some(now);
        self.clear = 0;
        self.congested = 0;
        Some(next)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn presets_and_explicit_profiles_use_the_same_bounds() {
        for (name, w, h, r) in [
            ("smooth", 1920, 1080, 30),
            ("fhd240", 1920, 1080, 240),
            ("qhd240", 2560, 1440, 240),
            ("uhd144", 3840, 2160, 144),
        ] {
            let p = preset(name, "h264").unwrap();
            assert_eq!((p.width, p.height, p.fps), (w, h, r));
            assert!(p.validate().is_ok());
            let full = serde_json::to_value(&p).unwrap();
            assert_eq!(request(&full, "h264").unwrap(), p);
        }
        for invalid in ["uhd240", "qhd75", "hd59", "fhd060", "未指定", ""] {
            assert!(preset(invalid, "h264").is_err());
        }
        assert!(request(&json!({"preset":"hd","fps":144}), "h264").is_err());
    }
    #[test]
    fn bitrate_responds_to_persistent_rtt_and_recovers_below_the_requested_ceiling() {
        use std::time::{Duration, Instant};
        let mut p = preset("uhd144", "h264").unwrap();
        let mut a = AdaptiveBitrate::default();
        a.reset(p.bitrate);
        let start = Instant::now();
        let mut at = start;
        let mut tick = |rtt: Option<f64>, p: &Profile| {
            at += Duration::from_secs(1);
            a.sample(&json!({"kind":"p2p","rtt_ms":rtt}), p, at)
        };
        let peak = p.bitrate;
        assert_eq!(tick(Some(12.), &p), None);
        for rtt in [Some(80.), Some(90.), None, Some(90.), Some(90.)] {
            assert_eq!(tick(rtt, &p), None);
        }
        p.bitrate = tick(Some(90.), &p).unwrap();
        assert_eq!(p.bitrate, peak / 4 * 3);
        for _ in 0..11 {
            assert_eq!(tick(Some(13.), &p), None);
        }
        let recovered = tick(Some(13.), &p).unwrap();
        assert!(recovered > p.bitrate && recovered <= peak);
    }
    #[test]
    fn physical_modes_select_only_negotiated_video_formats() {
        use crate::virtual_display::Mode;
        let all = desktop::formats_for(false);
        for (width, height, fps, w, h, r) in [
            (1920, 1200, 144, 1920, 1080, 144),
            (3440, 1440, 144, 3440, 1440, 144),
            (3840, 2400, 90, 3840, 2160, 90),
        ] {
            let v = for_monitor(&all, Mode { width, height, fps }).unwrap();
            assert_eq!(
                (v["width"].as_u64(), v["height"].as_u64(), v["fps"].as_u64()),
                (Some(w), Some(h), Some(r))
            );
        }
        let signed = desktop::legacy_formats_for(false);
        let v = for_monitor(
            &signed,
            Mode {
                width: 3440,
                height: 1440,
                fps: 120,
            },
        )
        .unwrap();
        assert_eq!(
            (v["width"].as_u64(), v["fps"].as_u64()),
            (Some(2560), Some(60))
        );
    }
    #[test]
    fn only_mutually_supported_codecs_can_expand_the_legacy_offer() {
        let signed = desktop::legacy_formats_for(false);
        let all = desktop::formats_for(true);
        let session = "v=0\r\nm=video\r\n";
        assert!(announced(&announce(session)));
        assert!(!announced(
            "v=0\r\nm=video\r\na=x-kiteclef-display-catalog:1\r\n"
        ));
        assert_eq!(catalog(&signed, &all, false), signed);
        let full = catalog(&signed, &all, true);
        assert!(full.iter().all(|f| f["codec"] == "h264"));
        assert!(full.iter().any(|f| f["width"] == 3840 && f["fps"] == 144));
        let filtered = profiles(
            &full,
            Some(&json!({"width":2560,"height":1440,"refresh_hz":119.88})),
        );
        assert!(filtered.iter().any(|f| f["fps"] == 120));
        assert!(!filtered
            .iter()
            .any(|f| f["fps"] == 144 || f["width"] == 3840));
    }
}
