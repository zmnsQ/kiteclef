//! Real WebRTC transport (ICE, DTLS-SRTP, SCTP DataChannels).
//!
//! The engine exposes the exact DataChannel labels from protocol/v1:
//! rd.ctrl.v1 (reliable ordered), rd.motion.v1 (unordered, no retransmits),
//! rd.file.v1 (reliable ordered).
//!
//! It also exposes the peer DTLS certificate chain so crates/session can do
//! the three-way check: signed fingerprint == SDP a=fingerprint == DER SHA-256.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{anyhow, Context, Result};
use async_trait::async_trait;
use rtc::peer_connection::configuration::{media_engine::MediaEngine, RTCIceTransportPolicy};
use rtc::rtp_transceiver::{
    rtp_sender::{RTCPFeedback, RTCRtpCodec, RTCRtpCodecParameters, RtpCodecKind},
    RTCRtpTransceiverDirection, RTCRtpTransceiverInit,
};
use sha2::{Digest, Sha256};
use tokio::sync::{mpsc, watch};
use webrtc::data_channel::{DataChannel, DataChannelEvent, RTCDataChannelInit};
use webrtc::media_stream::track_local::TrackLocal;
use webrtc::media_stream::track_remote::TrackRemote;
use webrtc::peer_connection::{
    PeerConnection, PeerConnectionBuilder, PeerConnectionEventHandler, RTCConfiguration,
    RTCConfigurationBuilder, RTCIceCandidateInit, RTCIceGatheringState, RTCIceServer,
    RTCPeerConnectionState, RTCSessionDescription,
};
use webrtc::peer_connection::{RTCPeerConnectionIceEvent, StatsSelector};
use webrtc::rtp_transceiver::RtpSender;
use webrtc::runtime::default_runtime;

pub const CTRL: &str = "rd.ctrl.v1";
pub const MOTION: &str = "rd.motion.v1";
pub const FILE: &str = "rd.file.v1";
pub const PROJECTION: &str = "rd.projection.jpeg.v1";
pub const EXTENSION_CHANNELS: &[&str] = &[
    PROJECTION,
    "rd.fs.v1",
    "rd.fs.data.v1",
    "rd.ports.v1",
    "rd.ports.data.v1",
    "rd.avinput.v1",
    "rd.gamepad.v1",
    "rd.mic.v1",
    "rd.usb.v1",
    "rd.usb.data.v1",
    "rd.term.v1",
    "rd.seamless.v1",
];
fn unreliable(label: &str) -> bool {
    matches!(label, MOTION | "rd.mic.v1")
}

pub const ALL_CHANNELS: [&str; 3] = [CTRL, MOTION, FILE];

#[derive(Debug, Clone)]
pub struct RtcConfig {
    /// UDP bind addresses. For local tests use 127.0.0.1:0.
    pub udp_addrs: Vec<String>,
    /// STUN/TURN URLs. Empty for pure host-candidate tests.
    pub ice_servers: Vec<String>,
    /// Force TURN candidates only when the caller explicitly requests relay testing.
    pub relay_only: bool,
    pub connect_timeout: Duration,
}

impl Default for RtcConfig {
    fn default() -> Self {
        Self {
            udp_addrs: vec!["0.0.0.0:0".to_string()],
            ice_servers: Vec::new(),
            relay_only: false,
            connect_timeout: Duration::from_secs(15),
        }
    }
}

impl RtcConfig {
    pub fn local() -> Self {
        Self {
            udp_addrs: vec!["127.0.0.1:0".to_string()],
            ..Self::default()
        }
    }

    pub fn add_turn_urls(&mut self, urls: &[String]) -> Result<()> {
        use rtc::ice::url::{SchemeType, Url};
        anyhow::ensure!(!urls.is_empty(), "empty TURN ticket");
        for url in urls {
            anyhow::ensure!(
                matches!(
                    Url::parse_url(url)?.scheme,
                    SchemeType::Turn | SchemeType::Turns
                ),
                "invalid TURN URL"
            );
        }
        self.ice_servers.extend_from_slice(urls);
        Ok(())
    }

    fn configuration(&self, credentials: Option<&(String, String)>) -> RTCConfiguration {
        let servers = self
            .ice_servers
            .iter()
            .map(|url| {
                let auth =
                    credentials.filter(|_| url.starts_with("turn:") || url.starts_with("turns:"));
                RTCIceServer {
                    urls: vec![url.clone()],
                    username: auth.map(|c| c.0.clone()).unwrap_or_default(),
                    credential: auth.map(|c| c.1.clone()).unwrap_or_default(),
                }
            })
            .collect();
        RTCConfigurationBuilder::new()
            .with_ice_transport_policy(if self.relay_only {
                RTCIceTransportPolicy::Relay
            } else {
                RTCIceTransportPolicy::All
            })
            .with_ice_servers(servers)
            .build()
    }
}

fn requires_ready(label: &str) -> bool {
    matches!(label, "rd.term.v1" | "rd.seamless.v1" | PROJECTION)
}

