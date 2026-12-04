//! Per-session file sharing. Local callers choose directories. In a dedicated
//! same-account session the peer can also select a locally mapped bookmark. Paths are
//! portable, share-relative names resolved by capability handles. The control
//! channel carries metadata; file payloads use rd-transfer's binary framing.
use super::FeatureContext;
use anyhow::{anyhow, bail, ensure, Context, Result};
use rd_fs_browser::{Entry, Sandbox};
use rd_rtc::RtcEngine;
use rd_transfer::{decode_file_chunk, encode_file_chunk, FileOffer, FileReceiver, FILE_CHUNK_MAX};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, VecDeque},
    fs::{self, File},
    io::{self, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU32, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::{
    sync::{mpsc, oneshot, watch},
    task::JoinSet,
};
use uuid::Uuid;

const DATA: &str = "rd.fs.data.v1";
const FRAME: usize = 15 * 1024;
const LIMIT: usize = 256;

#[derive(Default)]
struct Packet {
    value: Value,
    bytes: Vec<u8>,
}
impl From<Value> for Packet {
    fn from(value: Value) -> Self {
        Self {
            value,
            ..Self::default()
        }
    }
}

fn field<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key]
        .as_str()
        .ok_or_else(|| anyhow!("INVALID_REQUEST: missing {key}"))
}
fn id(v: &Value, k: &str) -> Result<Uuid> {
    Ok(field(v, k)?.parse()?)
}
fn number(v: &Value, k: &str) -> Result<u64> {
    v[k].as_u64()
        .ok_or_else(|| anyhow!("INVALID_REQUEST: missing {k}"))
}
fn names(v: &Value) -> Result<Vec<String>> {
    let list: Vec<String> = serde_json::from_value(v["paths"].clone())?;
    ensure!(
        !list.is_empty() && list.len() <= LIMIT,
        "INVALID_REQUEST: selection limit"
    );
    Ok(list)
}

struct Snapshot {
    id: Uuid,
    entries: Vec<Entry>,
    skipped: usize,
    total: u64,
}
struct TransferLock(File);

impl Drop for TransferLock {
    fn drop(&mut self) {
        // On Unix a concurrently spawned helper can briefly inherit the open
        // file description. End the lease at session teardown, regardless of
        // when that helper finishes exec and closes its inherited descriptor.
        let _ = fs2::FileExt::unlock(&self.0);
    }
}

struct Sink {
    receiver: FileReceiver,
    path: String,
    stage: PathBuf,
    _lock: TransferLock,
}
struct Bookmark {
    id: &'static str,
    label: &'static str,
    path: PathBuf,
}

fn account_folders(home: &Path) -> Vec<Bookmark> {
    let Ok(home) = home.canonicalize() else {
        return Vec::new();
    };
    let folders = [
        ("downloads", "下载", "Downloads"),
        ("documents", "文稿", "Documents"),
        ("desktop", "桌面", "Desktop"),
        ("pictures", "图片", "Pictures"),
        ("music", "音乐", "Music"),
        (
            "movies",
            "视频",
            if cfg!(target_os = "macos") {
                "Movies"
            } else {
                "Videos"
            },
        ),
    ];
    folders
        .into_iter()
        .filter_map(|(id, label, name)| {
            let path = home.join(name);
            fs::symlink_metadata(&path)
                .ok()
                .filter(|m| m.is_dir() && !m.is_symlink())?;
            Some(Bookmark { id, label, path })
        })
        .collect()
}

struct Store {
    private: PathBuf,
    alive: Arc<AtomicBool>,
    file_epoch: Arc<AtomicU32>,
    seen_epoch: u32,
    share_id: Uuid,
    peer: Uuid,
    sid: Uuid,
    host: bool,
    grants: watch::Receiver<Vec<String>>,
    lease: Uuid,
    root: Option<(PathBuf, Sandbox)>,
    bookmarks: Vec<Bookmark>,
    reads: HashMap<Uuid, File>,
    writes: HashMap<Uuid, Sink>,
    pages: VecDeque<Snapshot>,
}

fn digest(f: &mut File, size: u64, check: impl Fn() -> Result<()>) -> Result<String> {
    f.rewind()?;
    let mut h = Sha256::new();
    let mut buf = [0u8; 65536];
    let mut left = size;
    while left > 0 {
        check()?;
        let n = f.read(&mut buf[..left.min(65536) as usize])?;
        ensure!(n != 0, "CONFLICT: source changed");
        h.update(&buf[..n]);
        left -= n as u64;
    }
    Ok(hex::encode(h.finalize()))
}

