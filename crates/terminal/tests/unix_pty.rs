#![cfg(unix)]

use rd_terminal::{Attachment, OpenOptions, ReadEvent, TerminalManager, TerminalState};
use std::path::PathBuf;
use std::thread;
use std::time::{Duration, Instant};
use uuid::Uuid;

const LIMIT: Duration = Duration::from_secs(45);

struct WorkDir(PathBuf);

impl WorkDir {
    fn new() -> Self {
        let path = std::env::temp_dir().join(format!("rd-term-{}", Uuid::new_v4()));
        std::fs::create_dir(&path).unwrap();
        Self(path)
    }
}

impl Drop for WorkDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn read_until(attachment: &mut Attachment, marker: &str) -> (String, u64) {
    let mut output = Vec::new();
    let deadline = Instant::now() + LIMIT;
    loop {
        assert!(
            Instant::now() < deadline,
            "missing {marker:?} in {:?}",
            String::from_utf8_lossy(&output)
        );
        match attachment.read(Duration::from_millis(200)).unwrap() {
            ReadEvent::Data {
                seq,
                bytes,
                truncated,
            } => {
                assert!(!truncated);
                let next = seq + bytes.len() as u64;
                output.extend_from_slice(&bytes);
                if output
                    .windows(marker.len())
                    .any(|part| part == marker.as_bytes())
                {
                    return (String::from_utf8_lossy(&output).into_owned(), next);
                }
            }
            ReadEvent::Timeout => continue,
            ReadEvent::End => panic!(
                "terminal ended before {marker:?}: {:?}",
                String::from_utf8_lossy(&output)
            ),
        }
    }
}

fn shell(manager: &TerminalManager, cwd: &WorkDir, title: &str) -> (Uuid, Attachment) {
    let info = manager
        .open(OpenOptions {
            title: Some(title.to_owned()),
            cwd: Some(cwd.0.clone()),
            cols: 82,
            rows: 25,
        })
        .unwrap();
    let mut attachment = manager.attach(info.term_id, None).unwrap();
    // The user's real shell starts first. Switch syntax for the test script.
    // Splitting each sentinel prevents PTY input echo from satisfying a check.
    attachment.write(b"exec /bin/sh -i\n").unwrap();
    attachment
        .write(b"stty -echo; printf 'READY%s\\n' ':sh'\n")
        .unwrap();
    read_until(&mut attachment, "READY:sh");
    (info.term_id, attachment)
}

fn wait_until(mut predicate: impl FnMut() -> bool, message: &str) {
    let deadline = Instant::now() + LIMIT;
    while !predicate() {
        assert!(Instant::now() < deadline, "{message}");
        thread::sleep(Duration::from_millis(15));
    }
}

#[test]
fn parallel_tabs_keep_independent_cwd_input_output_and_exit_code() {
    let manager = TerminalManager::default();
    let a = WorkDir::new();
    let b = WorkDir::new();
    let (a_id, mut tab_a) = shell(&manager, &a, "alpha");
    let (b_id, mut tab_b) = shell(&manager, &b, "beta");
    assert_ne!(a_id, b_id);
    assert_eq!(manager.list().len(), 2);

    // Both shells are live concurrently and receive a command before either is read.
    tab_a
        .write(b"sleep 0.1; printf 'A:%s:%s\\n' \"${PWD##*/}\" \"$TERM\"; exit 17\n")
        .unwrap();
    tab_b
        .write(b"printf 'B:%s:%s\\n' \"${PWD##*/}\" \"$TERM\"; exit 23\n")
        .unwrap();
    let marker_a = format!(
        "A:{}:xterm-256color",
        a.0.file_name().unwrap().to_string_lossy()
    );
    let marker_b = format!(
        "B:{}:xterm-256color",
        b.0.file_name().unwrap().to_string_lossy()
    );
    assert!(!read_until(&mut tab_a, &marker_a).0.contains(&marker_b));
    assert!(!read_until(&mut tab_b, &marker_b).0.contains(&marker_a));

    wait_until(
        || {
            matches!(
                manager.status(a_id).unwrap().state,
                TerminalState::Exited { code: 17 }
            )
        },
        "tab A was not reaped",
    );
    wait_until(
        || {
            matches!(
                manager.status(b_id).unwrap().state,
                TerminalState::Exited { code: 23 }
            )
        },
        "tab B was not reaped",
    );
    assert_eq!(manager.list().len(), 2);
}

