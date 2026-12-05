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
fn ordinary_account_window(w: &NativeWindow) -> bool {
    let app = w.bundle_or_exe.to_ascii_lowercase();
    let exe = app.rsplit(['/', '\\']).next().unwrap_or("");
    !w.title.trim().is_empty()
        && !app.is_empty()
        && w.pid != std::process::id()
        && !matches!(
            app.as_str(),
            "dev.remotedesktop.remotedesktop"
                | "com.apple.systempreferences"
                | "com.apple.securityagent"
                | "com.apple.security.keychainaccess"
                | "com.apple.passwords"
                | "com.apple.loginwindow"
                | "com.apple.localauthentication.uiagent"
                | "com.apple.coreauthui"
        )
        && !matches!(
            exe,
            "kiteclef.exe"
                | "remote_desktop.exe"
                | "remote_desktop_client.exe"
                | "rd-seamless-window.exe"
                | "rd-seamless-window"
                | "credentialuibroker.exe"
                | "logonui.exe"
                | "consent.exe"
                | "systemsettings.exe"
                | "keepass.exe"
                | "keepassxc.exe"
        )
        && !matches!(
            exe,
            "1password.exe" | "bitwarden.exe" | "securityagent" | "local authentication ui agent"
        )
        && !app.starts_with("com.apple.security.")
        && !app.starts_with("com.apple.securityagent.")
        && !app.starts_with("com.apple.localauthentication.")
        && !app.starts_with("com.1password.")
        && !app.starts_with("com.agilebits.")
        && !app.starts_with("dev.kiteclef.seamless-window")
        && !app.starts_with("tech.zmns.kiteclef")
}
#[cfg(target_os = "macos")]
pub(super) fn background_apps() -> Result<Value> {
    let mut native = Platform::default();
    let mut apps = BTreeMap::new();
    for w in native
        .list_account_windows()?
        .into_iter()
        .filter(ordinary_account_window)
    {
        apps.insert(w.bundle_or_exe, w.app_name);
    }
    Ok(
        json!({"apps":apps.into_iter().map(|(id,name)|json!({"identifier":id,"name":name})).collect::<Vec<_>>(),"background_actions":{"supported":true,"accessibility":permissions().1}}),
    )
}
struct Filtered {
    background: BTreeSet<String>,
    ordinary: bool,
    view_scope: &'static str,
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
            && allowed(&self.scopes, self.view_scope)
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
        if self.view_scope == "seamless" {
            let mut found = self.native.borrow_mut().list_account_windows()?;
            found.retain(|w| {
                ordinary_account_window(w)
                    && (self.ordinary
                        || self.windows.contains(&w.into())
                        || self.apps.contains(&w.bundle_or_exe))
            });
            return Ok(found);
        }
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
    fn background(
        &mut self,
        window: &NativeWindow,
        frame: &rd_seamless::protocol::FrameHeader,
        point: rd_seamless::MappedPoint,
        action: &rd_seamless::protocol::BackgroundAction,
    ) -> Result<(), BackendError> {
        self.live(false)?;
        if self.view_scope != "seamless"
            || !self.background.contains(&window.bundle_or_exe)
            || !ordinary_account_window(window)
            || !permissions().1
        {
            return Err(BackendError::PermissionDenied);
        }
        #[cfg(target_os = "macos")]
        {
            self.native
                .borrow_mut()
                .background_in_window(window, frame, point, action)
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (frame, point, action);
            Err(BackendError::Unsupported)
        }
    }
    #[cfg(target_os = "macos")]
    fn capture_window_unchanged(&mut self, window: &NativeWindow) -> Result<bool, BackendError> {
        self.live(false)?;
        let account = self.view_scope == "seamless";
        let included =
            self.windows.contains(&window.into()) || self.apps.contains(&window.bundle_or_exe);
        if (account && !ordinary_account_window(window)) || !(included || account && self.ordinary)
        {
            return Ok(false);
        }
        self.native.borrow().capture_window_matches(window, account)
    }
    fn release_capture(&mut self, id: u64) {
        self.native.borrow_mut().release_capture(id);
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
    Ordinary,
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
    pub fn new(
        scopes: watch::Receiver<Vec<String>>,
        inputs: Arc<AtomicU32>,
        view_scope: &'static str,
        background: BTreeSet<String>,
        capture_owner: Option<mpsc::Sender<()>>,
    ) -> Result<Self> {
        let (jobs, mut rx) = mpsc::channel::<Job>(3);
        let alive = Arc::new(AtomicBool::new(true));
        let live = alive.clone();
        std::thread::Builder::new()
            .name("rd-shared-windows".into())
            .spawn(move || {
                let mut desk = Desktop::new(scopes, inputs, live, view_scope, background);
                while let Some((work, reply)) = rx.blocking_recv() {
                    if !desk.alive.load(Ordering::Acquire) {
                        break;
                    }
                    let result = match work {
                        Work::Ordinary => desk.ordinary().map(Output::Changed),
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
                drop(desk);
                drop(capture_owner);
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
    pub async fn ordinary(&self) -> Result<Value> {
        match self.call(Work::Ordinary).await? {
            Output::Changed(value) => Ok(value),
            _ => unreachable!(),
        }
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
    background: BTreeSet<String>,
    operable: BTreeSet<String>,
    view_scope: &'static str,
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
    last_refresh: Option<std::time::Instant>,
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
        view_scope: &'static str,
        background: BTreeSet<String>,
    ) -> Self {
        Self {
            native: Default::default(),
            background,
            operable: BTreeSet::new(),
            view_scope,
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
            last_refresh: None,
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
        self.operable.clear();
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
        "apps":self.apps.iter().map(|(id,(name,identifier))|json!({"id":id,"name":name,"identifier":identifier})).collect::<Vec<_>>(),"selected_windows":self.windows,"selected_apps":self.selected_apps,"screen_permission":screen_permission,"input_permission":input_permission,"control":self.control,"allow_launch":self.launch}),
        )
    }
    fn ordinary(&mut self) -> Result<Value> {
        ensure!(
            self.view_scope == "seamless" && allowed(&self.scopes, self.view_scope),
            "FORBIDDEN"
        );
        self.clear();
        let backend = Filtered {
            background: self.background.clone(),
            ordinary: true,
            view_scope: self.view_scope,
            native: self.native.clone(),
            windows: BTreeSet::new(),
            apps: BTreeSet::new(),
            consent: self.alive.clone(),
            scopes: self.scopes.clone(),
            inputs: self.inputs.clone(),
            approved: self.inputs.load(Ordering::Acquire),
        };
        let mut host = Host::new(
            backend,
            Grants {
                scope: WindowScope::AllWindows,
                capture: true,
                control: false,
                launch_catalog: BTreeMap::new(),
            },
        );
        if self.view_scope == "seamless" {
            host.set_background_apps(self.background.clone());
        }
        self.host = Some(host);
        self.refresh()?;
        Ok(self.status())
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
        ensure!(allowed(&self.scopes, self.view_scope), "FORBIDDEN");
        let (screen, input) = permissions();
        if self.view_scope == "view" {
            ensure!(screen, "CAPABILITY_UNAVAILABLE: 请允许屏幕录制后重新共享");
        }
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
            background: self.background.clone(),
            ordinary: false,
            view_scope: self.view_scope,
            native: self.native.clone(),
            windows,
            apps: scope,
            consent: self.alive.clone(),
            scopes: self.scopes.clone(),
            inputs: self.inputs.clone(),
            approved: self.inputs.load(Ordering::Acquire),
        };
        let mut host = Host::new(
            backend,
            Grants {
                scope: WindowScope::Applications(approved_apps),
                capture: true,
                control,
                launch_catalog: catalog,
            },
        );
        if self.view_scope == "seamless" {
            host.set_background_apps(self.background.clone());
        }
        self.host = Some(host);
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
        let rows: Vec<_> = self
            .snapshot
            .iter()
            .map(|w| {
                let mut wv = json!(w);
                wv["background_actions"] = if self.operable.contains(&w.window_id) {
                    json!(["press", "set_text", "scroll"])
                } else {
                    json!([])
                };
                wv
            })
            .collect();
        json!({"background_actions":{"supported":cfg!(target_os="macos") && self.view_scope=="seamless","accessibility":permissions().1},"epoch":self.epoch,"enabled":self.host.is_some(),"control":self.control,"allow_launch":self.launch,"bindings":self.active,"attached":self.active.iter().map(|(id,lease)|json!({"window_id":id,"lease":lease})).collect::<Vec<_>>(),"revision":self.revision,"windows":rows,"apps":self.shared_apps,"reason":self.why})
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
        let permission = permissions().1;
        let operable = windows
            .iter()
            .filter(|w| {
                permission
                    && cfg!(target_os = "macos")
                    && self.view_scope == "seamless"
                    && self.background.contains(&w.bundle_or_exe)
            })
            .map(|w| w.window_id.clone())
            .collect();
        let permission_changed = self.operable != operable;
        self.operable = operable;
        windows.truncate(128);
        for w in &mut windows {
            w.bundle_or_exe.clear();
            w.title = w.title.chars().take(160).collect();
            w.app_name = w.app_name.chars().take(80).collect();
        }
        let changed = permission_changed || self.snapshot != windows;
        self.active
            .retain(|id, _| windows.iter().any(|w| &w.window_id == id));
        self.snapshot = windows;
        Ok(changed)
    }
    fn request(&mut self, epoch: String, c: Command) -> Result<Value> {
        ensure!(
            self.host.is_some() && epoch == self.epoch && allowed(&self.scopes, self.view_scope),
            "FORBIDDEN: 共享授权已失效"
        );
        match &c {
            Command::Attach { window_id } => {
                ensure!(
                    permissions().0,
                    "CAPABILITY_UNAVAILABLE: 请在被控端允许屏幕录制后打开窗口"
                );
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
                self.host.as_mut().context("FORBIDDEN")?.detach(b)?;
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
        if self
            .last_refresh
            .is_none_or(|last| last.elapsed() >= std::time::Duration::from_millis(660))
        {
            self.last_refresh = Some(std::time::Instant::now());
            if self.refresh()? {
                return Ok(Output::Changed(self.status()));
            }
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
                let _ = self.host.as_mut().unwrap().detach(&binding);
                self.active.remove(&binding.window_id);
                self.why = Some(reason(&e));
                Ok(Output::Changed(self.status()))
            }
        }
    }
}
