//! T049 peers bind the catalog revision to both signed SDP descriptions. The
//! legacy invitation still fits its sixteen-format limit and fixes the codecs.
use anyhow::{bail, ensure, Context, Result};
use rd_media::desktop::{self, Profile};
use serde_json::{json, Value};

const CATALOG: &str = "a=x-kiteclef-display-catalog:1";
const NATIVE: &str = "a=x-kiteclef-native-raster:1";
const RASTERS: &str = "a=x-kiteclef-native-formats:";
const VIEWER_MODES: &str = "a=x-kiteclef-viewer-modes:";

pub(super) fn viewer_modes(sdp: &str, displays: &Value) -> String {
    let mut modes = Vec::new();
    for d in displays["displays"].as_array().into_iter().flatten() {
        let (Some(w), Some(h)) = (
            d["width"].as_u64().and_then(|n| u32::try_from(n).ok()),
            d["height"].as_u64().and_then(|n| u32::try_from(n).ok()),
        ) else {
            continue;
        };
        let fps = d["refresh_hz"]
            .as_f64()
            .filter(|n| *n >= 24.0 && *n <= 241.0)
            .map_or(60, |n| n.round() as u32);
        if !desktop::native_raster(w, h) {
            continue;
        }
        let mode = format!("{w}x{h}@{}", fps.clamp(24, 240));
        if !modes.contains(&mode) && modes.len() < 8 {
            modes.push(mode);
        }
    }
    if modes.is_empty() {
        return sdp.to_owned();
    }
    sdp.replacen(
        "\r\nm=",
        &format!("\r\n{VIEWER_MODES}{}\r\nm=", modes.join(",")),
        1,
    )
}

pub(super) fn requested_viewer_modes(sdp: &str) -> Result<&str> {
    let Some(line) = session_lines(sdp).find_map(|l| l.strip_prefix(VIEWER_MODES)) else {
        return Ok("");
    };
    ensure!(
        line.len() <= 160 && line.split(',').count() <= 8,
        "invalid viewer display sizes"
    );
    for mode in line.split(',') {
        let (size, rate) = mode.split_once('@').context("invalid viewer refresh")?;
        let (w, h) = size.split_once('x').context("invalid viewer size")?;
        ensure!(
            desktop::native_raster(w.parse()?, h.parse()?)
                && (24..=240).contains(&rate.parse::<u32>()?),
            "unsupported viewer display dimensions"
        );
    }
    Ok(line)
}

fn session_lines(sdp: &str) -> impl Iterator<Item = &str> {
    sdp.lines().take_while(|l| !l.starts_with("m="))
}

pub(super) fn offer_native(sdp: &str) -> String {
    sdp.replacen("\r\nm=", &format!("\r\n{NATIVE}\r\nm="), 1)
}
pub(super) fn offered_native(sdp: &str) -> bool {
    session_lines(sdp).any(|l| l == NATIVE)
}
pub(super) fn has_native_answer(sdp: &str) -> bool {
    session_lines(sdp).any(|l| l.starts_with(RASTERS))
}

/// These exact rasters are in the signed Host answer, only if the Viewer
/// explicitly advertised support in its signed offer. Fixed v1 catalogs remain stable.
pub(super) fn answer_native(sdp: &str, codec: &str, probed: &Value) -> String {
    let Some(formats) = probed["formats"].as_array() else {
        return sdp.to_owned();
    };
    let rasters: Vec<_> = formats
        .iter()
        .filter_map(|f| {
            let w = u32::try_from(f["width"].as_u64()?).ok()?;
            let h = u32::try_from(f["height"].as_u64()?).ok()?;
            let r = u32::try_from(f["fps"].as_u64()?).ok()?;
            desktop::native_rate(w, h, r).then(|| format!("{w}x{h}@{r}"))
        })
        .take(64)
        .collect();
    if rasters.is_empty() {
        return sdp.to_owned();
    }
    sdp.replacen(
        "\r\nm=",
        &format!("\r\n{RASTERS}{codec} {}\r\nm=", rasters.join(",")),
        1,
    )
}

