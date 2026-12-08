//! Local-only platform discovery and argv-based commands for installed USB/IP drivers.
use crate::{invalid, wire::BusId};
#[cfg(target_os = "macos")]
use std::{
    fs::{self, OpenOptions},
    process::{Child, Stdio},
    sync::{Mutex, OnceLock},
    thread,
    time::{Duration, Instant},
};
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
    #[cfg(target_os = "macos")]
    pub registry_id: Option<u64>,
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
    #[cfg(target_os = "macos")]
    if name == "usbipd" {
        return bundled_mac_helper();
    }
    let mut dirs = Vec::new();
    if cfg!(windows) {
        if let Some(root) =
            std::env::var_os("ProgramW6432").or_else(|| std::env::var_os("ProgramFiles"))
        {
            dirs.push(PathBuf::from(&root).join("usbipd-win"));
            dirs.push(PathBuf::from(root).join("USBip"));
        }
    } else if cfg!(target_os = "macos") {
        dirs.extend(
            [
                "/opt/homebrew/bin",
                "/opt/homebrew/sbin",
                "/usr/local/bin",
                "/usr/local/sbin",
                "/usr/sbin",
                "/usr/bin",
                "/sbin",
                "/bin",
            ]
            .map(PathBuf::from),
        );
    } else {
        dirs.extend(["/usr/sbin", "/usr/bin", "/sbin", "/bin"].map(PathBuf::from));
    }
    if let Some(path) = std::env::var_os("PATH").filter(|_| !cfg!(windows)) {
        dirs.extend(std::env::split_paths(&path).filter(|p| p.is_absolute()));
    }
    dirs.into_iter()
        .filter(|d| d.is_absolute())
        .map(|d| d.join(name))
        .find(|p| p.is_file())
}

#[cfg(target_os = "macos")]
fn bundled_mac_helper() -> Option<PathBuf> {
    #[cfg(any(test, feature = "interop-tests"))]
    if let Some(path) = std::env::var_os("KITECLF_USBIPD_HELPER") {
        let path = PathBuf::from(path);
        return path.is_file().then_some(path);
    }
    mac_helper_for_executable(&std::env::current_exe().ok()?)
}

#[cfg(target_os = "macos")]
fn mac_helper_for_executable(executable: &Path) -> Option<PathBuf> {
    let executable = executable.canonicalize().ok()?;
    let dir = executable.parent()?;
    let contents = dir.parent()?;
    if !matches!(dir.file_name()?.to_str()?, "Helpers" | "MacOS")
        || contents.file_name()? != "Contents"
        || contents.parent()?.extension()? != "app"
    {
        return None;
    }
    let helper = contents.join("Helpers/usbipd");
    (helper.is_file() && helper.canonicalize().ok()? == helper).then_some(helper)
}

#[cfg(target_os = "macos")]
pub fn mac_usbipd_state_dir() -> io::Result<PathBuf> {
    if let Some(path) = std::env::var_os("USBIPD_STATE_DIR") {
        return Ok(PathBuf::from(path));
    }
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or_else(|| io::Error::other("HOME is not set; cannot locate Kiteclef USB state"))?;
    Ok(home.join("Library/Application Support/Kiteclef/USBIPD"))
}

/// A lease keeps Kiteclef's local-only macOS USB/IP host alive while USB sessions use it.
/// The embedded helper is started on demand and terminated when the last session releases it.
pub struct ExportDaemonLease {
    #[cfg(target_os = "macos")]
    active: bool,
}

#[cfg(target_os = "macos")]
struct SharedMacDaemon {
    child: Option<Child>,
    leases: usize,
}

#[cfg(target_os = "macos")]
static MAC_DAEMON: OnceLock<Mutex<Option<SharedMacDaemon>>> = OnceLock::new();