impl Store {
    fn clear_handles(&mut self) {
        self.reads.clear();
        self.writes.clear();
        self.pages.clear();
    }
    fn sandbox(&self) -> Result<&Sandbox> {
        Ok(&self
            .root
            .as_ref()
            .context("SHARE_DISABLED: no shared folder")?
            .1)
    }
    fn sync_epoch(&mut self) {
        let epoch = self.file_epoch.load(Ordering::Acquire);
        if epoch != self.seen_epoch {
            self.seen_epoch = epoch;
            self.clear_handles();
            self.lease = Uuid::new_v4();
        }
    }
    fn still_authorized(&self) -> Result<()> {
        ensure!(
            self.seen_epoch == self.file_epoch.load(Ordering::Acquire),
            "FORBIDDEN: old permission epoch"
        );
        ensure!(
            self.alive.load(Ordering::Acquire) && self.grants.has_changed().is_ok(),
            "FORBIDDEN: closed session"
        );
        Ok(())
    }
    fn permit(&self, write: bool) -> Result<()> {
        self.still_authorized()?;
        let need = if self.host == write {
            "file.write"
        } else {
            "file.read"
        };
        ensure!(
            self.grants.borrow().iter().any(|s| s == need),
            "FORBIDDEN: file permission withdrawn"
        );
        Ok(())
    }
    fn page(&self, index: usize, offset: usize) -> Result<Packet> {
        let p = &self.pages[index];
        ensure!(offset <= p.entries.len(), "INVALID_REQUEST: page offset");
        let mut entries = vec![];
        let mut bytes = 0;
        for row in p.entries.iter().skip(offset).take(64) {
            let v = serde_json::to_value(row)?;
            let len = serde_json::to_vec(&v)?.len() + 1;
            if bytes + len > FRAME - 700 {
                ensure!(
                    !entries.is_empty(),
                    "INVALID_REQUEST: entry exceeds wire limit"
                );
                break;
            }
            bytes += len;
            entries.push(v);
        }
        let end = offset + entries.len();
        Ok(json!({"entries":entries,"cursor":p.id,"next":(end<p.entries.len()).then_some(end),"total_bytes":p.total,"skipped":p.skipped}).into())
    }
    fn op(&mut self, m: &str, p: &Value, body: &[u8], peer_call: bool) -> Result<Packet> {
        self.sync_epoch();
        self.still_authorized()?;
        let result = self.operate(m, p, body, peer_call)?;
        self.still_authorized()?;
        Ok(result)
    }
    fn operate(&mut self, m: &str, p: &Value, body: &[u8], peer_call: bool) -> Result<Packet> {
        if matches!(m, "status" | "root.select") {
            if peer_call {
                ensure!(
                    self.permit(true).is_ok() || self.permit(false).is_ok(),
                    "FORBIDDEN: file access closed"
                );
            }
            if m == "root.select" {
                ensure!(
                    id(p, "lease")? == self.lease,
                    "CONFLICT: shared folder changed"
                );
                let key = field(p, "root_id")?;
                let path = self
                    .bookmarks
                    .iter()
                    .find(|b| b.id == key)
                    .context("FORBIDDEN: bookmark unavailable")?
                    .path
                    .clone();
                return self.share(Some(&path));
            }
            let root = self.root.as_ref().map(|r| &r.0);
            let current = root.and_then(|path| {
                self.bookmarks
                    .iter()
                    .find(|b| &b.path == path)
                    .map(|b| b.id)
            });
            let roots: Vec<_> = self
                .bookmarks
                .iter()
                .map(|b| json!({"id":b.id,"label":b.label}))
                .collect();
            return Ok(
                json!({"lease":self.lease,"share_id":self.share_id,"shared":root.is_some(),
                "name":root.and_then(|p| p.file_name()).and_then(|v|v.to_str()), "roots":roots,
                "root_id":current})
                .into(),
            );
        }
        let write = matches!(
            m,
            "mkdir"
                | "ensure"
                | "delete"
                | "rename"
                | "put"
                | "write"
                | "finish"
                | "restart"
                | "close_write"
        );
        if peer_call
            || matches!(
                m,
                "source"
                    | "prefix"
                    | "chunk"
                    | "put"
                    | "write"
                    | "finish"
                    | "restart"
                    | "ensure"
                    | "plan"
            )
        {
            self.permit(write)?;
        }
        self.sandbox()?;
        ensure!(
            id(p, "lease")? == self.lease,
            "CONFLICT: shared folder changed"
        );
        match m {
            "list" | "plan" => {
                if p["cursor"].is_string() {
                    let key = id(p, "cursor")?;
                    let index = self
                        .pages
                        .iter()
                        .position(|s| s.id == key)
                        .context("CONFLICT: refresh folder")?;
                    return self.page(index, number(p, "offset")? as usize);
                }
                let (entries, skipped, total) = if m == "list" {
                    (self.sandbox()?.list(field(p, "path")?)?, 0, 0)
                } else {
                    let plan = self.sandbox()?.plan(&names(p)?)?;
                    (plan.entries, plan.skipped.len(), plan.total_bytes)
                };
                if self.pages.len() == 4 {
                    self.pages.pop_front();
                }
                self.pages.push_back(Snapshot {
                    id: Uuid::new_v4(),
                    entries,
                    skipped,
                    total,
                });
                self.page(self.pages.len() - 1, 0)
            }
            "mkdir" => {
                self.sandbox()?.mkdir(field(p, "path")?)?;
                Ok(json!({}).into())
            }
            "ensure" => {
                self.sandbox()?.ensure_directory(field(p, "path")?)?;
                Ok(json!({}).into())
            }
            "rename" => {
                self.sandbox()?.rename(field(p, "from")?, field(p, "to")?)?;
                Ok(json!({}).into())
            }
            "delete" => {
                ensure!(
                    p["confirmed"] == true,
                    "INVALID_REQUEST: delete confirmation missing"
                );
                for path in names(p)? {
                    self.sandbox()?
                        .delete_checked(&path, p["recursive"] == true, || {
                            self.still_authorized().map_err(io::Error::other)
                        })?;
                }
                Ok(json!({}).into())
            }
            "source" => {
                ensure!(self.reads.len() < 4, "CONFLICT: active reads");
                let mut f = self.sandbox()?.open_file(field(p, "path")?)?;
                let size = f.metadata()?.len();
                let sha = digest(&mut f, size, || self.permit(false))?;
                let key = Uuid::new_v4();
                self.reads.insert(key, f);
                Ok(json!({"source":key,"size":size,"sha256":sha}).into())
            }
            "prefix" | "chunk" => {
                let expected = self.seen_epoch;
                let epoch = self.file_epoch.clone();
                let alive = self.alive.clone();
                let source = id(p, "source")?;
                let f = self.reads.get_mut(&source).context("NOT_FOUND: source")?;
                let offset = number(p, "offset")?;
                ensure!(offset <= f.metadata()?.len(), "CONFLICT: source changed");
                if m == "prefix" {
                    return Ok(json!({"sha256":digest(f,offset,||{ensure!(alive.load(Ordering::Acquire) && epoch.load(Ordering::Acquire)==expected,"FORBIDDEN: stale read");Ok(())})?}).into());
                }
                let key = id(p, "file_id")?;
                f.seek(SeekFrom::Start(offset))?;
                let mut buf = [0; FILE_CHUNK_MAX];
                let n = f.read(&mut buf)?;
                self.permit(false)?;
                Ok(Packet {
                    value: Value::Null,
                    bytes: encode_file_chunk(self.sid, 1, key, offset, &buf[..n])?,
                })
            }
            "close_read" => {
                self.reads.remove(&id(p, "source")?);
                Ok(json!({}).into())
            }
            "close_write" => {
                self.writes.remove(&id(p, "file_id")?);
                Ok(json!({}).into())
            }
            "put" => {
                let path = field(p, "path")?;
                let size = number(p, "size")?;
                let sha = field(p, "sha256")?;
                ensure!(
                    sha.len() == 64 && sha.bytes().all(|b| b.is_ascii_hexdigit()),
                    "INVALID_REQUEST: digest"
                );
                // Check the parent now, then resolve it again at publication.
                self.sandbox()?.check_destination(path)?;
                match self.sandbox()?.open_file(path) {
                    Ok(mut existing) => {
                        ensure!(
                            existing.metadata()?.len() == size
                                && digest(&mut existing, size, || self.permit(true))? == sha,
                            "DESTINATION_EXISTS: different content at destination"
                        );
                        return Ok(json!({"complete":true,"offset":size}).into());
                    }
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                    Err(e) => return Err(e.into()),
                }
                let root = &self.root.as_ref().unwrap().0;
                let binding = serde_json::to_vec(&(self.peer, root, path, sha, size))?;
                let hash = Sha256::digest(binding);
                let key = Uuid::from_slice(&hash[..16])?;
                ensure!(self.writes.len() < 4, "CONFLICT: file busy");
                let stage = self.private.join("file-resume").join(hex::encode(hash));
                let mut dir = fs::DirBuilder::new();
                dir.recursive(true);
                #[cfg(unix)]
                {
                    use std::os::unix::fs::DirBuilderExt;
                    dir.mode(0o700);
                }
                dir.create(&stage)?;
                let lock = fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .create(true)
                    .truncate(false)
                    .open(stage.join("lock"))?;
                fs2::FileExt::try_lock_exclusive(&lock)
                    .context("CONFLICT: transfer already running")?;
                let lock = TransferLock(lock);
                // A crash or revocation after digest verification but before
                // publication can leave the entire verified file in staging.
                let part = stage.join(format!(".{key}.part"));
                let verified = stage.join("verified");
                if !part.try_exists()? && verified.try_exists()? {
                    fs::rename(verified, &part)?;
                }
                let offer = FileOffer {
                    file_id: key,
                    name: "verified".into(),
                    size,
                    sha256: sha.to_owned(),
                };
                let receiver = FileReceiver::new(offer, &stage)?;
                let offset = receiver.received();
                let prefix = if offset > 0 {
                    Some(digest(
                        &mut File::open(stage.join(format!(".{key}.part")))?,
                        offset,
                        || self.permit(true),
                    )?)
                } else {
                    None
                };
                let handle = Uuid::new_v4();
                self.writes.insert(
                    handle,
                    Sink {
                        receiver,
                        path: path.into(),
                        stage,
                        _lock: lock,
                    },
                );
                Ok(json!({"file_id":handle,"offset":offset,"prefix_sha256":prefix}).into())
            }
            "restart" => {
                let key = id(p, "file_id")?;
                let sink = self.writes.remove(&key).context("NOT_FOUND: upload")?;
                let offer = sink.receiver.offer().clone();
                sink.receiver.reject();
                self.writes.insert(
                    key,
                    Sink {
                        receiver: FileReceiver::new(offer, &sink.stage)?,
                        ..sink
                    },
                );
                Ok(json!({}).into())
            }
            "write" => {
                let (mut h, bytes) = decode_file_chunk(body)?;
                ensure!(
                    h.sid == self.sid && h.generation == 1,
                    "FORBIDDEN: stale file frame"
                );
                let s = self
                    .writes
                    .get_mut(&h.file_id)
                    .context("NOT_FOUND: upload")?;
                h.file_id = s.receiver.offer().file_id;
                s.receiver.write_chunk(h, bytes)?;
                Ok(json!({"offset":s.receiver.received()}).into())
            }
            "finish" => {
                let key = id(p, "file_id")?;
                let s = self.writes.remove(&key).context("NOT_FOUND: upload")?;
                let stage = s.stage.join("verified");
                s.receiver.commit()?;
                let mut src = File::open(&stage)?;
                self.sandbox()?.publish_new(
                    &s.path,
                    Uuid::new_v4().as_u128(),
                    |out| {
                        let mut buf = [0; 65536];
                        loop {
                            self.permit(true).map_err(io::Error::other)?;
                            let n = src.read(&mut buf)?;
                            if n == 0 {
                                break;
                            }
                            out.write_all(&buf[..n])?;
                        }
                        Ok(())
                    },
                    || self.permit(true).map_err(io::Error::other),
                )?;
                drop(src);
                fs::remove_file(stage)?;
                Ok(json!({"complete":true}).into())
            }
            _ => bail!("INVALID_REQUEST: unknown file operation"),
        }
    }

