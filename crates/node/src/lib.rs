//! Private JSON-RPC 2.0 transport inherited from the parent desktop application.
mod auth;
mod capability;
use capability::Capability;
mod close_reason;
mod connection;
mod device;
mod diagnostics;
mod display_control;
mod features;
mod guest;
mod handoff;
mod office;
mod pairings;
mod permissions;
mod profiles;
mod relay;
mod session;
mod telemetry;
mod virtual_display;
mod wake;
use anyhow::{anyhow, bail, ensure, Context, Result};
use rd_identity::{verify_frame, DeviceKeypair};
use rd_session::{ControlClient, Register, SignalClient, SocketAuth};
use serde_json::{json, Value};
use std::{collections::BTreeMap, io::Write, path::PathBuf, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    sync::{mpsc, oneshot},
    task::JoinHandle,
};
use uuid::Uuid;

pub fn init_logging(rpc: bool) {
    use tracing_subscriber::{
        filter::{LevelFilter, Targets},
        layer::SubscriberExt,
        util::SubscriberInitExt,
    };
    // This dependency formats the entire RTP payload on queue overflow. Keep media out of UI diagnostics.
    let filter = Targets::new()
        .with_default(if rpc {
            LevelFilter::ERROR
        } else {
            LevelFilter::INFO
        })
        .with_target("webrtc::peer_connection::driver", LevelFilter::OFF);
    tracing_subscriber::registry()
        .with(filter)
        .with(tracing_subscriber::fmt::layer().with_writer(std::io::stderr))
        .init();
}

pub(crate) fn val<'a>(p: &'a Value, k: &str) -> Result<&'a str> {
    p[k].as_str().with_context(|| format!("missing {k}"))
}
pub(crate) fn id(p: &Value, k: &str) -> Result<Uuid> {
    Ok(Uuid::parse_str(val(p, k)?)?)
}
fn line(v: Value) {
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    if serde_json::to_writer(&mut out, &v).is_ok() {
        let _ = out.write_all(b"\n");
        let _ = out.flush();
    }
}
pub(crate) fn event(name: &str, p: Value) {
    line(json!({"jsonrpc":"2.0","method":name,"params":p}))
}
pub(crate) struct Request {
    method: String,
    params: Value,
    reply: oneshot::Sender<Result<Value>>,
}
#[derive(Clone)]
struct Login {
    epoch: Uuid,
    guest: bool,
    terminal_registry: Arc<features::TerminalRegistry>,
    account: Uuid,
    key_version: u32,
    incoming_file: Option<PathBuf>,
    gamepad_auto: tokio::sync::watch::Sender<bool>,
    pairings: Arc<pairings::Pairings>,
    control: ControlClient,
    stun: Vec<String>,
    invite_ttl_seconds: i64,
    desktop_handoff: bool,
    id: Uuid,
    key: DeviceKeypair,
    wire: mpsc::Sender<Value>,
}
enum Incoming {
    Frame(Uuid, Value),
    SignalError(Uuid, Uuid, Value),
    Closed(Uuid, String),
    GuestLink(Uuid, bool),
    Finished(Uuid, Uuid, Result<()>),
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Role {
    Host,
    Viewer,
}
impl Role {
    fn name(self) -> &'static str {
        match self {
            Self::Host => "host",
            Self::Viewer => "viewer",
        }
    }
}
#[derive(Clone, Copy, Eq, PartialEq)]
enum NodeMode {
    Fixed(Role),
    Bidirectional,
}
impl NodeMode {
    fn supports(self, role: Role) -> bool {
        self == Self::Bidirectional || self == Self::Fixed(role)
    }
}
struct Pending {
    capability: Option<Capability>,
    peer: Uuid,
    frame: Value,
    peer_key: String,
    deadline: tokio::time::Instant,
}
const MAX_DESKTOP_VIEWERS: usize = 4;

fn desktop_viewer_slot(active: impl Iterator<Item = (Role, Uuid)>, peer: Uuid) -> bool {
    for (index, (role, connected)) in active.enumerate() {
        if role != Role::Viewer || connected == peer || index + 1 >= MAX_DESKTOP_VIEWERS {
            return false;
        }
    }
    true
}