/// Start or lease the packaged loopback-only USB/IP helper on macOS. Other platforms
/// return a no-op lease because their drivers are managed by the operating system.
pub fn acquire_export_daemon() -> io::Result<ExportDaemonLease> {
    #[cfg(target_os = "macos")]
    {
        acquire_mac_export_daemon()?;
        Ok(ExportDaemonLease { active: true })
    }
    #[cfg(not(target_os = "macos"))]
    Ok(ExportDaemonLease {})
}

#[cfg(target_os = "macos")]
fn acquire_mac_export_daemon() -> io::Result<()> {
    let state = MAC_DAEMON.get_or_init(|| Mutex::new(None));
    let mut shared = state
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Some(current) = shared.as_mut() {
        if let Some(child) = current.child.as_mut() {
            if let Some(status) = child.try_wait()? {
                *shared = None;
                return Err(io::Error::other(format!(
                    "Kiteclef USB/IP helper exited unexpectedly ({status})"
                )));
            }
        }
        current.leases += 1;
        return Ok(());
    }

    let listing = mac_listener_listing(3240);
    if listing.lines().nth(1).is_some() {
        return Err(io::Error::new(
            io::ErrorKind::AddrInUse,
            "USB/IP port 3240 is already occupied; refusing to adopt or stop another process's listener",
        ));
    }

    let helper = bundled_mac_helper().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::NotFound,
            "Kiteclef's bundled macOS USB/IP helper is missing; rebuild or reinstall the app",
        )
    })?;
    let state_dir = mac_usbipd_state_dir()?;
    fs::create_dir_all(&state_dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&state_dir, fs::Permissions::from_mode(0o700))?;
    }
    let log = OpenOptions::new()
        .create(true)
        .append(true)
        .open(state_dir.join("usbipd.log"))?;
    let mut child = Command::new(&helper)
        .args(["daemon", "--foreground"])
        .env("USBIPD_STATE_DIR", &state_dir)
        .env("USBIPD_LOG_LEVEL", "warning")
        .stdin(Stdio::null())
        .stdout(Stdio::from(log.try_clone()?))
        .stderr(Stdio::from(log))
        .spawn()?;

    let deadline = Instant::now() + Duration::from_secs(4);
    loop {
        if let Some(status) = child.try_wait()? {
            return Err(io::Error::other(format!(
                "Kiteclef could not start its local USB/IP service ({status}); see {}",
                state_dir.join("usbipd.log").display()
            )));
        }
        let listing = mac_listener_listing(3240);
        if has_loopback_listener(&listing, "usbipd", 3240) {
            *shared = Some(SharedMacDaemon {
                child: Some(child),
                leases: 1,
            });
            return Ok(());
        }
        if Instant::now() >= deadline {
            stop_child(&mut child);
            return Err(io::Error::new(
                io::ErrorKind::AddrNotAvailable,
                format!(
                    "Kiteclef USB/IP helper did not become ready on 127.0.0.1:3240; see {}",
                    state_dir.join("usbipd.log").display()
                ),
            ));
        }
        thread::sleep(Duration::from_millis(50));
    }
}

#[cfg(target_os = "macos")]
fn stop_child(child: &mut Child) {
    if child.try_wait().ok().flatten().is_some() {
        return;
    }
    let _ = Command::new("/bin/kill")
        .args(["-TERM", &child.id().to_string()])
        .status(); // SIGTERM lets usbipd remove its control socket.
    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        if child.try_wait().ok().flatten().is_some() {
            return;
        }
        thread::sleep(Duration::from_millis(25));
    }
    let _ = child.kill();
    let _ = child.wait();
}

