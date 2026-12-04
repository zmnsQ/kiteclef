//! Import/export bridges for an already authenticated stream. Each USB/IP
//! connection (including a list request) gets a distinct ordered byte stream.
use crate::wire::{BusId, Management};
use crate::{
    invalid,
    urb::{Transfer, Urb},
};
use std::{
    collections::HashMap,
    future::{ready, Future},
    io,
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncWrite, BufReader},
    net::TcpStream,
    sync::watch,
};

const HANDSHAKE: Duration = Duration::from_secs(10);
const MAX_PENDING: usize = 4096;

/// Bus and device number identify the current USB enumeration instance. The
/// descriptor fields additionally bind the user's choice to its device type.
pub type DeviceInstance = [u32; 5];
pub fn instance(d: &crate::wire::Device) -> DeviceInstance {
    [
        d.bus_num,
        d.dev_num,
        u32::from(d.vendor),
        u32::from(d.product),
        u32::from(d.bcd_device),
    ]
}
type Grants = HashMap<BusId, Option<DeviceInstance>>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Mapping {
    LocalToRemote,
    RemoteToLocal,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    Negotiating,
    Attached,
    Detaching,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Mount {
    pub direction: Mapping,
    pub bus_id: BusId,
    pub state: State,
}

#[derive(Default)]
struct Registry {
    next: u64,
    active: HashMap<(Mapping, BusId, u64), Entry>,
}
struct Entry {
    owner: u64,
    state: State,
    stop: watch::Sender<bool>,
}

/// Create once per host so a physical USB device can only be exported once.
#[derive(Default, Clone)]
pub struct MountManager(Arc<Mutex<Registry>>);
impl MountManager {
    /// Both allowlists are selected locally for this specific authenticated peer session.
    pub fn open_session(
        &self,
        exports: impl IntoIterator<Item = BusId>,
        imports: impl IntoIterator<Item = BusId>,
    ) -> Session {
        let mut reg = self.0.lock().unwrap();
        reg.next = reg
            .next
            .checked_add(1)
            .expect("session identifier exhausted");
        let (stop, _) = watch::channel(false);
        Session {
            registry: self.clone(),
            owner: reg.next,
            exports: Mutex::new(exports.into_iter().map(|id| (id, None)).collect()),
            imports: Mutex::new(imports.into_iter().map(|id| (id, None)).collect()),
            stop,
        }
    }
}

pub struct Session {
    registry: MountManager,
    owner: u64,
    exports: Mutex<Grants>,
    imports: Mutex<Grants>,
    stop: watch::Sender<bool>,
}

struct Lease {
    registry: MountManager,
    key: (Mapping, BusId, u64),
    stop: watch::Receiver<bool>,
    expected: Option<DeviceInstance>,
}
impl Drop for Lease {
    fn drop(&mut self) {
        self.registry.0.lock().unwrap().active.remove(&self.key);
    }
}
impl Lease {
    fn attached(&self) -> io::Result<()> {
        let mut reg = self.registry.0.lock().unwrap();
        let entry = reg
            .active
            .get_mut(&self.key)
            .expect("lease owns registry entry");
        if entry.state != State::Negotiating {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "USB detach requested",
            ));
        }
        entry.state = State::Attached;
        Ok(())
    }
}
impl Session {
    fn permissions(&self, direction: Mapping) -> &Mutex<Grants> {
        match direction {
            Mapping::LocalToRemote => &self.exports,
            Mapping::RemoteToLocal => &self.imports,
        }
    }

    /// Locally approved bus IDs are scoped to this peer session. Withdrawing
    /// a grant cancels its live stream and prevents the same importer reopening it.
    pub fn authorize(&self, direction: Mapping, bus_id: &BusId, enabled: bool) {
        if enabled {
            self.grant(direction, bus_id, None);
        } else {
            self.detach(direction, bus_id);
        }
    }

