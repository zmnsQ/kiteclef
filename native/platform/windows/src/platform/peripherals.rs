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
