//! The independent display guardian owns the temporary screen and topology. Its
//! only input writer lives in the requesting session, including during startup.
use anyhow::{bail, ensure, Context, Result};
use rd_media::desktop::{self, CaptureSettings};
use serde_json::{json, Value};
use std::{path::Path, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    process::{Child, ChildStdin, ChildStdout, Command},
};

#[derive(Clone, Copy)]
pub(super) struct Mode {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
}
impl Mode {
    pub(super) fn read(p: &Value) -> Result<Self> {
        let num = |key: &str, default| {
            p.get(key).map_or(Ok(default), |v| {
                v.as_u64()
                    .and_then(|n| u32::try_from(n).ok())
                    .context("INVALID_MESSAGE: invalid virtual display mode")
            })
        };
        Ok(Self {
            width: num("width", 1920)?,
            height: num("height", 1080)?,
            fps: num("fps", 60)?,
        })
    }
}

pub(super) struct Lease {
    input: Option<ChildStdin>,
    output: Lines<BufReader<ChildStdout>>,
    child: Child,
    pub id: String,
    mirror_helper: Option<std::path::PathBuf>,
    pub previous: Option<CaptureSettings>,
    pub viewer_created: bool,
}
impl Lease {
    pub(super) async fn create(path: &Path, mode: Mode) -> Result<(Self, Value)> {
        let child = Command::new(path)
            .args([
                "--guard-vdd",
                "--add",
                "--lease",
                "--width",
                &mode.width.to_string(),
                "--height",
                &mode.height.to_string(),
                "--fps",
                &mode.fps.to_string(),
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        Self::acquire(child).await
    }
    pub(super) async fn create_mirror(
        path: &Path,
        mode: Mode,
        physical_id: &str,
    ) -> Result<(Self, Value)> {
        let helper = path.with_file_name("rd-mirror-helper");
        let child = Command::new(&helper)
            .args([
                "--lease",
                &mode.width.to_string(),
                &mode.height.to_string(),
                &mode.fps.to_string(),
                physical_id,
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .context("CAPABILITY_UNAVAILABLE: cannot start Mac display guardian")?;
        let (mut lease, proposed) = Self::acquire(child).await?;
        lease.mirror_helper = Some(helper);
        Ok((lease, proposed))
    }
    async fn acquire(mut child: Child) -> Result<(Self, Value)> {
        let mut lease = Self {
            input: child.stdin.take(),
            output: BufReader::new(child.stdout.take().context("VDD guardian stdout")?).lines(),
            child,
            id: String::new(),
            mirror_helper: None,
            previous: None,
            viewer_created: false,
        };
        ensure!(
            lease.line().await?["ready"] == true,
            "VDD guardian not ready"
        );
        lease.send(json!({"apply":true})).await?;
        let proposed = lease.line().await?["proposed"].take();
        lease.id = proposed["display_id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .context("VDD guardian did not identify the new display")?
            .to_owned();
        lease.send(json!({"hold":true})).await?;
        ensure!(
            lease.line().await?["leased"] == true,
            "VDD lease acknowledgement missing"
        );
        Ok((lease, proposed))
    }
    async fn line(&mut self) -> Result<Value> {
        let s = tokio::time::timeout(Duration::from_secs(35), self.output.next_line())
            .await
            .context("VDD guardian timeout")??
            .context("VDD guardian exited")?;
        let v: Value = serde_json::from_str(&s)?;
        if let Some(error) = v["error"].as_str() {
            bail!("CAPABILITY_UNAVAILABLE: {error}")
        }
        Ok(v)
    }
    async fn send(&mut self, v: Value) -> Result<()> {
        let mut line = serde_json::to_vec(&v)?;
        line.push(b'\n');
        self.input
            .as_mut()
            .context("closed VDD guardian")?
            .write_all(&line)
            .await?;
        Ok(())
    }
    pub(super) async fn release(mut self) -> Result<()> {
        self.send(json!({"release":true})).await?;
        drop(self.input.take());
        ensure!(
            self.line().await?["released"] == true,
            "virtual display recovery pending"
        );
        ensure!(
            tokio::time::timeout(Duration::from_secs(5), self.child.wait())
                .await??
                .success(),
            "VDD guardian failed"
        );
        if let Some(helper) = &self.mirror_helper {
            let check = tokio::time::timeout(
                Duration::from_secs(5),
                Command::new(helper)
                    .args(["--verify-released", &self.id])
                    .kill_on_drop(true)
                    .output(),
            )
            .await??;
            ensure!(
                check.status.success(),
                "WindowServer has not removed the temporary display"
            );
        }
        Ok(())
    }
}
pub(super) async fn mac_list(path: &Path, requested: Option<Mode>) -> Result<Value> {
    let mut cmd = Command::new(path.with_file_name("rd-mirror-helper"));
    cmd.arg("--list").kill_on_drop(true);
    if let Some(mode) = requested {
        cmd.args([
            mode.width.to_string(),
            mode.height.to_string(),
            mode.fps.to_string(),
        ]);
    }
    let mut inventory = match tokio::time::timeout(Duration::from_secs(5), cmd.output()).await {
        Ok(Ok(out)) if out.status.success() => serde_json::from_slice(&out.stdout)?,
        _ => {
            json!({"provider":"macos","configurable":false,"driver_installed":false,"supported_modes":[], "reason":"Mac virtual display helper unavailable"})
        }
    };
    inventory["displays"] = desktop::query(&["--displays"]).await?["displays"].take();
    Ok(inventory)
}
pub(super) async fn persistent(create: bool, mode: Mode) -> Result<Value> {
    desktop::query(&[
        if create {
            "--virtual-create"
        } else {
            "--virtual-remove"
        },
        "--persistent",
        "--width",
        &mode.width.to_string(),
        "--height",
        &mode.height.to_string(),
        "--fps",
        &mode.fps.to_string(),
    ])
    .await
}