struct Active {
    native_viewer: bool,
    capability: Option<Capability>,
    background: std::sync::Arc<std::sync::atomic::AtomicBool>,
    role: Role,
    sid: Uuid,
    peer: Uuid,
    public: String,
    version: u32,
    signal: mpsc::Sender<Value>,
    relay_reply: relay::Reply,
    cmd: mpsc::Sender<Request>,
    task: JoinHandle<()>,
    capture_done: mpsc::Receiver<()>,
    invite_hash: Arc<std::sync::OnceLock<String>>,
    handoff_offer: bool,
    account_desktop: bool,
}
impl Drop for Active {
    fn drop(&mut self) {
        self.task.abort()
    }
}
struct Node {
    mode: NodeMode,
    policy: device::IncomingPolicy,
    local_signals: std::collections::VecDeque<Uuid>,
    handoff_offers: handoff::Offers,
    login: Option<Login>,
    ws: Option<JoinHandle<()>>,
    pending_login: Option<auth::PendingLogin>,
    last_account: Option<auth::Account>,
    identity_dir: PathBuf,
    signal_gate: Option<oneshot::Receiver<()>>,
    pending: BTreeMap<Uuid, Pending>,
    active: BTreeMap<Uuid, Active>,
    tx: mpsc::Sender<Incoming>,
    root: PathBuf,
    source: String,
    os_input: bool,
    local: bool,
    relay: bool,
}
impl Node {
    fn idle(
        mode: NodeMode,
        source: &str,
        os_input: bool,
        root: PathBuf,
        identity_dir: PathBuf,
        tx: mpsc::Sender<Incoming>,
    ) -> Self {
        Self {
            mode,
            policy: device::IncomingPolicy::fixed(false),
            local_signals: Default::default(),
            handoff_offers: Default::default(),
            login: None,
            ws: None,
            pending_login: None,
            last_account: None,
            signal_gate: None,
            identity_dir,
            pending: BTreeMap::new(),
            active: BTreeMap::new(),
            tx,
            root,
            source: source.into(),
            os_input,
            local: std::env::var_os("RD_LOOPBACK_ICE").is_some(),
            relay: std::env::var("RD_FORCE_TURN")
                .is_ok_and(|v| !v.is_empty() && v != "0" && !v.eq_ignore_ascii_case("false")),
        }
    }
    async fn start_guest_login(&mut self, p: &Value) -> Result<Value> {
        ensure!(self.login.is_none(), "CONFLICT: already signed in");
        ensure!(
            self.mode.supports(Role::Host),
            "FORBIDDEN: guest must be a host"
        );
        let (server, ca, c) = auth::control_endpoint(p)?;
        let key = DeviceKeypair::generate();
        let credentials = c.start_guest(&key.public_key_b64()).await?;
        self.pending_login = None;
        let prepared = auth::Prepared {
            server,
            ca,
            control: c,
            account_id: credentials.tokens.account_id,
            name: self.auth_name(p),
            account: None,
        };
        self.online(
            prepared,
            Some((credentials.device_id, key, credentials.tokens.refresh_token)),
        )
        .await
    }
    async fn online(
        &mut self,
        prepared: auth::Prepared,
        guest_auth: Option<(Uuid, DeviceKeypair, String)>,
    ) -> Result<Value> {
        let auth::Prepared {
            server,
            ca,
            control: c,
            account_id,
            name,
            account,
        } = prepared;
        let base = server.as_str();
        let guest = guest_auth.is_some();
        let mut signal_url = reqwest::Url::parse(&reqwest_url(base)?)?;
        if let Ok(region) = std::env::var("RD_RELAY_REGION") {
            if !region.is_empty() {
                signal_url.query_pairs_mut().append_pair("region", &region);
            }
        }
        let guest_expires = guest.then(|| tokio::time::Instant::now() + Duration::from_secs(3600));
        let (dir, dev, key, guest_refresh) = if let Some((id, key, refresh)) = guest_auth {
            (None, id, key, Some(refresh))
        } else {
            let persistent = self.mode == NodeMode::Bidirectional
                || std::env::var_os("RD_IDENTITY_DIR").is_some()
                || account.as_ref().is_some_and(|a| a.delay.is_some());
            let dir = persistent.then(|| self.identity_dir.clone());
            let (id, key) = device::identity(dir.as_deref(), base, account_id, self.mode)?;
            (dir, id, key, None)
        };
        let epoch = Uuid::new_v4();
        let socket = connection::Connection {
            epoch,
            guest,
            control: c.clone(),
            id: dev,
            account: account_id,
            key: key.clone(),
            url: signal_url.to_string(),
            ca,
        };
        let incoming_file = dir
            .as_deref()
            .filter(|_| self.mode == NodeMode::Bidirectional)
            .map(|dir| device::incoming_path(dir, base, account_id, dev));
        let policy = match &incoming_file {
            Some(path) => device::load_incoming(path)?,
            None if guest => guest::policy(true),
            None => device::IncomingPolicy::fixed(self.mode == NodeMode::Fixed(Role::Host)),
        };
        let public = key.public_key_b64();
        let targets = if guest {
            wake::Targets::new()
        } else {
            wake::configured()?
        };
        let setup = async {
            let existing = if guest {
                None
            } else {
                match c.get_device(dev).await {
                    Ok(d) => Some(d),
                    Err(rd_session::control::ControlError::Status { status: 404, .. }) => None,
                    Err(e) => return Err(e.into()),
                }
            };
            let device =
                match existing {
                    Some(d) => d,
                    None => {
                        let ch = c.create_device_challenge(dev).await?;
                        ensure!(
                            ch.device_id == dev
                                && ch.account_id == account_id
                                && ch.purpose == "register",
                            "invalid registration challenge"
                        );
                        let registration = Register {
                            device_id: dev,
                            display_name: name.clone(),
                            platform: std::env::consts::OS.into(),
                            public_key: public.clone(),
                            challenge_id: ch.challenge_id,
                            proof: key.sign_device_proof(&serde_json::to_value(&ch)?, &public)?,
                        };
                        match c.register_device(&registration).await {
                            Ok(device) => device,
                            // A second process may have registered this identity since GET.
                            Err(rd_session::control::ControlError::Status {
                                status: 409, ..
                            }) if !guest => c.get_device(dev).await?,
                            Err(e) => return Err(e.into()),
                        }
                    }
                };
            ensure!(!device.revoked, "EXPIRED: device revoked");
            ensure!(
                device.device_id == dev
                    && device.account_id == account_id
                    && device.public_key == public
                    && device.key_version > 0,
                "device revoked or identity changed"
            );
            let ws = socket.open().await?;
            Ok::<_, anyhow::Error>((device, ws))
        }
        .await;
        let (dev, ws) = match setup {
            Ok(pair) => pair,
            Err(error) => {
                if guest {
                    let _ = tokio::time::timeout(Duration::from_secs(3), c.stop_guest()).await;
                }
                return Err(error);
            }
        };
        let me = dev.device_id;
        let override_url = std::env::var("RD_STUN_URL").ok();
        let mut stun = Vec::new();
        let instance = tokio::time::timeout(Duration::from_secs(1), c.instance())
            .await
            .ok()
            .and_then(|result| result.ok())
            .unwrap_or(Value::Null);
        let invite_ttl_seconds = session::invite_ttl(&instance);
        if override_url.is_none() {
            stun.extend(
                instance["stun_urls"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .filter(|s| s.starts_with("stun:"))
                    .take(4)
                    .map(str::to_owned),
            );
        }
        if stun.is_empty() {
            stun.extend(stun_for_server(base, override_url)?);
        }
        let pairings = Arc::new(pairings::Pairings::new(
            dir.as_deref(),
            base,
            account_id,
            me,
            &public,
        ));
        let (wire, out) = mpsc::channel(128);
        let tx = self.tx.clone();
        let gate = self.signal_gate.take();
        self.ws = Some(tokio::spawn(async move {
            if let Some(gate) = gate {
                if gate.await.is_err() {
                    return;
                }
            }
            let work = socket.run(
                ws,
                connection::Renewal::new(account, guest_refresh),
                out,
                tx.clone(),
                targets,
            );
            let result = if let Some(until) = guest_expires {
                tokio::time::timeout_at(until, work)
                    .await
                    .unwrap_or_else(|_| Err(anyhow!("EXPIRED: guest ended")))
            } else {
                work.await
            };
            let reason = result
                .err()
                .map(|e| format!("{e:#}"))
                .unwrap_or_else(|| "signal ended".into());
            let _ = tx.send(Incoming::Closed(epoch, reason)).await;
        }));
        self.login = Some(Login {
            gamepad_auto: tokio::sync::watch::channel(policy.gamepad_auto).0,
            epoch,
            guest,
            terminal_registry: Arc::default(),
            account: account_id,
            key_version: dev.key_version,
            pairings,
            incoming_file,
            control: c,
            stun,
            invite_ttl_seconds,
            desktop_handoff: instance["desktop_handoff_v1"] == true,
            id: me,
            key,
            wire,
        });
        self.policy = policy;
        let mut result = json!({"device_id":me,"public_key":public,"key_version":dev.key_version});
        if guest {
            result["guest"] = json!(true);
            result["account_id"] = json!(account_id);
            result["allow_incoming"] = json!(true);
        }
        if guest || self.mode == NodeMode::Bidirectional {
            result["mode"] = json!(if guest { "guest" } else { "bidirectional" });
            result["incoming_enabled"] = json!(self.policy.enabled);
            result["desktop_viewers_max"] = json!(if guest { 0 } else { MAX_DESKTOP_VIEWERS });
            result["same_account_approval"] = json!(self.policy.same_account_approval);
            result["gamepad_auto"] = json!(self.policy.gamepad_auto);
            result["account_capabilities"] = json!(self.policy.account_capabilities);
            result["auto_scopes"] = json!(self.policy.auto_scopes);
        }
        Ok(result)
    }

    async fn stop_guest(&mut self) -> Result<Value> {
        let login = self
            .login
            .as_ref()
            .filter(|s| s.guest)
            .context("FORBIDDEN: guest required")?
            .clone();
        self.end("guest stopped").await;
        self.clear_pending("guest stopped");
        self.local_signals.clear();
        self.policy.enabled = false;
        self.login = None;
        if let Some(socket) = self.ws.take() {
            socket.abort();
            let _ = socket.await;
        }
        tokio::time::timeout(Duration::from_secs(3), login.control.stop_guest())
            .await
            .context("UNAVAILABLE: guest stopped locally; server revocation timed out")??;
        Ok(json!({"stopped":true}))
    }
    async fn start(&mut self, p: &Value, role: Role) -> Result<Value> {
        ensure!(
            self.mode.supports(role),
            "FORBIDDEN: unsupported session role"
        );
        let host = role == Role::Host;
        ensure!(
            !host || self.policy.enabled,
            "FORBIDDEN: incoming sessions disabled"
        );
        let approval_sid = if host { Some(id(p, "sid")?) } else { None };
        let mut login = self.login.as_ref().context("login required")?.clone();
        if login.guest {
            ensure!(host, "FORBIDDEN: guest cannot control other devices");
            ensure!(
                p["preferred"].as_str().is_none_or(|m| m == "builtin.rtc"),
                "FORBIDDEN: guest requires builtin.rtc"
            );
        }
        if p["preferred"] == "bridge.gamestream" {
            ensure!(
                p["allow_fallback"] == true,
                "CAPABILITY_UNAVAILABLE: authenticated GameStream adapter unavailable"
            );
            event(
                "engine.fallback",
                json!({"from":"bridge.gamestream","to":"builtin.rtc","reason":"CAPABILITY_UNAVAILABLE"}),
            );
        }
        let peer = id(p, "peer_id")?;
        let background = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(
            host && p["background"].as_bool().unwrap_or(false),
        ));
        let device = login.control.get_device(peer).await?;
        // Existing mobile transcripts validate a one-minute invitation even on
        // an instance that advertises a longer desktop approval window.
        login.invite_ttl_seconds =
            session::peer_invite_ttl(login.invite_ttl_seconds, &device.platform);
        let public = device.public_key.clone();
        login.pairings.check(peer, &public)?;
        let has_grant = if host {
            approval_sid
                .and_then(|sid| self.pending.get(&sid))
                .is_some_and(|pending| pending.frame["payload"]["grant_id"].is_string())
        } else {
            p["grant_id"].is_string()
        };
        ensure!(
            !login.guest || has_grant,
            "FORBIDDEN: guest requires a redeemed assistance code"
        );
        ensure!(
            device.account_id == login.account || has_grant,
            "FORBIDDEN: assistance grant required for another account"
        );
        if let Some(pin) = p.get("pinned_key") {
            ensure!(
                pin.as_str() == Some(public.as_str()),
                "IDENTITY_MISMATCH: peer key differs from requested key"
            );
        }
        ensure!(
            !device.revoked && device.presence == "online",
            "untrusted, revoked or offline peer"
        );
        ensure!(peer != login.id, "FORBIDDEN: cannot connect to this device");
        let intent: Option<Capability> = serde_json::from_value(p["capability"].clone())?;
        let scopes: Vec<String> = match (intent, p.get("scopes")) {
            (Some(tool), None) => tool.scopes(),
            (_, Some(raw)) => serde_json::from_value(raw.clone())?,
            _ => bail!("INVALID_MESSAGE: missing scopes"),
        };
        let capability = Capability::from_scopes(&scopes)?;
        ensure!(
            if host {
                intent.is_none() || intent == capability
            } else {
                intent == capability
            },
            "INVALID_MESSAGE: mismatched session intent"
        );
        ensure!(
            self.slot_free(capability, peer, approval_sid, role),
            "CONFLICT: a session for this tool or desktop is already open"
        );
        if let Some(tool) = capability {
            ensure!(
                !login.guest && !has_grant && device.account_id == login.account,
                "FORBIDDEN: dedicated tools require account-owned devices"
            );
            ensure!(
                !host || self.policy.account_capabilities.contains(&tool),
                "FORBIDDEN: this tool is disabled"
            );
        } else if host && self.source == "screen" {
            rd_media::preflight_screen()
                .await
                .context(close_reason::Failure::ScreenPermission)?;
        }
        if login.guest {
            guest::scopes(&scopes)?;
        }

        let grant_id = p.get("grant_id").map(|_| id(p, "grant_id")).transpose()?;
        let handoff_nonce = p.get("handoff_nonce").map(|_| id(p, "handoff_nonce")).transpose()?;
        let handoff_offer = !host && login.desktop_handoff && !has_grant
            && device.account_id == login.account && capability.is_none()
            && scopes.iter().any(|s| s == "input")
            && p["desktop_handoff"] == true
            && matches!(device.platform.as_str(), "macos" | "windows" | "linux");
        ensure!(handoff_nonce.is_none() || handoff_offer, "FORBIDDEN: desktop handoff unavailable");
        let invite = if host {
            let pending = self
                .pending
                .get(&id(p, "sid")?)
                .context("no pending invitation")?;
            ensure!(
                pending.deadline > tokio::time::Instant::now(),
                "EXPIRED: invitation expired"
            );
            let f = &pending.frame;
            ensure!(
                id(f, "sid")? == id(p, "sid")? && id(f, "from")? == peer,
                "wrong invitation"
            );
            ensure!(
                f["key_version"] == device.key_version
                    && f["to"] == login.id.to_string()
                    && f["generation"] == 1,
                "unexpected invitation identity"
            );
            verify_frame(f, &public)?;
            let offered: Vec<String> = serde_json::from_value(f["payload"]["scopes"].clone())?;
            ensure!(
                Capability::from_scopes(&offered)? == capability
                    && scopes.iter().all(|s| offered.contains(s)),
                "FORBIDDEN: approval exceeds invitation"
            );
            self.pending
                .remove(&id(p, "sid")?)
                .map(|pending| pending.frame)
        } else {
            None
        };
        let sid = match invite.as_ref() {
            Some(f) => id(f, "sid")?,
            None => Uuid::new_v4(),
        };
        let (wire, inbox) = mpsc::channel(128);
        let (cmd, commands) = mpsc::channel(32);
        let tx = self.tx.clone();
        let (relay_request, relay_reply) = relay::channel();
        self.remember_local_signal(relay_reply.id);
        let epoch = login.epoch;
        let (capture_owner, capture_done) = mpsc::channel(1);
        // One process-wide native video/audio endpoint can only belong to
        // one viewer. Other viewers use their own bounded preview and PCM.
        let native_viewer = !host
            && capability.is_none()
            && !p["preview_only"].as_bool().unwrap_or(false)
            && !self.active.values().any(|a| a.native_viewer);
        let invite_hash = Arc::new(std::sync::OnceLock::new());
        let account_desktop = capability.is_none() && !login.guest && !has_grant
            && device.account_id == login.account;
        let ctx = session::Peer::new(
            session::Options {
                capture_owner,
                invite_hash: invite_hash.clone(),
                handoff_offer,
                handoff_nonce,
                native_viewer,
                capability,
                sid,
                peer,
                public: public.clone(),
                version: device.key_version,
                peer_platform: device.platform.clone(),
                persistent_peer: device.account_id == login.account && !has_grant,
                login,
                host,
                scopes,
                background: background.clone(),
                source: self.source.clone(),
                os_input: host && self.os_input,
                grant_id,
                remote_source: p["source"].as_str().unwrap_or("synthetic").into(),
                root: self.root.join(peer.to_string()),
                relay: self.relay,
                local: self.local,
            },
            inbox,
            relay_request,
        );
        let task = tokio::spawn(async move {
            let result = ctx.run(invite, commands).await;
            let _ = tx.send(Incoming::Finished(epoch, sid, result)).await;
        });
        self.active.insert(
            sid,
            Active {
                native_viewer,
                capability,
                background,
                role,
                sid,
                peer,
                public,
                version: device.key_version,
                signal: wire,
                relay_reply,
                cmd,
                capture_done,
                invite_hash,
                handoff_offer,
                account_desktop,
                task,
            },
        );
        Ok(json!({"sid":sid,"role":role.name(),"capability":capability}))
    }
    fn slot_free(
        &self,
        kind: Option<Capability>,
        peer: Uuid,
        approving: Option<Uuid>,
        role: Role,
    ) -> bool {
        let active = self.active.values().filter(|a| a.capability == kind);
        let pending = self
            .pending
            .iter()
            .filter(|(sid, p)| Some(**sid) != approving && p.capability == kind);
        if kind.is_none() {
            // Sending OS input to another machine while this node accepts
            // remote OS input would bypass the existing host/viewer boundary.
            if role == Role::Host {
                return active.count() == 0 && pending.count() == 0;
            }
            if pending.count() != 0 {
                return false;
            }
            desktop_viewer_slot(active.map(|a| (a.role, a.peer)), peer)
        } else if kind == Some(Capability::Usb) {
            // The USB feature owns resources per signed session. Bound the
            // number of concurrent USB sessions on a single node.
            const MAX_USB_SESSIONS: usize = 4;
            let peers = active.map(|a| a.peer).chain(pending.map(|(_, p)| p.peer));
            for (index, connected) in peers.enumerate() {
                if connected == peer || index + 1 >= MAX_USB_SESSIONS {
                    return false;
                }
            }
            true
        } else {
            active.count() == 0 && pending.count() == 0
        }
    }
    async fn end(&mut self, reason: &str) {
        self.end_with_detail(reason, reason).await;
    }
    async fn end_with_detail(&mut self, reason: &str, detail: &str) {
        for sid in self.active.keys().copied().collect::<Vec<_>>() {
            self.end_one(sid, reason, detail).await;
        }
    }
    async fn end_one(&mut self, sid: Uuid, reason: &str, detail: &str) {
        self.end_one_with_offer(sid, reason, detail, None).await;
    }
    async fn end_one_with_offer(
        &mut self, sid: Uuid, reason: &str, detail: &str, handoff_nonce: Option<Uuid>,
    ) {
        if self.active.get(&sid).is_some_and(|a| a.role == Role::Host && a.capability.is_none()) {
            self.handoff_offers.clear();
        }
        if let Some(mut a) = self.active.remove(&sid) {
            a.task.abort();
            let _ = (&mut a.task).await;
            // Native window workers and helper reapers may outlive task cancellation.
            // Their final sender drops only after the operating-system cleanup completes.
            let _ = a.capture_done.recv().await;
            let mut result = json!({"sid":sid,"generation":1,"role":a.role.name(),"capability":a.capability,
                        "reason":reason,"detail":detail,"keys":[],"buttons":[]});
            if let Some(nonce) = handoff_nonce {
                result["handoff_nonce"] = json!(nonce);
            }
            event("session.closed", result);
        }
    }
    fn clear_one(&mut self, sid: Uuid, reason: &str) -> Option<Pending> {
        let p = self.pending.remove(&sid)?;
        event(
            "session.invite_cancelled",
            json!({"sid":sid,"generation":1,"role":"host","capability":p.capability,"reason":reason}),
        );
        Some(p)
    }
    fn clear_pending(&mut self, reason: &str) {
        for sid in self.pending.keys().copied().collect::<Vec<_>>() {
            self.clear_one(sid, reason);
        }
    }

