//! Session actor for the authenticated remote terminal channel (`rd.term.v1`).
//! Defaults to the real OS PTY manager (`openpty` / `ConPTY`) strictly bound to
//! signed `terminal` scope, `answer_hash`-authenticated `ready.extensions`, and
//! per-peer `Domain` isolation. Set `RD_TERMINAL_MODE=demo` for memory-only echo.
use super::FeatureContext;
use anyhow::{anyhow, bail, ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use rd_terminal::{
    demo::{demo_handler, TerminalHandler},
    protocol::{ClientFrame, Command, Connection, ErrorCode, Event, ServerFrame, CHANNEL},
    TerminalManager, MAX_DATA_BYTES,
};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::sync::oneshot;
use uuid::Uuid;

const MAX_DOMAINS: usize = 32;
const MAX_PENDING: usize = 32;
const REPLY_TIMEOUT: Duration = Duration::from_secs(10);
const PTY_POLL_INTERVAL: Duration = Duration::from_millis(15);

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct Domain {
    peer: Uuid,
    key_version: u32,
    temporary_session: Option<Uuid>,
}

enum ConsoleBackend {
    Pty {
        manager: Arc<TerminalManager>,
        connection: Option<Connection>,
    },
    Demo(Box<dyn TerminalHandler>),
}

impl ConsoleBackend {
    fn create() -> Self {
        if std::env::var("RD_TERMINAL_MODE").as_deref() == Ok("demo") {
            return Self::Demo(demo_handler());
        }
        Self::Pty {
            manager: Arc::new(TerminalManager::default()),
            connection: None,
        }
    }

    fn mode(&self) -> &'static str {
        match self {
            Self::Pty { .. } => "pty",
            Self::Demo(_) => "demo",
        }
    }

    fn on_acquire(&mut self) {
        if let Self::Pty {
            manager,
            connection,
        } = self
        {
            *connection = Some(Connection::new(manager.clone()));
        }
    }

    fn overview(&self) -> (usize, usize) {
        match self {
            Self::Pty {
                manager,
                connection,
            } => (
                manager.list().len(),
                connection
                    .as_ref()
                    .map(|conn| conn.attached_ids().count())
                    .unwrap_or(0),
            ),
            Self::Demo(demo) => demo.overview(),
        }
    }

    fn detach_all(&mut self) {
        match self {
            Self::Pty { connection, .. } => {
                // Dropping Connection releases all Attachments while keeping
                // background PTY tabs alive in TerminalManager.
                *connection = None;
            }
            Self::Demo(demo) => demo.detach_all(),
        }
    }

    fn dispatch(&mut self, wire: &[u8]) -> Vec<ServerFrame> {
        match self {
            Self::Pty {
                manager,
                connection,
            } => {
                let conn = connection.get_or_insert_with(|| Connection::new(manager.clone()));
                let mut frames = vec![conn.dispatch(wire)];
                frames.extend(Self::drain_pty(conn));
                frames
            }
            Self::Demo(demo) => demo.dispatch(wire),
        }
    }

    fn drain_output(&mut self) -> Vec<ServerFrame> {
        match self {
            Self::Pty {
                connection: Some(conn),
                ..
            } => Self::drain_pty(conn),
            _ => Vec::new(),
        }
    }

    fn drain_pty(conn: &mut Connection) -> Vec<ServerFrame> {
        let ids: Vec<Uuid> = conn.attached_ids().collect();
        let mut frames = Vec::new();
        for id in ids {
            for _ in 0..64 {
                match conn.poll_output(id, Duration::ZERO) {
                    Ok(Some(frame)) => {
                        let ended = matches!(frame.event, Event::End { .. } | Event::Error(_));
                        frames.push(frame);
                        if ended {
                            break;
                        }
                    }
                    Ok(None) | Err(_) => break,
                }
            }
        }
        frames
    }
}

struct Slot {
    active: Option<(Uuid, Uuid)>,
    console: ConsoleBackend,
    last_used: Instant,
}

/// Scoped to a single login. Host grants are checked anew on every connection.
#[derive(Default)]
pub(crate) struct Registry {
    slots: Mutex<HashMap<Domain, Slot>>,
}

impl Registry {
    pub(crate) fn revoke(&self, peer: Uuid) {
        self.slots
            .lock()
            .expect("terminal registry")
            .retain(|domain, _| domain.peer != peer);
    }

