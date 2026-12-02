//! Message-oriented wire adapter for an authorized, ordered terminal channel.
//! Create one [Connection] per transport connection and retain the same
//! [TerminalManager] for reconnects within its authorization scope.

use crate::{Attachment, OpenOptions, ReadEvent, TerminalInfo, TerminalManager, MAX_DATA_BYTES};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::{Deserialize, Serialize};
use std::{collections::HashMap, io, path::PathBuf, sync::Arc, time::Duration};
use uuid::Uuid;

pub const CHANNEL: &str = "rd.term.v1";
/// Limit applied to the raw incoming message before JSON parsing.
pub const MAX_REQUEST_BYTES: usize = 24 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Version {
    #[serde(rename = "rd.term.v1")]
    V1,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ClientFrame {
    pub v: Version,
    pub id: u32,
    #[serde(flatten)]
    pub command: Command,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "op", deny_unknown_fields)]
pub enum Command {
    #[serde(rename = "term.open")]
    Open {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<PathBuf>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cols: Option<u16>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        rows: Option<u16>,
    },
    #[serde(rename = "term.list")]
    List,
    #[serde(rename = "term.attach")]
    Attach {
        term_id: Uuid,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        since_seq: Option<u64>,
    },
    #[serde(rename = "term.detach")]
    Detach { term_id: Uuid },
    #[serde(rename = "term.resize")]
    Resize { term_id: Uuid, cols: u16, rows: u16 },
    #[serde(rename = "term.close")]
    Close { term_id: Uuid },
    #[serde(rename = "term.rename")]
    Rename { term_id: Uuid, title: String },
    #[serde(rename = "term.status")]
    Status { term_id: Uuid },
    #[serde(rename = "term.data")]
    Data { term_id: Uuid, data: String },
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ServerFrame {
    pub v: Version,
    /// Absent on asynchronous output and errors without a readable request.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<u32>,
    #[serde(flatten)]
    pub event: Event,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "op")]
pub enum Event {
    #[serde(rename = "term.info")]
    Info { term: TerminalInfo },
    #[serde(rename = "term.list")]
    List { tabs: Vec<TerminalInfo> },
    #[serde(rename = "term.ack")]
    Ack { term_id: Uuid },
    #[serde(rename = "term.data")]
    Data {
        term_id: Uuid,
        seq: u64,
        data: String,
        truncated: bool,
    },
    #[serde(rename = "term.end")]
    End { term_id: Uuid },
    #[serde(rename = "term.error")]
    Error(ProtocolError),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    InvalidFrame,
    TooLarge,
    InvalidInput,
    NotFound,
    NotAttached,
    Closed,
    Busy,
    PermissionDenied,
    Io,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ProtocolError {
    /// Present for asynchronous output errors, which have no request ID.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub term_id: Option<Uuid>,
    pub code: ErrorCode,
    pub message: String,
}

impl ProtocolError {
    pub(crate) fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self {
            term_id: None,
            code,
            message: message.into(),
        }
    }
}

impl From<io::Error> for ProtocolError {
    fn from(error: io::Error) -> Self {
        let code = match error.kind() {
            io::ErrorKind::InvalidInput | io::ErrorKind::InvalidData => ErrorCode::InvalidInput,
            io::ErrorKind::NotFound => ErrorCode::NotFound,
            io::ErrorKind::BrokenPipe => ErrorCode::Closed,
            io::ErrorKind::WouldBlock => ErrorCode::Busy,
            io::ErrorKind::PermissionDenied => ErrorCode::PermissionDenied,
            _ => ErrorCode::Io,
        };
        Self::new(code, error.to_string())
    }
}

impl ServerFrame {
    pub(crate) fn new(id: Option<u32>, event: Event) -> Self {
        Self {
            v: Version::V1,
            id,
            event,
        }
    }
}

