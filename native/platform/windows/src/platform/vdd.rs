use super::{
    display::{self, outputs, Topology},
    pnp,
};
use anyhow::{ensure, Context, Result};
use rd_platform::{transaction::Journal, Config, DisplaySystem, RestoreGuard};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::{
    fs,
    io::{self, BufRead, BufReader, Read, Write},
    os::windows::fs::OpenOptionsExt,
    path::Path,
    process::{Command, Stdio},
    sync::mpsc::{self, Receiver, RecvTimeoutError},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use windows::{
    core::w,
    Win32::{
        Devices::Display::*,
        Foundation::{CloseHandle, HANDLE, WAIT_ABANDONED, WAIT_OBJECT_0},
        System::Threading::{CreateMutexW, ReleaseMutex, WaitForSingleObject},
    },
};
struct TopologyLock(HANDLE);
impl TopologyLock {
    fn acquire() -> Result<Self> {
        Self::with_timeout(0)
    }
    fn with_timeout(ms: u32) -> Result<Self> {
        unsafe {
            let handle = CreateMutexW(
                None,
                false,
                w!(r"Local\RemoteDesktop-Virtual-Display-Lease"),
            )?;
            let status = WaitForSingleObject(handle, ms);
            if !matches!(status, WAIT_OBJECT_0 | WAIT_ABANDONED) {
                let _ = CloseHandle(handle);
                anyhow::bail!("display topology is busy: release the active virtual display lease or privacy mode first")
            }
            Ok(Self(handle))
        }
    }
}
impl Drop for TopologyLock {
    fn drop(&mut self) {
        unsafe {
            let _ = ReleaseMutex(self.0);
            let _ = CloseHandle(self.0);
        }
    }
}
const PIPE: &str = r"\\.\pipe\MTTVirtualDisplayPipe";
fn monitors() -> Result<Vec<Value>> {
    let mut all = Vec::new();
    for o in outputs()? {
        if pnp::monitor(o.info["display_id"].as_str().unwrap_or("")) {
            all.push(o.info)
        }
    }
    Ok(all)
}
pub fn list() -> Result<Value> {
    const RELEASES: &str = "https://github.com/VirtualDrivers/Virtual-Display-Driver/releases";
    let installed = pnp::installed()?;
    let path = pnp::config_path()?;
    let config = match fs::read(&path) {
        Ok(bytes) => Config::parse(&bytes).map(Some),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(err) => Err(err.into()),
    };
    let config_error = config.as_ref().err().map(ToString::to_string);
    let config = config.ok().flatten();
    Ok(json!({
        "provider":"mit-vdd", "provider_name":"MIT Virtual Display Driver",
        "installed":installed, "driver_installed":installed,
        "configurable":installed && config.is_some(), "count":config.map(|c| c.count), "config_error":config_error,
        "supported_modes":rd_platform::vdd_modes(),
        "displays":if installed {monitors()?} else {Vec::new()},
        "guide":RELEASES, "installation":{"required":!installed, "release_url":RELEASES, "requires_admin":true,"documentation":"drivers/vdd/README.md",
          "install_script":"drivers/vdd/install-vdd.ps1","uninstall_script":"drivers/vdd/uninstall-vdd.ps1"},
        "recovery_pending":path.with_extension("rd-transaction.json").exists()
    }))
}

fn replace(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut f = tempfile::NamedTempFile::new_in(path.parent().context("config directory")?)?;
    f.write_all(bytes)?;
    f.as_file().sync_all()?;
    f.persist(path)?;
    Ok(())
}
fn reload() -> Result<()> {
    let mut pipe = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(PIPE)
        .context("MIT VDD control pipe unavailable")?;
    let bytes: Vec<_> = "RELOAD_DRIVER\0"
        .encode_utf16()
        .flat_map(u16::to_le_bytes)
        .collect();
    pipe.write_all(&bytes)?;
    Ok(())
}
// Inactive targets have no HMONITOR. Query all available paths before and after
// reloading so a dormant pre-existing MTT monitor never gets mistaken for a new one.
fn present_ids(top: &Topology) -> BTreeSet<String> {
    top.paths
        .iter()
        .filter(|p| p.targetInfo.targetAvailable.as_bool())
        .filter_map(|p| display::target_name(p).ok().map(|n| n.1))
        .filter(|id| !id.is_empty())
        .collect::<BTreeSet<_>>()
        .into_iter()
        .filter(|id| pnp::monitor(id))
        .collect()
}
fn activate(id: &str, all: &Topology) -> Result<()> {
    let active = Topology::read()?;
    if active
        .paths
        .iter()
        .any(|p| display::target_name(p).is_ok_and(|n| n.1 == id))
    {
        return Ok(());
    }
    let mut next = *all
        .paths
        .iter()
        .find(|p| {
            p.targetInfo.targetAvailable.as_bool()
                && display::target_name(p).is_ok_and(|n| n.1 == id)
                && !active.paths.iter().any(|a| {
                    a.sourceInfo.id == p.sourceInfo.id
                        && a.sourceInfo.adapterId == p.sourceInfo.adapterId
                })
        })
        .context("no free desktop source for virtual monitor")?;
    // DISPLAYCONFIG_PATH_ACTIVE and DISPLAYCONFIG_PATH_MODE_IDX_INVALID from wingdi.h.
    next.flags |= 1;
    next.sourceInfo.Anonymous.modeInfoIdx = u32::MAX;
    next.targetInfo.Anonymous.modeInfoIdx = u32::MAX;
    let mut paths = active.paths.clone();
    paths.push(next);
    active.apply(&paths)
}
fn wait_change(
    add: bool,
    before: &BTreeSet<String>,
    mode: (u32, u32, u32),
    persistent: bool,
) -> Result<Option<String>> {
    let deadline = Instant::now() + Duration::from_secs(8);
    while Instant::now() < deadline {
        if let Ok(top) = Topology::query(QDC_ALL_PATHS) {
            let now = present_ids(&top);
            if add && now.len() == before.len() + 1 && before.is_subset(&now) {
                let id = now.difference(before).next().unwrap();
                activate(id, &top)?;
                if display::set_mode(id, mode, persistent).is_ok() {
                    let actual = display::selected(Some(id))?.info;
                    if actual["width"] == mode.0
                        && actual["height"] == mode.1
                        && actual["refresh_hz"]
                            .as_f64()
                            .is_some_and(|r| (r - f64::from(mode.2)).abs() < 1.)
                    {
                        return Ok(Some(id.clone()));
                    }
                }
            } else if !add && now.len() + 1 == before.len() && now.is_subset(before) {
                return Ok(before.difference(&now).next().cloned());
            }
        }
        std::thread::sleep(Duration::from_millis(150))
    }
    anyhow::bail!("driver did not confirm the requested monitor or mode")
}
fn restore_windows(expected: usize, topology: Option<&Topology>) -> Result<()> {
    reload().context("original XML restored; driver reload still pending")?;
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        if let Ok(all) = Topology::query(QDC_ALL_PATHS) {
            if present_ids(&all).len() == expected {
                break;
            }
        }
        ensure!(
            Instant::now() < deadline,
            "driver did not restore original monitor count"
        );
        std::thread::sleep(Duration::from_millis(200));
    }
    if let Some(top) = topology.filter(|v| !v.paths.is_empty()) {
        let mut restored = false;
        for _ in 0..10 {
            if top.apply(&top.paths).is_ok() {
                restored = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(150));
        }
        if !restored {
            restore_database()?;
        }
    } else if topology.is_none() {
        restore_database()?;
    }
    Ok(())
}
fn restore_database() -> Result<()> {
    let rc = unsafe { SetDisplayConfig(None, None, SDC_APPLY | SDC_USE_DATABASE_CURRENT) };
    ensure!(
        rc == 0,
        "could not restore the Windows saved display topology: {rc}"
    );
    Ok(())
}
fn read_value(input: &mut impl BufRead) -> Result<Value> {
    let mut s = String::new();
    ensure!(
        input.read_line(&mut s)? > 0,
        "VDD transaction owner disconnected"
    );
    let value: Value = serde_json::from_str(&s)?;
    if let Some(error) = value["error"].as_str() {
        anyhow::bail!("{error}")
    }
    Ok(value)
}
fn write_value(output: &mut impl Write, value: Value) -> Result<()> {
    writeln!(output, "{value}")?;
    output.flush()?;
    Ok(())
}
trait Driver {
    type Snapshot;
    fn snapshot(&self, cfg_count: u32, add: bool) -> Result<(usize, Self::Snapshot)>;
    fn apply(
        &self,
        add: bool,
        mode: (u32, u32, u32),
        persistent: bool,
        snapshot: &Self::Snapshot,
    ) -> Result<Option<String>>;
    fn restore(&self, count: usize, snapshot: Option<&Self::Snapshot>) -> Result<()>;
}

