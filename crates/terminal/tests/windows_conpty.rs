#![cfg(windows)]

use rd_terminal::{Attachment, OpenOptions, ReadEvent, TerminalManager};
use std::fs;
use std::io;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant};
use uuid::Uuid;
use windows_sys::Win32::Foundation::{WAIT_OBJECT_0, WAIT_TIMEOUT};
use windows_sys::Win32::System::Threading::{
    OpenProcess, WaitForSingleObject, PROCESS_SYNCHRONIZE,
};

const TIMEOUT: Duration = Duration::from_secs(45);

struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("rd-conpty-{}", Uuid::new_v4()));
        fs::create_dir(&dir).unwrap();
        Self(dir)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Client<'a> {
    manager: &'a TerminalManager,
    term_id: Uuid,
    attachment: Attachment,
    cursor: u64,
    output: Vec<u8>,
}

impl<'a> Client<'a> {
    fn new(manager: &'a TerminalManager, term_id: Uuid, cursor: u64) -> Self {
        Self {
            manager,
            term_id,
            attachment: manager.attach(term_id, Some(cursor)).unwrap(),
            cursor,
            output: Vec::new(),
        }
    }

    fn command(&self, command: &str) {
        self.attachment
            .write(format!("{command}\r").as_bytes())
            .unwrap();
    }

    fn read_until(&mut self, marker: &str) {
        let deadline = Instant::now() + TIMEOUT;
        while !self
            .output
            .windows(marker.len())
            .any(|w| w == marker.as_bytes())
        {
            assert!(
                Instant::now() < deadline,
                "missing {marker:?}, ConPTY output: {:?}",
                String::from_utf8_lossy(&self.output)
            );
            match self.attachment.read(Duration::from_millis(200)).unwrap() {
                ReadEvent::Data {
                    seq,
                    bytes,
                    truncated,
                } => {
                    assert!(!truncated);
                    assert_eq!(seq, self.cursor);
                    self.cursor += bytes.len() as u64;
                    // Recognize cursor-position queries even when split over frames.
                    let scan = self.output.len().saturating_sub(3);
                    self.output.extend(bytes);
                    for _ in self.output[scan..].windows(4).filter(|w| *w == b"\x1b[6n") {
                        self.attachment.write(b"\x1b[1;1R").unwrap();
                    }
                }
                ReadEvent::End => panic!(
                    "PowerShell exited before {marker:?}, status: {:?}, output: {:?}",
                    self.manager.status(self.term_id),
                    String::from_utf8_lossy(&self.output),
                ),
                ReadEvent::Timeout => {}
            }
        }
    }
}

fn wait_for_file(path: &Path) {
    let deadline = Instant::now() + TIMEOUT;
    while !path.is_file() {
        assert!(
            Instant::now() < deadline,
            "background PowerShell did not create {path:?}"
        );
        thread::sleep(Duration::from_millis(25));
    }
}

