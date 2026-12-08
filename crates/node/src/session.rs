use super::*;
use crate::close_reason::Failure;
use crate::office::Office;
use rd_identity::{frame_hash, sdp_fingerprint_sha256};
use rd_media::{
    desktop::{self, Profile, SwitchCapture},
    format, Kind, Track,
};
use rd_rtc::{
    sdp_supports_high_video, sdp_video_codecs, RtcConfig, RtcEngine, VideoLevels, CTRL, FILE,
    MOTION,
};
use rd_session::{verify_three_way, GenerationGuard};
use std::{collections::VecDeque, time::Instant};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};
use tokio::task::JoinSet;

pub(super) struct Options {
    pub capture_owner: mpsc::Sender<()>,
    pub invite_hash: Arc<std::sync::OnceLock<String>>,
    pub handoff_offer: bool,
    pub handoff_nonce: Option<Uuid>,
    pub native_viewer: bool,
    pub capability: Option<Capability>,
    pub sid: Uuid,
    pub peer: Uuid,
    pub public: String,
    pub persistent_peer: bool,
    pub peer_platform: String,
    pub version: u32,
    pub login: Login,
    pub host: bool,
    pub os_input: bool,
    pub grant_id: Option<Uuid>,
    pub scopes: Vec<String>,
    pub background: std::sync::Arc<std::sync::atomic::AtomicBool>,
    pub source: String,
    pub remote_source: String,
    pub root: PathBuf,
    pub relay: bool,
    pub local: bool,
}
pub(super) struct Peer {
    opts: Options,
    inbox: mpsc::Receiver<Value>,
    backlog: VecDeque<Value>,
    guard: GenerationGuard,
    relay_request: Option<crate::relay::Request>,
}
fn check_data_only_sdp(sdp: &str) -> Result<()> {
    let mut media = sdp.lines().filter(|line| line.starts_with("m="));
    ensure!(
        media
            .next()
            .is_some_and(|m| m.starts_with("m=application "))
            && media.next().is_none(),
        "FORBIDDEN: dedicated tool requires SCTP-only SDP"
    );
    Ok(())
}
pub(super) fn invite_ttl(instance: &Value) -> i64 {
    // Older installations only accept a minute. Leave room for small clock
    // differences between the viewer, signaling service and approving host.
    instance["max_invite_ttl_seconds"]
        .as_i64()
        .filter(|seconds| (60..=300).contains(seconds))
        .unwrap_or(60)
        - 10
}

pub(super) fn peer_invite_ttl(instance_ttl: i64, platform: &str) -> i64 {
    match platform {
        "android" | "ios" => instance_ttl.min(50),
        _ => instance_ttl,
    }
}

fn expiry(seconds: i64) -> Result<String> {
    Ok(
        (OffsetDateTime::now_utc() + time::Duration::seconds(seconds))
            .replace_nanosecond(0)?
            .format(&Rfc3339)?,
    )
}
pub(super) fn until(p: &Value, max: i64) -> Result<i64> {
    let sec = OffsetDateTime::parse(val(p, "expires_at")?, &Rfc3339)?.unix_timestamp()
        - OffsetDateTime::now_utc().unix_timestamp();
    ensure!(sec <= max, "invalid authorization lifetime");
    if sec <= 0 {
        return Err(anyhow!("authorization expired").context(Failure::Expired));
    }
    Ok(sec)
}

