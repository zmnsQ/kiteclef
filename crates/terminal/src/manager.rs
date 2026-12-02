use crate::backend::{self, Control};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};
use uuid::Uuid;

pub const DEFAULT_HISTORY_BYTES: usize = 256 * 1024;
pub const MAX_DATA_BYTES: usize = 16 * 1024;
const INPUT_QUEUE_FRAMES: usize = 8;
const WAIT_INTERVAL: Duration = Duration::from_millis(25);
const GRACE_PERIOD: Duration = Duration::from_millis(500);
const CLOSE_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Debug, Clone)]
pub struct OpenOptions {
    pub title: Option<String>,
    pub cwd: Option<PathBuf>,
    pub cols: u16,
    pub rows: u16,
}

impl Default for OpenOptions {
    fn default() -> Self {
        Self {
            title: None,
            cwd: None,
            cols: 80,
            rows: 24,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum TerminalState {
    Running,
    Exited { code: i32 },
    Failed { message: String },
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TerminalInfo {
    pub term_id: Uuid,
    pub number: u64,
    pub title: String,
    pub shell: PathBuf,
    pub cwd: PathBuf,
    pub cols: u16,
    pub rows: u16,
    pub attached: bool,
    pub uptime_ms: u64,
    pub state: TerminalState,
    pub first_seq: u64,
    pub next_seq: u64,
}

pub(crate) struct History {
    bytes: VecDeque<u8>,
    capacity: usize,
    next: u64,
}

impl History {
    pub(crate) fn new(capacity: usize) -> Self {
        Self {
            bytes: VecDeque::new(),
            capacity,
            next: 0,
        }
    }

    pub(crate) fn end(&self) -> u64 {
        self.next
    }

    pub(crate) fn start(&self) -> u64 {
        self.next - self.bytes.len() as u64
    }

    pub(crate) fn append(&mut self, bytes: &[u8]) {
        self.next += bytes.len() as u64;
        let bytes = &bytes[bytes.len().saturating_sub(self.capacity)..];
        let excess = self.bytes.len().saturating_sub(self.capacity - bytes.len());
        self.bytes.drain(..excess);
        self.bytes.extend(bytes);
    }

    pub(crate) fn read(&self, cursor: &mut u64) -> Option<ReadEvent> {
        let seq = (*cursor).max(self.start());
        if seq == self.next {
            return None;
        }
        let bytes: Vec<u8> = self
            .bytes
            .range((seq - self.start()) as usize..)
            .take(MAX_DATA_BYTES)
            .copied()
            .collect();
        let truncated = *cursor < seq;
        *cursor = seq + bytes.len() as u64;
        Some(ReadEvent::Data {
            seq,
            bytes,
            truncated,
        })
    }
}

struct Ports {
    input: mpsc::SyncSender<Vec<u8>>,
    control: Arc<dyn Control>,
}

struct State {
    title: String,
    cols: u16,
    rows: u16,
    attached: usize,
    history: History,
    stream_error: Option<String>,
    input_done: bool,
    output_done: bool,
    closing: bool,
    ports: Option<Arc<Ports>>,
    terminal: TerminalState,
    ended: Option<Instant>,
}

struct Session {
    id: Uuid,
    number: u64,
    shell: PathBuf,
    cwd: PathBuf,
    started: Instant,
    state: Mutex<State>,
    changed: Condvar,
    // Keep native resize calls and their corresponding metadata updates ordered.
    resize_lock: Mutex<()>,
}

impl Session {
    fn info(&self) -> TerminalInfo {
        let s = self.state.lock().unwrap();
        TerminalInfo {
            term_id: self.id,
            number: self.number,
            title: s.title.clone(),
            shell: self.shell.clone(),
            cwd: self.cwd.clone(),
            cols: s.cols,
            rows: s.rows,
            attached: s.attached != 0,
            uptime_ms: s
                .ended
                .unwrap_or_else(Instant::now)
                .duration_since(self.started)
                .as_millis() as u64,
            state: s.terminal.clone(),
            first_seq: s.history.start(),
            next_seq: s.history.next,
        }
    }

    fn ports(&self) -> io::Result<Arc<Ports>> {
        let s = self.state.lock().unwrap();
        s.ports
            .as_ref()
            .filter(|_| !s.closing)
            .cloned()
            .ok_or_else(terminal_closed)
    }

    fn request_close(&self) {
        self.state.lock().unwrap().closing = true;
        self.changed.notify_all();
    }

    fn wait_for_close(&self) -> io::Result<TerminalState> {
        let s = self.state.lock().unwrap();
        let (s, _) = self
            .changed
            .wait_timeout_while(s, CLOSE_TIMEOUT, |s| {
                s.ended.is_none() || !s.output_done || !s.input_done
            })
            .unwrap();
        if s.ended.is_none() || !s.output_done || !s.input_done {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "waiting for PTY shutdown",
            ));
        }
        Ok(s.terminal.clone())
    }

    fn collect_output(&self, mut reader: Box<dyn Read + Send>) {
        let mut buf = [0; MAX_DATA_BYTES];
        let error = loop {
            match reader.read(&mut buf) {
                Ok(0) => break None,
                Ok(n) => {
                    self.state.lock().unwrap().history.append(&buf[..n]);
                    self.changed.notify_all();
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => break Some(e.to_string()),
            }
        };
        drop(reader);
        let mut s = self.state.lock().unwrap();
        if error.is_some() {
            s.closing = true;
        }
        s.output_done = true;
        if let Some(error) = error {
            s.stream_error.get_or_insert(error);
        }
        self.changed.notify_all();
    }

    fn deliver_input(&self, mut writer: Box<dyn Write + Send>, queue: mpsc::Receiver<Vec<u8>>) {
        for bytes in queue {
            if self.state.lock().unwrap().closing {
                break;
            }
            if let Err(err) = writer.write_all(&bytes).and_then(|_| writer.flush()) {
                let mut s = self.state.lock().unwrap();
                // A closed native pipe is also the normal end of an interactive shell.
                if !s.closing && s.ports.is_some() && err.kind() != io::ErrorKind::BrokenPipe {
                    s.stream_error.get_or_insert_with(|| err.to_string());
                    s.closing = true;
                }
                self.changed.notify_all();
                break;
            }
        }
        drop(writer);
        self.state.lock().unwrap().input_done = true;
        self.changed.notify_all();
    }

    fn supervise(&self, control: Arc<dyn Control>, mut child: Box<dyn backend::ChildProcess>) {
        let mut deadline = None;
        let mut forced = false;
        let result = loop {
            match child.try_wait() {
                Ok(Some(code)) => break Ok(code),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => break Err(e),
                Ok(None) => {}
            }
            let s = self.state.lock().unwrap();
            if s.closing && deadline.is_none() {
                drop(s);
                // Always escalate on timeout even if the graceful request failed.
                let _ = control.shutdown(false);
                deadline = Some(Instant::now() + GRACE_PERIOD);
            } else if !forced && deadline.is_some_and(|d| Instant::now() >= d) {
                drop(s);
                if let Err(e) = control.shutdown(true) {
                    break Err(e);
                }
                forced = true;
            } else {
                let _guard = self
                    .changed
                    .wait_timeout_while(s, WAIT_INTERVAL, |s| !s.closing || deadline.is_some())
                    .unwrap();
            }
        };
        let ports = self.state.lock().unwrap().ports.take();
        drop(ports);
        // The reader continues draining independently while ConPTY closes.
        let _ = control.shutdown(false);
        let cleanup = control.shutdown(true);
        drop(child);
        drop(control);
        let ended = Instant::now();
        let state = self.state.lock().unwrap();
        // Once list/status publishes an exit, every final PTY byte is available to attach.
        let mut s = self.changed.wait_while(state, |s| !s.output_done).unwrap();
        s.terminal = match result.and_then(|code| cleanup.map(|_| code)) {
            Ok(code) => TerminalState::Exited { code },
            Err(e) => TerminalState::Failed {
                message: e.to_string(),
            },
        };
        s.ended = Some(ended);
        self.changed.notify_all();
    }
}

fn terminal_closed() -> io::Error {
    io::Error::new(io::ErrorKind::BrokenPipe, "terminal is closing or exited")
}

pub(crate) fn validate_size(cols: u16, rows: u16) -> io::Result<()> {
    if (1..=i16::MAX as u16).contains(&cols) && (1..=i16::MAX as u16).contains(&rows) {
        Ok(())
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "terminal dimensions must be 1..=32767",
        ))
    }
}

pub(crate) fn validate_title(title: &str) -> io::Result<()> {
    if title.trim().is_empty() || title.len() > 256 || title.chars().any(char::is_control) {
        Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "title must contain 1..=256 printable UTF-8 bytes",
        ))
    } else {
        Ok(())
    }
}

