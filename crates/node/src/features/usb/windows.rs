//! Windows locally chooses each export and owns its binding until the session ends.
use anyhow::{bail, ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use rd_usbip::{platform, wire::BusId};
use serde::Serialize;
use serde_json::json;
use std::{collections::BTreeMap, path::PathBuf, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::windows::named_pipe::{NamedPipeServer, ServerOptions},
    process::Command,
    time::timeout,
};
use uuid::Uuid;

#[derive(Default, Clone, Serialize)]
pub(super) struct Devices {
    pub export_binding: BTreeMap<String, &'static str>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    export_unavailable_reason: BTreeMap<String, &'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    export_error: Option<&'static str>,
    #[serde(skip)]
    identities: BTreeMap<String, String>,
}

impl Devices {
    pub(super) fn read(can_export: bool, installed: bool) -> Self {
        let mut devices = Self::default();
        if !can_export {
            devices.export_error = Some(if installed {
                "USB_EXPORT_SERVICE_OR_FIREWALL_UNAVAILABLE"
            } else {
                "USB_EXPORT_DRIVER_MISSING"
            });
        }
        let Ok(state) = platform::windows_export_state() else {
            return devices;
        };
        devices.merge(&state, can_export);
        devices
    }

    fn merge(&mut self, state: &serde_json::Value, can_export: bool) {
        for row in state["Devices"].as_array().into_iter().flatten() {
            let (Some(bus), Some(instance)) = (row["BusId"].as_str(), row["InstanceId"].as_str())
            else {
                continue;
            };
            let usable = bus
                .split_once('-')
                .is_some_and(|(a, b)| [a, b].iter().all(|v| v.parse::<u16>().is_ok_and(|n| n > 0)));
            let availability = if !usable || !can_export || row["ClientIPAddress"].is_string() {
                "unavailable"
            } else if row["PersistedGuid"].is_string() {
                "bound"
            } else {
                "can_bind"
            };
            if availability == "unavailable" {
                let reason = if !can_export {
                    "USB_EXPORT_UNAVAILABLE"
                } else if !usable {
                    "USB_INCOMPATIBLE_HUB"
                } else {
                    "USB_DEVICE_BUSY"
                };
                self.export_unavailable_reason
                    .insert(bus.to_owned(), reason);
            }
            self.export_binding.insert(bus.to_owned(), availability);
            self.identities.insert(bus.to_owned(), instance.to_owned());
        }
    }
    pub(super) async fn acquire(&self, bus: &BusId) -> Result<Lease> {
        let state = self
            .export_binding
            .get(bus.as_str())
            .context("USB_DEVICE_CHANGED")?;
        if let Some(reason) = self.export_unavailable_reason.get(bus.as_str()) {
            bail!("{reason}");
        }
        let instance = self
            .identities
            .get(bus.as_str())
            .context("USB_DEVICE_CHANGED")?;
        Lease::start(bus, instance, *state == "can_bind").await
    }
}

// The helper runs independently. Closing our pipe (including a node crash) releases
// its mutex and only the precise GUID that it created. The peer never sees this pipe.
pub(super) struct Lease(BufReader<NamedPipeServer>);
impl Lease {
    async fn start(bus: &BusId, instance: &str, bind: bool) -> Result<Self> {
        let name = format!("kiteclef-usb-{}", Uuid::new_v4());
        let server = ServerOptions::new()
            .first_pipe_instance(true)
            .reject_remote_clients(true)
            .create(format!(r"\\.\pipe\{name}"))?;
        let nonce = Uuid::new_v4().to_string();
        let data = STANDARD.encode(serde_json::to_vec(
            &json!({"pipe":name,"nonce":nonce,"bus":bus.as_str(),"instance":instance,"bind":bind}),
        )?);
        let script = format!(
            "$request='{data}'\n$tool=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'usbipd-win\\usbipd.exe'\n$verifyExport={{ & {{ {} }}\n{} }}\n{}",
            include_str!("../../../../usbip/src/windows/export-firewall.ps1"),
            include_str!("../../../../usbip/src/windows/export-service.ps1"),
            include_str!("windows-lease.ps1")
        );
        let encoded = STANDARD.encode(
            script
                .encode_utf16()
                .flat_map(u16::to_le_bytes)
                .collect::<Vec<_>>(),
        );
        let shell = PathBuf::from(std::env::var_os("SystemRoot").context("missing SystemRoot")?)
            .join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
        let mut cmd = Command::new(&shell);
        cmd.args(["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden"]);
        if bind {
            // UAC is local to the user who clicked Share. Existing bindings need no elevation.
            cmd.env("KITE_USB_GUARD",encoded).args(["-Command", r#"$ErrorActionPreference='Stop'; $p=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -WindowStyle Hidden -ArgumentList @('-NoProfile','-NonInteractive','-EncodedCommand',$env:KITE_USB_GUARD) -PassThru -Wait; exit $p.ExitCode"#]);
        } else {
            cmd.arg("-EncodedCommand").arg(encoded);
        }
        let mut child = cmd
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        let mut lease = Self(BufReader::new(server));
        // Finish before the desktop RPC deadline so late UAC consent cannot publish an offer.
        timeout(Duration::from_secs(25), async {
            tokio::select! {
                result=lease.0.get_ref().connect()=>result?,
                code=child.wait()=>bail!("USB_BIND_HELPER_EXITED: {} (check local UAC approval)", code?),
            }
            ensure!(lease.line().await? == nonce, "USB_BIND_HELPER_IDENTITY_MISMATCH");
            lease.0.get_mut().write_all(&[1]).await?;
            lease.expect("READY").await
        }).await.context("USB_BIND_APPROVAL_TIMEOUT")??;
        Ok(lease)
    }
    async fn line(&mut self) -> Result<String> {
        let mut bytes = Vec::new();
        (&mut self.0)
            .take(512)
            .read_until(b'\n', &mut bytes)
            .await?;
        ensure!(
            bytes.last() == Some(&b'\n'),
            "USB_BIND_HELPER_INVALID_REPLY"
        );
        Ok(std::str::from_utf8(&bytes)?.trim_end().to_owned())
    }

    async fn expect(&mut self, expected: &str) -> Result<()> {
        let message = self.line().await?;
        ensure!(message == expected, "USB binding helper: {message}");
        Ok(())
    }
    pub(super) async fn release(mut self) -> Result<()> {
        self.0.get_mut().write_all(&[0]).await?;
        timeout(Duration::from_secs(12), self.expect("RELEASED"))
            .await
            .context("USB_UNBIND_TIMEOUT")?
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_local_status_exposes_binding_and_omits_pnp_identifiers() {
        let mut devices = Devices::default();
        let state = json!({"Devices":[
            {"BusId":"2-1","InstanceId":"private-one","PersistedGuid":null},
            {"BusId":"2-2","InstanceId":"private-two","PersistedGuid":"known"},
            {"BusId":"2-3","InstanceId":"private-three","ClientIPAddress":"127.0.0.1"},
            {"BusId":"IncompatibleHub","InstanceId":"private-four"},
            {"BusId":null,"InstanceId":"unplugged"}
        ]});
        devices.merge(&state, true);
        let result = serde_json::to_value(&devices).unwrap();
        assert_eq!(
            result["export_binding"],
            json!({"2-1":"can_bind","2-2":"bound","2-3":"unavailable","IncompatibleHub":"unavailable"})
        );
        assert_eq!(
            result["export_unavailable_reason"]["2-3"],
            "USB_DEVICE_BUSY"
        );
        assert!(!result.to_string().contains("private-"));
        let mut unsafe_host = Devices::default();
        unsafe_host.merge(&state, false);
        assert!(unsafe_host
            .export_binding
            .values()
            .all(|v| *v == "unavailable"));
    }

    #[tokio::test]
    #[ignore = "requires installed usbipd-win with the effective loopback firewall rule"]
    async fn missing_device_fails_before_any_binding() {
        let bus: BusId = "249-249".parse().unwrap();
        assert!(!platform::windows_export_state().unwrap()["Devices"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["BusId"] == bus.as_str()));
        let Err(err) = Lease::start(&bus, "USB\\T119-ABSENT", false).await else {
            panic!("absent device acquired")
        };
        assert!(err.to_string().contains("USB_DEVICE_CHANGED"), "{err:#}");
    }
}
