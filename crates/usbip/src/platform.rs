//! Local-only platform discovery and argv-based commands for installed USB/IP drivers.
use crate::{invalid, wire::BusId};
use std::{
    io,
    net::SocketAddr,
    path::{Path, PathBuf},
    process::Command,
};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalDevice {
    /// Native inventory identifier (bus ID, Windows PnP instance, or IOKit location).
    pub id: String,
    /// USB/IP addressing is available only when the platform can supply a bus ID.
    pub bus_id: Option<BusId>,
    pub name: String,
    pub vendor: Option<u16>,
    pub product: Option<u16>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Drivers {
    pub host_tool: Option<PathBuf>,
    pub client_tool: Option<PathBuf>,
    pub host_driver: bool,
    pub client_driver: bool,
    pub detail: &'static str,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum System {
    Linux,
    Windows,
    MacOS,
}
impl System {
    pub fn current() -> io::Result<Self> {
        match std::env::consts::OS {
            "linux" => Ok(Self::Linux),
            "windows" => Ok(Self::Windows),
            "macos" => Ok(Self::MacOS),
            _ => Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "unsupported USB platform",
            )),
        }
    }
}

fn program(name: &str) -> Option<PathBuf> {
    let mut dirs = Vec::new();
    if cfg!(windows) {
        if let Some(root) =
            std::env::var_os("ProgramW6432").or_else(|| std::env::var_os("ProgramFiles"))
        {
            dirs.push(PathBuf::from(&root).join("usbipd-win"));
            dirs.push(PathBuf::from(root).join("USBip"));
        }
    } else {
        dirs.extend(["/usr/sbin", "/usr/bin", "/sbin", "/bin"].map(PathBuf::from));
    }
    if let Some(path) = std::env::var_os("PATH") {
        dirs.extend(std::env::split_paths(&path).filter(|p| p.is_absolute()));
    }
    dirs.into_iter().map(|d| d.join(name)).find(|p| p.is_file())
}

/// Reports the local tools and whether their supporting drivers are available.
pub fn probe() -> io::Result<Drivers> {
    let drivers = match System::current()? {
        System::Linux => {
            let client = program("usbip");
            Drivers {
                host_tool: client.clone(),
                client_tool: client,
                host_driver: Path::new("/sys/bus/usb/drivers/usbip-host").is_dir(),
                client_driver: Path::new("/sys/bus/platform/drivers/vhci_hcd").is_dir(),
                detail: "Linux uses usbip-host and usbipd for export, vhci-hcd for import.",
            }
        }
        System::Windows => {
            let host = program("usbipd.exe");
            let client = program("usbip.exe");
            // The official service can be stopped while the state CLI still lists devices.
            let host_driver = host.is_some() && windows_export_service_running();
            let client_driver = client.as_ref().is_some_and(|p|
                Command::new(p).arg("port").output().is_ok_and(|o| o.status.success()));
            Drivers {
                host_tool: host, client_tool: client, host_driver, client_driver,
                detail: "usbipd-win exports bound devices. usbip-win2 imports through its UDE driver.",
            }
        }
        System::MacOS => Drivers {
            host_tool: None, client_tool: None, host_driver: false, client_driver: false,
            detail: "IOKit inventory is available. A macOS USB/IP host and virtual host-controller driver are unavailable in this adapter.",
        },
    };
    Ok(drivers)
}

fn windows_powershell() -> io::Result<PathBuf> {
    let root = std::env::var_os("SystemRoot")
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "SystemRoot unavailable"))?;
    Ok(PathBuf::from(root).join(r"System32\WindowsPowerShell\v1.0\powershell.exe"))
}

fn windows_export_service_running() -> bool {
    let Ok(shell) = windows_powershell() else {
        return false;
    };
    let script = "if ((Get-Service -Name usbipd -ErrorAction SilentlyContinue).Status -eq 'Running') { exit 0 } else { exit 1 }";
    Command::new(shell)
        .args(["-NoProfile", "-NonInteractive", "-Command", script])
        .output()
        .is_ok_and(|out| out.status.success())
}