#[cfg(target_os = "macos")]
impl Drop for ExportDaemonLease {
    fn drop(&mut self) {
        if !self.active {
            return;
        }
        let state = MAC_DAEMON.get_or_init(|| Mutex::new(None));
        let mut shared = state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let Some(current) = shared.as_mut() else {
            return;
        };
        current.leases = current.leases.saturating_sub(1);
        if current.leases > 0 {
            return;
        }
        if let Some(mut child) = current.child.take() {
            stop_child(&mut child);
        }
        *shared = None;
    }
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
            let host_driver = host.is_some() && windows_export_ready().is_ok();
            let client_driver = client.as_ref().is_some_and(|p| {
                Command::new(p)
                    .arg("port")
                    .output()
                    .is_ok_and(|o| o.status.success())
            });
            Drivers {
                host_tool: host,
                client_tool: client,
                host_driver,
                client_driver,
                detail:
                    "usbipd-win exports bound devices. usbip-win2 imports through its UDE driver.",
            }
        }
        System::MacOS => {
            let host = program("usbipd");
            let loopback_listener = mac_loopback_listener(3240);
            let host_driver = host.is_some() && loopback_listener;
            let detail = if host.is_none() {
                "The bundled Contents/Helpers/usbipd is missing or invalid; reinstall the app for macOS export. Import needs Apple's managed com.apple.developer.usb.host-controller-interface entitlement and matching provisioning profile."
            } else if !loopback_listener {
                "usbipd was found, but no IPv4/IPv6 loopback-only USB/IP listener is active on port 3240; an all-interface listener is rejected. Import still needs Apple's managed virtual-controller entitlement and profile."
            } else {
                "macOS export is available through the loopback USB/IP helper for interfaces the system does not own. System-owned interfaces require Apple-approved DriverKit USB transport entitlements. Import needs the separate virtual-controller entitlement and profile."
            };
            Drivers {
                host_tool: host,
                client_tool: None,
                host_driver,
                client_driver: false,
                detail,
            }
        }
    };
    Ok(drivers)
}

fn windows_powershell() -> io::Result<PathBuf> {
    let root = std::env::var_os("SystemRoot")
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "SystemRoot unavailable"))?;
    Ok(PathBuf::from(root).join(r"System32\WindowsPowerShell\v1.0\powershell.exe"))
}

/// The node also calls this immediately before each physical export.
pub fn windows_export_ready() -> io::Result<()> {
    let check = format!(
        "$ErrorActionPreference='Stop'; $env:PSModulePath=Join-Path $PSHOME 'Modules'; & {{ {} }}\n{}",
        include_str!("windows/export-firewall.ps1"),
        include_str!("windows/export-service.ps1"),
    );
    run(
        windows_powershell()?,
        &["-NoProfile", "-NonInteractive", "-Command", &check],
    )?;
    Ok(())
}

/// Read the authoritative Windows management state without changing any binding.
pub fn windows_export_state() -> io::Result<serde_json::Value> {
    let exe = program("usbipd.exe").ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::NotFound,
            "usbipd-win is not installed in Program Files",
        )
    })?;
    let bytes = run(exe, &["state"])?;
    serde_json::from_slice(bytes.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(&bytes))
        .map_err(io::Error::other)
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
                registry_id: num("IORegistryEntryID"),
                bus_id: mac_bus_id(location),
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

/// usbipd-mac derives USB/IP bus IDs from the IORegistry location path:
/// the high byte is the controller and each following nibble is a hub port.
/// This preserves the complete hub path and does not open or claim the device.
fn mac_bus_id(location: u64) -> Option<BusId> {
    let bus = (location >> 24) & 0xff;
    let mut ports = (0..=5)
        .rev()
        .map(|n| (location >> (n * 4)) & 0xf)
        .collect::<Vec<_>>();
    while ports.last() == Some(&0) {
        ports.pop();
    }
    let path = if ports.is_empty() {
        "0".to_owned()
    } else {
        ports
            .into_iter()
            .map(|port| port.to_string())
            .collect::<Vec<_>>()
            .join(".")
    };
    format!("{bus}-{path}").parse().ok()
}

fn mac_listener_listing(port: u16) -> String {
    let output = Command::new("/usr/sbin/lsof")
        .args(["-nP", &format!("-iTCP:{port}"), "-sTCP:LISTEN"])
        .output();
    output
        .ok()
        .filter(|out| out.status.success())
        .and_then(|out| String::from_utf8(out.stdout).ok())
        .unwrap_or_default()
}

