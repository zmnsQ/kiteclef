//! An in-memory, literal echo device for the standard terminal protocol.
//! It has no process, filesystem, environment, or operating-system I/O.
use crate::manager::{validate_size, validate_title, History};
use crate::protocol::{
    decode_data, ClientFrame, Command, ErrorCode, Event, ProtocolError, ServerFrame,
};
use crate::{ReadEvent, TerminalInfo, TerminalState, DEFAULT_HISTORY_BYTES};
use base64::{engine::general_purpose::STANDARD, Engine};
use std::{collections::HashMap, time::Instant};
use uuid::Uuid;

const MAX_TABS: usize = 8;
const GREETING: &[u8] =
    "\x1b[36m筝序 · Kiteclef\x1b[0m\r\n演示终端 · 输入内容将在此回显。\r\n".as_bytes();

struct Tab {
    info: TerminalInfo,
    opened: Instant,
    history: History,
    cursor: Option<u64>,
    // Keep split UTF-8 scalars intact without admitting control strings.
    prefix: Vec<u8>,
    carriage_return: bool,
}

impl Tab {
    fn info(&self) -> TerminalInfo {
        TerminalInfo {
            attached: self.cursor.is_some(),
            uptime_ms: self.opened.elapsed().as_millis() as u64,
            first_seq: self.history.start(),
            next_seq: self.history.end(),
            ..self.info.clone()
        }
    }

    fn echo(&mut self, bytes: &[u8]) {
        let mut input = std::mem::take(&mut self.prefix);
        input.extend_from_slice(bytes);
        let mut pending = &input[..];
        let mut output = String::with_capacity(input.len());
        while !pending.is_empty() {
            let valid = std::str::from_utf8(pending);
            let (part, error) = match valid {
                Ok(all) => (all, None),
                Err(e) => (
                    std::str::from_utf8(&pending[..e.valid_up_to()]).expect("UTF-8 prefix"),
                    Some(e),
                ),
            };
            for ch in part.chars() {
                match ch {
                    '\r' => output.push_str("\r\n"),
                    '\n' if !self.carriage_return => output.push_str("\r\n"),
                    '\n' => {}
                    '\t' => output.push('\t'),
                    '\x08' | '\x7f' => output.push_str("\x08 \x08"),
                    ch if ch.is_control() => output.push('�'),
                    ch => output.push(ch),
                }
                self.carriage_return = ch == '\r';
            }
            let Some(error) = error else { break };
            pending = &pending[part.len()..];
            if let Some(n) = error.error_len() {
                output.push('�');
                self.carriage_return = false;
                pending = &pending[n..];
            } else {
                self.prefix.extend_from_slice(pending);
                break;
            }
        }
        self.history.append(output.as_bytes());
    }
}

/// A single authorization domain. Its owner retains the console only while the
/// authenticated device/principal remains eligible to resume the session.
#[derive(Default)]
pub struct DemoConsole {
    tabs: HashMap<Uuid, Tab>,
    number: u64,
}

mod sealed {
    pub trait Backend {}
}

/// Standard terminal operations for the built-in, memory-only remote endpoint.
/// Requests and their ordered replies use the same types as mobile clients.
pub trait TerminalHandler: sealed::Backend + Send {
    fn overview(&self) -> (usize, usize);
    fn detach_all(&mut self);
    fn handle(&mut self, request: ClientFrame) -> Vec<ServerFrame>;

    fn dispatch(&mut self, wire: &[u8]) -> Vec<ServerFrame> {
        match ClientFrame::decode(wire) {
            Ok(request) => self.handle(request),
            Err(error) => vec![*error],
        }
    }
}

pub fn demo_handler() -> Box<dyn TerminalHandler> {
    Box::<DemoConsole>::default()
}

impl sealed::Backend for DemoConsole {}
impl TerminalHandler for DemoConsole {
    fn overview(&self) -> (usize, usize) {
        (
            self.tabs.len(),
            self.tabs
                .values()
                .filter(|tab| tab.cursor.is_some())
                .count(),
        )
    }

    fn detach_all(&mut self) {
        for tab in self.tabs.values_mut() {
            tab.cursor = None;
            tab.prefix.clear();
            tab.carriage_return = false;
        }
    }

