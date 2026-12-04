//! One H.264 access unit per video sample and one 20 ms Opus packet per audio sample.
pub mod desktop;
pub use rtc::rtp_transceiver::rtp_sender::RtpCodecKind as Kind;
#[cfg(any(unix, windows))]
mod native;
pub fn native_hevc() -> bool {
    #[cfg(any(unix, windows))]
    {
        native::hevc_enabled()
    }
    #[cfg(not(any(unix, windows)))]
    {
        false
    }
}
use anyhow::{ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use bytes::Bytes;
use desktop::{CaptureSettings, SwitchCapture};
use openh264::{
    decoder::Decoder,
    encoder::{BitRate, Encoder, EncoderConfig, FrameRate},
    formats::{YUVBuffer, YUVSlices, YUVSource},
    OpenH264API, Timestamp,
};
use rd_rtc::RtcEngine;
use rtc::{
    media::Sample,
    media_stream::MediaStreamTrack,
    rtp::codec::h264::H264Packet,
    rtp::packetizer::Depacketizer,
    rtp_transceiver::rtp_sender::{RTCRtpCodingParameters, RTCRtpEncodingParameters, RtpCodecKind},
};
use serde_json::{json, Value};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::{
    io::AsyncReadExt,
    process::{Child, ChildStdout, Command},
    sync::mpsc,
    task::JoinSet,
};
use webrtc::{
    media_stream::{
        track_local::static_sample::TrackLocalStaticSample,
        track_remote::{TrackRemote, TrackRemoteEvent},
    },
    rtp_transceiver::RtpSender,
};

pub const WIDTH: usize = 320;
pub const HEIGHT: usize = 180;
pub const FPS: u32 = 60;
pub fn format() -> Value {
    json!({"width":WIDTH,"height":HEIGHT,"fps":FPS,"codec":"h264","depth":8,"chroma":"420","hdr":false})
}

/// Implementations deliver length-delimited Annex B access units, ready for RTP.
#[allow(async_fn_in_trait)]
pub trait VideoSource {
    async fn frame(&mut self, sequence: u64, elapsed: Duration) -> Result<Vec<u8>>;
}

/// A decoder keeps its reference pictures between access units. Backends may
/// borrow their surface from the decoder for the lifetime of the callback.
pub trait VideoDecoder {
    type Surface<'a>: YUVSource
    where
        Self: 'a;
    fn decode_access_unit(&mut self, unit: &[u8]) -> Result<Option<Self::Surface<'_>>>;
}
impl VideoDecoder for Decoder {
    type Surface<'a> = openh264::decoder::DecodedYUV<'a>;
    fn decode_access_unit(&mut self, unit: &[u8]) -> Result<Option<Self::Surface<'_>>> {
        Ok(self.decode(unit)?)
    }
}

pub struct MotionSource {
    encoder: Encoder,
    last_encode: Option<Duration>,
}
impl MotionSource {
    pub fn new() -> Result<Self> {
        let cfg = EncoderConfig::new()
            .max_frame_rate(FrameRate::from_hz(FPS as f32))
            .bitrate(BitRate::from_bps(800000))
            .skip_frames(false)
            .intra_frame_period(openh264::encoder::IntraFramePeriod::from_num_frames(15));
        Ok(Self {
            encoder: Encoder::with_api_config(OpenH264API::from_source(), cfg)?,
            last_encode: None,
        })
    }
}
impl VideoSource for MotionSource {
    async fn frame(&mut self, sequence: u64, elapsed: Duration) -> Result<Vec<u8>> {
        let mut planes = vec![128; WIDTH * HEIGHT * 3 / 2];
        let millis = elapsed.as_millis() as u64;
        // 24 blocks for the sequence and 32 for the monotonic millisecond clock.
        for (y, row) in planes[..WIDTH * HEIGHT].chunks_mut(WIDTH).enumerate() {
            for (x, p) in row.iter_mut().enumerate() {
                *p = if y < 24 && x < 24 * 8 {
                    if sequence >> (x / 8) & 1 != 0 {
                        230
                    } else {
                        20
                    }
                } else if y < 48 && x < 32 * 8 {
                    if millis >> (x / 8) & 1 != 0 {
                        230
                    } else {
                        20
                    }
                } else {
                    32 + (((x / 2 + y + sequence as usize * 3) % 190) as u8)
                };
            }
        }
        let yuv = YUVBuffer::from_vec(planes, WIDTH, HEIGHT);
        let before = Instant::now();
        let encoded = self
            .encoder
            .encode_at(&yuv, Timestamp::from_millis(millis))?;
        self.last_encode = Some(before.elapsed());
        Ok(encoded.to_vec())
    }
}

pub async fn preflight_screen() -> Result<()> {
    let result = desktop::query(&["--preflight"]).await?;
    ensure!(
        result["screen"] == true,
        "CAPABILITY_UNAVAILABLE: screen capture permission or device unavailable"
    );
    Ok(())
}