struct MitDriver;

impl Driver for MitDriver {
    type Snapshot = (BTreeSet<String>, Topology);
    fn snapshot(&self, cfg_count: u32, add: bool) -> Result<(usize, Self::Snapshot)> {
        let ids = present_ids(&Topology::query(QDC_ALL_PATHS)?);
        let original = Topology::read()?;
        // Current MIT VDD maps a configured zero to one base monitor.
        ensure!(
            ids.len() == cfg_count as usize || (cfg_count == 0 && ids.len() == 1),
            "present and configured VDD monitor counts differ"
        );
        ensure!(
            add || ids.len() > 1,
            "the installed driver retains its base monitor"
        );
        Ok((ids.len(), (ids, original)))
    }
    fn apply(
        &self,
        add: bool,
        mode: (u32, u32, u32),
        persistent: bool,
        snapshot: &Self::Snapshot,
    ) -> Result<Option<String>> {
        reload()?;
        wait_change(add, &snapshot.0, mode, persistent)
    }
    fn restore(&self, count: usize, snapshot: Option<&Self::Snapshot>) -> Result<()> {
        restore_windows(count, snapshot.map(|s| &s.1))
    }
}

fn lock_config(path: &Path) -> Result<fs::File> {
    fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .share_mode(0)
        .open(path.with_extension("rd-lock"))
        .context("VDD configuration is locked or inaccessible")
}