fn mac_loopback_listener(port: u16) -> bool {
    let listing = mac_listener_listing(port);
    has_loopback_listener(&listing, "usbipd", port)
}

fn has_loopback_listener(listing: &str, command: &str, port: u16) -> bool {
    let v4 = format!("127.0.0.1:{port}");
    let v6 = format!("[::1]:{port}");
    let rows: Vec<_> = listing.lines().skip(1).collect();
    !rows.is_empty()
        && rows.iter().all(|line| {
            let mut fields = line.split_whitespace();
            fields.next() == Some(command) && fields.any(|field| field == v4 || field == v6)
        })
}
#[cfg(any(test, target_os = "windows"))]
fn parse_windows(raw: &[u8]) -> io::Result<Vec<LocalDevice>> {
    let state: serde_json::Value =
        serde_json::from_slice(raw.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(raw))
            .map_err(io::Error::other)?;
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
        #[cfg(target_os = "macos")]
        registry_id: None,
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
        if os == System::MacOS && matches!(self, Self::Attach { .. } | Self::Detach { .. }) {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "CAPABILITY_UNAVAILABLE: macOS USB/IP import requires Apple's managed com.apple.developer.usb.host-controller-interface entitlement and a matching provisioning profile",
            ));
        }
        let args = match self {
            Self::Bind(id) | Self::Unbind(id) => {
                let command = if matches!(self, Self::Bind(_)) {
                    "bind"
                } else {
                    "unbind"
                }
                .to_owned();
                if os == System::MacOS {
                    vec![command, id.to_string()]
                } else {
                    vec![
                        command,
                        if os == System::Windows {
                            "--busid"
                        } else {
                            "-b"
                        }
                        .to_owned(),
                        id.to_string(),
                    ]
                }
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
        if os == System::Windows && matches!(self, Self::Bind(_)) && !driver.host_driver {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "USB export requires the protected local usbipd service",
            ));
        }
        let exe = match self {
            Self::Bind(_) | Self::Unbind(_) => driver.host_tool,
            _ => driver.client_tool,
        }
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "required USB/IP tool missing"))?;
        run(exe, &args.iter().map(String::as_str).collect::<Vec<_>>())
    }
}