#[test]
fn detach_replays_all_offline_lines_then_continues_live() {
    let manager = TerminalManager::default();
    let cwd = WorkDir::new();
    let (id, mut first) = shell(&manager, &cwd, "persistent");
    first.write(b"printf 'ARMED%s\\n' ':ok'; while [ ! -f release ]; do sleep 0.02; done; i=1; while [ \"$i\" -le 40 ]; do printf 'offline-%02d\\n' \"$i\"; i=$((i+1)); done; printf 'REPLAY%s\\n' ':done'; : > finished\n").unwrap();
    let (_, cursor) = read_until(&mut first, "ARMED:ok");
    drop(first);
    assert!(!manager.status(id).unwrap().attached);

    // The file barrier guarantees all 40 lines were emitted while detached.
    std::fs::write(cwd.0.join("release"), []).unwrap();
    wait_until(
        || cwd.0.join("finished").exists(),
        "detached shell failed to complete",
    );
    let mut second = manager.attach(id, Some(cursor)).unwrap();
    assert!(manager.status(id).unwrap().attached);
    let (replay, _) = read_until(&mut second, "REPLAY:done");
    let lines: Vec<_> = replay
        .lines()
        .filter(|line| line.starts_with("offline-"))
        .collect();
    let expected: Vec<_> = (1..=40).map(|i| format!("offline-{i:02}")).collect();
    assert_eq!(lines, expected);
    assert!(!replay.contains("ARMED:ok"));
    second.write(b"printf 'LIVE%s\\n' ':again'\n").unwrap();
    read_until(&mut second, "LIVE:again");
    manager.close(id).unwrap();
}

#[test]
fn resize_changes_kernel_winsize_and_close_reaps_shell_and_jobs() {
    let manager = TerminalManager::default();
    let cwd = WorkDir::new();
    let (id, mut attachment) = shell(&manager, &cwd, "jobs");
    manager.resize(id, 123, 47).unwrap();
    attachment.write(b"printf 'winsize='; stty size\n").unwrap();
    read_until(&mut attachment, "winsize=47 123");

    // These children ignore SIGHUP and live in separate shell job groups.
    // Both must disappear after close, even if the shell exits first.
    attachment.write(b"echo $$ > leader; sh -c 'trap \"\" HUP; echo $$ > background; exec sleep 60' & sh -c 'trap \"\" HUP; echo $$ > foreground; exec sleep 60'\n").unwrap();
    let ids: Vec<i32> = ["leader", "background", "foreground"]
        .iter()
        .map(|name| {
            let path = cwd.0.join(name);
            let mut pid = None;
            wait_until(
                || {
                    pid = std::fs::read_to_string(&path)
                        .ok()
                        .and_then(|s| s.trim().parse().ok());
                    pid.is_some()
                },
                "shell or child pid was not recorded",
            );
            pid.unwrap()
        })
        .collect();
    for pid in &ids {
        assert_eq!(unsafe { libc::kill(*pid, 0) }, 0);
    }

    manager.close(id).unwrap();
    for pid in ids {
        wait_until(|| unsafe { libc::kill(pid, 0) } == -1 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH), "shell or child remained after close");
    }
    assert!(manager.status(id).is_err());
}