pub(super) async fn probe(p: &Value, host: bool, source: &str, guest: bool) -> Result<Value> {
    let formats = if !host {
        desktop::formats_for(rd_media::native_hevc())
    } else if source == "synthetic" {
        vec![format()]
    } else {
        desktop::probed_formats(&desktop::query(&["--probe"]).await.unwrap_or_default())
    };
    let available = !formats.is_empty();
    if guest {
        return Ok(
            json!({"engines":[{"mode":"builtin.rtc","available":available,"features":["video","audio","input"],"formats":formats}],"selected":available.then_some("builtin.rtc")}),
        );
    }
    let bridge = rd_session::engine::BridgeGameStreamEngine::inspect_local().await;
    Ok(
        json!({"engines":[{"mode":"builtin.rtc","features":["video","audio","input","clipboard","file"],"available":available,"formats":formats},{"mode":"bridge.gamestream","features":[],"available":false,"reason":"CAPABILITY_UNAVAILABLE","formats":[]}],"gamestream_port_open":bridge.port_open,"gamestream_serverinfo":bridge.serverinfo,"authenticated_overlay":false,"selected":if !available || (p["preferred"]=="bridge.gamestream" && p["allow_fallback"]!=true) {Value::Null}else{json!("builtin.rtc")}}),
    )
}
async fn initial_capture(
    formats: &[Value],
    preferred: Option<&str>,
) -> Result<desktop::CaptureSettings> {
    let preflight = desktop::query(&["--permissions", "--encoder-inventory"])
        .await
        .unwrap_or_default();
    if preflight["screen"] == false {
        return Err(anyhow!("screen capture permission denied by host OS")
            .context(Failure::ScreenPermission));
    }
    let encoders = preflight["encoder_candidates"].as_array();
    let mut last = anyhow!("no mutually supported screen format").context(Failure::Format);
    for profile in capture_candidates(formats, preferred) {
        if encoders.is_some_and(|codecs| !codecs.iter().any(|c| c == &profile.codec)) {
            continue;
        }
        let mut settings = desktop::CaptureSettings {
            display: None,
            profile,
        };
        match settings.fit().await {
            Ok(()) => return Ok(settings),
            Err(e) => last = e.context(Failure::Capture),
        }
    }
    Err(last)
}
fn capture_candidates(formats: &[Value], preferred: Option<&str>) -> Vec<Profile> {
    let mut result = Vec::new();
    // Keep the hardware codec through a failed size/rate probe, before falling back to AVC.
    for codec in ["hevc", "h264"] {
        let requested = preferred
            .and_then(|name| crate::profiles::preset(name, codec).ok())
            .unwrap_or_else(|| Profile {
                codec: codec.to_owned(),
                ..Default::default()
            });
        let baseline = [(1920, 1080), (2560, 1440), (3840, 2160), (320, 180)]
            .into_iter()
            .flat_map(|(width, height)| {
                [60, 30].map(|fps| Profile {
                    width,
                    height,
                    fps,
                    codec: codec.into(),
                    bitrate: desktop::bitrate_for_size(width, height, fps),
                })
            });
        for p in std::iter::once(requested).chain(baseline) {
            if formats.contains(&p.format())
                && !result.iter().any(|q: &Profile| q.format() == p.format())
            {
                result.push(p);
            }
        }
    }
    let selected = preferred.and_then(|name| crate::profiles::preset(name, "h264").ok());
    result.sort_by_key(|p| {
        let raster_differs = selected
            .as_ref()
            .is_some_and(|r| (p.width, p.height) != (r.width, r.height));
        let rate_differs = selected
            .as_ref()
            .is_some_and(|r| !raster_differs && p.fps != r.fps);
        (
            (p.width, p.height) == (320, 180),
            raster_differs,
            rate_differs,
            p.codec != "hevc",
        )
    });
    result
}
struct EngineLifetime(Uuid);
impl Drop for EngineLifetime {
    fn drop(&mut self) {
        for (typ, payload) in [
            ("stop", json!({"reason":"session ended"})),
            ("stopped", json!({})),
        ] {
            event(
                "engine",
                json!({"v":1,"sid":self.0,"generation":1,"type":typ,"payload":payload}),
            );
        }
    }
}
impl Peer {
    pub(super) fn new(
        opts: Options,
        inbox: mpsc::Receiver<Value>,
        relay_request: crate::relay::Request,
    ) -> Self {
        let guard = GenerationGuard::new(opts.sid);
        Self {
            opts,
            inbox,
            backlog: VecDeque::new(),
            guard,
            relay_request: Some(relay_request),
        }
    }
    fn engine(&self, t: &str, p: Value) {
        event(
            "engine",
            json!({"v":1,"sid":self.opts.sid,"generation":1,"type":t,"payload":p}),
        )
    }
    async fn send(&self, t: &str, mut p: Value) -> Result<Value> {
        let o = &self.opts;
        if t == "session.invite" {
            if let Some(grant) = o.grant_id {
                p["grant_id"] = json!(grant);
            }
            if o.handoff_offer {
                p["desktop_handoff"] = json!(true);
                if let Some(nonce) = o.handoff_nonce {
                    p["handoff_nonce"] = json!(nonce);
                }
            }
        }
        let mut f = json!({"v":1,"id":Uuid::new_v4(),"sid":o.sid,"generation":1,"from":o.login.id,"to":o.peer,"key_version":o.login.key_version,"type":t,"payload":p});
        o.login.key.sign_frame(&mut f)?;
        #[cfg(feature = "interop-tests")]
        if fault("tamper") && t == "rtc.offer" {
            f["payload"]["sdp"] = json!(format!("{}a=x:modified\r\n", val(&f["payload"], "sdp")?));
        }
        if t == "session.invite" {
            let _ = o.invite_hash.set(frame_hash(&f)?);
        }
        o.login.wire.send(f.clone()).await?;
        Ok(f)
    }
    async fn read(&mut self) -> Result<Value> {
        let f = self.inbox.recv().await.context("signal closed")?;
        if f["from"] == "server" {
            ensure!(f["type"] == "error", "unexpected server message");
            let error = anyhow!("control rejected signal: {}", f["payload"]["code"]);
            return Err(if f["payload"]["code"] == "EXPIRED" {
                error.context(Failure::Expired)
            } else {
                error
            });
        }
        ensure!(
            id(&f, "from")? == self.opts.peer
                && id(&f, "to")? == self.opts.login.id
                && f["key_version"] == self.opts.version,
            "wrong signaling identity"
        );
        verify_frame(&f, &self.opts.public)?;
        self.guard.accept(&f)?;
        ensure!(
            f["type"] != "session.close" && f["type"] != "session.reject",
            "peer closed or declined"
        );
        Ok(f)
    }
    async fn expect(&mut self, t: &str) -> Result<Value> {
        if let Some(i) = self.backlog.iter().position(|f| f["type"] == t) {
            return Ok(self.backlog.remove(i).unwrap());
        }
        loop {
            let f = self.read().await?;
            if f["type"] == t {
                return Ok(f);
            }
            ensure!(self.backlog.len() < 72, "signal backlog");
            self.backlog.push_back(f);
        }
    }
    pub(super) async fn run(
        mut self,
        invite: Option<Value>,
        commands: mpsc::Receiver<Request>,
    ) -> Result<()> {
        let _lifetime = self
            .opts
            .capability
            .is_none()
            .then(|| EngineLifetime(self.opts.sid));
        if self.opts.capability.is_none() {
            self.engine(
                "probe",
                json!({"modes":["builtin.rtc","bridge.gamestream"]}),
            );
            self.engine(
            "capabilities",
            json!({"engines":probe(&Value::Null,self.opts.host,&self.opts.source,self.opts.login.guest).await?["engines"]}),
        );
        }
        let started = Instant::now();
        let mut connected = None;
        let mut phase = Failure::Transport;
        let result = async {
            let (pc, session, video, audio, deadline) = tokio::time::timeout(
                Duration::from_secs(6 * 60),
                self.negotiate(invite, &mut phase),
            )
            .await
            .map_err(|e| {
                anyhow::Error::new(e)
                    .context("negotiation deadline")
                    .context(phase)
            })??;
            connected = Some(pc.clone());
            tokio::select! {
                _ = pc.wait_ended() => bail!("peer transport closed"),
                outcome = tokio::time::timeout_at(
                    deadline.into(), self.live(pc.clone(), session, video, audio, commands, started),
                ) => outcome.context(Failure::Expired)?,
            }
        }
        .await;
        if let Err(ref error) = result {
            let cause = Failure::classify(error);
            self.engine(
                "failed",
                json!({"code":"UNAVAILABLE","reason":cause.code()}),
            );
            let _ = self
                .send("session.close", json!({"reason":cause.wire()}))
                .await;
        }

        if let Some(pc) = connected {
            result.and(pc.close().await)
        } else {
            result
        }
    }
    async fn negotiate(
        &mut self,
        invite: Option<Value>,
        phase: &mut Failure,
    ) -> Result<(
        Arc<RtcEngine>,
        Office,
        Option<Track>,
        Option<Track>,
        Instant,
    )> {
        let scopes = self.opts.scopes.clone();
        let hevc = if self.opts.host {
            cfg!(any(windows, target_os = "macos")) && self.opts.source == "screen"
        } else {
            self.opts.native_viewer && rd_media::native_hevc()
        };
        let tool = self.opts.capability;
        let supported = if tool.is_some() {
            vec![]
        } else if !self.opts.host && matches!(self.opts.peer_platform.as_str(), "android" | "ios") {
            // The released mobile screen source produces up to eight distinct
            // frames/s. Offer its native capture format instead of inflating a
            // phone projection into a 4K desktop encoder canvas.
            vec![
                Profile {
                    width: 1280,
                    height: 720,
                    fps: 8,
                    ..Profile::default()
                }
                .format(),
                Profile {
                    fps: 30,
                    ..Profile::default()
                }
                .format(),
            ]
        } else {
            desktop::legacy_formats_for(hevc)
        };
        let inv = if let Some(f) = invite {
            self.guard.accept(&f)?;
            until(&f["payload"], 5 * 60)?;
            f
        } else {
            self.send("session.invite",json!({"mode":"builtin.rtc","formats":supported,"scopes":scopes,"expires_at":expiry(self.opts.login.invite_ttl_seconds)?})).await?
        };
        let b = &inv["payload"];
        ensure!(
            b["mode"] == "builtin.rtc",
            "CAPABILITY_UNAVAILABLE: unsupported engine"
        );
        let signed_formats = b["formats"].as_array().context("missing formats")?;
        ensure!(
            signed_formats.is_empty() == tool.is_some(),
            "signed session format mismatch"
        );
        let mut baseline: Vec<_> = supported
            .into_iter()
            .filter(|f| signed_formats.contains(f))
            .collect();
        let offered: Vec<String> = serde_json::from_value(b["scopes"].clone())?;
        let ih = frame_hash(&inv)?;
        let accept = if self.opts.host {
            ensure!(
                scopes.iter().all(|s| offered.contains(s)),
                "approval exceeds invitation"
            );
            self.send("session.accept",json!({"invite_hash":ih,"mode":"builtin.rtc","granted":scopes,"expires_at":expiry(3590)?})).await?
        } else {
            // The signaling service prunes expired invitations without notifying
            // the viewer. Bound this wait to the lifetime the viewer signed.
            let remaining = Duration::from_secs(until(b, 5 * 60)? as u64);
            tokio::time::timeout(remaining, self.expect("session.accept"))
                .await
                .context(Failure::Expired)??
        };
        let b = &accept["payload"];
        let deadline = Instant::now() + Duration::from_secs(until(b, 3600)? as u64);
        ensure!(
            b["invite_hash"] == ih && b["mode"] == "builtin.rtc",
            "accept transcript mismatch"
        );
        let grants: Vec<String> = serde_json::from_value(b["granted"].clone())?;
        ensure!(
            Capability::from_scopes(&grants)? == tool && grants.iter().all(|s| scopes.contains(s)),
            "invalid grants"
        );
        if tool.is_none() && baseline.is_empty() {
            return Err(
                anyhow!("no shared video format in signed invitation").context(Failure::Format)
            );
        }
        let has_audio = grants.iter().any(|s| s == "audio");
        let mut cfg = if self.opts.local {
            RtcConfig::local()
        } else {
            RtcConfig::default()
        };
        cfg.relay_only = self.opts.relay;
        if !cfg.relay_only {
            cfg.ice_servers.extend(self.opts.login.stun.iter().cloned());
        }
        let credentials = if self.opts.relay || !self.opts.local {
            self.relay_request
                .take()
                .context("TURN request already sent")?
                .configure(
                    &mut cfg,
                    &self.opts.login.wire,
                    self.opts.login.id,
                    self.opts.sid,
                )
                .await?
        } else {
            None
        };
        let ah = frame_hash(&accept)?;
        let offer = if self.opts.host {
            let f = self.expect("rtc.offer").await?;
            ensure!(
                f["payload"]["accept_hash"] == ah,
                "offer transcript mismatch"
            );
            Some(f)
        } else {
            None
        };
        if let Some(frame) = &offer {
            if tool.is_none() {
                let codecs = sdp_video_codecs(check_sdp(frame)?);
                baseline.retain(|f| f["codec"].as_str().is_some_and(|c| codecs.contains(&c)));
                ensure!(
                    !baseline.is_empty(),
                    "CAPABILITY_UNAVAILABLE: signed invitation and video SDP have no common codec"
                );
            }
        }
        *phase = Failure::Capture;
        let mut preferred_name = None;
        let mut capture = if tool.is_none() && self.opts.host && self.opts.source == "screen" {
            let config = if self.opts.login.guest {
                None
            } else {
                tokio::time::timeout(
                    Duration::from_millis(650),
                    self.opts.login.control.get_config(),
                )
                .await
                .ok()
                .and_then(Result::ok)
            };
            let preferred = config
                .as_ref()
                .and_then(|c| c.preferences.extra.get("desktop_settings"))
                .and_then(|p| p["quality"].as_str());
            preferred_name = preferred.map(str::to_owned);
            Some(initial_capture(&baseline, preferred).await?)
        } else {
            None
        };
        *phase = Failure::Ice;
        let host_hevc = capture.as_ref().is_some_and(|s| s.profile.codec == "hevc");
        let codecs = if self.opts.host {
            vec![host_hevc]
        } else if hevc {
            vec![true, false]
        } else {
            vec![false]
        };
        let levels = if let Some(f) = &offer {
            let sdp = check_sdp(f)?;
            if crate::profiles::announced(sdp) && sdp_supports_high_video(sdp, host_hevc) {
                VideoLevels::High
            } else {
                VideoLevels::Legacy
            }
        } else if tool.is_none() && self.opts.peer_platform == "android" {
            VideoLevels::MobileReceive
        } else {
            VideoLevels::OfferBoth
        };
        let pc = Arc::new(
            RtcEngine::with_video_levels(cfg, credentials, &codecs, self.opts.login.guest, levels)
                .await?,
        );
        if let Some(tool) = tool {
            pc.restrict_to_tool(crate::features::channels(tool.extension()));
        }
        let mut video = None;
        let mut audio = None;
        let (remote, answer_hash, local_sdp) = if let Some(offer) = offer {
            if tool.is_none() {
                video = Some(Track::attach_codec(&pc, Kind::Video, host_hevc).await?);
            }
            if has_audio {
                audio = Some(Track::attach(&pc, Kind::Audio).await?)
            }
            let s = check_sdp(&offer)?;
            if tool.is_some() {
                check_data_only_sdp(s)?;
            }
            let local = pc.trickle_sdp(Some(s)).await?.replacen(
                "\r\nm=",
                &format!("\r\na=x-rd-source:{}\r\nm=", self.opts.source),
                1,
            );
            let local = if matches!(levels, VideoLevels::High) {
                let catalog = crate::profiles::announce(&local);
                if cfg!(target_os = "macos")
                    && self.opts.source == "screen"
                    && crate::profiles::offered_native(s)
                {
                    let codec = if host_hevc { "hevc" } else { "h264" };
                    // Old helpers treat unrecognised commands as capture requests.
                    let capable = desktop::query(&["--displays"]).await.ok().is_some_and(|d| {
                        d["displays"]
                            .as_array()
                            .is_some_and(|ds| ds.iter().any(|d| d["capture_sizes"].is_array()))
                    });
                    let probed = if capable {
                        let viewer_modes = crate::profiles::requested_viewer_modes(s)?;
                        desktop::query(&[
                            "--native-formats",
                            "--codec",
                            codec,
                            "--viewer-modes",
                            viewer_modes,
                        ])
                        .await
                        .unwrap_or_default()
                    } else {
                        Value::Null
                    };
                    crate::profiles::answer_native(
                        &catalog,
                        codec,
                        &probed,
                        crate::profiles::offered_retina(s),
                    )
                } else {
                    catalog
                }
            } else {
                local
            };
            let answer=self.send("rtc.answer",json!({"offer_hash":frame_hash(&offer)?,"sdp":local,"fingerprint_sha256":sdp_fingerprint_sha256(&local)?})).await?;
            (offer, frame_hash(&answer)?, local)
        } else {
            if tool.is_none() {
                pc.receive_media(has_audio).await?;
            }
            let local = pc.trickle_sdp(None).await?;
            let local = if tool.is_none() {
                crate::profiles::offer_native(
                    &crate::profiles::announce(&local),
                    cfg!(all(target_os = "macos", target_arch = "aarch64")) && hevc,
                )
            } else {
                local
            };
            let local = if tool.is_none() && cfg!(any(windows, target_os = "macos")) {
                let displays = desktop::query(&["--displays"]).await.unwrap_or_default();
                crate::profiles::viewer_modes(&local, &displays)
            } else {
                local
            };
            #[cfg(feature = "interop-tests")]
            let local = if fault("fingerprint") {
                local
                    .lines()
                    .map(|l| {
                        if l.starts_with("a=fingerprint:sha-256 ") {
                            format!("a=fingerprint:sha-256 {}", ["00"; 32].join(":"))
                        } else {
                            l.into()
                        }
                    })
                    .collect::<Vec<_>>()
                    .join("\r\n")
                    + "\r\n"
            } else {
                local
            };
            let offer=self.send("rtc.offer",json!({"accept_hash":ah,"sdp":local,"fingerprint_sha256":sdp_fingerprint_sha256(&local)?})).await?;
            let _end = self.candidates(&pc, &local).await.context(Failure::Ice)?;
            let answer = self.expect("rtc.answer").await?;
            ensure!(
                answer["payload"]["offer_hash"] == frame_hash(&offer)?,
                "answer transcript mismatch"
            );
            #[cfg(feature = "interop-tests")]
            if fault("stale") {
                let mut restart = offer.clone();
                restart["id"] = json!(Uuid::new_v4());
                restart["generation"] = json!(2);
                self.opts.login.key.sign_frame(&mut restart)?;
                self.opts.login.wire.send(restart).await?;
                self.opts.login.wire.send(_end).await?;
                self.expect("unreachable").await?;
            }
            let answer_sdp = check_sdp(&answer)?;
            if tool.is_some() {
                check_data_only_sdp(answer_sdp)?;
            }
            self.opts.remote_source = answer_sdp
                .lines()
                .find_map(|s| s.strip_prefix("a=x-rd-source:"))
                .unwrap_or("screen")
                .into();
            ensure!(
                matches!(self.opts.remote_source.as_str(), "synthetic" | "screen"),
                "unknown signed source"
            );
            pc.accept_answer(answer_sdp).await?;
            let hash = frame_hash(&answer)?;
            (answer, hash, local)
        };
        if self.opts.host {
            self.candidates(&pc, &local_sdp)
                .await
                .context(Failure::Ice)?;
        }
        let rem = check_sdp(&remote)?;
        let extended = crate::profiles::announced(rem)
            && crate::profiles::announced(&local_sdp)
            && [false, true].into_iter().any(|hevc| {
                sdp_supports_high_video(rem, hevc) && sdp_supports_high_video(&local_sdp, hevc)
            });
        let mut available =
            crate::profiles::catalog(&baseline, &desktop::formats_for(hevc), extended);
        if tool.is_none() {
            let negotiated = sdp_video_codecs(if self.opts.host { &local_sdp } else { rem });
            available.retain(|f| f["codec"].as_str().is_some_and(|c| negotiated.contains(&c)));
        }
        let verified_mirror_formats = if extended {
            let (offer, answer) = if self.opts.host {
                (rem, local_sdp.as_str())
            } else {
                (local_sdp.as_str(), rem)
            };
            crate::profiles::append_native(offer, answer, &mut available)?
        } else {
            Vec::new()
        };
        let (mid, uf) = ice_fields(rem)?;
        loop {
            let f = if let Some(f) = self.backlog.pop_front() {
                f
            } else {
                self.read().await?
            };
            ensure!(
                f["payload"]["mid"] == mid && f["payload"]["ufrag"] == uf,
                "ICE binding mismatch"
            );
            if f["type"] == "ice.end" {
                break;
            }
            ensure!(f["type"] == "ice.candidate", "unexpected ICE message");
            pc.add_ice_candidate(val(&f["payload"], "candidate")?, mid)
                .await
                .context(Failure::Ice)?;
        }
        pc.wait_connected()
            .await
            .context("ICE/DTLS connection was not authenticated")
            .context(Failure::Ice)?;
        *phase = Failure::Transport;
        let proof = verify_three_way(
            val(&remote["payload"], "fingerprint_sha256")?,
            rem,
            &pc.remote_certificates().await.context(Failure::Ice)?,
        )
        .context(Failure::Ice)?;
        event(
            "dtls.verified",
            json!({"sid":self.opts.sid,"signed":proof.signed_fingerprint,"sdp":proof.sdp_fingerprint,"der":proof.certificate_fingerprint}),
        );
        let labels: &[&str] = if tool.is_some() {
            &[CTRL]
        } else {
            &[CTRL, MOTION, FILE]
        };
        for label in labels {
            pc.wait_channel_open(label).await?;
        }
        let mut office = Office::new(
            self.opts.sid,
            self.opts.host,
            self.opts.root.clone(),
            grants,
        );
        let live_permissions = tool.is_none();
        #[cfg(feature = "interop-tests")]
        let live_permissions = live_permissions && !fault("legacy-permissions");
        let mut extensions = rd_session::extensions::advertised(&office.scopes);
        if self.opts.host || self.opts.peer_platform != "android" || !office.allowed("view") {
            extensions.retain(|label| *label != rd_rtc::PROJECTION);
        }
        if let Some(tool) = tool {
            extensions.retain(|name| *name == tool.extension());
        }
        if self.opts.login.guest {
            extensions.retain(|label| *label == "media.telemetry");
        }
        if !cfg!(any(windows, target_os = "macos")) {
            extensions.retain(|label| *label != "rd.seamless.v1");
        }
        let mut local_ready = json!({
            "answer_hash": answer_hash,
            "profile_requests": tool.is_none() && self.opts.host && self.opts.source == "screen",
            "live_permissions": live_permissions,
            "extensions": extensions,
        });
        // Android/iOS 0.2.3 validate the ready payload with a strict schema.
        // Only advertise these desktop capabilities to compatible peers.
        if !matches!(self.opts.peer_platform.as_str(), "android" | "ios") {
            local_ready["input_degradation"] = json!(live_permissions);
            local_ready["gamepad_hotplug"] =
                json!(self.opts.persistent_peer && tool.is_none() && office.allowed("input"));
        }
        office
            .send(&pc, "session.ready", local_ready.clone())
            .await?;
        let ready = office.read(&pc, "session.ready").await?;
        office.extensions = rd_session::extensions::negotiate(
            &answer_hash,
            &office.scopes,
            &local_ready,
            &ready["payload"],
        )?;
        // Only enroll the key after the peer's Ed25519 transcript, actual DTLS
        // certificate and authenticated ready message agree, before media/input.
        self.opts
            .login
            .pairings
            .remember_verified(self.opts.peer, &self.opts.public)?;
        if let Some(tool) = tool {
            ensure!(
                office.extensions == [tool.extension()],
                "CAPABILITY_UNAVAILABLE: peer did not confirm tool extension"
            );
            let device = self.opts.login.control.get_device(self.opts.peer).await?;
            ensure!(
                !device.revoked
                    && device.public_key == self.opts.public
                    && device.key_version == self.opts.version
                    && device.account_id == self.opts.login.account,
                "peer revoked or rotated"
            );
            pc.confirm_ready_channels(self.opts.host, &office.extensions)
                .await?;
            let path = pc.path().await?;
            ensure!(
                !self.opts.relay || path["badge"] == "RELAY",
                "relay-only policy failed"
            );
            event(
                "session.ready",
                json!({"sid":self.opts.sid,"generation":1,"role":if self.opts.host {"host"} else {"viewer"},"capability":tool,"peer_id":self.opts.peer,"scopes":office.scopes,"extensions":office.extensions,"path":path}),
            );
            return Ok((pc, office, None, None, deadline));
        }
        office.feature_grants.pad_reports =
            local_ready["gamepad_hotplug"] == true && ready["payload"]["gamepad_hotplug"] == true;
        office.remote_profiles = ready["payload"]["profile_requests"] == true;
        office.live_permissions = live_permissions && ready["payload"]["live_permissions"] == true;

        office.formats = available;
        office.display.extended = extended;
        office.display.verified_mirror_formats = verified_mirror_formats;
        if self.opts.host && self.opts.source == "screen" {
            let modern = !office.display.verified_mirror_formats.is_empty();
            office.display.max_bitrate = Some(if modern {
                desktop::MAX_BITRATE
            } else {
                120_000_000
            });
            if !self.opts.login.guest {
                office.display.platform = if cfg!(windows) {
                    Some("windows")
                } else if cfg!(target_os = "macos") && modern {
                    match desktop::helper() {
                        Ok(path)
                            if crate::virtual_display::mac_list(&path, None)
                                .await
                                .is_ok_and(|p| p["configurable"] == true) =>
                        {
                            Some("macos")
                        }
                        _ => None,
                    }
                } else {
                    None
                };
            }
        }
        if extended {
            if let Some(current) = capture.as_mut() {
                let codec = &current.profile.codec;
                let preferred = if let Some(name) = &preferred_name {
                    crate::profiles::preset(name, codec).ok()
                } else {
                    Self::current_display(current)
                        .await
                        .and_then(|d| crate::profiles::automatic(&office.formats, &d, codec, 60))
                };
                if let Some(profile) = preferred {
                    if profile != current.profile && office.formats.contains(&profile.format()) {
                        let mut requested = desktop::CaptureSettings {
                            display: current.display.clone(),
                            profile,
                        };
                        if requested.fit().await.is_ok() {
                            *current = requested;
                        }
                    }
                }
            }
        }
        let mut legacy_input_notice = false;
        let initial_format;
        if self.opts.host {
            if tool.is_none() && self.opts.os_input && office.allowed("input") {
                let arg = if std::env::var_os("RD_DIAGNOSTIC_OWNER_PID").is_some() {
                    "--input-diagnostic"
                } else {
                    "--input"
                };
                let start = async {
                    rd_input::native::NativeLease::start(&desktop::helper()?, &[arg]).await
                };
                match tokio::time::timeout(Duration::from_secs(4), start).await {
                    Ok(Ok(lease)) => office.injection = Some(lease),
                    _ => {
                        let change = office.degrade_input()?;
                        if office.live_permissions {
                            if ready["payload"]["input_degradation"] == true {
                                office.send(&pc, "session.permissions", change).await?;
                            } else {
                                legacy_input_notice = true;
                            }
                        }
                    }
                }
            }
            if self.opts.source == "screen" {
                office.capture = capture.context("missing capture preflight")?;
                initial_format = office.capture.profile.format();
            } else {
                initial_format = format();
            }
            if !office.formats.contains(&initial_format) {
                return Err(anyhow!("no mutually supported video format").context(Failure::Format));
            }
            let select = office
                .send(&pc, "media.select", json!({"format":initial_format}))
                .await?;
            let confirmed = office.read(&pc, "media.confirm").await?;
            ensure!(
                confirmed["payload"]["select_id"] == select.to_string(),
                "media.confirm mismatch"
            );
        } else {
            let select = office.read(&pc, "media.select").await?;
            initial_format = select["payload"]["format"].clone();
            if !office.formats.contains(&initial_format) {
                return Err(anyhow!("unoffered media format").context(Failure::Format));
            }
            office
                .send(&pc, "media.confirm", json!({"select_id":select["id"]}))
                .await?;
        }
        office
            .formats
            .retain(|f| f["codec"] == initial_format["codec"]);
        if extended {
            if self.opts.host {
                Self::refresh_profiles(&mut office, self.opts.source == "screen").await;
                office
                    .send(&pc, "display.capabilities", office.display.snapshot())
                    .await?;
            } else {
                let caps = office.read(&pc, "display.capabilities").await?;
                office.accept_display(&caps["payload"])?;
            }
        } else {
            office.display.profiles = ["smooth", "hd", "qhd", "uhd"]
                .iter()
                .filter_map(|name| {
                    let p =
                        crate::profiles::preset(name, initial_format["codec"].as_str()?).ok()?;
                    office.formats.contains(&p.format()).then(|| json!(p))
                })
                .collect();
        }
        // Older peers expect the startup messages in strict order and accept only
        // the three boolean fields. Queue their snapshot after display capabilities.
        if legacy_input_notice {
            office
                .send(&pc, "session.permissions", office.permission_flags())
                .await?;
        }
        let d = self.opts.login.control.get_device(self.opts.peer).await?;
        ensure!(
            !d.revoked && d.public_key == self.opts.public && d.key_version == self.opts.version,
            "peer revoked or rotated"
        );
        pc.confirm_ready_channels(self.opts.host, &office.extensions)
            .await?;
        self.engine("start",json!({"mode":"builtin.rtc","role":if self.opts.host{"host"}else{"viewer"},"scopes":office.effective_scopes(),"format":initial_format,"transcript_hash":answer_hash}));
        self.engine("ready",json!({"input_owner":if office.allowed("input"){"builtin"}else{"none"},"actual_format":initial_format}));
        let path = pc.path().await?;
        ensure!(
            !self.opts.relay || path["badge"] == "RELAY",
            "relay-only policy failed"
        );
        if self.opts.host && self.opts.source == "screen" {
            event(
                "capture.changed",
                json!({"sid":self.opts.sid,"generation":1,"settings":{"display_id":office.capture.display,"profile":office.capture.profile}}),
            );
        }
        let mut ready = office.display_snapshot();
        let fields = json!({"role":if self.opts.host{"host"}else{"viewer"},"scopes":office.effective_scopes(),
            "permissions":office.permission_snapshot(),"extensions":office.extensions,"path":path,
            "input_target":office.injection.as_ref().and_then(|i|i.input_target.as_ref()),
            "source":if self.opts.host{&self.opts.source}else{&self.opts.remote_source},
            "capture":if self.opts.host&&self.opts.source=="screen"{json!({"display_id":office.capture.display,"profile":office.capture.profile})}else{Value::Null}});
        if let Value::Object(fields) = fields {
            ready
                .as_object_mut()
                .expect("display snapshot object")
                .extend(fields);
        }
        event("session.ready", ready);
        Ok((pc, office, video, audio, deadline))
    }
    async fn candidates(&self, pc: &RtcEngine, sdp: &str) -> Result<Value> {
        let (mid, uf) = ice_fields(sdp)?;
        while let Some(c) = pc.next_candidate().await? {
            self.send("ice.candidate", json!({"mid":mid,"ufrag":uf,"candidate":c}))
                .await?;
        }
        self.send("ice.end", json!({"mid":mid,"ufrag":uf})).await
    }
    async fn current_display(capture: &desktop::CaptureSettings) -> Option<Value> {
        desktop::query(&["--displays"]).await.ok().and_then(|d| {
            d["displays"]
                .as_array()?
                .iter()
                .find(|d| d["display_id"].as_str() == capture.display.as_deref())
                .cloned()
        })
    }
    async fn refresh_profiles(office: &mut Office, screen: bool) {
        let display = if screen {
            Self::current_display(&office.capture).await
        } else {
            None
        };
        office.display.native_display_size = display.as_ref().and_then(|d| {
            Some(
                json!({"width":d["width"].as_u64()?,"height":d["height"].as_u64()?,
                        "scale":d["scale"].as_f64().filter(|v| *v>0.0),"capture_sizes":d["capture_sizes"]}),
            )
        });
        office.display.profiles = if screen && display.is_none() {
            Vec::new()
        } else if screen {
            crate::profiles::profiles(&office.formats, display.as_ref())
        } else {
            crate::profiles::profiles(&[format()], None)
        };
    }
    async fn configure_capture(
        &self,
        office: &mut Office,
        pc: &RtcEngine,
        switch: &mpsc::Sender<SwitchCapture>,
        method: &str,
        p: &Value,
    ) -> Result<Value> {
        ensure!(self.opts.host, "FORBIDDEN: local Host only");
        ensure!(
            self.opts.source == "screen",
            "CAPABILITY_UNAVAILABLE: screen source required"
        );
        ensure!(
            office.can_switch(),
            "CONFLICT: finish pending switch or disable privacy"
        );
        let mut next = office.capture.clone();
        if method == "display.select" && !office.display.manual_bitrate {
            next.profile = office.bitrate.requested(&next.profile);
        }
        if let Some(id) = p.get("display_id") {
            next.display = Some(id.as_str().context("invalid display_id")?.to_owned());
        }
        if method == "display.select" {
            ensure!(p.get("display_id").is_some(), "missing display_id");
            if next.display != office.capture.display {
                let screen = Self::current_display(&next)
                    .await
                    .context("CAPABILITY_UNAVAILABLE: display disconnected")?;
                let was_native = office
                    .display
                    .native_display_size
                    .as_ref()
                    .is_some_and(|d| {
                        d["width"] == next.profile.width && d["height"] == next.profile.height
                    });
                let fitting = crate::profiles::profiles(&office.formats, Some(&screen));
                let fits = fitting.iter().any(|p| {
                    p["width"] == next.profile.width
                        && p["height"] == next.profile.height
                        && p["fps"] == next.profile.fps
                });
                if was_native || !fits {
                    next.profile = crate::profiles::automatic(
                        &office.formats,
                        &screen,
                        &next.profile.codec,
                        next.profile.fps,
                    )
                    .context(
                        "CAPABILITY_UNAVAILABLE: no negotiated raster fits the selected display",
                    )?;
                }
            }
        } else {
            let mut fields = p.clone();
            if let Some(o) = fields.as_object_mut() {
                o.remove("display_id");
            }
            next.profile = crate::profiles::request(&fields, &next.profile.codec)?;
        }
        if method == "display.select" && office.display.manual_bitrate {
            next.profile.bitrate = office.capture.profile.bitrate;
        }
        let fmt = next.profile.format();
        ensure!(
            office.formats.contains(&fmt),
            "CAPABILITY_UNAVAILABLE: format outside signed invitation"
        );
        ensure!(
            next.profile.bitrate <= office.display.max_bitrate.unwrap_or(120_000_000),
            "CAPABILITY_UNAVAILABLE: bitrate exceeds session capability"
        );
        if matches!(method, "media.profile.set" | "mirror.select")
            && !office.display.verified_mirror_formats.is_empty()
        {
            let d = Self::current_display(&next)
                .await
                .context("selected display unavailable")?;
            ensure!(
                desktop::display_has_size(&d, next.profile.width, next.profile.height),
                "CAPABILITY_UNAVAILABLE: create an authorized mirror for this resolution first"
            );
        }
        let ceiling = next.profile.bitrate;
        let automatic = match method {
            "media.profile.set" => p.get("bitrate").is_none(),
            _ => !office.display.manual_bitrate,
        };
        if automatic {
            next.profile.bitrate = next.profile.bitrate.min(office.capture.profile.bitrate);
        }
        if method != "adaptive.raster" {
            next.fit().await?;
        } else {
            next.profile.validate()?;
        }
        let previous = office.capture.profile.format();
        if fmt != previous {
            office.confirm_format(pc, fmt).await?;
        }
        let (reply, done) = oneshot::channel();
        switch
            .send(SwitchCapture {
                settings: next.clone(),
                automatic,
                reply,
            })
            .await
            .context("capture pipeline closed")?;
        let response = if method == "adaptive.raster" {
            let mut done = done;
            loop {
                tokio::select! {
                    result=&mut done => break result,
                    raw=pc.recv_text(CTRL,Duration::from_secs(3600)) => office.control(pc,&raw?,CTRL).await?,
                    raw=pc.recv_text(MOTION,Duration::from_secs(3600)) => office.motion(&raw?).await?,
                }
            }
        } else {
            done.await
        };
        if let Err(e) = response.context("capture pipeline stopped")? {
            if next.profile.format() != previous {
                office.confirm_format(pc, previous).await?;
            }
            return Err(e);
        }
        let changed_display = office.capture.display != next.display;
        if method == "adaptive.raster" {
            office.bitrate.resized(office.capture.profile.clone());
        } else {
            office.bitrate.reset(ceiling);
        }
        office.capture = next;
        office.display.restore = None;
        if method == "media.profile.set" {
            office.display.manual_bitrate = p.get("bitrate").is_some();
        }
        if changed_display {
            Self::refresh_profiles(office, true).await;
            office.publish_display(pc).await?;
        }
        let result = json!({"display_id":office.capture.display,"profile":office.capture.profile,
            "bitrate_mode":if office.display.manual_bitrate{"manual"}else{"auto"}});
        event(
            "capture.changed",
            json!({"sid":self.opts.sid,"generation":1,"settings":result}),
        );
        Ok(result)
    }
    async fn release_display(
        &self,
        office: &mut Office,
        pc: &RtcEngine,
        switch: &mpsc::Sender<SwitchCapture>,
    ) -> Result<Value> {
        let lease = office.display.lease.take().context("no leased display")?;
        let id = lease.id.clone();
        let previous = lease
            .previous
            .clone()
            .filter(|_| office.capture.display.as_deref() == Some(&id));
        lease.release().await?;
        let mut result = json!({"display_id":id,"state":"removed","selected":false});
        if let Some(previous) = previous {
            office.display.manual_bitrate = office.display.previous_manual;
            let mut settings = json!(previous.profile);
            settings["display_id"] = json!(previous.display);
            if let Err(err) = self
                .configure_capture(office, pc, switch, "display.restore", &settings)
                .await
            {
                result["selection_error"] = json!(err.to_string());
                office.display.restore = Some((settings, Instant::now()));
                Self::refresh_profiles(office, true).await;
                office.publish_display(pc).await?;
            }
        }
        Ok(result)
    }
    async fn virtual_display(
        &self,
        office: &mut Office,
        pc: &RtcEngine,
        switch: &mpsc::Sender<SwitchCapture>,
        method: &str,
        p: &Value,
        remote: bool,
    ) -> Result<Value> {
        use crate::virtual_display::{self, Mode};
        if self.opts.host
            && !remote
            && method == "virtual_display.list"
            && office.display.platform.is_none()
        {
            return crate::platform_inventory(method).await;
        }
        ensure!(
            self.opts.host && office.display.platform.is_some(),
            "CAPABILITY_UNAVAILABLE: authenticated screen Host with a working display provider required"
        );
        if method == "virtual_display.allow" {
            ensure!(!remote, "FORBIDDEN: local Host only");
            let enabled = p["enabled"]
                .as_bool()
                .context("INVALID_MESSAGE: expected enabled")?;
            ensure!(
                !enabled || (office.display.extended && office.allowed("input")),
                "FORBIDDEN: input grant required"
            );
            office.display.authorized = enabled;
            office.publish_display(pc).await?;
            if !enabled
                && office
                    .display
                    .lease
                    .as_ref()
                    .is_some_and(|l| l.viewer_created)
            {
                self.release_display(office, pc, switch).await?;
            }
            return Ok(office.display_snapshot());
        }
        if method == "virtual_display.list" {
            let mut list = if office.display.platform == Some("macos") {
                let requested = if p.get("width").is_some() {
                    Some(Mode::read(p)?)
                } else {
                    None
                };
                virtual_display::mac_list(&desktop::helper()?, requested).await?
            } else {
                desktop::query(&["--virtual-list"]).await?
            };
            list["leased_display_id"] = json!(office.display.lease.as_ref().map(|l| &l.id));
            return Ok(list);
        }
        ensure!(
            !remote
                || (office.display.extended
                    && office.display.authorized
                    && office.allowed("input")),
            "FORBIDDEN: remote display changes not authorized"
        );
        ensure!(
            office.can_switch(),
            "CONFLICT: finish pending switch or disable privacy"
        );
        let mode = Mode::read(p)?;
        let boolean = |key: &str, default: bool| {
            p.get(key).map_or(Ok(default), |v| {
                v.as_bool().context("INVALID_MESSAGE: expected a boolean")
            })
        };
        if method == "virtual_display.remove" {
            if let Some(lease) = office.display.lease.as_ref() {
                ensure!(
                    !remote || lease.viewer_created,
                    "FORBIDDEN: local Host owns this display"
                );
                ensure!(
                    p.get("display_id")
                        .map_or(!remote, |id| id.as_str() == Some(&lease.id)),
                    "FORBIDDEN: expected this session's leased display ID"
                );
                return self.release_display(office, pc, switch).await;
            }
            ensure!(
                !remote && p.get("display_id").is_none(),
                "FORBIDDEN: no matching temporary display in this session"
            );
            ensure!(
                office.display.platform == Some("windows"),
                "CAPABILITY_UNAVAILABLE: no leased Mac mirror"
            );
            return virtual_display::persistent(false, mode).await;
        }
        ensure!(
            method == "virtual_display.create",
            "unsupported VDD operation"
        );
        let temporary = boolean("auto_remove_on_disconnect", true)?;
        let select = boolean("select", false)?;
        let mac = office.display.platform == Some("macos");
        if mac {
            ensure!(boolean("mirror",false)? && temporary && select,
                "CAPABILITY_UNAVAILABLE: Mac mirrors require an explicitly selected temporary display");
            ensure!(
                office.allowed("input") && (!remote || office.display.authorized),
                "FORBIDDEN: local mirror approval and input required"
            );
        } else {
            ensure!(
                !boolean("mirror", false)?,
                "CAPABILITY_UNAVAILABLE: this host does not offer Mac mirrors"
            );
        }
        ensure!(
            temporary || !remote,
            "FORBIDDEN: persistent create requires local Host"
        );
        let profile = if mac {
            let mut fields = json!({"width":mode.width,"height":mode.height,"fps":mode.fps});
            if let Some(rate) = p.get("bitrate") {
                fields["bitrate"] = rate.clone();
            }
            let exact = crate::profiles::request(&fields, &office.capture.profile.codec)?;
            ensure!(
                office
                    .display
                    .verified_mirror_formats
                    .contains(&exact.format())
                    && exact.bitrate <= office.display.max_bitrate.unwrap_or(120_000_000),
                "CAPABILITY_UNAVAILABLE: requested mirror encoding was not negotiated"
            );
            let supported = virtual_display::mac_list(&desktop::helper()?, Some(mode)).await?;
            ensure!(
                supported["configurable"] == true
                    && supported["supported_modes"]
                        .as_array()
                        .is_some_and(|modes| modes.iter().any(|m| m["width"] == mode.width
                            && m["height"] == mode.height
                            && m["fps"] == mode.fps)),
                "CAPABILITY_UNAVAILABLE: system mirror does not support this mode"
            );
            Some(json!(exact))
        } else {
            select
                .then(|| crate::profiles::for_monitor(&office.formats, mode))
                .transpose()?
        };
        if let Some(lease) = office.display.lease.as_ref() {
            ensure!(
                mac && (!remote || lease.viewer_created),
                "CONFLICT: session already holds a temporary display"
            );
            let restored = self.release_display(office, pc, switch).await?;
            ensure!(
                restored["selection_error"].is_null(),
                "CAPABILITY_UNAVAILABLE: physical display recovery pending"
            );
        }
        if !temporary {
            // Persistence is an explicit local action independent of the media switch.
            let mut result = virtual_display::persistent(true, mode).await?;
            result["auto_remove_on_disconnect"] = json!(false);
            result["selected"] = json!(false);
            if let Some(mut p) = profile {
                p["display_id"] = result["display_id"].clone();
                match self
                    .configure_capture(office, pc, switch, "media.profile.set", &p)
                    .await
                {
                    Ok(confirmed) => {
                        result["selected"] = json!(true);
                        result["profile"] = confirmed["profile"].clone();
                    }
                    Err(e) => result["selection_error"] = json!(e.to_string()),
                }
            }
            return Ok(result);
        }
        let mut previous = office.capture.clone();
        if !office.display.manual_bitrate {
            previous.profile = office.bitrate.requested(&previous.profile);
        }
        let (mut lease, mut result) = if mac {
            virtual_display::Lease::create_mirror(
                &desktop::helper()?,
                mode,
                previous.display.as_deref().unwrap_or(""),
            )
            .await?
        } else {
            virtual_display::Lease::create(&desktop::helper()?, mode).await?
        };
        lease.previous = Some(previous);
        lease.viewer_created = remote;
        office.display.previous_manual = office.display.manual_bitrate;
        if let Some(mut settings) = profile {
            settings["display_id"] = json!(lease.id);
            if mac && p.get("bitrate").is_none() {
                settings
                    .as_object_mut()
                    .expect("profile object")
                    .remove("bitrate");
            }
            let select_method = if mac {
                "media.profile.set"
            } else {
                "mirror.select"
            };
            match self
                .configure_capture(office, pc, switch, select_method, &settings)
                .await
            {
                Ok(confirmed) => result["profile"] = confirmed["profile"].clone(),
                Err(err) => {
                    lease
                        .release()
                        .await
                        .context("VDD rollback after capture switch failure")?;
                    return Err(err);
                }
            }
        }
        result["auto_remove_on_disconnect"] = json!(true);
        result["selected"] = json!(select);
        office.display.lease = Some(lease);
        Ok(result)
    }
    async fn live(
        &mut self,
        pc: Arc<RtcEngine>,
        mut office: Office,
        video: Option<Track>,
        audio: Option<Track>,
        mut commands: mpsc::Receiver<Request>,
        started: Instant,
    ) -> Result<()> {
        if self.opts.capability.is_some() {
            let features = crate::features::Features::launch(
                pc.clone(),
                &self.opts,
                &office.extensions,
                &office.feature_grants,
            );
            // Data-only sessions have no desktop command/control dispatcher or capture tasks.
            loop {
                tokio::select! {
                    f = self.read() => bail!("unexpected tool session signal {}", f?["type"]),
                    request = commands.recv() => {
                        let Some(request) = request else { return Ok(()) };
                        if request.method == "stats" {
                            let _ = request.reply.send(Ok(json!({"sid":self.opts.sid,"generation":1,"path":pc.path().await?})));
                        } else {features.dispatch(request);}
                    }
                }
            }
        }
        let (tx, mut media) = mpsc::channel(32);
        let mut tasks = JoinSet::new();
        let (switch, changes) = mpsc::channel(1);
        let (keyframes, requests) = mpsc::channel(1);
        let mut last_pli_count = 0;
        // HUD snapshots are replaceable metadata. Keep only the newest pending
        // snapshot and never run its reliable channel write on the session loop.
        // Losing diagnostics must not delay input or end a healthy media session.
        let hud_reports = if self.opts.host && office.telemetry_enabled() {
            let (sender, mut pending) = tokio::sync::watch::channel::<Option<String>>(None);
            let rtc = pc.clone();
            tasks.spawn(async move {
                while pending.changed().await.is_ok() {
                    let snapshot = pending.borrow_and_update().clone();
                    if let Some(snapshot) = snapshot {
                        let _ = tokio::time::timeout(
                            Duration::from_millis(150),
                            rtc.send_text(CTRL, &snapshot),
                        )
                        .await;
                    }
                }
                Ok(())
            });
            Some(sender)
        } else {
            None
        };
        if self.opts.host && self.opts.source == "screen" {
            let path = pc.path().await.unwrap_or_default();
            office.capture.profile.bitrate =
                office.bitrate.start(office.capture.profile.bitrate, &path);
        }
        if let Some(track) = video {
            let settings = office.capture.clone();
            let capture_owner = self.opts.capture_owner.clone();
            let source = self.opts.source.clone();
            let tx = tx.clone();
            tasks.spawn(async move {
                let result = rd_media::send_video_tracked(
                    track,
                    &source,
                    settings,
                    changes,
                    requests,
                    tx,
                    Some(capture_owner),
                )
                .await;
                result.map_err(|e| {
                    if e.is::<rd_media::CaptureStopped>() {
                        return e.context(Failure::SharingStopped);
                    }
                    if e.chain().any(|cause| {
                        cause
                            .to_string()
                            .contains("no matching negotiated encoder payload")
                    }) {
                        e.context(Failure::Format)
                    } else if source == "screen"
                        && (e.downcast_ref::<std::io::Error>().is_some()
                            || e.chain().any(|c| {
                                ["capture", "screen", "display/encoder"]
                                    .iter()
                                    .any(|word| c.to_string().contains(word))
                            }))
                    {
                        e.context(Failure::Capture)
                    } else {
                        e
                    }
                })
            });
        }
        // ScreenCaptureKit may interrupt one stream (-3805) if two helpers start
        // capture simultaneously. Wait for the first real video sample before
        // starting system audio. Other backends can start their tracks together.
        let screen = self.opts.source == "screen";
        let mut pending_audio = audio;
        let mut system_audio = JoinSet::new();
        if !(cfg!(target_os = "macos") && screen) {
            if let Some(track) = pending_audio.take() {
                let task = rd_media::send_audio_tracked(
                    track,
                    screen,
                    tx.clone(),
                    Some(self.opts.capture_owner.clone()),
                );
                if screen {
                    system_audio.spawn(task);
                } else {
                    tasks.spawn(task);
                }
            }
        }
        if !self.opts.host {
            tasks.spawn(rd_media::receive_tracks(
                pc.clone(),
                tx.clone(),
                office.allowed("audio"),
                started,
                rd_media::ReceiveVideo {
                    native_output: self.opts.native_viewer,
                    synthetic: self.opts.remote_source == "synthetic",
                    projection_negotiated: office
                        .extensions
                        .iter()
                        .any(|s| s == rd_rtc::PROJECTION),
                    hevc: office.formats.iter().all(|f| f["codec"] == "hevc"),
                    dimensions: office
                        .formats
                        .iter()
                        .filter_map(|f| {
                            Some((f["width"].as_u64()? as u32, f["height"].as_u64()? as u32))
                        })
                        .collect(),
                },
            ));
        }
        let features = crate::features::Features::launch(
            pc.clone(),
            &self.opts,
            &office.extensions,
            &office.feature_grants,
        );
        let mut stats = json!({"sid":self.opts.sid,"generation":1});
        let mut report = tokio::time::interval(Duration::from_secs(1));
        let mut last_profile_change = None;
        let mut last_raster = Value::Null;
        let mut rate_pending: Option<(u64, u32, oneshot::Receiver<Result<()>>)> = None;
        let (path_tx, mut paths) = tokio::sync::watch::channel(String::new());
        if !self.opts.host {
            let control = self.opts.login.control.clone();
            let (sid, device) = (self.opts.sid, self.opts.login.id);
            tasks.spawn(async move {
                let mut last = String::new();
                loop {
                    paths.changed().await.context("path reporter closed")?;
                    let target = paths.borrow_and_update().clone();
                    if target == last {
                        continue;
                    }
                    loop {
                        let result = tokio::time::timeout(
                            Duration::from_secs(3),
                            control.report_path(sid, device, &target),
                        )
                        .await;
                        match result {
                            Ok(Ok(_)) => {
                                last.clone_from(&target);
                                break;
                            }
                            Ok(Err(rd_session::control::ControlError::Status {
                                status: 404,
                                ..
                            })) => {
                                last.clone_from(&target);
                                break;
                            }
                            _ => {
                                tokio::time::sleep(Duration::from_secs(5)).await;
                                if paths.has_changed().unwrap_or(true) {
                                    break;
                                }
                            }
                        }
                    }
                }
            });
        }
        let mut previews = VecDeque::<u64>::with_capacity(16);
        loop {
            tokio::select! {biased;
                signal=self.read() => bail!("unexpected in-session signal {}",signal?["type"]),
                Some(done)=system_audio.join_next() => {
                    let detail = match done {
                        Ok(Err(e)) if e.is::<rd_media::CaptureStopped>() => return Err(e.context(Failure::SharingStopped)),
                        Ok(Err(e)) => format!("{e:#}"),
                        Err(e) => e.to_string(),
                        Ok(Ok(())) => "system audio stream ended".into(),
                    };
                    event("session.audio_degraded",json!({"sid":self.opts.sid,"generation":1,"reason":"system_audio_unavailable","detail":detail}));
                }
                Some(done)=tasks.join_next() => {done??;bail!("media stream ended")}
                // Do not let continually ready input or file channels delay loss
                // recovery (PLI/FIR) and bitrate adaptation indefinitely. This
                // branch resets its timer, so it does not replay missed ticks.
                _=report.tick() => {
                    office.display.expire();
                    stats["path"]=pc.path().await.unwrap_or(Value::Null);
                    if self.opts.host {
                        if let Some(pli) = stats["path"]["video_pli_count"].as_u64() {
                            let count = pli + stats["path"]["video_fir_count"].as_u64().unwrap_or(0);
                            if count > last_pli_count { let _ = keyframes.try_send(()); }
                            last_pli_count = count;
                        }
                        if self.opts.source == "screen" {
                            stats["video_rate"] = json!({"target_bps":office.capture.profile.bitrate,
                                "ceiling_bps":office.bitrate.ceiling(),"effective_width":office.capture.profile.width,"effective_height":office.capture.profile.height,"last_resize":last_raster,"delivered_bps":office.bitrate.delivered_bps,"mode":if office.display.manual_bitrate {"manual"} else {"auto"}});
                        }
                    }
                    let now = Instant::now();
                    stats["hud"] = office.telemetry.hud(&stats["path"],now);
                    if let Some(reports) = &hud_reports {
                        let snapshot = office.telemetry_enabled().then(|| {
                            let ts = (OffsetDateTime::now_utc().unix_timestamp_nanos()/1_000_000) as i64;
                            office.telemetry.host_frame(self.opts.sid,now,ts).to_string()
                        });
                        reports.send_replace(snapshot);
                    }
                    if !self.opts.host {
                        if let Some(path) = stats["path"]["badge"].as_str() {
                            path_tx.send_if_modified(|old| {if old == path {false} else {*old=path.to_owned();true}});
                        }
                    }
                    let mut hud = stats["hud"].clone();
                    hud["sid"]=json!(self.opts.sid);
                    hud["generation"]=json!(1);
                    event("media.stats",hud);
                    event("session.stats",stats.clone());
                    // Start the next interval after sending. A delayed tick cannot cause a burst.
                    if office.can_switch() && office.display.restore.as_ref().is_some_and(|(_,at)| at.elapsed()>=Duration::from_secs(5)) {
                        // Retry only the original selected monitor if it reconnects after topology rollback.
                        let (settings,_) = office.display.restore.take().expect("checked pending restore");
                        if self.configure_capture(&mut office,&pc,&switch,"display.restore",&settings).await.is_err() {
                            office.display.restore=Some((settings,Instant::now()));
                        }
                    }
                    // Encoder acknowledgement and a legacy helper restart can
                    // take seconds. Keep receiving input, control and audio.
                    if let Some((revision, rate, mut ack)) = rate_pending.take() {
                        match ack.try_recv() {
                            Ok(Ok(())) if revision == office.bitrate.revision => {
                                office.capture.profile.bitrate = rate;
                                event("capture.changed",json!({"sid":self.opts.sid,"generation":1,"settings":{
                                    "display_id":office.capture.display,"profile":office.capture.profile,"bitrate_mode":"auto"}}));
                            }
                            Ok(Err(error)) => event("capture.adjustment_failed",json!({"sid":self.opts.sid,"generation":1,"bitrate":rate,"reason":error.to_string()})),
                            Err(oneshot::error::TryRecvError::Empty) => rate_pending=Some((revision,rate,ack)),
                            _ => {}
                        }
                    }
                    if self.opts.host && self.opts.source == "screen" && office.can_switch() && !office.display.manual_bitrate && rate_pending.is_none() {
                        if let Some(rate) = office.bitrate.sample(&stats["path"], &office.capture.profile, now) {
                            let mut settings=office.capture.clone();
                            settings.profile.bitrate=rate;
                            let (reply, ack)=oneshot::channel();
                            if switch.try_send(SwitchCapture{settings,automatic:true,reply}).is_ok() {
                                rate_pending=Some((office.bitrate.revision,rate,ack));
                            }
                        } else if let Some(lower)=office.bitrate.raster(&office.capture.profile,&office.formats,now) {
                            last_raster=json!({"width":lower.width,"height":lower.height});
                            match self.configure_capture(&mut office,&pc,&switch,"adaptive.raster",&json!(lower)).await {
                                Ok(_) => last_raster["applied"]=json!(true),
                                Err(e) => {
                                    last_raster["applied"]=json!(false);
                                    last_raster["reason"]=json!(e.to_string());
                                    event("capture.adjustment_failed",json!({"sid":self.opts.sid,"generation":1,"reason":e.to_string()}));
                                }
                            }
                        }
                    }
                    report.reset();
                }
                Some(req)=commands.recv() => {
                    if crate::features::family(&req.method).is_some() { features.dispatch(req); continue; }
                    if req.method.starts_with("virtual_display.") && req.params["target"]=="host" && !self.opts.host {
                        office.submit_display(&pc,req).await;continue;
                    }
                    let result=match req.method.as_str() {
                        m if m.starts_with("virtual_display.")=>{
                            if req.params.get("target").is_some_and(|v|!matches!(v.as_str(),Some("host"|"local"))) {
                                Err(anyhow!("INVALID_MESSAGE: invalid display target"))
                            } else {
                                self.virtual_display(&mut office,&pc,&switch,m,&req.params,false).await
                            }
                        }
                        "display.select"|"media.profile.set"=>self.configure_capture(&mut office,&pc,&switch,&req.method,&req.params).await,
                        "stats" => {
                            stats["path"]=pc.path().await.unwrap_or(Value::Null);
                            stats["hud"]=office.telemetry.hud(&stats["path"],Instant::now());
                            Ok(stats.clone())
                        }
                        "preview.presented" => {
                            if let Some(i)=previews.iter().position(|v|Some(*v)==req.params["frame_id"].as_u64()) {
                                previews.drain(..=i);
                                self.engine("presented",json!({"frame_id":req.params["frame_id"]}));
                                Ok(json!({}))
                            } else {Err(anyhow!("unknown preview frame"))}
                        }
                        _ => office.command(&pc,&req.method,&req.params).await
                    };
                    let _=req.reply.send(result);
                }
                raw=pc.recv_text(CTRL,Duration::from_secs(3600)) => {
                    office.control(&pc,&raw?,CTRL).await?;

                }
                raw=pc.recv_text(MOTION,Duration::from_secs(3600)) => office.motion(&raw?).await?,
                msg=pc.file_message() => {
                    let (text,raw)=msg?;
                    if text {office.control(&pc,std::str::from_utf8(&raw)?,FILE).await?;}
                    else {office.chunk(&pc,&raw).await?;}
                }
                Some(mut m)=media.recv() => {
                    m["sid"]=json!(self.opts.sid);
                    m["generation"]=json!(1);
                    let k=val(&m,"event")?.to_owned();
                    if k == "sent.video" {
                        office.bitrate.hot=m["hot_bitrate"].as_bool().unwrap_or(false);
                        if let Some(track) = pending_audio.take() {
                            system_audio.spawn(rd_media::send_audio_tracked(track, screen, tx.clone(), Some(self.opts.capture_owner.clone())));
                        }
                    }
                    match k.as_str() {
                        "sent.video" => if let Some(s)=crate::telemetry::VideoSample::read(&m) {
                            office.telemetry.source(s,Instant::now());
                        },
                        "video" => office.telemetry.decoded(&m,Instant::now()),
                        "source_lost" => office.telemetry.clear_source(),
                        _ => {}
                    }
                    if k=="native_presented" { self.engine("presented", json!({"frame_id":m["frame_id"]})); continue; }
                    if k=="preview" {
                        if previews.len()==16 {previews.pop_front();}
                        if let Some(id)=m["frame_id"].as_u64(){previews.push_back(id);}
                    }
                    else if k!="pcm" {stats[&k]=m.clone();}
                    if !k.starts_with("sent.") {event(&format!("media.{k}"),m);}
                }
            }
            if self.opts.host && office.display.authorized && !office.allowed("input") {
                office.display.authorized = false;
                office.publish_display(&pc).await?;
                if office
                    .display
                    .lease
                    .as_ref()
                    .is_some_and(|l| l.viewer_created)
                {
                    if let Err(e) = self.release_display(&mut office, &pc, &switch).await {
                        event(
                            "virtual_display.recovery_failed",
                            json!({"sid":self.opts.sid,"generation":1,"reason":e.to_string()}),
                        );
                    }
                }
            }
            if let Some(body) = office.requested_profile.take() {
                let can_change = last_profile_change
                    .is_none_or(|at: Instant| at.elapsed() >= Duration::from_secs(2));
                let result = async {
                    ensure!(can_change, "CONFLICT: profile change in progress");
                    let profile = crate::profiles::request(&body, &office.capture.profile.codec)?;
                    ensure!(
                        office.formats.contains(&profile.format()),
                        "CAPABILITY_UNAVAILABLE: unnegotiated profile"
                    );
                    last_profile_change = Some(Instant::now());
                    self.configure_capture(&mut office, &pc, &switch, "media.profile.set", &body)
                        .await?;
                    Ok::<_, anyhow::Error>(office.capture.profile.clone())
                }
                .await;
                let mut reply = json!({"preset":body["preset"],"applied":result.is_ok()});
                let method = if office.display.extended {
                    match result {
                        Ok(profile) => {
                            reply["profile"] = json!(profile);
                            reply["bitrate_mode"] = json!(if office.display.manual_bitrate {
                                "manual"
                            } else {
                                "auto"
                            });
                        }
                        Err(e) => reply["reason"] = json!(e.to_string()),
                    }
                    "display.profile.result"
                } else {
                    "media.profile.result"
                };
                office.send(&pc, method, reply).await?;
            }
            if let Some((id, method, p)) = office.display.incoming.take() {
                office.display_operation = true;
                let result = self
                    .virtual_display(&mut office, &pc, &switch, &method, &p, true)
                    .await;
                office.display_operation = false;
                let reply = match result {
                    Ok(v) => json!({"request_id":id,"result":v}),
                    Err(e) => json!({"request_id":id,"error":e.to_string()}),
                };
                office.send(&pc, "display.vdd.result", reply).await?;
            }
        }
    }
}
fn check_sdp(f: &Value) -> Result<&str> {
    let b = &f["payload"];
    let s = val(b, "sdp")?;
    let fp = sdp_fingerprint_sha256(s)?;
    ensure!(
        b["fingerprint_sha256"] == fp,
        "signed SDP fingerprint mismatch"
    );
    Ok(s)
}
fn ice_fields(s: &str) -> Result<(&str, &str)> {
    let mid = s
        .lines()
        .find_map(|l| l.strip_prefix("a=mid:"))
        .context("SDP mid")?;
    let uf = s
        .lines()
        .find_map(|l| l.strip_prefix("a=ice-ufrag:"))
        .context("SDP ufrag")?;
    Ok((mid, uf))
}

