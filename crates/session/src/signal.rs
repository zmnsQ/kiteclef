//! WSS signaling client for the rd.v1 subprotocol.

use futures_util::{SinkExt, StreamExt};
use rd_identity::{
    verify_frame_with_store, DeviceKeypair, IdentityError, PinnedPeer, PinnedPeerStore,
};
use serde_json::Value;
use thiserror::Error;
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{
    connect_async_tls_with_config, Connector, MaybeTlsStream, WebSocketStream,
};

pub const SUBPROTOCOL: &str = "rd.v1";

#[derive(Debug, Error)]
pub enum SignalError {
    #[error("invalid TLS configuration")]
    Tls,
    #[error("server did not select rd.v1")]
    Subprotocol,
    #[error("websocket: {0}")]
    Ws(#[from] tokio_tungstenite::tungstenite::Error),
    #[error("http header: {0}")]
    Header(#[from] tokio_tungstenite::tungstenite::http::Error),
    #[error("invalid header value: {0}")]
    InvalidHeader(#[from] tokio_tungstenite::tungstenite::http::header::InvalidHeaderValue),
    #[error("json: {0}")]
    Json(#[from] serde_json::Error),
    #[error("identity: {0}")]
    Identity(#[from] IdentityError),
    #[error("connection closed")]
    Closed,
    #[error("unexpected binary frame")]
    Binary,
}

pub type Result<T> = std::result::Result<T, SignalError>;

pub struct SignalClient {
    ws: WebSocketStream<MaybeTlsStream<TcpStream>>,
}

impl SignalClient {
    /// Connect with Authorization: Bearer ticket and Sec-WebSocket-Protocol: rd.v1.
    pub async fn connect(url: &str, ticket: &str) -> Result<Self> {
        Self::connect_with_ca(url, ticket, None).await
    }

    pub async fn connect_with_ca(url: &str, ticket: &str, ca_der: Option<&[u8]>) -> Result<Self> {
        Self::open(url, ticket, ca_der, false).await
    }

    /// Advertise support for authenticated, per-session access revocation.
    /// Older control servers ignore the HTTP header and retain socket revocation.
    pub async fn connect_with_session_revocations(
        url: &str,
        ticket: &str,
        ca_der: Option<&[u8]>,
    ) -> Result<Self> {
        Self::open(url, ticket, ca_der, true).await
    }

    async fn open(
        url: &str,
        ticket: &str,
        ca_der: Option<&[u8]>,
        revocations: bool,
    ) -> Result<Self> {
        let mut roots =
            rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        if let Some(der) = ca_der {
            roots
                .add(der.to_vec().into())
                .map_err(|_| SignalError::Tls)?;
        }
        let config = rustls::ClientConfig::builder_with_provider(std::sync::Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .map_err(|_| SignalError::Tls)?
        .with_root_certificates(roots)
        .with_no_client_auth();
        let mut request = url.into_client_request()?;
        request.headers_mut().insert(
            "Authorization",
            HeaderValue::from_str(&format!("Bearer {ticket}"))?,
        );
        request.headers_mut().insert(
            "Sec-WebSocket-Protocol",
            HeaderValue::from_static(SUBPROTOCOL),
        );
        if revocations {
            request.headers_mut().insert(
                "Kiteclef-Session-Events",
                HeaderValue::from_static("revoke-v1"),
            );
        }
        let (ws, resp) = connect_async_tls_with_config(
            request,
            None,
            false,
            Some(Connector::Rustls(std::sync::Arc::new(config))),
        )
        .await?;
        if resp
            .headers()
            .get("Sec-WebSocket-Protocol")
            .and_then(|v| v.to_str().ok())
            != Some(SUBPROTOCOL)
        {
            return Err(SignalError::Subprotocol);
        }
        Ok(Self { ws })
    }

    pub async fn send_frame(&mut self, frame: &Value) -> Result<()> {
        self.ws
            .send(Message::Text(frame.to_string().into()))
            .await?;
        Ok(())
    }

    /// Sign and send an endpoint frame.
    pub async fn send_signed(&mut self, frame: &mut Value, key: &DeviceKeypair) -> Result<String> {
        let sig = key.sign_frame(frame)?;
        self.send_frame(frame).await?;
        Ok(sig)
    }

    pub async fn recv_frame(&mut self) -> Result<Value> {
        loop {
            match self.ws.next().await {
                None => return Err(SignalError::Closed),
                Some(Err(e)) => return Err(SignalError::Ws(e)),
                Some(Ok(Message::Text(text))) => {
                    return Ok(serde_json::from_str(text.as_str())?);
                }
                Some(Ok(Message::Binary(_))) => return Err(SignalError::Binary),
                Some(Ok(Message::Close(_))) => return Err(SignalError::Closed),
                Some(Ok(Message::Ping(payload))) => {
                    self.ws.send(Message::Pong(payload)).await?;
                }
                Some(Ok(_)) => {}
            }
        }
    }

    /// Receive a signed endpoint frame and verify it against the pinned store.
    pub async fn recv_verified(&mut self, store: &PinnedPeerStore) -> Result<(Value, PinnedPeer)> {
        let frame = self.recv_frame().await?;
        let peer = verify_frame_with_store(&frame, store)?;
        Ok((frame, peer))
    }

    pub async fn close(&mut self) -> Result<()> {
        self.ws.close(None).await?;
        Ok(())
    }
}