#[derive(Default)]
struct ReadyChannels {
    tool_channels: Option<&'static [&'static str]>,
    base_only: bool,
    // A remote DCEP OPEN can beat the local control-message reader. At most one
    // candidate per named service is quarantined; no application can access it.
    early: HashMap<String, Arc<dyn DataChannel>>,
    allowed: Option<Vec<String>>,
    receiver: bool,
}

#[derive(Clone)]
struct Handler {
    gathered_tx: watch::Sender<bool>,
    connected_tx: watch::Sender<bool>,
    ended_tx: watch::Sender<bool>,
    tracks: mpsc::UnboundedSender<Arc<dyn TrackRemote>>,
    candidates: mpsc::UnboundedSender<Option<String>>,
    incoming: Arc<Mutex<HashMap<String, Arc<dyn DataChannel>>>>,
    ready: Arc<Mutex<ReadyChannels>>,
}

#[async_trait]
impl PeerConnectionEventHandler for Handler {
    async fn on_track(&self, track: Arc<dyn TrackRemote>) {
        let _ = self.tracks.send(track);
    }
    async fn on_ice_candidate(&self, evt: RTCPeerConnectionIceEvent) {
        if let Ok(init) = evt.candidate.to_json() {
            let _ = self.candidates.send(Some(init.candidate));
        }
    }
    async fn on_ice_gathering_state_change(&self, state: RTCIceGatheringState) {
        if state == RTCIceGatheringState::Complete {
            let _ = self.gathered_tx.send(true);
            let _ = self.candidates.send(None);
        }
    }

    async fn on_connection_state_change(&self, state: RTCPeerConnectionState) {
        if state == RTCPeerConnectionState::Connected {
            let _ = self.connected_tx.send(true);
        } else if matches!(
            state,
            RTCPeerConnectionState::Failed | RTCPeerConnectionState::Closed
        ) {
            self.ended_tx.send_replace(true);
        }
    }