    pub fn authorize_device(&self, direction: Mapping, bus_id: &BusId, device: DeviceInstance) {
        self.grant(direction, bus_id, Some(device));
    }
    fn grant(&self, dir: Mapping, id: &BusId, expected: Option<DeviceInstance>) {
        let mut reg = self.registry.0.lock().unwrap();
        if *self.stop.borrow() {
            return;
        }
        let mut grants = self.permissions(dir).lock().unwrap();
        let old = grants.insert(id.clone(), expected);
        if old.is_some_and(|previous| previous != expected) {
            if let Some(entry) = reg
                .active
                .get_mut(&self.key(dir, id))
                .filter(|e| e.owner == self.owner)
            {
                entry.state = State::Detaching;
                entry.stop.send_replace(true);
            }
        }
    }

    fn key(&self, dir: Mapping, id: &BusId) -> (Mapping, BusId, u64) {
        (
            dir,
            id.clone(),
            if dir == Mapping::LocalToRemote {
                0
            } else {
                self.owner
            },
        )
    }

    fn acquire(&self, dir: Mapping, id: &BusId) -> Option<Lease> {
        let key = self.key(dir, id);
        let mut reg = self.registry.0.lock().unwrap();
        let expected = *self.permissions(dir).lock().unwrap().get(id)?;
        if *self.stop.borrow() || reg.active.contains_key(&key) {
            return None;
        }
        let (stop, rx) = watch::channel(false);
        reg.active.insert(
            key.clone(),
            Entry {
                owner: self.owner,
                state: State::Negotiating,
                stop,
            },
        );
        Some(Lease {
            registry: self.registry.clone(),
            key,
            stop: rx,
            expected,
        })
    }

    pub(crate) fn disconnect_signal(&self) -> watch::Receiver<bool> {
        self.stop.subscribe()
    }

    pub fn mounts(&self) -> Vec<Mount> {
        self.registry
            .0
            .lock()
            .unwrap()
            .active
            .iter()
            .filter(|(_, e)| e.owner == self.owner)
            .map(|((dir, id, _), e)| Mount {
                direction: *dir,
                bus_id: id.clone(),
                state: e.state,
            })
            .collect()
    }

    /// Cancel a pending or active import. Closing the driver socket triggers VHCI teardown.
    pub fn detach(&self, dir: Mapping, id: &BusId) -> bool {
        let mut reg = self.registry.0.lock().unwrap();
        self.permissions(dir).lock().unwrap().remove(id);
        if let Some(entry) = reg
            .active
            .get_mut(&self.key(dir, id))
            .filter(|e| e.owner == self.owner)
        {
            entry.state = State::Detaching;
            entry.stop.send_replace(true);
            true
        } else {
            false
        }
    }

    /// Revoke both directions, including channels still waiting for their first header.
    pub fn disconnect(&self) {
        self.stop.send_replace(true);
        for entry in self
            .registry
            .0
            .lock()
            .unwrap()
            .active
            .values_mut()
            .filter(|e| e.owner == self.owner)
        {
            entry.state = State::Detaching;
            entry.stop.send_replace(true);
        }
    }

    /// The peer requests access to a local usbipd. Only the application supplies the
    /// loopback daemon address. No listener or network socket is opened for rejected imports.
    pub async fn export<S: AsyncRead + AsyncWrite + Unpin>(
        &self,
        peer: S,
        daemon: SocketAddr,
    ) -> io::Result<()> {
        loopback(daemon)?;
        #[cfg(feature = "interop-tests")]
        eprintln!("USB interop: connecting to local export daemon {daemon}");
        let backend = async {
            let socket = TcpStream::connect(daemon).await?;
            #[cfg(feature = "interop-tests")]
            eprintln!("USB interop: connected to local export daemon {daemon}");
            Ok(socket)
        };
        self.bridge(peer, backend, Mapping::LocalToRemote, Some(daemon))
            .await
    }

