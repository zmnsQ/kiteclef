use crate::{Motors, PadSink, PadState, SLOTS};
use serde_json::{json, Value};
use std::{
    io::{self, BufRead, BufReader, Read, Write},
    path::Path,
    process::{Child, ChildStdin, Command, Stdio},
    sync::{
        atomic::{AtomicU8, Ordering},
        mpsc::{self, Receiver, SyncSender},
        Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};
type Ack = io::Result<(u8, u64)>;
#[derive(Clone, Copy)]
struct Feedback {
    line: u64,
    arrived: Instant,
    value: Motors,
}
type FeedbackSlots = Arc<Mutex<[Option<Feedback>; SLOTS]>>;
const IDLE: u8 = 255;
fn bad(msg: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg)
}

fn event_loop(
    reader: impl Read,
    pending: &AtomicU8,
    acks: &SyncSender<Ack>,
    rumble: &FeedbackSlots,
) -> io::Result<()> {
    let mut input = BufReader::new(reader);
    let mut line = Vec::new();
    let mut serial = 0;
    loop {
        line.clear();
        if input.by_ref().take(2049).read_until(b'\n', &mut line)? == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "ViGEm sidecar closed stdout",
            ));
        }
        if line.len() > 2048 || line.last() != Some(&b'\n') {
            return Err(bad("invalid ViGEm sidecar record length"));
        }
        let object: Value = serde_json::from_slice(&line)?;
        let number = |name: &str| {
            object[name]
                .as_u64()
                .and_then(|n| u16::try_from(n).ok())
                .ok_or_else(|| bad("invalid ViGEm sidecar event field"))
        };
        let slot = u8::try_from(number("slot")?)
            .ok()
            .filter(|&s| usize::from(s) < SLOTS)
            .ok_or_else(|| bad("invalid ViGEm slot"))?;
        serial += 1;
        match object["event"].as_str() {
            Some("ack") => {
                if pending.swap(IDLE, Ordering::AcqRel) != slot {
                    return Err(bad("unexpected ViGEm acknowledgment"));
                }
                acks.try_send(Ok((slot, serial)))
                    .map_err(|_| bad("unconsumed ViGEm acknowledgment"))?;
            }
            Some("rumble") => {
                let value = Motors {
                    left: number("left")?,
                    right: number("right")?,
                    duration_ms: number("duration_ms")?,
                };
                rumble.lock().expect("rumble mutex")[usize::from(slot)] = Some(Feedback {
                    line: serial,
                    arrived: Instant::now(),
                    value,
                });
            }
            _ => return Err(bad("unknown ViGEm sidecar event")),
        }
    }
}

/// Owns one packaged rd-gamepad-win.exe child (up to four virtual pads). Commands wait
/// for an acknowledgment; feedback is continuously drained and coalesced per motor pair.
pub struct ViGEmSink {
    child: Child,
    stdin: Option<ChildStdin>,
    acks: Receiver<Ack>,
    pending: Arc<AtomicU8>,
    rumble: FeedbackSlots,
    diagnostic: Arc<Mutex<Vec<u8>>>,
    attached: [bool; SLOTS],
    attached_after: [u64; SLOTS],
    timeout: Duration,
}