    async fn on_data_channel(&self, dc: Arc<dyn DataChannel>) {
        let label = dc.label().await.unwrap_or_default();
        let (base_only, tool) = {
            let gate = self.ready.lock().expect("ready channels");
            (gate.base_only, gate.tool_channels)
        };
        let valid = (ALL_CHANNELS.contains(&label.as_str())
            || (!base_only && EXTENSION_CHANNELS.contains(&label.as_str())))
            && tool.is_none_or(|labels| label == CTRL || labels.contains(&label.as_str()))
            && dc.protocol().await.is_ok_and(|v| v.is_empty())
            && dc.ordered().await.ok() == Some(!unreliable(&label))
            && dc.max_packet_life_time().await.ok() == Some(None)
            && dc.max_retransmits().await.ok()
                == Some(if unreliable(&label) { Some(0) } else { None });
        if valid {
            let mut gate = self.ready.lock().expect("ready channels");
            let gated = requires_ready(&label) || (tool.is_some() && label != CTRL);
            if gated && gate.allowed.is_none() {
                if let std::collections::hash_map::Entry::Vacant(slot) =
                    gate.early.entry(label.clone())
                {
                    slot.insert(dc);
                    return;
                }
            } else if !gated
                || (gate.receiver
                    && gate
                        .allowed
                        .as_ref()
                        .is_some_and(|names| names.contains(&label)))
            {
                let mut channels = self.incoming.lock().expect("incoming lock");
                if let std::collections::hash_map::Entry::Vacant(slot) = channels.entry(label) {
                    slot.insert(dc);
                    return;
                }
            }
        }
        let _ = dc.close().await;
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VideoLevels {
    Legacy,
    /// Android WebView may expose only level 3.1 constrained baseline.
    MobileReceive,
    /// Receiver can decode both payload types. Legacy remains first for older hosts.
    OfferBoth,
    /// Sender selected the high-level encoding after checking the peer's offer.
    High,
}

pub fn media_codec(kind: RtpCodecKind) -> RTCRtpCodecParameters {
    codec_for(kind, false)
}
pub fn codec_for(kind: RtpCodecKind, hevc: bool) -> RTCRtpCodecParameters {
    let video = kind == RtpCodecKind::Video;
    let hevc = video && hevc;
    RTCRtpCodecParameters {
        payload_type: if hevc {
            104
        } else if video {
            102
        } else {
            111
        },
        rtp_codec: RTCRtpCodec {
            mime_type: if hevc {
                "video/H265"
            } else if video {
                "video/H264"
            } else {
                "audio/opus"
            }
            .into(),
            rtcp_feedback: if video {
                vec![RTCPFeedback {
                    typ: "nack".into(),
                    parameter: "pli".into(),
                }]
            } else {
                vec![]
            },
            clock_rate: if video { 90000 } else { 48000 },
            channels: if video { 0 } else { 2 },
            sdp_fmtp_line: if hevc {
                "profile-id=1;tier-flag=0;level-id=156"
            } else if video {
                "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e034"
            } else {
                ""
            }
            .into(),
        },
    }
}

const HIGH_H264_PT: u8 = 106;
const HIGH_HEVC_PT: u8 = 108;

fn high_video_codec(hevc: bool) -> RTCRtpCodecParameters {
    let mut codec = codec_for(RtpCodecKind::Video, hevc);
    codec.payload_type = if hevc { HIGH_HEVC_PT } else { HIGH_H264_PT };
    codec.rtp_codec.sdp_fmtp_line = if hevc {
        "profile-id=1;tier-flag=1;level-id=183"
    } else {
        "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42003d"
    }
    .into();
    codec
}

fn same_fmtp(a: &str, b: &str) -> bool {
    fn parameters(line: &str) -> Vec<String> {
        let mut values: Vec<_> = line
            .split(';')
            .map(|v| v.trim().to_ascii_lowercase())
            .collect();
        values.sort_unstable();
        values
    }
    parameters(a) == parameters(b)
}

/// Select the bound encoder's negotiated payload, including remote remapping.
pub fn encoder_payload_type(
    expected: &RTCRtpCodecParameters,
    negotiated: &[RTCRtpCodecParameters],
) -> Option<u8> {
    let mut matching = negotiated.iter().filter(|p| {
        p.rtp_codec
            .mime_type
            .eq_ignore_ascii_case(&expected.rtp_codec.mime_type)
    });
    let mut exact = matching.clone().filter(|p| {
        same_fmtp(
            &p.rtp_codec.sdp_fmtp_line,
            &expected.rtp_codec.sdp_fmtp_line,
        )
    });
    if let Some(p) = exact
        .clone()
        .find(|p| p.payload_type == expected.payload_type)
        .or_else(|| exact.next())
    {
        return Some(p.payload_type);
    }
    // Mobile and legacy peers can negotiate a single compatible fmtp variant.
    // A high-level encoder must see its level and tier explicitly accepted.
    if matches!(expected.payload_type, HIGH_H264_PT | HIGH_HEVC_PT) {
        return None;
    }
    let only = matching.next()?;
    matching.next().is_none().then_some(only.payload_type)
}

fn active_video(sdp: &str) -> Option<rtc::sdp::description::media::MediaDescription> {
    let description = rtc::sdp::description::session::SessionDescription::unmarshal(
        &mut std::io::Cursor::new(sdp.as_bytes()),
    )
    .ok()?;
    let mut sections = description.media_descriptions.into_iter().filter(|m| {
        m.media_name.media == "video"
            && (m.media_name.port.value != 0 || m.attribute("bundle-only").is_some())
    });
    let m = sections.next()?;
    (sections.next().is_none() && m.attribute("inactive").is_none()).then_some(m)
}

/// Intersect the signed invitation with actual RTP payloads. The SDP can use
/// different dynamic payload numbers from the local catalog, including RTX.
pub fn sdp_video_codecs(sdp: &str) -> Vec<&'static str> {
    let Some(m) = active_video(sdp) else {
        return vec![];
    };
    ["hevc", "h264"]
        .into_iter()
        .filter(|&codec| {
            let hevc = codec == "hevc";
            let map = if hevc { "H265/90000" } else { "H264/90000" };
            m.media_name.formats.iter().any(|pt| {
                let values = |name: &str| {
                    m.attributes
                        .iter()
                        .filter(|a| a.key == name)
                        .filter_map(|a| a.value.as_deref()?.split_once(char::is_whitespace))
                        .filter(|(n, _)| n == pt)
                        .map(|(_, v)| v.trim())
                        .collect::<Vec<_>>()
                };
                let maps = values("rtpmap");
                if maps.len() != 1 || !maps[0].eq_ignore_ascii_case(map) {
                    return false;
                }
                if !hevc {
                    return true;
                }
                let parameters = values("fmtp");
                if parameters.len() > 1 {
                    return false;
                }
                parameters
                    .iter()
                    .flat_map(|s| s.split(';'))
                    .filter_map(|s| s.trim().split_once('='))
                    .all(|(k, v)| {
                        if k.trim().eq_ignore_ascii_case("profile-id") {
                            v.trim() == "1"
                        } else if k.trim().eq_ignore_ascii_case("sprop-max-don-diff") {
                            v.trim() == "0"
                        } else {
                            true
                        }
                    })
            })
        })
        .collect()
}

/// Only the active video section's advertised RTP map and parameters can opt in.
pub fn sdp_supports_high_video(sdp: &str, hevc: bool) -> bool {
    let Some(m) = active_video(sdp) else {
        return false;
    };
    let codec = high_video_codec(hevc);
    let pt = codec.payload_type.to_string();
    let mapping = if hevc { "H265/90000" } else { "H264/90000" };
    if !m.media_name.formats.contains(&pt) {
        return false;
    }
    let attr = |name: &str| {
        let mut values = m
            .attributes
            .iter()
            .filter(|a| a.key == name)
            .filter_map(|a| a.value.as_deref()?.split_once(char::is_whitespace))
            .filter(|(n, _)| *n == pt)
            .map(|(_, v)| v.trim());
        let value = values.next()?;
        values.next().is_none().then_some(value)
    };
    attr("rtpmap").is_some_and(|v| v.eq_ignore_ascii_case(mapping))
        && attr("fmtp").is_some_and(|v| same_fmtp(v, &codec.rtp_codec.sdp_fmtp_line))
}

pub struct RtcEngine {
    video_levels: VideoLevels,
    ready: Arc<Mutex<ReadyChannels>>,
    closing: std::sync::atomic::AtomicBool,
    tracks: tokio::sync::Mutex<mpsc::UnboundedReceiver<Arc<dyn TrackRemote>>>,
    candidates: tokio::sync::Mutex<mpsc::UnboundedReceiver<Option<String>>>,
    pc: Arc<dyn PeerConnection>,
    gathered_rx: watch::Receiver<bool>,
    connected_rx: watch::Receiver<bool>,
    ended_rx: watch::Receiver<bool>,
    channels: Arc<Mutex<HashMap<String, Arc<dyn DataChannel>>>>,
    connect_timeout: Duration,
}

impl RtcEngine {
    pub async fn new(config: RtcConfig) -> Result<Self> {
        Self::with_turn(config, None).await
    }
    pub async fn with_turn(
        config: RtcConfig,
        credentials: Option<(String, String)>,
    ) -> Result<Self> {
        Self::with_codecs(config, credentials, &[false]).await
    }
    /// Order controls the SDP preference. Hosts register only the codec they encode.
    pub async fn with_codecs(
        config: RtcConfig,
        credentials: Option<(String, String)>,
        codecs: &[bool],
    ) -> Result<Self> {
        Self::with_video_levels(config, credentials, codecs, false, VideoLevels::Legacy).await
    }

