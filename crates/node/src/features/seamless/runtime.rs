//! Ordered window-sharing control and bounded JPEG records for one authenticated peer.
use super::native::Worker;
use super::FeatureContext;
use anyhow::{anyhow, bail, ensure, Context, Result};
use rd_seamless::{protocol::FrameHeader, Binding, Command, ControlError};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashMap, HashSet, VecDeque},
    sync::atomic::Ordering,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, oneshot, watch},
    task::JoinSet,
    time::{timeout, Instant},
};

pub(super) fn allowed(grants: &watch::Receiver<Vec<String>>, scope: &str) -> bool {
    let flags = grants.borrow();
    flags.iter().any(|s| s == "seamless") && flags.iter().any(|s| s == scope)
}
pub(super) fn reason(e: &ControlError) -> String {
    match e {
        ControlError::PermissionDenied => {
            "FORBIDDEN: 被控端尚未授权窗口操作，或系统尚未授予屏幕录制与辅助功能权限"
        }
        ControlError::WindowGone | ControlError::StaleLease => "CONFLICT: 窗口已关闭或停止共享",
        ControlError::StaleSelection => "CONFLICT: 请在窗口中重新点选文本框",
        ControlError::StaleFrame | ControlError::OutsideWindow => {
            "CONFLICT: 画面已变化，请在窗口内容区重试"
        }
        ControlError::Unsupported => "CAPABILITY_UNAVAILABLE: 选中的窗口或控件不支持此操作",
        ControlError::Backend { message } if message == "Selected window did not receive focus" => {
            "CAPABILITY_UNAVAILABLE: 目标窗口未获得焦点，请在被控端激活后重试"
        }
        ControlError::Backend { message } if message == "Selected window is not at the click point" => {
            "CONFLICT: 点击位置不属于目标窗口，请确认窗口未被遮挡"
        }
        ControlError::Backend { .. } => "CAPABILITY_UNAVAILABLE: 系统未能访问选中的窗口",
        _ => "INVALID_MESSAGE: 窗口操作无效",
    }
    .into()
}
pub(super) struct Record {
    pub(super) meta: Value,
    pub(super) bytes: Vec<u8>,
}
impl Record {
    fn json(meta: Value) -> Self {
        Self {
            meta,
            bytes: vec![],
        }
    }
    pub(super) fn state(status: Value) -> Self {
        Self::json(json!({"type":"state","status":status}))
    }
}
async fn read_record(input: &mut (impl AsyncRead + Unpin)) -> Result<Record> {
    let m = input.read_u32().await?;
    let p = input.read_u32().await?;
    rd_seamless::surface_io::check_sizes(m, p)?;
    let mut meta = vec![0; m as usize];
    input.read_exact(&mut meta).await?;
    let mut bytes = vec![0; p as usize];
    input.read_exact(&mut bytes).await?;
    Ok(Record {
        meta: serde_json::from_slice(&meta)?,
        bytes,
    })
}
async fn send(out: &mut (impl AsyncWrite + Unpin), meta: &Value, bytes: &[u8]) -> Result<()> {
    let mut packed = Vec::new();
    rd_seamless::surface_io::write_record(&mut packed, meta, bytes)?;
    timeout(Duration::from_secs(8), out.write_all(&packed)).await??;
    Ok(())
}
#[path = "surface_identity.rs"]
mod surface_identity;
use surface_identity::Surface;

fn empty() -> Value {
    json!({"enabled":false,"control":false,"allow_launch":false,"apps":[],"windows":[],"reason":null,"epoch":""})
}
struct OpenWindow {
    binding: Binding,
    selected: Option<Value>,
    frames: u64,
    local: Value,
    initial_origin: Option<(i64, i64)>,
}
struct Pending {
    cmd: Command,
    reply: Option<oneshot::Sender<Result<Value>>>,
    sent: Instant,
}
fn peer_direct_input(status: &Value) -> bool {
    // Older peers only publish control. An explicit false from a newer
    // host must not be overridden by the legacy flag.
    status["direct_input"]
        .as_bool()
        .unwrap_or(status["control"] == true)
}

fn is_explicit_input(cmd: &Command) -> bool {
    use rd_seamless::WindowInput;
    matches!(
        cmd,
        Command::Input {
            event: WindowInput::MouseDown { .. }
                | WindowInput::Scroll { .. }
                | WindowInput::Key { down: true, .. }
                | WindowInput::Text { .. },
            ..
        }
    )
}