pub struct ScreenSource {
    child: Option<Child>,
    out: Option<ChildStdout>,
    timed: bool,
    measured: bool,
    capture_timing: bool,
    expected_size: (u32, u32),
    reaped: Option<tokio::sync::oneshot::Sender<()>>,
}
impl ScreenSource {
    pub async fn open(audio: bool, settings: &CaptureSettings) -> Result<Self> {
        let mut command = Command::new(desktop::helper()?);
        if cfg!(any(windows, target_os = "macos")) {
            command
                .arg("--watch-stdin")
                .stdin(std::process::Stdio::piped());
        }
        if let Some(id) = &settings.display {
            command.args(["--display", id]);
        }
        let p = &settings.profile;
        command.args([
            "--width",
            &p.width.to_string(),
            "--height",
            &p.height.to_string(),
            "--bitrate",
            &p.bitrate.to_string(),
            "--fps",
            &p.fps.to_string(),
            "--codec",
            &p.codec,
        ]);
        if cfg!(target_os = "macos") && !audio {
            command.args(["--timed-output", "--encoder-stats", "--capture-timing"]);
        }
        if audio {
            command.arg("--audio");
        } else if std::env::var_os("RD_SCREEN_FIXTURE").is_some() {
            command.arg("--fixture-window");
        }
        let mut child = command
            .stdout(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn()?;
        let mut out = child.stdout.take().context("screen helper stdout")?;
        let mut magic = [0; 4];
        // The Windows sidecar trials the chosen hardware encoder before emitting
        // its first PES. Allow its 12-second adapter-selection budget to finish.
        let startup = if cfg!(windows) && !audio { 20 } else { 6 };
        tokio::time::timeout(Duration::from_secs(startup), out.read_exact(&mut magic))
            .await
            .context("screen permission or startup timeout")??;
        ensure!(
            if audio {
                &magic == b"RDA1"
            } else {
                matches!(&magic, b"RDS1" | b"RDS2" | b"RDS3" | b"RDS4")
            },
            "screen capture unavailable"
        );
        Ok(Self {
            timed: &magic != b"RDS1" && !audio,
            measured: matches!(&magic, b"RDS3" | b"RDS4"),
            capture_timing: &magic == b"RDS4",
            expected_size: (p.width, p.height),
            reaped: None,
            child: Some(child),
            out: Some(out),
        })
    }
}
impl Drop for ScreenSource {
    fn drop(&mut self) {
        let (Some(mut child), Some(mut output)) = (self.child.take(), self.out.take()) else {
            return;
        };
        // EOF asks the helper to stop its ScreenCaptureKit stream and invalidate
        // VideoToolbox before the process exits. Keep draining to unblock an
        // encoder callback already writing its final access unit.
        drop(child.stdin.take());
        let reaped = self.reaped.take();
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                let mut sink = tokio::io::sink();
                let joined = tokio::time::timeout(Duration::from_secs(1), async {
                    tokio::join!(child.wait(), tokio::io::copy(&mut output, &mut sink))
                })
                .await;
                if joined.is_err() {
                    let _ = child.kill().await;
                }
                if let Some(reaped) = reaped {
                    let _ = reaped.send(());
                }
            });
        }
    }
}
struct CapturedFrame {
    encode_ms: Option<f64>,
    capture_delivery_ms: Option<f64>,
    dimensions: Option<(u32, u32)>,
    bytes: Vec<u8>,
    source: Option<(u64, u64)>,
    pulled: u64,
}
impl ScreenSource {
    async fn capture(&mut self, pulled: u64) -> Result<CapturedFrame> {
        let out = self.out.as_mut().context("screen source closed")?;
        let source = if self.timed {
            Some((out.read_u64().await?, out.read_u64().await?))
        } else {
            None
        };
        let (encode_ms, capture_delivery_ms, dimensions) = if self.measured {
            let elapsed_ns = out.read_u64().await?;
            let delivery = if self.capture_timing {
                let ns = out.read_u64().await?;
                (ns != u64::MAX).then_some(ns as f64 / 1_000_000.0)
            } else {
                None
            };
            let dimensions = (out.read_u32().await?, out.read_u32().await?);
            ensure!(
                dimensions == self.expected_size,
                "capture encoder returned {dimensions:?} for requested {:?}",
                self.expected_size
            );
            (
                Some(elapsed_ns as f64 / 1_000_000.0),
                delivery,
                Some(dimensions),
            )
        } else {
            (None, None, None)
        };
        let length = out.read_u32().await? as usize;
        ensure!((1..=8_000_000).contains(&length), "bad access unit length");
        let mut bytes = vec![0; length];
        out.read_exact(&mut bytes).await?;
        Ok(CapturedFrame {
            encode_ms,
            capture_delivery_ms,
            dimensions,
            bytes,
            source,
            pulled,
        })
    }
}
impl VideoSource for ScreenSource {
    async fn frame(&mut self, sequence: u64, _: Duration) -> Result<Vec<u8>> {
        Ok(self.capture(sequence).await?.bytes)
    }
}
pub struct Track {
    track: Arc<TrackLocalStaticSample>,
    sender: Arc<dyn RtpSender>,
    codec: rtc::rtp_transceiver::rtp_sender::RTCRtpCodecParameters,
    ssrc: u32,
}
impl Track {
    pub async fn attach(pc: &RtcEngine, kind: RtpCodecKind) -> Result<Self> {
        Self::attach_codec(pc, kind, false).await
    }
    pub async fn attach_codec(pc: &RtcEngine, kind: RtpCodecKind, hevc: bool) -> Result<Self> {
        let ssrc = rand::random();
        let codec = pc.track_codec(kind, hevc);
        let track = Arc::new(TrackLocalStaticSample::new(
            Instant::now(),
            MediaStreamTrack::new(
                "rd".into(),
                format!("rd-{kind}"),
                kind.to_string(),
                kind,
                vec![RTCRtpEncodingParameters {
                    rtp_coding_parameters: RTCRtpCodingParameters {
                        ssrc: Some(ssrc),
                        ..Default::default()
                    },
                    codec: codec.rtp_codec.clone(),
                    ..Default::default()
                }],
            ),
        )?);
        let sender = pc.add_track(track.clone()).await?;
        Ok(Self {
            track,
            sender,
            codec,
            ssrc,
        })
    }
    async fn payload_type(&self) -> Result<u8> {
        let negotiated = self.sender.get_parameters().await?.rtp_parameters.codecs;
        rd_rtc::encoder_payload_type(&self.codec, &negotiated)
            .context("no matching negotiated encoder payload")
    }
    async fn write(&self, pt: u8, data: Vec<u8>, duration: Duration) -> Result<()> {
        self.track
            .sample_writer(self.ssrc, pt)
            .write_sample(&Sample {
                data: Bytes::from(data),
                duration,
                ..Sample::new(Instant::now())
            })
            .await?;
        Ok(())
    }
}