fn rollback<D: Driver>(
    path: &Path,
    record: &Journal,
    driver: &D,
    snapshot: Option<&D::Snapshot>,
) -> Result<()> {
    let current = fs::read(path)?;
    record.validate_recovery(&current)?;
    if current != record.before {
        replace(path, &record.before)?;
    }
    let count = record
        .original_count
        .unwrap_or(Config::parse(&record.before)?.count as usize);
    driver.restore(count, snapshot)?;
    fs::remove_file(path.with_extension("rd-transaction.json"))?;
    Ok(())
}

fn owner_messages(input: impl BufRead + Send + 'static) -> Receiver<Result<Value>> {
    let (send, recv) = mpsc::sync_channel(1);
    std::thread::spawn(move || {
        let mut input = input;
        loop {
            let mut line = Vec::new();
            let msg = (|| -> Result<Option<Value>> {
                if Read::by_ref(&mut input)
                    .take(4097)
                    .read_until(b'\n', &mut line)?
                    == 0
                {
                    return Ok(None);
                }
                ensure!(
                    line.len() <= 4096 && line.last() == Some(&b'\n'),
                    "invalid VDD owner message"
                );
                Ok(Some(serde_json::from_slice(&line)?))
            })();
            match msg {
                Ok(Some(value)) => {
                    if send.send(Ok(value)).is_err() {
                        return;
                    }
                }
                Err(err) => {
                    let _ = send.send(Err(err));
                    return;
                }
                _ => return,
            }
        }
    });
    recv
}

fn handshake(input: &Receiver<Result<Value>>, key: &str, timeout: Duration) -> Result<()> {
    let msg = input.recv_timeout(timeout).map_err(|err| match err {
        RecvTimeoutError::Timeout => anyhow::anyhow!("VDD {key} acknowledgement timed out"),
        RecvTimeoutError::Disconnected => anyhow::anyhow!("VDD transaction owner disconnected"),
    })??;
    ensure!(msg[key] == true, "VDD {key} cancelled");
    Ok(())
}

struct Request {
    add: bool,
    lease: bool,
    mode: (u32, u32, u32),
    operation: String,
    handshake_timeout: Duration,
}