#[derive(Default)]
struct Registry {
    number: u64,
    sessions: HashMap<Uuid, Arc<Session>>,
}

/// Own one manager per authorized account or grant domain. Keep it alive across reconnects.
pub struct TerminalManager {
    registry: Mutex<Registry>,
    history_bytes: usize,
}

impl Default for TerminalManager {
    fn default() -> Self {
        Self {
            registry: Mutex::default(),
            history_bytes: DEFAULT_HISTORY_BYTES,
        }
    }
}

impl TerminalManager {
    pub fn with_history_capacity(bytes_per_tab: usize) -> io::Result<Self> {
        if bytes_per_tab == 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "history capacity must be positive",
            ));
        }
        Ok(Self {
            history_bytes: bytes_per_tab,
            registry: Mutex::default(),
        })
    }

    pub fn open(&self, options: OpenOptions) -> io::Result<TerminalInfo> {
        validate_size(options.cols, options.rows)?;
        if let Some(title) = &options.title {
            validate_title(title)?;
        }
        let number = {
            let mut registry = self.registry.lock().unwrap();
            registry.number = registry
                .number
                .checked_add(1)
                .ok_or_else(|| io::Error::other("tab number exhausted"))?;
            registry.number
        };
        let shell = backend::default_shell()?;
        let default_home = || {
            let name = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
            std::env::var_os(name)
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .map(Ok)
                .unwrap_or_else(std::env::current_dir)
        };
        let cwd = match options.cwd {
            Some(path) => path,
            None => default_home()?,
        };
        let cwd = std::path::absolute(cwd)?;
        let backend::Spawned {
            reader,
            writer,
            control,
            child,
        } = backend::spawn(&shell, &cwd, options.cols, options.rows)?;
        let control: Arc<dyn Control> = Arc::from(control);
        let id = Uuid::new_v4();
        let (input, queue) = mpsc::sync_channel(INPUT_QUEUE_FRAMES);
        let session = Arc::new(Session {
            id,
            number,
            shell,
            cwd,
            started: Instant::now(),
            changed: Condvar::new(),
            resize_lock: Mutex::new(()),
            state: Mutex::new(State {
                title: options
                    .title
                    .unwrap_or_else(|| format!("Terminal {number}")),
                cols: options.cols,
                rows: options.rows,
                attached: 0,
                history: History {
                    bytes: VecDeque::new(),
                    next: 0,
                    capacity: self.history_bytes,
                },
                stream_error: None,
                input_done: false,
                output_done: false,
                closing: false,
                terminal: TerminalState::Running,
                ended: None,
                ports: Some(Arc::new(Ports {
                    input,
                    control: control.clone(),
                })),
            }),
        });
        let output = session.clone();
        thread::Builder::new()
            .name(format!("terminal-out-{number}"))
            .spawn(move || output.collect_output(reader))?;
        let sink = session.clone();
        if let Err(e) = thread::Builder::new()
            .name(format!("terminal-in-{number}"))
            .spawn(move || sink.deliver_input(writer, queue))
        {
            session.state.lock().unwrap().ports.take();
            return Err(e);
        }
        let worker = session.clone();
        let reaper = thread::Builder::new()
            .name(format!("terminal-wait-{number}"))
            .spawn(move || worker.supervise(control, child));
        if let Err(e) = reaper {
            // The failed spawn dropped the child guard; release the remaining writer and HPCON.
            session.state.lock().unwrap().ports.take();
            return Err(e);
        }
        self.registry
            .lock()
            .unwrap()
            .sessions
            .insert(id, session.clone());
        Ok(session.info())
    }

    fn session(&self, id: Uuid) -> io::Result<Arc<Session>> {
        self.registry
            .lock()
            .unwrap()
            .sessions
            .get(&id)
            .cloned()
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "unknown terminal"))
    }

    pub fn list(&self) -> Vec<TerminalInfo> {
        let sessions: Vec<_> = self
            .registry
            .lock()
            .unwrap()
            .sessions
            .values()
            .cloned()
            .collect();
        let mut infos: Vec<_> = sessions.iter().map(|s| s.info()).collect();
        infos.sort_by_key(|info| info.number);
        infos
    }

    pub fn status(&self, id: Uuid) -> io::Result<TerminalInfo> {
        Ok(self.session(id)?.info())
    }

    pub fn rename(&self, id: Uuid, title: String) -> io::Result<TerminalInfo> {
        validate_title(&title)?;
        let session = self.session(id)?;
        session.state.lock().unwrap().title = title;
        Ok(session.info())
    }

    pub fn resize(&self, id: Uuid, cols: u16, rows: u16) -> io::Result<TerminalInfo> {
        validate_size(cols, rows)?;
        let session = self.session(id)?;
        let _guard = session.resize_lock.lock().unwrap();
        session.ports()?.control.resize(cols, rows)?;
        let mut s = session.state.lock().unwrap();
        s.cols = cols;
        s.rows = rows;
        drop(s);
        Ok(session.info())
    }

    pub fn attach(&self, id: Uuid, since_seq: Option<u64>) -> io::Result<Attachment> {
        let session = self.session(id)?;
        let mut s = session.state.lock().unwrap();
        if s.closing {
            return Err(terminal_closed());
        }
        let cursor = since_seq.unwrap_or_else(|| s.history.start());
        if cursor > s.history.next {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "output cursor is ahead of the terminal",
            ));
        }
        s.attached += 1;
        drop(s);
        Ok(Attachment { session, cursor })
    }

    pub fn close(&self, id: Uuid) -> io::Result<()> {
        let session = self.session(id)?;
        session.request_close();
        let terminal = session.wait_for_close()?;
        self.registry.lock().unwrap().sessions.remove(&id);
        if let TerminalState::Failed { message } = terminal {
            return Err(io::Error::other(message));
        }
        Ok(())
    }
}