impl ClientFrame {
    /// Perform wire validation before a backend sees any client-provided values.
    pub fn decode(wire: &[u8]) -> Result<Self, Box<ServerFrame>> {
        let invalid = |id, code, message| {
            Box::new(ServerFrame::new(
                id,
                Event::Error(ProtocolError::new(code, message)),
            ))
        };
        if wire.len() > MAX_REQUEST_BYTES {
            return Err(invalid(None, ErrorCode::TooLarge, "request exceeds 24 KiB"));
        }
        let req: Self = serde_json::from_slice(wire)
            .map_err(|_| invalid(None, ErrorCode::InvalidFrame, "invalid rd.term.v1 request"))?;
        if matches!(req.command, Command::Open { cwd: Some(_), .. }) {
            return Err(invalid(
                Some(req.id),
                ErrorCode::PermissionDenied,
                "a remote working directory is not supported",
            ));
        }
        Ok(req)
    }
}

/// The manager belongs to the authenticated authorization scope. The attachment
/// table belongs to this connection; dropping it detaches its readers.
pub struct Connection {
    manager: Arc<TerminalManager>,
    attachments: HashMap<Uuid, Attachment>,
}

impl Connection {
    pub fn new(manager: Arc<TerminalManager>) -> Self {
        Self {
            manager,
            attachments: HashMap::new(),
        }
    }

    /// Decode and execute one complete request. Serialize the returned frame
    /// to JSON and send it even for malformed requests.
    pub fn dispatch(&mut self, wire: &[u8]) -> ServerFrame {
        match ClientFrame::decode(wire) {
            Ok(request) => {
                let event = self.execute(request.command).unwrap_or_else(Event::Error);
                ServerFrame::new(Some(request.id), event)
            }
            Err(error) => *error,
        }
    }

    fn execute(&mut self, command: Command) -> Result<Event, ProtocolError> {
        Ok(match command {
            Command::Open {
                title,
                cwd,
                cols,
                rows,
            } => {
                let defaults = OpenOptions::default();
                let term = self.manager.open(OpenOptions {
                    title,
                    cwd,
                    cols: cols.unwrap_or(defaults.cols),
                    rows: rows.unwrap_or(defaults.rows),
                })?;
                Event::Info { term }
            }
            Command::List => Event::List {
                tabs: self.manager.list(),
            },
            Command::Attach { term_id, since_seq } => {
                let attachment = self.manager.attach(term_id, since_seq)?;
                let term = self.manager.status(term_id)?;
                self.attachments.insert(term_id, attachment);
                Event::Info { term }
            }
            Command::Detach { term_id } => {
                self.attachments.remove(&term_id);
                Event::Ack { term_id }
            }
            Command::Resize {
                term_id,
                cols,
                rows,
            } => Event::Info {
                term: self.manager.resize(term_id, cols, rows)?,
            },
            Command::Rename { term_id, title } => Event::Info {
                term: self.manager.rename(term_id, title)?,
            },
            Command::Status { term_id } => Event::Info {
                term: self.manager.status(term_id)?,
            },
            Command::Close { term_id } => {
                self.manager.close(term_id)?;
                self.attachments.remove(&term_id);
                Event::Ack { term_id }
            }
            Command::Data { term_id, data } => {
                let attachment = self.attachments.get(&term_id).ok_or_else(|| {
                    ProtocolError::new(
                        ErrorCode::NotAttached,
                        "attach this connection before sending input",
                    )
                })?;
                attachment.write(&decode_data(&data)?)?;
                Event::Ack { term_id }
            }
        })
    }

    /// Enumerate the tabs whose output this connection is currently consuming.
    pub fn attached_ids(&self) -> impl Iterator<Item = Uuid> + '_ {
        self.attachments.keys().copied()
    }

    /// Read replay and live output in sequence. Returns None on timeout.
    /// A returned term.end releases this connection's exhausted subscription.
    pub fn poll_output(
        &mut self,
        term_id: Uuid,
        timeout: Duration,
    ) -> io::Result<Option<ServerFrame>> {
        let attachment = self.attachments.get_mut(&term_id).ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::NotConnected,
                "no attachment for this terminal",
            )
        })?;
        let event = match attachment.read(timeout) {
            Ok(ReadEvent::Data {
                seq,
                bytes,
                truncated,
            }) => Event::Data {
                term_id,
                seq,
                data: STANDARD.encode(bytes),
                truncated,
            },
            Ok(ReadEvent::Timeout) => return Ok(None),
            Ok(ReadEvent::End) => {
                self.attachments.remove(&term_id);
                Event::End { term_id }
            }
            Err(error) => {
                self.attachments.remove(&term_id);
                let mut error = ProtocolError::from(error);
                error.term_id = Some(term_id);
                Event::Error(error)
            }
        };
        Ok(Some(ServerFrame::new(None, event)))
    }
}