/// The reader owns its length-prefixed pipe. Cancelling a select on the receiver
/// cannot leave a partially read size or payload in the stream.
struct LiveScreen {
    frames: mpsc::Receiver<Result<CapturedFrame>>,
    reader: tokio::task::JoinHandle<()>,
    reaped: Option<tokio::sync::oneshot::Receiver<()>>,
}
impl Drop for LiveScreen {
    fn drop(&mut self) {
        self.reader.abort();
    }
}
impl LiveScreen {
    async fn stop(mut self) {
        self.reader.abort();
        let _ = (&mut self.reader).await;
        if let Some(reaped) = self.reaped.take() {
            let _ = reaped.await;
        }
    }
    async fn start(settings: &CaptureSettings) -> Result<(Self, CapturedFrame)> {
        let mut source = ScreenSource::open(false, settings).await?;
        let first = tokio::time::timeout(Duration::from_secs(6), source.capture(1))
            .await
            .context("no first frame from new display/encoder")
            .and_then(|result| result);
        let first = match first {
            Ok(frame) => frame,
            Err(error) => {
                // Reap a failed candidate before the caller can start the old
                // stream again. Otherwise the failed SCStream can tear down
                // the replacement as its process finishes shutting down.
                let (done, stopped) = tokio::sync::oneshot::channel();
                source.reaped = Some(done);
                drop(source);
                let _ = stopped.await;
                return Err(error);
            }
        };
        let (out, frames) = mpsc::channel(2);
        let (done, reaped) = tokio::sync::oneshot::channel();
        source.reaped = Some(done);
        let reader = tokio::spawn(async move {
            let mut pulled = 1;
            loop {
                pulled += 1;
                let mut next = source.capture(pulled).await;
                if let Err(error) = next {
                    let status = source
                        .child
                        .as_mut()
                        .and_then(|c| c.try_wait().ok().flatten());
                    next = Err(error.context(format!("native capture ended (child {status:?})")));
                }
                let failed = next.is_err();
                if out.send(next).await.is_err() || failed {
                    break;
                }
            }
        });
        Ok((
            Self {
                frames,
                reader,
                reaped: Some(reaped),
            },
            first,
        ))
    }
}
pub async fn send_video(
    track: Track,
    source: &str,
    mut settings: CaptureSettings,
    mut changes: mpsc::Receiver<SwitchCapture>,
    tx: mpsc::Sender<Value>,
) -> Result<()> {
    if source != "screen" {
        ensure!(source == "synthetic", "unknown source");
        return stream_video(track, MotionSource::new()?, tx).await;
    }
    let pt = track.payload_type().await?;
    let nominal_frame_time = Duration::from_nanos(1_000_000_000 / u64::from(settings.profile.fps));
    let (initial, first) = LiveScreen::start(&settings).await?;
    track.write(pt, first.bytes, nominal_frame_time).await?;
    let mut last_sent = Instant::now();
    let mut rate = FrameRateWindow::default();
    rate.record(last_sent);
    let _ = tx.try_send(json!({"event":"sent.video","count":1,"capture_epoch":0,
        "source_sequence":first.source.map(|v|v.0),"source_pts_ns":first.source.map(|v|v.1),
        "pipe_pulled":first.pulled,"encode_ms":first.encode_ms,"capture_delivery_ms":first.capture_delivery_ms,"fps":null,
        "width":first.dimensions.map(|v|v.0),"height":first.dimensions.map(|v|v.1)}));
    let mut active = Some(initial);
    let mut count = 1_u64;
    let mut epoch = 0u32;
    let mut starters = JoinSet::new();
    let mut retry = tokio::time::interval(Duration::from_secs(2));
    retry.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        let data = tokio::select! {
            Some(change) = changes.recv() => {
                // Local selection takes priority over automatic reconnect.
                starters.shutdown().await;
                // On macOS two overlapping SCStreams for the same surface may both
                // stop when the old process exits. Reap its streams and hardware
                // encoder before starting the replacement. settings is committed
                // only on the first new AU; a failed replacement restores it.
                let previous=if cfg!(target_os="macos"){active.take()}else{None};
                starters.spawn(async move {
                    if let Some(previous)=previous {previous.stop().await;}

                    let stream = LiveScreen::start(&change.settings).await;
                    (change.settings, Some(change.reply), stream)
                });
                continue;
            }
            Some(complete) = starters.join_next() => {
                let (next, reply, result) = complete?;
                match result {
                    Ok((screen, first)) => {
                        // A new helper has delivered a real access unit. Only now
                        // may we replace the old reader, even if the old screen is idle.
                        epoch+=1;
                        rate = FrameRateWindow::default();
                        settings = next;
                        active = Some(screen);
                        if let Some(reply) = reply { let _ = reply.send(Ok(())); }
                        first
                    }
                    Err(error) => {
                        if let Some(reply) = reply {
                            let _ = reply.send(Err(error));
                            if active.is_none() {
                                let restore=settings.clone();
                                starters.spawn(async move {let stream=LiveScreen::start(&restore).await;(restore,None,stream)});
                            }
                        }
                        continue;
                    }
                }
            }
            frame = async { active.as_mut().unwrap().frames.recv().await }, if active.is_some() => {
                if let Some(Ok(data)) = frame {
                    data
                } else {
                    active = None;
                    let reason=frame.and_then(Result::err).map_or_else(||"capture reader closed".into(),|e|e.to_string());
                    let _ = tx.try_send(json!({"event":"source_lost","display_id":settings.display,"reason":reason}));
                    retry.reset();
                    continue;
                }
            }
            _ = retry.tick(), if active.is_none() && starters.is_empty() => {
                // A removed display never authorizes sharing a different desktop.
                let same = settings.clone();
                starters.spawn(async move {
                    let stream = LiveScreen::start(&same).await;
                    (same, None, stream)
                });
                continue;
            }
        };
        let next_time = Instant::now();
        let capture_interval_ms = next_time.duration_since(last_sent).as_secs_f64() * 1000.;
        track
            .write(pt, data.bytes, next_time.duration_since(last_sent))
            .await?;
        last_sent = next_time;
        count += 1;
        let _ = tx.try_send(json!({"event":"sent.video","count":count,"capture_epoch":epoch,
            "source_sequence":data.source.map(|v|v.0),"source_pts_ns":data.source.map(|v|v.1),"pipe_pulled":data.pulled,
            "encode_ms":data.encode_ms,"capture_delivery_ms":data.capture_delivery_ms,"fps":rate.record(next_time),"width":data.dimensions.map(|v|v.0),"height":data.dimensions.map(|v|v.1),
            "source_interval_ms":capture_interval_ms,"packetize_send_ms":next_time.elapsed().as_secs_f64()*1000.}));
    }
}
async fn stream_video(
    track: Track,
    mut source: MotionSource,
    tx: mpsc::Sender<Value>,
) -> Result<()> {
    let pt = track.payload_type().await?;
    let start = Instant::now();
    let mut ticker = tokio::time::interval(Duration::from_nanos(1_000_000_000 / 60));
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut rate = FrameRateWindow::default();
    for n in 0.. {
        ticker.tick().await;
        let data = source.frame(n, start.elapsed()).await?;
        if !data.is_empty() {
            track
                .write(pt, data, Duration::from_nanos(16_666_667))
                .await?;
            tx.send(json!({"event":"sent.video","count":n+1,
                "fps":rate.record(Instant::now()),"width":WIDTH,"height":HEIGHT,
                "encode_ms":source.last_encode.map(|d|d.as_secs_f64()*1000.)}))
                .await?;
        }
    }
    Ok(())
}
pub async fn send_audio(track: Track, screen: bool, tx: mpsc::Sender<Value>) -> Result<()> {
    let pt = track.payload_type().await?;
    let mut enc = opus::Encoder::new(48000, opus::Channels::Mono, opus::Application::Audio)?;
    let mut ticker = tokio::time::interval(Duration::from_millis(20));
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut system = if screen {
        Some(ScreenSource::open(true, &CaptureSettings::default()).await?)
    } else {
        None
    };
    for n in 0u64.. {
        let pcm = if let Some(system) = system.as_mut() {
            let mut data = [0u8; 1920];
            system
                .out
                .as_mut()
                .context("screen audio closed")?
                .read_exact(&mut data)
                .await?;
            data.chunks_exact(2)
                .map(|b| i16::from_le_bytes([b[0], b[1]]))
                .collect()
        } else {
            ticker.tick().await;
            (0..960)
                .map(|i| {
                    (((n * 960 + i) as f64 * std::f64::consts::TAU * 440. / 48000.).sin() * 8000.)
                        as i16
                })
                .collect::<Vec<_>>()
        };
        let data = enc.encode_vec(&pcm, 1500)?;
        track.write(pt, data, Duration::from_millis(20)).await?;
        tx.send(json!({"event":"sent.audio","count":n+1})).await?;
    }
    Ok(())
}
pub async fn receive(
    pc: Arc<RtcEngine>,
    tx: mpsc::Sender<Value>,
    synthetic: bool,
    audio_allowed: bool,
    start: Instant,
    hevc: bool,
    mut dimensions: Vec<(u32, u32)>,
) -> Result<()> {
    dimensions.retain(|&(w, h)| desktop::native_raster(w, h));
    ensure!(!dimensions.is_empty(), "no negotiated video dimensions");
    let dimensions = Arc::new(dimensions);
    let mut readers = JoinSet::new();
    loop {
        tokio::select! {
            incoming=pc.next_track()=>{
                let track=incoming?;
                ensure!(audio_allowed || track.kind().await!=RtpCodecKind::Audio,"unexpected audio track");
                readers.spawn(read_track(track,tx.clone(),synthetic,start, dimensions.clone(),hevc));
            }
            Some(done)=readers.join_next()=>{done??;anyhow::bail!("RTP track ended");}
        }
    }
}
async fn read_track(
    track: Arc<dyn TrackRemote>,
    tx: mpsc::Sender<Value>,
    synthetic: bool,
    start: Instant,
    dimensions: Arc<Vec<(u32, u32)>>,
    hevc: bool,
) -> Result<()> {
    if track.kind().await == RtpCodecKind::Audio {
        return read_audio(track, tx).await;
    }
    // Poll the WebRTC driver's small packet queue continuously. Neither software
    // decode nor JPEG conversion may occupy this task or block the ICE runtime.
    // Up to 180 ms of decode jitter at 60 Hz. Older access units are
    // discarded by the decoder even when it has spare queue capacity.
    let (frames, input) = mpsc::channel(10);
    let (feedback, mut requests) = mpsc::channel(1);
    let submitted = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let (previews, work) = mpsc::channel(1);
    let mut workers = JoinSet::new();
    let stats = tx.clone();
    let remote = track.clone();
    let pli_count = submitted.clone();
    workers.spawn(async move {
        use rtc::rtcp::payload_feedbacks::picture_loss_indication::PictureLossIndication;
        let sender_ssrc = rand::random();
        let mut last = Instant::now() - Duration::from_secs(1);
        while let Some(media_ssrc) = requests.recv().await {
            if last.elapsed() >= Duration::from_millis(250) {
                remote
                    .write_rtcp(vec![Box::new(PictureLossIndication {
                        sender_ssrc,
                        media_ssrc,
                    })])
                    .await?;
                pli_count.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                last = Instant::now();
            }
        }
        Ok(())
    });
    workers.spawn(async move {
        #[cfg(any(unix, windows))] let mut input=input;
        #[cfg(any(unix, windows))] match native::connect(if hevc{2}else{1}).await {
            Ok(Some(socket))=>{
                let _=stats.try_send(json!({"event":"renderer","kind":"video","active":true,"transport":native::TRANSPORT}));
                let result=native::video(socket,&mut input,&stats,start,&dimensions,hevc).await;
                let _=stats.try_send(json!({"event":"renderer","kind":"video","active":false,"reason":"native renderer disconnected"}));
                if hevc {return result;}
            }
            Err(_) if !hevc=>{let _=stats.try_send(json!({"event":"renderer","kind":"video","active":false,"reason":"native renderer unavailable"}));}
            Err(e)=>return Err(e),
            Ok(None)=>{}
        }
        ensure!(!hevc,"CAPABILITY_UNAVAILABLE: HEVC requires native rendering");
        tokio::task::spawn_blocking(move ||decode_video(input,previews,stats,synthetic,start,&dimensions)).await?
    });
    workers.spawn_blocking(move || encode_previews(work, tx));
    tokio::select! {
        result=video_packets(track,frames,feedback,submitted,hevc)=>result,
        Some(done)=workers.join_next()=>{done??;anyhow::bail!("video worker ended")}
    }
}

