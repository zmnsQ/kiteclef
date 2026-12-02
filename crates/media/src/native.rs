//! Authenticated local media streams to the Flutter renderer.
use super::{AccessUnit, TransportStats};
use anyhow::{ensure, Context, Result};
use serde_json::{json, Value};
#[cfg(unix)]
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::{
    collections::VecDeque,
    path::PathBuf,
    time::{Duration, Instant},
};
#[cfg(windows)]
use tokio::net::windows::named_pipe::{ClientOptions, NamedPipeClient as Stream};
#[cfg(unix)]
use tokio::net::UnixStream as Stream;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::mpsc,
};

#[cfg(unix)]
pub(super) const TRANSPORT: &str = "uds";
#[cfg(windows)]
pub(super) const TRANSPORT: &str = "named_pipe";

struct Endpoint {
    path: PathBuf,
    token: [u8; 32],
}
impl Endpoint {
    fn configured() -> Option<Self> {
        #[cfg(unix)]
        let path = PathBuf::from(std::env::var_os("RD_NATIVE_MEDIA_SOCKET")?);
        #[cfg(windows)]
        let path = PathBuf::from(std::env::var_os("RD_NATIVE_MEDIA_PIPE")?);
        let raw = std::env::var("RD_NATIVE_MEDIA_TOKEN").ok()?;
        Self::from_parts(path, &raw)
    }
    fn from_parts(path: PathBuf, raw: &str) -> Option<Self> {
        #[cfg(unix)]
        if !path.is_absolute() {
            return None;
        }
        #[cfg(windows)]
        {
            let name = path.to_str()?;
            let suffix = name.strip_prefix(r"\\.\pipe\kiteclef-video-")?;
            if suffix.is_empty()
                || name.len() > 256
                || !suffix
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
            {
                return None;
            }
        }
        if raw.len() != 64 || !raw.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        let mut token = [0; 32];
        for (dst, pair) in token.iter_mut().zip(raw.as_bytes().chunks_exact(2)) {
            *dst = u8::from_str_radix(std::str::from_utf8(pair).ok()?, 16).ok()?;
        }
        Some(Self { path, token })
    }
}
pub(super) fn hevc_enabled() -> bool {
    Endpoint::configured().is_some() && std::env::var("RD_NATIVE_HEVC").as_deref() == Ok("1")
}
pub(super) async fn connect(kind: u8) -> Result<Option<Stream>> {
    #[cfg(windows)]
    ensure!(matches!(kind, 1 | 2), "Windows renderer only accepts video");
    let Some(endpoint) = Endpoint::configured() else {
        return Ok(None);
    };
    endpoint.connect(kind).await.map(Some)
}
impl Endpoint {
    #[cfg(unix)]
    async fn open(&self) -> Result<Stream> {
        let directory = tokio::fs::symlink_metadata(
            self.path
                .parent()
                .context("missing native media directory")?,
        )
        .await?;
        let file = tokio::fs::symlink_metadata(&self.path).await?;
        ensure!(
            directory.is_dir()
                && directory.mode() & 0o077 == 0
                && file.file_type().is_socket()
                && file.mode() & 0o077 == 0
                && directory.uid() == file.uid(),
            "native media socket must be private"
        );
        let socket = Stream::connect(&self.path).await?;
        ensure!(
            socket.peer_cred()?.uid() == directory.uid(),
            "unexpected native media peer"
        );
        Ok(socket)
    }
    #[cfg(windows)]
    async fn open(&self) -> Result<Stream> {
        loop {
            match ClientOptions::new().open(&self.path) {
                Ok(pipe) => return Ok(pipe),
                // ERROR_FILE_NOT_FOUND (server is starting), ERROR_PIPE_BUSY (previous client is closing).
                Err(e) if matches!(e.raw_os_error(), Some(2 | 231)) => {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                Err(e) => return Err(e.into()),
            }
        }
    }
    async fn connect(&self, kind: u8) -> Result<Stream> {
        tokio::time::timeout(Duration::from_secs(2), async {
            let mut socket = self.open().await?;
            let mut header = [0; 37];
            header[..4].copy_from_slice(b"RDM1");
            header[4..36].copy_from_slice(&self.token);
            header[36] = kind;
            socket.write_all(&header).await?;
            let mut ack = [0; 4];
            socket.read_exact(&mut ack).await?;
            ensure!(&ack == b"OKAY", "native renderer handshake rejected");
            Ok::<_, anyhow::Error>(socket)
        })
        .await
        .context("native renderer startup timeout")?
    }
}
pub(super) async fn record(
    w: &mut (impl AsyncWrite + Unpin),
    timestamp: u32,
    idr: bool,
    payload: &[u8],
) -> Result<()> {
    let len = u32::try_from(payload.len())?;
    let mut header = [0; 9];
    header[..4].copy_from_slice(&len.to_be_bytes());
    header[4..8].copy_from_slice(&timestamp.to_be_bytes());
    header[8] = u8::from(idr);
    tokio::time::timeout(Duration::from_millis(350), async {
        w.write_all(&header).await?;
        w.write_all(payload).await
    })
    .await
    .context("native renderer backpressure")??;
    Ok(())
}
struct Presentation {
    pending: VecDeque<(u32, TransportStats, Instant)>,
    recent: super::FrameRateWindow,
    dimensions: (u32, u32),
    frames: u64,
    first: Option<Instant>,
    opened: Instant,
}
impl Presentation {
    fn new() -> Self {
        Self {
            pending: VecDeque::with_capacity(128),
            recent: super::FrameRateWindow::default(),
            dimensions: (0, 0),
            frames: 0,
            first: None,
            opened: Instant::now(),
        }
    }
    fn submitted(&mut self, frame: AccessUnit) {
        if self.pending.len() == 128 {
            self.pending.pop_front();
        }
        self.pending
            .push_back((frame.timestamp, frame.stats, frame.received));
    }
    fn acknowledge(
        &mut self,
        ack: &[u8; 9],
        allowed: &[(u32, u32)],
        start: Instant,
        output: &mpsc::Sender<Value>,
        hevc: bool,
    ) -> Result<()> {
        ensure!(ack[0] == b'P', "invalid presentation ACK");
        let timestamp = u32::from_be_bytes(ack[1..5].try_into()?);
        let width = u32::from(u16::from_be_bytes(ack[5..7].try_into()?));
        let height = u32::from(u16::from_be_bytes(ack[7..9].try_into()?));
        ensure!(
            allowed.contains(&(width, height)),
            "native display dimensions outside invitation"
        );
        let Some(position) = self.pending.iter().position(|(id, _, _)| *id == timestamp) else {
            return Ok(());
        };
        let (_, stats, sent) = self.pending[position];
        self.pending.drain(..=position);
        let now = Instant::now();
        let first = *self.first.get_or_insert(now);
        self.frames += 1;
        if self.frames == 1 {
            let _ = output.try_send(json!({"event":"native_presented","frame_id":timestamp}));
        }
        if self.dimensions != (width, height) {
            self.dimensions = (width, height);
            self.recent = super::FrameRateWindow::default();
        }
        let fps = self.recent.record(now);
        if self.frames == 1 || self.frames % 10 == 0 {
            let uptime = now.duration_since(self.opened).as_secs_f64().max(0.001);
            let _=output.try_send(json!({
                "event":"video","renderer":"native","codec":if hevc {"hevc"} else {"h264"},
                "width":width,"height":height,"frames":self.frames,"frame_id":timestamp,
                "first_frame_ms":first.duration_since(start).as_secs_f64()*1000.0,
                "fps":fps,"decode_ms":null,"payload_bps":(stats.bytes as f64*8.0/uptime) as u64,
                "rtp_packets":stats.packets,"packet_gaps":stats.packet_gaps,"queue_drops":stats.queue_drops,
                "recovery_drops":stats.recovery_drops,"pli_requests":stats.pli_requests,
                "native_present_ms":now.duration_since(sent).as_secs_f64()*1000.0
            }));
        }
        Ok(())
    }
}
/// `read` is cancellation safe; advance a persistent cursor so partial feedback
/// can never be mistaken for a new ACK when RTP arrives concurrently.
pub(super) async fn video(
    socket: impl AsyncRead + AsyncWrite + Unpin,
    input: &mut mpsc::Receiver<AccessUnit>,
    output: &mpsc::Sender<Value>,
    start: Instant,
    dimensions: &[(u32, u32)],
    hevc: bool,
) -> Result<()> {
    let (mut read, mut write) = tokio::io::split(socket);
    let mut presentation = Presentation::new();
    let mut ack = [0u8; 9];
    let mut offset = 0;
    loop {
        tokio::select! {
            count=read.read(&mut ack[offset..])=>{
                let count=count?;
                ensure!(count>0,"native renderer disconnected");
                offset+=count;
                if offset==ack.len(){
                    presentation.acknowledge(&ack,dimensions,start,output,hevc)?;
                    offset=0;
                }
            }
            next=input.recv()=>{
                let frame=next.context("video RTP ended")?;
                record(&mut write,frame.timestamp,frame.idr,&frame.data).await?;
                presentation.submitted(frame);
            }
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(windows)]
    #[tokio::test]
    async fn local_windows_pipe_authenticates_and_moves_compressed_records() {
        use tokio::net::windows::named_pipe::ServerOptions;

        for kind in [1, 2] {
            let path = format!(r"\\.\pipe\kiteclef-video-{:032x}", rand::random::<u128>());
            let endpoint = Endpoint::from_parts(path.clone().into(), &"a5".repeat(32)).unwrap();
            let mut server = ServerOptions::new()
                .first_pipe_instance(true)
                .reject_remote_clients(true)
                .create(&path)
                .unwrap();
            let renderer = tokio::spawn(async move {
                server.connect().await.unwrap();
                let mut header = [0; 37];
                server.read_exact(&mut header).await.unwrap();
                assert_eq!(&header[..4], b"RDM1");
                assert_eq!(&header[4..36], &[0xa5; 32]);
                assert_eq!(header[36], kind);
                server.write_all(b"OKAY").await.unwrap();
                let nal = if kind == 1 {
                    [0x65, 0x77]
                } else {
                    [0x26, 0x01]
                };
                let mut unit = [0; 15];
                server.read_exact(&mut unit).await.unwrap();
                assert_eq!(&unit[..13], &[0, 0, 0, 6, 0, 0, 0, 42, 1, 0, 0, 0, 1]);
                assert_eq!(&unit[13..], &nal);
                server
                    .write_all(&[b'P', 0, 0, 0, 42, 1, 64, 0, 180])
                    .await
                    .unwrap();
                // Keep the pipe alive until the client has consumed the presentation ACK.
                let mut eof = [0; 1];
                let _ = server.read(&mut eof).await;
            });
            let pipe = endpoint.connect(kind).await.unwrap();
            let (feed, mut frames) = mpsc::channel(1);
            let (stats, mut events) = mpsc::channel(4);
            let task = tokio::spawn(async move {
                video(
                    pipe,
                    &mut frames,
                    &stats,
                    Instant::now(),
                    &[(320, 180)],
                    kind == 2,
                )
                .await
            });
            let mut data = vec![0, 0, 0, 1];
            data.extend(if kind == 1 {
                [0x65, 0x77]
            } else {
                [0x26, 0x01]
            });
            feed.send(AccessUnit {
                data,
                timestamp: 42,
                idr: true,
                received: Instant::now(),
                stats: TransportStats::default(),
            })
            .await
            .unwrap();
            tokio::time::timeout(Duration::from_secs(3), async {
                assert_eq!(events.recv().await.unwrap()["event"], "native_presented");
                let report = events.recv().await.unwrap();
                assert_eq!(report["renderer"], "native");
                assert_eq!(report["codec"], if kind == 1 { "h264" } else { "hevc" });
            })
            .await
            .unwrap();
            drop(feed);
            assert!(task.await.unwrap().is_err());
            renderer.await.unwrap();
        }
        assert!(connect(3).await.is_err());
    }

    #[cfg(windows)]
    #[test]
    fn windows_endpoint_rejects_nonlocal_or_malformed_names_and_tokens() {
        let token = "ab".repeat(32);
        for name in [
            r"\\other\pipe\kiteclef-video-id",
            r"\\.\pipe\kiteclef-video-",
            r"\\.\pipe\other",
            r"\\.\pipe\kiteclef-video-nested\pipe",
        ] {
            assert!(Endpoint::from_parts(name.into(), &token).is_none());
        }
        assert!(
            Endpoint::from_parts(r"\\.\pipe\kiteclef-video-test".into(), &"+a".repeat(32))
                .is_none()
        );
    }

    #[tokio::test]
    async fn partial_duplicate_and_unnegotiated_presentation() {
        let (viewer, mut renderer) = tokio::io::duplex(1024);
        let (feed, mut frames) = mpsc::channel(2);
        let (stats, mut events) = mpsc::channel(4);
        let job = tokio::spawn(async move {
            video(
                viewer,
                &mut frames,
                &stats,
                Instant::now(),
                &[(320, 180)],
                false,
            )
            .await
        });
        feed.send(AccessUnit {
            data: vec![1, 2, 3],
            timestamp: 99,
            idr: true,
            received: Instant::now(),
            stats: TransportStats::default(),
        })
        .await
        .unwrap();
        let mut sent = [0; 12];
        renderer.read_exact(&mut sent).await.unwrap();
        assert_eq!(sent, [0, 0, 0, 3, 0, 0, 0, 99, 1, 1, 2, 3]);
        let ack = [b'P', 0, 0, 0, 99, 1, 64, 0, 180];
        for b in ack {
            renderer.write_u8(b).await.unwrap();
        }
        assert_eq!(events.recv().await.unwrap()["event"], "native_presented");
        assert_eq!(events.recv().await.unwrap()["frames"], 1);
        renderer.write_all(&ack).await.unwrap();
        let mut invalid = ack;
        invalid[5] = 2;
        renderer.write_all(&invalid).await.unwrap();
        assert!(job.await.unwrap().is_err());
        assert!(events.try_recv().is_err());
    }
}
