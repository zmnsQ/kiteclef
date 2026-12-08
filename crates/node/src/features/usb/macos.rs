use anyhow::{ensure, Context, Result};
use rd_usbip::{platform, wire::BusId};
use serde_json::{json, Value};
use std::{
    io::{BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    path::{Path, PathBuf},
    time::Duration,
};
use uuid::Uuid;

/// A temporary permit in the packaged loopback exporter. Never mutates manual
/// binds; loss of the helper also loses every temporary permit.
pub(super) struct Lease {
    path: PathBuf,
    bus: BusId,
    owner: Uuid,
    pub(super) registry: u64,
    live: bool,
}

impl Lease {
    pub(super) async fn acquire(
        bus: BusId, vendor: u16, product: u16, registry: u64,
    ) -> Result<Self> {
        tokio::task::spawn_blocking(move || {
            let lease = Self {
                path: platform::mac_usbipd_state_dir()?.join("control.sock"),
                bus,
                owner: Uuid::new_v4(),
                registry,
                live: true,
            };
            // Construct the lease before sending: even an ambiguous reply or a
            // canceled spawn_blocking receiver drops it and releases only its UUID.
            request(&lease.path, json!({
                "command": "lease", "busid": lease.bus.as_str(),
                "owner": lease.owner, "vendor": vendor, "product": product, "registry": registry,
            }))?;
            Ok(lease)
        })
        .await?
    }

    fn release_sync(&mut self) -> Result<()> {
        if self.live {
            request(&self.path, json!({
                "command": "release", "busid": self.bus.as_str(), "owner": self.owner,
            }))?;
            self.live = false;
        }
        Ok(())
    }

    pub(super) async fn release(mut self) -> Result<()> {
        tokio::task::spawn_blocking(move || self.release_sync()).await?
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        let _ = self.release_sync();
    }
}

fn request(path: &Path, data: Value) -> Result<()> {
    let mut socket = UnixStream::connect(path).context("USB/IP helper control socket unavailable")?;
    let timeout = Some(Duration::from_secs(2));
    socket.set_read_timeout(timeout)?;
    socket.set_write_timeout(timeout)?;
    let mut data = serde_json::to_vec(&data)?;
    data.push(b'\n');
    socket.write_all(&data)?;
    let mut raw = Vec::new();
    BufReader::new(socket).take(1024).read_until(b'\n', &mut raw)?;
    ensure!(raw.last() == Some(&b'\n'), "invalid USB/IP helper response");
    let response: Value = serde_json::from_slice(&raw)?;
    ensure!(response["ok"] == true, "{}", response["error"].as_str().unwrap_or("USB_IP_BIND_FAILED"));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixListener;

    #[test]
    fn dropping_a_session_binding_sends_only_the_owned_release() {
        let path = std::env::temp_dir().join(format!("rd-usb-{}.sock", Uuid::new_v4()));
        let receiver = UnixListener::bind(&path).unwrap();
        let owner = Uuid::new_v4();
        let check = std::thread::spawn(move || {
            let (mut socket, _) = receiver.accept().unwrap();
            let mut line = String::new();
            BufReader::new(&mut socket).read_line(&mut line).unwrap();
            let request: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(request, json!({
                "command": "release", "busid": "1-1", "owner": owner,
            }));
            socket.write_all(b"{\"ok\":true,\"changed\":true}\n").unwrap();
        });
        drop(Lease { path: path.clone(), bus: "1-1".parse().unwrap(), owner, registry: 12, live: true });
        check.join().unwrap();
        std::fs::remove_file(path).unwrap();
    }
}