    async fn reject_selected(&mut self, login: &Login, sids: Vec<Uuid>, reason: &str) {
        for sid in sids {
            if let Some(pending) = self.clear_one(sid, reason) {
                if let Err(error) = self.reject(login, &pending.frame, "declined").await {
                    eprintln!("invitation cancelled locally: {error}");
                }
            }
        }
    }

    async fn send_local(&mut self, login: &Login, mut frame: Value) -> Result<()> {
        let request = Uuid::new_v4();
        frame["v"] = json!(1);
        frame["id"] = json!(request);
        frame["generation"] = json!(1);
        frame["key_version"] = json!(login.key_version);
        frame["from"] = json!(login.id);
        login.key.sign_frame(&mut frame)?;
        login.wire.send(frame).await?;
        // A late error for an automatic rejection or an old close belongs to
        // that administrative frame, never to the active media session.
        self.remember_local_signal(request);
        Ok(())
    }
    fn remember_local_signal(&mut self, request: Uuid) {
        if self.local_signals.len() >= 128 {
            self.local_signals.pop_front();
        }
        self.local_signals.push_back(request);
    }

    async fn reject(&mut self, login: &Login, invite: &Value, reason: &str) -> Result<()> {
        self.send_local(login,json!({"sid":invite["sid"],"to":invite["from"],"type":"session.reject","payload":{"invite_hash":rd_identity::frame_hash(invite)?,"reason":reason}})).await
    }