    fn acquire(self: &Arc<Self>, domain: Domain, sid: Uuid) -> Result<Lease> {
        let mut slots = self.slots.lock().expect("terminal registry");
        ensure!(
            !slots
                .keys()
                .any(|d| d.peer == domain.peer && d.key_version > domain.key_version),
            "FORBIDDEN: obsolete device identity"
        );
        slots.retain(|d, _| d.peer != domain.peer || d.key_version == domain.key_version);
        if !slots.contains_key(&domain) && slots.len() >= MAX_DOMAINS {
            let expired = slots
                .iter()
                .filter(|(_, slot)| slot.active.is_none())
                .min_by_key(|(_, slot)| slot.last_used)
                .map(|(key, _)| *key);
            let Some(expired) = expired else {
                bail!("CONFLICT: terminal owner limit reached")
            };
            slots.remove(&expired);
        }
        let slot = slots.entry(domain).or_insert_with(|| Slot {
            active: None,
            console: ConsoleBackend::create(),
            last_used: Instant::now(),
        });
        ensure!(
            slot.active.is_none(),
            "CONFLICT: terminal is in another live session"
        );
        slot.console.on_acquire();
        let token = (sid, Uuid::new_v4());
        slot.active = Some(token);
        Ok(Lease {
            registry: self.clone(),
            domain,
            token,
        })
    }
}

struct Lease {
    registry: Arc<Registry>,
    domain: Domain,
    token: (Uuid, Uuid),
}
impl Lease {
    // A superseded session must never revoke a later grant for the same peer.
    // Handle loss of authorization in the receive/send branches too: an early
    // return there must discard saved output before normal detach can retain it.
    fn check_grant(&self, granted: bool) -> Result<()> {
        if granted {
            return Ok(());
        }
        let mut slots = self.registry.slots.lock().expect("terminal registry");
        if slots
            .get(&self.domain)
            .is_some_and(|s| s.active == Some(self.token))
        {
            slots.retain(|d, _| d.peer != self.domain.peer);
        }
        bail!("FORBIDDEN: terminal permission revoked")
    }

    fn with<T>(&self, f: impl FnOnce(&mut ConsoleBackend) -> T) -> Result<T> {
        let mut slots = self.registry.slots.lock().expect("terminal registry");
        let slot = slots
            .get_mut(&self.domain)
            .filter(|s| s.active == Some(self.token))
            .context("FORBIDDEN: terminal access revoked")?;
        Ok(f(&mut slot.console))
    }
    fn overview(&self) -> Result<Value> {
        let (mode, (count, attached)) = self.with(|c| (c.mode(), c.overview()))?;
        Ok(json!({"mode":mode,"count":count,"attached":attached}))
    }
}
impl Drop for Lease {
    fn drop(&mut self) {
        let mut slots = self.registry.slots.lock().expect("terminal registry");
        if let Some(slot) = slots
            .get_mut(&self.domain)
            .filter(|s| s.active == Some(self.token))
        {
            if self.domain.temporary_session.is_some() || slot.console.overview().0 == 0 {
                slots.remove(&self.domain);
            } else {
                slot.console.detach_all();
                slot.active = None;
                slot.last_used = Instant::now();
            }
        }
    }
}

fn has_scope(ctx: &FeatureContext) -> bool {
    ctx.grants.borrow().iter().any(|s| s == "terminal")
}

fn rpc_error(code: ErrorCode) -> anyhow::Error {
    let rpc = match code {
        ErrorCode::InvalidFrame | ErrorCode::TooLarge | ErrorCode::InvalidInput => {
            "INVALID_MESSAGE"
        }
        ErrorCode::NotFound => "NOT_FOUND",
        ErrorCode::NotAttached | ErrorCode::PermissionDenied => "FORBIDDEN",
        ErrorCode::Busy => "CONFLICT",
        ErrorCode::Closed | ErrorCode::Io => "CAPABILITY_UNAVAILABLE",
    };
    anyhow!("{rpc}: terminal {code:?}")
}

fn notice(name: &str, sid: Uuid, mut params: Value) {
    params["sid"] = json!(sid);
    params["generation"] = json!(1);
    crate::event(name, params);
}