    /// Guest assistance permits only the three base channels. Each message on
    /// those channels still requires its own approved session scope.
    pub async fn with_base_channels(
        config: RtcConfig,
        credentials: Option<(String, String)>,
        codecs: &[bool],
    ) -> Result<Self> {
        Self::with_video_levels(config, credentials, codecs, true, VideoLevels::Legacy).await
    }

    /// Receivers may offer both levels. Senders choose one after authenticating the offer.
    pub async fn with_video_levels(
        config: RtcConfig,
        credentials: Option<(String, String)>,
        codecs: &[bool],
        base_only: bool,
        video_levels: VideoLevels,
    ) -> Result<Self> {
        let (tracks, tracks_rx) = mpsc::unbounded_channel();
        let (candidates, candidates_rx) = mpsc::unbounded_channel();
        let (gathered_tx, gathered_rx) = watch::channel(false);
        let (connected_tx, connected_rx) = watch::channel(false);
        let (ended_tx, ended_rx) = watch::channel(false);
        let channels = Arc::new(Mutex::new(HashMap::new()));
        let ready = Arc::new(Mutex::new(ReadyChannels {
            base_only,
            ..Default::default()
        }));
        let handler = Arc::new(Handler {
            ready: ready.clone(),
            tracks,
            candidates,
            gathered_tx,
            connected_tx,
            ended_tx,
            incoming: channels.clone(),
        });
        let runtime = default_runtime().ok_or_else(|| anyhow!("webrtc runtime not available"))?;
        let rtc_config = config.configuration(credentials.as_ref());
        let mut media = MediaEngine::default();
        for &hevc in codecs {
            if video_levels == VideoLevels::MobileReceive {
                if !hevc {
                    let mut mobile = codec_for(RtpCodecKind::Video, false);
                    mobile.rtp_codec.sdp_fmtp_line =
                        "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"
                            .into();
                    media.register_codec(mobile, RtpCodecKind::Video)?;
                }
                continue;
            }
            if video_levels != VideoLevels::High {
                media.register_codec(codec_for(RtpCodecKind::Video, hevc), RtpCodecKind::Video)?;
            }
            if video_levels != VideoLevels::Legacy {
                media.register_codec(high_video_codec(hevc), RtpCodecKind::Video)?;
            }
        }
        media.register_codec(media_codec(RtpCodecKind::Audio), RtpCodecKind::Audio)?;
        let registry = webrtc::peer_connection::register_default_interceptors(
            webrtc::peer_connection::Registry::new(),
            &mut media,
        )?;
        let builder = PeerConnectionBuilder::<String>::new();
        let builder = if config.udp_addrs == ["127.0.0.1:0"] {
            builder.with_setting_engine(
                webrtc::peer_connection::SettingEngineBuilder::default()
                    .with_multicast_dns_mode(rtc::ice::mdns::MulticastDnsMode::Disabled)
                    .build(),
            )
        } else {
            builder
        };
        let pc = builder
            .with_media_engine(media)
            .with_interceptor_registry(registry)
            .with_configuration(rtc_config)
            .with_handler(handler)
            .with_runtime(runtime)
            .with_udp_addrs(config.udp_addrs)
            .build()
            .await
            .context("build peer connection")?;
        Ok(Self {
            video_levels,
            ready,
            closing: Default::default(),
            tracks: tokio::sync::Mutex::new(tracks_rx),
            candidates: tokio::sync::Mutex::new(candidates_rx),
            pc: Arc::new(pc),
            gathered_rx,
            connected_rx,
            ended_rx,
            channels,
            connect_timeout: config.connect_timeout,
        })
    }

    pub fn track_codec(&self, kind: RtpCodecKind, hevc: bool) -> RTCRtpCodecParameters {
        if kind == RtpCodecKind::Video && self.video_levels == VideoLevels::High {
            high_video_codec(hevc)
        } else {
            codec_for(kind, hevc)
        }
    }

