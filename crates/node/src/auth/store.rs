use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs,
    io::{ErrorKind, Write},
    path::{Path, PathBuf},
    time::Duration,
};
use uuid::Uuid;

#[derive(Clone)]
pub(super) struct Store(pub PathBuf);

#[derive(Serialize, Deserialize, Clone)]
pub(super) struct Session {
    pub family: Uuid,
    #[serde(default)]
    pub revision: u64,
    pub account: Uuid,
    pub email: String,
    pub device_name: String,
    pub refresh_token: String,
    pub refresh_expires_at: Option<String>,
    /// Identity of the in-flight rotation. Persisted before the request is
    /// sent so a replay after a lost response (or a process restart) carries
    /// the same idempotency key and retrieves the same server-side result.
    #[serde(default)]
    pub refresh_request_id: Option<String>,
}
#[derive(Serialize, Deserialize)]
pub(super) struct Trust {
    pub token: String,
    pub id: Option<String>,
}
#[derive(Default, Serialize, Deserialize)]
pub(super) struct Saved {
    pub server: String,
    #[serde(default)]
    pub last_email: Option<String>,
    pub session: Option<Session>,
    pub trusted: BTreeMap<String, Trust>,
}
pub(super) struct Locked {
    pub data: Saved,
    path: PathBuf,
    lock: fs::File,
}
impl Drop for Locked {
    fn drop(&mut self) {
        let _ = fs2::FileExt::unlock(&self.lock);
    }
}
fn atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path.parent().context("invalid authentication directory")?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    temp.write_all(bytes)?;
    temp.as_file().sync_all()?;
    temp.persist(path)?;
    #[cfg(unix)]
    fs::File::open(parent)?.sync_all()?;
    Ok(())
}
impl Store {
    pub fn last(&self) -> Result<Option<String>> {
        match fs::read_to_string(self.0.join("last-server")) {
            Ok(s) => Ok(Some(s)),
            Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.into()),
        }
    }
    pub fn remember(&self, server: &str) -> Result<()> {
        atomic(&self.0.join("last-server"), server.as_bytes())
    }
    fn path(&self, server: &str) -> PathBuf {
        self.0.join(format!(
            "{}.json",
            rd_identity::sha256_hex(server.as_bytes())
        ))
    }
    pub fn exists(&self, server: &str) -> Result<bool> {
        Ok(self.path(server).try_exists()?)
    }
    pub async fn lock(&self, server: &str) -> Result<Locked> {
        let mut dir = fs::DirBuilder::new();
        dir.recursive(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            dir.mode(0o700);
        }
        dir.create(&self.0)?;
        ensure!(
            fs::symlink_metadata(&self.0)?.is_dir(),
            "invalid authentication directory"
        );
        let path = self.path(server);
        let mut options = fs::OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let lock = options.open(path.with_extension("lock"))?;
        let until = tokio::time::Instant::now() + Duration::from_secs(8);
        loop {
            match fs2::FileExt::try_lock_exclusive(&lock) {
                Ok(()) => break,
                Err(e)
                    if e.raw_os_error() == fs2::lock_contended_error().raw_os_error()
                        && tokio::time::Instant::now() < until =>
                {
                    tokio::time::sleep(Duration::from_millis(30)).await
                }
                Err(e) => return Err(e).context("authentication store busy"),
            }
        }
        let data: Saved = match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).context("invalid authentication store")?,
            Err(e) if e.kind() == ErrorKind::NotFound => Saved {
                server: server.into(),
                ..Saved::default()
            },
            Err(e) => return Err(e.into()),
        };
        ensure!(data.server == server, "authentication server mismatch");
        Ok(Locked { data, path, lock })
    }
}
impl Locked {
    /// Extract only this login's credentials, committing the local logout
    /// before sending revocation to a possibly unavailable server.
    pub fn take_logout(
        &mut self,
        family: Option<Uuid>,
        email: Option<&str>,
        forget: bool,
    ) -> Result<serde_json::Value> {
        let mut body = serde_json::json!({"forget_device":forget});
        if self
            .data
            .session
            .as_ref()
            .is_some_and(|s| family.is_none_or(|id| id == s.family))
        {
            if let Some(s) = self.data.session.take() {
                body["refresh_token"] = s.refresh_token.into();
            }
        }
        if let Some(email) = email.or(self.data.last_email.as_deref()).filter(|_| forget) {
            if let Some(t) = self.data.trusted.remove(email) {
                body["trust_token"] = t.token.into();
            }
        }
        self.save()?;
        Ok(body)
    }
    pub fn save(&self) -> Result<()> {
        atomic(&self.path, &serde_json::to_vec(&self.data)?)
    }
}
