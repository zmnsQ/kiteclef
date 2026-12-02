//! Wake-on-LAN magic packet builder and UDP sender.
//!
//! The packet is 6 x 0xFF followed by 16 repetitions of the 6-byte MAC.
//! Sending is allowed only to a locally configured target; callers must not
//! accept an arbitrary MAC/broadcast address from the network.

use std::net::SocketAddr;

use thiserror::Error;
use tokio::net::UdpSocket;

#[derive(Debug, Error)]
pub enum WolError {
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
    #[error("invalid MAC address")]
    InvalidMac,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WolTarget {
    pub mac: [u8; 6],
    pub broadcast: SocketAddr,
}

impl WolTarget {
    pub fn new(mac: [u8; 6], broadcast: SocketAddr) -> Self {
        Self { mac, broadcast }
    }
}

/// Build the 102-byte magic packet.
pub fn magic_packet(mac: [u8; 6]) -> [u8; 102] {
    let mut out = [0xFFu8; 102];
    for i in 0..16 {
        let off = 6 + i * 6;
        out[off..off + 6].copy_from_slice(&mac);
    }
    out
}

/// Bind a UDP socket and broadcast the magic packet.
pub async fn send_magic_packet(target: &WolTarget) -> Result<(), WolError> {
    let bind: SocketAddr = if target.broadcast.is_ipv4() {
        "0.0.0.0:0".parse().expect("ipv4 bind")
    } else {
        "[::]:0".parse().expect("ipv6 bind")
    };
    let socket = UdpSocket::bind(bind).await?;
    socket.set_broadcast(true)?;
    socket
        .send_to(&magic_packet(target.mac), target.broadcast)
        .await?;
    Ok(())
}
