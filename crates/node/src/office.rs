use super::*;
use crate::permissions::{Group, Permissions};
use rd_input::native::NativeLease;
use rd_input::{
    AbsolutePointer, ButtonPayload, InputState, InputStatePayload, KeyPayload, MotionAccumulator,
    MotionPayload, Wheel,
};
use rd_media::desktop::CaptureSettings;
use rd_rtc::{RtcEngine, CTRL, FILE, MOTION};
use rd_transfer::{
    decode_file_chunk, encode_file_chunk, sha256_file, ClipboardDirection, ClipboardSync,
    FileOffer, FileReceiver, FILE_CHUNK_MAX,
};
use std::collections::HashSet;
use std::{
    fs::File,
    io::{Read, Seek, SeekFrom},
};

pub(super) const HOST_INPUT_PERMISSION: &str = "host_input_permission";

struct Upload {
    offer: FileOffer,
    file: File,
    paused: bool,
}
pub(super) struct Office {
    pub(super) sid: Uuid,
    pub(super) host: bool,
    root: PathBuf,
    pub scopes: Vec<String>,
    pub(super) extensions: Vec<String>,
    pub(super) feature_grants: crate::features::Grants,
    permissions: Permissions,
    pub(super) live_permissions: bool,
    retired: HashSet<Uuid>,
    rebase_motion: bool,
    peer_file_epoch: u32,
    failed_input: bool,
    seq: [u64; 3],
    last: [u64; 3],
    input: InputState,
    movement: MotionAccumulator,
    clipboard: ClipboardSync,
    offer: Option<FileOffer>,
    recv: Option<FileReceiver>,
    upload: Option<Upload>,
    overlay: Option<NativeLease>,
    muted: Option<NativeLease>,
    pub(super) injection: Option<NativeLease>,
    pub(super) capture: CaptureSettings,
    pub(super) formats: Vec<Value>,
    pending_select: Option<Uuid>,
    retired_selections: std::collections::VecDeque<Uuid>,
    pub(super) remote_profiles: bool,
    pub(super) telemetry: crate::telemetry::Telemetry,
    pub(super) bitrate: crate::profiles::AdaptiveBitrate,
    pub(super) requested_profile: Option<Value>,
    pub(super) display: crate::display_control::DisplayControl,
    pub(super) display_operation: bool,
}
impl Office {
    pub(super) fn new(sid: Uuid, host: bool, root: PathBuf, scopes: Vec<String>) -> Self {
        Self {
            sid,
            host,
            root,
            extensions: vec![],
            feature_grants: crate::features::Grants::new(scopes.clone()),
            permissions: Permissions::new(&scopes),
            live_permissions: false,
            retired: HashSet::new(),
            rebase_motion: false,
            peer_file_epoch: 0,
            failed_input: false,
            scopes,
            seq: [0; 3],
            last: [0; 3],
            input: InputState::new(1),
            movement: MotionAccumulator::new(1),
            clipboard: ClipboardSync::new(ClipboardDirection::Both),
            recv: None,
            upload: None,
            offer: None,
            overlay: None,
            muted: None,
            injection: None,
            capture: Default::default(),
            formats: vec![],
            pending_select: None,
            retired_selections: Default::default(),
            remote_profiles: false,
            telemetry: Default::default(),
            requested_profile: None,
            bitrate: Default::default(),
            display: Default::default(),
            display_operation: false,
        }
    }
    fn notify_file(sid: Uuid, name: &str, mut p: Value) {
        p["sid"] = json!(sid);
        p["generation"] = json!(1);
        event(name, p);
    }
    pub(super) fn allowed(&self, s: &str) -> bool {
        self.scopes.iter().any(|v| v == s)
            && Group::for_scope(s).is_none_or(|g| self.permissions.on(g))
    }
    pub(super) fn permission_snapshot(&self) -> Value {
        let mut value = self.permissions.flags();
        value["sid"] = json!(self.sid);
        value["generation"] = json!(1);
        value["approved_scopes"] = json!(self.scopes);
        value["effective_scopes"] = json!(self.effective_scopes());
        value
    }
    pub(super) fn effective_scopes(&self) -> Vec<String> {
        self.scopes
            .iter()
            .filter(|s| self.allowed(s))
            .cloned()
            .collect()
    }
    fn set_permissions(&mut self, next: Permissions) {
        self.permissions = next;
        self.feature_grants.update(
            self.effective_scopes(),
            next.epoch(Group::File),
            next.epoch(Group::Input),
        );
    }
    // During startup we have no pressed keys or input lease to release. Keep the
    // signed approval in the snapshot, but enforce the narrower grants on every channel.
    pub(super) fn degrade_input(&mut self) -> Result<Value> {
        let next = self.permissions.patch(&json!({"input":false}))?;
        self.set_permissions(next);
        self.failed_input = true;
        let mut snapshot = self.permission_snapshot();
        snapshot["reason"] = json!(HOST_INPUT_PERMISSION);
        event("session.permissions.changed", snapshot);
        event(
            "session.input_degraded",
            json!({"sid":self.sid,"generation":1,"reason":HOST_INPUT_PERMISSION}),
        );
        let mut flags = self.permissions.flags();
        flags["reason"] = json!(HOST_INPUT_PERMISSION);
        Ok(flags)
    }
    pub(super) fn permission_flags(&self) -> Value {
        self.permissions.flags()
    }
    fn blocked_frame(&self, group: Group, f: &Value) -> bool {
        !self.permissions.on(group)
            || (self.live_permissions
                && f.get("permission_epoch").map_or(Some(0), Value::as_u64)
                    != Some(self.permissions.epoch(group) as u64))
    }
    // Data already queued on a separate SCTP channel must not execute on reopen.
    // An ID canceled by a local policy change cannot be reused in this session.
    fn cancel_transfers(&mut self) {
        self.recv = None;
        // Original viewers have no sender-initiated cancel. Retain the offer
        // paused until an explicit local resume renegotiates its offset.
        let outgoing = if self.host && !self.live_permissions {
            if let Some(upload) = &mut self.upload {
                upload.paused = true;
                Self::notify_file(
                    self.sid,
                    "file.paused",
                    json!({"file_id":upload.offer.file_id,"reason":"permission_revoked"}),
                );
            }
            None
        } else {
            self.upload.take().map(|u| u.offer)
        };
        for offer in [self.offer.take(), outgoing].into_iter().flatten() {
            self.retired.insert(offer.file_id);
            Self::notify_file(
                self.sid,
                "file.result",
                json!({"file_id":offer.file_id,"status":"rejected","reason":"permission_revoked"}),
            );
        }
    }
    async fn update_permissions(&mut self, pc: &RtcEngine, p: &Value) -> Result<Value> {
        let next = self.permissions.patch(p)?;
        let previous = self.permissions;
        ensure!(
            !self.failed_input || !next.on(Group::Input),
            "CAPABILITY_UNAVAILABLE: reconnect the input backend"
        );
        self.set_permissions(next);
        let mut release_error = None;
        if previous.on(Group::Input) && !next.on(Group::Input) {
            self.rebase_motion = true;
            let empty = self.input.on_revoke();
            if let Some(native) = &mut self.injection {
                let outcome = async {
                    native.send(&serde_json::to_value(&empty)?).await?;
                    if cfg!(windows) {
                        native.send(&json!({"lock":false})).await?;
                    }
                    Ok::<(), anyhow::Error>(())
                }
                .await;
                if let Err(err) = outcome {
                    // Closing the private lease also invokes the helper's key and lock cleanup.
                    self.failed_input = true;
                    if let Some(lease) = self.injection.take() {
                        let _ = lease.restore().await;
                    }
                    release_error = Some(err);
                }
            }
            if self.host {
                event("input.state", json!({"sid":self.sid,"state":empty}));
            }
        }
        if previous.on(Group::Clipboard) && !next.on(Group::Clipboard) {
            self.clipboard = ClipboardSync::new(ClipboardDirection::Both);
        }
        if previous.on(Group::File) && !next.on(Group::File) {
            let incoming = self.offer.as_ref().map(|v| v.file_id);
            self.cancel_transfers();
            // A pre-extension uploader understands the standard rejection response.
            if self.host && !self.live_permissions {
                if let Some(id) = incoming {
                    self.send(pc, "file.result", json!({"file_id":id,"status":"rejected"}))
                        .await?;
                }
            }
        }
        let snapshot = self.permission_snapshot();
        event("session.permissions.changed", snapshot.clone());
        if self.host && self.live_permissions && previous.flags() != next.flags() {
            self.send(pc, "session.permissions", next.flags()).await?;
        }
        if let Some(err) = release_error {
            return Err(err);
        }
        Ok(snapshot)
    }
    fn permit(&self, s: &str) -> Result<()> {
        ensure!(self.allowed(s), "FORBIDDEN: {s}");
        Ok(())
    }
    fn direction(&self, kind: &str, out: bool) -> Result<()> {
        self.permit(&format!(
            "{kind}.{}",
            if self.host == out { "read" } else { "write" }
        ))
    }
    pub(super) async fn send(&mut self, pc: &RtcEngine, t: &str, p: Value) -> Result<Uuid> {
        let (chan, index) = label(t);
        self.seq[index] += 1;
        let id = Uuid::new_v4();
        let mut f = json!({"v":1,"id":id,"sid":self.sid,"generation":1,"seq":self.seq[index],"type":t,"payload":p});
        if self.live_permissions {
            if let Some(g) = Group::for_message(t) {
                f["permission_epoch"] = json!(self.permissions.epoch(g));
            }
        }
        pc.send_text(chan, &f.to_string()).await?;
        Ok(id)
    }
    fn parse(&mut self, raw: &str, channel: &str) -> Result<Value> {
        ensure!(raw.len() <= 16384, "channel frame too large");
        let f: Value = serde_json::from_str(raw)?;
        if f["type"] == "media.telemetry" {
            ensure!(
                channel == CTRL
                    && f["v"] == 1
                    && id(&f, "sid")? == self.sid
                    && f.get("generation").is_none_or(|v| v.as_u64() == Some(1))
                    && f["ts"].as_u64().is_some(),
                "invalid media telemetry envelope"
            );
            ensure!(
                !self.host && self.telemetry_enabled(),
                "unsolicited media telemetry"
            );
            return Ok(f);
        }
        ensure!(
            f["v"] == 1 && id(&f, "sid")? == self.sid && f["generation"] == 1,
            "STALE_GENERATION"
        );
        id(&f, "id")?;
        let seq = f["seq"].as_u64().context("missing sequence")?;
        let (expected, ix) = label(val(&f, "type")?);
        ensure!(
            channel == expected && (1..=2147483647).contains(&seq),
            "invalid channel or sequence"
        );
        ensure!(channel == MOTION || seq > self.last[ix], "replayed control");
        self.last[ix] = self.last[ix].max(seq);
        Ok(f)
    }
    pub(super) async fn read(&mut self, pc: &RtcEngine, t: &str) -> Result<Value> {
        let mut f = self.parse(&pc.recv_text(CTRL, Duration::from_secs(10)).await?, CTRL)?;
        if t == "media.select"
            && !self.host
            && self.live_permissions
            && f["type"] == "session.permissions"
        {
            let p = &f["payload"];
            ensure!(
                self.allowed("input")
                    && p["reason"] == HOST_INPUT_PERMISSION
                    && p["input"] == false
                    && p["file"] == self.permissions.on(Group::File)
                    && p["clipboard"] == self.permissions.on(Group::Clipboard),
                "invalid startup permission change"
            );
            self.degrade_input()?;
            f = self.parse(&pc.recv_text(CTRL, Duration::from_secs(10)).await?, CTRL)?;
        }
        ensure!(f["type"] == t, "unexpected control message");
        Ok(f)
    }
    pub(super) async fn motion(&mut self, raw: &str) -> Result<()> {
        ensure!(self.host, "host input only");
        let previous_sequence = self.last[1];
        let f = self.parse(raw, MOTION)?;
        ensure!(f["type"] == "input.motion", "wrong channel");
        if self.blocked_frame(Group::Input, &f) || self.last[1] == previous_sequence {
            return Ok(());
        }
        self.permit("input")?;
        let delta = self.movement.on_packet(
            f["seq"].as_u64().unwrap(),
            serde_json::from_value(f["payload"].clone())?,
        );
        // Cumulative coordinates may have continued advancing while remote input was off.
        if std::mem::take(&mut self.rebase_motion) {
            return Ok(());
        }
        if let Some((dx, dy)) = delta {
            if let Some(native) = &mut self.injection {
                native.send(&json!({"dx":dx,"dy":dy})).await?;
            }
            event("input.motion", json!({"dx":dx,"dy":dy,"sid":self.sid}));
        }
        Ok(())
    }
    async fn apply_input(&mut self, t: &str, p: &Value) -> Result<()> {
        self.permit("input")?;
        ensure!(self.host, "input receiver must be host");
        match t {
            "input.absolute" | "input.wheel" => {
                let command = if t == "input.absolute" {
                    let point = AbsolutePointer::checked(p)?;
                    json!({"absolute":point,"display_id":self.capture.display,"frame_width":self.capture.profile.width,"frame_height":self.capture.profile.height})
                } else {
                    json!({"wheel":Wheel::checked(p)?})
                };
                if let Some(native) = &mut self.injection {
                    native.send(&command).await?;
                }
                event(t, json!({"sid":self.sid,"generation":1,"payload":p}));
                return Ok(());
            }
            "input.key" => {
                let k: KeyPayload = serde_json::from_value(p.clone())?;
                self.input.on_key(k.usage, k.down);
            }
            "input.button" => {
                let b: ButtonPayload = serde_json::from_value(p.clone())?;
                self.input.on_button(b.button, b.down);
            }
            "input.state" => {
                let s: InputStatePayload = serde_json::from_value(p.clone())?;
                self.input.release_all();
                for k in s.keys {
                    self.input.on_key(k, true);
                }
                for b in s.buttons {
                    self.input.on_button(b, true);
                }
            }
            _ => bail!("invalid input"),
        };
        if let Some(native) = &mut self.injection {
            native
                .send(&serde_json::to_value(self.input.snapshot())?)
                .await?;
        }
        event(
            "input.state",
            json!({"sid":self.sid,"state":self.input.snapshot()}),
        );
        Ok(())
    }
    pub(super) async fn command(&mut self, pc: &RtcEngine, m: &str, p: &Value) -> Result<Value> {
        match m {
            "session.permissions.get" | "session.permissions.set" => {
                ensure!(self.host, "FORBIDDEN: active local Host only");
                if m.ends_with(".get") {
                    return Ok(self.permission_snapshot());
                }
                return self.update_permissions(pc, p).await;
            }
            "media.profile.request" => {
                self.permit("view")?;
                ensure!(
                    !self.host && self.remote_profiles,
                    "CAPABILITY_UNAVAILABLE: peer cannot switch presets"
                );
                let codec = self
                    .formats
                    .first()
                    .and_then(|f| f["codec"].as_str())
                    .unwrap_or("h264");
                let profile = crate::profiles::request(p, codec)?;
                ensure!(
                    profile.bitrate <= self.display.max_bitrate.unwrap_or(120_000_000),
                    "CAPABILITY_UNAVAILABLE: requested bitrate exceeds peer capability"
                );
                ensure!(
                    self.formats.contains(&profile.format()),
                    "CAPABILITY_UNAVAILABLE: format not negotiated"
                );
                if self.display.extended {
                    self.send(pc, "display.profile.request", p.clone()).await?;
                } else {
                    let legacy = match p["preset"].as_str() {
                        Some("hd" | "fhd" | "fhd60") => "hd",
                        Some("qhd" | "qhd60") => "qhd",
                        Some("uhd" | "uhd60") => "uhd",
                        Some("smooth" | "fhd30") => "smooth",
                        _ => bail!("CAPABILITY_UNAVAILABLE: peer only supports legacy presets"),
                    };
                    self.send(pc, m, json!({"preset":legacy})).await?;
                }
            }
            "input.state" | "input.key" | "input.button" | "input.motion" | "input.absolute"
            | "input.wheel" => {
                ensure!(!self.host, "viewer only");
                self.permit("input")?;
                match m {
                    "input.absolute" => {
                        AbsolutePointer::checked(p)?;
                    }
                    "input.wheel" => {
                        Wheel::checked(p)?;
                    }
                    "input.state" => {
                        serde_json::from_value::<InputStatePayload>(p.clone())?;
                    }
                    "input.key" => {
                        serde_json::from_value::<KeyPayload>(p.clone())?;
                    }
                    "input.motion" => {
                        serde_json::from_value::<MotionPayload>(p.clone())?;
                    }
                    _ => {
                        serde_json::from_value::<ButtonPayload>(p.clone())?;
                    }
                }
                self.send(pc, m, p.clone()).await?;
            }
            "clipboard.set" => {
                self.direction("clipboard", true)?;
                if let Some(txt) = self.clipboard.outbound(val(p, "text")?)? {
                    self.send(pc, "clipboard.text", serde_json::to_value(txt)?)
                        .await?;
                } else {
                    return Ok(json!({"suppressed":true}));
                }
            }
            "file.send" => {
                self.direction("file", true)?;
                // File data and Host permission updates use separate ordered channels.
                // Wait for the Viewer to consume the new grant before offering a new ID.
                if self.host
                    && self.live_permissions
                    && self.peer_file_epoch != self.permissions.epoch(Group::File)
                {
                    tokio::time::timeout(Duration::from_secs(3), async {
                        while self.peer_file_epoch != self.permissions.epoch(Group::File) {
                            let raw = pc.recv_text(CTRL, Duration::from_secs(3)).await?;
                            self.control(pc, &raw, CTRL).await?;
                        }
                        Ok::<_, anyhow::Error>(())
                    })
                    .await
                    .context("CONFLICT: awaiting peer permission acknowledgment")??;
                }
                ensure!(self.upload.is_none(), "upload busy");
                let path = PathBuf::from(val(p, "path")?);
                let file = File::open(&path)?;
                let meta = file.metadata()?;
                ensure!(meta.is_file() && meta.len() <= 1 << 30, "unsupported file");
                let file_id = if p.get("file_id").is_some() {
                    id(p, "file_id")?
                } else {
                    Uuid::new_v4()
                };
                ensure!(
                    !self.retired.contains(&file_id),
                    "FORBIDDEN: canceled transfer requires a new file ID"
                );
                let offer = FileOffer {
                    file_id,
                    size: meta.len(),
                    name: path
                        .file_name()
                        .and_then(|s| s.to_str())
                        .context("invalid name")?
                        .into(),
                    sha256: sha256_file(&path)?,
                };
                let o = serde_json::to_value(&offer)?;
                self.upload = Some(Upload {
                    offer,
                    file,
                    paused: p["paused"] == true,
                });
                self.send(pc, "file.offer", o.clone()).await?;
                return Ok(o);
            }
            "file.pause" => {
                self.direction("file", true)?;
                self.upload.as_mut().context("no upload")?.paused = true;
            }
            "file.resume" => {
                self.direction("file", true)?;
                let u = self.upload.as_mut().context("no upload")?;
                u.paused = false;
                let o = serde_json::to_value(&u.offer)?;
                self.send(pc, "file.offer", o).await?;
            }
            "file.accept" => {
                self.direction("file", false)?;
                let f = self.offer.as_ref().context("no offer")?.clone();
                ensure!(id(p, "file_id")? == f.file_id, "wrong offer");
                let dir = self.root.join(f.file_id.to_string());
                ensure!(!dir.join(&f.name).exists(), "destination already exists");
                std::fs::create_dir_all(&dir)?;
                let metadata = dir.join(".offer.json");
                match std::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&metadata)
                {
                    Ok(mut file) => {
                        file.write_all(&serde_json::to_vec(&f)?)?;
                        file.sync_all()?;
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                        let previous: FileOffer =
                            serde_json::from_slice(&std::fs::read(&metadata)?)?;
                        ensure!(previous == f, "resume metadata mismatch");
                    }
                    Err(e) => return Err(e.into()),
                }
                let rx = FileReceiver::new(f, dir)?;
                let a = serde_json::to_value(rx.accept())?;
                self.recv = Some(rx);
                self.send(pc, "file.accept", a.clone()).await?;
                return Ok(a);
            }
            "file.reject" => {
                self.direction("file", false)?;
                let f = self.offer.take().context("no offer")?;
                ensure!(id(p, "file_id")? == f.file_id, "wrong offer");
                self.recv = None;
                self.send(
                    pc,
                    "file.result",
                    json!({"file_id":f.file_id,"status":"rejected"}),
                )
                .await?;
            }
            "privacy.set" | "mute.set" => {
                ensure!(self.host, "FORBIDDEN: host only");
                let enabled = p["enabled"].as_bool().context("expected enabled")?;
                let lease = if m == "privacy.set" {
                    &mut self.overlay
                } else {
                    &mut self.muted
                };
                if enabled && lease.is_none() {
                    let mut args = vec![if m == "privacy.set" {
                        "--privacy"
                    } else {
                        "--mute"
                    }];
                    if let Some(id) = &self.capture.display {
                        args.extend(["--display", id]);
                    }
                    *lease = Some(NativeLease::start(&rd_media::desktop::helper()?, &args).await?);
                } else if !enabled {
                    if let Some(current) = lease.take() {
                        current.restore().await?;
                    }
                }
            }
            "host_input_lock.set" => {
                ensure!(self.host, "FORBIDDEN: local Host only");
                ensure!(
                    cfg!(windows),
                    "CAPABILITY_UNAVAILABLE: Windows local host only"
                );
                self.permit("input")?;
                let on = p["enabled"].as_bool().context("expected enabled")?;
                self.injection
                    .as_mut()
                    .context("CAPABILITY_UNAVAILABLE: select OS input at login")?
                    .send(&json!({"lock":on}))
                    .await?;
                return Ok(json!({"enabled":on,"lease_seconds":if on{15}else{0}}));
            }
            _ => bail!("unsupported session method"),
        }
        Ok(json!({}))
    }
    pub(super) async fn confirm_format(&mut self, pc: &RtcEngine, format: Value) -> Result<()> {
        self.pending_select = Some(
            self.send(pc, "media.select", json!({"format":format}))
                .await?,
        );
        // Other reliable controls may precede the matching acknowledgment on SCTP.
        let result=tokio::time::timeout(Duration::from_secs(6), async {
            while self.pending_select.is_some() {
                tokio::select!{
                    raw=pc.recv_text(CTRL,Duration::from_secs(3600))=>self.control(pc,&raw?,CTRL).await?,
                    raw=pc.recv_text(MOTION,Duration::from_secs(3600))=>self.motion(&raw?).await?,
                }
            }
            Ok::<_, anyhow::Error>(())
        }).await.context("media.confirm timed out").and_then(|r|r);
        if result.is_err() {
            self.retire_selection();
        }
        result
    }
    fn retire_selection(&mut self) {
        if let Some(id) = self.pending_select.take() {
            if self.retired_selections.len() == 16 {
                self.retired_selections.pop_front();
            }
            self.retired_selections.push_back(id);
        }
    }
    fn acknowledge_selection(&mut self, id: Uuid) -> Result<()> {
        if let Some(index) = self.retired_selections.iter().position(|v| *v == id) {
            self.retired_selections.remove(index);
            return Ok(());
        }
        ensure!(
            self.pending_select == Some(id),
            "unexpected format confirmation"
        );
        self.pending_select = None;
        Ok(())
    }
    pub(super) fn can_switch(&self) -> bool {
        self.pending_select.is_none() && self.overlay.is_none()
    }
    pub(super) fn telemetry_enabled(&self) -> bool {
        self.allowed("view") && self.extensions.iter().any(|s| s == "media.telemetry")
    }
    pub(super) async fn control(&mut self, pc: &RtcEngine, raw: &str, channel: &str) -> Result<()> {
        let f = self.parse(raw, channel)?;
        let t = val(&f, "type")?;
        let p = &f["payload"];
        if Group::for_message(t).is_some_and(|g| self.blocked_frame(g, &f)) {
            if self.host && !self.live_permissions && t == "file.offer" {
                self.send(
                    pc,
                    "file.result",
                    json!({"file_id":id(p,"file_id")?,"status":"rejected"}),
                )
                .await?;
            }
            return Ok(());
        }
        if t.starts_with("file.") && self.retired.contains(&id(p, "file_id")?) {
            return Ok(());
        }
        match t {
            "media.telemetry" => {
                if let Some(sample) = crate::telemetry::VideoSample::read(p) {
                    self.telemetry.source(sample, std::time::Instant::now());
                }
            }
            "session.permissions" if !self.host && self.live_permissions => {
                ensure!(
                    ["input", "clipboard", "file"]
                        .iter()
                        .all(|k| p[k].is_boolean()),
                    "invalid Host permission snapshot"
                );
                self.update_permissions(pc, p).await?;
                self.send(
                    pc,
                    "session.permissions.ack",
                    json!({"file_epoch":self.permissions.epoch(Group::File)}),
                )
                .await?;
            }
            "session.permissions.ack" if self.host && self.live_permissions => {
                let epoch = p["file_epoch"].as_u64().context("missing file epoch")?;
                ensure!(
                    epoch <= self.permissions.epoch(Group::File) as u64,
                    "invalid permission acknowledgement"
                );
                self.peer_file_epoch = self.peer_file_epoch.max(epoch as u32);
            }
            "display.capabilities" | "display.vdd.request" | "display.vdd.result" => {
                self.display_control(pc, t, &f).await?;
            }
            "display.profile.request" if self.display.extended && self.host => {
                self.permit("view")?;
                self.requested_profile = Some(p.clone());
            }
            "media.profile.request" if self.host => {
                self.permit("view")?;
                let preset = val(p, "preset")?;
                ensure!(
                    matches!(preset, "smooth" | "hd" | "qhd" | "uhd"),
                    "invalid requested preset"
                );
                self.requested_profile = Some(json!({"preset":preset}));
            }
            "display.profile.result"
                if self.display.extended && !self.host && self.remote_profiles =>
            {
                self.permit("view")?;
                event(
                    "media.profile.result",
                    json!({"sid":self.sid,"generation":1,"applied":p["applied"],"preset":p["preset"],"profile":p["profile"],"bitrate_mode":p["bitrate_mode"],"reason":p["reason"]}),
                );
            }
            "media.profile.result" if !self.host && self.remote_profiles => {
                self.permit("view")?;
                event(
                    "media.profile.result",
                    json!({"sid":self.sid,"generation":1,"preset":p["preset"],"applied":p["applied"]}),
                );
            }
            "media.select" if !self.host => {
                ensure!(self.formats.contains(&p["format"]), "unoffered format");
                self.send(pc, "media.confirm", json!({"select_id":f["id"]}))
                    .await?;
            }
            "media.confirm" if self.host => {
                self.acknowledge_selection(id(p, "select_id")?)?;
            }
            "input.absolute" | "input.wheel" | "input.key" | "input.button" | "input.state" => {
                self.apply_input(t, p).await?
            }
            "clipboard.text" => {
                self.direction("clipboard", false)?;
                if let Some(text) = self.clipboard.inbound(val(p, "text")?)? {
                    event("clipboard.changed", json!({"sid":self.sid,"text":text}));
                }
            }
            "file.offer" => {
                self.direction("file", false)?;
                let o: FileOffer = serde_json::from_value(p.clone())?;
                ensure!(
                    o.size <= 1 << 30
                        && o.name.len() <= 200
                        && !o.name.starts_with('.')
                        && !o.name.contains(['/', '\\', ':', '\0'])
                        && !o.name.is_empty()
                        && o.sha256.len() == 64
                        && o.sha256.bytes().all(|v| v.is_ascii_hexdigit()),
                    "invalid file offer"
                );
                ensure!(
                    self.offer.as_ref().is_none_or(|old| old == &o),
                    "file receiver busy"
                );
                self.recv = None;
                self.offer = Some(o);
                Self::notify_file(self.sid, "file.offered", p.clone());
            }
            "file.accept" => {
                self.direction("file", true)?;
                let u = self.upload.as_mut().context("no upload")?;
                ensure!(u.offer.file_id == id(p, "file_id")?, "wrong file");
                let offset = p["next_offset"].as_u64().context("offset")?;
                ensure!(offset <= u.offer.size, "invalid offset");
                Self::notify_file(self.sid, "file.progress", p.clone());
                if !u.paused {
                    if offset == u.offer.size {
                        self.send(pc, "file.commit", json!({"file_id":p["file_id"]}))
                            .await?;
                    } else {
                        u.file.seek(SeekFrom::Start(offset))?;
                        let mut buf =
                            vec![0; (u.offer.size - offset).min(FILE_CHUNK_MAX as u64) as usize];
                        u.file.read_exact(&mut buf)?;
                        pc.send_binary(
                            FILE,
                            &encode_file_chunk(self.sid, 1, u.offer.file_id, offset, &buf)?,
                        )
                        .await?;
                    }
                }
            }
            "file.commit" => {
                self.direction("file", false)?;
                let rx = self.recv.take().context("no accepted file")?;
                ensure!(rx.offer().file_id == id(p, "file_id")?, "wrong file");
                let o = self.offer.take().context("no offer")?;
                let r = rx.commit()?;
                self.send(pc, "file.result", serde_json::to_value(&r)?)
                    .await?;
                Self::notify_file(
                    self.sid,
                    "file.received",
                    json!({"path":self.root.join(o.file_id.to_string()).join(o.name),"sha256":o.sha256,"file_id":o.file_id}),
                );
            }
            "file.result" => {
                self.direction("file", true)?;
                ensure!(
                    self.upload
                        .as_ref()
                        .is_some_and(|u| Some(u.offer.file_id) == id(p, "file_id").ok()),
                    "wrong file result"
                );
                self.upload = None;
                Self::notify_file(self.sid, "file.result", p.clone());
            }
            _ => bail!("unsupported control message"),
        }
        Ok(())
    }
    pub(super) async fn chunk(&mut self, pc: &RtcEngine, raw: &[u8]) -> Result<()> {
        if !self.permissions.on(Group::File) {
            return Ok(());
        }
        self.direction("file", false)?;
        let (h, b) = decode_file_chunk(raw)?;
        ensure!(h.sid == self.sid && h.generation == 1, "STALE_GENERATION");
        if self.retired.contains(&h.file_id) {
            return Ok(());
        }
        let rx = self.recv.as_mut().context("file not accepted")?;
        rx.write_chunk(h, b)?;
        let a = serde_json::to_value(rx.accept())?;
        self.send(pc, "file.accept", a).await?;
        Ok(())
    }
}