impl ViGEmSink {
    pub fn open(executable: &Path) -> io::Result<Self> {
        if !executable.is_absolute() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "expected the installed sidecar's absolute path",
            ));
        }
        Self::spawn(Command::new(executable), Duration::from_secs(5))
    }
    fn spawn(mut cmd: Command, timeout: Duration) -> io::Result<Self> {
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let stdin = child.stdin.take();
        let stdout = child.stdout.take().expect("piped stdout");
        let mut stderr = child.stderr.take().expect("piped stderr");
        let (tx, acks) = mpsc::sync_channel(1);
        let pending = Arc::new(AtomicU8::new(IDLE));
        let rumble = Arc::new(Mutex::new([None; SLOTS]));
        let diagnostic = Arc::new(Mutex::new(Vec::new()));
        let (slot, feedback) = (pending.clone(), rumble.clone());
        thread::spawn(move || {
            if let Err(e) = event_loop(stdout, &slot, &tx, &feedback) {
                let _ = tx.try_send(Err(e));
            }
        });
        let tail = diagnostic.clone();
        thread::spawn(move || {
            let mut buf = [0; 512];
            while let Ok(n @ 1..) = stderr.read(&mut buf) {
                let mut tail = tail.lock().expect("diagnostic mutex");
                tail.extend_from_slice(&buf[..n]);
                let excess = tail.len().saturating_sub(1024);
                tail.drain(..excess);
            }
        });
        Ok(Self {
            child,
            stdin,
            acks,
            pending,
            rumble,
            diagnostic,
            attached: [false; SLOTS],
            attached_after: [0; SLOTS],
            timeout,
        })
    }
    fn close(&mut self) {
        if self.stdin.take().is_none() {
            return;
        }
        // EOF lets the child neutralize and unplug all targets before releasing the driver handle.
        let deadline = Instant::now() + Duration::from_millis(400);
        loop {
            if matches!(self.child.try_wait(), Ok(Some(_))) {
                break;
            }
            if Instant::now() >= deadline {
                let _ = self.child.kill();
                let _ = self.child.wait();
                break;
            }
            thread::sleep(Duration::from_millis(4));
        }
        self.attached.fill(false);
    }
    fn request(&mut self, slot: u8, command: Value) -> io::Result<u64> {
        let input = self
            .stdin
            .as_mut()
            .ok_or_else(|| io::Error::new(io::ErrorKind::BrokenPipe, "ViGEm sidecar stopped"))?;
        self.pending.store(slot, Ordering::Release);
        let result = writeln!(input, "{command}")
            .and_then(|()| input.flush())
            .and_then(|()| {
                self.acks.recv_timeout(self.timeout).map_err(|e| match e {
                    mpsc::RecvTimeoutError::Timeout => {
                        io::Error::new(io::ErrorKind::TimedOut, "ViGEm acknowledgment timed out")
                    }
                    mpsc::RecvTimeoutError::Disconnected => {
                        io::Error::new(io::ErrorKind::BrokenPipe, "ViGEm output stopped")
                    }
                })?
            });
        match result {
            Ok((s, line)) if s == slot => Ok(line),
            other => {
                let error = other
                    .err()
                    .unwrap_or_else(|| bad("ViGEm acknowledgment for another slot"));
                self.close();
                let d = self.diagnostic.lock().expect("diagnostic mutex");
                let detail = String::from_utf8_lossy(&d);
                if detail.trim().is_empty() {
                    Err(error)
                } else {
                    Err(io::Error::new(
                        error.kind(),
                        format!("{error}: {}", detail.trim()),
                    ))
                }
            }
        }
    }
    /// Take the newest motor update for each attached slot. Expired effects become a stop.
    pub fn feedback(&self) -> io::Result<Vec<(u8, Motors)>> {
        if self.stdin.is_none() {
            return Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "ViGEm sidecar stopped",
            ));
        }
        // No command can be in flight concurrently with this call; any queued acknowledgment is unexpected.
        match self.acks.try_recv() {
            Ok(Err(e)) => return Err(e),
            Ok(Ok(_)) => return Err(bad("unclaimed ViGEm acknowledgment")),
            Err(mpsc::TryRecvError::Disconnected) => {
                return Err(io::Error::new(
                    io::ErrorKind::BrokenPipe,
                    "ViGEm sidecar closed",
                ))
            }
            Err(mpsc::TryRecvError::Empty) => (),
        }
        let mut feedback = self.rumble.lock().expect("rumble mutex");
        let mut updates = Vec::new();
        for (i, entry) in feedback.iter_mut().enumerate() {
            if let Some(mut e) = entry.take() {
                if self.attached[i] && e.line > self.attached_after[i] {
                    let elapsed =
                        u16::try_from(e.arrived.elapsed().as_millis()).unwrap_or(u16::MAX);
                    e.value.duration_ms = e.value.duration_ms.saturating_sub(elapsed);
                    if e.value.duration_ms == 0 {
                        e.value = Motors::default();
                    }
                    updates.push((i as u8, e.value));
                }
            }
        }
        Ok(updates)
    }
}