impl Drop for TerminalManager {
    fn drop(&mut self) {
        let sessions = &self.registry.get_mut().unwrap().sessions;
        for session in sessions.values() {
            session.request_close();
        }
        for session in sessions.values() {
            let _ = session.wait_for_close();
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum ReadEvent {
    Data {
        seq: u64,
        bytes: Vec<u8>,
        truncated: bool,
    },
    Timeout,
    End,
}

/// An independent read cursor and an input handle. Dropping it detaches the client.
pub struct Attachment {
    session: Arc<Session>,
    cursor: u64,
}

impl Attachment {
    pub fn read(&mut self, timeout: Duration) -> io::Result<ReadEvent> {
        let s = self.session.state.lock().unwrap();
        let (s, _) = self
            .session
            .changed
            .wait_timeout_while(s, timeout, |s| {
                self.cursor == s.history.next && !(s.ended.is_some() && s.output_done)
            })
            .unwrap();
        if let Some(event) = s.history.read(&mut self.cursor) {
            return Ok(event);
        }
        if s.ended.is_some() && s.output_done {
            if let Some(error) = &s.stream_error {
                return Err(io::Error::other(error.clone()));
            }
            return Ok(ReadEvent::End);
        }
        Ok(ReadEvent::Timeout)
    }

    /// Accept a complete input frame. WouldBlock means no bytes of this frame were queued.
    pub fn write(&self, data: &[u8]) -> io::Result<()> {
        if data.len() > MAX_DATA_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "input frame exceeds MAX_DATA_BYTES",
            ));
        }
        let s = self.session.state.lock().unwrap();
        let ports = s
            .ports
            .as_ref()
            .filter(|_| !s.closing)
            .ok_or_else(terminal_closed)?;
        ports.input.try_send(data.to_vec()).map_err(|e| match e {
            mpsc::TrySendError::Full(_) => {
                io::Error::new(io::ErrorKind::WouldBlock, "terminal input queue is full")
            }
            mpsc::TrySendError::Disconnected(_) => terminal_closed(),
        })
    }

    pub fn detach(self) {}
}

impl Drop for Attachment {
    fn drop(&mut self) {
        self.session.state.lock().unwrap().attached -= 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ring_reports_overwrite_and_delivers_contiguous_offsets() {
        let mut history = History {
            bytes: VecDeque::new(),
            capacity: 5,
            next: 0,
        };
        history.append(b"ab");
        history.append(b"cdef");
        let mut cursor = 0;
        assert_eq!(
            history.read(&mut cursor),
            Some(ReadEvent::Data {
                seq: 1,
                bytes: b"bcdef".to_vec(),
                truncated: true
            })
        );
        assert!(history.read(&mut cursor).is_none());
        history.append(b"g1234567");
        assert_eq!(
            history.read(&mut cursor),
            Some(ReadEvent::Data {
                seq: 9,
                bytes: b"34567".to_vec(),
                truncated: true
            })
        );
        history.append(b"xy");
        assert_eq!(
            history.read(&mut cursor),
            Some(ReadEvent::Data {
                seq: 14,
                bytes: b"xy".to_vec(),
                truncated: false
            })
        );
    }
}