struct Viewer {
    peer: uuid::Uuid,
    status: Value,
    native: Option<Surface>,
    open: BTreeMap<String, OpenWindow>,
    calls: HashMap<u64, Pending>,
    // Ordered commands waiting for an in-flight slot. Input is never dropped
    // when the transport is busy; it is replayed in arrival order.
    waiting: VecDeque<Command>,
    // At most one unsent size per live window, independent of pointer traffic.
    resizes: BTreeMap<String, (u64, u32, u32)>,
    // Keystrokes are only valid for the selection generation produced by a
    // confirmed click. A failed click invalidates its own generation instead of
    // falling back to the previously armed field.
    armed: HashMap<(String, u64), u64>,
    rejected: HashSet<(String, u64, u64)>,
    seq: u64,
    dirty: bool,
}
impl Viewer {
    fn new() -> Self {
        Self {
            peer: uuid::Uuid::nil(),
            status: empty(),
            native: None,
            open: BTreeMap::new(),
            calls: HashMap::new(),
            waiting: VecDeque::new(),
            resizes: BTreeMap::new(),
            armed: HashMap::new(),
            rejected: HashSet::new(),
            seq: 0,
            dirty: false,
        }
    }
    fn summary(&self) -> Value {
        let mut result = self.status.clone();
        result["attached"] = self.open.values().map(|w| {
            let mut entry = json!({
                "window_id": w.binding.window_id, "lease": w.binding.lease, "frames": w.frames,
                "width": w.local["header"]["width"], "height": w.local["header"]["height"],
                "native_window_id": w.local["native_window_id"], "native_pid": w.local["native_pid"],
                "viewport": w.local["viewport"]
            });
            entry["background_actions"]=self.status["windows"].as_array().and_then(|rows|rows.iter().find(|r|r["window_id"]==w.binding.window_id)).map(|r|r["background_actions"].clone()).unwrap_or_else(||json!([]));
            for field in ["remote_focused", "local_foreground", "native_app_identity"] {
                if let Some(value) = w.local.get(field) {
                    entry[field] = value.clone();
                }
            }
            entry
        }).collect();
        result
    }
    /// Replay queued input in arrival order as in-flight slots free up.
    async fn flush_waiting(&mut self, out: &mut (impl AsyncWrite + Unpin)) -> Result<()> {
        while self.calls.len() < 24 {
            let Some(cmd) = self.waiting.pop_front() else {
                break;
            };
            self.request(out, cmd, None).await?;
        }
        Ok(())
    }
    fn queue_resize(&mut self, window: String, lease: u64, w: u32, h: u32) {
        if self.open.get(&window).is_some_and(|entry| entry.binding.lease == lease) {
            self.resizes.insert(window, (lease, w, h));
        }
    }
    async fn flush_resizes(&mut self, out: &mut (impl AsyncWrite + Unpin)) -> Result<()> {
        while self.calls.len() < 24 {
            let Some((window_id, (lease, w, h))) = self.resizes.pop_first() else { break };
            self.request(out, Command::Resize { window_id, lease, w, h }, None).await?;
        }
        Ok(())
    }
    fn queue_overflow(&mut self, ctx: &FeatureContext) {
        let reason = json!("输入积压过多，后续输入未发送");
        if self.status["reason"] != reason {
            self.status["reason"] = reason;
            notify(ctx);
        }
    }
    fn arm_selection(&mut self, window: &str, lease: u64, seq: u64) {
        self.armed.insert((window.to_owned(), lease), seq);
        self.rejected.remove(&(window.to_owned(), lease, seq));
    }
    fn reject_selection(&mut self, window: &str, lease: u64, seq: u64) {
        self.rejected.insert((window.to_owned(), lease, seq));
        if self.armed.get(&(window.to_owned(), lease)) == Some(&seq) {
            self.armed.remove(&(window.to_owned(), lease));
        }
    }
    fn reset(&mut self) {
        self.open.clear();
        self.native = None;
        self.waiting.clear();
        self.resizes.clear();
        self.armed.clear();
        self.rejected.clear();
        for (_, c) in self.calls.drain() {
            if let Some(reply) = c.reply {
                let _ = reply.send(Err(anyhow!("CONFLICT: 共享授权已变更")));
            }
        }
    }
    async fn remove(&mut self, id: &str) {
        self.resizes.remove(id);
        // A closed window must not leave queued input that could be delivered
        // after it reopens under a new lease.
        self.waiting.retain(|c| match c {
            Command::Key { window_id, .. } | Command::Input { window_id, .. } => window_id != id,
            Command::Background { frame, .. } => frame.window_id != id,
            _ => true,
        });
        self.armed.retain(|(window, _), _| window != id);
        if let Some(w) = self.open.remove(id) {
            if let Some(n) = self.native.as_mut() {
                let _ = n
                    .call(json!({"op":"detach","binding":w.binding}), &[])
                    .await;
            }
        }
        if self.open.is_empty() {
            self.native = None;
        }
    }
    async fn state(&mut self, value: Value) -> Result<()> {
        let windows = value["windows"]
            .as_array()
            .filter(|w| w.len() <= 128)
            .context("invalid windows")?;
        ensure!(
            value["apps"].as_array().is_some_and(|l| l.len() <= 32),
            "invalid app directory"
        );
        ensure!(
            value["epoch"].as_str().is_some_and(|s| s.len() <= 64),
            "invalid window epoch"
        );
        if self.status["epoch"] != value["epoch"] || value["enabled"] != true {
            self.reset();
        }
        let ids: Vec<_> = self.open.keys().cloned().collect();
        for id in ids {
            if value["bindings"].get(&id).and_then(Value::as_u64)
                != Some(self.open[&id].binding.lease)
            {
                self.remove(&id).await;
            } else if let Some(info) = windows.iter().find(|w| w["window_id"] == id) {
                let previous = self.status["windows"]
                    .as_array()
                    .and_then(|ws| ws.iter().find(|w| w["window_id"] == id));
                let visual_changed = previous.is_none_or(|prev| {
                    prev["title"] != info["title"]
                        || prev["dock_badge"] != info["dock_badge"]
                        || prev["state"] != info["state"]
                        || prev["bounds"]["w"] != info["bounds"]["w"]
                        || prev["bounds"]["h"] != info["bounds"]["h"]
                });
                if visual_changed {
                    if let Some(n) = self.native.as_mut() {
                        let win = self.open.get_mut(&id).expect("attached window");
                        let mut patched = info.clone();
                        if let (Some((ox, oy)), Some(bounds)) =
                            (win.initial_origin, patched["bounds"].as_object_mut())
                        {
                            bounds.insert("x".into(), json!(ox));
                            bounds.insert("y".into(), json!(oy));
                        }
                        // A dead local helper must not abort other app workers.
                        // The next poll detaches only its affected leases.
                        if let Ok(local) = n
                            .call(
                                json!({"op":"update","window":patched,"binding":win.binding}),
                                &[],
                            )
                            .await
                        {
                            win.local = local;
                        }
                    }
                }
            } else {
                self.remove(&id).await;
            }
        }
        self.status = value;
        self.dirty = true;
        Ok(())
    }
    async fn accept(&mut self, cmd: &Command, result: Value) -> Result<Value> {
        match cmd {
            Command::Attach { window_id } => {
                let binding: Binding = serde_json::from_value(result["binding"].clone())?;
                ensure!(
                    binding.window_id == *window_id && binding.lease > 0,
                    "invalid window lease"
                );
                if !self.open.contains_key(window_id) {
                    ensure!(self.open.len() < 4, "too many windows");
                    if self.native.is_none() {
                        self.native = Some(Surface::new(self.peer));
                    }
                    let local = self
                        .native
                        .as_mut()
                        .unwrap()
                        .call(
                            json!({"op":"attach","window":result["window"],"binding":binding}),
                            &[],
                        )
                        .await?;
                    let initial_origin = result["window"]["bounds"]["x"]
                        .as_i64()
                        .zip(result["window"]["bounds"]["y"].as_i64());
                    self.open.insert(
                        window_id.clone(),
                        OpenWindow {
                            binding,
                            selected: None,
                            frames: 0,
                            local,
                            initial_origin,
                        },
                    );
                    self.dirty = true;
                }
            }
            Command::Detach(b) | Command::Close(b) => {
                if self
                    .open
                    .get(&b.window_id)
                    .is_some_and(|w| w.binding.lease == b.lease)
                {
                    self.remove(&b.window_id).await;
                    self.dirty = true;
                }
            }
            _ => {}
        }
        Ok(result)
    }
    async fn frame(&mut self, r: Record) -> Result<()> {
        if r.meta["epoch"] != self.status["epoch"] {
            return Ok(());
        }
        let header: FrameHeader = serde_json::from_value(r.meta["header"].clone())?;
        let Some(win) = self.open.get_mut(&header.window_id) else {
            return Ok(());
        };
        if header.lease != win.binding.lease {
            return Ok(());
        }
        let native = self
            .native
            .as_mut()
            .context("window renderer unavailable")?;
        match native
            .call(
                json!({"op":"frame","binding":win.binding,"header":header}),
                &r.bytes,
            )
            .await
        {
            Ok(local) => win.local = local,
            Err(_) => return Ok(()), // local worker reports affected leases on poll
        }
        win.frames += 1;
        if win.frames == 1 {
            self.dirty = true;
        }
        Ok(())
    }
    async fn request(
        &mut self,
        out: &mut (impl AsyncWrite + Unpin),
        cmd: Command,
        reply: Option<oneshot::Sender<Result<Value>>>,
    ) -> Result<()> {
        // One detach per attached surface must still pass a full input queue.
        let limit = if matches!(cmd, Command::Detach(_)) {
            28
        } else {
            24
        };
        ensure!(self.calls.len() < limit, "CONFLICT: 窗口操作繁忙");
        self.seq = self
            .seq
            .checked_add(1)
            .context("request serial exhausted")?;
        send(
            out,
            &json!({"type":"request","epoch":self.status["epoch"],"serial":self.seq,"command":cmd}),
            &[],
        )
        .await?;
        self.calls.insert(
            self.seq,
            Pending {
                cmd,
                reply,
                sent: Instant::now(),
            },
        );
        Ok(())
    }
    fn can_act(&self, id: &str, op: &str) -> bool {
        self.status["background_actions"]["supported"] == true
            && self.status["background_actions"]["accessibility"] == true
            && self.status["windows"]
                .as_array()
                .into_iter()
                .flatten()
                .any(|w| {
                    w["window_id"] == id
                        && w["background_actions"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .any(|a| a == op)
                })
    }
    fn background(
        &mut self,
        id: &str,
        lease: u64,
        op: &str,
        point: Option<Value>,
        text: &Value,
        seq: u64,
    ) -> Result<Command> {
        ensure!(
            self.can_act(id, op),
            "FORBIDDEN: 此窗口尚未允许后台控件操作"
        );
        let window = self
            .open
            .get_mut(id)
            .filter(|w| w.binding.lease == lease)
            .context("CONFLICT: 窗口已关闭或重新打开")?;
        let mut selection = point
            .or_else(|| window.selected.clone())
            .context("INVALID_MESSAGE: 请先在窗口中点击目标控件")?;
        ensure!(
            selection["frame"]["window_id"] == id
                && selection["frame"]["lease"] == lease
                && selection["frame"] == window.local["header"]
                && selection["viewport"] == window.local["viewport"],
            "CONFLICT: 窗口画面已变化，请重新点选控件"
        );
        let action = if op == "scroll" {
            let delta = selection
                .as_object_mut()
                .and_then(|point| point.remove("scroll"))
                .context("INVALID_MESSAGE: 缺少滚动距离")?;
            let [dx, dy]: [f64; 2] = serde_json::from_value(delta)?;
            json!({"kind":"scroll", "dx":dx.clamp(-12.,12.), "dy":dy.clamp(-12.,12.)})
        } else if op == "set_text" {
            let value = text
                .as_str()
                .filter(|s| s.len() <= 4096 && !s.contains('\0'))
                .context("INVALID_MESSAGE: 文本不能超过 4096 字节")?;
            json!({"kind":"set_text","text":value})
        } else {
            json!({"kind":"press"})
        };
        if op == "press" {
            window.selected = Some(selection.clone());
        }
        selection["action"] = action;
        selection["seq"] = json!(seq);
        parse_command("seamless.window.background", &selection)
    }
    async fn action_rpc(&mut self, method: &str, p: &Value) -> Result<Command> {
        let id = p["window_id"].as_str().context("window id")?;
        let lease = p["lease"].as_u64().context("lease")?;
        let point = if p.get("x").is_some() || p.get("y").is_some() {
            let surface = self.local_result("map", p).await?;
            Some(
                json!({"frame":surface["header"],"viewport":surface["viewport"],"x":p["x"].as_f64().context("x")?,"y":p["y"].as_f64().context("y")?}),
            )
        } else {
            None
        };
        self.background(
            id,
            lease,
            method.rsplit('.').next().unwrap_or(""),
            point,
            &p["text"],
            0, // management-menu actions do not arm keyboard selections
        )
    }
    async fn local_result(&mut self, method: &str, p: &Value) -> Result<Value> {
        let id = p["window_id"].as_str().context("window id")?;
        let win = self.open.get(id).context("CONFLICT: 窗口未打开")?;
        ensure!(
            p["lease"].as_u64() == Some(win.binding.lease),
            "CONFLICT: 窗口已重新打开"
        );
        self.native
            .as_mut()
            .context("surface unavailable")?
            .call(json!({"op":method,"binding":win.binding}), &[])
            .await
    }
}
fn parse_command(method: &str, p: &Value) -> Result<Command> {
    let mut params = p.clone();
    if let Some(obj) = params.as_object_mut() {
        obj.remove("sid");
        obj.remove("generation");
    }
    Ok(serde_json::from_value(
        json!({"method":method,"params":params}),
    )?)
}
fn notify(ctx: &FeatureContext) {
    crate::event("seamless.changed", json!({"sid":ctx.sid,"generation":1}));
}
#[cfg(any(target_os = "macos", windows))]
pub(super) async fn run(mut ctx: FeatureContext) -> Result<()> {
    let pipe = ctx.byte_stream(ctx.label).await?;
    let (mut read, mut out) = tokio::io::split(pipe);
    let (tx, mut incoming) = mpsc::channel(2);
    let mut readers = JoinSet::new();
    readers.spawn(async move {
        while let Ok(record) = read_record(&mut read).await {
            if tx.send(record).await.is_err() {
                break;
            }
        }
    });
    let view_scope = if ctx.account_capability {
        "seamless"
    } else {
        "view"
    };
    let host = ctx
        .host
        .then(|| {
            Worker::new(
                ctx.grants.clone(),
                ctx.input_epoch.clone(),
                view_scope,
                ctx.background.clone(),
                ctx.capture_owner.clone(),
            )
        })
        .transpose()?;
    let mut viewer = Viewer::new();
    viewer.peer = ctx.peer;
    let mut local = empty();
    if let (Some(worker), Some(store)) = (&host, &ctx.resources) {
        let resources = store.read()?;
        let apps = resources.apps;
        #[cfg(target_os = "macos")]
        worker.configure_badges(resources.badge_apps).await?;
        if apps.as_ref().is_none_or(|list| !list.is_empty()) {
            let restore = async {
                let Some(apps) = apps else {
                    return worker.ordinary().await;
                };
                let inventory = worker.local(None).await?;
                let ids: Vec<_> = inventory["apps"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter(|a| {
                        a["identifier"]
                            .as_str()
                            .is_some_and(|id| apps.iter().any(|v| v == id))
                    })
                    .map(|a| a["id"].clone())
                    .collect();
                let want_control = allowed(&ctx.grants, "input")
                    && inventory["input_permission"] == true;
                worker
                    .share(
                        json!({"window_ids":[],"app_ids":ids,"control":want_control,"allow_launch":false}),
                    )
                    .await
            }
            .await;
            match restore {
                Ok(state) => local = state,
                Err(error) => {
                    local["reason"] = json!(error.to_string());
                }
            }
            send(&mut out, &Record::state(local.clone()).meta, &[]).await?;
        }
    }
    let mut last_call = 0u64;
    let mut wait_frame = false;
    let mut last_input = ctx.input_epoch.load(Ordering::Acquire);
    let mut timer = tokio::time::interval(Duration::from_millis(110));
    timer.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        let attached =
            !viewer.open.is_empty() || local["bindings"].as_object().is_some_and(|b| !b.is_empty());
        let period = Duration::from_millis(if attached { 16 } else { 110 });
        if timer.period() != period {
            timer = tokio::time::interval(period);
            timer.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        }
        tokio::select! {
            biased;
            changed=ctx.grants.changed()=>{
                if changed.is_err(){return Ok(());}
                let input=ctx.input_epoch.load(Ordering::Acquire);
                if let Some(h)=&host{
                    if !allowed(&ctx.grants,view_scope) || (last_input!=input && (local["control"]==true||local["allow_launch"]==true)) {
                        local=h.clear().await?;wait_frame=false;send(&mut out,&Record::state(local.clone()).meta,&[]).await?;notify(&ctx);
                    }
                } else if !allowed(&ctx.grants,view_scope){viewer.reset();viewer.status=empty();notify(&ctx);}
                last_input=input;
            }
            cmd=ctx.commands.recv()=>{
                let Some(cmd)=cmd else{return Ok(())};let p=&cmd.params;
                let result=match (cmd.method.as_str(),host.as_ref()){
                    ("seamless.status",Some(h))=>h.state().await,
                    ("seamless.status",None)=>Ok(viewer.summary()),
                    ("seamless.local.list",Some(h)) if allowed(&ctx.grants,view_scope)=>{
                        let pid=p.get("owner_pid").and_then(Value::as_u64).and_then(|n|n.try_into().ok());h.local(pid).await
                    }
                    ("seamless.share",Some(h))=>{
                        let remembered = if p["remember"]==true {
                            let Some(store) = ctx.resources.as_ref() else {
                                let _=cmd.reply.send(Err(anyhow!("FORBIDDEN: saving a window grant requires an account tool session")));continue;
                            };
                            let inventory=h.local(None).await?;
                            let selected=p["app_ids"].as_array().cloned().unwrap_or_default();
                            let names=inventory["apps"].as_array().into_iter().flatten().filter(|a|selected.contains(&a["id"])).filter_map(|a|a["identifier"].as_str().map(str::to_owned)).collect::<Vec<_>>();
                            Some((store,names))
                        } else {None};
                        match h.share(p.clone()).await{
                            Ok(state)=>{if let Some((store,names))=remembered {store.edit(|r|{r.apps=Some(names);Ok(())})?;}local=state;wait_frame=false;send(&mut out,&Record::state(local.clone()).meta,&[]).await?;notify(&ctx);Ok(local.clone())}
                            Err(e)=>{
                                local=h.clear().await?;wait_frame=false;
                                send(&mut out,&Record::state(local.clone()).meta,&[]).await?;notify(&ctx);
                                Err(e)
                            }
                        }
                    }
                    ("seamless.window.inspect",None) if allowed(&ctx.grants,view_scope)=>viewer.local_result("inspect",p).await,
                    (method,None) if allowed(&ctx.grants,view_scope) && viewer.status["enabled"]==true=>{
                        let cmd_type=if matches!(method,"seamless.window.press"|"seamless.window.set_text"){
                            viewer.action_rpc(method,p).await
                        }else if method=="seamless.window.background"{
                            Err(anyhow!("INVALID_MESSAGE: 请使用选中窗口的控件操作"))
                        }else if method=="seamless.window.map_input"{
                            match viewer.local_result("map",p).await{
                                Ok(surface)=>parse_command(method,&json!({"frame":surface["header"],"viewport":surface["viewport"],"x":p["x"],"y":p["y"]})),
                                Err(e)=>Err(e),
                            }
                        }else{parse_command(method,p)};
                        match cmd_type{
                            Ok(c) if viewer.calls.len()<24=>{viewer.request(&mut out,c,Some(cmd.reply)).await?;continue;}
                            Ok(_)=>Err(anyhow!("CONFLICT: 窗口操作繁忙")),
                            Err(e)=>Err(e)
                        }
                    }
                    _=>Err(anyhow!("FORBIDDEN: 请在已授权的会话中共享窗口"))
                };
                let _=cmd.reply.send(result);
            }
            record=incoming.recv()=>{
                let Some(record)=record else{return Ok(())};
                let meta=&record.meta;
                match (meta["type"].as_str(),host.as_ref()){
                    (Some("ack"),Some(_))=>{if meta["epoch"]==local["epoch"]{wait_frame=false;}}
                    (Some("request"),Some(h))=>{
                        let serial=meta["serial"].as_u64().filter(|n|*n>last_call).context("stale window operation")?;last_call=serial;
                        let epoch=meta["epoch"].as_str().context("window epoch")?.to_string();
                        let c:Command=serde_json::from_value(meta["command"].clone())?;
                        let refresh_state=matches!(&c,Command::List{}|Command::Launch{..}|Command::Attach{..}|Command::Detach(_)|Command::Close(_));
                        let response=match h.request(epoch.clone(),c).await{
                            Ok(v)=>json!({"type":"reply","serial":serial,"epoch":epoch,"result":v}),
                            Err(e)=>json!({"type":"reply","serial":serial,"epoch":epoch,"error":e.to_string()})
                        };
                        send(&mut out,&response,&[]).await?;
                        // A list/attach can observe changes before the next native polling tick.
                        // Publish that snapshot even when the selected window has just disappeared.
                        if refresh_state {
                            let state=h.state().await?;
                            if state!=local {
                                local=state;
                                send(&mut out,&Record::state(local.clone()).meta,&[]).await?;
                                notify(&ctx);
                            }
                        }
                    }
                    (Some("state"),None) if allowed(&ctx.grants,view_scope)=>{viewer.state(meta["status"].clone()).await?;}
                    (Some("state"),None)=>{viewer.reset();viewer.status=empty();notify(&ctx);}
                    (Some("frame"),None)=>{
                        let epoch=meta["epoch"].clone();
                        if allowed(&ctx.grants,view_scope){viewer.frame(record).await?;}
                        send(&mut out,&json!({"type":"ack","epoch":epoch}),&[]).await?;
                    }
                    (Some("reply"),None)=>{
                        let serial=meta["serial"].as_u64().context("window serial")?;
                        if let Some(p)=viewer.calls.remove(&serial){
                            let result=if meta["epoch"]!=viewer.status["epoch"] || !allowed(&ctx.grants,view_scope){Err(anyhow!("FORBIDDEN: 窗口授权失效"))}
                            else if let Some(error)=meta["error"].as_str(){Err(anyhow!(error.to_string()))}
                            else{viewer.accept(&p.cmd,meta["result"].clone()).await};
                            if result.is_err() && matches!(p.cmd,Command::Attach{..}) && meta["epoch"]==viewer.status["epoch"] {
                                if let Ok(binding)=serde_json::from_value::<Binding>(meta["result"]["binding"].clone()) {
                                    viewer.request(&mut out,Command::Detach(binding),None).await?;
                                }
                            }
                            if let Some(reply) = p.reply {
                                let _ = reply.send(result);
                            } else if let Err(err) = result {
                                let text = err.to_string();
                                if is_explicit_input(&p.cmd) || !matches!(p.cmd, Command::Input { .. } | Command::Focus(_)) || text.starts_with("FORBIDDEN:") {
                                    viewer.status["reason"] = json!(if text.starts_with("FORBIDDEN:") {
                                        text.trim_start_matches("FORBIDDEN:").trim().to_owned()
                                    } else {
                                        text.strip_prefix("CAPABILITY_UNAVAILABLE: ")
                                            .or_else(|| text.strip_prefix("CONFLICT: "))
                                            .unwrap_or("被控端未能执行窗口操作").to_owned()
                                    });
                                    viewer.dirty = true;
                                }
                            } else if is_explicit_input(&p.cmd) && !viewer.status["reason"].is_null() {
                                viewer.status["reason"] = Value::Null;
                                viewer.dirty = true;
                            }
                        }
                    }
                    _=>bail!("unexpected window packet")
                }
                if viewer.dirty{viewer.dirty=false;notify(&ctx);}
            }
            _=timer.tick()=>{
                if let Some(h)=&host{
                    if local["enabled"]==true && !wait_frame && allowed(&ctx.grants,view_scope){
                        match h.tick().await{
                            Ok(Some(r))=>{if r.meta["type"]=="frame"{wait_frame=true;}else{local=r.meta["status"].clone();notify(&ctx);}send(&mut out,&r.meta,&r.bytes).await?;}
                            Ok(None)=>{}
                            Err(_)=>{local=h.clear().await?;local["reason"]=json!("无法捕获窗口，请检查屏幕录制权限并重新共享");send(&mut out,&Record::state(local.clone()).meta,&[]).await?;notify(&ctx);}
                        }
                    }
                }else{
                    viewer.calls.retain(|_,c|c.sent.elapsed()<Duration::from_secs(12));
                    if let Some(n)=viewer.native.as_mut(){
                        let updates=n.call(json!({"op":"poll"}),&[]).await?;
                        let failed:Vec<Binding>=serde_json::from_value(updates["native_failed"].clone())?;
                        for binding in failed {
                            if viewer.open.get(&binding.window_id).is_some_and(|w| w.binding == binding) {
                                viewer.remove(&binding.window_id).await;
                                viewer.status["reason"] = json!("本机应用窗口组件已退出，可重新打开该窗口");
                                viewer.dirty = true;
                                viewer.request(&mut out,Command::Detach(binding),None).await?;
                            }
                        }
                        let intents:Vec<Command>=serde_json::from_value(updates["intents"].clone())?;
                        // Clicks and keystrokes share one arrival-ordered stream.
                        // A keystroke is only replayed for the selection generation
                        // confirmed by its own click; a failed click invalidates
                        // that generation instead of falling back to an older field.
                        for item in updates["content_events"].as_array().into_iter().flatten(){
                            if item["kind"]=="overflow" {
                                let reason=json!("输入队列已满，部分输入未发送");
                                if viewer.status["reason"]!=reason {
                                    viewer.status["reason"]=reason; notify(&ctx);
                                }
                                continue;
                            }
                            if !allowed(&ctx.grants,view_scope) {continue;}
                            if item["kind"] == "input" {
                                let Some(id) = item["window_id"].as_str() else { continue };
                                let Some(lease) = item["lease"].as_u64() else { continue };
                                if !peer_direct_input(&viewer.status) || !allowed(&ctx.grants, "input") {
                                    let kind = item["event"]["kind"].as_str().unwrap_or("");
                                    if matches!(kind, "mouse_down" | "scroll" | "key" | "text") {
                                        let reason = json!(if viewer.status["input_permission"] == false {
                                            "当前无法直接操作，请在被控端检查辅助功能及输入权限"
                                        } else {
                                            "当前为仅观看模式，被控端未开启窗口控制"
                                        });
                                        if viewer.status["reason"] != reason {
                                            viewer.status["reason"] = reason;
                                            notify(&ctx);
                                        }
                                    }
                                    continue;
                                }
                                let Ok(event) = serde_json::from_value::<rd_seamless::WindowInput>(item["event"].clone()) else { continue };
                                let cmd = Command::Input {
                                    window_id: id.to_owned(),
                                    lease,
                                    event,
                                };
                                let coalesced = if let Some(back) = viewer.waiting.back_mut() {
                                    let same_motion = match (&cmd, &*back) {
                                        (
                                            Command::Input {
                                                window_id: w1,
                                                lease: l1,
                                                event: rd_seamless::WindowInput::MouseMove { .. },
                                            },
                                            Command::Input {
                                                window_id: w2,
                                                lease: l2,
                                                event: rd_seamless::WindowInput::MouseMove { .. },
                                            },
                                        ) => w1 == w2 && l1 == l2,
                                        (
                                            Command::Input {
                                                window_id: w1,
                                                lease: l1,
                                                event: rd_seamless::WindowInput::MouseDrag { button: b1, .. },
                                            },
                                            Command::Input {
                                                window_id: w2,
                                                lease: l2,
                                                event: rd_seamless::WindowInput::MouseDrag { button: b2, .. },
                                            },
                                        ) => w1 == w2 && l1 == l2 && b1 == b2,
                                        _ => false,
                                    };
                                    if same_motion {
                                        *back = cmd.clone();
                                        true
                                    } else {
                                        false
                                    }
                                } else {
                                    false
                                };
                                if !coalesced {
                                    if viewer.waiting.len() < 256 {
                                        viewer.waiting.push_back(cmd);
                                    } else {
                                        viewer.queue_overflow(&ctx);
                                    }
                                }
                                continue;
                            }
                            if item.get("frame").is_some() {
                                let Some(id)=item["frame"]["window_id"].as_str() else{continue};
                                let Some(lease)=item["frame"]["lease"].as_u64() else{continue};
                                let seq=item["seq"].as_u64().unwrap_or(0);
                                let op=if item.get("scroll").is_some() {"scroll"} else {"press"};
                                match viewer.background(id,lease,op,Some(item.clone()),&Value::Null,seq) {
                                    Ok(c)=>{
                                        if op=="press" { viewer.arm_selection(id,lease,seq); }
                                        if viewer.waiting.len()<256 { viewer.waiting.push_back(c); }
                                        else { viewer.queue_overflow(&ctx); }
                                    }
                                    Err(e)=>{
                                        viewer.reject_selection(id,lease,seq);
                                        let reason=json!(e.to_string());
                                        if viewer.status["reason"]!=reason {
                                            viewer.status["reason"]=reason; notify(&ctx);
                                        }
                                    }
                                }
                                continue;
                            }
                            let Some(id)=item["window_id"].as_str() else{continue};
                            let Some(lease)=item["lease"].as_u64() else{continue};
                            let seq=item["seq"].as_u64().unwrap_or(0);
                            if viewer.rejected.contains(&(id.to_owned(),lease,seq)) {continue;}
                            let op=item["action"]["kind"].as_str().unwrap_or("type");
                            if !viewer.can_act(id,op) {continue;}
                            let Ok(action)=serde_json::from_value::<rd_seamless::KeyAction>(item["action"].clone()) else{continue};
                            let Ok(cmd)=parse_command("seamless.window.key",
                                &json!({"window_id":id,"lease":lease,"seq":seq,"action":action})) else{continue};
                            // Enqueue in user order: click A, key, click B, key.
                            // The host revalidates the generation on every key, so a
                            // late reply never reorders or drops an earlier keystroke.
                            if viewer.waiting.len()<256 { viewer.waiting.push_back(cmd); }
                            else { viewer.queue_overflow(&ctx); }
                        }
                        // Close/detach wins over queued input: replay only after
                        // lifecycle commands are submitted.
                        for intent in intents{
                            let command=match intent{
                                Command::Close(b)=>{
                                    viewer.resizes.remove(&b.window_id);
                                    Command::Detach(b)
                                },
                                // Let users place local seamless windows freely on their
                                // own desktop without fighting remote display coordinates.
                                Command::Move { .. } => continue,
                                c if viewer.status["control"]==true && allowed(&ctx.grants,"input")=>c,
                                _=>continue
                            };
                            match command {
                                Command::Resize { window_id, lease, w, h } => {
                                    viewer.queue_resize(window_id, lease, w, h);
                                }
                                c if matches!(c, Command::Detach(_)) || viewer.calls.len()<24 => {
                                    viewer.request(&mut out, c, None).await?;
                                }
                                _ => {}
                            }
                        }
                        if viewer.status["control"] == true && allowed(&ctx.grants, "input") {
                            viewer.flush_resizes(&mut out).await?;
                        } else {
                            viewer.resizes.clear();
                        }
                        viewer.flush_waiting(&mut out).await?;
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        cell::RefCell,
        io::Cursor,
        pin::Pin,
        rc::Rc,
        task::{Context, Poll},
    };

    #[test]
    fn fusion_backend_feedback_is_specific_without_exporting_raw_errors() {
        let report = |message: &str| reason(&ControlError::Backend { message: message.into() });
        assert_eq!(
            report("Selected window did not receive focus"),
            "CAPABILITY_UNAVAILABLE: 目标窗口未获得焦点，请在被控端激活后重试",
        );
        assert_eq!(
            report("Selected window is not at the click point"),
            "CONFLICT: 点击位置不属于目标窗口，请确认窗口未被遮挡",
        );
        assert_eq!(
            report("private window title or path"),
            "CAPABILITY_UNAVAILABLE: 系统未能访问选中的窗口",
        );
    }

    #[test]
    fn post_event_denial_wins_over_legacy_control_for_direct_input() {
        assert!(!peer_direct_input(
            &json!({"control": true, "direct_input": false})
        ));
        assert!(peer_direct_input(&json!({"control": true})));
        assert!(peer_direct_input(
            &json!({"control": true, "direct_input": true})
        ));
        assert!(!peer_direct_input(&json!({"control": false})));
    }

    #[test]
    fn pointer_motion_cannot_clear_a_failed_click_or_key() {
        use rd_seamless::WindowInput;
        let command = |event| Command::Input {
            window_id: "w".into(),
            lease: 1,
            event,
        };
        assert!(!is_explicit_input(&command(WindowInput::MouseMove {
            nx: 0.5,
            ny: 0.5
        })));
        assert!(!is_explicit_input(&command(WindowInput::Key {
            hid: 4,
            down: false,
            modifiers: 0
        })));
        assert!(is_explicit_input(&command(WindowInput::Key {
            hid: 4,
            down: true,
            modifiers: 0
        })));
        assert!(is_explicit_input(&command(WindowInput::Text {
            text: "测试".into()
        })));
    }

    // Records are actually framed and decoded, not written to a sink, so the
    // test observes the exact command order a peer would receive.
    #[derive(Clone, Default)]
    struct RecordingSink(Rc<RefCell<Vec<u8>>>);
    impl tokio::io::AsyncWrite for RecordingSink {
        fn poll_write(
            self: Pin<&mut Self>,
            _: &mut Context<'_>,
            buf: &[u8],
        ) -> Poll<std::io::Result<usize>> {
            self.0.borrow_mut().extend_from_slice(buf);
            Poll::Ready(Ok(buf.len()))
        }
        fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }
        fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }
    fn decoded_methods(sink: &RecordingSink) -> Vec<String> {
        use rd_seamless::surface_io::read_record;
        let bytes = sink.0.borrow();
        let mut cursor = Cursor::new(&*bytes);
        let mut out = Vec::new();
        while let Ok((meta, _)) = read_record(&mut cursor) {
            if let Some(m) = meta["command"]["method"].as_str() {
                out.push(m.to_owned());
            }
        }
        out
    }
    fn key_cmd(window: &str, seq: u64) -> Command {
        Command::Key {
            window_id: window.into(),
            lease: 1,
            seq,
            action: rd_seamless::KeyAction::Type {
                text: format!("{window}{seq}"),
            },
        }
    }

    #[tokio::test]
    async fn queued_input_never_drops_and_replays_in_order() {
        let mut viewer = Viewer::new();
        let out = RecordingSink::default();
        for i in 0..30 {
            viewer.waiting.push_back(key_cmd(&i.to_string(), i));
        }
        viewer.flush_waiting(&mut out.clone()).await.unwrap();
        assert_eq!(viewer.calls.len(), 24);
        assert_eq!(viewer.waiting.len(), 6, "a busy link must queue, not drop");
        let serials: Vec<u64> = viewer.calls.keys().copied().collect();
        for serial in serials.into_iter().take(6) {
            viewer.calls.remove(&serial);
        }
        viewer.flush_waiting(&mut out.clone()).await.unwrap();
        assert!(viewer.waiting.is_empty(), "all 30 events were replayed");
        assert_eq!(viewer.calls.len(), 24, "queue refilled as slots freed");
        let methods = decoded_methods(&out);
        assert_eq!(methods.len(), 30);
        assert!(methods.iter().all(|m| m == "seamless.window.key"));

        // Overload spans two windows and several rounds without reordering.
        let mut viewer = Viewer::new();
        let out = RecordingSink::default();
        for seq in 0..20 {
            viewer.waiting.push_back(key_cmd("A", seq));
            viewer.waiting.push_back(key_cmd("B", seq));
        }
        for _ in 0..3 {
            viewer.flush_waiting(&mut out.clone()).await.unwrap();
            let serials: Vec<u64> = viewer.calls.keys().copied().collect();
            for serial in serials.into_iter().take(8) {
                viewer.calls.remove(&serial);
            }
        }
        viewer.flush_waiting(&mut out.clone()).await.unwrap();
        let bytes = out.0.borrow();
        let mut cursor = Cursor::new(&*bytes);
        let mut texts = Vec::new();
        while let Ok((meta, _)) = rd_seamless::surface_io::read_record(&mut cursor) {
            if let Some(t) = meta["command"]["params"]["action"]["text"].as_str() {
                texts.push(t.to_owned());
            }
        }
        drop(bytes);
        assert_eq!(texts.len(), 40);
        let expected: Vec<String> = (0..20)
            .flat_map(|i| vec![format!("A{i}"), format!("B{i}")])
            .collect();
        assert_eq!(
            texts, expected,
            "cross-window order preserved across rounds"
        );
    }

    #[tokio::test]
    async fn click_a_type_click_b_type_preserves_both_fields() {
        let mut viewer = Viewer::new();
        let out = RecordingSink::default();
        // Commands built with the same parser the runtime uses, enqueued in the
        // user's event order: click A, type 甲, click B, type 乙. A delayed host
        // reply must not reorder or drop either keystroke.
        let frame = |window: &str| FrameHeader {
            window_id: window.into(),
            lease: 1,
            geometry: 1,
            width: 100,
            height: 100,
        };
        let click = |window: &str, seq: u64| {
            parse_command(
                "seamless.window.background",
                &json!({
                    "frame": frame(window),
                    "viewport": {"x":0,"y":0,"w":100,"h":100},
                    "x":10,"y":10,"seq":seq,"action":{"kind":"press"}
                }),
            )
            .unwrap()
        };
        let key = |window: &str, seq: u64, text: &str| {
            parse_command(
                "seamless.window.key",
                &json!({
                    "window_id":window,"lease":1,"seq":seq,
                    "action":{"kind":"type","text":text}
                }),
            )
            .unwrap()
        };
        viewer.waiting.push_back(click("A", 1));
        viewer.waiting.push_back(key("A", 1, "甲"));
        viewer.waiting.push_back(click("B", 2));
        viewer.waiting.push_back(key("B", 2, "乙"));
        viewer.flush_waiting(&mut out.clone()).await.unwrap();

        let bytes = out.0.borrow();
        let mut cursor = Cursor::new(&*bytes);
        let mut rows = Vec::new();
        while let Ok((meta, _)) = rd_seamless::surface_io::read_record(&mut cursor) {
            rows.push((
                meta["command"]["method"].as_str().unwrap_or("").to_owned(),
                meta["command"]["params"]["seq"].as_u64().unwrap_or(0),
                meta["command"]["params"]["action"]["text"]
                    .as_str()
                    .unwrap_or("")
                    .to_owned(),
            ));
        }
        drop(bytes);
        assert_eq!(rows.len(), 4);
        assert_eq!(rows[0].0, "seamless.window.background");
        assert_eq!(rows[1].0, "seamless.window.key");
        assert_eq!(rows[2].0, "seamless.window.background");
        assert_eq!(rows[3].0, "seamless.window.key");
        assert_eq!((rows[1].1, rows[1].2.as_str()), (1, "甲"));
        assert_eq!((rows[3].1, rows[3].2.as_str()), (2, "乙"));
    }

    #[tokio::test]
    async fn close_discards_pending_input_for_that_binding() {
        let mut viewer = Viewer::new();
        let out = RecordingSink::default();
        viewer.waiting.push_back(key_cmd("A", 1));
        viewer.waiting.push_back(key_cmd("B", 1));
        viewer.armed.insert(("A".into(), 1), 7);
        viewer.armed.insert(("B".into(), 1), 9);
        viewer.remove("A").await;
        assert_eq!(
            viewer.waiting.len(),
            1,
            "closed window's queued keys are dropped"
        );
        assert!(!viewer.armed.contains_key(&("A".into(), 1)));
        assert!(viewer.armed.contains_key(&("B".into(), 1)));
        viewer.flush_waiting(&mut out.clone()).await.unwrap();
        let bytes = out.0.borrow();
        let mut cursor = Cursor::new(&*bytes);
        let mut texts = Vec::new();
        while let Ok((meta, _)) = rd_seamless::surface_io::read_record(&mut cursor) {
            if let Some(t) = meta["command"]["params"]["action"]["text"].as_str() {
                texts.push(t.to_owned());
            }
        }
        drop(bytes);
        assert_eq!(
            texts,
            vec!["B1"],
            "only the surviving window receives input"
        );
    }

    #[tokio::test]
    async fn detach_can_follow_a_full_input_queue() {
        let mut viewer = Viewer::new();
        let mut out = tokio::io::sink();
        for _ in 0..24 {
            viewer
                .request(&mut out, Command::List {}, None)
                .await
                .unwrap();
        }
        assert!(viewer
            .request(&mut out, Command::List {}, None)
            .await
            .is_err());
        for i in 0..4 {
            let binding = Binding {
                window_id: i.to_string(),
                lease: 1,
            };
            viewer
                .request(&mut out, Command::Detach(binding), None)
                .await
                .unwrap();
        }
    }

    #[tokio::test]
    async fn final_edge_resize_waits_for_capacity_and_stale_lease_cannot_replace_it() {
        let mut viewer = Viewer::new();
        let out = RecordingSink::default();
        let id = "A";
        viewer.open.insert(
            id.into(),
            OpenWindow {
                binding: Binding { window_id: id.into(), lease: 2 },
                selected: None, frames: 1, local: Value::Null, initial_origin: None,
            },
        );
        for i in 0..24 {
            viewer.request(&mut out.clone(), key_cmd("B", i), None).await.unwrap();
        }
        viewer.queue_resize(id.into(), 2, 450, 300);
        viewer.queue_resize(id.into(), 2, 490, 340);
        viewer.queue_resize(id.into(), 1, 999, 999);
        viewer.flush_resizes(&mut out.clone()).await.unwrap();
        assert_eq!(viewer.resizes.get(id), Some(&(2, 490, 340)));
        assert_eq!(decoded_methods(&out).len(), 24);

        viewer.calls.remove(&1);
        viewer.flush_resizes(&mut out.clone()).await.unwrap();
        assert!(viewer.resizes.is_empty());
        let bytes = out.0.borrow();
        let mut cursor = Cursor::new(&*bytes);
        for _ in 0..24 {
            rd_seamless::surface_io::read_record(&mut cursor).unwrap();
        }
        let (meta, _) = rd_seamless::surface_io::read_record(&mut cursor).unwrap();
        assert_eq!(meta["command"], json!({"method":"seamless.window.resize",
            "params":{"window_id":"A","lease":2,"w":490,"h":340}}));
        drop(bytes);
        viewer.queue_resize(id.into(), 2, 510, 350);
        viewer.remove(id).await;
        assert!(viewer.resizes.is_empty());
    }

    #[test]
    fn native_scroll_uses_current_frame_and_advertised_action() {
        let mut viewer = Viewer::new();
        let frame = json!({"window_id":"sample", "lease":2, "width":320,"height":180,"geometry":1});
        let viewport = json!({"x":0,"y":0,"w":320,"h":180});
        viewer.open.insert(
            "sample".into(),
            OpenWindow {
                binding: Binding {
                    window_id: "sample".into(),
                    lease: 2,
                },
                selected: None,
                frames: 1,
                local: json!({"header":frame,"viewport":viewport}),
                initial_origin: None,
            },
        );
        let point = json!({"frame":frame,"viewport":viewport,"x":30,"y":40,"scroll":[0.5,-3]});
        assert!(viewer
            .background("sample", 2, "scroll", Some(point.clone()), &Value::Null, 0)
            .is_err());
        viewer.status = json!({"background_actions":{"supported":true,"accessibility":true},
            "windows":[{"window_id":"sample","background_actions":["scroll"]}]});
        let command = viewer
            .background("sample", 2, "scroll", Some(point.clone()), &Value::Null, 0)
            .unwrap();
        let action = &serde_json::to_value(command).unwrap()["params"]["action"];
        assert_eq!(action, &json!({"kind":"scroll","dx":0.5,"dy":-3.0}));
        let mut stale = point;
        stale["frame"]["geometry"] = json!(2);
        assert!(viewer
            .background("sample", 2, "scroll", Some(stale), &Value::Null, 0)
            .is_err());
    }
}
