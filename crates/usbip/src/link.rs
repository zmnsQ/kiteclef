//! Multiplex USB/IP connections on one reliable ordered rd.usb.v1 channel.
//! Both peers can accept local driver connections and serve exports concurrently.
//! The signaling initiator uses Yamux client stream IDs and the answerer uses server IDs.
use crate::mount::{loopback, Session};
use std::{future::poll_fn, io, net::SocketAddr, sync::Arc, task::Poll};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpListener,
    task::JoinSet,
};
use tokio_util::compat::{FuturesAsyncReadCompatExt, TokioAsyncReadCompatExt};
pub use yamux::Mode;
use yamux::{Config, Connection, Stream};

const MAX_STREAMS: usize = 32;
enum NextStream {
    Local(Stream),
    Peer(Stream),
}

struct DisconnectOnExit(Arc<Session>);
impl Drop for DisconnectOnExit {
    fn drop(&mut self) {
        self.0.disconnect();
    }
}

/// Run until the authenticated transport ends or Session::disconnect() is called.
/// The caller supplies an already-bound loopback listener for native USB/IP clients.
/// The daemon address is also local and fixed for the lifetime of this session.
/// Each completed substream reports its own error without disrupting unrelated devices.
///
/// WebRTC integration concatenates ordered binary message payloads on read and
/// splits writes to the negotiated SCTP message size. USB/IP records may cross any
/// number of packets. Peer authentication and channel selection precede this call.
pub async fn serve<S>(
    session: Arc<Session>,
    transport: S,
    mode: Mode,
    local: TcpListener,
    daemon: SocketAddr,
    mut stream_error: impl FnMut(io::Error),
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    loopback(local.local_addr()?)?;
    loopback(daemon)?;
    let _on_exit = DisconnectOnExit(session.clone());
    let mut ended = session.disconnect_signal();
    let mut config = Config::default();
    config
        .set_max_num_streams(MAX_STREAMS)
        .set_max_connection_receive_window(Some(16 * 1024 * 1024));
    let mut conn = Connection::new(transport.compat(), config, mode);
    let mut pending = None;
    let mut jobs = JoinSet::new();
    let result = async {
    loop {
        let next = poll_fn(|cx| {
            if pending.is_some() {
                if let Poll::Ready(result) = conn.poll_new_outbound(cx) {
                    return Poll::Ready(result.map(|s| Some(NextStream::Local(s))));
                }
            }
            conn.poll_next_inbound(cx)
                .map(|event| event.transpose().map(|stream| stream.map(NextStream::Peer)))
        });
        tokio::select! {
            _ = ended.wait_for(|v| *v) => break,
            accepted = local.accept(), if pending.is_none() && jobs.len() < MAX_STREAMS => {
                let (driver, addr) = accepted?;
                loopback(addr)?;
                #[cfg(feature = "interop-tests")]
                eprintln!("USB interop: local driver accepted from {addr}");
                pending = Some(driver);
            }
            event = next => {
                let owner = session.clone();
                match event.map_err(io::Error::other)? {
                    Some(NextStream::Local(stream)) => {
                        let driver = pending.take().expect("outbound stream requested by a local driver");
                        #[cfg(feature = "interop-tests")]
                        eprintln!("USB interop: opened Yamux local stream");
                        jobs.spawn(async move {
                            #[cfg(feature = "interop-tests")]
                            eprintln!("USB interop: starting local USB/IP bridge");
                            let result = owner.import(driver, stream.compat()).await;
                            #[cfg(feature = "interop-tests")]
                            eprintln!("USB interop: local USB/IP bridge ended: {result:?}");
                            result
                        });
                    }
                    Some(NextStream::Peer(stream)) => {
                        #[cfg(feature = "interop-tests")]
                        eprintln!("USB interop: accepted Yamux peer stream");
                        jobs.spawn(async move { owner.export(stream.compat(), daemon).await });
                    }
                    None => break,
                }
            }
            Some(result) = jobs.join_next(), if !jobs.is_empty() => {
                if let Err(error) = result.map_err(io::Error::other)? {
                    #[cfg(feature = "interop-tests")]
                    eprintln!("USB interop: Yamux stream job failed: {error}");
                    stream_error(error);
                }
            }
        }
    }
    Ok(())
    }.await;
    session.disconnect();
    jobs.shutdown().await;
    result
}