pub fn enumerate() -> io::Result<Vec<LocalDevice>> {
    #[cfg(target_os = "macos")]
    {
        let plist = run(
            "/usr/sbin/ioreg",
            &["-a", "-r", "-c", "IOUSBHostDevice", "-d", "1"],
        )?;
        let tree = plist::Value::from_reader_xml(plist.as_slice()).map_err(io::Error::other)?;
        let mut devices = Vec::new();
        for node in tree
            .as_array()
            .ok_or_else(|| invalid("invalid IOKit device list"))?
        {
            let d = node
                .as_dictionary()
                .ok_or_else(|| invalid("invalid IOKit device"))?;
            let num = |key: &str| d.get(key).and_then(plist::Value::as_unsigned_integer);
            let Some(location) = num("locationID") else {
                continue;
            };
            let name = d
                .get("USB Product Name")
                .or_else(|| d.get("IORegistryEntryName"))
                .and_then(plist::Value::as_string)
                .unwrap_or("USB device");
            devices.push(LocalDevice {
                id: format!("{location:08x}"),
                bus_id: None,
                name: name.to_owned(),
                vendor: num("idVendor").and_then(|v| v.try_into().ok()),
                product: num("idProduct").and_then(|v| v.try_into().ok()),
            });
        }
        Ok(devices)
    }
    #[cfg(target_os = "linux")]
    {
        use std::fs;
        let mut devices = Vec::new();
        for entry in fs::read_dir("/sys/bus/usb/devices")? {
            let entry = entry?;
            let path = entry.path();
            let hex = |name: &str| {
                fs::read_to_string(path.join(name))
                    .ok()
                    .and_then(|s| u16::from_str_radix(s.trim(), 16).ok())
            };
            let (Some(vendor), Some(product)) = (hex("idVendor"), hex("idProduct")) else {
                continue;
            };
            let id = entry.file_name().to_string_lossy().into_owned();
            devices.push(LocalDevice {
                bus_id: id.parse().ok().filter(|_| !id.starts_with("usb")),
                id,
                name: fs::read_to_string(path.join("product"))
                    .unwrap_or_default()
                    .trim()
                    .to_owned(),
                vendor: Some(vendor),
                product: Some(product),
            });
        }
        Ok(devices)
    }
    #[cfg(target_os = "windows")]
    {
        if let Some(exe) = program("usbipd.exe") {
            return parse_windows(&run(exe, &["state"])?);
        }
        // Per-interface PnP children belong to the parent USB composite device.
        // Keep the native identifier for inventory but never use it as the USB/IP bus ID.
        let inventory = r#"
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$devices = @(Get-PnpDevice -PresentOnly | Where-Object {
    $_.InstanceId -like 'USB\VID_*' -and $_.InstanceId -notmatch '&MI_[0-9A-F]{2}\\'
} | Select-Object InstanceId,FriendlyName)
ConvertTo-Json -InputObject $devices -Compress
"#;
        parse_pnp(&run(
            windows_powershell()?,
            &["-NoProfile", "-NonInteractive", "-Command", inventory],
        )?)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "unsupported USB platform",
        ))
    }
}
#[cfg(any(test, target_os = "windows"))]
fn parse_windows(raw: &[u8]) -> io::Result<Vec<LocalDevice>> {
    let state: serde_json::Value = serde_json::from_slice(raw).map_err(io::Error::other)?;
    let rows = state["Devices"]
        .as_array()
        .ok_or_else(|| invalid("invalid usbipd state"))?;
    let mut devices = Vec::new();
    for row in rows {
        let Some(id) = row["BusId"].as_str() else {
            continue;
        }; // Disconnected persistent bindings have no bus ID.
        let bus_id = id.parse()?;
        devices.push(windows_device(
            id,
            Some(bus_id),
            row["InstanceId"].as_str().unwrap_or_default(),
            row["Description"].as_str(),
        ));
    }
    Ok(devices)
}

#[cfg(any(test, target_os = "windows"))]
fn parse_pnp(raw: &[u8]) -> io::Result<Vec<LocalDevice>> {
    let rows: Vec<serde_json::Value> = serde_json::from_slice(raw).map_err(io::Error::other)?;
    rows.iter()
        .map(|row| {
            let instance = row["InstanceId"]
                .as_str()
                .ok_or_else(|| invalid("PnP device has no instance ID"))?;
            Ok(windows_device(
                instance,
                None,
                instance,
                row["FriendlyName"].as_str(),
            ))
        })
        .collect()
}

#[cfg(any(test, target_os = "windows"))]
fn windows_device(
    id: &str,
    bus_id: Option<BusId>,
    instance: &str,
    name: Option<&str>,
) -> LocalDevice {
    let instance = instance.to_ascii_uppercase();
    let part = |label: &str| {
        instance
            .split_once(label)
            .and_then(|(_, v)| v.get(..4))
            .and_then(|v| u16::from_str_radix(v, 16).ok())
    };
    LocalDevice {
        id: id.to_owned(),
        bus_id,
        name: name.unwrap_or("USB device").to_owned(),
        vendor: part("VID_"),
        product: part("PID_"),
    }
}