    /// Serve a connected local kernel/usbip CLI socket using one authenticated peer stream.
    pub async fn import<S: AsyncRead + AsyncWrite + Unpin>(
        &self,
        driver: TcpStream,
        peer: S,
    ) -> io::Result<()> {
        loopback(driver.local_addr()?)?;
        loopback(driver.peer_addr()?)?;
        #[cfg(feature = "interop-tests")]
        eprintln!("USB interop: local importer bridge started");
        self.bridge(driver, ready(Ok(peer)), Mapping::RemoteToLocal, None)
            .await
    }

    async fn bridge<A, B, F>(
        &self,
        mut front: A,
        connect: F,
        dir: Mapping,
        check: Option<SocketAddr>,
    ) -> io::Result<()>
    where
        A: AsyncRead + AsyncWrite + Unpin,
        B: AsyncRead + AsyncWrite + Unpin,
        F: Future<Output = io::Result<B>>,
    {
        let request = async {
            #[cfg(feature = "interop-tests")]
            eprintln!("USB interop: waiting for USB/IP management header");
            let management = deadline(Management::read(&mut front)).await?;
            #[cfg(feature = "interop-tests")]
            eprintln!("USB interop: received USB/IP management request: {management:?}");
            match management {
                Management::List => {
                    deadline(async {
                        let allowed = self.permissions(dir).lock().unwrap().clone();
                        let reply = if allowed.is_empty() {
                            Management::Devices(Vec::new())
                        } else {
                            let mut back = connect.await?;
                            Management::List.write(&mut back).await?;
                            match Management::read(&mut back).await? {
                                Management::Devices(mut list) => {
                                    let current = self.permissions(dir).lock().unwrap();
                                    list.retain(|item| {
                                        let device = &item.device;
                                        let grant = allowed.get(&device.bus_id);
                                        grant.is_some_and(|expected| {
                                            expected.is_none_or(|v| v == instance(device))
                                        }) && current.get(&device.bus_id) == grant
                                    });
                                    Management::Devices(list)
                                }
                                error @ Management::ListError(_) => error,
                                _ => return Err(invalid("invalid device list reply")),
                            }
                        };
                        reply.write(&mut front).await
                    })
                    .await
                }
                Management::Import(id) => {
                    #[cfg(feature = "interop-tests")]
                    eprintln!("USB interop: import negotiation for {id}");
                    let Some(lease) = self.acquire(dir, &id) else {
                        return deadline(Management::ImportError(1).write(&mut front)).await;
                    };
                    let mut revoked = lease.stop.clone();
                    let run = async {
                        let negotiated = deadline(async {
                            // Check the live enumeration before claiming a device. Reread the
                            // actual import reply below as unplugging can race this query.
                            if let (Some(addr), Some(expected)) = (check, lease.expected) {
                                let mut probe = TcpStream::connect(addr).await?;
                                Management::List.write(&mut probe).await?;
                                let Management::Devices(list) =
                                    Management::read(&mut probe).await?
                                else {
                                    return Err(invalid("USB enumeration unavailable"));
                                };
                                if !list.iter().any(|d| {
                                    d.device.bus_id == id && instance(&d.device) == expected
                                }) {
                                    Management::ImportError(1).write(&mut front).await?;
                                    return Ok(None);
                                }
                            }
                            let mut back = connect.await?;
                            #[cfg(feature = "interop-tests")]
                            eprintln!("USB interop: import connection ready on {dir:?}");
                            Management::Import(id.clone()).write(&mut back).await?;
                            let reply = Management::read(&mut back).await?;
                            #[cfg(feature = "interop-tests")]
                            eprintln!("USB interop: received backend import response");
                            let devid = match &reply {
                                Management::Imported(d)
                                    if d.bus_id == id
                                        && d.bus_num <= 65535
                                        && d.dev_num <= 65535
                                        && lease
                                            .expected
                                            .is_none_or(|expected| expected == instance(d)) =>
                                {
                                    lease.attached()?;
                                    Some((d.bus_num << 16) | d.dev_num)
                                }
                                Management::ImportError(_) => None,
                                _ => {
                                    return Err(invalid(
                                        "invalid import reply or mismatched device",
                                    ))
                                }
                            };
                            reply.write(&mut front).await?;
                            #[cfg(feature = "interop-tests")]
                            eprintln!("USB interop: forwarded import response to driver");
                            Ok(devid.map(|id| (back, id)))
                        })
                        .await?;
                        if let Some((back, devid)) = negotiated {
                            forward(front, back, devid).await?;
                        }
                        Ok(())
                    };
                    tokio::select! {
                        biased;
                        _ = revoked.wait_for(|v| *v) => Ok(()),
                        result = run => result,
                    }
                }
                _ => Err(invalid("expected a USB/IP management request")),
            }
        };
        let mut ended = self.stop.subscribe();
        tokio::select! {
            biased;
            _ = ended.wait_for(|v| *v) => Ok(()),
            result = request => result,
        }
    }
}