fn label(t: &str) -> (&'static str, usize) {
    if t.starts_with("file.") {
        (FILE, 2)
    } else if t == "input.motion" {
        (MOTION, 1)
    } else {
        (CTRL, 0)
    }
}

#[cfg(test)]
mod telemetry_tests {
    use super::*;
    use crate::telemetry::VideoSample;
    use std::time::Instant;

    #[tokio::test]
    async fn negotiated_host_statistics_cross_the_existing_control_channel() {
        let a = RtcEngine::new(rd_rtc::RtcConfig::local()).await.unwrap();
        let b = RtcEngine::new(rd_rtc::RtcConfig::local()).await.unwrap();
        let offer = a.create_offer().await.unwrap();
        let answer = b.accept_offer(&offer).await.unwrap();
        a.accept_answer(&answer).await.unwrap();
        a.wait_channel_open(CTRL).await.unwrap();
        b.wait_channel_open(CTRL).await.unwrap();

        let sid = Uuid::new_v4();
        let dir = tempfile::tempdir().unwrap();
        let mut host = Office::new(sid, true, dir.path().into(), vec!["view".into()]);
        let mut viewer = Office::new(sid, false, dir.path().into(), vec!["view".into()]);
        let now = Instant::now();
        host.telemetry
            .source(VideoSample::read(&json!({"encode_ms":4.2})).unwrap(), now);
        let payload = host.telemetry.host_frame(sid, now, 1234).to_string();
        assert!(!host.telemetry_enabled());
        assert!(viewer.parse(&payload, CTRL).is_err());
        host.extensions.push("media.telemetry".into());
        viewer.extensions.push("media.telemetry".into());
        assert!(host.telemetry_enabled());
        assert!(host.parse(&payload, CTRL).is_err());
        assert!(viewer.parse(&payload, FILE).is_err());
        assert!(viewer
            .parse(
                &host
                    .telemetry
                    .host_frame(Uuid::new_v4(), now, 1234)
                    .to_string(),
                CTRL
            )
            .is_err());

        a.send_text(CTRL, &payload).await.unwrap();
        let raw = b.recv_text(CTRL, Duration::from_secs(5)).await.unwrap();
        viewer.control(&b, &raw, CTRL).await.unwrap();
        let path = b.path().await.unwrap();
        assert!(matches!(path["kind"].as_str(), Some("lan" | "p2p")));
        let hud = viewer.telemetry.hud(&path, Instant::now());
        assert_eq!(hud["encode_ms"], 4.2);
        assert!(hud["decode_ms"].is_null());
        assert_eq!(hud["network_ms"], path["rtt_ms"]);

        // Short telemetry envelopes do not consume a normal control sequence.
        host.send(
            &a,
            "media.profile.result",
            json!({"preset":"hd","applied":true}),
        )
        .await
        .unwrap();
        let next = b.recv_text(CTRL, Duration::from_secs(5)).await.unwrap();
        assert_eq!(viewer.parse(&next, CTRL).unwrap()["seq"], 1);
        a.close().await.unwrap();
        b.close().await.unwrap();
    }
}