    fn share(&mut self, path: Option<&Path>) -> Result<Packet> {
        let root = if let Some(p) = path {
            ensure!(
                p.is_absolute() && !fs::symlink_metadata(p)?.is_symlink(),
                "INVALID_REQUEST: choose a directory"
            );
            let p = p.canonicalize()?;
            let inbox = self
                .private
                .parent()
                .context("invalid inbox")?
                .canonicalize()?;
            ensure!(
                !Sandbox::overlaps(&p, &inbox)?,
                "FORBIDDEN: select a separate shared folder"
            );
            if let Some(identity) = std::env::var_os("RD_IDENTITY_DIR") {
                let identity = PathBuf::from(identity).canonicalize()?;
                ensure!(
                    !Sandbox::overlaps(&p, &identity)?,
                    "FORBIDDEN: select a separate shared folder"
                );
            }
            let dir = Sandbox::open(&p)?;
            Some((p, dir))
        } else {
            None
        };
        self.clear_handles();
        self.share_id = Uuid::new_v4();
        self.lease = Uuid::new_v4();
        self.root = root;
        self.op("status", &Value::Null, &[], false)
    }
}

type Reply = oneshot::Sender<Result<Packet>>;
type Pending = Arc<Mutex<HashMap<Uuid, Reply>>>;
#[derive(Clone)]
struct Client {
    local: Arc<Mutex<Store>>,
    epoch: Arc<AtomicU32>,
    wire: mpsc::Sender<(Value, Vec<u8>)>,
    pending: Pending,
}