#[test]
fn close_wakes_io_with_an_external_slave_descriptor_and_backpressured_input() {
    use std::os::unix::fs::OpenOptionsExt;

    let manager = TerminalManager::default();
    let cwd = WorkDir::new();
    let (id, mut attachment) = shell(&manager, &cwd, "held-fd");
    attachment.write(b"tty > slave-name; stty raw -echo; trap '' HUP; printf 'HOLD%s\\n' ':ready'; exec sleep 60\n").unwrap();
    read_until(&mut attachment, "HOLD:ready");
    let name = std::fs::read_to_string(cwd.0.join("slave-name")).unwrap();
    // The simulator retains a slave descriptor in a different OS session, just
    // like a daemon that called setsid without closing all three descriptors.
    let slave = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .custom_flags(libc::O_NOCTTY)
        .open(name.trim())
        .unwrap();
    // The PTY and its bounded input queue fill without blocking the control path.
    let frame = [b'x'; 16 * 1024];
    let deadline = Instant::now() + LIMIT;
    loop {
        assert!(
            Instant::now() < deadline,
            "terminal input never became backpressured"
        );
        if let Err(e) = attachment.write(&frame) {
            assert_eq!(e.kind(), std::io::ErrorKind::WouldBlock);
            break;
        }
    }
    manager.close(id).unwrap();
    assert_eq!(
        attachment.write(b"x").unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
    drop(slave);
}

#[test]
fn natural_exit_retains_binary_tail_across_multiple_output_frames() {
    let manager = TerminalManager::default();
    let cwd = WorkDir::new();
    let (id, first) = shell(&manager, &cwd, "binary");
    first.write(b"stty -opost; dd if=/dev/zero bs=1024 count=127 2>/dev/null; printf 'BINARY%s' ':end'; exit 3\n").unwrap();
    drop(first);
    wait_until(
        || {
            matches!(
                manager.status(id).unwrap().state,
                TerminalState::Exited { code: 3 }
            )
        },
        "binary terminal never exited",
    );
    let mut reader = manager.attach(id, None).unwrap();
    let mut data = Vec::new();
    let deadline = Instant::now() + LIMIT;
    loop {
        assert!(Instant::now() < deadline, "terminal never reached EOF");
        match reader.read(Duration::from_millis(200)).unwrap() {
            ReadEvent::Data {
                seq,
                bytes,
                truncated,
            } => {
                assert_eq!(seq, data.len() as u64);
                assert!(!truncated);
                data.extend(bytes);
            }
            ReadEvent::End => break,
            ReadEvent::Timeout => continue,
        }
    }
    assert_eq!(data.iter().filter(|&&b| b == 0).count(), 127 * 1024);
    let last_zero = data.iter().rposition(|&byte| byte == 0).unwrap();
    assert!(data[last_zero + 1..].starts_with(b"BINARY:end"));
}

#[test]
fn independent_readers_report_overwritten_history_and_retain_exit_metadata() {
    let manager = TerminalManager::with_history_capacity(8192).unwrap();
    let cwd = WorkDir::new();
    let (id, slow) = shell(&manager, &cwd, "original");
    assert_eq!(
        manager.rename(id, "archive".into()).unwrap().title,
        "archive"
    );
    assert!(
        matches!(manager.attach(id, Some(u64::MAX)), Err(e) if e.kind() == std::io::ErrorKind::InvalidInput)
    );
    slow.write(b"stty -opost; dd if=/dev/zero bs=1024 count=32 2>/dev/null; printf 'FINAL%s' ':byte'; exit 4\n").unwrap();
    let mut slow = slow;
    wait_until(
        || manager.status(id).unwrap().state == TerminalState::Exited { code: 4 },
        "shell did not exit",
    );
    let mut retained = manager.attach(id, None).unwrap();
    let mut stale = manager.attach(id, Some(0)).unwrap();
    fn collect(reader: &mut Attachment, expect_gap: bool) -> (u64, Vec<u8>) {
        let mut bytes = vec![];
        let mut start = None;
        loop {
            match reader.read(LIMIT).unwrap() {
                ReadEvent::Data {
                    seq,
                    bytes: block,
                    truncated,
                } => {
                    assert_eq!(truncated, start.is_none() && expect_gap);
                    let first = *start.get_or_insert(seq);
                    assert_eq!(seq, first + bytes.len() as u64);
                    bytes.extend(block);
                }
                ReadEvent::End => return (start.unwrap(), bytes),
                ReadEvent::Timeout => panic!("missing terminal EOF"),
            }
        }
    }
    let expected = collect(&mut slow, true);
    assert_eq!(expected, collect(&mut retained, false));
    assert_eq!(expected, collect(&mut stale, true));
    assert_eq!(expected.1.len(), 8192);
    assert!(expected
        .1
        .windows(b"FINAL:byte".len())
        .any(|w| w == b"FINAL:byte"));
    drop(stale);
    drop(retained);
    assert!(manager.status(id).unwrap().attached);
    drop(slow);
    let info = manager.status(id).unwrap();
    assert!(!info.attached);
    assert_eq!(info.first_seq, expected.0);
    assert_eq!(info.next_seq, expected.0 + 8192);
    manager.close(id).unwrap();
}
