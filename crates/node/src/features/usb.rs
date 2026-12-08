//! An owner offers individual locally exported bus IDs. Only the importing
//! machine can attach its driver. Neither peer can select a daemon address.
#[cfg(windows)]
mod windows;
#[cfg(target_os = "macos")]
mod macos;

use super::FeatureContext;
use crate::capability::Capability;
use anyhow::{bail, ensure, Context, Result};
use rd_usbip::{
    link,
    mount::{instance, DeviceInstance, Mapping, MountManager, Session, State},
    platform::{self, Action},
    wire::{BusId, Management},
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{collections::BTreeMap, net::SocketAddr, sync::Arc, time::Duration};
use tokio::{
    net::{TcpListener, TcpStream},
    sync::{mpsc, oneshot},
    time::timeout,
};
use uuid::Uuid;

const EXPORT: Mapping = Mapping::LocalToRemote;
const IMPORT: Mapping = Mapping::RemoteToLocal;

fn local_listener_pair() -> std::io::Result<(Arc<std::net::TcpListener>, TcpListener)> {
    let reservation = Arc::new(std::net::TcpListener::bind(("127.0.0.1", 0))?);
    reservation.set_nonblocking(true)?;
    let listener = reservation.try_clone()?;
    // On Windows, WSADuplicateSocket can give the cloned socket its own
    // blocking mode. Mio calls std::net::TcpListener::accept directly there,
    // so set the mode on the exact handle passed into Tokio.
    listener.set_nonblocking(true)?;
    let listener = TcpListener::from_std(listener)?;
    Ok((reservation, listener))
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Device {
    name: String,
    bus_id: Option<String>,
    vendor: Option<u16>,
    product: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    offer: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    instance: Option<DeviceInstance>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    response_to: Option<Uuid>,
}
impl Device {
    fn same_device(&self, other: &Self) -> bool {
        self.bus_id == other.bus_id
            && self.vendor == other.vendor
            && self.product == other.product
            && self.name == other.name
            && self
                .instance
                .is_none_or(|expected| Some(expected) == other.instance)
    }
}
struct Request {
    id: Uuid,
    device: Device,
}
#[derive(Clone, Serialize)]
struct Inventory {
    #[cfg(windows)]
    #[serde(flatten)]
    windows: windows::Devices,
    #[cfg(target_os = "macos")]
    #[serde(skip)]
    registry_ids: BTreeMap<String, u64>,
    devices: Vec<Device>,
    can_export: bool,
    can_import: bool,
    system: &'static str,
}
impl Inventory {
    fn find(&self, id: &BusId) -> Option<&Device> {
        self.devices
            .iter()
            .find(|d| d.bus_id.as_deref() == Some(id.as_str()))
    }
}

fn fixture_daemon() -> Option<SocketAddr> {
    #[cfg(feature = "interop-tests")]
    if let Some(addr) = std::env::var("RD_TEST_USBIP_DAEMON")
        .ok()
        .and_then(|s| s.parse::<SocketAddr>().ok())
    {
        return (addr.ip().is_loopback() && addr.port() != 0).then_some(addr);
    }
    None
}
fn daemon() -> SocketAddr {
    fixture_daemon().unwrap_or(([127, 0, 0, 1], 3240).into())
}

async fn exported_devices() -> Result<Vec<Device>> {
    timeout(Duration::from_secs(2), async {
        let mut socket = TcpStream::connect(daemon()).await?;
        Management::List.write(&mut socket).await?;
        let Management::Devices(list) = Management::read(&mut socket).await? else {
            bail!("USB/IP list unavailable")
        };
        Ok(list
            .into_iter()
            .take(128)
            .map(|entry| {
                let d = entry.device;
                Device {
                    name: format!("USB {:04X}:{:04X}", d.vendor, d.product),
                    bus_id: Some(d.bus_id.to_string()),
                    vendor: Some(d.vendor),
                    product: Some(d.product),
                    instance: Some(instance(&d)),
                    response_to: None,
                    offer: None,
                }
            })
            .collect())
    })
    .await
    .context("USB/IP daemon timeout")?
}
async fn inventory() -> Result<Inventory> {
    if fixture_daemon().is_some() {
        return Ok(Inventory {
            #[cfg(windows)]
            windows: Default::default(),
            #[cfg(target_os = "macos")]
            registry_ids: Default::default(),
            devices: exported_devices().await?,
            can_export: true,
            can_import: true,
            system: "protocol-fixture",
        });
    }
    let mut inventory = tokio::task::spawn_blocking(|| -> Result<Inventory> {
        let drivers = platform::probe()?;
        let rows = platform::enumerate()?;
        #[cfg(target_os = "macos")]
        let registry_ids = rows
            .iter()
            .take(128)
            .filter_map(|d| Some((d.bus_id.as_ref()?.to_string(), d.registry_id?)))
            .collect();
        let devices = rows.into_iter()
            .take(128)
            .map(|d| Device {
                name: d
                    .name
                    .chars()
                    .filter(|c| !c.is_control())
                    .take(120)
                    .collect(),
                bus_id: d.bus_id.map(|s| s.to_string()),
                vendor: d.vendor,
                product: d.product,
                instance: None,
                response_to: None,
                offer: None,
            })
            .collect();
        Ok(Inventory {
            #[cfg(windows)]
            windows: windows::Devices::read(drivers.host_driver, drivers.host_tool.is_some()),
            #[cfg(target_os = "macos")]
            registry_ids,
            devices,
            can_export: drivers.host_driver && drivers.host_tool.is_some(),
            can_import: drivers.client_driver && drivers.client_tool.is_some(),
            system: std::env::consts::OS,
        })
    })
    .await??;
    if inventory.can_export {
        if let Ok(exported) = exported_devices().await {
            for row in &mut inventory.devices {
                row.instance = exported
                    .iter()
                    .find(|d| {
                        d.bus_id == row.bus_id && d.vendor == row.vendor && d.product == row.product
                    })
                    .and_then(|d| d.instance);
            }
        }
    }
    Ok(inventory)
}
pub(crate) async fn devices() -> Result<Value> {
    Ok(serde_json::to_value(inventory().await?)?)
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Message {
    Catalogue { devices: Vec<Device> },
    Request { id: Uuid, bus: String },
    Decline { id: Uuid },
    Cancel { id: Uuid, bus: String },
    Release { bus: String, offer: Uuid },
}
struct Usb {
    local: Inventory,
    #[cfg(windows)]
    bindings: BTreeMap<String, windows::Lease>,
    #[cfg(target_os = "macos")]
    bindings: BTreeMap<String, macos::Lease>,
    published: bool,
    offers: BTreeMap<String, Device>,
    remote: BTreeMap<String, Device>,
    view_only: Vec<Device>,
    retired: std::collections::BTreeSet<Uuid>,
    incoming: BTreeMap<String, Uuid>,
    waiting: BTreeMap<String, Request>,
    imports: BTreeMap<String, Uuid>,
    manager: Arc<Session>,
    endpoint: SocketAddr,
    last_error: Option<String>,
    native: BTreeMap<String, (Uuid, Option<oneshot::Sender<()>>)>,
    completion: mpsc::UnboundedSender<(String, Uuid, Result<()>)>,
    reservation: Arc<std::net::TcpListener>,
    export_daemon: Option<platform::ExportDaemonLease>,
}
impl Drop for Usb {
    fn drop(&mut self) {
        self.manager.disconnect();
    }
}
impl Usb {
    fn new(
        manager: Arc<Session>,
        endpoint: SocketAddr,
        completion: mpsc::UnboundedSender<(String, Uuid, Result<()>)>,
        reservation: Arc<std::net::TcpListener>,
    ) -> Self {
        Self {
            #[cfg(any(windows, target_os = "macos"))]
            bindings: Default::default(),
            local: Inventory {
                #[cfg(windows)]
                windows: Default::default(),
                #[cfg(target_os = "macos")]
                registry_ids: Default::default(),
                devices: vec![],
                can_export: false,
                can_import: false,
                system: std::env::consts::OS,
            },
            published: false,
            offers: Default::default(),
            remote: Default::default(),
            incoming: Default::default(),
            waiting: Default::default(),
            imports: Default::default(),
            manager,
            endpoint,
            last_error: None,
            view_only: Vec::new(),
            retired: Default::default(),
            native: Default::default(),
            completion,
            reservation,
            export_daemon: None,
        }
    }
    fn driver_done(&mut self, bus: &str, token: Uuid, result: Result<()>) -> Result<()> {
        if self
            .native
            .get(bus)
            .is_none_or(|(current, _)| *current != token)
        {
            return Ok(());
        }
        self.native.remove(bus);
        if let Err(error) = result {
            if self.imports.get(bus) == Some(&token) {
                self.clear_import(&bus.parse()?);
                self.last_error = Some(format!("driver_attach_failed: {error}"));
            } else {
                self.last_error = Some(format!("driver_cleanup_failed: {error}"));
            }
        }
        Ok(())
    }
    fn status(&self) -> Value {
        let mounts:Vec<_>=self.manager.mounts().into_iter().map(|m|json!({
            "bus_id":m.bus_id.to_string(), "direction":if m.direction==EXPORT{"export"}else{"import"},
            "state":match m.state {State::Negotiating=>"negotiating",State::Attached=>"attached",State::Detaching=>"detaching"}
        })).collect();
        json!({"local":self.local,"published":self.published,"remote":self.remote.values().chain(&self.view_only).collect::<Vec<_>>(),
            "offered":self.offers.keys().collect::<Vec<_>>(),"requests":self.incoming.keys().collect::<Vec<_>>(),
            "waiting":self.waiting.keys().collect::<Vec<_>>(),"imports":self.imports.keys().collect::<Vec<_>>(),
            "mounts":mounts,"last_error":self.last_error})
    }
    async fn send(&self, ctx: &FeatureContext, m: Message) -> Result<()> {
        ctx.pc
            .send_text(ctx.label, &serde_json::to_string(&m)?)
            .await
    }
    fn catalogue(&self) -> Vec<Device> {
        self.local
            .devices
            .iter()
            .filter_map(|d| {
                d.bus_id
                    .as_deref()
                    .and_then(|id| self.offers.get(id))
                    .cloned()
                    .or_else(|| self.published.then(|| d.clone()))
            })
            .collect()
    }
    async fn publish(&self, ctx: &FeatureContext) -> Result<()> {
        self.send(
            ctx,
            Message::Catalogue {
                devices: self.catalogue(),
            },
        )
        .await
    }
    fn stop_import(&mut self, id: &BusId) {
        if let Some(token) = self.imports.get(id.as_str()) {
            self.retired.insert(*token);
        }
        self.clear_import(id);
    }
    fn clear_import(&mut self, id: &BusId) {
        self.waiting.remove(id.as_str());
        self.imports.remove(id.as_str());
        if let Some((_, stop)) = self.native.get_mut(id.as_str()) {
            stop.take();
        }
        self.manager.authorize(IMPORT, id, false);
    }
    async fn withdraw(&mut self, id: &BusId) {
        self.offers.remove(id.as_str());
        self.incoming.remove(id.as_str());
        self.manager.authorize(EXPORT, id, false);
        #[cfg(any(windows, target_os = "macos"))]
        if let Some(lease) = self.bindings.remove(id.as_str()) {
            if let Err(e) = lease.release().await {
                self.last_error = Some(format!("driver_cleanup_failed: {e}"));
            }
        }
    }
    fn attach(&mut self, id: &BusId, offer: Uuid) -> Result<()> {
        ensure!(
            !self.retired.contains(&offer),
            "FORBIDDEN: withdrawn USB offer"
        );
        ensure!(
            self.local.can_import,
            "CAPABILITY_UNAVAILABLE: USB/IP client driver unavailable"
        );
        ensure!(
            !self.imports.contains_key(id.as_str()),
            "CONFLICT: already mounting"
        );
        ensure!(
            !self.native.contains_key(id.as_str()),
            "CONFLICT: previous driver cleanup running"
        );
        let expected = self
            .remote
            .get(id.as_str())
            .and_then(|d| d.instance)
            .context("CAPABILITY_UNAVAILABLE: missing device instance")?;
        self.manager.authorize_device(IMPORT, id, expected);
        self.imports.insert(id.to_string(), offer);
        self.waiting.remove(id.as_str());
        self.last_error = None;
        if fixture_daemon().is_none() {
            let (stop, ended) = oneshot::channel();
            self.native.insert(id.to_string(), (offer, Some(stop)));
            let bus = id.clone();
            let endpoint = self.endpoint;
            let tx = self.completion.clone();
            // Keep this ephemeral endpoint reserved until any late driver
            // cleanup completes, even if the session has already closed.
            let reservation = self.reservation.clone();
            let manager = self.manager.clone();
            tokio::spawn(async move {
                let result = driver_lease(endpoint, &bus, ended, manager).await;
                let _ = tx.send((bus.to_string(), offer, result));
                drop(reservation);
            });
        }
        Ok(())
    }
    async fn command(&mut self, ctx: &FeatureContext, method: &str, p: &Value) -> Result<Value> {
        match method {
            "usb.status" => return Ok(self.status()),
            "usb.refresh" => {
                if fixture_daemon().is_none() && self.export_daemon.is_none() {
                    self.export_daemon =
                        Some(tokio::task::spawn_blocking(platform::acquire_export_daemon).await??);
                }
                self.local = inventory().await?;
                let stale: Vec<_> = self
                    .offers
                    .iter()
                    .filter(|(id, old)| {
                        #[cfg(target_os = "macos")]
                        if let Some(lease) = self.bindings.get(*id) {
                            if self.local.registry_ids.get(*id) != Some(&lease.registry) {
                                return true;
                            }
                        }
                        !self
                            .local
                            .devices
                            .iter()
                            .any(|d| d.bus_id.as_ref() == Some(*id) && old.same_device(d))
                    })
                    .map(|(s, _)| s.clone())
                    .collect();
                for s in stale {
                    self.withdraw(&s.parse()?).await;
                }
                self.publish(ctx).await?;
            }
            "usb.publish" => {
                self.published = p["enabled"].as_bool().context("INVALID_MESSAGE: enabled")?;
                if !self.published {
                    for s in self.offers.keys().cloned().collect::<Vec<_>>() {
                        self.withdraw(&s.parse()?).await;
                    }
                    self.incoming.clear();
                }
                self.publish(ctx).await?;
            }
            _ => {
                let bus = p["bus_id"]
                    .as_str()
                    .context("INVALID_MESSAGE: bus_id")?
                    .parse::<BusId>()?;
                let key = bus.as_str();
                match method {
                    "usb.offer" => {
                        ensure!(
                            self.local.can_export,
                            "CAPABILITY_UNAVAILABLE: USB/IP export driver unavailable"
                        );
                        let mut device = self
                            .local
                            .find(&bus)
                            .context("unknown local device")?
                            .clone();
                        #[cfg(windows)]
                        let new_binding =
                            if fixture_daemon().is_none() && !self.bindings.contains_key(key) {
                                Some(self.local.windows.acquire(&bus).await?)
                            } else {
                                None
                            };
                        #[cfg(target_os = "macos")]
                        let new_binding = if fixture_daemon().is_none() && !self.bindings.contains_key(key) {
                            let registry = *self.local.registry_ids.get(key)
                                .context("CONFLICT: USB device identity unavailable; refresh before sharing")?;
                            let vendor = device.vendor.context("USB vendor ID unavailable")?;
                            let product = device.product.context("USB product ID unavailable")?;
                            Some(macos::Lease::acquire(bus.clone(), vendor, product, registry).await?)
                        } else {
                            None
                        };
                        let exported = exported_devices()
                            .await
                            .context("CAPABILITY_UNAVAILABLE: USB/IP daemon unavailable")?;
                        let descriptor=exported.iter().find(|d|d.bus_id==device.bus_id && d.vendor==device.vendor && d.product==device.product).and_then(|d|d.instance)
                            .context("CAPABILITY_UNAVAILABLE: bind this device with the local USB/IP driver first")?;
                        let known_instance = device.instance == Some(descriptor);
                        #[cfg(any(windows, target_os = "macos"))]
                        let known_instance =
                            known_instance || (device.instance.is_none() && new_binding.is_some());
                        ensure!(
                            known_instance,
                            "CONFLICT: USB device changed; refresh before sharing"
                        );
                        device.instance = Some(descriptor);
                        device.offer = Some(
                            self.offers
                                .get(key)
                                .filter(|d| d.instance == Some(descriptor))
                                .and_then(|d| d.offer)
                                .unwrap_or_else(Uuid::new_v4),
                        );
                        device.response_to = self.incoming.remove(key);
                        self.manager.authorize_device(EXPORT, &bus, descriptor);
                        self.offers.insert(key.into(), device);
                        #[cfg(any(windows, target_os = "macos"))]
                        if let Some(lease) = new_binding {
                            self.bindings.insert(key.into(), lease);
                        }
                        if let Err(e) = self.publish(ctx).await {
                            self.withdraw(&bus).await;
                            return Err(e);
                        }
                    }
                    "usb.unshare" => {
                        self.withdraw(&bus).await;
                        self.publish(ctx).await?;
                    }
                    "usb.decline" => {
                        let id = self.incoming.remove(key).context("unknown request")?;
                        self.send(ctx, Message::Decline { id }).await?;
                    }
                    "usb.mount" => {
                        ensure!(
                            self.local.can_import,
                            "CAPABILITY_UNAVAILABLE: USB/IP client driver unavailable"
                        );
                        let target = self.remote.get(key).context("unknown remote USB device")?;
                        if let Some(selected) = p.get("expected_offer") {
                            ensure!(
                                serde_json::from_value::<Option<Uuid>>(selected.clone())?
                                    == target.offer,
                                "CONFLICT: USB offer changed"
                            );
                        }
                        if let Some(offer) = target.offer {
                            self.attach(&bus, offer)?;
                        } else if !self.waiting.contains_key(key) {
                            let id = Uuid::new_v4();
                            self.send(
                                ctx,
                                Message::Request {
                                    id,
                                    bus: key.into(),
                                },
                            )
                            .await?;
                            self.waiting.insert(
                                key.into(),
                                Request {
                                    id,
                                    device: target.clone(),
                                },
                            );
                        }
                        #[cfg(feature = "interop-tests")]
                        if fixture_daemon().is_some() && self.imports.contains_key(key) {
                            let mut status = self.status();
                            status["test_driver_port"] = json!(self.endpoint.port());
                            return Ok(status);
                        }
                    }
                    "usb.unmount" => {
                        let requested = self.waiting.get(key).map(|r| r.id);
                        let offer = self.imports.get(key).copied();
                        self.stop_import(&bus);
                        if let Some(id) = requested {
                            self.send(
                                ctx,
                                Message::Cancel {
                                    id,
                                    bus: key.into(),
                                },
                            )
                            .await?;
                        }
                        if let Some(offer) = offer {
                            self.send(
                                ctx,
                                Message::Release {
                                    bus: key.into(),
                                    offer,
                                },
                            )
                            .await?;
                        }
                    }
                    _ => bail!("INVALID_MESSAGE: unknown USB operation"),
                }
            }
        }
        Ok(self.status())
    }
    fn update_catalogue(&mut self, devices: Vec<Device>) -> Result<()> {
        ensure!(devices.len() <= 128, "invalid USB catalogue");
        let mut fresh = BTreeMap::new();
        let mut view_only = Vec::new();
        for d in devices {
            ensure!(
                d.name.chars().count() <= 120 && !d.name.chars().any(char::is_control),
                "invalid USB metadata"
            );
            if let Some(key) = &d.bus_id {
                let bus: BusId = key.parse()?;
                ensure!(
                    d.offer.is_none() || d.instance.is_some(),
                    "offered device missing enumeration instance"
                );
                ensure!(
                    fresh.insert(bus.to_string(), d).is_none(),
                    "duplicate USB device"
                );
            } else {
                ensure!(
                    d.offer.is_none() && d.response_to.is_none() && d.instance.is_none(),
                    "invalid view-only device"
                );
                view_only.push(d);
            }
        }
        for (s, token) in self.imports.clone() {
            if !fresh.get(&s).is_some_and(|d| {
                d.offer == Some(token)
                    && self.remote.get(&s).is_some_and(|prev| prev.same_device(d))
            }) {
                self.stop_import(&s.parse()?);
            }
        }
        self.waiting
            .retain(|s, r| fresh.get(s).is_some_and(|d| r.device.same_device(d)));
        self.remote = fresh;
        self.view_only = view_only;
        for s in self.waiting.keys().cloned().collect::<Vec<_>>() {
            let d = &self.remote[&s];
            if let Some(token) = d
                .offer
                .filter(|_| d.response_to == Some(self.waiting[&s].id))
            {
                if self.waiting[&s].device.instance.is_none() {
                    self.waiting.remove(&s);
                    continue;
                }
                if let Err(err) = self.attach(&s.parse()?, token) {
                    self.waiting.remove(&s);
                    self.last_error = Some(err.to_string());
                }
            }
        }
        Ok(())
    }
    async fn message(&mut self, ctx: &FeatureContext, msg: Message) -> Result<()> {
        match msg {
            Message::Catalogue { devices } => self.update_catalogue(devices)?,
            Message::Request { id, bus } => {
                let b: BusId = bus.parse()?;
                if self.local.can_export
                    && self.published
                    && self.local.find(&b).is_some()
                    && self.incoming.len() < 128
                {
                    if let Some(previous) = self.incoming.get(&bus) {
                        if *previous != id {
                            self.send(ctx, Message::Decline { id }).await?;
                        }
                    } else {
                        self.incoming.insert(bus.clone(), id);
                        crate::event(
                            "usb.changed",
                            json!({"sid":ctx.sid,"generation":1,"request":{"request_id":id,"bus_id":bus}}),
                        );
                    }
                } else {
                    self.send(ctx, Message::Decline { id }).await?;
                }
            }
            Message::Cancel { id, bus } => {
                if self.incoming.get(&bus) == Some(&id) {
                    self.incoming.remove(&bus);
                }
            }
            Message::Decline { id } => self.waiting.retain(|_, v| v.id != id),
            Message::Release { bus, offer } => {
                let b: BusId = bus.parse()?;
                if self.offers.get(&bus).and_then(|d| d.offer) == Some(offer) {
                    self.withdraw(&b).await;
                    self.publish(ctx).await?;
                }
            }
        }
        Ok(())
    }
}

/// Both upstream USB/IP clients display an exact source URI under its numbered
/// local "Port NN:" header. Unknown formats or ambiguous ownership never
/// authorize detaching a numbered port.
fn owned_port(listing: &[u8], endpoint: SocketAddr, bus: &BusId) -> Result<Option<u16>> {
    let uri = format!("usbip://{endpoint}/{bus}");
    let mut section = None;
    let mut owned = None;
    for line in std::str::from_utf8(listing)?.lines() {
        let line = line.trim();
        if let Some(header) = line.strip_prefix("Port ") {
            section = header
                .split_once(':')
                .and_then(|(v, _)| v.parse::<u16>().ok());
        } else if let Some((_, source)) = line.split_once("-> ") {
            if source == uri {
                let local = section.context("USB source without a numbered local port")?;
                ensure!(owned.replace(local).is_none(), "ambiguous local USB port");
            }
        }
    }
    Ok(owned)
}
async fn driver_command(exe: &std::path::Path, args: &[String]) -> Result<Vec<u8>> {
    let mut command = tokio::process::Command::new(exe);
    command
        .args(args)
        .env("LC_ALL", "C")
        .kill_on_drop(true)
        .stdin(std::process::Stdio::null());
    #[cfg(target_os = "macos")]
    command.env("USBIPD_STATE_DIR", platform::mac_usbipd_state_dir()?);
    let out = timeout(Duration::from_secs(12), command.output())
        .await
        .context("USB/IP driver timeout")??;
    #[cfg(windows)]
    if !out.status.success() {
        let detail: String = String::from_utf8_lossy(&out.stderr)
            .chars()
            .filter(|c| !c.is_control())
            .take(320)
            .collect();
        bail!("USB/IP driver command failed ({}): {detail}", out.status);
    }
    ensure!(
        out.status.success(),
        "USB/IP driver command failed ({})",
        out.status
    );
    Ok(out.stdout)
}
async fn driver_lease(
    endpoint: SocketAddr,
    bus: &BusId,
    mut stop: oneshot::Receiver<()>,
    manager: Arc<Session>,
) -> Result<()> {
    let exe = tokio::task::spawn_blocking(platform::probe)
        .await??
        .client_tool
        .context("USB/IP driver missing")?;
    let system = platform::System::current()?;
    let argv = Action::Attach {
        loopback: endpoint,
        bus_id: bus.clone(),
    }
    .arguments(system)?;
    let (outcome, canceled) = tokio::select! {biased;
        _=&mut stop=>(Ok(Vec::new()),true),
        res=driver_command(&exe,&argv)=>(res,false),
    };
    if !canceled && outcome.is_ok() {
        let _ = stop.await;
    }
    manager.detach(IMPORT, bus);
    // The kernel normally releases the port when its data socket closes. A CLI
    // may have allocated a port before returning failure or noticing cancellation.
    for attempt in 0..3 {
        let listing = driver_command(&exe, &["port".to_string()]).await?;
        if let Some(port) = owned_port(&listing, endpoint, bus)? {
            let args = Action::Detach { port }.arguments(system)?;
            driver_command(&exe, &args).await?;
        } else if attempt > 0 {
            return outcome.map(|_| ());
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let listing = driver_command(&exe, &["port".to_string()]).await?;
    ensure!(
        owned_port(&listing, endpoint, bus)?.is_none(),
        "local USB port still attached"
    );
    outcome.map(|_| ())
}

fn required_grant(tool: Option<Capability>) -> &'static str {
    match tool {
        Some(Capability::Usb) => "usb",
        // Keep the original desktop USB behavior. A desktop call may not
        // continue after losing view, even if it gets unrelated new scopes.
        _ => "view",
    }
}

pub(super) async fn run(mut ctx: FeatureContext) -> Result<()> {
    let grant = required_grant(ctx.capability);
    let (reservation, listener) = local_listener_pair()?;
    let endpoint = listener.local_addr()?;
    static SHARED: std::sync::OnceLock<MountManager> = std::sync::OnceLock::new();
    let manager = Arc::new(
        SHARED
            .get_or_init(MountManager::default)
            .open_session([], []),
    );
    let (completion, mut outcomes) = mpsc::unbounded_channel();
    let stream = ctx.byte_stream("rd.usb.data.v1").await?;
    let transport = link::serve(
        manager.clone(),
        stream,
        if ctx.host {
            link::Mode::Server
        } else {
            link::Mode::Client
        },
        listener,
        daemon(),
        |err| eprintln!("USB/IP stream: {err}"),
    );
    tokio::pin!(transport);
    let mut state = Usb::new(manager, endpoint, completion, reservation);
    // Inventory is read only when the local UI explicitly opens or refreshes it.
    loop {
        ensure!(
            ctx.grants.borrow_and_update().iter().any(|s| s == grant),
            "session revoked"
        );
        tokio::select! {
            biased;
            result=ctx.grants.changed()=>{result?;continue;}
            result=&mut transport=>return result.map_err(Into::into),
            Some((bus,token,result))=outcomes.recv()=>{
                state.driver_done(&bus,token,result)?;
            }
            req=ctx.commands.recv()=>{
                let Some(req)=req else{return Ok(())};
                let query=req.method=="usb.status";
                let result=state.command(&ctx,&req.method,&req.params).await;
                let _=req.reply.send(result);
                if query {continue;}
            }
            raw=ctx.pc.recv_text(ctx.label,Duration::from_secs(3600))=>{
                let raw=raw?;
                ensure!(raw.len()<=64*1024,"USB control message too large");
                state.message(&ctx,serde_json::from_str(&raw)?).await?;
            }
        }
        crate::event("usb.changed", json!({"sid":ctx.sid,"generation":1}));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usb_uses_the_signed_scope_of_its_session_kind() {
        assert_eq!(required_grant(Some(Capability::Usb)), "usb");
        assert_eq!(required_grant(None), "view");
    }

    #[tokio::test]
    async fn cloned_tokio_listener_keeps_idle_accept_nonblocking() {
        let (_reservation, listener) = local_listener_pair().unwrap();
        let endpoint = listener.local_addr().unwrap();
        let client = std::net::TcpStream::connect(endpoint).unwrap();
        let (accepted, _) = listener.accept().await.unwrap();
        drop((client, accepted));

        let listener = listener.into_std().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let accept_thread = std::thread::spawn(move || {
            tx.send(listener.accept()).unwrap();
        });
        match rx.recv_timeout(Duration::from_secs(1)) {
            Ok(Err(error)) => assert_eq!(error.kind(), std::io::ErrorKind::WouldBlock),
            Ok(Ok(_)) => panic!("idle listener accepted an unexpected second client"),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                // Release an erroneously blocking accept before failing so the
                // regression itself cannot strand a test thread.
                let _unblocker = std::net::TcpStream::connect(endpoint).unwrap();
                let result = rx.recv_timeout(Duration::from_secs(1)).unwrap();
                accept_thread.join().unwrap();
                panic!("idle listener accept blocked instead of returning WouldBlock: {result:?}");
            }
            Err(error) => panic!("accept probe stopped unexpectedly: {error}"),
        }
        accept_thread.join().unwrap();
    }

    fn state() -> Usb {
        let listener = Arc::new(std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap());
        let (tx, _) = mpsc::unbounded_channel();
        Usb::new(
            Arc::new(MountManager::default().open_session([], [])),
            listener.local_addr().unwrap(),
            tx,
            listener,
        )
    }
    fn dev(id: Option<&str>) -> Device {
        Device {
            name: "USB fixture".into(),
            bus_id: id.map(str::to_owned),
            vendor: Some(7),
            product: Some(9),
            instance: id.map(|_| [1, 8, 7, 9, 1]),
            offer: None,
            response_to: None,
        }
    }

    #[test]
    fn catalogues_do_not_authorize_mounts_and_read_only_devices_have_no_driver_address() {
        let mut usb = state();
        usb.local.can_import = true;
        let read_only = dev(None);
        usb.local.devices = vec![read_only.clone()];
        assert!(usb.catalogue().is_empty());
        usb.published = true;
        assert_eq!(usb.catalogue().len(), 1);
        usb.update_catalogue(usb.catalogue()).unwrap();
        assert_eq!(usb.status()["remote"][0]["bus_id"], Value::Null);
        assert!(usb.remote.is_empty() && usb.imports.is_empty());
        let mut bus = dev(Some("1-2"));
        bus.offer = Some(Uuid::new_v4());
        usb.update_catalogue(vec![bus.clone()]).unwrap();
        assert!(usb.native.is_empty() && usb.imports.is_empty());
        let pending = Uuid::new_v4();
        usb.waiting.insert(
            "1-2".into(),
            Request {
                id: pending,
                device: bus.clone(),
            },
        );
        bus.response_to = Some(Uuid::new_v4());
        usb.update_catalogue(vec![bus.clone()]).unwrap();
        assert!(usb.imports.is_empty() && usb.native.is_empty());
        bus.response_to = Some(pending);
        bus.instance = Some([1, 22, 7, 9, 1]);
        usb.update_catalogue(vec![bus]).unwrap();
        assert!(usb.waiting.is_empty() && usb.native.is_empty());
        let mut bad = read_only;
        bad.offer = Some(Uuid::new_v4());
        assert!(usb.update_catalogue(vec![bad]).is_err());
    }
    #[test]
    fn failed_driver_attempt_can_be_retried_but_an_explicit_withdrawal_retires_the_offer() {
        let mut usb = state();
        let offer = Uuid::new_v4();
        let id: BusId = "1-3".parse().unwrap();
        usb.imports.insert(id.to_string(), offer);
        let (stop, _) = oneshot::channel();
        usb.native.insert(id.to_string(), (offer, Some(stop)));
        usb.driver_done(id.as_str(), Uuid::new_v4(), Err(anyhow::anyhow!("stale")))
            .unwrap();
        assert!(usb.imports.contains_key(id.as_str()));
        usb.driver_done(id.as_str(), offer, Err(anyhow::anyhow!("driver failed")))
            .unwrap();
        assert!(usb.imports.is_empty() && usb.native.is_empty() && !usb.retired.contains(&offer));
        assert!(usb
            .last_error
            .as_deref()
            .unwrap()
            .contains("driver_attach_failed"));
        usb.last_error = None;
        usb.imports.insert(id.to_string(), offer);
        usb.stop_import(&id);
        assert!(usb
            .attach(&id, offer)
            .unwrap_err()
            .to_string()
            .contains("withdrawn"));
    }
    #[test]
    fn only_detach_the_virtual_port_with_this_exact_ephemeral_endpoint_and_bus() {
        let id = "1-2".parse().unwrap();
        let addr = "127.0.0.1:49303".parse().unwrap();
        let listing=b"Port 00: device in use\n  2-1 -> usbip://127.0.0.1:49303/1-20\nPort 01: device in use\n   -> usbip://127.0.0.1:49304/1-2\nPort 03: device in use\r\n           -> usbip://127.0.0.1:49303/1-2\r\n";
        assert_eq!(owned_port(listing, addr, &id).unwrap(), Some(3));
        assert_eq!(
            owned_port(listing, addr, &"1-22".parse().unwrap()).unwrap(),
            None
        );
        assert!(owned_port(&[&listing[..], &listing[..]].concat(), addr, &id).is_err());
    }
}
