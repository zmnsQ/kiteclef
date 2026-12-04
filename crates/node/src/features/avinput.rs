//! A device is opened only after local and remote consent within this session.
//! Every packet names both consent epochs to reject buffered input after a stop.
use super::{FeatureCommand, FeatureContext};
use anyhow::{bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    sync::{
        atomic::{AtomicU32, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::sync::mpsc;
mod pads;
mod worker;
use worker::{Event, Incoming, Worker};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Mic,
    Pad,
}
impl Kind {
    fn name(self) -> &'static str {
        match self {
            Self::Mic => "mic",
            Self::Pad => "gamepad",
        }
    }
    fn grant(self) -> &'static str {
        match self {
            Self::Mic => "audio",
            Self::Pad => "input",
        }
    }
    fn channel(self) -> &'static str {
        match self {
            Self::Mic => rd_mic::CHANNEL,
            Self::Pad => rd_gamepad::CHANNEL,
        }
    }
}
/// A worker also checks the epoch directly before touching a device, including
/// when the watch channel coalesces a disable/re-enable into one notification.
struct Permission {
    kind: Kind,
    scopes: tokio::sync::watch::Receiver<Vec<String>>,
    epoch: Arc<AtomicU32>,
    expected: u32,
}
impl Permission {
    fn valid(&self) -> bool {
        (self.kind != Kind::Pad || self.epoch.load(Ordering::Acquire) == self.expected)
            && self.scopes.borrow().iter().any(|s| s == self.kind.grant())
    }
}
#[derive(Clone, Default)]
struct Options {
    device: String,
    controls: rd_mic::Controls,
    bindings: [Option<String>; 4],
    allowed_slots: [bool; 4],
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Consent {
    feature: Kind,
    epoch: Option<u64>,
}
struct Lane {
    kind: Kind,
    local: Option<u64>,
    remote: Option<u64>,
    instance: u64,
    policy_epoch: u32,
    worker: Option<Worker>,
    device_lease: Arc<std::sync::Mutex<()>>,
    options: Options,
    // Kept for the whole session so unplugging one controller cannot renumber another.
    directory: [Option<rd_gamepad::runtime::Device>; 4],
    error: Option<String>,
    automatic: bool,
    sink_available: Option<bool>,
    peer_mapped: Option<[bool; 4]>,
    peer_generations: [u32; 4],
    published: Option<Value>,
    peer_devices: Vec<Value>,
    last_report: Option<Value>,
    fixture_devices: Vec<rd_gamepad::runtime::Device>,
}
fn nonce() -> u64 {
    rand::random::<u64>().max(1)
}
impl Lane {
    fn new(kind: Kind) -> Self {
        Self {
            kind,
            local: None,
            remote: None,
            instance: 0,
            policy_epoch: 0,
            worker: None,
            device_lease: Default::default(),
            options: Options::default(),
            directory: Default::default(),
            error: None,
            automatic: false,
            sink_available: None,
            peer_mapped: None,
            peer_generations: [0; 4],
            published: None,
            peer_devices: Vec::new(),
            last_report: None,
            fixture_devices: pads::fixture_devices(),
        }
    }
    fn stop(&mut self) {
        self.worker = None;
        self.instance = 0;
        self.peer_mapped = None;
        self.peer_generations = [0; 4];
        self.published = None;
        self.peer_devices.clear();
        self.last_report = None;
    }
    fn authorized(&self, ctx: &FeatureContext) -> bool {
        permitted(ctx, self.kind)
            && (self.kind != Kind::Pad
                || self.policy_epoch == ctx.input_epoch.load(Ordering::Acquire))
    }
    fn status(&self, host: bool, test: bool, permitted: bool) -> Value {
        let stats = self
            .worker
            .as_ref()
            .and_then(|w| w.metrics.lock().ok().map(|v| v.clone()))
            .unwrap_or_default();
        let selected_slots: Vec<_> = self
            .options
            .allowed_slots
            .iter()
            .enumerate()
            .filter_map(|(slot, selected)| selected.then_some(slot))
            .collect();
        let mut result = json!({
            "enabled": self.local.is_some(),
            "peer_enabled": self.remote.is_some(),
            "active": stats.active,
            "permitted": permitted,
            "role": if host { "receiver" } else { "sender" },
            "backend": if test { "test_fixture" } else { "native" },
            "device": self.options.device,
            "muted": self.options.controls.muted,
            "gain_db": self.options.controls.gain_db,
            "noise_gate": self.options.controls.noise_reduction,
            "selected_slots": selected_slots,
            "level": stats.rms,
            "rms": stats.rms,
            "peak": stats.peak,
            "frames": stats.frames,
            "rumble": stats.rumble,
            "rumble_failed": stats.rumble_failed,
            "connected": stats.connected,
            "error": self.error
        });
        if self.kind == Kind::Pad {
            result["auto_attach"] = json!(self.automatic);
            result["sink_available"] = json!(self.sink_available);
            if host && self.sink_available == Some(false) && cfg!(target_os = "macos") {
                result["unavailable_reason"] = json!("macos_virtual_hid_unavailable");
            }
            result["mapped"] = if host {
                json!(stats.connected)
            } else {
                json!(self
                    .peer_mapped
                    .map(|remote| std::array::from_fn::<_, 4, _>(|i| remote[i]
                        && stats.connected[i]
                        && self.directory[i].as_ref().map(|d| &d.id)
                            == stats.physical_ids[i].as_ref()
                        && self.peer_generations[i] != 0
                        && self.peer_generations[i] == stats.generations[i])))
            };
            result["slot_generations"] = json!(stats.generations);
            result["devices"] = if host {
                json!(self.peer_devices)
            } else {
                json!(self.labels(true))
            };
        }
        if test && self.kind == Kind::Pad {
            result["fixture_axes"] = json!(stats.fixture_axes);
            result["fixture_rumble"] = json!(stats.fixture_rumble);
        }
        result
    }
    fn reconcile(
        &mut self,
        ctx: &FeatureContext,
        test: bool,
        events: &mpsc::Sender<Event>,
    ) -> Result<()> {
        if !self.authorized(ctx) || self.local.is_none() || self.remote.is_none() {
            self.stop();
        } else if self.worker.is_none() {
            self.instance = nonce();
            self.worker = Some(Worker::new(
                Permission {
                    kind: self.kind,
                    scopes: ctx.grants.clone(),
                    epoch: ctx.input_epoch.clone(),
                    expected: self.policy_epoch,
                },
                ctx.host,
                self.instance,
                self.options.clone(),
                test,
                events.clone(),
                self.device_lease.clone(),
            )?);
        }
        Ok(())
    }
    async fn devices(&mut self, host: bool, test: bool) -> Result<Value> {
        match self.kind {
            Kind::Mic => {
                let names = if test {
                    vec![if host {
                        "Fixture output"
                    } else {
                        "Fixture microphone"
                    }
                    .into()]
                } else {
                    tokio::task::spawn_blocking(move || rd_mic::device_names(!host)).await??
                };
                Ok(
                    json!({"available":!names.is_empty(),"devices":names.into_iter().map(|n|json!({"id":n,"name":n})).collect::<Vec<_>>(),"backend":if test{"test_fixture"}else{"native"}}),
                )
            }
            Kind::Pad if host => {
                let available = if test {
                    true
                } else {
                    tokio::task::spawn_blocking(rd_gamepad::runtime::output_available).await?
                };
                self.sink_available = Some(available);
                Ok(
                    json!({"available":available,"devices":[],"backend":if test{"test_fixture"}else if cfg!(windows){"vigembus"}else if cfg!(target_os="linux"){"uinput"}else if cfg!(target_os="macos"){"macos_hid"}else{"unavailable"},"requires_driver":!test && !cfg!(target_os="macos"),"unavailable_reason":if !available && cfg!(target_os="macos"){Some("macos_virtual_hid_unavailable")}else{None}}),
                )
            }
            Kind::Pad => {
                let found = if test {
                    self.fixture_devices.clone()
                } else {
                    tokio::task::spawn_blocking(rd_gamepad::runtime::devices).await?
                };
                for slot in &mut self.directory {
                    if let Some(old) = slot {
                        *slot = found.iter().find(|d| d.id == old.id).cloned();
                    }
                }
                for d in found {
                    if !self.directory.iter().flatten().any(|s| s.id == d.id) {
                        if let Some(free) = self.directory.iter_mut().find(|v| v.is_none()) {
                            *free = Some(d);
                        }
                    }
                }
                Ok(
                    json!({"available":self.directory.iter().any(Option::is_some),"backend":if test{"test_fixture"}else{"native"},
                    "devices":self.labels(true) }),
                )
            }
        }
    }
    async fn configure(&mut self, p: &Value, host: bool, test: bool) -> Result<Options> {
        let mut options = self.options.clone();
        let list = self.devices(host, test).await?;
        ensure!(
            list["available"] == true,
            "CAPABILITY_UNAVAILABLE: device or required virtual driver unavailable"
        );
        if self.kind == Kind::Mic {
            let name = p
                .get("device")
                .and_then(Value::as_str)
                .unwrap_or(&options.device)
                .to_owned();
            ensure!(
                name.len() <= 1024
                    && ((!host && name.is_empty())
                        || list["devices"]
                            .as_array()
                            .unwrap()
                            .iter()
                            .any(|v| v["id"] == name)),
                "CAPABILITY_UNAVAILABLE: select an available local audio device"
            );
            ensure!(
                !host
                    || ["gain_db", "noise_gate", "muted"]
                        .iter()
                        .all(|k| p.get(k).is_none()),
                "INVALID_MESSAGE: microphone controls belong to sender"
            );
            options.device = name;
            if let Some(value) = p.get("gain_db") {
                let gain = value.as_f64().context("INVALID_MESSAGE: gain")?;
                ensure!((-60.0..=24.0).contains(&gain), "INVALID_MESSAGE: gain");
                options.controls.gain_db = gain as f32;
            }
            if let Some(v) = p.get("muted") {
                options.controls.muted = v.as_bool().context("INVALID_MESSAGE: muted")?;
            }
            if let Some(v) = p.get("noise_gate") {
                options.controls.noise_reduction =
                    v.as_bool().context("INVALID_MESSAGE: noise gate")?;
            }
        } else {
            let ids = if let Some(value) = p.get("slots") {
                serde_json::from_value::<Vec<usize>>(value.clone())
                    .context("INVALID_MESSAGE: select gamepad slots")?
            } else {
                options
                    .allowed_slots
                    .iter()
                    .enumerate()
                    .filter_map(|(i, on)| on.then_some(i))
                    .collect()
            };
            ensure!(
                !ids.is_empty() && ids.len() <= 4 && ids.iter().all(|&i| i < 4),
                "INVALID_MESSAGE: invalid slots"
            );
            options.allowed_slots = [false; 4];
            options.bindings = Default::default();
            for i in ids {
                ensure!(!options.allowed_slots[i], "INVALID_MESSAGE: duplicate slot");
                options.allowed_slots[i] = true;
                if !host {
                    let device = self.directory[i]
                        .as_ref()
                        .context("CAPABILITY_UNAVAILABLE: controller disconnected")?;
                    ensure!(
                        device.usable,
                        "CAPABILITY_UNAVAILABLE: no standard physical mapping"
                    );
                    if let Some(requested) = p.get("bindings") {
                        ensure!(
                            requested.get(i.to_string()).and_then(Value::as_str)
                                == Some(device.id.as_str()),
                            "CAPABILITY_UNAVAILABLE: selected controller changed"
                        );
                    } else if p.get("slots").is_none()
                        && self.options.bindings[i].as_ref() != Some(&device.id)
                    {
                        bail!("CAPABILITY_UNAVAILABLE: selected controller changed");
                    }
                    options.bindings[i] = Some(device.id.clone());
                }
            }
        }
        Ok(options)
    }
    fn incoming(&self, bytes: Vec<u8>, permitted: bool) -> Result<()> {
        let Some(worker) = self.worker.as_ref() else {
            return Ok(());
        };
        if !permitted || bytes.len() < 16 {
            return Ok(());
        }
        let sender = u64::from_be_bytes(bytes[..8].try_into()?);
        let receiver = u64::from_be_bytes(bytes[8..16].try_into()?);
        if self.remote != Some(sender) || self.local != Some(receiver) {
            return Ok(());
        }
        let limit = match self.kind {
            Kind::Mic => rd_mic::MAX_OPUS + 5,
            Kind::Pad => rd_gamepad::MAX_FRAME,
        };
        ensure!(
            bytes.len() <= 16 + limit,
            "INVALID_MESSAGE: excessive device payload"
        );
        if self.kind == Kind::Pad {
            let frame = rd_gamepad::Frame::decode(&bytes[16..])?;
            if !self.options.allowed_slots[frame.slot as usize] {
                return Ok(());
            }
        }
        match worker.tx.try_send(Incoming::Data(bytes[16..].to_vec())) {
            Ok(()) => Ok(()),
            Err(mpsc::error::TrySendError::Full(_)) if self.kind == Kind::Mic => Ok(()),
            Err(_) => bail!("device input queue unavailable"),
        }
    }
}
struct Session {
    mic: Lane,
    pad: Lane,
    host: bool,
    test: bool,
    tx: mpsc::Sender<Event>,
}
impl Session {
    fn lane(&mut self, k: Kind) -> &mut Lane {
        match k {
            Kind::Mic => &mut self.mic,
            Kind::Pad => &mut self.pad,
        }
    }
    async fn announce(ctx: &FeatureContext, lane: &Lane) -> Result<()> {
        let value = serde_json::to_string(&Consent {
            feature: lane.kind,
            epoch: lane.local,
        })?;
        ctx.pc.send_text(ctx.label, &value).await
    }
    fn notify(ctx: &FeatureContext, lane: &Lane, test: bool) {
        let mut s = lane.status(ctx.host, test, permitted(ctx, lane.kind));
        s["sid"] = json!(ctx.sid);
        s["generation"] = json!(1);
        crate::event(&format!("{}.status", lane.kind.name()), s);
    }
    async fn command(&mut self, ctx: &FeatureContext, cmd: &FeatureCommand) -> Result<Value> {
        let (prefix, action) = cmd
            .method
            .split_once('.')
            .context("invalid device method")?;
        let kind = if prefix == "mic" {
            Kind::Mic
        } else {
            Kind::Pad
        };
        let (host, test, tx) = (self.host, self.test, self.tx.clone());
        let lane = self.lane(kind);
        let allowed = permitted(ctx, kind);
        match action {
            "devices" => {
                let repair = host
                    && kind == Kind::Pad
                    && cmd.params["resume_auto"] == true
                    && lane.sink_available == Some(false)
                    && lane.local.is_none();
                let inventory = lane.devices(host, test).await?;
                if repair && lane.sink_available == Some(true) {
                    lane.enable_auto_if_available(ctx, test, &tx).await?;
                    Self::notify(ctx, lane, test);
                }
                Ok(inventory)
            }
            "status" => Ok(lane.status(host, test, allowed)),
            "configure" => {
                ensure!(allowed, "FORBIDDEN: scope absent");
                ensure!(
                    lane.local.is_none(),
                    "CONFLICT: disable before changing a device"
                );
                lane.options = lane.configure(&cmd.params, host, test).await?;
                lane.error = None;
                Ok(lane.status(host, test, allowed))
            }
            "test.devices" if test && kind == Kind::Pad && !host => {
                let names: Vec<String> = serde_json::from_value(cmd.params["names"].clone())?;
                ensure!(
                    names.len() <= 4 && names.iter().all(|n| !n.is_empty() && n.len() <= 96),
                    "invalid fixture labels"
                );
                lane.fixture_devices = names
                    .into_iter()
                    .map(|name| rd_gamepad::runtime::Device {
                        id: format!("test:{name}"),
                        family: rd_gamepad::runtime::family(&name, "", 0),
                        name,
                        usable: true,
                    })
                    .collect();
                Ok(json!({}))
            }
            "set" => {
                let enable = cmd.params["enabled"]
                    .as_bool()
                    .context("INVALID_MESSAGE: enabled")?;
                if enable {
                    ensure!(allowed, "FORBIDDEN: scope absent");
                    let prior_epoch = ctx.input_epoch.load(Ordering::Acquire);
                    let opts = lane.configure(&cmd.params, host, test).await?;
                    ensure!(
                        permitted(ctx, kind)
                            && (kind != Kind::Pad
                                || prior_epoch == ctx.input_epoch.load(Ordering::Acquire)),
                        "FORBIDDEN: scope revoked"
                    );
                    lane.policy_epoch = prior_epoch;
                    lane.stop();
                    lane.options = opts;
                    lane.local = Some(nonce());
                    lane.error = None;
                } else {
                    lane.stop();
                    lane.local = None;
                    lane.error = None;
                }
                lane.automatic = false;
                Self::announce(ctx, lane).await?;
                lane.reconcile(ctx, test, &tx)?;
                Self::notify(ctx, lane, test);
                Ok(lane.status(host, test, allowed))
            }
            "test.rumble" if test && kind == Kind::Pad && host && allowed => {
                let slot = cmd.params["slot"]
                    .as_u64()
                    .filter(|s| *s < 4)
                    .context("invalid fixture slot")? as u8;
                ensure!(
                    lane.options.allowed_slots[slot as usize],
                    "FORBIDDEN: slot disabled"
                );
                lane.worker
                    .as_ref()
                    .context("FORBIDDEN: gamepad disabled")?
                    .tx
                    .try_send(Incoming::TestRumble(slot))?;
                Ok(json!({}))
            }
            _ => bail!("CAPABILITY_UNAVAILABLE: unknown device command"),
        }
    }
    async fn fail(ctx: &FeatureContext, lane: &mut Lane, test: bool, error: String) -> Result<()> {
        lane.stop();
        lane.local = None;
        lane.error = Some(error);
        Self::announce(ctx, lane).await?;
        Self::notify(ctx, lane, test);
        Ok(())
    }
}
fn permitted(ctx: &FeatureContext, kind: Kind) -> bool {
    ctx.grants.borrow().iter().any(|s| s == kind.grant())
}

pub(super) async fn run(mut ctx: FeatureContext) -> Result<()> {
    let (tx, mut events) = mpsc::channel(64);
    let test = cfg!(feature = "interop-tests")
        && std::env::var("RD_AVINPUT_FIXTURE").as_deref() == Ok("1");
    let mut s = Session {
        mic: Lane::new(Kind::Mic),
        pad: Lane::new(Kind::Pad),
        host: ctx.host,
        test,
        tx,
    };
    s.pad.start_auto(&ctx, test, &s.tx).await?;
    let mut scan = tokio::time::interval(Duration::from_millis(500));
    scan.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let pc = ctx.pc.clone();
    let wait = Duration::from_secs(3600);
    let mut meter = tokio::time::interval(Duration::from_millis(250));
    meter.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        tokio::select! {
            biased;
            changed=ctx.gamepad_auto.changed(), if ctx.host && ctx.pad_reports => {
                if changed.is_err(){return Ok(())}
                if !*ctx.gamepad_auto.borrow() {
                    s.pad.stop();s.pad.local=None;s.pad.automatic=false;
                    Session::announce(&ctx,&s.pad).await?;
                } else if s.pad.local.is_none() {s.pad.start_auto(&ctx,test,&s.tx).await?;}
                Session::notify(&ctx,&s.pad,test);
            }
            _=scan.tick(), if ctx.pad_reports => {s.pad.tick(&ctx,test).await?;}
            grant = ctx.grants.changed() => {
                if grant.is_err() { return Ok(()); }
                for kind in [Kind::Mic, Kind::Pad] {
                    let lane = s.lane(kind);
                    if lane.local.is_some() && !lane.authorized(&ctx) {
                        lane.stop();
                        lane.local = None;
                        lane.automatic=false;
                        Session::announce(&ctx, lane).await?;
                        Session::notify(&ctx, lane, test);
                    }
                }
            }
            command = ctx.commands.recv() => {
                let Some(command) = command else { return Ok(()); };
                let result = s.command(&ctx, &command).await;
                let _ = command.reply.send(result);
            }
            raw = pc.recv_text(ctx.label, wait) => {
                let raw = raw?;
                ensure!(raw.len() <= 4096,"oversized device message");
                let value:Value=serde_json::from_str(&raw)?;
                if value.get("pad_report").is_some() {
                    s.pad.receive_report(&ctx,&value)?;
                    Session::notify(&ctx,&s.pad,test);
                    continue;
                }
                let consent: Consent = serde_json::from_value(value)?;
                ensure!(consent.epoch != Some(0), "invalid consent");
                let tx = s.tx.clone();
                let lane = s.lane(consent.feature);
                if lane.remote != consent.epoch {
                    lane.stop();
                    lane.remote = consent.epoch;
                    lane.reconcile(&ctx, test, &tx)?;
                    Session::notify(&ctx, lane, test);
                }
            }
            event = events.recv() => {
                match event.context("device worker closed")? {
                    Event::End(kind, instance, error) => {
                        let lane = s.lane(kind);
                        if lane.instance == instance {
                            Session::fail(&ctx, lane, test, error).await?;
                        }
                    }
                    Event::Data(kind, instance, data) => {
                        let lane = s.lane(kind);
                        if lane.instance != instance || !lane.authorized(&ctx) { continue; }
                        if let (Some(local), Some(remote)) = (lane.local, lane.remote) {
                            let mut packet = Vec::with_capacity(16 + data.len());
                            packet.extend(local.to_be_bytes());
                            packet.extend(remote.to_be_bytes());
                            packet.extend(data);
                            pc.send_binary(kind.channel(), &packet).await?;
                        }
                    }
                }
            }
            _ = meter.tick(), if s.mic.worker.is_some() => {
                Session::notify(&ctx, &s.mic, test);
            }
            packet = pc.recv_binary(rd_gamepad::CHANNEL, wait) => {
                if let Err(error) = s.pad.incoming(packet?, s.pad.authorized(&ctx)) {
                    Session::fail(&ctx, &mut s.pad, test, error.to_string()).await?;
                }
            }
            packet = pc.recv_binary(rd_mic::CHANNEL, wait) => {
                let packet = packet?;
                if ctx.host {
                    if let Err(error) = s.mic.incoming(packet, permitted(&ctx, Kind::Mic)) {
                        Session::fail(&ctx, &mut s.mic, test, error.to_string()).await?;
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reinstating_scope_before_device_thread_wakes_does_not_reauthorize_old_controller() {
        let (source, scopes) = tokio::sync::watch::channel(vec!["input".into()]);
        let epoch = Arc::new(AtomicU32::new(0));
        let permission = Permission {
            kind: Kind::Pad,
            scopes,
            epoch: epoch.clone(),
            expected: 0,
        };
        assert!(permission.valid());
        epoch.store(1, Ordering::Release);
        source.send_replace(vec![]);
        epoch.store(2, Ordering::Release);
        source.send_replace(vec!["input".into()]);
        assert!(!permission.valid());
    }
}