pub(super) fn append_native(
    offer: &str,
    answer: &str,
    available: &mut Vec<Value>,
) -> Result<Vec<Value>> {
    let mut verified = Vec::new();
    if !offered_native(offer) {
        return Ok(verified);
    }
    let mut lines = session_lines(answer).filter_map(|l| l.strip_prefix(RASTERS));
    let Some(line) = lines.next() else {
        return Ok(verified);
    };
    ensure!(
        lines.next().is_none() && line.len() <= 1024,
        "invalid signed native raster catalog"
    );
    let (codec, items) = line
        .split_once(' ')
        .context("missing native raster codec")?;
    ensure!(
        available.iter().any(|f| f["codec"] == codec),
        "unoffered native raster codec"
    );
    for (i, item) in items.split(',').enumerate() {
        let (size, rate) = item.split_once('@').context("missing native raster rate")?;
        let (width, height) = size.split_once('x').context("invalid native raster")?;
        let (w, h, fps) = (
            width.parse::<u32>()?,
            height.parse::<u32>()?,
            rate.parse::<u32>()?,
        );
        ensure!(
            i < 64 && desktop::native_rate(w, h, fps),
            "unsupported signed native raster"
        );
        let format = Profile {
            width: w,
            height: h,
            fps,
            codec: codec.into(),
            bitrate: desktop::bitrate_for_size(w, h, fps),
        }
        .format();
        if !available.contains(&format) {
            available.push(format.clone())
        }
        if !verified.contains(&format) {
            verified.push(format);
        }
    }
    Ok(verified)
}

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
        desktop::bitrate_for_size(width, height, fps)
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
            if !desktop::display_has_size(d,width,u32::try_from(height).ok()?) { return None; }
            if d["width"].as_u64()? < u64::from(width) || d["height"].as_u64()? < height {
                return None;
            }
            if d["refresh_hz"].as_f64().is_some_and(|hz| hz > 0.0 && hz + 0.01 < f64::from(rate) * 1000.0 / 1001.0) {
                return None;
            }
        }
        Some(json!({"width":width,"height":height,"fps":rate,"codec":f["codec"],"bitrate":desktop::bitrate_for_size(width,u32::try_from(height).ok()?,rate)}))
    }).collect()
}

/// Prefer a 1:1 capture of the selected screen. Larger desktops keep their
/// aspect ratio within the negotiated hardware budget.
pub(super) fn automatic(
    formats: &[Value],
    display: &Value,
    codec: &str,
    max_fps: u32,
) -> Option<Profile> {
    let candidates = profiles(formats, Some(display));
    let dw = display["width"].as_u64()?;
    let dh = display["height"].as_u64()?;
    candidates
        .iter()
        .filter_map(|v| request(v, codec).ok())
        .filter(|p| p.codec == codec && p.fps <= max_fps)
        .max_by_key(|p| {
            let (w, h) = (u64::from(p.width), u64::from(p.height));
            (
                (w, h) == (dw, dh),
                (w * dh).abs_diff(dw * h) * 200 <= dw * h,
                w * h,
                p.fps,
            )
        })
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
        if self.ceiling == 0 {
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
    fn only_authenticated_opt_in_extends_the_catalog_with_host_rasters() {
        let raw = "v=0\r\nm=video\r\n";
        let offer = offer_native(raw);
        let response = answer_native(
            raw,
            "h264",
            &json!({"formats":[
                {"width":3024,"height":1964,"fps":60},{"width":2268,"height":1472,"fps":60}
            ]}),
        );
        let base = desktop::formats_for(false);
        let mut old = base.clone();
        append_native(raw, &response, &mut old).unwrap();
        assert_eq!(base, old);
        let mut available = base.clone();
        append_native(&offer, &response, &mut available).unwrap();
        let screen = json!({"width":3024,"height":1964,"logical_width":1512,"logical_height":982,
            "refresh_hz":120,"capture_sizes":[{"width":3024,"height":1964},{"width":2268,"height":1472}]});
        let selected = automatic(&available, &screen, "h264", 60).unwrap();
        assert_eq!(
            (selected.width, selected.height, selected.fps),
            (3024, 1964, 60)
        );
        let other =
            json!({"width":3840,"height":2160,"capture_sizes":[{"width":1920,"height":1080}]});
        assert!(!profiles(&available, Some(&other))
            .iter()
            .any(|p| p["width"] == 3024));
        for invalid in [
            "h264 3025x1964@60",
            "h264 5120x2880@60",
            "hevc 3024x1964@60",
            "h264 3024x1964@255",
            "h264 1x2",
        ] {
            let sdp = format!("v=0\r\n{RASTERS}{invalid}\r\nm=video\r\n");
            assert!(append_native(&offer, &sdp, &mut base.clone()).is_err());
        }
        let media_only = format!("{raw}{RASTERS}h264 3024x1964@60\r\n");
        append_native(&offer, &media_only, &mut old).unwrap();
        assert_eq!(old, base);
    }
    #[test]
    fn viewer_offer_contains_only_bounded_pixel_sizes_and_refresh() {
        let sdp = viewer_modes(
            &offer_native("v=0\r\nm=video\r\n"),
            &json!({"displays":[
                {"display_id":"private-id","name":"Private Display","width":3024,"height":1964,"refresh_hz":119.88},
                {"width":5120,"height":2880,"refresh_hz":60},{"width":3024,"height":1964,"refresh_hz":120}
            ]}),
        );
        assert!(!sdp.contains("private-id") && !sdp.contains("Private Display"));
        assert_eq!(requested_viewer_modes(&sdp).unwrap(), "3024x1964@120");
        assert!(requested_viewer_modes(
            "v=0\r\na=x-kiteclef-viewer-modes:99999x1440@60\r\nm=video\r\n"
        )
        .is_err());
    }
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
