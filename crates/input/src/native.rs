//! Private stdin is the lifetime of a native session. The helper restores held
//! keys, endpoint mute or display topology when the node exits, including EOF after a crash.
use anyhow::{ensure, Context, Result};
use serde_json::Value;
use std::{path::Path, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    process::{Child, ChildStdin, ChildStdout, Command},
};
pub struct NativeLease {
    pub input_target: Option<Value>,
    input: Option<ChildStdin>,
    out: Lines<BufReader<ChildStdout>>,
    child: Child,
}
impl NativeLease {
    pub async fn start(path: &Path, args: &[&str]) -> Result<Self> {
        let mut child = Command::new(path)
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        let mut lease = Self {
            input_target: None,
            input: child.stdin.take(),
            out: BufReader::new(child.stdout.take().unwrap()).lines(),
            child,
        };
        let ready = lease.line().await?;
        ensure!(
            ready["ready"] == true,
            "CAPABILITY_UNAVAILABLE: native operation not ready"
        );
        if args == ["--input-diagnostic"] {
            let id = |name| std::env::var(name).ok().and_then(|v| v.parse::<u64>().ok());
            let target = &ready["input_target"];
            ensure!(
                target["mode"] == "postToPid"
                    && target["pid"].as_u64().is_some()
                    && target["pid"].as_u64() == id("RD_DIAGNOSTIC_OWNER_PID")
                    && target["window"].as_u64().is_some()
                    && target["window"].as_u64() == id("RD_DIAGNOSTIC_WINDOW")
                    && target["helper_pid"].as_u64() == lease.child.id().map(u64::from),
                "CAPABILITY_UNAVAILABLE: unverified diagnostic target"
            );
            lease.input_target = Some(target.clone());
        }
        Ok(lease)
    }
    async fn line(&mut self) -> Result<Value> {
        let s = tokio::time::timeout(Duration::from_secs(10), self.out.next_line())
            .await
            .context("native operation timed out")??
            .context("CAPABILITY_UNAVAILABLE: native helper exited (permission or hardware)")?;
        Ok(serde_json::from_str(&s)?)
    }
    pub async fn send(&mut self, value: &Value) -> Result<()> {
        let mut bytes = serde_json::to_vec(value)?;
        bytes.push(b'\n');
        self.input
            .as_mut()
            .context("closed helper")?
            .write_all(&bytes)
            .await?;
        let r = self.line().await?;
        ensure!(r["ok"] == true, "native operation refused: {}", r["error"]);
        Ok(())
    }
    pub async fn restore(mut self) -> Result<()> {
        drop(self.input.take());
        let status = tokio::time::timeout(Duration::from_secs(10), self.child.wait()).await??;
        ensure!(status.success(), "native restore failed");
        Ok(())
    }
}