impl PadSink for ViGEmSink {
    fn submit(&mut self, slot: u8, state: Option<PadState>) -> io::Result<()> {
        let i = usize::from(slot);
        if i >= SLOTS {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid ViGEm slot",
            ));
        }
        if let Some(s) = state {
            if s.buttons & !crate::button::MASK != 0 || crate::dpad::normalized(s.dpad) != s.dpad {
                return Err(bad("invalid gamepad state"));
            }
            if !self.attached[i] {
                self.attached_after[i] = self.request(slot, json!({"op":"attach","slot":slot}))?;
                self.attached[i] = true;
            }
            self.request(slot,json!({"op":"report","slot":slot,"buttons":s.buttons,"dpad":s.dpad,"sticks":s.sticks,"triggers":s.triggers}))?;
        } else if self.attached[i] {
            self.request(slot, json!({"op":"detach","slot":slot}))?;
            self.attached[i] = false;
        }
        Ok(())
    }
}
impl Drop for ViGEmSink {
    fn drop(&mut self) {
        self.close();
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    fn fixture(code: &str) -> ViGEmSink {
        let mut c = Command::new("/bin/sh");
        c.args(["-c", code]);
        ViGEmSink::spawn(c, Duration::from_secs(2)).unwrap()
    }
    #[test]
    fn subprocess_reports_ack_and_coalesces_feedback_with_bounded_storage() {
        let mut sink = fixture(
            r#"
            read -r attach; case "$attach" in *attach*) ;; *) exit 1;; esac
            echo '{"event":"ack","slot":2}'
            read -r report; case "$report" in *report*) ;; *) exit 2;; esac
            i=0
            while [ $i -lt 1000 ]; do
                echo '{"event":"rumble","slot":2,"left":65535,"right":6,"duration_ms":1000}'
                i=$((i+1))
            done
            echo '{"event":"ack","slot":2}'
            read -r detach; case "$detach" in *detach*) ;; *) exit 3;; esac
            echo '{"event":"ack","slot":2}'
        "#,
        );
        sink.submit(2, Some(PadState::default())).unwrap();
        let events = sink.feedback().unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(
            (events[0].0, events[0].1.left, events[0].1.right),
            (2, 65535, 6)
        );
        sink.submit(2, None).unwrap();
    }
    #[test]
    fn invalid_ack_closes_process_and_reports_failure() {
        let mut sink =
            fixture("read -r cmd; echo '{\"event\":\"ack\",\"slot\":3}'; cat >/dev/null");
        assert_eq!(
            sink.submit(2, Some(PadState::default()))
                .unwrap_err()
                .kind(),
            io::ErrorKind::InvalidData
        );
        assert_eq!(
            sink.submit(2, Some(PadState::default()))
                .unwrap_err()
                .kind(),
            io::ErrorKind::BrokenPipe
        );
        assert!(ViGEmSink::open(Path::new("relative.exe")).is_err());
    }
    #[test]
    fn timeout_releases_subprocess_and_returns_error() {
        let mut sink = fixture("cat >/dev/null");
        sink.timeout = Duration::from_millis(25);
        assert_eq!(
            sink.submit(0, Some(PadState::default()))
                .unwrap_err()
                .kind(),
            io::ErrorKind::TimedOut
        );
    }
}

#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;

    #[test]
    fn win32_process_pipes_interleave_acknowledgments_and_feedback() {
        // Exercise the packaged helper's pipe contract without opening a virtual controller.
        let script = r#"
            $ErrorActionPreference='Stop'
            function Emit($e) { [Console]::WriteLine(($e | ConvertTo-Json -Compress)) }
            foreach ($expected in 'attach','report','detach') {
                $cmd=[Console]::ReadLine() | ConvertFrom-Json
                if ($cmd.op -ne $expected -or $cmd.slot -ne 2) { exit 3 }
                if ($expected -eq 'report') {
                    if ($cmd.buttons -ne 4096 -or $cmd.sticks[2] -ne -317) { exit 4 }
                    Emit @{event='rumble';slot=2;left=32000;right=123;duration_ms=5000}
                }
                Emit @{event='ack';slot=2}
            }
        "#;
        let system = std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap());
        let mut c = Command::new(system.join(r"System32\WindowsPowerShell\v1.0\powershell.exe"));
        c.args([
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            script,
        ]);
        let mut sink = ViGEmSink::spawn(c, Duration::from_secs(20)).unwrap();
        let state = PadState {
            buttons: crate::button::SOUTH,
            sticks: [0, 0, -317, 0],
            ..PadState::default()
        };
        sink.submit(2, Some(state)).unwrap();
        let feedback = sink.feedback().unwrap();
        assert_eq!(feedback.len(), 1);
        assert_eq!(
            (feedback[0].0, feedback[0].1.left, feedback[0].1.right),
            (2, 32000, 123)
        );
        sink.submit(2, None).unwrap();
    }
}