async fn read_audio(track: Arc<dyn TrackRemote>, tx: mpsc::Sender<Value>) -> Result<()> {
    #[cfg(unix)]
    let mut sink = native::connect(3).await.ok().flatten();
    let mut decoder = opus::Decoder::new(48000, opus::Channels::Mono)?;
    let (mut packets, mut bytes, mut total) = (0u64, 0u64, 0usize);
    while let Some(event) = track.poll().await {
        let TrackRemoteEvent::OnRtpPacket(p) = event else {
            continue;
        };
        packets += 1;
        bytes += p.payload.len() as u64;
        let mut pcm = [0; 5760];
        let samples = decoder.decode(&p.payload, &mut pcm, false)?;
        total += samples;
        let pcm_le: Vec<u8> = pcm[..samples]
            .iter()
            .flat_map(|sample| sample.to_le_bytes())
            .collect();
        let forwarded = {
            #[cfg(unix)]
            {
                if let Some(ref mut socket) = sink {
                    if native::record(socket, p.header.timestamp, false, &pcm_le)
                        .await
                        .is_err()
                    {
                        sink = None;
                    }
                }
                sink.is_some()
            }
            #[cfg(not(unix))]
            {
                false
            }
        };
        if !forwarded {
            tx.send(json!({"event":"pcm","format":"s16le","channels":1,"rate":48000,"timestamp":p.header.timestamp,"data":STANDARD.encode(pcm_le)})).await?;
        }
        if packets == 1 || packets % 10 == 0 {
            tx.send(json!({"event":"audio","packets":packets,"samples":samples,"total_samples":total,"bytes":bytes,"peak":pcm[..samples].iter().map(|v|v.unsigned_abs()).max()})).await?;
        }
    }
    Ok(())
}