async fn host(mut ctx: FeatureContext) -> Result<()> {
    ensure!(has_scope(&ctx), "FORBIDDEN: terminal permission required");
    let lease = ctx.terminal_registry.acquire(
        Domain {
            peer: ctx.peer,
            key_version: ctx.peer_key_version,
            temporary_session: (!ctx.persistent_peer).then_some(ctx.sid),
        },
        ctx.sid,
    )?;
    let mut previous = None;
    let mut pump = tokio::time::interval(PTY_POLL_INTERVAL);
    pump.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        lease.check_grant(has_scope(&ctx))?;
        let overview = lease.overview()?;
        if previous.as_ref() != Some(&overview) {
            notice("terminal.changed", ctx.sid, overview.clone());
            previous = Some(overview.clone());
        }
        tokio::select! { biased;
            changed = ctx.grants.changed() => if changed.is_err() { break },
            req = ctx.commands.recv() => {
                let Some(req) = req else { break };
                let answer = if req.method == "terminal.overview" {
                    lease.overview()
                } else { Err(anyhow!("FORBIDDEN: host terminal view is read-only")) };
                let _ = req.reply.send(answer);
            }
            raw = ctx.pc.recv_text(ctx.label, Duration::from_secs(86400)) => {
                let raw = raw?;
                lease.check_grant(has_scope(&ctx))?;
                let frames = lease.with(|c| c.dispatch(raw.as_bytes()))?;
                for frame in frames {
                    lease.check_grant(has_scope(&ctx))?;
                    lease.with(|_| ())?;
                    let wire = serde_json::to_string(&frame)?;
                    tokio::time::timeout(REPLY_TIMEOUT,ctx.pc.send_text(ctx.label,&wire)).await??;
                }
            }
            _ = pump.tick() => {
                let frames = lease.with(|c| c.drain_output())?;
                for frame in frames {
                    lease.check_grant(has_scope(&ctx))?;
                    lease.with(|_| ())?;
                    let wire = serde_json::to_string(&frame)?;
                    tokio::time::timeout(REPLY_TIMEOUT,ctx.pc.send_text(ctx.label,&wire)).await??;
                }
            }
        }
    }
    Ok(())
}

struct Pending {
    command: Command,
    deadline: Instant,
    reply: oneshot::Sender<Result<Value>>,
}

#[derive(Default)]
struct Viewer {
    id: u32,
    pending: HashMap<u32, Pending>,
    cursors: HashMap<Uuid, u64>,
}

impl Viewer {
    fn make(&self, method: &str, params: &Value, id: u32) -> Result<(String, Command)> {
        let name = method
            .strip_prefix("terminal.")
            .context("invalid terminal method")?;
        let mut fields = params
            .as_object()
            .context("INVALID_MESSAGE: expected terminal fields")?
            .clone();
        fields.remove("sid");
        fields.remove("generation");
        for reserved in ["v", "id", "op"] {
            ensure!(
                !fields.contains_key(reserved),
                "INVALID_MESSAGE: reserved frame field"
            );
        }
        fields.insert("v".into(), json!(CHANNEL));
        fields.insert("id".into(), json!(id));
        fields.insert("op".into(), json!(format!("term.{name}")));
        let wire = serde_json::to_string(&fields)?;
        let req = ClientFrame::decode(wire.as_bytes()).map_err(|f| match f.event {
            Event::Error(error) => rpc_error(error.code),
            _ => anyhow!("INVALID_MESSAGE: malformed terminal request"),
        })?;
        if let Command::Data { term_id, .. } = &req.command {
            ensure!(
                self.cursors.contains_key(term_id),
                "FORBIDDEN: attach before sending input"
            );
        }
        Ok((wire, req.command))
    }

    async fn request(&mut self, ctx: &FeatureContext, req: super::FeatureCommand) -> Result<()> {
        let id = self
            .id
            .checked_add(1)
            .context("terminal request id exhausted")?;
        let request = if self.pending.len() >= MAX_PENDING {
            Err(anyhow!("CONFLICT: terminal request limit reached"))
        } else {
            self.make(&req.method, &req.params, id)
        };
        let (wire, command) = match request {
            Ok(request) => request,
            Err(error) => {
                let _ = req.reply.send(Err(error));
                return Ok(());
            }
        };
        tokio::time::timeout(REPLY_TIMEOUT, ctx.pc.send_text(ctx.label, &wire)).await??;
        self.id = id;
        self.pending.insert(
            id,
            Pending {
                command,
                deadline: Instant::now() + REPLY_TIMEOUT,
                reply: req.reply,
            },
        );
        Ok(())
    }

