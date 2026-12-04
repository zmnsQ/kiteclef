//! T049 peers bind the catalog revision to both signed SDP descriptions. The
//! legacy invitation still fits its sixteen-format limit and fixes the codecs.
use anyhow::{bail, ensure, Context, Result};
use rd_media::desktop::{self, Profile};
use serde_json::{json, Value};

const CATALOG: &str = "a=x-kiteclef-display-catalog:1";
const NATIVE: &str = "a=x-kiteclef-native-raster:1";
const RETINA_HEVC: &str = "a=x-kiteclef-hevc-5k:1";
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

pub(super) fn offered_retina(sdp: &str) -> bool {
    session_lines(sdp).any(|l| l == RETINA_HEVC)
}

pub(super) fn offer_native(sdp: &str, retina: bool) -> String {
    let capability = if retina {
        format!("{NATIVE}\r\n{RETINA_HEVC}")
    } else {
        NATIVE.into()
    };
    sdp.replacen("\r\nm=", &format!("\r\n{capability}\r\nm="), 1)
}
pub(super) fn offered_native(sdp: &str) -> bool {
    session_lines(sdp).any(|l| l == NATIVE)
}
/// These exact rasters are in the signed Host answer, only if the Viewer
/// explicitly advertised support in its signed offer. Fixed v1 catalogs remain stable.
pub(super) fn answer_native(sdp: &str, codec: &str, probed: &Value, retina: bool) -> String {
    let Some(formats) = probed["formats"].as_array() else {
        return sdp.to_owned();
    };
    let rasters: Vec<_> = formats
        .iter()
        .filter_map(|f| {
            let w = u32::try_from(f["width"].as_u64()?).ok()?;
            let h = u32::try_from(f["height"].as_u64()?).ok()?;
            let r = u32::try_from(f["fps"].as_u64()?).ok()?;
            (desktop::native_rate(w, h, r) || (retina && desktop::retina_rate(w, h, r, codec)))
                .then(|| format!("{w}x{h}@{r}"))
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
            i < 64
                && (desktop::native_rate(w, h, fps)
                    || (offered_retina(offer) && desktop::retina_rate(w, h, fps, codec))),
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
                // When a Retina backing surface exceeds the negotiated decoder limit,
                // preserve the current macOS layout before trying an intermediate 4K size.
                display["logical_width"].as_u64() == Some(w)
                    && display["logical_height"].as_u64() == Some(h),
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

/// Track the user-selected ceiling independently from the encoder target.
/// Sustained receiver loss at a low frame budget permits a negotiated raster change.
#[derive(Default)]
pub(super) struct AdaptiveBitrate {
    path: String,
    baseline: Option<f64>,
    ceiling: u32,
    congested: u8,
    clear: u8,
    last_attempt: Option<std::time::Instant>,
    last_resize: Option<std::time::Instant>,
    pressure_since: Option<std::time::Instant>,
    preferred: Option<Profile>,
    last_rr: Option<u64>,
    last_packets: Option<u64>,
    loss_run: u8,
    last_loss: Option<f64>,
    last_report_at: Option<std::time::Instant>,
    pub(super) hot: bool,
    pub(super) revision: u64,
    delivery_sample: Option<(std::time::Instant, u32, u64, u64)>,
    pub(super) delivered_bps: Option<u32>,
    offered_bps: Option<u32>,
}
impl AdaptiveBitrate {
    pub(super) fn reset(&mut self, target: u32) {
        *self = Self {
            ceiling: target,
            hot: self.hot,
            revision: self.revision.wrapping_add(1),
            ..Self::default()
        };
    }

    pub(super) fn start(&mut self, requested: u32, path: &Value) -> u32 {
        self.reset(requested);
        // The nominated path is known, but its throughput is not.
        let limit = match path["kind"].as_str() {
            Some("lan") => 8_000_000,
            Some("p2p") => 2_500_000,
            _ => 1_500_000,
        };
        requested.min(limit)
    }

    pub(super) fn ceiling(&self) -> u32 {
        self.ceiling
    }

    pub(super) fn requested(&self, actual: &Profile) -> Profile {
        let mut requested = self.preferred.clone().unwrap_or_else(|| actual.clone());
        if self.ceiling != 0 {
            requested.bitrate = self.ceiling;
        }
        requested
    }

    /// Degrade spatial detail only after the frame-rate limit is already at its
    /// minimum and multiple receiver reports still show loss. The desktop mode
    /// and user's preferred format stay unchanged. Negotiate the actual raster
    /// through the same signed catalog and media.select/confirm as a user switch.
    pub(super) fn raster(
        &mut self,
        current: &Profile,
        formats: &[Value],
        now: std::time::Instant,
    ) -> Option<Profile> {
        let severe = current.bitrate <= 600_000
            && self.last_loss.is_some_and(|v| v >= 0.025)
            && self
                .last_report_at
                .is_some_and(|t| now.duration_since(t).as_secs() < 6);
        if severe {
            self.pressure_since.get_or_insert(now);
        } else {
            self.pressure_since = None;
        }
        if self
            .last_resize
            .is_some_and(|at| now.duration_since(at).as_secs() < 30)
        {
            return None;
        }
        let next = if self
            .pressure_since
            .is_some_and(|at| now.duration_since(at).as_secs() >= 4)
            && self.preferred.is_none()
        {
            // Prefer the highest same-aspect negotiated format suitable for this
            // budget; legacy peers may only support the 320x180 fallback.
            let fit = formats
                .iter()
                .filter_map(|f| {
                    let w = f["width"].as_u64()?;
                    let h = f["height"].as_u64()?;
                    let fps = f["fps"].as_u64()?;
                    let area = w * h;
                    (f["codec"] == current.codec
                        && w < u64::from(current.width)
                        && h < u64::from(current.height)
                        && area <= 640 * 480
                        && fps <= u64::from(current.fps)
                        && fps <= 60
                        && (w * u64::from(current.height)).abs_diff(h * u64::from(current.width))
                            * 20
                            <= h * u64::from(current.width))
                    .then_some((area, fps, w as u32, h as u32))
                })
                .max()?;
            Profile {
                width: fit.2,
                height: fit.3,
                fps: fit.1 as u32,
                ..current.clone()
            }
        } else if let Some(preferred) = &self.preferred {
            // The recovering controller has to earn headroom before restoring
            // the requested raster. A single clear receiver report is not enough.
            if self.last_loss.is_none_or(|l| l >= 0.01)
                || current.bitrate < self.ceiling.min(2_500_000)
            {
                return None;
            }
            Profile {
                bitrate: current.bitrate,
                ..preferred.clone()
            }
        } else {
            return None;
        };
        self.last_resize = Some(now);
        Some(next)
    }
    pub(super) fn resized(&mut self, previous: Profile) {
        if self.preferred.is_some() {
            self.preferred = None;
        } else {
            self.preferred = Some(previous);
        }
        self.pressure_since = None;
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
            self.last_rr = None;
            self.last_packets = None;
            self.last_loss = None;
            self.last_report_at = None;
            self.loss_run = 0;
            self.delivery_sample = None;
            self.pressure_since = None;
            self.delivered_bps = None;
            self.offered_bps = None;
            self.clear = 0;
            self.congested = 0;
        }
        let rtt = path["rtt_ms"].as_f64().filter(|r| r.is_finite() && *r > 0.);
        let rr = path["video_rr_count"].as_u64();
        let loss = if rr.is_some() && rr != self.last_rr {
            self.last_rr = rr;
            path["video_fraction_lost"]
                .as_f64()
                .filter(|v| (0.0..=1.0).contains(v))
        } else {
            None
        };
        if let Some((loss, high, packets, bytes)) = loss.and_then(|l| {
            Some((
                l,
                u32::try_from(path["video_rr_highest_seq"].as_u64()?).ok()?,
                path["video_sent_packets"].as_u64()?,
                path["video_sent_bytes"].as_u64()?,
            ))
        }) {
            // Estimate delivered payload only on fresh receiver reports. Combining
            // ACKed sequence progression and observed average RTP payload excludes
            // traffic queued by the sender. The result is not link capacity.
            let rates = self.delivery_sample.and_then(|(at, seq, sent, octets)| {
                let dt = now.duration_since(at).as_secs_f64();
                let sent = packets.checked_sub(sent)?;
                let acked = high.wrapping_sub(seq);
                if !(0.2..=12.).contains(&dt) || sent == 0 || acked > 1_000_000 {
                    return None;
                }
                let offered = bytes.checked_sub(octets)? as f64 * 8. / dt;
                let delivered = f64::from(acked) / sent as f64 * (1. - loss) * offered;
                Some((delivered as u32, offered as u32))
            });
            (self.delivered_bps, self.offered_bps) = rates.unzip();
            self.delivery_sample = Some((now, high, packets, bytes));
        }
        let (queued, low_delay) = if let Some(rtt) = rtt {
            let base = self.baseline.map_or(rtt, |old| {
                if loss == Some(0.) && self.last_loss.is_some_and(|v| v < 0.01) && rtt < old * 3. {
                    old.min(rtt) * 0.95 + rtt * 0.05
                } else {
                    old.min(rtt)
                }
            });
            self.baseline = Some(base);
            (
                rtt > (base * 1.8).max(base + 25.),
                rtt <= (base * 1.25).max(base + 10.),
            )
        } else {
            (false, false)
        };
        if let Some(value) = loss {
            self.last_loss = Some(value);
            self.last_report_at = Some(now);
            self.loss_run = if value >= 0.025 {
                self.loss_run.saturating_add(1)
            } else {
                0
            };
        }
        let heavy_loss = loss.is_some_and(|v| v >= 0.08);
        let capacity = path["estimated_available_bps"]
            .as_f64()
            .filter(|v| v.is_finite() && *v > 0.)
            .map(|v| (v * 0.85) as u32);
        let constrained = capacity.is_some_and(|bps| bps < profile.bitrate);
        // A small raster may generate only a few tens of kbit/s even as its
        // permitted budget grows. If the receiver is getting those bytes with
        // no loss, jitter in ICE RTT alone cannot establish a video queue.
        let application_limited = self.last_loss == Some(0.)
            && self
                .last_report_at
                .is_some_and(|at| now.duration_since(at).as_secs() < 6)
            && self
                .offered_bps
                .zip(self.delivered_bps)
                .is_some_and(|(offered, delivered)| {
                    offered < profile.bitrate / 2 && offered > 0 && delivered >= offered / 2
                });
        let high =
            constrained || (queued && !application_limited) || loss.is_some_and(|v| v >= 0.025);
        // Probe after four clean delivery reports even when a successful rate
        // cut left the encoder below its target. A quiet/scarcely changing
        // desktop is not evidence that the link is full. Do not require a LAN
        // RTT for a healthy relay path, but do reject a sustained queue.
        // A clean, idle screen has not tested the path. Keep its budget until
        // fresh payload crosses it again instead of drifting to the ceiling.
        let traffic = path["video_sent_packets"].as_u64().is_none_or(|count| {
            self.last_packets
                .replace(count)
                .is_some_and(|prior| count > prior)
        });
        let healthy = traffic
            && self.last_loss.is_none_or(|v| v < 0.01)
            && (!high || (loss == Some(0.) && self.congested < 2))
            && (low_delay || loss.is_some());
        self.congested = if high {
            self.congested.saturating_add(1)
        } else {
            0
        };
        self.clear = if healthy {
            self.clear
                .saturating_add(if loss == Some(0.) { 2 } else { 1 })
        } else if loss.is_some_and(|v| v >= 0.025) || constrained {
            0
        } else {
            self.clear.saturating_sub(1)
        };
        let cooldown = if self.hot { 4 } else { 20 };
        if self
            .last_attempt
            .is_some_and(|at| now.duration_since(at) < std::time::Duration::from_secs(cooldown))
        {
            return None;
        }
        let floor = self.ceiling.min(120_000);
        let next = if heavy_loss {
            (profile.bitrate / 2).max(floor)
        } else if self.congested >= 3 || (loss.is_some() && self.loss_run >= 2) {
            (profile.bitrate / 4 * 3).max(floor)
        } else if self.clear >= 8 {
            (profile.bitrate + (profile.bitrate / 3).max(100_000)).min(self.ceiling)
        } else {
            return None;
        };
        let limit = if high {
            self.delivered_bps
                .filter(|v| *v > 0)
                .map(|v| v.saturating_mul(9) / 10)
        } else {
            None
        };
        let next = [capacity, limit]
            .into_iter()
            .flatten()
            .fold(next, |v, cap| v.min(cap.max(floor)));
        if next == profile.bitrate {
            return None;
        }
        self.last_attempt = Some(now);
        self.loss_run = 0;
        self.clear = 0;
        self.congested = 0;
        Some(next)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn retina_defaults_to_backing_surface_or_exact_logical_screen_on_older_decoders() {
        let sdp = "v=0\r\nm=video\r\n";
        let probe = json!({"formats":[{"width":5120,"height":2880,"fps":60},
            {"width":5120,"height":2880,"fps":120},{"width":2560,"height":1440,"fps":60}]});
        let screen = json!({"width":5120,"height":2880,"logical_width":2560,"logical_height":1440,
            "capture_sizes":[{"width":3840,"height":2160},{"width":2560,"height":1440}],"refresh_hz":60});
        for retina in [false, true] {
            let offer = offer_native(sdp, retina);
            let answer = answer_native(sdp, "hevc", &probe, offered_retina(&offer));
            let mut formats = desktop::formats_for(true);
            append_native(&offer, &answer, &mut formats).unwrap();
            let p = automatic(&formats, &screen, "hevc", 60).unwrap();
            assert_eq!(
                (p.width, p.height),
                if retina { (5120, 2880) } else { (2560, 1440) }
            );
            assert!(!answer.contains("5120x2880@120"));
        }
        let answer = answer_native(sdp, "hevc", &probe, true);
        assert!(append_native(
            &offer_native(sdp, false),
            &answer,
            &mut desktop::formats_for(true)
        )
        .is_err());
        assert!(!answer_native(sdp, "h264", &probe, true).contains("5120x2880"));
    }

    #[test]
    fn only_authenticated_opt_in_extends_the_catalog_with_host_rasters() {
        let raw = "v=0\r\nm=video\r\n";
        let offer = offer_native(raw, false);
        let response = answer_native(
            raw,
            "h264",
            &json!({"formats":[
                {"width":3024,"height":1964,"fps":60},{"width":2268,"height":1472,"fps":60}
            ]}),
            false,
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
            &offer_native("v=0\r\nm=video\r\n", false),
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
        a.hot = true;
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
        for _ in 0..7 {
            assert_eq!(tick(Some(13.), &p), None);
        }
        let recovered = (0..8).find_map(|_| tick(Some(13.), &p)).unwrap();
        assert!(recovered > p.bitrate && recovered <= peak);
    }
    #[test]
    fn receiver_reports_cut_rate_without_rtt_or_new_capture_and_stale_reports_do_not_repeat() {
        use std::time::{Duration, Instant};
        let mut p = preset("uhd", "hevc").unwrap();
        let mut a = AdaptiveBitrate::default();
        let at = Instant::now();
        p.bitrate = a.start(p.bitrate, &json!({"kind":"relay"}));
        assert_eq!((a.ceiling(), p.bitrate), (45_000_000, 1_500_000));
        let first = json!({"kind":"relay","video_rr_count":1,"video_fraction_lost":0.0,
            "video_rr_highest_seq":100,"video_sent_packets":100,"video_sent_bytes":100000});
        assert_eq!(a.sample(&first, &p, at), None);
        let loss = json!({"kind":"relay","video_rr_count":2,"video_fraction_lost":0.25,
            "video_rr_highest_seq":200,"video_sent_packets":200,"video_sent_bytes":200000});
        p.bitrate = a.sample(&loss, &p, at + Duration::from_secs(1)).unwrap();
        assert_eq!(a.delivered_bps, Some(600_000));
        assert_eq!(p.bitrate, 540_000);
        assert_eq!(a.sample(&loss, &p, at + Duration::from_secs(30)), None);
        assert_eq!(p.format()["width"], 3840);
    }

    #[test]
    fn low_traffic_delivered_without_loss_can_restore_quality_despite_ice_rtt_jitter() {
        use std::time::{Duration, Instant};
        let mut a = AdaptiveBitrate::default();
        let mut p = Profile::default();
        a.reset(18_000_000);
        a.hot = true;
        p.bitrate = 120_000;
        let start = Instant::now();
        for i in 1..=60u64 {
            // 30 kbit/s of actual delivered video at a 120k or higher ceiling.
            let report = json!({"kind":"relay","rtt_ms":if i%10==1{40.}else{145.},
                "video_rr_count":i,"video_fraction_lost":0.,
                "video_rr_highest_seq":i*10,"video_sent_packets":i*10,"video_sent_bytes":i*3750});
            if let Some(target) = a.sample(&report, &p, start + Duration::from_secs(i)) {
                p.bitrate = target;
            }
        }
        assert!(p.bitrate >= 2_500_000);
    }

    #[test]
    fn idle_screen_with_clean_ice_does_not_probe_up_without_traffic() {
        use std::time::{Duration, Instant};
        let mut a = AdaptiveBitrate::default();
        let mut p = Profile::default();
        p.bitrate = a.start(p.bitrate, &json!({"kind":"relay"}));
        a.hot = true;
        let at = Instant::now();
        for i in 1..=30 {
            let report = json!({"kind":"relay","rtt_ms":38.,"video_sent_packets":30,
               "video_rr_count":i,"video_fraction_lost":0.});
            assert_eq!(a.sample(&report, &p, at + Duration::from_secs(i)), None);
        }
    }

    #[test]
    fn independently_reported_heavy_loss_can_leave_room_for_control_on_a_250k_path() {
        use std::time::{Duration, Instant};
        let mut a = AdaptiveBitrate::default();
        let mut p = Profile::default();
        p.bitrate = a.start(p.bitrate, &json!({"kind":"relay"}));
        a.hot = true;
        let at = Instant::now();
        for i in 1..=8 {
            let report = json!({"kind":"relay","video_rr_count":i,"video_fraction_lost":0.3});
            if let Some(rate) = a.sample(&report, &p, at + Duration::from_secs(i * 5)) {
                p.bitrate = rate;
            }
        }
        assert_eq!(p.bitrate, 120_000);
    }

    #[test]
    fn extreme_congestion_uses_only_signed_smaller_rasters_and_restores_after_headroom() {
        use std::time::{Duration, Instant};
        let now = Instant::now();
        let mut a = AdaptiveBitrate::default();
        let mut p = preset("uhd", "hevc").unwrap();
        a.reset(p.bitrate);
        p.bitrate = 350_000;
        let signed = desktop::legacy_formats_for(true);
        a.last_loss = Some(0.2);
        a.last_report_at = Some(now);
        assert!(a.raster(&p, &signed, now).is_none());
        assert!(a
            .raster(&p, &[p.format()], now + Duration::from_secs(5))
            .is_none());
        let mut small = a.raster(&p, &signed, now + Duration::from_secs(5)).unwrap();
        assert!(signed.contains(&small.format()));
        assert_eq!(
            (small.width, small.height, small.codec.as_str()),
            (320, 180, "hevc")
        );
        a.resized(p.clone());
        assert_eq!(a.requested(&small).format(), p.format());
        assert_eq!(a.requested(&small).bitrate, a.ceiling());
        a.last_loss = Some(0.);
        small.bitrate = 3_000_000;
        assert!(a
            .raster(&small, &signed, now + Duration::from_secs(20))
            .is_none());
        assert_eq!(
            a.raster(&small, &signed, now + Duration::from_secs(36))
                .unwrap()
                .format(),
            p.format()
        );
        a.reset(900_000);
        assert!(a.preferred.is_none());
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