impl Client {
    async fn op(&self, remote: bool, m: &str, params: Value, bytes: Vec<u8>) -> Result<Packet> {
        if !remote {
            let store = self.local.clone();
            let m = m.to_owned();
            return tokio::task::spawn_blocking(move || {
                store.lock().unwrap().op(&m, &params, &bytes, false)
            })
            .await?;
        }
        let expected = self.epoch.load(Ordering::Acquire);
        let key = Uuid::new_v4();
        ensure!(
            serde_json::to_vec(&params)?.len() < FRAME - 200,
            "INVALID_REQUEST: selection too large"
        );
        let (tx, rx) = oneshot::channel();
        {
            let mut pending = self.pending.lock().unwrap();
            ensure!(pending.len() < 24, "CONFLICT: file service busy");
            pending.insert(key, tx);
        }
        let result = async {
            self.wire
                .send((
                    json!({"id":key,"op":m,"epoch":expected,"params":params}),
                    bytes,
                ))
                .await?;
            tokio::time::timeout(Duration::from_secs(180), rx).await??
        }
        .await;
        self.pending.lock().unwrap().remove(&key);
        ensure!(
            self.epoch.load(Ordering::Acquire) == expected,
            "FORBIDDEN: stale file response"
        );
        result
    }
}

#[derive(Clone)]
struct Side {
    client: Client,
    remote: bool,
    lease: Uuid,
    share_id: Uuid,
}
impl Side {
    async fn select(client: Client, remote: bool) -> Result<Self> {
        let v = client.op(remote, "status", json!({}), vec![]).await?.value;
        ensure!(
            v["shared"] == true,
            "SHARE_DISABLED: select a shared folder on both devices"
        );
        Ok(Self {
            client,
            remote,
            lease: id(&v, "lease")?,
            share_id: id(&v, "share_id")?,
        })
    }
    async fn call(&self, m: &str, mut p: Value, b: Vec<u8>) -> Result<Packet> {
        p["lease"] = json!(self.lease);
        self.client.op(self.remote, m, p, b).await
    }
    async fn json(&self, m: &str, p: Value) -> Result<Value> {
        Ok(self.call(m, p, vec![]).await?.value)
    }
}

struct Batch {
    id: Uuid,
    source: Side,
    dest: Side,
    selection: Vec<String>,
    base: String,
    folder: String,
    paused: AtomicBool,
    epoch: u32,
    state: Mutex<Value>,
}
impl Batch {
    fn check(&self) -> Result<()> {
        ensure!(
            !self.paused.load(Ordering::Acquire),
            "PAUSED: transfer paused"
        );
        Ok(())
    }
    fn update(&self, data: Value) {
        let mut state = self.state.lock().unwrap();
        for (k, v) in data.as_object().unwrap() {
            state[k] = v.clone();
        }
    }
    async fn file(&self, from: &str, to: &str, done: u64) -> Result<u64> {
        let source = self.source.json("source", json!({"path":from})).await?;
        let key = id(&source, "source")?;
        let size = number(&source, "size")?;
        let mut upload = None;
        let result = async {
            let put = self
                .dest
                .json(
                    "put",
                    json!({"path":to,"size":size,"sha256":source["sha256"]}),
                )
                .await?;
            if put["complete"] == true {
                return Ok(size);
            }
            let file = id(&put, "file_id")?;
            upload = Some(file);
            let mut offset = number(&put, "offset")?;
            ensure!(offset <= size, "invalid resume offset");
            if offset > 0 {
                let prefix = self
                    .source
                    .json("prefix", json!({"source":key,"offset":offset}))
                    .await?;
                if prefix["sha256"] != put["prefix_sha256"] {
                    self.dest.json("restart", json!({"file_id":file})).await?;
                    offset = 0;
                } else {
                    self.update(json!({"resumed_bytes":offset}));
                }
            }
            self.update(json!({"path":from,"bytes":done+offset}));
            while offset < size {
                self.check()?;
                let b = self
                    .source
                    .call(
                        "chunk",
                        json!({"source":key,"file_id":file,"offset":offset}),
                        vec![],
                    )
                    .await?
                    .bytes;
                let (h, data) = decode_file_chunk(&b)?;
                ensure!(
                    h.file_id == file && h.offset == offset && data.len() as u64 <= size - offset,
                    "invalid source chunk"
                );
                let next = offset + data.len() as u64;
                self.check()?;
                let reply = self.dest.call("write", json!({}), b).await?.value;
                ensure!(
                    number(&reply, "offset")? == next,
                    "invalid write acknowledgement"
                );
                offset = next;
                self.update(json!({"bytes":done+offset}));
            }
            self.check()?;
            self.dest.json("finish", json!({"file_id":file})).await?;
            Ok(size)
        }
        .await;
        let _ = self.source.json("close_read", json!({"source":key})).await;
        if let Some(key) = upload {
            let _ = self.dest.json("close_write", json!({"file_id":key})).await;
        }
        result
    }
    async fn run(&self) -> Result<()> {
        let prefix = if self.base.is_empty() {
            String::new()
        } else {
            format!("{}/", self.base)
        };
        for x in &self.selection {
            ensure!(
                x.strip_prefix(&prefix)
                    .is_some_and(|s| !s.is_empty() && !s.contains('/')),
                "INVALID_REQUEST: invalid selection"
            );
        }
        let mut p = json!({"paths":self.selection});
        let mut done = 0u64;
        let mut files = 0;
        self.update(json!({"bytes":0,"files":0,"resumed_bytes":0,"error":null}));
        loop {
            self.check()?;
            let page = self.source.json("plan", p).await?;
            self.update(json!({"total":page["total_bytes"],"skipped":page["skipped"]}));
            let entries = page["entries"]
                .as_array()
                .context("invalid transfer plan")?;
            for e in entries {
                self.check()?;
                let from = field(e, "path")?;
                ensure!(
                    self.selection.iter().any(|s| from == s
                        || from
                            .strip_prefix(s)
                            .is_some_and(|tail| tail.starts_with('/'))),
                    "invalid peer plan"
                );
                self.update(json!({"path":from}));
                let rel = from.strip_prefix(&prefix).context("invalid base")?;
                let to = if self.folder.is_empty() {
                    rel.to_owned()
                } else {
                    format!("{}/{rel}", self.folder)
                };
                if e["kind"] == "directory" {
                    self.dest.json("ensure", json!({"path":to})).await?;
                } else {
                    ensure!(e["kind"] == "file", "invalid plan kind");
                    done = done
                        .checked_add(self.file(from, &to, done).await?)
                        .context("byte count overflow")?;
                    files += 1;
                    self.update(json!({"bytes":done,"files":files}));
                }
            }
            if !page["next"].is_number() {
                break;
            }
            p = json!({"cursor":page["cursor"],"offset":page["next"]});
        }
        Ok(())
    }
}