    fn receive(&mut self, sid: Uuid, raw: &str) -> Result<()> {
        ensure!(raw.len() <= 128 * 1024, "oversized terminal response");
        let frame: ServerFrame = serde_json::from_str(raw)?;
        if let Some(id) = frame.id {
            let p = self
                .pending
                .remove(&id)
                .context("uncorrelated terminal reply")?;
            if let Event::Error(error) = frame.event {
                let _ = p.reply.send(Err(rpc_error(error.code)));
                return Ok(());
            }
            let result = self.confirm(&p.command, frame.event);
            let valid = result.is_ok();
            if valid {
                if let Command::Close { term_id } = p.command {
                    notice("terminal.end", sid, json!({"term_id":term_id}));
                }
            }
            let _ = p.reply.send(result);
            ensure!(valid, "invalid terminal response");
            return Ok(());
        }
        match frame.event {
            Event::Data {
                term_id,
                seq,
                data,
                truncated,
            } => {
                let cursor = self
                    .cursors
                    .get_mut(&term_id)
                    .context("unsolicited terminal output")?;
                ensure!(
                    seq == *cursor || truncated && seq > *cursor,
                    "terminal output cursor mismatch"
                );
                let bytes = STANDARD.decode(&data)?;
                ensure!(
                    !bytes.is_empty() && bytes.len() <= MAX_DATA_BYTES,
                    "invalid terminal output length"
                );
                *cursor = seq
                    .checked_add(bytes.len() as u64)
                    .context("terminal cursor overflow")?;
                notice(
                    "terminal.output",
                    sid,
                    json!({"term_id":term_id,"seq":seq,"data":data,"truncated":truncated}),
                );
            }
            Event::End { term_id } => {
                self.cursors
                    .remove(&term_id)
                    .context("unsolicited terminal end")?;
                notice("terminal.end", sid, json!({"term_id":term_id}));
            }
            Event::Error(e) => bail!("terminal transport error: {}", e.message),
            _ => bail!("unexpected terminal notification"),
        }
        Ok(())
    }

    fn confirm(&mut self, command: &Command, event: Event) -> Result<Value> {
        let value = match (command, event) {
            (Command::List, Event::List { tabs }) => {
                ensure!(tabs.len() <= 8, "terminal tab limit exceeded");
                json!({"tabs":tabs})
            }
            (Command::Open { .. }, Event::Info { term }) => json!({"term":term}),
            (Command::Attach { term_id, since_seq }, Event::Info { term })
                if *term_id == term.term_id =>
            {
                let cursor = since_seq.unwrap_or(term.first_seq);
                ensure!(
                    term.attached && term.first_seq <= term.next_seq && cursor <= term.next_seq,
                    "invalid terminal attach cursor"
                );
                self.cursors.insert(*term_id, cursor);
                json!({"term":term})
            }
            (
                Command::Resize { term_id, .. }
                | Command::Rename { term_id, .. }
                | Command::Status { term_id },
                Event::Info { term },
            ) if *term_id == term.term_id => json!({"term":term}),
            (
                Command::Close { term_id } | Command::Detach { term_id },
                Event::Ack { term_id: id },
            ) if *term_id == id => {
                self.cursors.remove(term_id);
                json!({"term_id":id})
            }
            (Command::Data { term_id, .. }, Event::Ack { term_id: id }) if *term_id == id => {
                json!({"term_id":id})
            }
            _ => bail!("unexpected terminal response"),
        };
        Ok(value)
    }
}

impl Drop for Viewer {
    fn drop(&mut self) {
        for (_, p) in self.pending.drain() {
            let _ = p.reply.send(Err(anyhow!(
                "CAPABILITY_UNAVAILABLE: terminal session ended"
            )));
        }
    }
}

async fn viewer(mut ctx: FeatureContext) -> Result<()> {
    let mut state = Viewer::default();
    let mut timer = tokio::time::interval(Duration::from_secs(1));
    loop {
        ensure!(has_scope(&ctx), "FORBIDDEN: terminal permission required");
        tokio::select! { biased;
            changed = ctx.grants.changed()=>if changed.is_err(){ break },
            raw = ctx.pc.recv_text(ctx.label,Duration::from_secs(86400))=>{
                let raw=raw?;
                ensure!(has_scope(&ctx),"FORBIDDEN: terminal permission required");
                state.receive(ctx.sid,&raw)?;
            }
            req=ctx.commands.recv()=>{
                let Some(req)=req else{ break };
                state.request(&ctx,req).await?;
            }
            _=timer.tick()=>ensure!(state.pending.values().all(|p| p.deadline>Instant::now()),"terminal request timed out"),
        }
    }
    Ok(())
}

