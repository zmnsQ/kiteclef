//! Media engine contract aligned with protocol/v1/engine.schema.json.
//!
//! builtin.rtc is the native WebRTC engine; bridge.gamestream is the optional
//! Sunshine/Apollo + moonlight-common-c engine. The bridge skeleton reports
//! CAPABILITY_UNAVAILABLE until a pinned overlay and an authenticated host exist.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use std::time::Duration;
use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum MediaMode {
    #[serde(rename = "builtin.rtc")]
    BuiltinRtc,
    #[serde(rename = "bridge.gamestream")]
    BridgeGamestream,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Format {
    pub width: u16,
    pub height: u16,
    pub fps: u16,
    pub codec: String,
    pub chroma: String,
    pub depth: u8,
    pub hdr: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Bridge {
    pub transport: String,
    pub host_overlay_ip: String,
    pub host_overlay_public_key: String,
    pub viewer_overlay_public_key: String,
    pub gamestream_cert_sha256: String,
    pub app_id: i32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EngineStart {
    pub sid: Uuid,
    pub generation: u32,
    pub mode: MediaMode,
    pub format: Format,
    pub audio: bool,
    pub bridge: Option<Bridge>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EngineCapabilities {
    pub mode: MediaMode,
    pub available: bool,
    pub input_owner: String,
    pub formats: Vec<Format>,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EngineCommand {
    pub v: u8,
    pub sid: Uuid,
    pub generation: u32,
    pub r#type: String,
    pub payload: serde_json::Value,
}

#[derive(Debug, Error)]
pub enum EngineError {
    #[error("CAPABILITY_UNAVAILABLE: {0}")]
    CapabilityUnavailable(String),
    #[error("invalid state: {0}")]
    InvalidState(String),
}

pub type EngineResult<T> = std::result::Result<T, EngineError>;

#[async_trait]
pub trait MediaEngine: Send + Sync {
    fn mode(&self) -> MediaMode;

    async fn probe(&self) -> EngineResult<EngineCapabilities>;

    async fn start(&self, config: EngineStart) -> EngineResult<()>;

    async fn stop(&self) -> EngineResult<()>;
}

/// Native WebRTC engine skeleton. Real capture/encode is wired by native/media.
pub struct BuiltinRtcEngine {
    format: Format,
}

impl BuiltinRtcEngine {
    pub fn new(format: Format) -> Self {
        Self { format }
    }
}

#[async_trait]
impl MediaEngine for BuiltinRtcEngine {
    fn mode(&self) -> MediaMode {
        MediaMode::BuiltinRtc
    }

    async fn probe(&self) -> EngineResult<EngineCapabilities> {
        Ok(EngineCapabilities {
            mode: MediaMode::BuiltinRtc,
            available: true,
            input_owner: "builtin".to_string(),
            formats: vec![self.format.clone()],
            reason: None,
        })
    }

    async fn start(&self, config: EngineStart) -> EngineResult<()> {
        if config.mode != MediaMode::BuiltinRtc {
            return Err(EngineError::InvalidState("mode mismatch".into()));
        }
        Ok(())
    }

    async fn stop(&self) -> EngineResult<()> {
        Ok(())
    }
}

/// GameStream bridge skeleton. It must not silently fall back to public TURN.
pub struct BridgeGameStreamEngine;

#[derive(Debug, Default)]
pub struct BridgeDiscovery {
    pub port_open: bool,
    pub serverinfo: bool,
}
impl BridgeGameStreamEngine {
    pub async fn inspect_local() -> BridgeDiscovery {
        Self::discover().await.unwrap_or_default()
    }
    async fn discover() -> anyhow::Result<BridgeDiscovery> {
        // Only inspect a host-local Sunshine service. A reachable service alone cannot authorize the GameStream route.
        let port = std::env::var("RD_GAMESTREAM_PORT")
            .ok()
            .map(|s| s.parse::<u16>())
            .transpose()?
            .unwrap_or(47989);
        let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
        let listening = matches!(
            tokio::time::timeout(
                Duration::from_millis(200),
                tokio::net::TcpStream::connect(addr)
            )
            .await,
            Ok(Ok(_))
        );
        let compatible = if listening {
            let http = reqwest::Client::builder()
                .no_proxy()
                .redirect(reqwest::redirect::Policy::none())
                .timeout(Duration::from_millis(400))
                .build()?;
            match http.get(format!("http://{addr}/serverinfo")).send().await {
                Ok(mut resp) if resp.status().is_success() => {
                    let mut xml = Vec::new();
                    while let Some(chunk) = resp.chunk().await? {
                        if xml.len() + chunk.len() > 65536 {
                            break;
                        }
                        xml.extend_from_slice(&chunk);
                    }
                    let xml = String::from_utf8_lossy(&xml);
                    xml.contains("<root")
                        && xml.contains("<appversion>")
                        && xml.contains("<hostname>")
                }
                _ => false,
            }
        } else {
            false
        };
        Ok(BridgeDiscovery {
            port_open: listening,
            serverinfo: compatible,
        })
    }
}

#[async_trait]
impl MediaEngine for BridgeGameStreamEngine {
    fn mode(&self) -> MediaMode {
        MediaMode::BridgeGamestream
    }

    async fn probe(&self) -> EngineResult<EngineCapabilities> {
        let discovery = Self::inspect_local().await;
        Ok(EngineCapabilities {
            mode: MediaMode::BridgeGamestream,
            available: false,
            input_owner: "none".to_string(),
            formats: Vec::new(),
            reason: Some(if discovery.serverinfo {
                "GameStream discovered; paired certificate, pinned overlay and player required"
                    .into()
            } else {
                "CAPABILITY_UNAVAILABLE: no authenticated GameStream host".into()
            }),
        })
    }

    async fn start(&self, _config: EngineStart) -> EngineResult<()> {
        Err(EngineError::CapabilityUnavailable(
            "pinned overlay / authenticated Sunshine host not available".to_string(),
        ))
    }

    async fn stop(&self) -> EngineResult<()> {
        Ok(())
    }
}