    async fn stop_one(&mut self, sid: Uuid, reason: &str) -> Result<()> {
        let Some(a) = self.active.get(&sid) else {
            return Ok(());
        };
        let close =
            json!({"sid":sid,"to":a.peer,"type":"session.close","payload":{"reason":"user"}});
        self.end_one(sid, reason, reason).await;
        let login = self.login.as_ref().context("offline")?.clone();
        self.send_local(&login, close).await
    }
    async fn stop_selected(&mut self, selected: Vec<Uuid>, reason: &str) -> Result<()> {
        let mut result = Ok(());
        for sid in selected {
            if let Err(e) = self.stop_one(sid, reason).await {
                result = Err(e);
            }
        }
        result
    }
    async fn stop_session(&mut self, reason: &str) -> Result<()> {
        self.stop_selected(self.active.keys().copied().collect(), reason)
            .await
    }

    async fn receive_invite(&mut self, frame: Value) -> Result<()> {
        let login = self.login.as_ref().context("offline")?.clone();
        let peer = login.control.get_device(id(&frame, "from")?).await?;
        ensure!(
            !peer.revoked
                && frame["key_version"] == peer.key_version
                && frame["generation"] == 1
                && frame["to"] == login.id.to_string(),
            "invalid invitation identity"
        );
        verify_frame(&frame, &peer.public_key)?;
        let seconds = session::until(&frame["payload"], 5 * 60)?;
        if !self.policy.enabled {
            return self.reject(&login, &frame, "declined").await;
        }
        if let Err(e) = login.pairings.check(peer.device_id, &peer.public_key) {
            self.reject(&login, &frame, "declined").await?;
            if e.to_string().starts_with("IDENTITY_MISMATCH") {
                event(
                    "pairing.mismatch",
                    json!({"device_id":peer.device_id,"sid":frame["sid"]}),
                );
            }
            return Err(e);
        }
        let sid = id(&frame, "sid")?;
        let has_grant = frame["payload"]["grant_id"].is_string();
        let same_account = peer.account_id == login.account;
        if !same_account && !has_grant {
            return self.reject(&login, &frame, "declined").await;
        }
        let requested: Vec<String> = serde_json::from_value(frame["payload"]["scopes"].clone())?;
        let capability = match Capability::from_scopes(&requested) {
            Ok(value) => value,
            Err(_) => return self.reject(&login, &frame, "unsupported").await,
        };
        if self.active.contains_key(&sid) || self.pending.contains_key(&sid) {
            return Ok(());
        }
        let nonce = frame["payload"].get("handoff_nonce").map(|_| id(&frame["payload"], "handoff_nonce")).transpose()?;
        let slot_free = self.slot_free(capability, peer.device_id, None, Role::Host);
        if !slot_free || nonce.is_some() {
            let permitted = login.desktop_handoff && capability.is_none()
                && same_account && !has_grant && !login.guest
                && peer.presence == "online"
                && matches!(peer.platform.as_str(), "macos" | "windows" | "linux")
                && frame["payload"]["desktop_handoff"] == true
                && frame["payload"]["mode"] == "builtin.rtc"
                && requested.iter().any(|scope| scope == "input")
                && self.policy.automatic(same_account, has_grant, &requested)
                    .is_some_and(|scopes| scopes.iter().any(|scope| scope == "input"));
            let current = self.active.values().find(|active| {
                active.account_desktop && active.role == Role::Host
            }).map(|a| (a.sid, a.peer));
            if !permitted {
                return self.reject(&login, &frame, "declined").await;
            }
            let Some((old, previous)) = current else {
                let reason = if nonce.is_some() { "expired" } else { "declined" };
                return self.reject(&login, &frame, reason).await;
            };
            if previous == peer.device_id {
                return self.reject(&login, &frame, "declined").await;
            }
            if self.pending.values().any(|p| p.capability.is_none()) {
                return self.reject(&login, &frame, "declined").await;
            }
            let binding = handoff::Binding {
                current: old.to_string(), requester: peer.device_id.to_string(),
                key_version: peer.key_version, public_key: peer.public_key.clone(),
                scopes: requested.iter().cloned().collect(),
            };
            if let Some(nonce) = nonce {
                if !self.handoff_offers.consume(&nonce.to_string(), &binding, std::time::Instant::now()) {
                    return self.reject(&login, &frame, "expired").await;
                }
                let hevc = cfg!(any(windows, target_os = "macos")) && self.source == "screen";
                let compatible = frame["payload"]["formats"].as_array().is_some_and(|offered| {
                    rd_media::desktop::legacy_formats_for(hevc).iter().any(|format| offered.contains(format))
                });
                if !compatible || (self.source == "screen" && rd_media::preflight_screen().await.is_err()) {
                    return self.reject(&login, &frame, "unsupported").await;
                }
                if session::until(&frame["payload"], 5 * 60).is_err() {
                    return self.reject(&login, &frame, "expired").await;
                }
                // No competing invite is processed while this exact old host slot is closed.
                self.stop_one(old, "handoff").await?;
            } else {
                let nonce = Uuid::new_v4();
                if !self.handoff_offers.issue(nonce.to_string(), binding, std::time::Instant::now()) {
                    return self.reject(&login, &frame, "declined").await;
                }
                return self.send_local(&login, json!({"sid":sid,"to":frame["from"],
                    "type":"session.reject","payload":{"invite_hash":rd_identity::frame_hash(&frame)?,
                        "reason":"occupied","handoff_nonce":nonce}})).await;
            }
        }
        if let Some(tool) = capability {
            if !same_account
                || has_grant
                || login.guest
                || !self.policy.account_capabilities.contains(&tool)
            {
                return self.reject(&login, &frame, "declined").await;
            }
        }
        if login.guest
            && (!has_grant
                || frame["payload"]["mode"] != "builtin.rtc"
                || guest::scopes(&requested).is_err())
        {
            return self.reject(&login, &frame, "declined").await;
        }
        let mut notice = json!({"sid":sid,"generation":1,"role":"host","peer_id":frame["from"],"scopes":requested,"expires_at":frame["payload"]["expires_at"],"peer_name":peer.display_name,"peer_key":peer.public_key,"same_account":same_account,"approval_policy":"ask","granted_scopes":[]});
        if let Some(tool) = capability {
            notice["capability"] = json!(tool);
        }
        if has_grant {
            notice["grant_id"] = frame["payload"]["grant_id"].clone();
            notice["verification"] = json!(device::verification(
                id(&frame["payload"], "grant_id")?,
                &login.key.public_key_b64(),
                &peer.public_key
            ));
        }
        self.pending.insert(
            sid,
            Pending {
                capability,
                peer: peer.device_id,
                frame,
                peer_key: peer.public_key.clone(),
                deadline: tokio::time::Instant::now() + Duration::from_secs(seconds as u64),
            },
        );
        let automatic = if capability.is_some() {
            self.policy.automatic_tool(&requested)
        } else {
            self.policy.automatic(same_account, has_grant, &requested)
        };
        if same_account && !has_grant && automatic.is_none() {
            // The legacy bundled terminal/window format requires screen capture.
            // It cannot be upgraded to unattended access: use a dedicated tool.
            if let Some(pending) = self.pending.remove(&sid) {
                self.reject(&login, &pending.frame, "unsupported").await?;
            }
            return Ok(());
        }
        if let Some(scopes) = automatic {
            // start() validates capture before accepting. The live session opens an
            // OS input lease and degrades to view-only if that lease is denied.
            let options = json!({"sid":sid,"peer_id":peer.device_id,"pinned_key":peer.public_key,"scopes":scopes,"background":capability.is_some() && self.policy.tool_background()});
            match self.start(&options, Role::Host).await {
                Ok(_) => {
                    notice["approval_policy"] = json!("auto");
                    notice["granted_scopes"] = json!(scopes);
                }
                Err(error) => {
                    let cause = close_reason::Failure::classify(&error);
                    event(
                        "session.incoming_failed",
                        json!({"sid":sid,"generation":1,"role":"host","capability":capability,"reason":cause.code()}),
                    );
                    if let Some(pending) = self.pending.remove(&sid) {
                        let reason = if cause == close_reason::Failure::ScreenPermission {
                            "unsupported"
                        } else {
                            "declined"
                        };
                        self.reject(&login, &pending.frame, reason).await?;
                    }
                    return Ok(());
                }
            }
        }
        event("session.invited", notice);
        Ok(())
    }
    async fn forward(&mut self, sid: Uuid, frame: Value) -> Result<()> {
        if let Some(active) = self.active.get(&sid) {
            if active.signal.try_send(frame).is_err() {
                // A congested association cannot interrupt any other session on the socket.
                self.stop_one(sid, "signaling backlog").await?;
            }
        }
        Ok(())
    }
    fn expire_pending(&mut self) {
        let now = tokio::time::Instant::now();
        let expired = self
            .pending
            .iter()
            .filter_map(|(sid, p)| (p.deadline <= now).then_some(*sid))
            .collect::<Vec<_>>();
        for sid in expired {
            self.clear_one(sid, "expired");
        }
    }
    async fn incoming(&mut self, msg: Incoming) -> Result<()> {
        let epoch = match &msg {
            Incoming::Frame(epoch, _)
            | Incoming::SignalError(epoch, _, _)
            | Incoming::Finished(epoch, _, _)
            | Incoming::GuestLink(epoch, _)
            | Incoming::Closed(epoch, _) => *epoch,
        };
        if self.login.as_ref().is_none_or(|login| login.epoch != epoch) {
            return Ok(());
        }
        match msg {
            Incoming::GuestLink(_, up) => {
                if !up {
                    self.end("guest signaling interrupted").await;
                    self.clear_pending("guest signaling interrupted");
                    self.local_signals.clear();
                }
                event(
                    if up {
                        "guest.reconnected"
                    } else {
                        "guest.reconnecting"
                    },
                    json!({}),
                );
            }
            Incoming::Closed(_, e) => {
                self.end_with_detail("signaling closed", &e).await;
                self.login = None;
                self.clear_pending("signaling closed");
                self.local_signals.clear();
                self.policy.enabled = false;
                event("signal.closed", json!({}));
            }
            Incoming::Finished(_, sid, result) => {
                if let Err(error) = result {
                    let cause = close_reason::Failure::classify(&error);
                    self.end_one(sid, cause.code(), &format!("{error:#}")).await;
                } else {
                    self.end_one(sid, "user", "user").await;
                }
            }
            Incoming::SignalError(_, sid, f) => {
                let Some(a) = self.active.get_mut(&sid) else {
                    return Ok(());
                };
                if a.relay_reply.deliver(sid, &f) {
                    return Ok(());
                }
                if let Ok(request) = id(&f["payload"], "request_id") {
                    if let Some(at) = self.local_signals.iter().position(|r| *r == request) {
                        self.local_signals.remove(at);
                        return Ok(());
                    }
                }
                self.forward(sid, f).await?;
            }
            Incoming::Frame(_, f) => {
                let typ = val(&f, "type")?;
                let sid = id(&f, "sid").ok();
                if let Some(a) = sid.and_then(|sid| self.active.get_mut(&sid)) {
                    if a.relay_reply.deliver(a.sid, &f) {
                        return Ok(());
                    }
                }
                if matches!(typ, "ack" | "error") {
                    if let Ok(request) = id(&f["payload"], "request_id") {
                        if let Some(at) = self.local_signals.iter().position(|r| *r == request) {
                            self.local_signals.remove(at);
                        }
                    }
                    // The connection routes only correlated server errors through SignalError.
                    return Ok(());
                }
                match typ {
                    "session.revoked" => {
                        let local = self.login.as_ref().context("offline")?.id;
                        if let Some(sid) = revoked_session(&f, local) {
                            self.clear_one(sid, "revoked");
                            self.end_one(sid, "revoked", "access revoked by control server")
                                .await;
                        }
                    }
                    "presence" => {
                        event("presence", f["payload"].clone());
                        if f["payload"]["state"] == "offline" {
                            let peer = id(&f["payload"], "device_id")?;
                            for sid in self
                                .pending
                                .iter()
                                .filter_map(|(sid, p)| (p.peer == peer).then_some(*sid))
                                .collect::<Vec<_>>()
                            {
                                self.clear_one(sid, "peer offline");
                            }
                            for sid in self
                                .active
                                .values()
                                .filter_map(|a| (a.peer == peer).then_some(a.sid))
                                .collect::<Vec<_>>()
                            {
                                self.end_one(sid, "peer offline", "peer offline").await;
                            }
                        }
                    }
                    "relay.ticket" => {}
                    "session.invite" => {
                        if let Err(e) = self.receive_invite(f).await {
                            eprintln!("ignored invalid invitation: {e}");
                        }
                    }
                    "session.close" | "session.reject" => {
                        if let Some(pending) = sid.and_then(|sid| self.pending.get(&sid)) {
                            if f["sid"] == pending.frame["sid"]
                                && f["from"] == pending.frame["from"]
                                && f["to"] == pending.frame["to"]
                                && f["generation"] == 1
                                && f["key_version"] == pending.frame["key_version"]
                            {
                                verify_frame(&f, &pending.peer_key)?;
                                self.clear_one(id(&f, "sid")?, "peer cancelled");
                                return Ok(());
                            }
                        }
                        if let Some(a) = sid.and_then(|sid| self.active.get(&sid)) {
                            if f["sid"] == a.sid.to_string() && f["from"] == a.peer.to_string() {
                                ensure!(
                                    f["generation"] == 1
                                        && f["key_version"] == a.version
                                        && f["to"]
                                            == self
                                                .login
                                                .as_ref()
                                                .context("offline")?
                                                .id
                                                .to_string(),
                                    "invalid close"
                                );
                                verify_frame(&f, &a.public)?;
                                let reason =
                                    close_reason::peer_reason(typ, f["payload"]["reason"].as_str());
                                let handoff_nonce = if a.handoff_offer && a.role == Role::Viewer
                                    && typ == "session.reject" && reason == "occupied"
                                    && a.invite_hash.get().is_some_and(|h| f["payload"]["invite_hash"].as_str() == Some(h.as_str()))
                                {
                                    id(&f["payload"], "handoff_nonce").ok()
                                } else { None };
                                self.end_one_with_offer(a.sid, reason, &format!("peer sent {typ} ({reason})"), handoff_nonce)
                                    .await;
                            }
                        }
                    }
                    _ => {
                        if let Some(sid) = sid {
                            self.forward(sid, f).await?;
                        }
                    }
                }
            }
        }
        Ok(())
    }
    async fn rpc(&mut self, m: &str, p: &Value) -> Result<Value> {
        match m {
            "guest.start" => return self.start_guest_login(p).await,
            "guest.stop" => return self.stop_guest().await,
            "login"
            | "logout"
            | "auth.restore"
            | "login.email_code"
            | "login.verify"
            | "auth.trusted_devices"
            | "auth.revoke_trusted_device"
            | "account.register"
            | "register"
            | "account.registration_policy"
            | "instance.get" => return self.auth_rpc(m, p).await,
            "account.email_code" => {
                ensure!(self.login.is_none(), "CONFLICT: already signed in");
                let (_, _, control) = auth::control_endpoint(p)?;
                return Ok(control
                    .registration_email_code(val(p, "email")?, p["invite_code"].as_str())
                    .await?);
            }
            _ => {}
        }
        if m == "engine.probe" {
            let role = match p["role"].as_str() {
                Some("viewer") => Role::Viewer,
                Some("host") => Role::Host,
                Some(_) => bail!("INVALID_MESSAGE: unknown role"),
                None => p
                    .get("sid")
                    .and_then(|v| v.as_str()?.parse::<Uuid>().ok())
                    .and_then(|sid| self.active.get(&sid))
                    .or_else(|| self.active.values().find(|a| a.capability.is_none()))
                    .map(|a| a.role)
                    .unwrap_or(match self.mode {
                        NodeMode::Fixed(r) => r,
                        NodeMode::Bidirectional => Role::Viewer,
                    }),
            };
            let guest = self.login.as_ref().is_some_and(|login| login.guest);
            let role = if guest && p["role"].is_null() {
                Role::Host
            } else {
                role
            };
            ensure!(
                self.mode.supports(role) && (!guest || role == Role::Host),
                "FORBIDDEN: unsupported role"
            );
            return session::probe(p, role == Role::Host, &self.source, guest).await;
        }
        let login = self.login.as_ref().context("login required")?.clone();
        match m {
            "assist.create" if self.policy.enabled => {
                let scopes: Vec<String> = if login.guest && p["scopes"].is_null() {
                    guest::SCOPES.map(str::to_string).into()
                } else {
                    serde_json::from_value(p["scopes"].clone())?
                };
                if login.guest {
                    guest::scopes(&scopes)?;
                }
                Ok(serde_json::to_value(
                    login.control.create_access_code(login.id, scopes).await?,
                )?)
            }
            "assist.redeem" if self.mode.supports(Role::Viewer) => {
                let code = val(p, "code")?;
                ensure!(
                    code.len() == 8 && code.bytes().all(|b| b.is_ascii_digit()),
                    "INVALID_MESSAGE: eight-digit code required"
                );
                let grant = login.control.redeem_code(None, login.id, code).await?;
                ensure!(
                    grant.viewer_device_id == login.id,
                    "invalid assistance grant"
                );
                let host = login.control.get_device(grant.host_device_id).await?;
                ensure!(
                    !host.revoked && host.presence == "online",
                    "Host is offline or revoked"
                );
                let verification = device::verification(
                    grant.grant_id,
                    &host.public_key,
                    &login.key.public_key_b64(),
                );
                Ok(json!({"grant":grant,"device":host,"verification":verification}))
            }
            "account.password" => Ok(login
                .control
                .change_password(val(p, "old_password")?, val(p, "new_password")?)
                .await?),
            "config.get" => Ok(serde_json::to_value(login.control.get_config().await?)?),
            "config.put" => {
                let revision = u32::try_from(
                    p["expected_revision"]
                        .as_u64()
                        .context("expected_revision required")?,
                )?;
                let prefs = serde_json::from_value(p["preferences"].clone())?;
                Ok(serde_json::to_value(
                    login.control.put_config(revision, prefs).await?,
                )?)
            }
            "network.diagnose" => {
                diagnostics::probe(&login.control, login.stun.first().map(String::as_str)).await
            }
            "devices.list" => Ok(serde_json::to_value(
                login.control.account_devices(login.account).await?,
            )?),
            "wake" => Ok(serde_json::to_value(
                login.control.wake(id(p, "device_id")?).await?,
            )?),
            "wake.status" => Ok(serde_json::to_value(
                login.control.get_wake(id(p, "wake_id")?).await?,
            )?),
            "devices.revoke" => {
                let peer = id(p, "device_id")?;
                login.control.revoke_key(peer).await?;
                login.terminal_registry.revoke(peer);
                let pending = self
                    .pending
                    .iter()
                    .filter_map(|(sid, p)| (p.peer == peer).then_some(*sid))
                    .collect();
                self.reject_selected(&login, pending, "device revoked")
                    .await;
                let active = self
                    .active
                    .values()
                    .filter_map(|a| (a.peer == peer).then_some(a.sid))
                    .collect();
                self.stop_selected(active, "device revoked").await?;
                Ok(json!({}))
            }
            "pairings.list" => {
                let pins = login
                    .pairings
                    .list()?
                    .into_iter()
                    .map(|(id, key)| json!({"device_id":id,"public_key":key}))
                    .collect::<Vec<_>>();
                Ok(json!({"pairings":pins}))
            }
            "pairings.forget" => {
                let peer = id(p, "device_id")?;
                ensure!(
                    self.active.values().all(|a| a.peer != peer)
                        && self.pending.values().all(|p| p.peer != peer),
                    "CONFLICT: pairing in use"
                );
                login.pairings.forget(peer, val(p, "expected_key")?)?;
                login.terminal_registry.revoke(peer);
                Ok(json!({"forgotten":true}))
            }
            "account.tools.get" | "account.tools.set" | "account.tools.apps" => {
                ensure!(!login.guest, "FORBIDDEN");
                let peer = id(p, "peer_id")?;
                let device = login.control.get_device(peer).await?;
                ensure!(
                    peer != login.id && !device.revoked && device.account_id == login.account,
                    "FORBIDDEN: account-owned peer required"
                );
                login.pairings.check(peer, &device.public_key)?;
                if m == "account.tools.apps" {
                    return features::local_background_apps().await;
                }
                let file = login
                    .incoming_file
                    .as_deref()
                    .context("missing local identity policy")?;
                let store = capability::GrantStore::new(file, peer, &device.public_key);
                if m == "account.tools.get" {
                    return Ok(serde_json::to_value(store.read()?)?);
                }
                ensure!(
                    p.get("ports").is_some()
                        || p.get("apps").is_some()
                        || p.get("background_apps").is_some()
                        || p.get("badge_apps").is_some(),
                    "INVALID_MESSAGE: missing resource list"
                );
                let updated = store.edit(|r| {
                    if let Some(ports) = p.get("ports") {
                        r.ports = serde_json::from_value(ports.clone())?;
                    }
                    if let Some(apps) = p.get("background_apps") {
                        r.background_apps = serde_json::from_value(apps.clone())?;
                    }
                    if let Some(apps) = p.get("badge_apps") {
                        r.badge_apps = serde_json::from_value(apps.clone())?;
                    }
                    if let Some(apps) = p.get("apps") {
                        r.apps = serde_json::from_value(apps.clone())?;
                    }
                    Ok(())
                })?;
                let changed = |kind| match kind {
                    Some(Capability::Ports) => p.get("ports").is_some(),
                    Some(Capability::Seamless) => {
                        p.get("apps").is_some() || p.get("background_apps").is_some() || p.get("badge_apps").is_some()
                    }
                    _ => false,
                };
                let pending = self
                    .pending
                    .iter()
                    .filter_map(|(sid, invite)| {
                        (invite.peer == peer && changed(invite.capability)).then_some(*sid)
                    })
                    .collect();
                self.reject_selected(&login, pending, "tool resources changed")
                    .await;
                let affected = self
                    .active
                    .values()
                    .filter_map(|a| {
                        (a.peer == peer && a.role == Role::Host && changed(a.capability))
                            .then_some(a.sid)
                    })
                    .collect();
                self.stop_selected(affected, "tool resources changed")
                    .await?;
                Ok(serde_json::to_value(updated)?)
            }
            "incoming.get" => Ok(serde_json::to_value(&self.policy)?),
            "incoming.set" if login.guest || self.mode == NodeMode::Bidirectional => {
                let updated = if login.guest {
                    guest::incoming_patch(p)?
                } else {
                    let path = login
                        .incoming_file
                        .as_deref()
                        .context("missing incoming preference file")?;
                    device::update_incoming(path, p).map_err(|e| {
                        if e.to_string().starts_with("INVALID_MESSAGE") {
                            e
                        } else {
                            e.context("cannot save incoming preference; previous setting kept")
                        }
                    })?
                };
                if self.policy.gamepad_auto != updated.gamepad_auto {
                    login.gamepad_auto.send_replace(updated.gamepad_auto);
                }
                self.policy = updated;
                let background = self.policy.tool_background();
                for active in self
                    .active
                    .values()
                    .filter(|a| a.role == Role::Host && a.capability == Some(Capability::Seamless))
                {
                    active
                        .background
                        .store(background, std::sync::atomic::Ordering::Release);
                }
                let allowed = |kind: Option<Capability>| {
                    self.policy.enabled
                        && kind.is_none_or(|tool| self.policy.account_capabilities.contains(&tool))
                };
                let pending = self
                    .pending
                    .iter()
                    .filter_map(|(sid, p)| (!allowed(p.capability)).then_some(*sid))
                    .collect();
                let active = self
                    .active
                    .values()
                    .filter_map(|a| {
                        (a.role == Role::Host && !allowed(a.capability)).then_some(a.sid)
                    })
                    .collect();
                let reason = if self.policy.enabled {
                    "tool disabled"
                } else {
                    "incoming disabled"
                };
                self.reject_selected(&login, pending, reason).await;
                self.stop_selected(active, reason).await?;
                Ok(serde_json::to_value(&self.policy)?)
            }
            "connect" => self.start(p, Role::Viewer).await,
            "approve" => self.start(p, Role::Host).await,
            "assist.create" => bail!("FORBIDDEN: incoming sessions disabled"),
            "decline" => {
                let sid = id(p, "sid")?;
                let pending = self.pending.get(&sid).context("no invite")?;
                ensure!(id(&pending.frame, "sid")? == id(p, "sid")?, "wrong invite");
                let frame = pending.frame.clone();
                self.reject(&login, &frame, "declined").await?;
                self.pending.remove(&sid);
                Ok(json!({}))
            }
            "disconnect" => {
                if !self.active.is_empty() {
                    let sid = id(p, "sid")?;
                    ensure!(
                        self.active.contains_key(&sid) && p["generation"] == 1,
                        "STALE_GENERATION"
                    );
                    self.stop_one(sid, "user").await?;
                }
                Ok(json!({}))
            }
            _ => bail!("unknown method or role"),
        }
    }
}
/// WSS terminates at the authenticated control server. Signed peer frames can
/// close their own sessions, but cannot impersonate a control-plane revocation.
fn revoked_session(frame: &Value, local: Uuid) -> Option<Uuid> {
    if frame["type"] != "session.revoked"
        || frame["from"] != "server"
        || id(frame, "to").ok() != Some(local)
        || frame["generation"] != 1
        || frame["payload"]["reason"] != "access_revoked"
    {
        return None;
    }
    id(frame, "sid").ok()
}

