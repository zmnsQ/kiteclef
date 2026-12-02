//! Multiplexed TCP forwarding on a mutually authenticated, paired TLS session.
//! Configure a matching rule ID on each end: one calls [Tunnel::listen], the
//! other [Tunnel::allow_target]. Either peer can listen, even simultaneously.
//! Each owner approves a specific local loopback listener or service.
//!
//! Wire format: TLS ALPN `rd.tunnel.v1`, then Yamux v0 over the TLS byte stream.
//! Each Yamux stream starts with an 8-byte big-endian rule ID. The recipient
//! replies with one status byte (0 ready, 1 unapproved, 2 connect failure).
//! Raw TCP bytes follow. Yamux provides stream IDs, flow-control windows, FIN
//! and RST. The TLS client owns odd stream IDs. Addresses never cross the wire.
use futures::future::poll_fn;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::task::Poll;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot, Semaphore};
use tokio::time::timeout;
use tokio_rustls::TlsStream;
use tokio_util::compat::{Compat, FuturesAsyncReadCompatExt, TokioAsyncReadCompatExt};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

pub const CHANNEL: &str = "rd.tunnel.v1";
const MAX_STREAMS: usize = 64;
const OPEN_TIMEOUT: Duration = Duration::from_secs(10);
const READY: u8 = 0;
const DENIED: u8 = 1;
const UNREACHABLE: u8 = 2;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Stats {
    pub active: u64,
    pub connections: u64,
    pub errors: u64,
    /// Payload bytes forwarded from this endpoint's TCP socket to the peer.
    pub uploaded: u64,
    pub downloaded: u64,
}

#[derive(Default)]
struct Counters {
    active: AtomicU64,
    connections: AtomicU64,
    errors: AtomicU64,
    uploaded: AtomicU64,
    downloaded: AtomicU64,
}

struct Active<'a>(&'a Counters);
impl Drop for Active<'_> {
    fn drop(&mut self) {
        self.0.active.fetch_sub(1, Ordering::Relaxed);
    }
}

#[derive(Clone, Copy)]
enum Socket {
    Listener(SocketAddr),
    Target(SocketAddr),
}

struct RuleState {
    socket: Socket,
    cancel: CancellationToken,
    tasks: TaskTracker,
    counts: Counters,
}

type Registry = Arc<Mutex<HashMap<u64, Arc<RuleState>>>>;
type Open = oneshot::Sender<yamux::Stream>;

pub struct Rule {
    id: u64,
    state: Arc<RuleState>,
    registry: Registry,
}

impl Rule {
    pub fn address(&self) -> SocketAddr {
        match self.state.socket {
            Socket::Listener(addr) | Socket::Target(addr) => addr,
        }
    }
    pub fn stats(&self) -> Stats {
        let c = &self.state.counts;
        Stats {
            active: c.active.load(Ordering::Relaxed),
            connections: c.connections.load(Ordering::Relaxed),
            errors: c.errors.load(Ordering::Relaxed),
            uploaded: c.uploaded.load(Ordering::Relaxed),
            downloaded: c.downloaded.load(Ordering::Relaxed),
        }
    }
    fn cancel(&self) {
        let mut rules = self.registry.lock().expect("rule registry lock");
        if rules
            .get(&self.id)
            .is_some_and(|r| Arc::ptr_eq(r, &self.state))
        {
            rules.remove(&self.id);
        }
        self.state.cancel.cancel();
        self.state.tasks.close();
    }
    /// Revoke this rule and wait for its listener and all in-flight copies to close.
    pub async fn stop(self) {
        self.stop_and_stats().await;
    }
    /// Final counters after the listener and both stream halves have stopped.
    pub async fn stop_and_stats(self) -> Stats {
        self.cancel();
        self.state.tasks.wait().await;
        self.stats()
    }
}

impl Drop for Rule {
    fn drop(&mut self) {
        self.cancel();
    }
}

pub struct Tunnel {
    registry: Registry,
    outgoing: mpsc::Sender<Open>,
    cancel: CancellationToken,
    tasks: TaskTracker,
    outgoing_slots: Arc<Semaphore>,
}