pub(super) async fn run(ctx: FeatureContext) -> Result<()> {
    if ctx.host {
        host(ctx).await
    } else {
        viewer(ctx).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn owner() -> Domain {
        Domain {
            peer: Uuid::new_v4(),
            key_version: 1,
            temporary_session: None,
        }
    }
    fn open(lease: &Lease) -> Uuid {
        lease
            .with(|console| {
                let frames = console.dispatch(br#"{"v":"rd.term.v1","op":"term.open","id":1}"#);
                match &frames[0].event {
                    Event::Info { term } => term.term_id,
                    other => panic!("unexpected response: {other:?}"),
                }
            })
            .unwrap()
    }
    fn found(lease: &Lease, id: Uuid) -> bool {
        lease
            .with(|c| {
                matches!(
                    &c.dispatch(
                        json!({"v":CHANNEL,"op":"term.status","id":2,"term_id":id})
                            .to_string()
                            .into_bytes()
                            .as_slice()
                    )[0]
                    .event,
                    Event::Info { .. }
                )
            })
            .unwrap()
    }

    #[test]
    fn credentials_and_explicit_regrant_bound_background_tabs() {
        let storage = Arc::new(Registry::default());
        let domain = owner();
        let sid = Uuid::new_v4();
        let first = storage.acquire(domain, sid).unwrap();
        let id = open(&first);
        first
            .with(|c| {
                c.dispatch(
                    json!({"v":CHANNEL,"op":"term.attach","id":3,"term_id":id})
                        .to_string()
                        .as_bytes(),
                )
            })
            .unwrap();
        assert!(storage.acquire(domain, Uuid::new_v4()).is_err());
        drop(first);
        let other = storage.acquire(owner(), Uuid::new_v4()).unwrap();
        assert!(!found(&other, id));
        let transient_sid = Uuid::new_v4();
        let temp = Domain {
            temporary_session: Some(transient_sid),
            ..domain
        };
        let assist = storage.acquire(temp, transient_sid).unwrap();
        assert!(!found(&assist, id));
        let assist_id = open(&assist);
        drop(assist);
        let assist = storage.acquire(temp, transient_sid).unwrap();
        assert!(!found(&assist, assist_id));
        let restored = storage.acquire(domain, Uuid::new_v4()).unwrap();
        assert!(found(&restored, id));
        assert_eq!(restored.overview().unwrap()["attached"], 0);
        let rotated = storage
            .acquire(
                Domain {
                    key_version: 2,
                    ..domain
                },
                Uuid::new_v4(),
            )
            .unwrap();
        assert!(restored.overview().is_err());
        assert!(assist.overview().is_err());
        assert!(!found(&rotated, id));
        assert!(storage.acquire(domain, Uuid::new_v4()).is_err());
        let new = open(&rotated);
        storage.revoke(domain.peer);
        assert!(rotated.overview().is_err());
        let fresh = storage
            .acquire(
                Domain {
                    key_version: 2,
                    ..domain
                },
                Uuid::new_v4(),
            )
            .unwrap();
        assert!(!found(&fresh, new));
    }

    #[test]
    fn late_revocation_only_clears_the_current_owners_tabs() {
        let storage = Arc::new(Registry::default());
        let domain = owner();
        let old = storage.acquire(domain, Uuid::new_v4()).unwrap();
        let rotated = Domain {
            key_version: 2,
            ..domain
        };
        let current = storage.acquire(rotated, Uuid::new_v4()).unwrap();
        let id = open(&current);
        let other = storage.acquire(owner(), Uuid::new_v4()).unwrap();
        let other_id = open(&other);

        assert!(old.check_grant(false).is_err());
        current.check_grant(true).unwrap();
        assert!(found(&current, id));
        assert!(current.check_grant(false).is_err());
        assert!(current.overview().is_err());
        drop(current);
        let reapproved = storage.acquire(rotated, Uuid::new_v4()).unwrap();
        assert!(!found(&reapproved, id));
        assert!(found(&other, other_id));
    }

    #[test]
    fn correlated_responses_and_offsets_are_enforced() {
        let mut viewer = Viewer::default();
        assert!(viewer
            .make("terminal.open", &json!({"sid":"test","cwd":"/"}), 1)
            .is_err());
        let id = Uuid::new_v4();
        assert!(viewer
            .make("terminal.data", &json!({"term_id":id,"data":"YQ=="}), 1)
            .is_err());
        viewer.cursors.insert(id, 4);
        let sid = Uuid::new_v4();
        let output = |seq, truncated| {
            json!({"v":CHANNEL,"op":"term.data","term_id":id,"seq":seq,"data":"YQ==","truncated":truncated}).to_string()
        };
        assert!(viewer.receive(sid, &output(2, true)).is_err());
        assert!(viewer.receive(sid, &output(7, false)).is_err());
        assert!(viewer.receive(sid, &output(7, true)).is_ok());
        assert!(viewer.receive(sid, &output(7, false)).is_err());
        assert!(viewer
            .receive(
                sid,
                &json!({"v":CHANNEL,"op":"term.ack","id":9,"term_id":id}).to_string()
            )
            .is_err());
    }
}