    pub async fn receive_media(&self, audio: bool) -> Result<()> {
        for kind in [RtpCodecKind::Video, RtpCodecKind::Audio] {
            if kind == RtpCodecKind::Audio && !audio {
                continue;
            }
            self.pc
                .add_transceiver_from_kind(
                    kind,
                    Some(RTCRtpTransceiverInit {
                        direction: RTCRtpTransceiverDirection::Recvonly,
                        ..Default::default()
                    }),
                )
                .await?;
        }
        Ok(())
    }
    pub async fn next_track(&self) -> Result<Arc<dyn TrackRemote>> {
        self.tracks
            .lock()
            .await
            .recv()
            .await
            .context("track queue closed")
    }
    pub async fn next_candidate(&self) -> Result<Option<String>> {
        self.candidates
            .lock()
            .await
            .recv()
            .await
            .context("ICE queue closed")
    }
    pub async fn trickle_sdp(&self, offer: Option<&str>) -> Result<String> {
        let desc = if let Some(sdp) = offer {
            self.pc
                .set_remote_description(RTCSessionDescription::offer(sdp.to_owned())?)
                .await?;
            self.pc.create_answer(None).await?
        } else {
            self.create_data_channels().await?;
            self.pc.create_offer(None).await?
        };
        let sdp = desc
            .sdp
            .lines()
            .filter(|l| !l.starts_with("a=candidate:") && *l != "a=end-of-candidates")
            .collect::<Vec<_>>()
            .join("\r\n")
            + "\r\n";
        self.pc.set_local_description(desc).await?;
        Ok(sdp)
    }
    pub async fn path(&self) -> Result<serde_json::Value> {
        let ice = self
            .pc
            .sctp()
            .await
            .context("no SCTP")?
            .transport()
            .ice_transport();
        let p = ice
            .get_selected_candidate_pair()
            .await?
            .context("no nominated pair")?;
        let report = self
            .pc
            .get_stats(std::time::Instant::now(), StatsSelector::None)
            .await;
        let (l, r) = (p.local(), p.remote());
        let rtt = report
            .candidate_pairs()
            .find(|s| {
                s.local_candidate_id == l.id
                    && s.remote_candidate_id == r.id
                    && s.current_round_trip_time > 0.0
            })
            .map(|s| s.current_round_trip_time * 1000.);
        let (lt, rt) = (l.typ.to_string(), r.typ.to_string());
        let badge = if lt == "relay" || rt == "relay" {
            "RELAY"
        } else if lt != "host" || rt != "host" {
            "P2P"
        } else if l.address.contains(':') {
            "IPv6"
        } else if [l, r].iter().all(|c| {
            c.address
                .parse::<std::net::Ipv4Addr>()
                .is_ok_and(|ip| ip.is_loopback() || ip.is_private() || ip.is_link_local())
        }) {
            "LAN"
        } else {
            "P2P"
        };
        let kind = match badge {
            "RELAY" => "relay",
            "LAN" => "lan",
            "IPv6"
                if [l, r].iter().all(|c| {
                    c.address.parse::<std::net::Ipv6Addr>().is_ok_and(|ip| {
                        ip.is_loopback() || ip.is_unique_local() || ip.is_unicast_link_local()
                    })
                }) =>
            {
                "lan"
            }
            _ => "p2p",
        };
        let mut path = serde_json::json!({"kind":kind,"badge":badge,"local_type":lt,"remote_type":rt,"local_address":l.address,"remote_address":r.address,"rtt_ms":rtt});
        if let Some(estimate) = report
            .candidate_pairs()
            .find(|s| s.local_candidate_id == l.id && s.remote_candidate_id == r.id)
            .map(|s| s.available_outgoing_bitrate)
            .filter(|v| v.is_finite() && *v > 0.)
        {
            path["estimated_available_bps"] = estimate.into();
        }
        // Use only our outgoing video SSRC. An audio receiver report or a
        // default-initialized statistic is not an observation of the picture.
        if let Some(outbound) = report
            .outbound_rtp_streams()
            .find(|v| v.sent_rtp_stream_stats.rtp_stream_stats.kind == RtpCodecKind::Video)
        {
            path["video_pli_count"] = outbound.pli_count.into();
            path["video_fir_count"] = outbound.fir_count.into();
            path["video_nack_count"] = outbound.nack_count.into();
            path["video_sent_packets"] = outbound.sent_rtp_stream_stats.packets_sent.into();
            path["video_sent_bytes"] = outbound.sent_rtp_stream_stats.bytes_sent.into();
            let ssrc = outbound.sent_rtp_stream_stats.rtp_stream_stats.ssrc;
            for entry in report.iter() {
                if let rtc::statistics::report::RTCStatsReportEntry::RemoteInboundRtp(remote) =
                    entry
                {
                    if remote.received_rtp_stream_stats.rtp_stream_stats.ssrc == ssrc
                        && remote.round_trip_time_measurements > 0
                    {
                        path["video_rr_count"] = remote.round_trip_time_measurements.into();
                        path["video_fraction_lost"] = remote.fraction_lost.into();
                        // This webrtc-rs field contains the RR block's extended highest RTP sequence.
                        path["video_rr_highest_seq"] =
                            remote.received_rtp_stream_stats.packets_received.into();
                        break;
                    }
                }
            }
        }
        Ok(path)
    }
    /// Create an offer and wait for ICE gathering to complete.
    /// Creates rd.ctrl.v1/rd.motion.v1/rd.file.v1 first if they do not exist.
    pub async fn create_offer(&self) -> Result<String> {
        if self.channels.lock().expect("channels lock").is_empty() {
            self.create_data_channels().await?;
        }
        let offer = self.pc.create_offer(None).await?;
        self.pc.set_local_description(offer).await?;
        wait_for(&mut self.gathered_rx.clone(), self.connect_timeout).await?;
        self.pc
            .local_description()
            .await
            .map(|d| d.sdp)
            .ok_or_else(|| anyhow!("no local description"))
    }