#[cfg(test)]
mod input_degradation_tests {
    use super::*;
    #[test]
    fn startup_restriction_drops_only_input_on_both_roles() {
        let scopes: Vec<_> = [
            "view",
            "audio",
            "input",
            "file.write",
            "clipboard.read",
            "terminal",
            "ports",
        ]
        .map(String::from)
        .into();
        for host in [true, false] {
            let mut office = Office::new(Uuid::new_v4(), host, PathBuf::new(), scopes.clone());
            let flags = office.degrade_input().unwrap();
            assert_eq!(
                flags,
                json!({"input":false,"clipboard":true,"file":true,"reason":HOST_INPUT_PERMISSION})
            );
            assert!(office.injection.is_none() && !office.allowed("input") && office.failed_input);
            assert!(office.blocked_frame(Group::Input, &json!({})));
            assert!(office.effective_scopes().iter().all(|s| s != "input"));
            assert_eq!(office.effective_scopes().len() + 1, scopes.len());
            assert_eq!(
                office.permission_snapshot()["approved_scopes"],
                json!(scopes)
            );
        }
    }
}

#[cfg(test)]
mod selection_tests {
    use super::*;

    #[test]
    fn expired_format_request_releases_switch_and_late_confirmation_cannot_complete_the_next_one() {
        let mut office = Office::new(Uuid::new_v4(), true, PathBuf::new(), vec!["view".into()]);
        let old = Uuid::new_v4();
        let current = Uuid::new_v4();
        office.pending_select = Some(old);
        office.retire_selection();
        assert!(office.can_switch());
        office.pending_select = Some(current);
        office.acknowledge_selection(old).unwrap();
        assert_eq!(office.pending_select, Some(current));
        assert!(office.acknowledge_selection(Uuid::new_v4()).is_err());
        assert_eq!(office.pending_select, Some(current));
        office.acknowledge_selection(current).unwrap();
        assert!(office.can_switch());
    }
}