impl Tunnel {
    /// Use a completed TLS session configured with client authentication and ALPN.
    /// The expected peer leaf fingerprint comes from the application's pairing store.
    pub fn from_tls<T>(stream: TlsStream<T>, peer_sha256: [u8; 32]) -> io::Result<Self>
    where
        T: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
        let (_, tls) = stream.get_ref();
        let cert = tls.peer_certificates().and_then(|chain| chain.first());
        if tls.is_handshaking()
            || tls.alpn_protocol() != Some(CHANNEL.as_bytes())
            || cert
                .is_none_or(|cert| <[u8; 32]>::from(Sha256::digest(cert.as_ref())) != peer_sha256)
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "tunnel ALPN or paired TLS peer mismatch",
            ));
        }
        let mode = match &stream {
            TlsStream::Client(_) => yamux::Mode::Client,
            TlsStream::Server(_) => yamux::Mode::Server,
        };
        Ok(Self::open_stream(stream, mode))
    }

    /// In-process adapter for an ordered channel on a session that has
    /// authenticated both peers. The caller owns DTLS and session teardown.
    pub fn from_paired_datachannel(stream: tokio::io::DuplexStream, local_host: bool) -> Self {
        Self::open_stream(
            stream,
            if local_host {
                yamux::Mode::Server
            } else {
                yamux::Mode::Client
            },
        )
    }

    fn open_stream<T: AsyncRead + AsyncWrite + Unpin + Send + 'static>(
        stream: T,
        mode: yamux::Mode,
    ) -> Self {
        let mut config = yamux::Config::default();
        config
            .set_max_num_streams(MAX_STREAMS)
            .set_max_connection_receive_window(Some(MAX_STREAMS * yamux::DEFAULT_CREDIT as usize));
        let connection = yamux::Connection::new(stream.compat(), config, mode);
        let (outgoing, requests) = mpsc::channel(MAX_STREAMS);
        let registry = Registry::default();
        let cancel = CancellationToken::new();
        let tasks = TaskTracker::new();
        tasks.spawn(drive(
            connection,
            requests,
            registry.clone(),
            cancel.clone(),
            tasks.clone(),
        ));
        Self {
            registry,
            outgoing,
            cancel,
            tasks,
            outgoing_slots: Arc::new(Semaphore::new(MAX_STREAMS / 2)),
        }
    }

    fn register(&self, id: u64, socket: Socket) -> io::Result<Rule> {
        let mut registry = self.registry.lock().expect("rule registry lock");
        if self.cancel.is_cancelled() {
            return Err(io::ErrorKind::NotConnected.into());
        }
        if registry.contains_key(&id) {
            return Err(io::ErrorKind::AlreadyExists.into());
        }
        if let Socket::Target(addr) = socket {
            if !addr.ip().is_loopback() || addr.port() == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "expected an explicit loopback service port",
                ));
            }
        }
        let state = Arc::new(RuleState {
            socket,
            cancel: self.cancel.child_token(),
            tasks: TaskTracker::new(),
            counts: Counters::default(),
        });
        registry.insert(id, state.clone());
        Ok(Rule {
            id,
            state,
            registry: self.registry.clone(),
        })
    }

    pub fn allow_target(&self, id: u64, target: SocketAddr) -> io::Result<Rule> {
        self.register(id, Socket::Target(target))
    }

    pub async fn listen(&self, id: u64, bind: SocketAddr) -> io::Result<Rule> {
        if !bind.ip().is_loopback() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "expected a loopback listener",
            ));
        }
        let listener = TcpListener::bind(bind).await?;
        let rule = self.register(id, Socket::Listener(listener.local_addr()?))?;
        let state = rule.state.clone();
        let outgoing = self.outgoing.clone();
        let slots = self.outgoing_slots.clone();
        let tasks = self.tasks.clone();
        let listener_task = state.tasks.token();
        self.tasks.spawn(async move {
            let accept = async {
                loop {
                    let (tcp, _) = match listener.accept().await {
                        Ok(accepted) => accepted,
                        Err(_) => {
                            state.counts.errors.fetch_add(1, Ordering::Relaxed);
                            tokio::time::sleep(Duration::from_millis(50)).await;
                            continue;
                        }
                    };
                    let permit = slots
                        .clone()
                        .acquire_owned()
                        .await
                        .expect("slots remain open");
                    let state = state.clone();
                    let task = state.tasks.token();
                    let outgoing = outgoing.clone();
                    tasks.spawn(async move {
                        let (_permit, _task) = (permit, task);
                        let result = state
                            .cancel
                            .run_until_cancelled(async {
                                let stream =
                                    timeout(OPEN_TIMEOUT, start_outgoing(id, outgoing)).await??;
                                relay(tcp, stream, &state.counts).await
                            })
                            .await;
                        if matches!(result, Some(Err(_))) {
                            state.counts.errors.fetch_add(1, Ordering::Relaxed);
                        }
                    });
                }
            };
            state.cancel.run_until_cancelled(accept).await;
            // stop_and_stats waits on this token before the caller can rebind.
            drop(listener);
            drop(listener_task);
        });
        Ok(rule)
    }

    pub async fn disconnected(&self) {
        self.cancel.cancelled().await;
    }

    pub async fn shutdown(self) {
        self.cancel.cancel();
        self.tasks.close();
        self.tasks.wait().await;
    }
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        self.cancel.cancel();
    }
}

