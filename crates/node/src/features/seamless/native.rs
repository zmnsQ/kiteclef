//! A single thread owns native window identities, capture devices and local consent.
use super::runtime::{allowed, reason, Record};
use anyhow::{anyhow, ensure, Context, Result};
use rd_seamless::{
    protocol::{Outcome, Success},
    AppTarget, BackendError, Binding, Command, Grants, Host, NativeWindow, Operation, Request,
    WindowBackend, WindowInfo, WindowScope,
};
use serde_json::{json, Value};
use std::{
    cell::RefCell,
    collections::{BTreeMap, BTreeSet},
    rc::Rc,
    sync::{
        atomic::{AtomicBool, AtomicU32, Ordering},
        Arc,
    },
};
use tokio::sync::{mpsc, oneshot, watch};
use uuid::Uuid;
#[cfg(target_os = "macos")]
type Platform = rd_seamless::macos::MacBackend;
#[cfg(windows)]
type Platform = rd_seamless::windows::WinBackend;

#[cfg(target_os = "macos")]
fn permissions() -> (bool, bool) {
    extern "C" {
        fn CGPreflightScreenCaptureAccess() -> bool;
        fn AXIsProcessTrusted() -> bool;
    }
    unsafe { (CGPreflightScreenCaptureAccess(), AXIsProcessTrusted()) }
}
#[cfg(windows)]
fn permissions() -> (bool, bool) {
    (true, true)
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Identity(u64, u32, String);
impl From<&NativeWindow> for Identity {
    fn from(w: &NativeWindow) -> Self {
        Self(w.id, w.pid, w.bundle_or_exe.clone())
    }
}
struct Filtered {
    native: Rc<RefCell<Platform>>,
    windows: BTreeSet<Identity>,
    apps: BTreeSet<String>,
    consent: Arc<AtomicBool>,
    inputs: Arc<AtomicU32>,
    approved: u32,
    scopes: watch::Receiver<Vec<String>>,
}
impl Filtered {
    fn live(&self, control: bool) -> Result<(), BackendError> {
        if self.consent.load(Ordering::Acquire)
            && allowed(&self.scopes, "view")
            && (!control
                || allowed(&self.scopes, "input")
                    && self.inputs.load(Ordering::Acquire) == self.approved)
        {
            Ok(())
        } else {
            Err(BackendError::PermissionDenied)
        }
    }
}
impl WindowBackend for Filtered {
    fn list(&mut self) -> Result<Vec<NativeWindow>, BackendError> {
        self.live(false)?;
        #[cfg(target_os = "macos")]
        let mut found = self.native.borrow_mut().list_selected(
            &self.windows.iter().map(|w| w.1).collect::<Vec<_>>(),
            &self.apps.iter().cloned().collect::<Vec<_>>(),
        )?;
        #[cfg(windows)]
        let mut found = self.native.borrow_mut().list()?;
        found.retain(|w| self.windows.contains(&w.into()) || self.apps.contains(&w.bundle_or_exe));
        Ok(found)
    }
    fn capture(&mut self, id: u64) -> Result<rd_seamless::Frame, BackendError> {
        self.live(false)?;
        self.native.borrow_mut().capture(id)
    }
    fn control(&mut self, id: u64, op: &Operation) -> Result<(), BackendError> {
        self.live(true)?;
        self.native.borrow_mut().control(id, op)
    }
    fn launch(&mut self, app: &AppTarget) -> Result<(), BackendError> {
        self.live(true)?;
        self.native.borrow_mut().launch(app)
    }
}
enum Work {
    Local(Option<u32>),
    Share(Value),
    Request(String, Command),
    Tick,
    Clear,
    State,
}
enum Output {
    Json(Value),
    Changed(Value),
    Frame(Record),
    Idle,
}
type Job = (Work, oneshot::Sender<Result<Output>>);
pub(super) struct Worker {
    jobs: mpsc::Sender<Job>,
    alive: Arc<AtomicBool>,
}
impl Drop for Worker {
    fn drop(&mut self) {
        self.alive.store(false, Ordering::Release);
    }
}
impl Worker {
    pub fn new(scopes: watch::Receiver<Vec<String>>, inputs: Arc<AtomicU32>) -> Result<Self> {
        let (jobs, mut rx) = mpsc::channel::<Job>(3);
        let alive = Arc::new(AtomicBool::new(true));
        let live = alive.clone();
        std::thread::Builder::new()
            .name("rd-shared-windows".into())
            .spawn(move || {
                let mut desk = Desktop::new(scopes, inputs, live);
                while let Some((work, reply)) = rx.blocking_recv() {
                    if !desk.alive.load(Ordering::Acquire) {
                        break;
                    }
                    let result = match work {
                        Work::Local(pid) => desk.inventory(pid).map(Output::Json),
                        Work::Share(p) => desk.share(p).map(Output::Changed),
                        Work::Request(epoch, cmd) => desk.request(epoch, cmd).map(Output::Json),
                        Work::Tick => desk.tick(),
                        Work::State => Ok(Output::Json(desk.status())),
                        Work::Clear => {
                            desk.clear();
                            Ok(Output::Changed(desk.status()))
                        }
                    };
                    let _ = reply.send(result);
                }
                desk.clear();
            })?;
        Ok(Self { jobs, alive })
    }
    async fn call(&self, work: Work) -> Result<Output> {
        let (tx, rx) = oneshot::channel();
        self.jobs
            .send((work, tx))
            .await
            .map_err(|_| anyhow!("native window worker closed"))?;
        rx.await?
    }
    pub async fn local(&self, pid: Option<u32>) -> Result<Value> {
        match self.call(Work::Local(pid)).await? {
            Output::Json(v) => Ok(v),
            _ => unreachable!(),
        }
    }
    pub async fn share(&self, v: Value) -> Result<Value> {
        match self.call(Work::Share(v)).await? {
            Output::Changed(v) => Ok(v),
            _ => unreachable!(),
        }
    }
    pub async fn request(&self, e: String, c: Command) -> Result<Value> {
        match self.call(Work::Request(e, c)).await? {
            Output::Json(v) => Ok(v),
            _ => unreachable!(),
        }
    }
    pub async fn tick(&self) -> Result<Option<Record>> {
        Ok(match self.call(Work::Tick).await? {
            Output::Changed(v) => Some(Record::state(v)),
            Output::Frame(r) => Some(r),
            _ => None,
        })
    }
    pub async fn state(&self) -> Result<Value> {
        match self.call(Work::State).await? {
            Output::Json(v) => Ok(v),
            _ => unreachable!(),
        }
    }
    pub async fn clear(&self) -> Result<Value> {
        match self.call(Work::Clear).await? {
            Output::Changed(v) => Ok(v),
            _ => unreachable!(),
        }
    }
}
struct Desktop {
    native: Rc<RefCell<Platform>>,
    listed: BTreeMap<String, NativeWindow>,
    apps: BTreeMap<String, (String, String)>,
    windows: Vec<String>,
    selected_apps: Vec<String>,
    launch: bool,
    control: bool,
    epoch: String,
    host: Option<Host<Filtered>>,
    active: BTreeMap<String, u64>,
    snapshot: Vec<WindowInfo>,
    seq: u64,
    rr: usize,
    tick_count: usize,
    revision: u64,
    shared_apps: Vec<Value>,
    why: Option<String>,
    alive: Arc<AtomicBool>,
    scopes: watch::Receiver<Vec<String>>,
    inputs: Arc<AtomicU32>,
}
impl Desktop {
    fn new(
        scopes: watch::Receiver<Vec<String>>,
        inputs: Arc<AtomicU32>,
        alive: Arc<AtomicBool>,
    ) -> Self {
        Self {
            native: Default::default(),
            listed: Default::default(),
            apps: Default::default(),
            windows: vec![],
            selected_apps: vec![],
            launch: false,
            control: false,
            epoch: Uuid::new_v4().to_string(),
            host: None,
            active: Default::default(),
            snapshot: vec![],
            seq: 0,
            rr: 0,
            tick_count: 0,
            revision: 0,
            shared_apps: vec![],
            why: None,
            alive,
            scopes,
            inputs,
        }
    }
    fn clear(&mut self) {
        if let Some(mut host) = self.host.take() {
            host.disconnect();
        }
        self.epoch = Uuid::new_v4().to_string();
        self.snapshot.clear();
        self.shared_apps.clear();
        self.active.clear();
        self.windows.clear();
        self.selected_apps.clear();
        self.control = false;
        self.launch = false;
        self.why = None;
    }
    fn inventory(&mut self, pid: Option<u32>) -> Result<Value> {
        let (screen_permission, input_permission) = permissions();
        let mut new = BTreeMap::new();
        let mut apps = BTreeMap::new();
        #[cfg(target_os = "macos")]
        let found = match pid {
            Some(pid) => self.native.borrow_mut().list_selected(&[pid], &[])?,
            None => self.native.borrow_mut().list()?,
        };
        #[cfg(windows)]
        let found = self.native.borrow_mut().list()?;
        for raw in found
            .into_iter()
            .filter(|w| pid.is_none_or(|id| id == w.pid))
            .take(256)
        {
            if raw.pid == std::process::id() || raw.title.is_empty() {
                continue;
            }
            let key = self
                .listed
                .iter()
                .find(|(_, w)| Identity::from(*w) == Identity::from(&raw))
                .map(|(k, _)| k.clone())
                .unwrap_or_else(|| Uuid::new_v4().to_string());
            if !raw.bundle_or_exe.is_empty() {
                let id = self
                    .apps
                    .iter()
                    .chain(apps.iter())
                    .find(|(_, (_, path))| path == &raw.bundle_or_exe)
                    .map(|(k, _)| k.clone())
                    .unwrap_or_else(|| Uuid::new_v4().to_string());
                apps.insert(id, (raw.app_name.clone(), raw.bundle_or_exe.clone()));
            }
            new.insert(key, raw);
        }
        self.listed = new;
        self.apps = apps;
        Ok(
            json!({"windows":self.listed.iter().map(|(id,w)|json!({"id":id,"title":w.title,"app_name":w.app_name})).collect::<Vec<_>>(),
        "apps":self.apps.iter().map(|(id,(name,_))|json!({"id":id,"name":name})).collect::<Vec<_>>(),"selected_windows":self.windows,"selected_apps":self.selected_apps,"screen_permission":screen_permission,"input_permission":input_permission,"control":self.control,"allow_launch":self.launch}),
        )
    }
    fn share(&mut self, p: Value) -> Result<Value> {
        let win: Vec<String> = serde_json::from_value(p["window_ids"].clone())?;
        let apps: Vec<String> = serde_json::from_value(p["app_ids"].clone())?;
        ensure!(
            win.len() + apps.len() <= 32,
            "INVALID_MESSAGE: too many selections"
        );
        if win.is_empty() && apps.is_empty() {
            self.clear();
            return Ok(self.status());
        }
        ensure!(allowed(&self.scopes, "view"), "FORBIDDEN");
        let (screen, input) = permissions();
        ensure!(screen, "CAPABILITY_UNAVAILABLE: 请允许屏幕录制后重新共享");
        let control = p["control"].as_bool().unwrap_or(false);
        let launch = p["allow_launch"].as_bool().unwrap_or(false);
        ensure!(
            !control || input,
            "CAPABILITY_UNAVAILABLE: 请允许辅助功能后重新共享"
        );
        ensure!(
            !(control || launch) || allowed(&self.scopes, "input"),
            "FORBIDDEN: input required"
        );
        let windows: BTreeSet<Identity> = win
            .iter()
            .map(|k| {
                self.listed
                    .get(k)
                    .map(Identity::from)
                    .context("FORBIDDEN: select a local window")
            })
            .collect::<Result<_>>()?;
        let mut scope = BTreeSet::new();
        let mut catalog = BTreeMap::new();
        for id in &apps {
            let (_, path) = self
                .apps
                .get(id)
                .context("FORBIDDEN: select a local application")?;
            scope.insert(path.clone());
            if launch {
                #[cfg(target_os = "macos")]
                let target = AppTarget::MacBundle(path.clone());
                #[cfg(windows)]
                let target = AppTarget::WindowsExe(path.into());
                catalog.insert(id.clone(), target);
            }
        }
        let mut approved_apps = scope.clone();
        approved_apps.extend(windows.iter().map(|w| w.2.clone()));
        self.clear();
        let backend = Filtered {
            native: self.native.clone(),
            windows,
            apps: scope,
            consent: self.alive.clone(),
            scopes: self.scopes.clone(),
            inputs: self.inputs.clone(),
            approved: self.inputs.load(Ordering::Acquire),
        };
        self.host = Some(Host::new(
            backend,
            Grants {
                scope: WindowScope::Applications(approved_apps),
                capture: true,
                control,
                launch_catalog: catalog,
            },
        ));
        self.windows = win;
        self.shared_apps = apps
            .iter()
            .filter_map(|id| {
                self.apps
                    .get(id)
                    .map(|(name, _)| json!({"app_id":id,"name":name}))
            })
            .collect();
        self.selected_apps = apps;
        self.control = control;
        self.launch = launch;
        self.refresh()?;
        Ok(self.status())
    }
    fn status(&self) -> Value {
        json!({"epoch":self.epoch,"enabled":self.host.is_some(),"control":self.control,"allow_launch":self.launch,"bindings":self.active,"attached":self.active.iter().map(|(id,lease)|json!({"window_id":id,"lease":lease})).collect::<Vec<_>>(),"revision":self.revision,"windows":self.snapshot,"apps":self.shared_apps,"reason":self.why})
    }
    fn invoke(&mut self, cmd: Command) -> Result<Success> {
        self.seq += 1;
        match self
            .host
            .as_mut()
            .context("FORBIDDEN: 请先在被控端选择共享窗口")?
            .handle(Request::new(self.seq, cmd))
            .outcome
        {
            Outcome::Ok { result } => Ok(result),
            Outcome::Err { error } => Err(anyhow!(reason(&error))),
        }
    }
    fn refresh(&mut self) -> Result<bool> {
        let Success::Snapshot(s) = self.invoke(Command::List {})? else {
            unreachable!()
        };
        self.revision = s.revision;
        let mut windows = s.windows;
        windows.truncate(128);
        for w in &mut windows {
            w.bundle_or_exe.clear();
            w.title = w.title.chars().take(160).collect();
            w.app_name = w.app_name.chars().take(80).collect();
        }
        let changed = self.snapshot != windows;
        self.active
            .retain(|id, _| windows.iter().any(|w| &w.window_id == id));
        self.snapshot = windows;
        Ok(changed)
    }
    fn request(&mut self, epoch: String, c: Command) -> Result<Value> {
        ensure!(
            self.host.is_some() && epoch == self.epoch && allowed(&self.scopes, "view"),
            "FORBIDDEN: 共享授权已失效"
        );
        match &c {
            Command::Attach { window_id } => {
                self.refresh()?;
                ensure!(
                    self.active.len() < 4 || self.active.contains_key(window_id),
                    "CONFLICT: 最多同时打开四个窗口"
                );
                ensure!(
                    self.snapshot.iter().any(|w| &w.window_id == window_id),
                    "FORBIDDEN: 此窗口已离开共享清单，请重新选择"
                );
            }
            Command::List {} => {
                self.refresh()?;
                return Ok(
                    json!({"kind":"snapshot","revision":self.revision,"windows":self.snapshot}),
                );
            }
            Command::Apps {} => return Ok(serde_json::to_value(self.invoke(c)?)?),
            Command::Detach(b) => {
                // A stale close acknowledgement must never affect a newer lease.
                if self.active.get(&b.window_id) != Some(&b.lease) {
                    return Ok(json!({"kind":"applied"}));
                }
                let _ = self.invoke(c.clone());
                self.active.remove(&b.window_id);
                return Ok(json!({"kind":"applied"}));
            }
            _ => {}
        }
        if let Command::MapInput {
            frame,
            viewport,
            x,
            y,
        } = &c
        {
            let point = self
                .host
                .as_mut()
                .context("FORBIDDEN")?
                .project(frame, *viewport, *x, *y)
                .map_err(|e| anyhow!(reason(&e)))?;
            return Ok(
                json!({"kind":"mapped","binding":{"window_id":frame.window_id,"lease":frame.lease},"point":point}),
            );
        }
        let mut result = self.invoke(c.clone())?;
        match (&c, &mut result) {
            (Command::Launch { .. }, _) => {
                // Opening an application can replace its existing native windows.
                self.refresh()?;
            }
            (_, Success::Attached { binding, window }) => {
                self.active.insert(binding.window_id.clone(), binding.lease);
                window.bundle_or_exe.clear();
                self.why = None;
            }
            (Command::Detach(b) | Command::Close(b), _) => {
                self.active.remove(&b.window_id);
            }
            _ => {}
        }
        Ok(serde_json::to_value(result)?)
    }
    fn tick(&mut self) -> Result<Output> {
        if self.host.is_none() {
            return Ok(Output::Idle);
        }
        self.tick_count = self.tick_count.wrapping_add(1);
        if self.tick_count % 6 == 1 && self.refresh()? {
            return Ok(Output::Changed(self.status()));
        }
        if self.active.is_empty() {
            return Ok(Output::Idle);
        }
        let (id, lease) = self.active.iter().nth(self.rr % self.active.len()).unwrap();
        self.rr = self.rr.wrapping_add(1);
        let binding = Binding {
            window_id: id.clone(),
            lease: *lease,
        };
        match self.host.as_mut().unwrap().capture(&binding) {
            Ok((header, frame)) => {
                let bytes = rd_seamless::surface_io::encode(&frame)?;
                self.why = None;
                Ok(Output::Frame(Record {
                    meta: json!({"type":"frame","epoch":self.epoch,"header":header}),
                    bytes,
                }))
            }
            Err(rd_seamless::ControlError::StaleFrame) => Ok(Output::Idle),
            Err(e) => {
                self.active.remove(&binding.window_id);
                self.why = Some(reason(&e));
                Ok(Output::Changed(self.status()))
            }
        }
    }
}