#[test]
fn powershell_resize_detach_replay_and_job_cleanup() {
    let scratch = Scratch::new();
    let manager = TerminalManager::default();
    let tab = manager
        .open(OpenOptions {
            cwd: Some(scratch.0.clone()),
            cols: 128,
            rows: 32,
            ..OpenOptions::default()
        })
        .unwrap();
    let filename = tab
        .shell
        .file_name()
        .unwrap()
        .to_string_lossy()
        .to_ascii_lowercase();
    assert!(
        matches!(filename.as_str(), "pwsh.exe" | "powershell.exe"),
        "PowerShell is required for this test: {:?}",
        tab.shell
    );
    let mut client = Client::new(&manager, tab.term_id, 0);

    // PowerShell's prompt may take several seconds on its very first startup.
    client.read_until("> ");
    // The format string deliberately never contains the expected output values.
    client.command(r#"[Console]::WriteLine(('RD_SIZE={0}x{1}!' -f [Console]::WindowWidth,[Console]::WindowHeight))"#);
    client.read_until("RD_SIZE=128x32!");
    manager.resize(tab.term_id, 142, 41).unwrap();
    client.command(r#"[Console]::WriteLine(('RD_SIZE={0}x{1}!' -f [Console]::WindowWidth,[Console]::WindowHeight))"#);
    client.read_until("RD_SIZE=142x41!");

    // A separate, windowless child is outside this pseudoconsole. Closing the
    // shell alone would leave it running. Hold a process handle across close.
    client.command(concat!(
        "$si=New-Object Diagnostics.ProcessStartInfo; ",
        "$si.FileName=(Get-Process -Id $PID).Path; ",
        "$si.UseShellExecute=$false; $si.CreateNoWindow=$true; ",
        "$si.Arguments='-NoProfile -NonInteractive -Command \"Start-Sleep -Seconds 120\"'; ",
        "$child=[Diagnostics.Process]::Start($si); ",
        "[IO.File]::WriteAllText((Join-Path $PWD 'child.pid'),[string]$child.Id); ",
        "[Console]::WriteLine(('RD_'+'CHILD_READY!'))"
    ));
    client.read_until("RD_CHILD_READY!");
    let pid: u32 = fs::read_to_string(scratch.0.join("child.pid"))
        .unwrap()
        .parse()
        .unwrap();
    let raw = unsafe { OpenProcess(PROCESS_SYNCHRONIZE, 0, pid) };
    assert!(
        !raw.is_null(),
        "could not open child: {}",
        io::Error::last_os_error()
    );
    let process = unsafe { OwnedHandle::from_raw_handle(raw) };
    assert_eq!(
        unsafe { WaitForSingleObject(process.as_raw_handle(), 0) },
        WAIT_TIMEOUT
    );

    // The filesystem gate opens only after detachment. The completion file
    // proves that all eight writes took place before the replacement client.
    client.command(concat!(
        "[Console]::WriteLine(('RD_'+'ARMED!')); ",
        "while (!(Test-Path -LiteralPath 'go')) { Start-Sleep -Milliseconds 25 }; ",
        "1..8 | ForEach-Object { [Console]::WriteLine(('RD_GAP={0:D2}!' -f $_)) }; ",
        "[IO.File]::WriteAllText((Join-Path $PWD 'done'),'1')"
    ));
    client.read_until("RD_ARMED!");
    let cursor = client.cursor;
    client.attachment.detach();
    assert!(!manager.status(tab.term_id).unwrap().attached);
    fs::write(scratch.0.join("go"), b"1").unwrap();
    wait_for_file(&scratch.0.join("done"));

    let mut resumed = Client::new(&manager, tab.term_id, cursor);
    resumed.read_until("RD_GAP=08!");
    let replay = String::from_utf8_lossy(&resumed.output);
    let mut tail = replay.as_ref();
    for n in 1..=8 {
        let marker = format!("RD_GAP={n:02}!");
        tail = tail
            .split_once(&marker)
            .unwrap_or_else(|| panic!("missing or out-of-order {marker}: {replay:?}"))
            .1;
    }
    resumed.command("[Console]::WriteLine(('RD_'+'LIVE!'))");
    resumed.read_until("RD_LIVE!");
    manager.close(tab.term_id).unwrap();
    assert_eq!(
        unsafe { WaitForSingleObject(process.as_raw_handle(), 5000) },
        WAIT_OBJECT_0
    );
    assert!(manager.list().is_empty());
}

#[test]
fn two_powershell_tabs_retain_independent_output_and_exit_codes() {
    use rd_terminal::TerminalState;
    let manager = TerminalManager::default();
    let username = std::env::var("USERNAME").unwrap();
    let open = |title: &str| {
        let tab = manager
            .open(OpenOptions {
                title: Some(title.into()),
                ..OpenOptions::default()
            })
            .unwrap();
        let client = Client::new(&manager, tab.term_id, 0);
        (tab, client)
    };
    let (left, mut a) = open("one");
    let (right, mut b) = open("two");
    assert_ne!(left.term_id, right.term_id);
    let marker_a = format!("RD_LEFT_{username}!");
    let marker_b = format!("RD_RIGHT_{username}!");
    // Each terminal must answer its own cursor queries while the other is active.
    thread::scope(|scope| {
        scope.spawn(|| {
            a.read_until("> ");
            a.command("[Console]::WriteLine(('RD_{0}_{1}!' -f 'LEFT',$env:USERNAME)); exit 17");
            a.read_until(&marker_a);
        });
        b.read_until("> ");
        b.command("[Console]::WriteLine(('RD_{0}_{1}!' -f 'RIGHT',$env:USERNAME)); exit 23");
        b.read_until(&marker_b);
    });
    let deadline = Instant::now() + TIMEOUT;
    while manager
        .list()
        .iter()
        .any(|t| t.state == TerminalState::Running)
    {
        assert!(
            Instant::now() < deadline,
            "ConPTY shells never reached final state"
        );
        thread::sleep(Duration::from_millis(25));
    }
    for (tab, code, own, other) in [
        (left, 17, marker_a.as_str(), marker_b.as_str()),
        (right, 23, marker_b.as_str(), marker_a.as_str()),
    ] {
        assert_eq!(
            manager.status(tab.term_id).unwrap().state,
            TerminalState::Exited { code }
        );
        let mut replay = manager.attach(tab.term_id, Some(0)).unwrap();
        let mut all = Vec::new();
        loop {
            match replay.read(Duration::ZERO).unwrap() {
                ReadEvent::Data {
                    seq,
                    bytes,
                    truncated,
                } => {
                    assert!(!truncated);
                    assert_eq!(seq, all.len() as u64);
                    all.extend(bytes);
                }
                ReadEvent::End => break,
                ReadEvent::Timeout => panic!("exited ConPTY was missing EOF"),
            }
        }
        let replay = String::from_utf8_lossy(&all);
        assert!(replay.contains(own));
        assert!(!replay.contains(other));
        manager.close(tab.term_id).unwrap();
    }
}