async fn start_outgoing(
    id: u64,
    outgoing: mpsc::Sender<Open>,
) -> io::Result<Compat<yamux::Stream>> {
    let (sender, receiver) = oneshot::channel();
    outgoing
        .send(sender)
        .await
        .map_err(|_| io::ErrorKind::NotConnected)?;
    let mut stream = receiver
        .await
        .map_err(|_| io::ErrorKind::NotConnected)?
        .compat();
    stream.write_u64(id).await?;
    stream.flush().await?;
    match stream.read_u8().await? {
        READY => Ok(stream),
        DENIED => Err(io::ErrorKind::PermissionDenied.into()),
        UNREACHABLE => Err(io::ErrorKind::ConnectionRefused.into()),
        _ => Err(io::ErrorKind::InvalidData.into()),
    }
}

async fn drive<T>(
    mut connection: yamux::Connection<T>,
    mut outgoing: mpsc::Receiver<Open>,
    registry: Registry,
    cancel: CancellationToken,
    tasks: TaskTracker,
) where
    T: futures::AsyncRead + futures::AsyncWrite + Unpin + Send + 'static,
{
    let mut pending: Option<Open> = None;
    let slots = Arc::new(Semaphore::new(MAX_STREAMS));
    let pump = async {
        loop {
            let inbound = poll_fn(|cx| {
                if pending.is_none() {
                    if let Poll::Ready(Some(request)) = outgoing.poll_recv(cx) {
                        pending = Some(request);
                    }
                }
                if pending.is_some() {
                    match connection.poll_new_outbound(cx) {
                        Poll::Ready(Ok(stream)) => {
                            let _ = pending
                                .take()
                                .expect("outbound request exists")
                                .send(stream);
                            cx.waker().wake_by_ref();
                        }
                        Poll::Ready(Err(_)) => return Poll::Ready(None),
                        Poll::Pending => {}
                    }
                }
                connection.poll_next_inbound(cx)
            })
            .await;
            let Some(Ok(stream)) = inbound else { break };
            if let Ok(permit) = slots.clone().try_acquire_owned() {
                let registry = registry.clone();
                let cancel = cancel.clone();
                tasks.spawn(async move {
                    let _permit = permit;
                    cancel
                        .run_until_cancelled(incoming(stream.compat(), registry))
                        .await;
                });
            }
        }
    };
    cancel.run_until_cancelled(pump).await;
    cancel.cancel();
}

async fn incoming(mut stream: Compat<yamux::Stream>, registry: Registry) -> io::Result<()> {
    let id = timeout(OPEN_TIMEOUT, stream.read_u64()).await??;
    // Register the task while holding the registry lock. Once stop() removes a
    // rule, its wait() can no longer miss a newly accepted stream.
    let target = {
        let registry = registry.lock().expect("rule registry lock");
        registry.get(&id).and_then(|state| match state.socket {
            Socket::Target(addr) => Some((state.clone(), addr, state.tasks.token())),
            _ => None,
        })
    };
    let Some((state, addr, _task)) = target else {
        stream.write_u8(DENIED).await?;
        return stream.shutdown().await;
    };
    let operation = async {
        let tcp = match timeout(OPEN_TIMEOUT, TcpStream::connect(addr)).await {
            Ok(Ok(socket)) => socket,
            _ => {
                stream.write_u8(UNREACHABLE).await?;
                stream.shutdown().await?;
                return Err(io::ErrorKind::ConnectionRefused.into());
            }
        };
        stream.write_u8(READY).await?;
        stream.flush().await?;
        relay(tcp, stream, &state.counts).await
    };
    if matches!(
        state.cancel.run_until_cancelled(operation).await,
        Some(Err(_))
    ) {
        state.counts.errors.fetch_add(1, Ordering::Relaxed);
    }
    Ok(())
}

async fn pump<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(
    mut input: R,
    mut output: W,
    bytes: &AtomicU64,
) -> io::Result<()> {
    let mut buf = [0; 16 * 1024];
    loop {
        let n = input.read(&mut buf).await?;
        if n == 0 {
            return output.shutdown().await;
        }
        let mut pending = &buf[..n];
        while !pending.is_empty() {
            let written = output.write(pending).await?;
            if written == 0 {
                return Err(io::ErrorKind::WriteZero.into());
            }
            bytes.fetch_add(written as u64, Ordering::Relaxed);
            pending = &pending[written..];
        }
        output.flush().await?;
    }
}

async fn relay(tcp: TcpStream, stream: Compat<yamux::Stream>, counts: &Counters) -> io::Result<()> {
    counts.active.fetch_add(1, Ordering::Relaxed);
    counts.connections.fetch_add(1, Ordering::Relaxed);
    let _active = Active(counts);
    let (tcp_read, tcp_write) = tcp.into_split();
    let (stream_read, stream_write) = tokio::io::split(stream);
    tokio::try_join!(
        pump(tcp_read, stream_write, &counts.uploaded),
        pump(stream_read, tcp_write, &counts.downloaded)
    )?;
    Ok(())
}