#[derive(Default, Clone, Copy)]
struct TransportStats {
    packets: u64,
    bytes: u64,
    packet_gaps: u64,
    queue_drops: u64,
    recovery_drops: u64,
    pli_requests: u64,
}
struct AccessUnit {
    data: Vec<u8>,
    timestamp: u32,
    received: Instant,
    idr: bool,
    stats: TransportStats,
}

/// Annex B emulation prevention excludes start codes within payload bytes. Stop
/// at the first VCL NAL to avoid scanning an entire 4K slice to classify it.
fn is_idr(data: &[u8], hevc: bool) -> bool {
    for i in 0..data.len().saturating_sub(3) {
        if data[i..i + 3] == [0, 0, 1] {
            if hevc {
                let typ = (data[i + 3] >> 1) & 63;
                if typ <= 31 {
                    return (16..=21).contains(&typ);
                }
                continue;
            }
            match data[i + 3] & 31 {
                5 => return true,
                1..=4 => return false,
                _ => {}
            }
        }
    }
    false
}
// RFC 7798 single-layer stream with no decoding-order field (sprop-max-don-diff=0).
// Sequence and timestamp discontinuities discard the enclosing access unit.
fn append_hevc_payload(out: &mut Vec<u8>, payload: &[u8]) -> Result<()> {
    const START: &[u8] = &[0, 0, 0, 1];
    ensure!(payload.len() >= 2, "short HEVC RTP packet");
    match (payload[0] >> 1) & 63 {
        0..=47 => {
            out.extend_from_slice(START);
            out.extend_from_slice(payload);
        }
        48 => {
            let mut remaining = &payload[2..];
            while !remaining.is_empty() {
                ensure!(remaining.len() >= 2, "short HEVC AP length");
                let size = usize::from(u16::from_be_bytes([remaining[0], remaining[1]]));
                remaining = &remaining[2..];
                ensure!(size >= 2 && size <= remaining.len(), "invalid HEVC AP unit");
                out.extend_from_slice(START);
                out.extend_from_slice(&remaining[..size]);
                remaining = &remaining[size..];
            }
        }
        49 => {
            ensure!(payload.len() > 3, "empty HEVC FU");
            let fu = payload[2];
            if fu & 0x80 != 0 {
                out.extend_from_slice(START);
                out.extend_from_slice(&[(payload[0] & 0x81) | ((fu & 0x3f) << 1), payload[1]]);
            } else {
                ensure!(!out.is_empty(), "missing HEVC FU start");
            }
            out.extend_from_slice(&payload[3..]);
        }
        _ => anyhow::bail!("unsupported HEVC packetization"),
    }
    Ok(())
}
async fn video_packets(
    track: Arc<dyn TrackRemote>,
    frames: mpsc::Sender<AccessUnit>,
    feedback: mpsc::Sender<u32>,
    submitted: Arc<std::sync::atomic::AtomicU64>,
    hevc: bool,
) -> Result<()> {
    let mut stats = TransportStats::default();
    let mut unpack = H264Packet::default();
    let mut access = Vec::new();
    let mut input_bytes = 0usize;
    let mut stream = None;
    let mut last_seq: Option<u16> = None;
    let mut timestamp = None;
    let mut damaged = false;
    let mut wait_for_idr = true;
    while let Some(event) = track.poll().await {
        let TrackRemoteEvent::OnRtpPacket(p) = event else {
            continue;
        };
        if stream != Some(p.header.ssrc) {
            ensure!(stream.is_none(), "unexpected video SSRC change");
            let mime = track
                .codec(p.header.ssrc)
                .await
                .context("RTP video codec missing")?
                .mime_type;
            ensure!(
                mime.eq_ignore_ascii_case(if hevc { "video/H265" } else { "video/H264" }),
                "RTP codec differs from signed session format"
            );
            stream = Some(p.header.ssrc);
        }
        stats.packets += 1;
        stats.bytes += p.payload.len() as u64;
        let seq = p.header.sequence_number;
        if let Some(last) = last_seq {
            let distance = seq.wrapping_sub(last);
            if distance == 0 || distance >= 0x8000 {
                continue;
            }
            if distance > 1 {
                stats.packet_gaps += u64::from(distance - 1);
                damaged = true;
                wait_for_idr = true;
                access.clear();
                unpack = H264Packet::default();
            }
        }
        last_seq = Some(seq);
        if timestamp != Some(p.header.timestamp) {
            input_bytes = 0;
        }
        input_bytes += p.payload.len();
        ensure!(input_bytes <= 8_000_000, "fragmented access unit limit");
        if timestamp != Some(p.header.timestamp) && !access.is_empty() {
            // A missing end marker forfeits any reference frames that follow.
            access.clear();
            unpack = H264Packet::default();
            wait_for_idr = true;
        }
        timestamp = Some(p.header.timestamp);
        if !damaged {
            if hevc {
                if append_hevc_payload(&mut access, &p.payload).is_err() {
                    access.clear();
                    damaged = true;
                    wait_for_idr = true;
                }
            } else {
                access.extend_from_slice(&unpack.depacketize(&p.payload)?);
            }
            ensure!(access.len() <= 8_000_000, "access unit limit");
        }
        if !p.header.marker {
            continue;
        }
        input_bytes = 0;
        if damaged {
            let _ = feedback.try_send(p.header.ssrc);
            damaged = false;
            stats.recovery_drops += 1;
            continue;
        }
        let data = std::mem::take(&mut access);
        let idr = is_idr(&data, hevc);
        if wait_for_idr && !idr {
            let _ = feedback.try_send(p.header.ssrc);
            stats.recovery_drops += 1;
            continue;
        }
        stats.pli_requests = submitted.load(std::sync::atomic::Ordering::Relaxed);
        let frame = AccessUnit {
            data,
            timestamp: p.header.timestamp,
            received: Instant::now(),
            idr,
            stats,
        };
        match frames.try_send(frame) {
            Ok(()) => wait_for_idr = false,
            Err(mpsc::error::TrySendError::Full(_)) => {
                let _ = feedback.try_send(p.header.ssrc);
                stats.queue_drops += 1;
                wait_for_idr = true;
            }
            Err(mpsc::error::TrySendError::Closed(_)) => anyhow::bail!("video decoder closed"),
        }
    }
    Ok(())
}
struct Preview {
    planes: [Vec<u8>; 3],
    dimensions: (usize, usize),
    strides: (usize, usize, usize),
    id: u64,
}
fn encode_previews(mut work: mpsc::Receiver<Preview>, output: mpsc::Sender<Value>) -> Result<()> {
    while let Some(frame) = work.blocking_recv() {
        // Scaling and color conversion run here with JPEG compression. Only
        // one pending image can own planes outside the decoder.
        let [y, u, v] = &frame.planes;
        let surface = YUVSlices::new((y, u, v), frame.dimensions, frame.strides);
        let (width, height, pixels) = preview_pixels(&surface);
        let id = frame.id;
        let mut jpeg = Vec::new();
        jpeg_encoder::Encoder::new(&mut jpeg, 65).encode(
            &pixels,
            width as u16,
            height as u16,
            jpeg_encoder::ColorType::Ycbcr,
        )?;
        let _=output.try_send(json!({"event":"preview","mime":"image/jpeg","width":width,"height":height,"frame_id":id,"data":STANDARD.encode(jpeg)}));
    }
    Ok(())
}
#[derive(Default)]
struct FrameRateWindow(std::collections::VecDeque<Instant>);

