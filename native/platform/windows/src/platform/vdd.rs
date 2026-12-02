use super::{
    display::{self, names, outputs, Topology},
    pnp,
};
use anyhow::{ensure, Context, Result};
use rd_platform::{transaction::Journal, Config, DisplaySystem, RestoreGuard};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::{
    fs,
    io::{self, BufRead, BufReader, Write},
    os::windows::fs::OpenOptionsExt,
    path::Path,
    process::{Command, Stdio},
    time::{Duration, Instant},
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
        unsafe {
            let handle = CreateMutexW(
                None,
                false,
                w!(r"Local\RemoteDesktop-Virtual-Display-Lease"),
            )?;
            let status = WaitForSingleObject(handle, 0);
            if !matches!(status, WAIT_OBJECT_0 | WAIT_ABANDONED) {
                let _ = CloseHandle(handle);
                anyhow::bail!("a local display operation is already active")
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
    let path = pnp::config_path()?;
    let cfg = fs::read(&path)
        .ok()
        .map(|b| Config::parse(&b))
        .transpose()?;
    let installed = pnp::installed()?;
    Ok(
        json!({"provider":"MIT Virtual Display Driver","recovery_pending":path.with_extension("rd-transaction.json").exists(),"installed":installed,"configurable":installed&&cfg.is_some(),"count":cfg.map(|c|c.count),"displays":monitors()?,"guide":"https://github.com/VirtualDrivers/Virtual-Display-Driver/releases"}),
    )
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
) -> Result<Option<String>> {
    let deadline = Instant::now() + Duration::from_secs(8);
    while Instant::now() < deadline {
        if let Ok(top) = Topology::query(QDC_ALL_PATHS) {
            let now = present_ids(&top);
            if add && now.len() == before.len() + 1 && before.is_subset(&now) {
                let id = now.difference(before).next().unwrap();
                activate(id, &top)?;
                if display::set_mode(id, mode).is_ok() {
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
fn restore_config(
    path: &Path,
    journal: &Path,
    record: &Journal,
    topology: Option<&Topology>,
) -> Result<()> {
    let current = fs::read(path)?;
    record.validate_recovery(&current)?;
    if current != record.before {
        replace(path, &record.before)?;
    }
    reload().context("original XML restored; driver reload still pending")?;
    let expected = Config::parse(&record.before)?.count as usize;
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
    fs::remove_file(journal)?;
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
pub fn transaction(add: bool, mode: (u32, u32, u32)) -> Result<()> {
    let path = pnp::config_path()?;
    let journal = path.with_extension("rd-transaction.json");
    let _topology_lock = TopologyLock::acquire()?;
    let _file_lock = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .share_mode(0)
        .open(path.with_extension("rd-lock"))?;
    ensure!(pnp::installed()?, "install the signed MIT VDD first");
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    write_value(&mut output, json!({"ready":true}))?;
    ensure!(
        read_value(&mut input)?["apply"] == true,
        "VDD transaction not authorized"
    );
    if journal.try_exists()? {
        let old: Journal = serde_json::from_reader(fs::File::open(&journal)?)?;
        restore_config(&path, &journal, &old, None)
            .context("prior VDD transaction recovery failed")?;
        anyhow::bail!("recovered prior VDD transaction; refresh monitors before another change")
    }
    let before = fs::read(&path)?;
    let mut cfg = Config::parse(&before)?;
    let old_ids = present_ids(&Topology::query(QDC_ALL_PATHS)?);
    ensure!(
        old_ids.len() == cfg.count as usize,
        "present and configured VDD monitor counts differ"
    );
    let original = Topology::read()?;
    ensure!(
        add || !(cfg.count <= 1
            && original
                .paths
                .iter()
                .all(|p| names(p).is_ok_and(|n| old_ids.contains(&n.2)))),
        "cannot remove the only output"
    );
    let record = Journal::new(before, cfg.change(add, mode)?);
    replace(&journal, &serde_json::to_vec(&record)?)?;
    let change = (|| -> Result<()> {
        replace(&path, &record.proposed)?;
        reload()?;
        let id = wait_change(add, &old_ids, mode)?;
        write_value(
            &mut output,
            json!({"proposed":{"count":cfg.count,"display_id":id,"state":if add{"created"}else{"removed"},"mode":{"width":mode.0,"height":mode.1,"fps":mode.2}}}),
        )?;
        ensure!(
            read_value(&mut input)?["commit"] == true,
            "VDD commit cancelled"
        );
        Ok(())
    })();
    if let Err(e) = change {
        restore_config(&path, &journal, &record, Some(&original))
            .with_context(|| format!("could not recover from {e}"))?;
        return Err(e.context("VDD change rolled back"));
    }
    fs::remove_file(&journal)?;
    write_value(&mut output, json!({"committed":true}))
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
        ensure!(ready.trim() == "READY", "restore process unavailable");
        top.apply(&paths)?;
        println!("{{\"ready\":true}}");
        io::stdin().read_line(&mut String::new())?;
        Ok(())
    })();
    drop(guard.stdin.take());
    ensure!(guard.wait()?.success(), "topology restoration failed");
    result
}