    /// Accept an offer, create an answer, and wait for ICE gathering.
    pub async fn accept_offer(&self, sdp: &str) -> Result<String> {
        let offer = RTCSessionDescription::offer(sdp.to_string())?;
        self.pc.set_remote_description(offer).await?;
        let answer = self.pc.create_answer(None).await?;
        self.pc.set_local_description(answer).await?;
        wait_for(&mut self.gathered_rx.clone(), self.connect_timeout).await?;
        self.pc
            .local_description()
            .await
            .map(|d| d.sdp)
            .ok_or_else(|| anyhow!("no local description"))
    }

    pub async fn accept_answer(&self, sdp: &str) -> Result<()> {
        let answer = RTCSessionDescription::answer(sdp.to_string())?;
        self.pc.set_remote_description(answer).await?;
        Ok(())
    }

    pub async fn add_ice_candidate(&self, candidate: &str, mid: &str) -> Result<()> {
        let init = RTCIceCandidateInit {
            candidate: candidate.to_string(),
            sdp_mid: Some(mid.to_string()),
            sdp_mline_index: Some(0),
            username_fragment: None,
            url: None,
        };
        self.pc.add_ice_candidate(init).await?;
        Ok(())
    }

    /// Terminal transport loss also ends capture when signaling cannot deliver a close.
    pub async fn wait_ended(&self) {
        let mut state = self.ended_rx.clone();
        let _ = state.wait_for(|ended| *ended).await;
    }

    pub async fn wait_connected(&self) -> Result<()> {
        wait_for(&mut self.connected_rx.clone(), self.connect_timeout).await
    }

    /// Narrow a new connection to control plus a single authenticated tool.
    pub fn restrict_to_tool(&self, labels: &'static [&'static str]) {
        self.ready.lock().expect("ready channels").tool_channels = Some(labels);
    }

    /// Create base channels needed for this connection (offerer side).
    pub async fn create_data_channels(&self) -> Result<()> {
        let tool = self
            .ready
            .lock()
            .expect("ready channels")
            .tool_channels
            .is_some();
        if tool {
            return self.create_channel(CTRL).await;
        }
        for label in ALL_CHANNELS {
            self.create_channel(label).await?;
        }
        Ok(())
    }

    /// Commit the bilateral, signed-answer-bound decision exactly once. Rejected
    /// early channels are closed without exposing any of their application data.
    pub async fn confirm_ready_channels(&self, receiver: bool, names: &[String]) -> Result<()> {
        let rejected = {
            let mut gate = self.ready.lock().expect("ready channels");
            anyhow::ensure!(gate.allowed.is_none(), "ready channels already committed");
            let allowed: Vec<String> = if let Some(labels) = gate.tool_channels {
                anyhow::ensure!(names.len() == 1, "missing tool negotiation");
                labels.iter().map(|s| s.to_string()).collect()
            } else {
                names
                    .iter()
                    .filter(|s| requires_ready(s))
                    .cloned()
                    .collect()
            };
            let mut channels = self.channels.lock().expect("channels lock");
            let mut rejected = Vec::new();
            for (label, dc) in gate.early.drain() {
                if receiver && allowed.contains(&label) {
                    channels.insert(label, dc);
                } else {
                    rejected.push(dc);
                }
            }
            gate.receiver = receiver;
            gate.allowed = Some(allowed);
            rejected
        };
        for dc in rejected {
            let _ = dc.close().await;
        }
        Ok(())
    }

    /// Extensions open only after both peers authenticate and advertise support.
    pub async fn create_extension_channel(&self, label: &str) -> Result<()> {
        anyhow::ensure!(
            EXTENSION_CHANNELS.contains(&label)
                && !self.ready.lock().expect("ready channels").base_only,
            "unsupported extension channel"
        );
        {
            let gate = self.ready.lock().expect("ready channels");
            if requires_ready(label) || gate.tool_channels.is_some() {
                anyhow::ensure!(
                    !gate.receiver
                        && gate
                            .allowed
                            .as_ref()
                            .is_some_and(|names| names.iter().any(|n| n == label)),
                    "extension not negotiated"
                );
            }
        }
        self.create_channel(label).await
    }

    async fn create_channel(&self, label: &str) -> Result<()> {
        let init = if unreliable(label) {
            RTCDataChannelInit {
                ordered: false,
                max_retransmits: Some(0),
                ..Default::default()
            }
        } else {
            RTCDataChannelInit::default()
        };
        let dc = self.pc.create_data_channel(label, Some(init)).await?;
        self.channels
            .lock()
            .expect("channels lock")
            .insert(label.to_owned(), dc);
        Ok(())
    }