#[cfg(test)]
mod mac_tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[test]
    fn resolves_usbipd_only_inside_the_running_app() {
        use std::os::unix::fs::symlink;
        let root = std::env::temp_dir()
            .canonicalize()
            .unwrap()
            .join(format!("kiteclef-bundle-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let helpers = root.join("Fixture.app/Contents/Helpers");
        fs::create_dir_all(&helpers).unwrap();
        let node = helpers.join("rd-host");
        fs::write(&node, []).unwrap();
        let outside = root.join("usbipd");
        fs::write(&outside, []).unwrap();
        assert_eq!(mac_helper_for_executable(&node), None);
        let packaged = helpers.join("usbipd");
        symlink(&outside, &packaged).unwrap();
        assert_eq!(mac_helper_for_executable(&node), None);
        fs::remove_file(&packaged).unwrap();
        fs::write(&packaged, []).unwrap();
        assert_eq!(mac_helper_for_executable(&node), Some(packaged));
        assert_eq!(mac_helper_for_executable(&outside), None);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn mac_iokit_location_maps_to_full_usbip_bus_path() {
        assert_eq!(mac_bus_id(0x0113_0000).unwrap().as_str(), "1-1.3");
        assert_eq!(mac_bus_id(0x0112_0300).unwrap().as_str(), "1-1.2.0.3");
    }

    #[test]
    fn mac_export_requires_a_loopback_only_usbip_listener() {
        assert!(has_loopback_listener(
            "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nusbipd 10 root 9u IPv4 0x 0t0 TCP 127.0.0.1:3240 (LISTEN)\n",
            "usbipd",
            3240
        ));
        assert!(has_loopback_listener(
            "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nusbipd 10 root 9u IPv6 0x 0t0 TCP [::1]:3240 (LISTEN)\n",
            "usbipd",
            3240
        ));
        assert!(!has_loopback_listener(
            "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nusbipd 10 root 9u IPv4 0x 0t0 TCP *:3240 (LISTEN)\n",
            "usbipd",
            3240
        ));
        assert!(!has_loopback_listener(
            "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nusbipd 10 root 9u IPv4 0x 0t0 TCP 0.0.0.0:3240 (LISTEN)\n",
            "usbipd",
            3240
        ));
        assert!(!has_loopback_listener(
            "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\notherd 10 root 9u IPv4 0x 0t0 TCP 127.0.0.1:3240 (LISTEN)\n",
            "usbipd",
            3240
        ));
        assert!(!has_loopback_listener(
            "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nusbipd 10 root 9u IPv4 0x 0t0 TCP 127.0.0.1:3240 (LISTEN)\nusbipd 10 root 10u IPv4 0x 0t0 TCP *:3240 (LISTEN)\n",
            "usbipd",
            3240
        ));
    }

    #[test]
    fn mac_import_is_rejected_with_the_entitlement_requirement() {
        let id: BusId = "1-3".parse().unwrap();
        let err = Action::Attach {
            loopback: "127.0.0.1:43210".parse().unwrap(),
            bus_id: id,
        }
        .arguments(System::MacOS)
        .unwrap_err();
        assert!(err.to_string().contains("host-controller-interface"));
        assert!(err.to_string().contains("provisioning profile"));
    }

    #[test]
    fn mac_export_actions_use_usbipd_mac_cli_syntax() {
        let id: BusId = "1-2.3".parse().unwrap();
        assert_eq!(
            Action::Bind(id.clone()).arguments(System::MacOS).unwrap(),
            ["bind", "1-2.3"]
        );
        assert_eq!(
            Action::Unbind(id).arguments(System::MacOS).unwrap(),
            ["unbind", "1-2.3"]
        );
    }

    #[test]
    #[cfg(target_os = "macos")]
    #[ignore = "manual macOS smoke; set KITECLF_USBIPD_HELPER to the built helper"]
    fn packaged_mac_exporter_starts_empty_and_releases_on_last_lease() {
        let helper = std::env::var_os("KITECLF_USBIPD_HELPER")
            .expect("inject the built usbipd helper path for this manual smoke test");
        assert!(mac_listener_listing(3240).lines().nth(1).is_none());
        let state_dir =
            std::env::temp_dir().join(format!("kiteclef-usbipd-smoke-{}", std::process::id()));
        let _ = fs::remove_dir_all(&state_dir);
        fs::create_dir_all(&state_dir).unwrap();
        std::env::set_var("USBIPD_STATE_DIR", &state_dir);

        let lease = acquire_export_daemon().unwrap();
        assert!(mac_loopback_listener(3240));
        let status = Command::new(helper)
            .arg("status")
            .env("USBIPD_STATE_DIR", &state_dir)
            .env("LC_ALL", "C")
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&status.stdout);
        assert!(status.status.success());
        assert!(
            text.contains("No devices are currently shared"),
            "the isolated exporter must start with an empty shared-device set"
        );

        drop(lease);
        let deadline = Instant::now() + Duration::from_secs(3);
        while mac_listener_listing(3240).lines().nth(1).is_some() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(25));
        }
        assert!(mac_listener_listing(3240).lines().nth(1).is_none());
        assert!(!state_dir.join("control.sock").exists());
        assert!(!state_dir.join("bound-devices.json").exists());
        std::env::remove_var("USBIPD_STATE_DIR");
        fs::remove_dir_all(state_dir).unwrap();
    }

    #[test]
    #[cfg(target_os = "macos")]
    #[ignore = "manual macOS smoke; set KITECLF_USBIPD_HELPER to the built helper"]
    fn packaged_helper_rejects_an_active_port_without_touching_the_original() {
        let helper = std::env::var_os("KITECLF_USBIPD_HELPER")
            .expect("inject the built usbipd helper path for this manual smoke test");
        assert!(mac_listener_listing(3240).lines().nth(1).is_none());
        let state_dir = std::env::temp_dir().join(format!(
            "kiteclef-usbipd-port-conflict-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&state_dir);
        fs::create_dir_all(&state_dir).unwrap();
        let mut original = Command::new(&helper)
            .args(["daemon", "--foreground"])
            .env("USBIPD_STATE_DIR", &state_dir)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(4);
        while !mac_loopback_listener(3240) && Instant::now() < deadline {
            assert!(
                original.try_wait().unwrap().is_none(),
                "original helper exited early"
            );
            thread::sleep(Duration::from_millis(25));
        }
        assert!(
            mac_loopback_listener(3240),
            "the original helper should own loopback 3240"
        );

        let error = acquire_export_daemon().err().unwrap();
        assert_eq!(error.kind(), io::ErrorKind::AddrInUse);
        assert!(error.to_string().contains("refusing to adopt"));
        let status = Command::new(&helper)
            .arg("status")
            .env("USBIPD_STATE_DIR", &state_dir)
            .output()
            .unwrap();
        assert!(
            status.status.success(),
            "the original helper must remain responsive"
        );
        assert!(
            state_dir.join("control.sock").exists(),
            "the original socket must remain present"
        );

        stop_child(&mut original);
        let deadline = Instant::now() + Duration::from_secs(3);
        while mac_listener_listing(3240).lines().nth(1).is_some() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(25));
        }
        assert!(mac_listener_listing(3240).lines().nth(1).is_none());
        assert!(!state_dir.join("control.sock").exists());
        fs::remove_dir_all(state_dir).unwrap();
    }

    #[test]
    #[cfg(target_os = "macos")]
    #[ignore = "manual macOS smoke; set KITECLF_USBIPD_HELPER to the built helper"]
    fn packaged_helper_preserves_an_active_control_socket_on_start_failure() {
        use std::os::unix::net::{UnixListener, UnixStream};

        let helper = std::env::var_os("KITECLF_USBIPD_HELPER")
            .expect("inject the built usbipd helper path for this manual smoke test");
        assert!(mac_listener_listing(3240).lines().nth(1).is_none());
        let state_dir = std::env::temp_dir().join(format!(
            "kiteclef-usbipd-socket-conflict-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&state_dir);
        fs::create_dir_all(&state_dir).unwrap();
        let socket_path = state_dir.join("control.sock");
        let original = UnixListener::bind(&socket_path).unwrap();

        let output = Command::new(&helper)
            .args(["daemon", "--foreground"])
            .env("USBIPD_STATE_DIR", &state_dir)
            .stdin(Stdio::null())
            .output()
            .unwrap();
        assert!(
            !output.status.success(),
            "helper startup must fail closed on a live control socket"
        );
        assert!(
            socket_path.exists(),
            "the failed helper must not unlink the original socket"
        );
        assert!(
            UnixStream::connect(&socket_path).is_ok(),
            "the original socket must remain connectable"
        );
        assert!(
            mac_listener_listing(3240).lines().nth(1).is_none(),
            "failed startup must release TCP 3240"
        );

        drop(original);
        fs::remove_file(&socket_path).unwrap();
        assert!(!socket_path.exists());
        fs::remove_dir_all(state_dir).unwrap();
    }

    #[test]
    #[cfg(target_os = "macos")]
    #[ignore = "manual macOS smoke; occupies only local loopback port 3240"]
    fn occupied_loopback_port_returns_a_startup_error_without_spawning_helper() {
        let listener = std::net::TcpListener::bind(("127.0.0.1", 3240)).unwrap();
        let error = acquire_export_daemon().err().unwrap();
        assert_eq!(error.kind(), io::ErrorKind::AddrInUse);
        assert!(error.to_string().contains("refusing to adopt"));
        drop(listener);
        assert!(mac_listener_listing(3240).lines().nth(1).is_none());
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