#[cfg(feature = "interop-tests")]
fn fault(case: &str) -> bool {
    std::env::var("RD_INTEROP_FAULT").ok().as_deref() == Some(case)
}

#[cfg(test)]
mod codec_preference_tests {
    use super::*;

    #[test]
    fn exhaust_mutually_advertised_hevc_sizes_before_falling_back_to_avc() {
        let signed = desktop::legacy_formats_for(true);
        let all = capture_candidates(&signed, None);
        let fallback = all
            .iter()
            .find(|p| p.codec == "h264" || p.fps == 30)
            .unwrap();
        assert_eq!(fallback.codec, "hevc");
        let hd = all
            .iter()
            .find(|p| p.codec == "h264" || p.width == 320)
            .unwrap();
        assert_eq!((hd.codec.as_str(), hd.width, hd.fps), ("h264", 1920, 60));
        let explicit = capture_candidates(&signed, Some("uhd"));
        assert_eq!(
            (explicit[0].codec.as_str(), explicit[0].width),
            ("hevc", 3840)
        );
        assert_eq!(
            (explicit[1].codec.as_str(), explicit[1].width),
            ("h264", 3840)
        );
        let h264 = capture_candidates(&desktop::legacy_formats_for(false), Some("uhd"));
        assert!(h264.iter().all(|p| p.codec == "h264"));
        assert_eq!(h264[0].width, 3840);
    }
}

#[cfg(test)]
mod invitation_expiry_tests {
    use super::{expiry, invite_ttl, peer_invite_ttl, until};
    use serde_json::json;

    #[test]
    fn invitation_uses_advertised_window_with_clock_margin() {
        for legacy in [
            json!(null),
            json!({}),
            json!({"max_invite_ttl_seconds": -1}),
        ] {
            assert_eq!(invite_ttl(&legacy), 50);
        }
        let current = invite_ttl(&json!({"max_invite_ttl_seconds": 300}));
        assert_eq!(current, 290);
        for platform in ["android", "ios"] {
            assert_eq!(peer_invite_ttl(current, platform), 50);
            assert_eq!(peer_invite_ttl(40, platform), 40);
        }
        assert_eq!(peer_invite_ttl(current, "macos"), 290);
    }

    #[test]
    fn permission_review_invitation_allows_five_minutes_but_rejects_longer() {
        let accepted = json!({"expires_at": expiry(240).unwrap()});
        assert!(until(&accepted, 5 * 60).is_ok());

        let too_long = json!({"expires_at": expiry(5 * 60 + 1).unwrap()});
        assert!(until(&too_long, 5 * 60).is_err());
    }
}