    /// Wait until a channel is available (created locally or received remotely).
    pub async fn wait_channel(&self, label: &str) -> Result<Arc<dyn DataChannel>> {
        let deadline = tokio::time::Instant::now() + self.connect_timeout;
        loop {
            if let Some(dc) = self
                .channels
                .lock()
                .expect("channels lock")
                .get(label)
                .cloned()
            {
                return Ok(dc);
            }
            if tokio::time::Instant::now() >= deadline {
                return Err(anyhow!("channel {label} not available"));
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    /// Wait for the DataChannel OnOpen event. Polling here is safe: no
    /// application messages are expected before the channel is open.
    pub async fn wait_channel_open(&self, label: &str) -> Result<()> {
        let dc = self.wait_channel(label).await?;
        let deadline = tokio::time::Instant::now() + self.connect_timeout;
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                return Err(anyhow!("channel {label} open timeout"));
            }
            match tokio::time::timeout(remaining, dc.poll()).await {
                Err(_) => return Err(anyhow!("channel {label} open timeout")),
                Ok(None) => return Err(anyhow!("channel {label} closed before open")),
                Ok(Some(DataChannelEvent::OnOpen)) => return Ok(()),
                Ok(Some(DataChannelEvent::OnClose)) => {
                    return Err(anyhow!("channel {label} closed before open"));
                }
                Ok(Some(_)) => {}
            }
        }
    }

    pub async fn send_text(&self, label: &str, text: &str) -> Result<()> {
        let dc = self.wait_channel(label).await?;
        dc.send_text(text).await?;
        Ok(())
    }

    pub async fn send_binary(&self, label: &str, bytes: &[u8]) -> Result<()> {
        let dc = self.wait_channel(label).await?;
        dc.send(bytes::BytesMut::from(bytes)).await?;
        Ok(())
    }

    pub async fn recv_text(&self, label: &str, timeout: Duration) -> Result<String> {
        let dc = self.wait_channel(label).await?;
        loop {
            match tokio::time::timeout(timeout, dc.poll()).await {
                Err(_) => return Err(anyhow!("recv_text timeout on {label}")),
                Ok(None) => return Err(anyhow!("channel {label} closed")),
                Ok(Some(DataChannelEvent::OnMessage(msg))) => {
                    if msg.is_string {
                        return Ok(String::from_utf8(msg.data.to_vec())?);
                    }
                }
                Ok(Some(DataChannelEvent::OnClose)) => {
                    return Err(anyhow!("channel {label} closed"));
                }
                Ok(Some(_)) => {}
            }
        }
    }

    pub async fn file_message(&self) -> Result<(bool, Vec<u8>)> {
        let dc = self.wait_channel(FILE).await?;
        loop {
            match dc.poll().await {
                Some(DataChannelEvent::OnMessage(m)) => return Ok((m.is_string, m.data.to_vec())),
                Some(DataChannelEvent::OnClose) | None => {
                    return Err(anyhow!("file channel closed"))
                }
                _ => {}
            }
        }
    }
    pub async fn recv_binary(&self, label: &str, timeout: Duration) -> Result<Vec<u8>> {
        let dc = self.wait_channel(label).await?;
        loop {
            match tokio::time::timeout(timeout, dc.poll()).await {
                Err(_) => return Err(anyhow!("recv_binary timeout on {label}")),
                Ok(None) => return Err(anyhow!("channel {label} closed")),
                Ok(Some(DataChannelEvent::OnMessage(msg))) => {
                    if !msg.is_string {
                        return Ok(msg.data.to_vec());
                    }
                }
                Ok(Some(DataChannelEvent::OnClose)) => {
                    return Err(anyhow!("channel {label} closed"));
                }
                Ok(Some(_)) => {}
            }
        }
    }

    /// The peer's DER-encoded certificate chain, once DTLS has completed.
    pub async fn remote_certificates(&self) -> Result<Vec<Vec<u8>>> {
        let sctp = self
            .pc
            .sctp()
            .await
            .ok_or_else(|| anyhow!("no SCTP transport"))?;
        let dtls = sctp.transport();
        let certs = dtls.get_remote_certificates().await?;
        if certs.is_empty() {
            return Err(anyhow!("no remote DTLS certificate yet"));
        }
        Ok(certs)
    }

    /// SHA-256 of the peer's leaf DTLS certificate (DER).
    pub async fn remote_certificate_sha256(&self) -> Result<[u8; 32]> {
        let certs = self.remote_certificates().await?;
        let digest = Sha256::digest(&certs[0]);
        let mut out = [0u8; 32];
        out.copy_from_slice(&digest);
        Ok(out)
    }

    /// Attach an encoded RTP audio/video track (TrackLocalStaticSample or
    /// TrackLocalStaticRTP). The caller owns the track and its sample pacing.
    pub async fn add_track(&self, track: Arc<dyn TrackLocal>) -> Result<Arc<dyn RtpSender>> {
        Ok(self.pc.add_track(track).await?)
    }

    pub async fn close(&self) -> Result<()> {
        self.closing
            .store(true, std::sync::atomic::Ordering::Relaxed);
        self.pc.close().await?;
        Ok(())
    }
}

async fn wait_for(rx: &mut watch::Receiver<bool>, timeout: Duration) -> Result<()> {
    if *rx.borrow() {
        return Ok(());
    }
    tokio::time::timeout(timeout, async {
        loop {
            if *rx.borrow_and_update() {
                return Ok(());
            }
            rx.changed().await.context("WebRTC state channel closed")?;
        }
    })
    .await
    .map_err(|_| anyhow!("timeout waiting for WebRTC state"))?
}

impl Drop for RtcEngine {
    fn drop(&mut self) {
        if !self.closing.load(std::sync::atomic::Ordering::Relaxed) {
            if let Ok(rt) = tokio::runtime::Handle::try_current() {
                let pc = self.pc.clone();
                rt.spawn(async move {
                    let _ = pc.close().await;
                });
            }
        }
    }
}

#[cfg(test)]
mod video_level_tests {
    use super::*;

