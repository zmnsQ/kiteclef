//! An opt-in numeric Dock label; no notification content, input or UI capture.
use std::{
    collections::BTreeMap,
    ffi::{c_char, CString},
    sync::mpsc::{self, Receiver, SyncSender},
    time::{Duration, Instant},
};

type Target = (String, u64, u32, String); // opaque window id, current lease, live pid, exact bundle
type Values = BTreeMap<String, u32>;
pub(super) struct Probe {
    done: Option<Receiver<(Vec<Target>, Values)>>,
    next: Instant,
    sampled_at: Option<Instant>,
    targets: Vec<Target>,
    values: Values,
}
impl Default for Probe {
    fn default() -> Self {
        Self {
            done: None,
            next: Instant::now(),
            sampled_at: None,
            targets: Vec::new(),
            values: Values::new(),
        }
    }
}
impl Probe {
    pub(super) fn observe(&mut self, targets: Vec<Target>) -> &Values {
        if self.targets != targets {
            self.values.clear();
            self.targets = targets;
            self.next = Instant::now();
        }
        if let Some(done) = &self.done {
            match done.try_recv() {
                Ok((sampled, values)) => {
                    if sampled == self.targets {
                        self.values = values;
                        self.sampled_at = Some(Instant::now());
                    }
                    self.done = None;
                }
                Err(mpsc::TryRecvError::Disconnected) => {
                    self.values.clear();
                    self.done = None;
                }
                Err(mpsc::TryRecvError::Empty) => {}
            }
        }
        if self.done.is_none() && !self.targets.is_empty() && Instant::now() >= self.next {
            let (tx, rx) = mpsc::sync_channel(1);
            let targets = self.targets.clone();
            if std::thread::Builder::new()
                .name("rd-shared-dock-badge".into())
                .spawn(move || sample(targets, tx))
                .is_ok()
            {
                self.done = Some(rx);
            } else {
                self.values.clear();
            }
            self.next = Instant::now() + Duration::from_secs(3);
        }
        if self
            .sampled_at
            .is_some_and(|at| at.elapsed() >= Duration::from_secs(6))
        {
            self.values.clear();
            self.sampled_at = None;
        }
        &self.values
    }
}
extern "C" {
    fn rd_mac_dock_count(pid: u32, bundle: *const c_char) -> i32;
}
fn sample(targets: Vec<Target>, done: SyncSender<(Vec<Target>, Values)>) {
    let mut counts = BTreeMap::new();
    let mut values = Values::new();
    for (id, _, pid, bundle) in &targets {
        let n = *counts.entry((*pid, bundle)).or_insert_with(|| {
            CString::new(bundle.as_str())
                .ok()
                .map_or(-1, |b| unsafe { rd_mac_dock_count(*pid, b.as_ptr()) })
        });
        if let Ok(n) = u32::try_from(n) {
            values.insert(id.clone(), n);
        }
    }
    let _ = done.try_send((targets, values));
}
