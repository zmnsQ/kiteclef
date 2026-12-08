//! Optional peer services. Each service has its own authenticated SCTP channels,
//! bounded queue and session lifetime; blocked device I/O cannot stall video.
use anyhow::{anyhow, Context, Result};
use rd_rtc::RtcEngine;

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, DuplexStream},
    sync::{mpsc, watch},
    task::JoinSet,
};
use uuid::Uuid;

pub(super) struct Grants {
    pub(super) pad_reports: bool,
    values: watch::Sender<Vec<String>>,
    file_epoch: Arc<AtomicU32>,
    input_epoch: Arc<AtomicU32>,
}
impl Grants {
    pub(super) fn new(initial: Vec<String>) -> Self {
        Self {
            values: watch::channel(initial).0,
            pad_reports: false,
            file_epoch: Arc::new(AtomicU32::new(0)),
            input_epoch: Arc::new(AtomicU32::new(0)),
        }
    }
    pub(super) fn update(&self, scopes: Vec<String>, file: u32, input: u32) {
        self.file_epoch.store(file, Ordering::Release);
        self.input_epoch.store(input, Ordering::Release);
        self.values.send_replace(scopes);
    }
}

mod avinput;
mod files;
mod ports;
mod seamless;
mod terminal;
mod usb;
pub(super) use seamless::local_background_apps;
pub(crate) use terminal::Registry as TerminalRegistry;
pub(super) use usb::devices as usb_devices;

type FeatureCommand = crate::Request;

pub(super) fn family(method: &str) -> Option<&'static str> {
    match method.split_once('.')?.0 {
        "fs" => Some("files"),
        "ports" => Some("ports"),
        "mic" | "gamepad" => Some("avinput"),
        "usb" => Some("usb"),
        "terminal" => Some("rd.term.v1"),
        "seamless" => Some("rd.seamless.v1"),
        _ => None,
    }
}

pub(super) fn channels(feature: &str) -> &'static [&'static str] {
    match feature {
        "files" => &["rd.fs.v1", "rd.fs.data.v1"],
        "ports" => &["rd.ports.v1", "rd.ports.data.v1"],
        "avinput" => &["rd.avinput.v1", "rd.mic.v1", "rd.gamepad.v1"],
        "usb" => &["rd.usb.v1", "rd.usb.data.v1"],
        "rd.term.v1" => &["rd.term.v1"],
        "rd.seamless.v1" => &["rd.seamless.v1"],
        _ => &[],
    }
}

struct FeatureContext {
    capture_owner: Option<mpsc::Sender<()>>,
    sid: Uuid,
    peer: Uuid,
    host: bool,
    root: PathBuf,
    terminal_registry: Arc<TerminalRegistry>,
    peer_key_version: u32,
    persistent_peer: bool,
    account_capability: bool,
    pub background: Arc<AtomicBool>,
    capability: Option<crate::capability::Capability>,
    pad_reports: bool,
    gamepad_auto: watch::Receiver<bool>,
    resources: Option<crate::capability::GrantStore>,
    grants: watch::Receiver<Vec<String>>,
    file_epoch: Arc<AtomicU32>,
    input_epoch: Arc<AtomicU32>,
    commands: mpsc::Receiver<FeatureCommand>,
    pc: Arc<RtcEngine>,
    label: &'static str,
    streams: Mutex<JoinSet<Result<()>>>,
}
impl FeatureContext {
    /// Connect a yamux byte stream to ordered SCTP messages. Each half awaits
    /// downstream backpressure. Dropping the owning actor aborts both halves.
    async fn byte_stream(&self, label: &'static str) -> Result<DuplexStream> {
        let (app, wire) = tokio::io::duplex(128 * 1024);
        let (mut read, mut write) = tokio::io::split(wire);
        let pc = self.pc.clone();
        self.streams
            .lock()
            .expect("feature streams")
            .spawn(async move {
                let send = async {
                    let mut data = [0u8; 12 * 1024];
                    loop {
                        let n = read.read(&mut data).await?;
                        if n == 0 {
                            return Ok(());
                        }
                        #[cfg(feature = "interop-tests")]
                        if label == "rd.usb.data.v1" {
                            eprintln!("USB interop: byte stream TX {n} bytes");
                        }
                        pc.send_binary(label, &data[..n]).await?;
                    }
                };
                let receive = async {
                    loop {
                        let data = pc.recv_binary(label, Duration::from_secs(3600)).await?;
                        anyhow::ensure!(
                            !data.is_empty() && data.len() <= 12 * 1024,
                            "invalid stream packet"
                        );
                        #[cfg(feature = "interop-tests")]
                        if label == "rd.usb.data.v1" {
                            eprintln!("USB interop: byte stream RX {} bytes", data.len());
                        }
                        write.write_all(&data).await?;
                    }
                };
                tokio::select! {r=send =>r, r=receive =>r}
            });
        Ok(app)
    }
}