// The single-host deployment publishes coturn at the control hostname on UDP 3478.
fn stun_for_server(base: &str, override_url: Option<String>) -> Result<Option<String>> {
    if let Some(value) = override_url {
        return Ok((!value.is_empty()).then_some(value));
    }
    let url = reqwest::Url::parse(base)?;
    let host = url.host_str().context("missing server hostname")?;
    Ok((!matches!(host, "localhost" | "127.0.0.1" | "[::1]")).then(|| format!("stun:{host}:3478")))
}

fn reqwest_url(base: &str) -> Result<String> {
    let u = reqwest::Url::parse(base)?;
    ensure!(
        u.username().is_empty()
            && u.password().is_none()
            && u.query().is_none()
            && u.fragment().is_none(),
        "invalid control URL"
    );
    let ws = match u.scheme() {
        "https" => "wss",
        "http" if matches!(u.host_str(), Some("localhost" | "127.0.0.1" | "[::1]")) => "ws",
        _ => bail!("HTTPS required"),
    };
    let mut url = u;
    url.set_scheme(ws).map_err(|_| anyhow!("invalid scheme"))?;
    Ok(format!("{url}/signal"))
}

async fn platform_inventory(method: &str) -> Result<Value> {
    use rd_media::desktop::query;
    match method {
        "displays.list" => query(&["--displays"]).await,
        "platform.permissions" => query(&["--permissions"]).await,
        "platform.probe" => query(&["--probe"]).await,
        "virtual_display.list" if cfg!(windows) => query(&["--virtual-list"]).await,
        "virtual_display.list" if cfg!(target_os = "macos") => {
            virtual_display::mac_list(&rd_media::desktop::helper()?, None).await
        }
        "virtual_display.list" => {
            let d = query(&["--displays"]).await?;
            Ok(
                json!({"provider":"system","configurable":false,"displays":d["displays"],"reason":"Use an existing macOS virtual display or an external adapter"}),
            )
        }
        _ => bail!("unknown inventory method"),
    }
}
pub async fn serve(host: bool, source: &str) -> Result<()> {
    serve_with_input(host, source, false).await
}
pub async fn serve_with_input(host: bool, source: &str, os_input: bool) -> Result<()> {
    let role = if host { Role::Host } else { Role::Viewer };
    serve_mode(NodeMode::Fixed(role), source, os_input).await
}
pub async fn serve_bidirectional(source: &str, os_input: bool) -> Result<()> {
    serve_mode(NodeMode::Bidirectional, source, os_input).await
}
async fn serve_mode(mode: NodeMode, source: &str, os_input: bool) -> Result<()> {
    ensure!(matches!(source, "synthetic" | "screen"), "unknown source");
    let root = std::env::var_os("RD_INBOX")
        .context("RD_INBOX must point to a private download directory")?;
    let (tx, mut rx) = mpsc::channel(256);
    let root = PathBuf::from(root);
    let identity_dir =
        device::directory(mode, &root).unwrap_or_else(|| root.join(".node-identity"));
    let mut node = Node::idle(mode, source, os_input, root, identity_dir, tx);
    let mut restores = tokio::task::JoinSet::new();
    let mut cancel_restore = None;
    let mut inventory = tokio::task::JoinSet::new();
    let mut controller_events = tokio::time::interval(Duration::from_millis(80));
    controller_events.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    loop {
        let expiration = node.pending.values().map(|p| p.deadline).min();
        tokio::select! {biased;
            _ = async { if let Some(at)=expiration {tokio::time::sleep_until(at).await} else {std::future::pending::<()>().await} } => node.expire_pending(),
            Some(ready)=restores.join_next() => {
                let (rid, mut staged, outcome, release): (_, Node, Result<Value>, oneshot::Sender<()>) = ready?;
                if cancel_restore.take().is_some() && node.login.is_none() {
                    if outcome.as_ref().is_ok_and(|v| v["restored"] == true) {
                        node.pending_login = None;
                        node.login = staged.login.take();
                        node.ws = staged.ws.take();
                        node.policy = staged.policy;
                        node.last_account = staged.last_account.take();
                        let _ = release.send(());
                    }
                    reply_rpc(rid, outcome);
                } else {
                    reply_rpc(rid, Ok(json!({"restored":false})));
                }
            }
            Some(msg) = rx.recv() => {
                if let Err(error)=node.incoming(msg).await {eprintln!("ignored invalid signaling frame: {error}");}
            }
            Some(_) = inventory.join_next() => {},
            _ = controller_events.tick(), if cfg!(target_os="macos") && node.active.values().any(|a|a.role==Role::Viewer && a.capability.is_none()) => {
                // This future is polled by the CLI main thread. GameController
                // uses its run loop to publish hot-plug notifications to the registry.
                #[cfg(target_os="macos")]
                rd_gamepad::macos::PhysicalPad::pump_events();
            },
            input = lines.next_line() => {
                let Some(input)=input? else {break};
                if input.len()>=256*1024 {reply_rpc(Value::Null,Err(anyhow!("RPC line too long")));continue;}
                let Ok(req)=serde_json::from_str::<Value>(&input) else {
                    reply_rpc(Value::Null,Err(anyhow!("invalid JSON")));continue;
                };
                let rid=req["id"].clone();
                let Some(method)=req["method"].as_str().filter(|_|req["jsonrpc"]=="2.0") else {
                    reply_rpc(rid,Err(anyhow!("invalid JSON-RPC request")));continue;
                };
                let p=&req["params"];
                if node.login.as_ref().is_some_and(|l|l.guest) && !guest::method_allowed(method) {
                    reply_rpc(rid,Err(anyhow!("FORBIDDEN: guest is limited to incoming assistance")));continue;
                }
                if method == "auth.restore" && node.login.is_none() {
                    if !restores.is_empty() {
                        reply_rpc(rid, Err(anyhow!("CONFLICT: restore already in progress")));
                        continue;
                    }
                    let mut staged = Node::idle(node.mode, &node.source, node.os_input, node.root.clone(), node.identity_dir.clone(), node.tx.clone());
                    let (release, gate) = oneshot::channel();
                    staged.signal_gate = Some(gate);
                    let (sender, cancel) = oneshot::channel();
                    cancel_restore = Some(sender);
                    let params = p.clone();
                    restores.spawn(async move {
                        let outcome = staged.restore_auth(&params, Some(cancel)).await;
                        (rid, staged, outcome, release)
                    });
                    continue;
                }
                if matches!(method, "login" | "login.verify" | "guest.start" | "logout" | "account.register" | "register") {
                    cancel_restore.take();
                }
                if method=="usb.devices" {
                    if node.login.is_none(){reply_rpc(rid,Err(anyhow!("FORBIDDEN: login required")));continue}
                    if inventory.len()>=3{reply_rpc(rid,Err(anyhow!("CONFLICT: platform queries busy")));continue}
                    inventory.spawn(async move{reply_rpc(rid,features::usb_devices().await)});continue
                }
                if method=="virtual_display.list" && p.get("target").is_some() && !matches!(p["target"].as_str(), Some("host"|"local")) {
                    reply_rpc(rid,Err(anyhow!("INVALID_MESSAGE: expected target host or local")));continue
                }
                let local_vdd_list = method == "virtual_display.list" && p["target"] != "host"
                    && (p.get("sid").is_none() || (p["target"]=="local" && id(p,"sid").ok().and_then(|sid|node.active.get(&sid)).is_some_and(|a|a.role==Role::Viewer) && p["generation"]==1));
                if matches!(method,"displays.list"|"platform.permissions"|"platform.probe") || local_vdd_list {
                    if node.login.is_none() || !(node.mode.supports(Role::Host) || local_vdd_list && p["target"]=="local") {
                        reply_rpc(rid,Err(anyhow!("FORBIDDEN: authenticated local device required")));continue
                    }
                    if inventory.len()>=3{reply_rpc(rid,Err(anyhow!("CONFLICT: platform queries busy")));continue}
                    let operation=method.to_owned();inventory.spawn(async move{reply_rpc(rid,platform_inventory(&operation).await)});continue
                }
                // A headless Windows host can provision its base display before screen preflight.
                if node.active.is_empty() && p.get("sid").is_none() && matches!(method,"virtual_display.create"|"virtual_display.remove") {
                    let local = p.get("target").is_none_or(|v|v=="local");
                    if !cfg!(windows) || !node.mode.supports(Role::Host) || node.login.is_none() || !local {
                        reply_rpc(rid,Err(anyhow!("FORBIDDEN: authenticated local Windows Host required")));continue
                    }
                    if p["auto_remove_on_disconnect"] != false || p.get("select").is_some_and(|v|v!=false) {
                        reply_rpc(rid,Err(anyhow!("INVALID_MESSAGE: idle operation requires explicit persistent mode")));continue
                    }
                    if inventory.len()>=3 {reply_rpc(rid,Err(anyhow!("CONFLICT: platform queries busy")));continue}
                    let mode=virtual_display::Mode::read(p);
                    let create=method=="virtual_display.create";
                    inventory.spawn(async move {reply_rpc(rid,async {
                        let mut v=virtual_display::persistent(create,mode?).await?;
                        v["selected"]=json!(false);
                        v["auto_remove_on_disconnect"]=json!(false);
                        Ok(v)
                    }.await)});continue
                }
                let permissions_method = matches!(method, "session.permissions.get"|"session.permissions.set");
                if permissions_method && node.login.is_none() {
                    reply_rpc(rid, Err(anyhow!("FORBIDDEN: authenticated local Host required")));continue;
                }
                if permissions_method && node.active.is_empty() {
                    reply_rpc(rid, Err(anyhow!("STALE_GENERATION")));continue;
                }
                let session_method=features::family(method).is_some() || permissions_method || method.starts_with("input.") || method.starts_with("clipboard.") ||
                    method.starts_with("file.") || matches!(method,"preview.presented"|"stats"|"privacy.set"|"mute.set"|"host_input_lock.set"|"media.profile.request"|"media.profile.set"|"display.select"|"virtual_display.list"|"virtual_display.allow"|"virtual_display.create"|"virtual_display.remove");
                if session_method {
                    if !node.active.is_empty() {
                        let Some(a)=id(p,"sid").ok().and_then(|sid|node.active.get(&sid)) else {
                            reply_rpc(rid,Err(anyhow!("STALE_GENERATION"))); continue;
                        };
                        if p["generation"]!=1 {
                            reply_rpc(rid,Err(anyhow!("STALE_GENERATION")));continue;
                        }
                        if a.capability.is_some_and(|tool| method!="stats" && features::family(method)!=Some(tool.extension())) {
                            reply_rpc(rid,Err(anyhow!("FORBIDDEN: method outside signed tool capability"))); continue;
                        }
                        if permissions_method && a.role != Role::Host {
                            reply_rpc(rid, Err(anyhow!("FORBIDDEN: active local Host required")));continue;
                        }
                        let mut payload=p.clone();
                        if let Some(body)=payload.as_object_mut(){body.remove("sid");body.remove("generation");}
                        let (reply,wait)=oneshot::channel();
                        let request=Request{method:method.into(),params:payload,reply};
                        if a.cmd.try_send(request).is_ok(){
                            tokio::spawn(async move {
                                let r=wait.await.unwrap_or_else(|_|Err(anyhow!("session closed")));
                                reply_rpc(rid,r);
                            });
                            continue
                        }
                    }
                    reply_rpc(rid,Err(anyhow!("session unavailable")));
                } else {
                    reply_rpc(rid,node.rpc(method,p).await);
                }
            }
        }
    }
    drop(cancel_restore);
    if node.login.as_ref().is_some_and(|l| l.guest) {
        let _ = node.stop_guest().await;
    } else {
        node.end("parent exited").await;
    }
    // On graceful frontend exit, finish an in-flight rotation before closing the socket.
    // The last sender going away stops Connection::run without revoking account credentials.
    drop(rx);
    node.login.take();
    if let Some(mut ws) = node.ws.take() {
        if tokio::time::timeout(Duration::from_secs(16), &mut ws)
            .await
            .is_err()
        {
            ws.abort();
        }
    }
    while let Some(done) = restores.join_next().await {
        drop(done);
    }
    Ok(())
}
fn reply_rpc(id: Value, r: Result<Value>) {
    match r {
        Ok(value) => line(json!({"jsonrpc":"2.0","id":id,"result":value})),
        Err(e) => {
            if let Some(http) = e.downcast_ref::<auth::HttpError>() {
                let mut data = json!({"code":http.code,"status":http.status});
                if let Some(seconds) = http.retry_after {
                    data["retry_after"] = json!(seconds);
                }
                line(
                    json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":http.to_string(),"data":data}}),
                );
                return;
            }
            let message = format!("{e:#}");
            let code = match e.downcast_ref::<rd_session::control::ControlError>() {
                Some(rd_session::control::ControlError::Status { code, .. }) => code.as_str(),
                _ if message.starts_with("CAPABILITY_UNAVAILABLE") => "CAPABILITY_UNAVAILABLE",
                _ if message.starts_with("CONFLICT") => "CONFLICT",
                _ if message.starts_with("STALE_GENERATION") => "STALE_GENERATION",
                _ if message.starts_with("FORBIDDEN") => "FORBIDDEN",
                _ if message.starts_with("IDENTITY_MISMATCH") => "IDENTITY_MISMATCH",
                _ if message.starts_with("NOT_FOUND") => "NOT_FOUND",
                _ if message.starts_with("EXPIRED") => "EXPIRED",
                _ if message.starts_with("INVALID_MESSAGE") => "INVALID_MESSAGE",
                _ => "UNAVAILABLE",
            };
            line(
                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":message,"data":{"code":code}}}),
            );
        }
    }
}