impl FrameRateWindow {
    fn record(&mut self, now: Instant) -> Option<f64> {
        self.0.push_back(now);
        while self
            .0
            .front()
            .is_some_and(|first| now.duration_since(*first) > Duration::from_secs(1))
        {
            self.0.pop_front();
        }
        let span = now.duration_since(*self.0.front()?).as_secs_f64();
        (span > 0.0).then(|| (self.0.len() - 1) as f64 / span)
    }
}

fn decode_video(
    mut input: mpsc::Receiver<AccessUnit>,
    previews: mpsc::Sender<Preview>,
    output: mpsc::Sender<Value>,
    synthetic: bool,
    start: Instant,
    dimensions: &[(u32, u32)],
) -> Result<()> {
    let mut decoder = Decoder::new()?;
    let opened = Instant::now();
    let mut first = None;
    let mut last_id = None;
    let mut decoded_frames = 0u64;
    let mut recent = FrameRateWindow::default();
    let mut previous_dimensions = None;
    let mut last_preview = opened - Duration::from_secs(1);
    let mut waiting = false;
    let mut stale_drops = 0u64;
    while let Some(frame) = input.blocking_recv() {
        if frame.received.elapsed() > Duration::from_millis(180) {
            waiting = true;
            stale_drops += 1;
            continue;
        }
        if waiting && !frame.idr {
            stale_drops += 1;
            continue;
        }
        waiting = false;
        let decode_start = Instant::now();
        let surface = match decoder.decode_access_unit(&frame.data) {
            Ok(Some(surface)) => surface,
            Ok(None) => continue,
            Err(_) => {
                waiting = true;
                continue;
            }
        };
        let decode_ms = decode_start.elapsed().as_secs_f64() * 1000.;
        let (width, height) = surface.dimensions();
        ensure!(
            dimensions.contains(&(width as u32, height as u32)),
            "unnegotiated decoded dimensions"
        );
        let pattern = synthetic && (width, height) == (WIDTH, HEIGHT);
        let bits = |row: usize, n: usize| {
            (0..n).fold(0u64, |v, i| {
                v | (u64::from(surface.y()[row * surface.strides().0 + i * 8 + 4] > 128) << i)
            })
        };
        let id = if pattern {
            bits(10, 24)
        } else {
            u64::from(frame.timestamp)
        };
        if last_id == Some(id) || (pattern && last_id.is_some_and(|old| id < old)) {
            continue;
        }
        last_id = Some(id);
        decoded_frames += 1;
        let now = Instant::now();
        if previous_dimensions != Some((width, height)) {
            previous_dimensions = Some((width, height));
            recent = FrameRateWindow::default();
        }
        let fps = recent.record(now);
        let initial = *first.get_or_insert(now);
        if decoded_frames == 1 || decoded_frames % 10 == 0 {
            let span = now.duration_since(initial).as_secs_f64();
            let stats = frame.stats;
            let _=output.try_send(json!({"event":"video","width":width,"height":height,"frames":decoded_frames,"frame_id":id,
                "source_ms":if pattern{Some(bits(34,32))}else{None},"first_frame_ms":initial.duration_since(start).as_secs_f64()*1000.,
                "fps":fps,"decode_ms":decode_ms,"lifetime_avg_fps":if span>0.{(decoded_frames-1) as f64/span}else{0.},
                "payload_bps":(stats.bytes as f64*8./now.duration_since(opened).as_secs_f64().max(0.001)) as u64,
                "rtp_packets":stats.packets,"packet_gaps":stats.packet_gaps,"queue_drops":stats.queue_drops,
                "recovery_drops":stats.recovery_drops,"stale_drops":stale_drops,"pli_requests":stats.pli_requests}));
        }
        if now.duration_since(last_preview) >= Duration::from_millis(250) {
            if let Ok(permit) = previews.try_reserve() {
                last_preview = now;
                permit.send(Preview {
                    planes: [
                        surface.y().to_vec(),
                        surface.u().to_vec(),
                        surface.v().to_vec(),
                    ],
                    dimensions: (width, height),
                    strides: surface.strides(),
                    id,
                });
            }
        }
    }
    Ok(())
}
/// Sample decoded YUV planes at preview resolution. The full-resolution decode
/// remains available to GPU renderers; JPEG never allocates a 4K RGB surface.
fn preview_pixels(yuv: &impl YUVSource) -> (usize, usize, Vec<u8>) {
    let (src_w, src_h) = yuv.dimensions();
    let width = src_w.min(960);
    let height = src_h * width / src_w;
    let (sy, su, sv) = yuv.strides();
    let mut pixels = Vec::with_capacity(width * height * 3);
    let (y_plane, u_plane, v_plane) = (yuv.y(), yuv.u(), yuv.v());
    for y in 0..height {
        let row = y * src_h / height;
        for x in 0..width {
            let col = x * src_w / width;
            pixels.extend_from_slice(&[
                jpeg_range(y_plane[row * sy + col], 219),
                jpeg_range(u_plane[row / 2 * su + col / 2], 224),
                jpeg_range(v_plane[row / 2 * sv + col / 2], 224),
            ]);
        }
    }
    (width, height, pixels)
}
fn jpeg_range(value: u8, range: u16) -> u8 {
    ((u16::from(value.saturating_sub(16)) * 255 + range / 2) / range).min(255) as u8
}
#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn legacy_and_high_receivers_agree_with_sent_rtp() -> Result<()> {
        use rd_rtc::{sdp_supports_high_video, RtcConfig, VideoLevels};
        for hevc in [false, true] {
            for (new_viewer, new_host) in [(false, true), (true, false), (true, true)] {
                let viewer = if new_viewer {
                    RtcEngine::with_video_levels(
                        RtcConfig::local(),
                        None,
                        &[true, false],
                        false,
                        VideoLevels::OfferBoth,
                    )
                    .await?
                } else {
                    RtcEngine::with_codecs(RtcConfig::local(), None, &[true, false]).await?
                };
                viewer.receive_media(false).await?;
                let offer = viewer.create_offer().await?;
                assert_eq!(sdp_supports_high_video(&offer, hevc), new_viewer);
                let high = new_host && sdp_supports_high_video(&offer, hevc);
                let host = if high {
                    RtcEngine::with_video_levels(
                        RtcConfig::local(),
                        None,
                        &[hevc],
                        false,
                        VideoLevels::High,
                    )
                    .await?
                } else {
                    RtcEngine::with_codecs(RtcConfig::local(), None, &[hevc]).await?
                };
                let video = Track::attach_codec(&host, Kind::Video, hevc).await?;
                let answer = host.accept_offer(&offer).await?;
                assert_eq!(
                    sdp_supports_high_video(&answer, hevc),
                    high,
                    "unexpected answer: {answer}"
                );
                viewer.accept_answer(&answer).await?;
                tokio::try_join!(host.wait_connected(), viewer.wait_connected())?;
                let pt = video.payload_type().await?;
                assert_eq!(
                    pt,
                    match (high, hevc) {
                        (true, false) => 106,
                        (true, true) => 108,
                        (false, false) => 102,
                        (false, true) => 104,
                    }
                );
                let unit = if hevc {
                    vec![0, 0, 0, 1, 0x26, 1, 0xab, 0xcd]
                } else {
                    vec![0, 0, 0, 1, 0x65, 0xab, 0xcd]
                };
                video.write(pt, unit, Duration::from_millis(16)).await?;
                tokio::time::timeout(Duration::from_secs(5), async {
                    let remote = viewer.next_track().await?;
                    while let Some(event) = remote.poll().await {
                        if let TrackRemoteEvent::OnRtpPacket(p) = event {
                            assert_eq!(p.header.payload_type, pt);
                            assert!(p.payload.ends_with(&[0xab, 0xcd]));
                            return Ok::<(), anyhow::Error>(());
                        }
                    }
                    anyhow::bail!("closed before media")
                })
                .await??;
                tokio::try_join!(host.close(), viewer.close())?;
            }
        }
        Ok(())
    }

    #[test]
    fn measured_frame_rate_needs_two_recent_samples() {
        let start = Instant::now();
        let mut rate = FrameRateWindow::default();
        assert_eq!(rate.record(start), None);
        assert_eq!(rate.record(start + Duration::from_millis(20)), Some(50.0));
        assert_eq!(rate.record(start + Duration::from_secs(2)), None);
    }

    #[tokio::test]
    async fn motion_source_round_trips_through_the_bundled_h264_codec() {
        let mut encoder = MotionSource::new().unwrap();
        let mut decoder = Decoder::new().unwrap();
        for sequence in [5, 6] {
            let frame = encoder
                .frame(sequence, Duration::from_millis(40 * sequence))
                .await
                .unwrap();
            let yuv = decoder
                .decode_access_unit(&frame)
                .unwrap()
                .expect("decoded video frame");
            assert_eq!(yuv.dimensions(), (WIDTH, HEIGHT));
            let row = &yuv.y()[10 * yuv.strides().0..];
            let decoded_sequence = (0..24).fold(0u64, |v, bit| {
                v | (u64::from(row[8 * bit + 4] > 128) << bit)
            });
            assert_eq!(decoded_sequence, sequence);
        }
    }

    #[test]
    fn hevc_aggregation_fragmentation_and_keyframe_detection() {
        let mut unit = vec![];
        append_hevc_payload(&mut unit, &[96, 1, 0, 3, 64, 1, 5, 0, 3, 66, 1, 7]).unwrap();
        append_hevc_payload(&mut unit, &[98, 1, 0x80 | 19, 17]).unwrap();
        append_hevc_payload(&mut unit, &[98, 1, 0x40 | 19, 18]).unwrap();
        assert_eq!(
            unit,
            [0, 0, 0, 1, 64, 1, 5, 0, 0, 0, 1, 66, 1, 7, 0, 0, 0, 1, 38, 1, 17, 18]
        );
        assert!(is_idr(&unit, true));
        assert!(!is_idr(&[0, 0, 1, 2, 1, 5], true));
        assert!(append_hevc_payload(&mut vec![], &[96, 1, 0, 45, 4]).is_err());
        assert!(append_hevc_payload(&mut vec![], &[98, 1, 19, 5]).is_err());
    }
    #[test]
    fn four_k_preview_is_bounded_and_expands_video_range() {
        let (w, h) = (3840, 2160);
        let mut planes = vec![128; w * h * 3 / 2];
        planes[..w * h].fill(16);
        planes[4] = 235;
        let (width, height, pixels) = preview_pixels(&YUVBuffer::from_vec(planes, w, h));
        assert_eq!((width, height), (960, 540));
        assert_eq!(pixels.len(), 960 * 540 * 3);
        assert_eq!(&pixels[..6], &[0, 128, 128, 255, 128, 128]);
    }
}