fn run(path: impl AsRef<Path>, args: &[&str]) -> io::Result<Vec<u8>> {
    let out = Command::new(path.as_ref()).args(args).output()?;
    if !out.status.success() {
        return Err(io::Error::other(format!(
            "{} {} failed ({}): {}",
            path.as_ref().display(),
            args.join(" "),
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        )));
    }
    Ok(out.stdout)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    Bind(BusId),
    Unbind(BusId),
    Attach { loopback: SocketAddr, bus_id: BusId },
    Detach { port: u16 },
}
impl Action {
    /// Make a shell-free command for a locally chosen device and driver. Calling
    /// execute is a separate, explicit step and never installs a driver or elevates.
    pub fn arguments(&self, os: System) -> io::Result<Vec<String>> {
        if os == System::MacOS {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "no macOS USB/IP driver",
            ));
        }
        let args = match self {
            Self::Bind(id) | Self::Unbind(id) => {
                vec![
                    if matches!(self, Self::Bind(_)) {
                        "bind"
                    } else {
                        "unbind"
                    }
                    .to_owned(),
                    if os == System::Windows {
                        "--busid"
                    } else {
                        "-b"
                    }
                    .to_owned(),
                    id.to_string(),
                ]
            }
            Self::Attach { loopback, bus_id } => {
                if !loopback.ip().is_loopback()
                    || loopback.port() == 0
                    || (os == System::Windows && loopback.port() < 1024)
                {
                    return Err(invalid("expected a bound local USB bridge port"));
                }
                let mut args = vec![
                    "--tcp-port".into(),
                    loopback.port().to_string(),
                    "attach".into(),
                    "-r".into(),
                    loopback.ip().to_string(),
                    "-b".into(),
                    bus_id.to_string(),
                ];
                if os == System::Windows {
                    args.push("--once".into());
                }
                args
            }
            Self::Detach { port } => {
                if os == System::Windows && !(1..=255).contains(port) {
                    return Err(invalid("invalid USB host port"));
                }
                vec!["detach".into(), "-p".into(), port.to_string()]
            }
        };
        Ok(args)
    }

    pub fn execute(&self) -> io::Result<Vec<u8>> {
        let os = System::current()?;
        let args = self.arguments(os)?;
        let driver = probe()?;
        let exe = match self {
            Self::Bind(_) | Self::Unbind(_) => driver.host_tool,
            _ => driver.client_tool,
        }
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "required USB/IP tool missing"))?;
        run(exe, &args.iter().map(String::as_str).collect::<Vec<_>>())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn windows_inventory_skips_stale_bindings() {
        let devices=parse_windows(br#"{"Devices":[{"BusId":"1-3","InstanceId":"USB\\VID_2020&PID_11AA\\123","Description":"Reader"},{"BusId":null}]}"#).unwrap();
        assert_eq!(devices.len(), 1);
        assert_eq!(devices[0].product, Some(0x11aa));
    }
    #[test]
    fn unbound_pnp_inventory_has_no_usbip_bus_id() {
        let rows = parse_pnp(
            br#"[{"InstanceId":"USB\\VID_1234&PID_1111\\instance","FriendlyName":"Controller"}]"#,
        )
        .unwrap();
        assert_eq!(rows[0].bus_id, None);
        assert_eq!(rows[0].vendor, Some(0x1234));
        assert_eq!(rows[0].product, Some(0x1111));
    }

    #[test]
    fn commands_address_one_device_on_the_local_bridge() {
        let id: BusId = "2-4".parse().unwrap();
        let act = Action::Attach {
            bus_id: id.clone(),
            loopback: "127.0.0.1:43210".parse().unwrap(),
        };
        assert_eq!(
            act.arguments(System::Linux).unwrap(),
            [
                "--tcp-port",
                "43210",
                "attach",
                "-r",
                "127.0.0.1",
                "-b",
                "2-4"
            ]
        );
        assert!(act.arguments(System::MacOS).is_err());
        assert!(act
            .arguments(System::Windows)
            .unwrap()
            .contains(&"--once".to_owned()));
        assert!(Action::Attach {
            bus_id: id,
            loopback: "192.0.2.1:3240".parse().unwrap()
        }
        .arguments(System::Linux)
        .is_err());
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn real_iokit_inventory() {
        let devices = enumerate().unwrap();
        eprintln!("IOKit enumerated {} devices", devices.len());
        assert!(devices.iter().all(|d| !d.id.is_empty()));
        let drivers = probe().unwrap();
        assert!(!drivers.client_driver && !drivers.host_driver);
    }
}