pub(crate) fn loopback(addr: SocketAddr) -> io::Result<()> {
    if !addr.ip().is_loopback() {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "local USB/IP backend must use loopback",
        ));
    }
    Ok(())
}
async fn deadline<T>(job: impl Future<Output = io::Result<T>>) -> io::Result<T> {
    tokio::time::timeout(HANDSHAKE, job)
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "USB/IP negotiation timed out"))?
}

enum Pending {
    Submit(Transfer, Vec<(u32, u32)>),
    Unlink(u32),
}
async fn forward<A: AsyncRead + AsyncWrite + Unpin, B: AsyncRead + AsyncWrite + Unpin>(
    front: A,
    back: B,
    devid: u32,
) -> io::Result<()> {
    let (fr, mut fw) = tokio::io::split(front);
    let (br, mut bw) = tokio::io::split(back);
    let mut fr = BufReader::new(fr);
    let mut br = BufReader::new(br);
    let pending = Mutex::new(HashMap::new());
    let requests = async {
        while !fr.fill_buf().await?.is_empty() {
            let request = Urb::read(&mut fr, |_| None).await?;
            let (seq, entry) = match &request {
                Urb::Submit {
                    seq,
                    device_id,
                    transfer,
                    iso,
                    ..
                } if *device_id == devid => (
                    *seq,
                    Pending::Submit(
                        *transfer,
                        iso.iter().flatten().map(|p| (p.offset, p.length)).collect(),
                    ),
                ),
                Urb::Unlink {
                    seq,
                    device_id,
                    target,
                } if *device_id == devid => (*seq, Pending::Unlink(*target)),
                _ => return Err(invalid("unexpected USB/IP request or device ID")),
            };
            {
                let mut guard = pending.lock().unwrap();
                if guard.len() >= MAX_PENDING || guard.insert(seq, entry).is_some() {
                    return Err(invalid("too many or duplicate pending USB requests"));
                }
            }
            request.write(&mut bw).await?;
        }
        Ok(())
    };
    let replies = async {
        while !br.fill_buf().await?.is_empty() {
            let reply = Urb::read(&mut br, |seq| match pending.lock().unwrap().get(&seq) {
                Some(Pending::Submit(t, _)) => Some(*t),
                _ => None,
            })
            .await?;
            {
                let mut guard = pending.lock().unwrap();
                match reply {
                    Urb::Returned {
                        seq,
                        ref iso,
                        actual,
                        ..
                    } => {
                        let Some(Pending::Submit(_, requested)) = guard.remove(&seq) else {
                            return Err(invalid("unsolicited submit reply"));
                        };
                        let packets = iso.as_deref().unwrap_or_default();
                        if packets.iter().map(|p| (p.offset, p.length)).ne(requested)
                            || (!packets.is_empty()
                                && packets.iter().map(|p| u64::from(p.actual)).sum::<u64>()
                                    != u64::from(actual))
                        {
                            return Err(invalid("ISO reply does not match the submitted transfer"));
                        }
                    }
                    Urb::Unlinked { seq, status } => {
                        let Some(Pending::Unlink(target)) = guard.remove(&seq) else {
                            return Err(invalid("unsolicited unlink reply"));
                        };
                        // Linux returns -ECONNRESET for an URB which was actually cancelled.
                        if status == -104 && matches!(guard.get(&target), Some(Pending::Submit(..)))
                        {
                            guard.remove(&target);
                        }
                    }
                    _ => return Err(invalid("unexpected USB/IP reply")),
                }
            }
            reply.write(&mut fw).await?;
        }
        Ok(())
    };
    // Closing either side must terminate both reads even when the device is idle.
    tokio::select! {
        result = requests => result,
        result = replies => result,
    }
}

