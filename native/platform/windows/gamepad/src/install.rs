use std::ffi::OsString;
use std::os::windows::{ffi::OsStringExt, process::CommandExt};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use vigem_client::Client;

#[link(name = "kernel32")]
extern "system" {
    fn GetSystemDirectoryW(buffer: *mut u16, size: u32) -> u32;
}

fn system_powershell() -> Option<PathBuf> {
    let mut buffer = [0u16; 32768];
    // The API writes at most buffer.len() UTF-16 code units.
    let size = unsafe { GetSystemDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) } as usize;
    if size == 0 || size >= buffer.len() {
        return None;
    }
    Some(
        PathBuf::from(OsString::from_wide(&buffer[..size]))
            .join(r"WindowsPowerShell\v1.0\powershell.exe"),
    )
}

pub fn run(automatic: bool) -> i32 {
    let (status, code) = if Client::connect().is_ok() {
        ("ready", 0)
    } else if automatic {
        ensure_driver().unwrap_or(("failed", 1))
    } else {
        install()
    };
    println!(
        "{}",
        serde_json::json!({"driver":"ViGEmBus","status":status})
    );
    code
}

fn ensure_driver() -> std::io::Result<(&'static str, i32)> {
    let Some(root) = std::env::var_os("LOCALAPPDATA") else {
        return Ok(("installer_unavailable", 2));
    };
    let directory = PathBuf::from(root).join("Kiteclef").join("drivers");
    if !directory.is_absolute() {
        return Ok(("installer_unavailable", 2));
    }
    std::fs::create_dir_all(&directory)?;
    let path = directory.join(concat!("vigem-", env!("KITE_DESKTOP_VERSION"), ".state"));
    let Some(mut attempt) = crate::automatic::Attempt::begin(&path)? else {
        return Ok(("already_attempted", 0));
    };
    let result = if Client::connect().is_ok() {
        ("ready", 0)
    } else {
        install()
    };
    attempt.record(result.0)?;
    Ok(result)
}

fn install() -> (&'static str, i32) {
    let Some(shell) = system_powershell() else {
        return ("installer_unavailable", 2);
    };
    let result = Command::new(shell)
        .args([
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            include_str!("install_vigem.ps1"),
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(0x08000000) // CREATE_NO_WINDOW; consent is handled by Windows.
        .status();
    let code = match result {
        Ok(exit) => exit.code().unwrap_or(1),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return ("installer_unavailable", 2),
        Err(_) => return ("failed", 1),
    };
    match code {
        0 => {
            let deadline = Instant::now() + Duration::from_secs(12);
            loop {
                if Client::connect().is_ok() {
                    return ("ready", 0);
                }
                if Instant::now() >= deadline {
                    return ("failed", 1);
                }
                std::thread::sleep(Duration::from_millis(250));
            }
        }
        3010 if Client::connect().is_ok() => ("ready", 0),
        3010 => ("restart", 3010),
        1223 => ("cancelled", 1223),
        _ => ("failed", 1),
    }
}
