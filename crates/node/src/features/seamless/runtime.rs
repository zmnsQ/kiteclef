//! Ordered window-sharing control and bounded JPEG records for one authenticated peer.
use super::native::Worker;
use super::FeatureContext;
use anyhow::{anyhow, bail, ensure, Context, Result};
use rd_seamless::{protocol::FrameHeader, Binding, Command, ControlError};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashMap},
    sync::atomic::Ordering,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    process::{Child, ChildStdin, ChildStdout},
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
        ControlError::StaleFrame | ControlError::OutsideWindow => {
            "CONFLICT: 画面已变化，请在窗口内容区重试"
        }
        ControlError::Unsupported => "CAPABILITY_UNAVAILABLE: 选中的窗口或控件不支持此操作",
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
struct Surface {
    child: Child,
    input: ChildStdin,
    output: ChildStdout,
}
impl Surface {
    fn open() -> Result<Self> {
        let path = std::env::current_exe()?.with_file_name(format!(
            "rd-seamless-window{}",
            std::env::consts::EXE_SUFFIX
        ));
        let mut child = tokio::process::Command::new(path)
            .kill_on_drop(true)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .context("CAPABILITY_UNAVAILABLE: 未找到本机独立窗口组件")?;
        Ok(Self {
            input: child.stdin.take().unwrap(),
            output: child.stdout.take().unwrap(),
            child,
        })
    }
    async fn call(&mut self, msg: Value, payload: &[u8]) -> Result<Value> {
        ensure!(
            self.child.try_wait()?.is_none(),
            "CAPABILITY_UNAVAILABLE: 本机独立窗口已退出"
        );
        send(&mut self.input, &msg, payload).await?;
        let reply = timeout(Duration::from_secs(5), read_record(&mut self.output)).await??;
        ensure!(reply.bytes.is_empty(), "invalid native response");
        reply
            .meta
            .get("ok")
            .cloned()
            .context("CAPABILITY_UNAVAILABLE: 本机无法显示或操作该窗口")
    }
}
fn empty() -> Value {
    json!({"enabled":false,"control":false,"allow_launch":false,"apps":[],"windows":[],"reason":null,"epoch":""})
}
struct OpenWindow {
    binding: Binding,
    selected: Option<Value>,
    frames: u64,
    local: Value,
}
struct Pending {
    cmd: Command,
    reply: Option<oneshot::Sender<Result<Value>>>,
    sent: Instant,
}
struct Viewer {
    status: Value,
    native: Option<Surface>,
    open: BTreeMap<String, OpenWindow>,
    calls: HashMap<u64, Pending>,
    seq: u64,
    dirty: bool,
}
impl Viewer {
    fn new() -> Self {
        Self {
            status: empty(),
            native: None,
            open: BTreeMap::new(),
            calls: HashMap::new(),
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
            for field in ["remote_focused", "local_foreground"] {
                if let Some(value) = w.local.get(field) {
                    entry[field] = value.clone();
                }
            }
            entry
        }).collect();
        result
    }
    fn reset(&mut self) {
        self.open.clear();
        self.native = None;
        for (_, c) in self.calls.drain() {
            if let Some(reply) = c.reply {
                let _ = reply.send(Err(anyhow!("CONFLICT: 共享授权已变更")));
            }
        }
    }
    async fn remove(&mut self, id: &str) {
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
                if previous != Some(info) {
                    if let Some(n) = self.native.as_mut() {
                        let win = self.open.get_mut(&id).expect("attached window");
                        win.local = n
                            .call(
                                json!({"op":"update","window":info,"binding":win.binding}),
                                &[],
                            )
                            .await?;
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
                        self.native = Some(Surface::open()?);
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
                    self.open.insert(
                        window_id.clone(),
                        OpenWindow {
                            binding,
                            selected: None,
                            frames: 0,
                            local,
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
        win.local = native
            .call(
                json!({"op":"frame","binding":win.binding,"header":header}),
                &r.bytes,
            )
            .await?;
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
    let background_apps = ctx
        .resources
        .as_ref()
        .map(|r| r.read())
        .transpose()?
        .map(|r| r.background_apps.into_iter().collect())
        .unwrap_or_default();
    let host = ctx
        .host
        .then(|| {
            Worker::new(
                ctx.grants.clone(),
                ctx.input_epoch.clone(),
                view_scope,
                background_apps,
                ctx.capture_owner.clone(),
            )
        })
        .transpose()?;
    let mut viewer = Viewer::new();
    let mut local = empty();
    if let (Some(worker), Some(store)) = (&host, &ctx.resources) {
        let apps = store.read()?.apps;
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
                worker
                    .share(
                        json!({"window_ids":[],"app_ids":ids,"control":false,"allow_launch":false}),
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
        let period = Duration::from_millis(if attached { 33 } else { 110 });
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
                            if let Some(reply)=p.reply{let _=reply.send(result);}else if result.is_err(){viewer.status["reason"]=json!("被控端未能执行窗口操作");viewer.dirty=true;}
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
                        let intents:Vec<Command>=serde_json::from_value(updates["intents"].clone())?;
                        for point in updates["content_presses"].as_array().into_iter().flatten(){
                            let Some(id)=point["frame"]["window_id"].as_str() else{continue};
                            let Some(lease)=point["frame"]["lease"].as_u64() else{continue};
                            if viewer.calls.len()<24 && allowed(&ctx.grants,view_scope) {
                                let op=if point.get("scroll").is_some() {"scroll"} else {"press"};
                                match viewer.background(id,lease,op,Some(point.clone()),&Value::Null) {
                                    Ok(c)=>viewer.request(&mut out,c,None).await?,
                                    Err(e)=>{
                                        let reason=json!(e.to_string());
                                        if viewer.status["reason"]!=reason {
                                            viewer.status["reason"]=reason;
                                            notify(&ctx);
                                        }
                                    }
                                }
                            }
                        }
                        for intent in intents{
                            let command=match intent{
                                Command::Close(b)=>Command::Detach(b),
                                c if viewer.status["control"]==true && allowed(&ctx.grants,"input")=>c,
                                _=>continue
                            };
                            if matches!(command, Command::Detach(_)) || viewer.calls.len()<24 {
                                viewer.request(&mut out, command, None).await?;
                            }
                        }
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
            },
        );
        let point = json!({"frame":frame,"viewport":viewport,"x":30,"y":40,"scroll":[0.5,-3]});
        assert!(viewer
            .background("sample", 2, "scroll", Some(point.clone()), &Value::Null)
            .is_err());
        viewer.status = json!({"background_actions":{"supported":true,"accessibility":true},
            "windows":[{"window_id":"sample","background_actions":["scroll"]}]});
        let command = viewer
            .background("sample", 2, "scroll", Some(point.clone()), &Value::Null)
            .unwrap();
        let action = &serde_json::to_value(command).unwrap()["params"]["action"];
        assert_eq!(action, &json!({"kind":"scroll","dx":0.5,"dy":-3.0}));
        let mut stale = point;
        stale["frame"]["geometry"] = json!(2);
        assert!(viewer
            .background("sample", 2, "scroll", Some(stale), &Value::Null)
            .is_err());
    }
}