#[cfg(test)]
mod session_routes_tests {
    use super::*;

    #[test]
    fn revocation_is_bound_to_the_server_recipient_and_current_generation() {
        let (local, sid) = (Uuid::new_v4(), Uuid::new_v4());
        let valid = json!({"type":"session.revoked","from":"server","to":local,"sid":sid,"generation":1,
                        "payload":{"reason":"access_revoked"}});
        assert_eq!(revoked_session(&valid, local), Some(sid));
        for (field, value) in [
            ("from", json!(Uuid::new_v4())),
            ("to", json!(Uuid::new_v4())),
            ("generation", json!(2)),
            ("sid", Value::Null),
            ("payload", json!({"reason":"user"})),
        ] {
            let mut frame = valid.clone();
            frame[field] = value;
            assert_eq!(revoked_session(&frame, local), None);
        }
    }

    #[tokio::test]
    async fn a_pending_invite_reserves_only_its_kind_and_expires_independently() {
        let (tx, _rx) = mpsc::channel(1);
        let mut node = Node::idle(
            NodeMode::Bidirectional,
            "synthetic",
            false,
            PathBuf::new(),
            PathBuf::new(),
            tx,
        );
        let peer = Uuid::new_v4();
        let mut sessions = Vec::new();
        let now = tokio::time::Instant::now();
        for kind in [
            None,
            Some(Capability::Files),
            Some(Capability::Ports),
            Some(Capability::Seamless),
            Some(Capability::Terminal),
            Some(Capability::Usb),
        ] {
            let sid = Uuid::new_v4();
            assert!(node.slot_free(kind, peer, None, Role::Host));
            node.pending.insert(
                sid,
                Pending {
                    capability: kind,
                    peer,
                    frame: json!({"sid":sid}),
                    peer_key: String::new(),
                    deadline: if kind == Some(Capability::Files) {
                        now
                    } else {
                        now + Duration::from_secs(30)
                    },
                },
            );
            assert!(!node.slot_free(kind, peer, None, Role::Host));
            assert!(node.slot_free(kind, peer, Some(sid), Role::Host));
            sessions.push((kind, sid));
        }
        let second = Uuid::new_v4();
        assert!(node.slot_free(Some(Capability::Usb), second, None, Role::Host));
        assert!(!node.slot_free(Some(Capability::Ports), second, None, Role::Host));
        let usb = Some(Capability::Usb);
        let mut extra = Vec::new();
        for _ in 0..3 {
            let other = Uuid::new_v4();
            let sid = Uuid::new_v4();
            assert!(node.slot_free(usb, other, None, Role::Host));
            node.pending.insert(
                sid,
                Pending {
                    capability: usb,
                    peer: other,
                    frame: json!({"sid":sid}),
                    peer_key: String::new(),
                    deadline: now + Duration::from_secs(30),
                },
            );
            extra.push((sid, other));
        }
        assert!(!node.slot_free(usb, Uuid::new_v4(), None, Role::Host));
        assert!(node.slot_free(usb, extra[0].1, Some(extra[0].0), Role::Host));
        for (sid, _) in extra {
            node.pending.remove(&sid);
        }
        node.expire_pending();
        assert_eq!(node.pending.len(), sessions.len() - 1);
        for (kind, sid) in sessions {
            assert_eq!(
                node.pending.contains_key(&sid),
                kind != Some(Capability::Files)
            );
        }
    }
}

#[cfg(test)]
#[test]
fn desktop_viewers_are_bounded_by_peer_and_never_overlap_host_access() {
    let peers = [
        Uuid::new_v4(),
        Uuid::new_v4(),
        Uuid::new_v4(),
        Uuid::new_v4(),
        Uuid::new_v4(),
    ];
    for count in 0..MAX_DESKTOP_VIEWERS {
        assert!(desktop_viewer_slot(
            peers[..count].iter().map(|peer| (Role::Viewer, *peer)),
            peers[count]
        ));
    }
    assert!(!desktop_viewer_slot(
        peers[..MAX_DESKTOP_VIEWERS]
            .iter()
            .map(|peer| (Role::Viewer, *peer)),
        peers[MAX_DESKTOP_VIEWERS]
    ));
    assert!(!desktop_viewer_slot(
        [(Role::Host, peers[0])].into_iter(),
        peers[1]
    ));
    assert!(!desktop_viewer_slot(
        [(Role::Viewer, peers[0])].into_iter(),
        peers[0]
    ));
}
