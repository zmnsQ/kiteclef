use anyhow::{ensure, Context, Result};
use serde_json::{json, Value};
use std::{path::PathBuf, process::Command};

pub fn usbip_state() -> Result<Value> {
    let root = std::env::var_os("ProgramW6432")
        .or_else(|| std::env::var_os("ProgramFiles"))
        .context("Program Files directory unavailable")?;
    let exe = PathBuf::from(root).join(r"usbipd-win\usbipd.exe");
    ensure!(exe.is_absolute(), "invalid Program Files location");
    if !exe.is_file() {
        return Ok(json!({"installed": false, "devices": []}));
    }
    let output = Command::new(exe)
        .arg("state")
        .output()
        .context("start usbipd state")?;
    ensure!(
        output.status.success(),
        "usbipd state failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    rd_platform::peripherals::usbip_state(&output.stdout)
}

/// Explicit local administrator setup. The app's inventory/offer paths only verify
/// this policy, and the preparation command never selects or binds a USB device.
pub fn prepare_usb_export() -> Result<Value> {
    let shell = PathBuf::from(std::env::var_os("SystemRoot").context("missing SystemRoot")?)
        .join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
    let script = format!(
        "$env:PSModulePath=Join-Path $PSHOME 'Modules'; & {{ {} }} -Configure",
        include_str!("../../../../../crates/usbip/src/windows/export-firewall.ps1")
    );
    let output = Command::new(shell)
        .args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .output()?;
    ensure!(
        output.status.success(),
        "USB export preparation failed (run as Administrator): {}",
        String::from_utf8_lossy(&output.stderr).trim()
    );
    Ok(json!({"port":3240,"remote_clients_blocked":true}))
}