    /// Each returned response precedes any output resulting from the request.
    fn handle(&mut self, req: ClientFrame) -> Vec<ServerFrame> {
        let (event, drain) = self
            .execute(req.command)
            .unwrap_or_else(|e| (Event::Error(e), None));
        let mut frames = vec![ServerFrame::new(Some(req.id), event)];
        if let Some(term_id) = drain {
            let tab = self.tabs.get_mut(&term_id).expect("live tab");
            let cursor = tab.cursor.as_mut().expect("attached tab");
            while let Some(ReadEvent::Data {
                seq,
                bytes,
                truncated,
            }) = tab.history.read(cursor)
            {
                frames.push(ServerFrame::new(
                    None,
                    Event::Data {
                        term_id,
                        seq,
                        data: STANDARD.encode(bytes),
                        truncated,
                    },
                ));
            }
        }
        frames
    }
}

impl DemoConsole {
    fn tab(&mut self, id: Uuid) -> Result<&mut Tab, ProtocolError> {
        self.tabs
            .get_mut(&id)
            .ok_or_else(|| ProtocolError::new(ErrorCode::NotFound, "unknown terminal"))
    }

    fn execute(&mut self, command: Command) -> Result<(Event, Option<Uuid>), ProtocolError> {
        let mut drain = None;
        let event = match command {
            Command::Open {
                title,
                cwd,
                cols,
                rows,
            } => {
                if cwd.is_some() {
                    return Err(ProtocolError::new(
                        ErrorCode::PermissionDenied,
                        "a remote working directory is not supported",
                    ));
                }
                if self.tabs.len() >= MAX_TABS {
                    return Err(ProtocolError::new(
                        ErrorCode::Busy,
                        "terminal tab limit reached",
                    ));
                }
                let cols = cols.unwrap_or(80);
                let rows = rows.unwrap_or(24);
                validate_size(cols, rows)?;
                let number = self
                    .number
                    .checked_add(1)
                    .ok_or_else(|| ProtocolError::new(ErrorCode::Busy, "tab number exhausted"))?;
                let title = title.unwrap_or_else(|| format!("Demo {number}"));
                validate_title(&title)?;
                self.number = number;
                let term_id = Uuid::new_v4();
                let mut tab = Tab {
                    info: TerminalInfo {
                        term_id,
                        number,
                        title,
                        shell: "demo".into(),
                        cwd: "/".into(),
                        cols,
                        rows,
                        attached: false,
                        uptime_ms: 0,
                        state: TerminalState::Running,
                        first_seq: 0,
                        next_seq: 0,
                    },
                    opened: Instant::now(),
                    history: History::new(DEFAULT_HISTORY_BYTES),
                    cursor: None,
                    prefix: Vec::new(),
                    carriage_return: false,
                };
                tab.history.append(GREETING);
                let term = tab.info();
                self.tabs.insert(term_id, tab);
                Event::Info { term }
            }
            Command::List => {
                let mut tabs: Vec<_> = self.tabs.values().map(Tab::info).collect();
                tabs.sort_unstable_by_key(|t| t.number);
                Event::List { tabs }
            }
            Command::Attach { term_id, since_seq } => {
                let tab = self.tab(term_id)?;
                let cursor = since_seq.unwrap_or_else(|| tab.history.start());
                if cursor > tab.history.end() {
                    return Err(ProtocolError::new(
                        ErrorCode::InvalidInput,
                        "cursor exceeds output",
                    ));
                }
                tab.cursor = Some(cursor);
                drain = Some(term_id);
                Event::Info { term: tab.info() }
            }
            Command::Detach { term_id } => {
                let tab = self.tab(term_id)?;
                tab.cursor = None;
                tab.prefix.clear();
                tab.carriage_return = false;
                Event::Ack { term_id }
            }
            Command::Resize {
                term_id,
                cols,
                rows,
            } => {
                validate_size(cols, rows)?;
                let tab = self.tab(term_id)?;
                tab.info.cols = cols;
                tab.info.rows = rows;
                Event::Info { term: tab.info() }
            }
            Command::Rename { term_id, title } => {
                validate_title(&title)?;
                let tab = self.tab(term_id)?;
                tab.info.title = title;
                Event::Info { term: tab.info() }
            }
            Command::Status { term_id } => Event::Info {
                term: self.tab(term_id)?.info(),
            },
            Command::Close { term_id } => {
                self.tab(term_id)?;
                self.tabs.remove(&term_id);
                Event::Ack { term_id }
            }
            Command::Data { term_id, data } => {
                let tab = self.tab(term_id)?;
                if tab.cursor.is_none() {
                    return Err(ProtocolError::new(
                        ErrorCode::NotAttached,
                        "attach before sending input",
                    ));
                }
                let bytes = decode_data(&data)?;
                if bytes.is_empty() {
                    return Err(ProtocolError::new(ErrorCode::InvalidInput, "empty input"));
                }
                tab.echo(&bytes);
                drain = Some(term_id);
                Event::Ack { term_id }
            }
        };
        Ok((event, drain))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    fn call(console: &mut DemoConsole, mut request: Value) -> Vec<Value> {
        request["v"] = json!(crate::protocol::CHANNEL);
        request["id"] = json!(1);
        console
            .dispatch(&serde_json::to_vec(&request).unwrap())
            .into_iter()
            .map(|f| serde_json::to_value(f).unwrap())
            .collect()
    }

    #[test]
    fn tab_keeps_exact_window_and_limits_concurrent_memory() {
        let mut console = DemoConsole::default();
        let tab = call(&mut console, json!({"op":"term.open"}))[0]["term"].clone();
        let id = tab["term_id"].clone();
        for _ in 1..MAX_TABS {
            assert_eq!(
                call(&mut console, json!({"op":"term.open"}))[0]["op"],
                "term.info"
            );
        }
        assert_eq!(
            call(&mut console, json!({"op":"term.open"}))[0]["code"],
            "busy"
        );
        let input =
            base64::engine::general_purpose::STANDARD.encode(vec![b'A'; crate::MAX_DATA_BYTES]);
        call(
            &mut console,
            json!({"op":"term.attach","term_id":id,"since_seq":tab["next_seq"]}),
        );
        for _ in 0..17 {
            call(
                &mut console,
                json!({"op":"term.data","term_id":id,"data":input}),
            );
        }
        console.detach_all();
        let replay = call(
            &mut console,
            json!({"op":"term.attach","term_id":id,"since_seq":0}),
        );
        let snapshot = &replay[0]["term"];
        let first = snapshot["first_seq"].as_u64().unwrap();
        assert_eq!(
            snapshot["next_seq"].as_u64().unwrap() - first,
            DEFAULT_HISTORY_BYTES as u64
        );
        let mut next = first;
        for (i, frame) in replay[1..].iter().enumerate() {
            assert_eq!(frame["truncated"], i == 0);
            assert_eq!(frame["seq"], next);
            let bytes = STANDARD.decode(frame["data"].as_str().unwrap()).unwrap();
            assert_eq!(bytes, vec![b'A'; crate::MAX_DATA_BYTES]);
            next += bytes.len() as u64;
        }
        assert_eq!(next, snapshot["next_seq"]);
    }

    #[test]
    fn literal_echo_is_utf8_safe_and_has_no_escape_string_or_host_path() {
        let mut console = DemoConsole::default();
        for path in ["/", "../../private", "C:\\Users", ""] {
            assert_eq!(
                call(&mut console, json!({"op":"term.open","cwd":path}))[0]["code"],
                "permission_denied"
            );
        }
        for param in ["command", "env", "shell", "argv", "sid", "peer"] {
            let wire = json!({"op":"term.open", param:"no"});
            assert_eq!(call(&mut console, wire)[0]["code"], "invalid_frame");
        }
        assert_eq!(console.overview(), (0, 0));
        let first = call(&mut console, json!({"op":"term.open","title":"demo"}))[0]["term"].clone();
        let id = first["term_id"].clone();
        assert_eq!(first["shell"], "demo");
        let mut seq = first["next_seq"].as_u64().unwrap();
        assert_eq!(
            call(
                &mut console,
                json!({"op":"term.data","term_id":id,"data":"YQ=="})
            )[0]["code"],
            "not_attached"
        );
        call(
            &mut console,
            json!({"op":"term.attach","term_id":id,"since_seq":seq}),
        );
        let mut received = Vec::new();
        for raw in [
            &b"hello \xe4"[..],
            b"\xb8\x96\xe7\x95\x8c",
            b"\r",
            b"\n",
            b"\x1b]52;literal\x07\xc2\x9b",
        ] {
            let frames = call(
                &mut console,
                json!({"op":"term.data","term_id":id,"data":STANDARD.encode(raw)}),
            );
            for f in &frames[1..] {
                assert_eq!(f["seq"], seq);
                let data = STANDARD.decode(f["data"].as_str().unwrap()).unwrap();
                seq += data.len() as u64;
                received.extend_from_slice(&data);
            }
        }
        assert_eq!(
            String::from_utf8(received).unwrap(),
            "hello 世界\r\n�]52;literal��"
        );
        let outside = call(
            &mut console,
            json!({"op":"term.attach","term_id":id,"since_seq":seq+1}),
        );
        assert_eq!(outside[0]["code"], "invalid_input");
        call(&mut console, json!({"op":"term.close","term_id":id}));
        assert_eq!(console.overview(), (0, 0));
        assert_eq!(
            call(&mut console, json!({"op":"term.status","term_id":id}))[0]["code"],
            "not_found"
        );
    }
}