#[cfg(test)]
mod authorization_tests {
    use super::*;
    use crate::wire::Device;

    fn device(id: &BusId, num: u32) -> Device {
        Device {
            path: b"/fixture".to_vec(),
            bus_id: id.clone(),
            bus_num: 1,
            dev_num: num,
            speed: 2,
            vendor: 12,
            product: 23,
            bcd_device: 1,
            class: 0,
            subclass: 0,
            protocol: 0,
            configuration: 1,
            configurations: 1,
            interfaces: 0,
        }
    }
    #[test]
    fn withdraw_denies_reopen_and_never_affects_another_session_or_bus() {
        let manager = MountManager::default();
        let a = manager.open_session([], []);
        let b = manager.open_session([], []);
        let usb: BusId = "1-12".parse().unwrap();
        let other: BusId = "1-13".parse().unwrap();
        let dir = Mapping::LocalToRemote;
        let token = instance(&device(&usb, 4));
        a.authorize_device(dir, &usb, token);
        assert!(a.acquire(dir, &other).is_none() && b.acquire(dir, &usb).is_none());
        let first = a.acquire(dir, &usb).unwrap();
        assert_eq!(first.expected, Some(token));
        b.authorize_device(dir, &usb, token);
        assert!(b.acquire(dir, &usb).is_none());
        assert!(!b.detach(dir, &usb));
        assert!(!*first.stop.borrow());
        assert!(a.detach(dir, &usb));
        assert!(*first.stop.borrow());
        drop(first);
        assert!(a.acquire(dir, &usb).is_none());
        a.disconnect();
        a.authorize_device(dir, &usb, token);
        assert!(a.acquire(dir, &usb).is_none());
        b.authorize_device(dir, &usb, token);
        assert!(b.acquire(dir, &usb).is_some());
    }
    #[tokio::test]
    async fn imported_descriptor_must_match_the_specific_approved_usb_instance() {
        let session = MountManager::default().open_session([], []);
        let bus: BusId = "1-1".parse().unwrap();
        let expected = device(&bus, 22);
        session.authorize_device(Mapping::LocalToRemote, &bus, instance(&expected));
        let (mut frontend, bridge) = tokio::io::duplex(2048);
        let (backend, mut daemon) = tokio::io::duplex(2048);
        let result = tokio::join!(
            session.bridge(bridge, ready(Ok(backend)), Mapping::LocalToRemote, None),
            async {
                Management::Import(bus.clone())
                    .write(&mut frontend)
                    .await
                    .unwrap();
                assert!(matches!(
                    Management::read(&mut daemon).await.unwrap(),
                    Management::Import(_)
                ));
                Management::Imported(device(&bus, 23))
                    .write(&mut daemon)
                    .await
                    .unwrap();
                assert!(Management::read(&mut frontend).await.is_err());
            }
        );
        assert!(result.0.is_err());
        assert!(session.mounts().is_empty());
    }
}
