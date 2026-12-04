//! Compatibility screen transport for an Android projection whose AVC encoder failed.
use super::{FrameRateWindow, Instant, RtcEngine};
use anyhow::{bail, ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use rd_rtc::PROJECTION;
use serde_json::{json, Value};
use std::sync::{
    atomic::{AtomicU8, Ordering},
    Arc,
};
use std::time::Duration;
use tokio::sync::mpsc;
use webrtc::data_channel::{DataChannel, DataChannelEvent};
use zune_core::{bytestream::ZCursor, options::DecoderOptions};
use zune_jpeg::JpegDecoder;

const RTP: u8 = 1;
const JPEG: u8 = 2;
const MAX_JPEG: usize = 48 * 1024;
const MAX_SIDE: usize = 1280;
const MAX_PIXELS: usize = 1280 * 720;
const INTERVAL: Duration = Duration::from_millis(250);

/// First complete RTP keyframe and the explicit fallback request race exactly once.
#[derive(Default)]
pub(super) struct Gate(AtomicU8);
impl Gate {
    pub(super) fn use_rtp(&self) -> bool {
        self.0
            .compare_exchange(0, RTP, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
            || self.0.load(Ordering::Acquire) == RTP
    }
    fn use_jpeg(&self) -> bool {
        self.0
            .compare_exchange(0, JPEG, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
    }
    pub(super) fn jpeg_active(&self) -> bool {
        self.0.load(Ordering::Acquire) == JPEG
    }
}

fn validate(bytes: &[u8], expected: u32) -> Result<(usize, usize)> {
    ensure!(
        (8..=4 + MAX_JPEG).contains(&bytes.len()),
        "invalid Android preview message size"
    );
    ensure!(
        u32::from_be_bytes(bytes[..4].try_into()?) == expected,
        "invalid Android preview sequence"
    );
    let data = &bytes[4..];
    ensure!(
        data.starts_with(&[0xff, 0xd8]) && data.ends_with(&[0xff, 0xd9]),
        "incomplete Android JPEG"
    );
    let limits = DecoderOptions::default()
        .set_strict_mode(true)
        .set_max_width(MAX_SIDE)
        .set_max_height(MAX_SIDE)
        .jpeg_set_max_scans(1);
    let mut decoder = JpegDecoder::new_with_options(ZCursor::new(data), limits);
    decoder
        .decode_headers()
        .context("invalid Android JPEG header")?;
    let (width, height) = decoder
        .dimensions()
        .context("missing Android JPEG dimensions")?;
    ensure!(
        width > 0
            && height > 0
            && width <= MAX_SIDE
            && height <= MAX_SIDE
            && width * height <= MAX_PIXELS,
        "Android preview exceeds pixel limit"
    );
    decoder.decode().context("invalid Android JPEG data")?;
    Ok((width, height))
}

async fn message(dc: &dyn DataChannel) -> Result<webrtc::data_channel::RTCDataChannelMessage> {
    loop {
        match dc.poll().await {
            Some(DataChannelEvent::OnMessage(msg)) => return Ok(msg),
            Some(DataChannelEvent::OnClose) | None => bail!("Android projection channel closed"),
            _ => {}
        }
    }
}

pub(super) async fn receive(
    pc: Arc<RtcEngine>,
    gate: Arc<Gate>,
    tx: mpsc::Sender<Value>,
    start: Instant,
) -> Result<()> {
    pc.create_extension_channel(PROJECTION).await?;
    let dc = pc.wait_channel(PROJECTION).await?;
    let msg = message(dc.as_ref()).await?;
    ensure!(
        msg.is_string && &msg.data[..] == b"start",
        "invalid Android projection start"
    );
    if !gate.use_jpeg() {
        dc.send_text("rtp-active").await?;
        // Keep the independent RTP/audio tasks alive after declining the optional channel.
        return std::future::pending().await;
    }
    dc.send_text("ok").await?;
    tx.send(json!({"event":"renderer","kind":"video","active":false,"transport":PROJECTION}))
        .await?;
    let mut expected = 1u32;
    let mut fps = FrameRateWindow::default();
    let mut previous = None;
    let mut first = None;
    loop {
        let msg = if expected == 1 {
            tokio::time::timeout(Duration::from_secs(8), message(dc.as_ref()))
                .await
                .context("Android projection did not produce its first JPEG")??
        } else {
            message(dc.as_ref()).await?
        };
        ensure!(
            !msg.is_string && msg.data.len() <= 4 + MAX_JPEG,
            "invalid Android projection message"
        );
        if let Some(last) = previous {
            // A conforming sender waits for this frame's ACK. While holding it,
            // watch for extra writes instead of queuing future screenshots.
            tokio::select! {
                biased;
                extra=message(dc.as_ref())=>{extra?;bail!("overlapping Android projection frames");}
                _=tokio::time::sleep_until(last+INTERVAL)=>{}
            }
        }
        let decoding = Instant::now();
        let (width, height) = validate(&msg.data, expected)?;
        let now = Instant::now();
        let decode_ms = now.duration_since(decoding).as_secs_f64() * 1000.;
        let first_ms =
            *first.get_or_insert_with(|| now.duration_since(start).as_secs_f64() * 1000.);
        let payload = &msg.data[4..];
        let preview = json!({"event":"preview","mime":"image/jpeg","transport":PROJECTION,"width":width,"height":height,
            "frame_id":expected,"data":STANDARD.encode(payload)});
        tx.send(preview).await?;
        tx.send(json!({"event":"video","transport":PROJECTION,"codec":"jpeg","width":width,"height":height,
            "frames":expected,"frame_id":expected,"fps":fps.record(now),"decode_ms":decode_ms,"first_frame_ms":first_ms})).await?;
        dc.send_text(&format!("ack:{expected}")).await?;
        previous = Some(tokio::time::Instant::now());
        expected = expected
            .checked_add(1)
            .context("Android projection sequence exhausted")?;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn frame(width: u16, height: u16) -> Vec<u8> {
        let mut packet = 1u32.to_be_bytes().to_vec();
        jpeg_encoder::Encoder::new(&mut packet, 65)
            .encode(
                &vec![128; width as usize * height as usize],
                width,
                height,
                jpeg_encoder::ColorType::Luma,
            )
            .unwrap();
        packet
    }
    #[test]
    fn verifies_jpeg_before_forwarding_and_bounds_both_axes_area_and_bytes() {
        let jpeg = frame(320, 180);
        assert_eq!(validate(&jpeg, 1).unwrap(), (320, 180));
        assert!(validate(&jpeg, 2).is_err());
        assert!(validate(&frame(1281, 10), 1).is_err());
        assert!(validate(&frame(1000, 1000), 1).is_err());
        assert!(validate(&jpeg[..jpeg.len() - 1], 1).is_err());
        assert!(validate(&vec![0; MAX_JPEG + 5], 1).is_err());
    }
    #[tokio::test]
    async fn android_offer_and_encrypted_jpeg_channel_deliver_a_single_validated_screen(
    ) -> Result<()> {
        use rd_rtc::{RtcConfig, VideoLevels};
        let viewer = Arc::new(
            RtcEngine::with_video_levels(
                RtcConfig::local(),
                None,
                &[false],
                false,
                VideoLevels::MobileReceive,
            )
            .await?,
        );
        let host = RtcEngine::new(RtcConfig::local()).await?;
        viewer.receive_media(false).await?;
        let offer = viewer.create_offer().await?;
        assert!(offer.contains("profile-level-id=42e01f"));
        assert!(!offer.contains("profile-level-id=42e034"));
        let answer = host.accept_offer(&offer).await?;
        viewer.accept_answer(&answer).await?;
        viewer.wait_connected().await?;
        host.wait_connected().await?;
        assert!(viewer.create_extension_channel(PROJECTION).await.is_err());
        let labels = vec![PROJECTION.into()];
        host.confirm_ready_channels(true, &labels).await?;
        viewer.confirm_ready_channels(false, &labels).await?;
        let (tx, mut events) = mpsc::channel(8);
        let gate = Arc::new(Gate::default());
        let worker = tokio::spawn(receive(viewer.clone(), gate.clone(), tx, Instant::now()));
        let deadline = Duration::from_secs(5);
        host.wait_channel_open(PROJECTION).await?;
        host.send_text(PROJECTION, "start").await?;
        assert_eq!(host.recv_text(PROJECTION, deadline).await?, "ok");
        assert!(gate.jpeg_active() && !gate.use_rtp());
        let mut frame = frame(320, 180);
        host.send_binary(PROJECTION, &frame).await?;
        assert_eq!(host.recv_text(PROJECTION, deadline).await?, "ack:1");
        let renderer = events.recv().await.unwrap();
        assert_eq!(renderer["transport"], PROJECTION);
        let preview = events.recv().await.unwrap();
        assert_eq!(preview["event"], "preview");
        assert_eq!(
            STANDARD.decode(preview["data"].as_str().unwrap())?,
            &frame[4..]
        );
        assert_eq!(events.recv().await.unwrap()["frames"], 1);
        frame[..4].copy_from_slice(&3u32.to_be_bytes());
        host.send_binary(PROJECTION, &frame).await?;
        assert!(tokio::time::timeout(deadline, worker).await??.is_err());
        host.close().await?;
        viewer.close().await?;
        Ok(())
    }
    #[tokio::test]
    async fn healthy_rtp_declines_fallback_and_keeps_decoding_after_optional_channel_close(
    ) -> Result<()> {
        use crate::{
            receive_tracks, stream_video, MotionSource, ReceiveVideo, RtpCodecKind, Track,
        };
        use rd_rtc::RtcConfig;
        let viewer = Arc::new(RtcEngine::new(RtcConfig::local()).await?);
        let host = RtcEngine::new(RtcConfig::local()).await?;
        viewer.receive_media(false).await?;
        let video = Track::attach(&host, RtpCodecKind::Video).await?;
        let offer = viewer.create_offer().await?;
        let answer = host.accept_offer(&offer).await?;
        viewer.accept_answer(&answer).await?;
        viewer.wait_connected().await?;
        host.wait_connected().await?;
        let labels = vec![PROJECTION.into()];
        host.confirm_ready_channels(true, &labels).await?;
        viewer.confirm_ready_channels(false, &labels).await?;
        let (tx, mut events) = mpsc::channel(32);
        let receiver = tokio::spawn(receive_tracks(
            viewer.clone(),
            tx,
            false,
            Instant::now(),
            ReceiveVideo {
                synthetic: true,
                hevc: false,
                projection_negotiated: true,
                dimensions: vec![(320, 180)],
            },
        ));
        let (_request, requests) = mpsc::channel(1);
        let (sent, mut sent_stats) = mpsc::channel(8);
        let sender = tokio::spawn(stream_video(video, MotionSource::new()?, requests, sent));
        let drain = tokio::spawn(async move { while sent_stats.recv().await.is_some() {} });
        let interval = Duration::from_secs(6);
        let next_preview = |mut events: mpsc::Receiver<Value>| async move {
            while let Some(event) = events.recv().await {
                ensure!(
                    event["transport"] != PROJECTION,
                    "fallback overwrote live RTP"
                );
                if event["event"] == "preview" {
                    return Ok((event["frame_id"].as_u64().context("frame id")?, events));
                }
            }
            bail!("RTP stopped")
        };
        let (first, returned) = tokio::time::timeout(interval, next_preview(events)).await??;
        events = returned;
        host.wait_channel_open(PROJECTION).await?;
        host.send_text(PROJECTION, "start").await?;
        assert_eq!(host.recv_text(PROJECTION, interval).await?, "rtp-active");
        host.wait_channel(PROJECTION).await?.close().await?;
        let (next, _) = tokio::time::timeout(interval, next_preview(events)).await??;
        assert!(next > first);
        sender.abort();
        receiver.abort();
        drain.abort();
        host.close().await?;
        viewer.close().await?;
        Ok(())
    }
    #[test]
    fn exactly_one_video_source_can_win() {
        let with_rtp = Gate::default();
        assert!(with_rtp.use_rtp() && with_rtp.use_rtp());
        assert!(!with_rtp.use_jpeg());
        let with_jpeg = Gate::default();
        assert!(with_jpeg.use_jpeg());
        assert!(!with_jpeg.use_rtp() && !with_jpeg.use_jpeg());
    }
}