type Jobs = Arc<Mutex<Option<Arc<Batch>>>>;
fn launch(job: Arc<Batch>, tasks: &mut JoinSet<()>) {
    job.paused.store(false, Ordering::Release);
    job.update(json!({"state":"running"}));
    tasks.spawn(async move {
        match job.run().await {
            Ok(()) => job.update(json!({"state":"complete"})),
            Err(e) => {
                let paused = job.paused.load(Ordering::Acquire);
                job.update(
                    json!({"state":if paused{"paused"}else{"failed"},"error":public_error(&e)}),
                );
            }
        }
    });
}
fn public_error(e: &anyhow::Error) -> String {
    let msg = e.to_string();
    if let Some((code, _)) = msg.split_once(':') {
        if matches!(
            code,
            "FORBIDDEN"
                | "DESTINATION_EXISTS"
                | "INVALID_REQUEST"
                | "CONFLICT"
                | "SHARE_DISABLED"
                | "NOT_FOUND"
                | "PAUSED"
                | "IO_ERROR"
        ) {
            return code.into();
        }
    }
    if let Some(err) = e.downcast_ref::<io::Error>() {
        return match err.kind() {
            io::ErrorKind::AlreadyExists => "DESTINATION_EXISTS",
            io::ErrorKind::NotFound => "NOT_FOUND",
            io::ErrorKind::PermissionDenied => "FORBIDDEN",
            io::ErrorKind::InvalidInput => "INVALID_REQUEST",
            _ => "IO_ERROR",
        }
        .into();
    }
    "IO_ERROR".into()
}

async fn command(
    client: &Client,
    jobs: &Jobs,
    tasks: &mut JoinSet<()>,
    m: &str,
    p: Value,
) -> Result<Value> {
    let side = || match p["side"].as_str() {
        Some("remote") => Ok(true),
        Some("local") => Ok(false),
        _ => bail!("INVALID_REQUEST: side"),
    };
    match m {
        "share" | "unshare" => {
            let path = if m == "share" {
                Some(PathBuf::from(field(&p, "path")?))
            } else {
                None
            };
            let store = client.local.clone();
            Ok(tokio::task::spawn_blocking(move || {
                let mut store = store.lock().unwrap();
                store.share(path.as_deref())?;
                // A local explicit share/revocation supersedes automatic bookmarks.
                store.bookmarks.clear();
                store.op("status", &Value::Null, &[], false)
            })
            .await??
            .value)
        }
        "status" | "root.select" | "list" | "mkdir" | "delete" | "rename" => {
            Ok(client.op(side()?, m, p, vec![]).await?.value)
        }
        "copy" => {
            let running = jobs
                .lock()
                .unwrap()
                .as_ref()
                .is_some_and(|b| b.state.lock().unwrap()["state"] == "running");
            ensure!(!running, "CONFLICT: transfer already running");
            let remote = side()?;
            let batch = Arc::new(Batch {
                id: Uuid::new_v4(),
                source: Side::select(client.clone(), remote).await?,
                dest: Side::select(client.clone(), !remote).await?,
                selection: names(&p)?,
                base: field(&p, "base")?.into(),
                folder: field(&p, "destination")?.into(),
                paused: AtomicBool::new(false),
                epoch: client.epoch.load(Ordering::Acquire),
                state: Mutex::new(json!({})),
            });
            ensure!(
                id(&p, "source_lease")? == batch.source.lease
                    && id(&p, "destination_lease")? == batch.dest.lease,
                "CONFLICT: shared folder changed"
            );
            let key = batch.id;
            launch(batch.clone(), tasks);
            *jobs.lock().unwrap() = Some(batch);
            Ok(json!({"job_id":key}))
        }
        "job" | "pause" | "resume" => {
            let Some(job) = jobs.lock().unwrap().clone() else {
                return Ok(json!({"state":"idle"}));
            };
            if m != "job" {
                ensure!(id(&p, "job_id")? == job.id, "CONFLICT: job changed");
            }
            match m {
                "pause" => job.paused.store(true, Ordering::Release),
                "resume" => {
                    ensure!(
                        matches!(
                            job.state.lock().unwrap()["state"].as_str(),
                            Some("paused" | "failed")
                        ),
                        "CONFLICT: job active"
                    );
                    let source = Side::select(client.clone(), job.source.remote).await?;
                    let dest = Side::select(client.clone(), job.dest.remote).await?;
                    ensure!(
                        source.share_id == job.source.share_id
                            && dest.share_id == job.dest.share_id,
                        "CONFLICT: choose the new share"
                    );
                    let next = Arc::new(Batch {
                        id: job.id,
                        source,
                        dest,
                        selection: job.selection.clone(),
                        base: job.base.clone(),
                        folder: job.folder.clone(),
                        paused: AtomicBool::new(false),
                        epoch: client.epoch.load(Ordering::Acquire),
                        state: Mutex::new(job.state.lock().unwrap().clone()),
                    });
                    launch(next.clone(), tasks);
                    *jobs.lock().unwrap() = Some(next);
                    return Ok(json!({"job_id":job.id,"state":"running"}));
                }
                _ => {}
            }
            let mut v = job.state.lock().unwrap().clone();
            v["job_id"] = json!(job.id);
            Ok(v)
        }
        _ => bail!("INVALID_REQUEST: unknown file operation"),
    }
}