    #[test]
    fn video_codec_offer_uses_active_payloads_and_supported_hevc_profile() {
        let base = "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\nm=video 9 UDP/TLS/RTP/SAVPF 97 120 121\r\na=rtpmap:97 H264/90000\r\na=rtpmap:120 H265/90000\r\na=rtpmap:121 rtx/90000\r\na=fmtp:121 apt=120\r\n";
        assert_eq!(sdp_video_codecs(base), ["hevc", "h264"]);
        assert_eq!(
            sdp_video_codecs(&format!("{base}a=fmtp:120 profile-id=2\r\n")),
            ["h264"]
        );
        assert_eq!(
            sdp_video_codecs(&format!("{base}a=fmtp:120 sprop-max-don-diff=5\r\n")),
            ["h264"]
        );
        assert_eq!(
            sdp_video_codecs(&base.replace("97 120 121", "97 121")),
            ["h264"]
        );
        assert_eq!(
            sdp_video_codecs(&base.replace("H265/90000", "AV1/90000")),
            ["h264"]
        );
        assert_eq!(
            sdp_video_codecs(&base.replace("H265/90000", "VP9/90000")),
            ["h264"]
        );
        assert!(sdp_video_codecs(&format!("{base}a=inactive\r\n")).is_empty());
        assert!(sdp_video_codecs(&base.replace("video 9", "video 0")).is_empty());
    }

    #[test]
    fn only_the_active_matching_video_payload_confirms_the_level() {
        let sdp = "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\nm=video 9 UDP/TLS/RTP/SAVPF 106\r\na=rtpmap:106 H264/90000\r\na=fmtp:106 packetization-mode=1;profile-level-id=42003D;level-asymmetry-allowed=1\r\n";
        assert!(sdp_supports_high_video(sdp, false));
        assert!(!sdp_supports_high_video(sdp, true));
        for invalid in [
            sdp.replace("video 9", "video 0"),
            sdp.replace("SAVPF 106", "SAVPF 102"),
            sdp.replace("a=rtpmap:106", "a=rtpmap:102"),
            sdp.replace("42003D", "42e034"),
            sdp.replace("a=fmtp:", "m=audio 9 UDP/TLS/RTP/SAVPF 106\r\na=fmtp:"),
            format!("{sdp}a=inactive\r\n"),
            format!("{sdp}a=rtpmap:106 H265/90000\r\n"),
        ] {
            assert!(!sdp_supports_high_video(&invalid, false));
        }
    }

    #[test]
    fn sender_requires_an_explicit_match_for_high_payloads() {
        let high = high_video_codec(true);
        let legacy = codec_for(RtpCodecKind::Video, true);
        let mut remapped = high.clone();
        remapped.payload_type = 120;
        remapped.rtp_codec.sdp_fmtp_line = "level-id=183;profile-id=1;tier-flag=1".into();
        assert_eq!(
            encoder_payload_type(&high, std::slice::from_ref(&legacy)),
            None
        );
        assert_eq!(encoder_payload_type(&high, &[legacy, remapped]), Some(120));
    }
}

#[cfg(test)]
mod ice_policy_tests {
    use super::*;
    #[test]
    fn force_relay_is_explicit_and_stun_receives_no_turn_credentials() {
        let mut cfg = RtcConfig {
            ice_servers: vec!["stun:example.test:3478".into()],
            ..Default::default()
        };
        assert!(cfg
            .add_turn_urls(&["turn:example.test".into(), "http:invalid".into()])
            .is_err());
        assert_eq!(cfg.ice_servers.len(), 1);
        cfg.add_turn_urls(&["turn:example.test:3478?transport=udp".into()])
            .unwrap();
        let creds = ("user".to_owned(), "secret".to_owned());
        let all = cfg.configuration(Some(&creds));
        assert_eq!(all.ice_transport_policy(), RTCIceTransportPolicy::All);
        let servers = all.ice_servers();
        assert!(servers[0].username.is_empty() && servers[0].credential.is_empty());
        assert_eq!(servers[1].credential, "secret");
        cfg.relay_only = true;
        assert_eq!(
            cfg.configuration(Some(&creds)).ice_transport_policy(),
            RTCIceTransportPolicy::Relay
        );
    }
}