pub(crate) fn decode_data(data: &str) -> Result<Vec<u8>, ProtocolError> {
    // With padding, an oversized payload can have the same encoded length
    // as a valid one; check both lengths.
    if data.len() > 4 * MAX_DATA_BYTES.div_ceil(3) {
        return Err(ProtocolError::new(
            ErrorCode::TooLarge,
            "input exceeds 16 KiB",
        ));
    }
    let bytes = STANDARD
        .decode(data)
        .map_err(|_| ProtocolError::new(ErrorCode::InvalidInput, "invalid standard base64"))?;
    if bytes.len() > MAX_DATA_BYTES {
        return Err(ProtocolError::new(
            ErrorCode::TooLarge,
            "input exceeds 16 KiB",
        ));
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    #[test]
    fn data_frames_preserve_arbitrary_bytes_and_cursors() {
        let term_id = Uuid::nil();
        let bytes = [0, 0x1b, 0xff, 0x80, 13, 10];
        let frame = ServerFrame::new(
            None,
            Event::Data {
                term_id,
                seq: 3400,
                data: STANDARD.encode(bytes),
                truncated: true,
            },
        );
        let wire = serde_json::to_vec(&frame).unwrap();
        let json: Value = serde_json::from_slice(&wire).unwrap();
        assert_eq!(json["v"], CHANNEL);
        assert_eq!(json["op"], "term.data");
        assert!(json.get("id").is_none());
        match serde_json::from_slice::<ServerFrame>(&wire).unwrap().event {
            Event::Data {
                term_id: id,
                seq,
                data,
                truncated,
            } => {
                assert_eq!(id, term_id);
                assert_eq!(seq, 3400);
                assert!(truncated);
                assert_eq!(decode_data(&data).unwrap(), bytes);
            }
            event => panic!("unexpected event: {event:?}"),
        }
    }

    #[test]
    fn rejects_bad_base64_and_both_size_boundaries() {
        assert!(matches!(
            decode_data("%%%"),
            Err(ProtocolError {
                code: ErrorCode::InvalidInput,
                ..
            })
        ));
        assert_eq!(
            decode_data(&STANDARD.encode(vec![0; MAX_DATA_BYTES]))
                .unwrap()
                .len(),
            MAX_DATA_BYTES
        );
        for size in [MAX_DATA_BYTES + 1, MAX_DATA_BYTES + 3] {
            let encoded = STANDARD.encode(vec![0; size]);
            assert!(matches!(
                decode_data(&encoded),
                Err(ProtocolError {
                    code: ErrorCode::TooLarge,
                    ..
                })
            ));
        }
    }

    #[test]
    fn rejects_bad_envelopes_before_dispatch() {
        let mut connection = Connection::new(Arc::new(TerminalManager::default()));
        let oversized = connection.dispatch(&vec![b' '; MAX_REQUEST_BYTES + 1]);
        assert!(matches!(
            oversized.event,
            Event::Error(ProtocolError {
                code: ErrorCode::TooLarge,
                ..
            })
        ));
        for wire in [
            json!({"v":"rd.term.v2","id":1,"op":"term.list"}),
            json!({"v":CHANNEL,"op":"term.list"}),
            json!({"v":CHANNEL,"id":7,"op":"term.unknown"}),
            json!({"v":CHANNEL,"id":7,"op":"term.attach","term_id":"bad-id"}),
        ] {
            let response = connection.dispatch(&serde_json::to_vec(&wire).unwrap());
            assert!(matches!(
                response.event,
                Event::Error(ProtocolError {
                    code: ErrorCode::InvalidFrame,
                    ..
                })
            ));
            assert!(response.id.is_none());
        }
    }

    #[test]
    fn input_requires_this_connections_attachment() {
        let mut connection = Connection::new(Arc::new(TerminalManager::default()));
        let input = ClientFrame {
            v: Version::V1,
            id: 9,
            command: Command::Data {
                term_id: Uuid::nil(),
                data: String::from("YQ=="),
            },
        };
        let response = connection.dispatch(&serde_json::to_vec(&input).unwrap());
        assert_eq!(response.id, Some(9));
        assert!(matches!(
            response.event,
            Event::Error(ProtocolError {
                code: ErrorCode::NotAttached,
                ..
            })
        ));
    }
    #[cfg(unix)]
    #[test]
    fn connection_drop_and_wire_replay_complete_a_real_shell_session() {
        use std::time::Instant;

        fn request(conn: &mut Connection, op: Value) -> Value {
            let mut wire = op;
            wire["v"] = json!(CHANNEL);
            wire["id"] = json!(1);
            let frame = conn.dispatch(&serde_json::to_vec(&wire).unwrap());
            assert_eq!(frame.id, Some(1));
            serde_json::to_value(frame).unwrap()
        }

        let manager = Arc::new(TerminalManager::default());
        let mut first = Connection::new(manager.clone());
        let mut second = Connection::new(manager);
        let info = request(&mut first, json!({"op":"term.open","title":"wire-test"}));
        assert_eq!(info["op"], "term.info");
        let id = &info["term"]["term_id"];
        let term_id: Uuid = serde_json::from_value(id.clone()).unwrap();
        assert_eq!(
            request(&mut second, json!({"op":"term.list"}))["tabs"][0]["term_id"],
            *id
        );
        assert_eq!(
            request(&mut first, json!({"op":"term.attach","term_id":id}))["term"]["attached"],
            true
        );
        assert_eq!(first.attached_ids().collect::<Vec<_>>(), vec![term_id]);
        let input = STANDARD.encode(b"printf 'WIRE-%s\\n' 1729; exit 7\r");
        let write = json!({"op":"term.data","term_id":id,"data":input});
        assert_eq!(request(&mut second, write.clone())["code"], "not_attached");
        assert_eq!(request(&mut first, write)["op"], "term.ack");
        drop(first);

        assert_eq!(
            request(&mut second, json!({"op":"term.status","term_id":id}))["term"]["attached"],
            false
        );
        assert_eq!(
            request(
                &mut second,
                json!({"op":"term.attach","term_id":id,"since_seq":0})
            )["op"],
            "term.info"
        );
        let deadline = Instant::now() + Duration::from_secs(45);
        let mut output = Vec::new();
        loop {
            assert!(
                Instant::now() < deadline,
                "timed out waiting for terminal EOF, retained output {:?}",
                String::from_utf8_lossy(&output)
            );
            if let Some(frame) = second
                .poll_output(term_id, Duration::from_millis(100))
                .unwrap()
            {
                match frame.event {
                    Event::Data {
                        seq,
                        data,
                        truncated,
                        ..
                    } => {
                        assert!(!truncated);
                        assert_eq!(seq, output.len() as u64);
                        output.extend(STANDARD.decode(data).unwrap());
                    }
                    Event::End { .. } => break,
                    event => panic!("unexpected frame {event:?}"),
                }
            }
        }
        assert!(String::from_utf8_lossy(&output).contains("WIRE-1729"));
        assert_eq!(second.attached_ids().count(), 0);
        assert_eq!(
            request(&mut second, json!({"op":"term.status","term_id":id}))["term"]["state"],
            json!({"state":"exited","code":7})
        );
        assert_eq!(
            request(&mut second, json!({"op":"term.close","term_id":id}))["op"],
            "term.ack"
        );
        assert_eq!(
            request(&mut second, json!({"op":"term.list"}))["tabs"],
            json!([])
        );
    }
}