pub(super) struct Features {
    commands: HashMap<String, mpsc::Sender<FeatureCommand>>,
    _tasks: JoinSet<()>,
}
impl Features {
    pub(super) fn launch(
        pc: Arc<RtcEngine>,
        opts: &crate::session::Options,
        names: &[String],
        grants: &Grants,
    ) -> Self {
        let host = opts.host;
        let mut jobs = Self {
            commands: HashMap::new(),
            _tasks: JoinSet::new(),
        };
        for name in names {
            let labels = channels(name);
            if labels.is_empty() {
                continue;
            }
            let (tx, rx) = mpsc::channel(24);
            let ctx = FeatureContext {
                capture_owner: (name == "rd.seamless.v1" && host)
                    .then(|| opts.capture_owner.clone()),
                sid: opts.sid,
                peer: opts.peer,
                host,
                root: opts.root.clone(),
                terminal_registry: opts.login.terminal_registry.clone(),
                peer_key_version: opts.version,
                persistent_peer: opts.persistent_peer,
                pad_reports: grants.pad_reports,
                gamepad_auto: opts.login.gamepad_auto.subscribe(),
                account_capability: opts.persistent_peer && opts.capability.is_some(),
                background: opts.background.clone(),
                capability: opts.capability,
                resources: opts
                    .login
                    .incoming_file
                    .as_deref()
                    .filter(|_| opts.persistent_peer && opts.capability.is_some() && opts.host)
                    .map(|path| crate::capability::GrantStore::new(path, opts.peer, &opts.public)),
                grants: grants.values.subscribe(),
                file_epoch: grants.file_epoch.clone(),
                input_epoch: grants.input_epoch.clone(),
                commands: rx,
                pc: pc.clone(),
                label: labels[0],
                streams: Mutex::new(JoinSet::new()),
            };
            jobs.commands.insert(name.clone(), tx);
            let name = name.clone();
            jobs._tasks.spawn(async move {
                let result = async {
                    for &label in labels {
                        if !host {
                            ctx.pc.create_extension_channel(label).await?;
                        }
                        ctx.pc
                            .wait_channel_open(label)
                            .await
                            .with_context(|| format!("opening {label}"))?;
                    }
                    match name.as_str() {
                        "files" => files::run(ctx).await,
                        "ports" => ports::run(ctx).await,
                        "avinput" => avinput::run(ctx).await,
                        "usb" => usb::run(ctx).await,
                        "rd.term.v1" => terminal::run(ctx).await,
                        "rd.seamless.v1" => seamless::run(ctx).await,
                        _ => Ok(()),
                    }
                }
                .await;
                if let Err(error) = result {
                    eprintln!("session extension {name} stopped: {error:#}");
                }
            });
        }
        jobs
    }
    pub(super) fn dispatch(&self, command: FeatureCommand) {
        let Some(tx) = family(&command.method).and_then(|f| self.commands.get(f)) else {
            let _ = command.reply.send(Err(anyhow!(
                "CAPABILITY_UNAVAILABLE: peer does not support extension"
            )));
            return;
        };
        if let Err(error) = tx.try_send(command) {
            let (req, msg) = match error {
                mpsc::error::TrySendError::Closed(req) => {
                    (req, "CAPABILITY_UNAVAILABLE: extension closed")
                }
                mpsc::error::TrySendError::Full(req) => (req, "CONFLICT: extension busy"),
            };
            let _ = req.reply.send(Err(anyhow!(msg)));
        }
    }
}