fn operate<D: Driver>(
    path: &Path,
    req: &Request,
    driver: &D,
    input: &Receiver<Result<Value>>,
    output: &mut impl Write,
) -> Result<()> {
    ensure!(req.add || !req.lease, "only creation can be leased");
    let _lock = lock_config(path)?;
    let journal = path.with_extension("rd-transaction.json");
    write_value(output, json!({"ready":true}))?;
    handshake(input, "apply", req.handshake_timeout)?;
    if journal.try_exists()? {
        let old: Journal = serde_json::from_reader(fs::File::open(&journal)?)?;
        rollback(path, &old, driver, None).context("prior VDD transaction recovery failed")?;
        anyhow::bail!("recovered prior VDD transaction; refresh monitors before another change")
    }
    let before = fs::read(path)?;
    let mut cfg = Config::parse(&before)?;
    let (count, snapshot) = driver.snapshot(cfg.count, req.add)?;
    cfg.count = u32::try_from(count)?;
    let mut record = Journal::new(before, cfg.change(req.add, req.mode)?);
    record.operation = Some(req.operation.clone());
    record.original_count = Some(count);
    replace(&journal, &serde_json::to_vec(&record)?)?;
    let mut disconnected = false;
    let change = (|| -> Result<()> {
        ensure!(
            fs::read(path)? == record.before,
            "administrator changed the original VDD configuration"
        );
        replace(path, &record.proposed)?;
        let id = driver.apply(req.add, req.mode, !req.lease, &snapshot)?;
        let (w, h, hz) = req.mode;
        write_value(
            output,
            json!({"proposed":{"count":cfg.count,"display_id":id, "state":if req.add {"created"} else {"removed"},
            "mode":{"width":w,"height":h,"fps":hz},"auto_remove_on_disconnect":req.lease}}),
        )?;
        handshake(
            input,
            if req.lease { "hold" } else { "commit" },
            req.handshake_timeout,
        )?;
        if req.lease {
            write_value(output, json!({"leased":true}))?;
            if let Ok(command) = input.recv() {
                ensure!(command?["release"] == true, "VDD lease cancelled");
            } else {
                disconnected = true;
            }
        }
        Ok(())
    })();
    if req.lease || change.is_err() {
        rollback(path, &record, driver, Some(&snapshot)).context("VDD rollback still pending")?;
        change.context("VDD change rolled back")?;
        if disconnected {
            Ok(())
        } else {
            write_value(output, json!({"released":true}))
        }
    } else {
        fs::remove_file(&journal)?;
        write_value(output, json!({"committed":true}))
    }
}

fn recover_owned<D: Driver>(path: &Path, operation: &str, driver: &D) -> Result<()> {
    let journal = path.with_extension("rd-transaction.json");
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if !journal.try_exists()? {
            return Ok(());
        }
        if let Ok(_lock) = lock_config(path) {
            if !journal.try_exists()? {
                return Ok(());
            }
            let record: Journal = serde_json::from_reader(fs::File::open(&journal)?)?;
            if record.operation.as_deref() == Some(operation) {
                rollback(path, &record, driver, None)?;
            }
            return Ok(());
        }
        ensure!(
            Instant::now() < deadline,
            "VDD owner still holds configuration lock"
        );
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// This independent process owns no writer for the parent pipe. EOF also
/// arrives when Windows terminates the guardian without running Rust Drop.
pub fn watch_recovery(operation: &str) -> Result<()> {
    io::copy(&mut io::stdin().lock(), &mut io::sink())?;
    let path = pnp::config_path()?;
    let journal = path.with_extension("rd-transaction.json");
    if !journal.try_exists()? {
        return Ok(());
    }
    let file = match fs::File::open(&journal) {
        Ok(file) => file,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e.into()),
    };
    let observed: Journal = serde_json::from_reader(file)?;
    if observed.operation.as_deref() != Some(operation) {
        return Ok(());
    }
    let _topology = TopologyLock::with_timeout(15000)?;
    recover_owned(&path, operation, &MitDriver)
}