// A single ordered writer pairs each control envelope with its optional binary
// frame. Cap pending requests and all payloads before allocating worker tasks.
async fn receive(pc: &RtcEngine, label: &str) -> Result<(Value, Vec<u8>)> {
    let text = pc.recv_text(label, Duration::from_secs(86400)).await?;
    ensure!(text.len() <= FRAME, "oversized control frame");
    let v: Value = serde_json::from_str(&text)?;
    let len = number(&v, "length")?;
    ensure!(len <= FILE_CHUNK_MAX as u64 + 45, "oversized file chunk");
    let bytes = if len > 0 {
        let b = pc.recv_binary(DATA, Duration::from_secs(15)).await?;
        ensure!(b.len() as u64 == len, "missing file chunk");
        b
    } else {
        vec![]
    };
    Ok((v, bytes))
}

pub(super) async fn run(mut ctx: FeatureContext) -> Result<()> {
    struct Lifetime(Arc<AtomicBool>);
    impl Drop for Lifetime {
        fn drop(&mut self) {
            self.0.store(false, Ordering::Release);
        }
    }
    let lifetime = Lifetime(Arc::new(AtomicBool::new(true)));
    fs::create_dir_all(&ctx.root)?;
    let mut store = Store {
        private: ctx.root.clone(),
        alive: lifetime.0.clone(),
        file_epoch: ctx.file_epoch.clone(),
        seen_epoch: ctx.file_epoch.load(Ordering::Acquire),
        share_id: Uuid::new_v4(),
        peer: ctx.peer,
        sid: ctx.sid,
        host: ctx.host,
        grants: ctx.grants.clone(),
        lease: Uuid::new_v4(),
        root: None,
        bookmarks: Vec::new(),
        reads: HashMap::new(),
        writes: HashMap::new(),
        pages: VecDeque::new(),
    };
    if ctx.account_capability {
        if let Some(home) = std::env::home_dir() {
            store.bookmarks = account_folders(&home);
            for i in 0..store.bookmarks.len() {
                let path = store.bookmarks[i].path.clone();
                if store.share(Some(&path)).is_ok() {
                    break;
                }
            }
        }
    }
    let store = Arc::new(Mutex::new(store));
    let (wire, mut outgoing) = mpsc::channel::<(Value, Vec<u8>)>(24);
    let pending = Pending::default();
    let client = Client {
        local: store.clone(),
        epoch: ctx.file_epoch.clone(),
        wire: wire.clone(),
        pending: pending.clone(),
    };
    let jobs: Jobs = Arc::default();
    let mut tasks = JoinSet::new();
    let (tx, mut incoming) = mpsc::channel(8);
    let pc = ctx.pc.clone();
    let label = ctx.label;
    tasks.spawn(async move {
        while let Ok(packet) = receive(&pc, label).await {
            if tx.send(packet).await.is_err() {
                break;
            }
        }
    });
    let pc = ctx.pc.clone();
    let send_epoch = ctx.file_epoch.clone();
    tasks.spawn(async move {
        while let Some((mut header, mut bytes)) = outgoing.recv().await {
            if header["epoch"].as_u64() != Some(send_epoch.load(Ordering::Acquire) as u64) {
                bytes.clear();
                if header["reply"].is_string() {
                    header["result"] = Value::Null;
                    header["error"] = json!("FORBIDDEN");
                } else {
                    header["op"] = json!("expired");
                    header["params"] = Value::Null;
                }
            }
            header["length"] = json!(bytes.len());
            let text = header.to_string();
            if text.len() > FRAME
                || pc.send_text(label, &text).await.is_err()
                || (!bytes.is_empty() && pc.send_binary(DATA, &bytes).await.is_err())
            {
                break;
            }
        }
    });
    // Local commands are serialized, independently of the receive loop: a
    // request may await its peer while that peer is simultaneously asking us.
    let (local_tx, mut local_rx) = mpsc::channel::<super::FeatureCommand>(16);
    let jobs_local = jobs.clone();
    tasks.spawn(async move {
        let mut jobs_tasks = JoinSet::new();
        while let Some(cmd) = local_rx.recv().await {
            while jobs_tasks.try_join_next().is_some() {}
            let method = cmd.method.strip_prefix("fs.").unwrap_or("");
            let outcome = command(&client, &jobs_local, &mut jobs_tasks, method, cmd.params).await;
            let _ = cmd
                .reply
                .send(outcome.map_err(|e| anyhow!("{}", public_error(&e))));
        }
    });
    let (in_tx, mut in_rx) = mpsc::channel::<(Uuid, u64, String, Value, Vec<u8>)>(12);
    let worker = store.clone();
    tasks.spawn(async move {
        while let Some((key, epoch, m, p, bytes)) = in_rx.recv().await {
            let worker = worker.clone();
            let result = tokio::task::spawn_blocking(move || {
                let mut store = worker.lock().unwrap();
                ensure!(
                    epoch == store.file_epoch.load(Ordering::Acquire) as u64,
                    "FORBIDDEN: stale file request"
                );
                store.op(&m, &p, &bytes, true)
            })
            .await;
            let (head, bytes) = match result {
                Ok(Ok(packet)) => (
                    json!({"reply":key,"epoch":epoch,"result":packet.value}),
                    packet.bytes,
                ),
                Ok(Err(e)) => (
                    json!({"reply":key,"epoch":epoch,"error":public_error(&e)}),
                    vec![],
                ),
                Err(_) => break,
            };
            if wire.send((head, bytes)).await.is_err() {
                break;
            }
        }
    });
    let mut epoch = ctx.file_epoch.load(Ordering::Acquire);
    loop {
        tokio::select! {
            cmd=ctx.commands.recv()=>{let Some(cmd)=cmd else{break};if let Err(e)=local_tx.try_send(cmd){let _=e.into_inner().reply.send(Err(anyhow!("CONFLICT: file service busy")));}}
            result=ctx.grants.changed()=>{if result.is_err(){break}let current=ctx.file_epoch.load(Ordering::Acquire);
                if current!=epoch{
                    if let Some(job)=jobs.lock().unwrap().as_ref(){if job.epoch!=current {job.paused.store(true,Ordering::Release);}}
                    let store=store.clone();tokio::task::spawn_blocking(move||store.lock().unwrap().sync_epoch()).await?;
                }epoch=current;
            }
            packet=incoming.recv()=>{let Some((header,bytes))=packet else{break};
                if header["reply"].is_string(){let key=id(&header,"reply")?;if let Some(tx)=pending.lock().unwrap().remove(&key){
                    let _=tx.send(if header["epoch"].as_u64()!=Some(ctx.file_epoch.load(Ordering::Acquire)as u64){Err(anyhow!("FORBIDDEN: old file response"))}else if let Some(e)=header["error"].as_str(){Err(anyhow!("{e}: peer file operation failed"))}
                        else{Ok(Packet{value:header["result"].clone(),bytes})});}}
                else{let key=id(&header,"id")?;let m=field(&header,"op")?.to_owned();
                    in_tx.try_send((key,number(&header,"epoch")?,m,header["params"].clone(),bytes)).map_err(|_|anyhow!("too many file requests"))?;}
            }
            _=tasks.join_next()=>break,
        }
    }
    if let Some(job) = jobs.lock().unwrap().as_ref() {
        job.paused.store(true, Ordering::Release);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    fn fixture(root: PathBuf, peer: Uuid, host: bool) -> (Store, watch::Sender<Vec<String>>) {
        let (tx, rx) = watch::channel(vec!["file.read".into(), "file.write".into()]);
        fs::create_dir_all(&root).unwrap();
        (
            Store {
                private: root,
                alive: Arc::new(AtomicBool::new(true)),
                file_epoch: Arc::new(AtomicU32::new(0)),
                seen_epoch: 0,
                share_id: Uuid::new_v4(),
                peer,
                sid: Uuid::new_v4(),
                host,
                grants: rx,
                lease: Uuid::new_v4(),
                root: None,
                bookmarks: Vec::new(),
                reads: HashMap::new(),
                writes: HashMap::new(),
                pages: VecDeque::new(),
            },
            tx,
        )
    }

    #[test]
    fn same_account_bookmarks_resolve_locally_and_invalidate_stale_handles() {
        let root = tempdir().unwrap();
        let common = root.path().join("home");
        for dir in ["Downloads", "Documents", ".ssh"] {
            fs::create_dir_all(common.join(dir)).unwrap();
        }
        #[cfg(unix)]
        std::os::unix::fs::symlink(common.join(".ssh"), common.join("Desktop")).unwrap();
        fs::write(common.join("Documents/report"), b"report").unwrap();
        let (mut store, grants) = fixture(root.path().join("private/inbox"), Uuid::new_v4(), true);
        let select = |store: &mut Store, key: &str| {
            store.op(
                "root.select",
                &json!({"root_id":key,"lease":store.lease}),
                &[],
                true,
            )
        };
        assert!(select(&mut store, "documents").is_err());
        store.bookmarks = account_folders(&common);
        let row = select(&mut store, "downloads").unwrap().value;
        assert_eq!(row["roots"].as_array().unwrap().len(), 2);
        assert_eq!(row["root_id"], "downloads");
        assert!(select(&mut store, "../.ssh").is_err());
        let old = store.lease;
        let row = select(&mut store, "documents").unwrap().value;
        assert_eq!(row["root_id"], "documents");
        assert!(store
            .op("list", &json!({"lease":old, "path":""}), &[], true)
            .is_err());
        assert_eq!(
            store
                .op("list", &json!({"lease":store.lease, "path":""}), &[], true)
                .unwrap()
                .value["entries"][0]["path"],
            "report"
        );
        grants.send(vec![]).unwrap();
        assert!(select(&mut store, "downloads").is_err());
    }

    #[test]
    fn approved_root_and_digest_bound_partial_survives_session_replacement() {
        let t = tempdir().unwrap();
        let peer = Uuid::new_v4();
        let private = t.path().join("inbox").join(peer.to_string());
        let folder = t.path().join("shared");
        fs::create_dir(&folder).unwrap();
        let (mut first, _grants) = fixture(private.clone(), peer, true);
        first.share(Some(&folder)).unwrap();
        let old_lease = first.lease;
        let payload = b"two frames";
        let sha = rd_transfer::sha256_bytes(payload);
        let offer = json!({"path":"video","size":payload.len(),"sha256":sha,"lease":old_lease});
        let put = first.op("put", &offer, &[], true).unwrap();
        let key = id(&put.value, "file_id").unwrap();
        let bytes = encode_file_chunk(first.sid, 1, key, 0, &payload[..3]).unwrap();
        first
            .op("write", &json!({"lease":old_lease}), &bytes, true)
            .unwrap();
        #[cfg(unix)]
        let _inherited_fd = first.writes[&key]._lock.0.try_clone().unwrap();
        drop(first);
        let (mut next, _grants) = fixture(private, peer, true);
        assert!(next
            .op("list", &json!({"lease":old_lease,"path":""}), &[], true)
            .is_err());
        next.share(Some(&folder)).unwrap();
        let mut offer = offer;
        assert!(next.op("put", &offer, &[], true).is_err());
        offer["lease"] = json!(next.lease);
        let put = next.op("put", &offer, &[], true).unwrap();
        assert_eq!(put.value["offset"], 3);
        assert_eq!(
            put.value["prefix_sha256"],
            rd_transfer::sha256_bytes(&payload[..3])
        );
        let fresh = id(&put.value, "file_id").unwrap();
        assert_ne!(fresh, key);
        let p = json!({"lease":next.lease,"file_id":fresh});
        assert!(next.op("write", &p, &bytes, true).is_err());
        let stale = encode_file_chunk(next.sid, 2, fresh, 3, &payload[3..]).unwrap();
        assert!(next.op("write", &p, &stale, true).is_err());
        let valid = encode_file_chunk(next.sid, 1, fresh, 3, &payload[3..]).unwrap();
        next.op("write", &p, &valid, true).unwrap();
        next.op("finish", &p, &[], true).unwrap();
        assert_eq!(fs::read(folder.join("video")).unwrap(), payload);
    }

    #[test]
    fn rapid_off_on_invalidates_open_files_cached_directory_pages_and_pending_batches() {
        let t = tempdir().unwrap();
        let shared = t.path().join("share");
        fs::create_dir(&shared).unwrap();
        fs::write(shared.join("source"), b"abcd").unwrap();
        let (mut store, tx) = fixture(t.path().join("inbox/peer"), Uuid::new_v4(), true);
        store.share(Some(&shared)).unwrap();
        let old = store.lease;
        let source = store
            .op("source", &json!({"lease":old,"path":"source"}), &[], true)
            .unwrap()
            .value;
        let page = store
            .op("list", &json!({"lease":old,"path":""}), &[], true)
            .unwrap()
            .value;
        let offer =
            json!({"lease":old,"path":"dest","size":4,"sha256":rd_transfer::sha256_bytes(b"abcd")});
        let sink = store.op("put", &offer, &[], true).unwrap().value;
        let wire_id = id(&sink, "file_id").unwrap();
        let raw = encode_file_chunk(store.sid, 1, wire_id, 0, b"ab").unwrap();
        store.file_epoch.store(1, Ordering::Release);
        tx.send_replace(vec![]);
        store.file_epoch.store(2, Ordering::Release);
        tx.send_replace(vec!["file.read".into(), "file.write".into()]);
        assert!(store
            .op("write", &json!({"lease":old}), &raw, true)
            .is_err());
        assert!(store
            .op("plan", &json!({"lease":old,"paths":["source"]}), &[], true)
            .is_err());
        let lease = store.lease;
        assert_ne!(old, lease);
        assert!(store
            .op(
                "chunk",
                &json!({"lease":lease,"source":source["source"],"file_id":wire_id,"offset":0}),
                &[],
                true
            )
            .is_err());
        assert!(store
            .op(
                "list",
                &json!({"lease":lease,"cursor":page["cursor"],"offset":0}),
                &[],
                true
            )
            .is_err());
        let mut offer = offer;
        offer["lease"] = json!(lease);
        let fresh = store.op("put", &offer, &[], true).unwrap().value;
        assert_ne!(fresh["file_id"], sink["file_id"]);
        assert!(store
            .op("write", &json!({"lease":lease}), &raw, true)
            .is_err());
        assert!(!shared.join("dest").exists());
    }

    #[test]
    fn directional_grants_apply_to_metadata_and_mutations_at_each_endpoint() {
        let t = tempdir().unwrap();
        let share = t.path().join("share");
        fs::create_dir(&share).unwrap();
        for host in [true, false] {
            let (mut store, tx) = fixture(t.path().join("inbox/peer"), Uuid::new_v4(), host);
            assert!(store.share(Some(t.path())).is_err());
            assert!(store.share(Some(&t.path().join("inbox"))).is_err());
            store.share(Some(&share)).unwrap();
            let p = json!({"lease":store.lease,"path":""});
            tx.send_replace(vec![if host { "file.write" } else { "file.read" }.into()]);
            assert!(store.op("list", &p, &[], true).is_err());
            let mut sub = p.clone();
            sub["path"] = json!(if host { "host" } else { "viewer" });
            store.op("mkdir", &sub, &[], true).unwrap();
            tx.send_replace(vec![if host { "file.read" } else { "file.write" }.into()]);
            store.op("list", &p, &[], true).unwrap();
            sub["paths"] = json!([sub["path"]]);
            sub["confirmed"] = Value::Bool(true);
            assert!(store.op("delete", &sub, &[], true).is_err());
            drop(tx);
            assert!(store.op("list", &p, &[], true).is_err());
        }
    }
}