pub fn transaction(add: bool, lease: bool, mode: (u32, u32, u32)) -> Result<()> {
    ensure!(pnp::installed()?, "install the signed MIT VDD first");
    let path = pnp::config_path()?;
    let operation = format!(
        "{}-{}",
        std::process::id(),
        SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos()
    );
    let mut watchdog = Command::new(std::env::current_exe()?)
        .args(["--watch-vdd-recovery", "--operation", &operation])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .spawn()
        .context("start VDD recovery watchdog")?;
    let result = (|| {
        let _topology = TopologyLock::acquire()?;
        operate(
            &path,
            &Request {
                add,
                lease,
                mode,
                operation,
                handshake_timeout: Duration::from_secs(15),
            },
            &MitDriver,
            &owner_messages(BufReader::new(io::stdin())),
            &mut io::stdout().lock(),
        )
    })();
    drop(watchdog.stdin.take());
    let exited = watchdog.wait()?;
    result?;
    ensure!(exited.success(), "VDD recovery watchdog failed");
    Ok(())
}
pub fn configure(add: bool, w: Option<&str>, h: Option<&str>, fps: Option<&str>) -> Result<Value> {
    let mut guard = Command::new(std::env::current_exe()?)
        .args([
            "--guard-vdd",
            if add { "--add" } else { "--remove" },
            "--width",
            w.unwrap_or("1920"),
            "--height",
            h.unwrap_or("1080"),
            "--fps",
            fps.unwrap_or("60"),
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut input = BufReader::new(guard.stdout.take().context("guardian stdout")?);
    let mut owner = guard.stdin.take().context("guardian stdin")?;
    let change = (|| -> Result<Value> {
        ensure!(
            read_value(&mut input)?["ready"] == true,
            "VDD guardian not ready"
        );
        write_value(&mut owner, json!({"apply":true}))?;
        let result = read_value(&mut input)?;
        ensure!(result["proposed"].is_object(), "VDD change not confirmed");
        write_value(&mut owner, json!({"commit":true}))?;
        ensure!(
            read_value(&mut input)?["committed"] == true,
            "VDD commit not confirmed"
        );
        Ok(result["proposed"].clone())
    })();
    drop(owner);
    let status = guard.wait()?;
    let result = change?;
    ensure!(status.success(), "VDD guardian failed");
    Ok(result)
}
struct System;
impl DisplaySystem for System {
    type Snapshot = Topology;
    fn snapshot(&mut self) -> Result<Topology> {
        Topology::read()
    }
    fn restore(&mut self, top: &Topology) -> Result<()> {
        top.apply(&top.paths)
    }
}
pub fn guardian() -> Result<()> {
    let _lock = TopologyLock::acquire()?;
    let mut g = RestoreGuard::arm(System)?;
    println!("READY");
    let _ = io::stdin().read_line(&mut String::new());
    for i in 0..5 {
        if g.restore().is_ok() {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(200 * (i + 1)))
    }
    if let Err(e) = g.restore() {
        let rc = unsafe { SetDisplayConfig(None, None, SDC_APPLY | SDC_USE_DATABASE_CURRENT) };
        ensure!(
            rc == 0,
            "topology restore failed: {e}; database restore failed: {rc}"
        );
        g.recovered();
    }
    Ok(())
}
pub fn privacy(id: Option<&str>) -> Result<()> {
    let id = id.context("select a verified MIT VDD monitor before enabling privacy")?;
    ensure!(pnp::monitor(id), "privacy requires MIT VDD target");
    let mut top = Topology::read()?;
    let paths: Vec<_> = top
        .paths
        .iter()
        .filter(|p| display::target_name(p).is_ok_and(|n| n.1 == id))
        .copied()
        .collect();
    ensure!(paths.len() == 1, "selected VDD monitor is not active");
    let source = unsafe { paths[0].sourceInfo.Anonymous.modeInfoIdx };
    let mode = top
        .modes
        .get_mut(source as usize)
        .context("selected virtual output has no source mode")?;
    ensure!(
        mode.infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE,
        "unexpected virtual source mode"
    );
    mode.Anonymous.sourceMode.position = Default::default();
    let mut guard = Command::new(std::env::current_exe()?)
        .arg("--guard-topology")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let result = (|| -> Result<()> {
        let mut ready = String::new();
        BufReader::new(guard.stdout.take().unwrap()).read_line(&mut ready)?;
        if ready.trim() != "READY" {
            let error = serde_json::from_str::<Value>(&ready).ok();
            anyhow::bail!(
                "{}",
                error
                    .as_ref()
                    .and_then(|v| v["error"].as_str())
                    .unwrap_or("restore process unavailable")
            );
        }
        top.apply(&paths)?;
        println!("{{\"ready\":true}}");
        io::stdin().read_line(&mut String::new())?;
        Ok(())
    })();
    drop(guard.stdin.take());
    ensure!(guard.wait()?.success(), "topology restoration failed");
    result
}

#[cfg(test)]
mod lease_tests {
    use super::*;
    use std::{
        path::{Path, PathBuf},
        process::{Child, ChildStdin, ChildStdout},
    };

    const ORIGINAL: &[u8] = b"<vdd_settings><monitors><count>1</count></monitors><gpu>admin</gpu><resolutions/></vdd_settings>";

    /// Runs the production journal, actual XML replacement, exclusive Windows
    /// file lock and owner protocol. Only the physical device is substituted.
    struct PrivateDriver<'a>(&'a Path);
    impl Driver for PrivateDriver<'_> {
        type Snapshot = ();
        fn snapshot(&self, count: u32, _: bool) -> Result<(usize, ())> {
            Ok((count as usize, ()))
        }
        fn apply(&self, _: bool, _: (u32, u32, u32), _: bool, _: &()) -> Result<Option<String>> {
            Ok(Some("fixture-display".into()))
        }
        fn restore(&self, count: usize, _: Option<&()>) -> Result<()> {
            ensure!(Config::parse(&fs::read(self.0)?)?.count as usize == count);
            Ok(())
        }
    }

    fn fixture(dir: &Path, role: &str) -> Result<Command> {
        let mut cmd = Command::new(std::env::current_exe()?);
        cmd.args([
            "--ignored",
            "--exact",
            "platform::vdd::lease_tests::private_process",
            "--nocapture",
        ])
        .env("RD_VDD_TEST_ROOT", dir)
        .env("RD_VDD_TEST_ROLE", role);
        Ok(cmd)
    }

    struct Owner {
        guard: Child,
        send: Option<ChildStdin>,
        recv: BufReader<ChildStdout>,
    }
    impl Owner {
        fn start(dir: &Path, role: &str) -> Result<Self> {
            let mut child = fixture(dir, role)?
                .stderr(Stdio::null())
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()?;
            let send = child.stdin.take();
            let recv = BufReader::new(child.stdout.take().context("test stdout")?);
            let mut owner = Self {
                guard: child,
                send,
                recv,
            };
            ensure!(owner.next()?["ready"] == true);
            write_value(owner.send.as_mut().unwrap(), json!({"apply":true}))?;
            ensure!(owner.next()?["proposed"]["display_id"] == "fixture-display");
            Ok(owner)
        }
        fn next(&mut self) -> Result<Value> {
            loop {
                let mut line = String::new();
                ensure!(
                    self.recv.read_line(&mut line)? > 0,
                    "fixture guardian closed"
                );
                if line.starts_with('{') {
                    return Ok(serde_json::from_str(&line)?);
                }
            }
        }
        fn hold(&mut self) -> Result<()> {
            write_value(self.send.as_mut().unwrap(), json!({"hold":true}))?;
            ensure!(self.next()?["leased"] == true);
            Ok(())
        }
    }

    #[test]
    #[ignore = "subprocess for the private Windows XML fixture"]
    fn private_process() -> Result<()> {
        let dir = PathBuf::from(
            std::env::var_os("RD_VDD_TEST_ROOT").context("private fixture root required")?,
        )
        .canonicalize()?;
        ensure!(
            dir.parent() == Some(std::env::temp_dir().canonicalize()?.as_path())
                && dir
                    .file_name()
                    .is_some_and(|n| n.to_string_lossy().starts_with("rd-vdd-fixture-")),
            "unexpected fixture root"
        );
        let path = dir.join("vdd_settings.xml");
        let driver = PrivateDriver(&path);
        let role = std::env::var("RD_VDD_TEST_ROLE")?;
        if role == "watcher" {
            io::copy(&mut io::stdin().lock(), &mut io::sink())?;
            return recover_owned(&path, "private-op", &driver);
        }
        if role == "owner" {
            let mut owner = Owner::start(&dir, "guard")?;
            owner.hold()?;
            fs::write(dir.join("owner-ready"), [])?;
            std::thread::sleep(Duration::from_secs(60));
            anyhow::bail!("outer fixture did not end the owner");
        }
        let mut watchdog = fixture(&dir, "watcher")?
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .spawn()?;
        let request = Request {
            add: true,
            lease: role != "persistent",
            mode: (3440, 1440, 144),
            operation: "private-op".into(),
            handshake_timeout: if role == "timeout" {
                Duration::from_millis(700)
            } else {
                Duration::from_secs(15)
            },
        };
        let result = operate(
            &path,
            &request,
            &driver,
            &owner_messages(BufReader::new(io::stdin())),
            &mut io::stdout().lock(),
        );
        drop(watchdog.stdin.take());
        ensure!(watchdog.wait()?.success(), "fixture watchdog failed");
        result
    }

    fn wait_until(mut condition: impl FnMut() -> bool) -> Result<()> {
        let end = Instant::now() + Duration::from_secs(20);
        while !condition() {
            ensure!(Instant::now() < end, "fixture recovery timed out");
            std::thread::sleep(Duration::from_millis(25));
        }
        Ok(())
    }

    #[test]
    fn private_xml_leases_restore_on_release_nack_timeout_and_process_death() -> Result<()> {
        let dir = tempfile::Builder::new()
            .prefix("rd-vdd-fixture-")
            .tempdir()?;
        let path = dir.path().join("vdd_settings.xml");
        let journal = path.with_extension("rd-transaction.json");
        fs::write(&path, ORIGINAL)?;
        for action in ["release", "eof", "nack", "timeout", "guardian-death"] {
            let mut owner = Owner::start(
                dir.path(),
                if action == "timeout" {
                    "timeout"
                } else {
                    "guard"
                },
            )?;
            ensure!(Config::parse(&fs::read(&path)?)?.count == 2 && journal.is_file());
            ensure!(
                lock_config(&path).is_err(),
                "a second owner entered the live lease"
            );
            match action {
                "nack" => write_value(owner.send.as_mut().unwrap(), json!({"hold":false}))?,
                "timeout" => (),
                _ => {
                    owner.hold()?;
                    if action == "release" {
                        write_value(owner.send.as_mut().unwrap(), json!({"release":true}))?;
                        ensure!(owner.next()?["released"] == true);
                    } else if action == "guardian-death" {
                        owner.guard.kill()?;
                    } else {
                        drop(owner.send.take());
                    }
                }
            }
            let status = owner.guard.wait()?;
            ensure!(
                status.success() == matches!(action, "release" | "eof"),
                "unexpected guardian status for {action}"
            );
            wait_until(|| !journal.exists() && fs::read(&path).is_ok_and(|b| b == ORIGINAL))?;
            println!("private XML {action}: original bytes restored, journal cleared");
        }
        let mut parent = fixture(dir.path(), "owner")?
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .spawn()?;
        wait_until(|| dir.path().join("owner-ready").exists())?;
        parent.kill()?;
        parent.wait()?;
        wait_until(|| !journal.exists() && fs::read(&path).is_ok_and(|b| b == ORIGINAL))?;
        println!("owner process death: original bytes restored, journal cleared");
        let mut keep = Owner::start(dir.path(), "persistent")?;
        write_value(keep.send.as_mut().unwrap(), json!({"commit":true}))?;
        ensure!(keep.next()?["committed"] == true && keep.guard.wait()?.success());
        ensure!(Config::parse(&fs::read(&path)?)?.count == 2 && !journal.exists());
        println!("explicit persistent commit: count=2, journal cleared");
        Ok(())
    }

    #[test]
    fn recovery_is_scoped_to_its_own_operation_and_preserves_admin_edits() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("vdd_settings.xml");
        let journal = path.with_extension("rd-transaction.json");
        let proposed = Config::parse(ORIGINAL)?.change(true, (3840, 2160, 144))?;
        let mut record = Journal::new(ORIGINAL.to_vec(), proposed.clone());
        record.operation = Some("new-lease".into());
        fs::write(&path, &proposed)?;
        fs::write(&journal, serde_json::to_vec(&record)?)?;
        recover_owned(&path, "old-lease", &PrivateDriver(&path))?;
        assert_eq!(fs::read(&path)?, proposed);
        assert!(journal.exists());
        fs::write(&path, b"administrator edit")?;
        assert!(recover_owned(&path, "new-lease", &PrivateDriver(&path)).is_err());
        assert_eq!(fs::read(&path)?, b"administrator edit");
        assert!(journal.exists());
        Ok(())
    }
}
