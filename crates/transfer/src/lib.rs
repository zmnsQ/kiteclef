//! rd.file.v1 file transfer and clipboard synchronization.
//!
//! File chunk wire format (45-byte header):
//!   version  u8   0x01
//!   sid      16 bytes
//!   generation u32 big-endian
//!   file_id  16 bytes
//!   offset   u64 big-endian
//!   payload  1..=12288 bytes
//!
//! File control messages follow protocol/v1/channel.schema.json:
//! file.offer { file_id, name, size, sha256 }
//! file.accept{ file_id, next_offset }
//! file.commit{ file_id }
//! file.result{ file_id, status: complete|rejected|failed }

use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use thiserror::Error;
use uuid::Uuid;

pub const FILE_HEADER_LEN: usize = 45;
pub const FILE_CHUNK_MIN: usize = 1;
pub const FILE_CHUNK_MAX: usize = 12_288;
pub const BACKPRESSURE_HIGH: u64 = 256 * 1024;
pub const BACKPRESSURE_LOW: u64 = 64 * 1024;
pub const CLIPBOARD_TEXT_MAX_CHARS: usize = 2048;

#[derive(Debug, Error)]
pub enum TransferError {
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
    #[error("chunk too short: {0} bytes")]
    ChunkTooShort(usize),
    #[error("chunk payload length out of range: {0}")]
    ChunkLength(usize),
    #[error("unsupported chunk version: {0}")]
    UnsupportedVersion(u8),
    #[error("file id mismatch")]
    FileIdMismatch,
    #[error("offset mismatch: expected {expected}, got {actual}")]
    OffsetMismatch { expected: u64, actual: u64 },
    #[error("file too large: size {size}, received {received}")]
    FileTooLarge { size: u64, received: u64 },
    #[error("size mismatch: expected {expected}, got {actual}")]
    SizeMismatch { expected: u64, actual: u64 },
    #[error("sha256 mismatch")]
    Sha256Mismatch,
    #[error("invalid file name")]
    InvalidFileName,
    #[error("clipboard text too long: {0} chars")]
    ClipboardTooLong(usize),
}

pub type Result<T> = std::result::Result<T, TransferError>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FileChunkHeader {
    pub version: u8,
    pub sid: Uuid,
    pub generation: u32,
    pub file_id: Uuid,
    pub offset: u64,
}

/// Encode the exact 45-byte header plus payload.
pub fn encode_file_chunk(
    sid: Uuid,
    generation: u32,
    file_id: Uuid,
    offset: u64,
    payload: &[u8],
) -> Result<Vec<u8>> {
    if !(FILE_CHUNK_MIN..=FILE_CHUNK_MAX).contains(&payload.len()) {
        return Err(TransferError::ChunkLength(payload.len()));
    }
    let mut out = Vec::with_capacity(FILE_HEADER_LEN + payload.len());
    out.push(0x01);
    out.extend_from_slice(sid.as_bytes());
    out.extend_from_slice(&generation.to_be_bytes());
    out.extend_from_slice(file_id.as_bytes());
    out.extend_from_slice(&offset.to_be_bytes());
    out.extend_from_slice(payload);
    Ok(out)
}

/// Decode a chunk. The returned payload borrows from the input.
pub fn decode_file_chunk(bytes: &[u8]) -> Result<(FileChunkHeader, &[u8])> {
    if bytes.len() < FILE_HEADER_LEN + FILE_CHUNK_MIN {
        return Err(TransferError::ChunkTooShort(bytes.len()));
    }
    let version = bytes[0];
    if version != 0x01 {
        return Err(TransferError::UnsupportedVersion(version));
    }
    let sid = Uuid::from_slice(&bytes[1..17]).expect("16 bytes");
    let generation = u32::from_be_bytes(bytes[17..21].try_into().expect("4 bytes"));
    let file_id = Uuid::from_slice(&bytes[21..37]).expect("16 bytes");
    let offset = u64::from_be_bytes(bytes[37..45].try_into().expect("8 bytes"));
    let payload = &bytes[FILE_HEADER_LEN..];
    if !(FILE_CHUNK_MIN..=FILE_CHUNK_MAX).contains(&payload.len()) {
        return Err(TransferError::ChunkLength(payload.len()));
    }
    Ok((
        FileChunkHeader {
            version,
            sid,
            generation,
            file_id,
            offset,
        },
        payload,
    ))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileOffer {
    pub file_id: Uuid,
    pub name: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileAccept {
    pub file_id: Uuid,
    pub next_offset: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileCommit {
    pub file_id: Uuid,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileResult {
    pub file_id: Uuid,
    pub status: FileStatus,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FileStatus {
    Complete,
    Rejected,
    Failed,
}

/// Receives one file into a temp file and atomically persists on commit.
pub struct FileReceiver {
    offer: FileOffer,
    temp_path: PathBuf,
    final_path: PathBuf,
    file: File,
    received: u64,
}

impl FileReceiver {
    pub fn new(offer: FileOffer, dest_dir: impl AsRef<Path>) -> Result<Self> {
        let dest_dir = dest_dir.as_ref();
        fs::create_dir_all(dest_dir)?;
        let name = sanitize_name(&offer.name)?;
        let final_path = dest_dir.join(name);
        let temp_path = dest_dir.join(format!(".{}.part", offer.file_id));
        let file = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(&temp_path)?;
        let received = file.metadata()?.len();
        if received > offer.size {
            return Err(TransferError::FileTooLarge {
                size: offer.size,
                received,
            });
        }
        let mut receiver = Self {
            offer,
            temp_path,
            final_path,
            file,
            received,
        };
        receiver.file.seek(SeekFrom::Start(received))?;
        Ok(receiver)
    }

    pub fn offer(&self) -> &FileOffer {
        &self.offer
    }

    pub fn received(&self) -> u64 {
        self.received
    }

    pub fn accept(&self) -> FileAccept {
        FileAccept {
            file_id: self.offer.file_id,
            next_offset: self.received,
        }
    }

    pub fn write_chunk(&mut self, header: FileChunkHeader, payload: &[u8]) -> Result<()> {
        if header.file_id != self.offer.file_id {
            return Err(TransferError::FileIdMismatch);
        }
        if header.offset != self.received {
            return Err(TransferError::OffsetMismatch {
                expected: self.received,
                actual: header.offset,
            });
        }
        let next = self.received + payload.len() as u64;
        if next > self.offer.size {
            return Err(TransferError::FileTooLarge {
                size: self.offer.size,
                received: next,
            });
        }
        self.file.write_all(payload)?;
        self.received = next;
        Ok(())
    }

    /// Read a bounded immutable copy from the already-open receiver. An
    /// application handoff must separately check the signed commit, file
    /// grant and exact app window. This does not deliver or commit the file.
    pub fn verified_app_snapshot(&mut self, max_bytes: usize) -> Result<Box<[u8]>> {
        const MAX_APP_SNAPSHOT: usize = 32 * 1024 * 1024;
        let limit = max_bytes.min(MAX_APP_SNAPSHOT) as u64;
        if self.offer.size > limit {
            return Err(TransferError::FileTooLarge {
                size: limit,
                received: self.offer.size,
            });
        }
        if self.received != self.offer.size {
            return Err(TransferError::SizeMismatch {
                expected: self.offer.size,
                actual: self.received,
            });
        }
        self.file.flush()?;
        let original = self.file.stream_position()?;
        let result = (|| {
            self.file.seek(SeekFrom::Start(0))?;
            let mut bytes = Vec::with_capacity(self.offer.size as usize);
            (&mut self.file)
                .take(self.offer.size + 1)
                .read_to_end(&mut bytes)?;
            if bytes.len() as u64 != self.offer.size {
                return Err(TransferError::SizeMismatch {
                    expected: self.offer.size,
                    actual: bytes.len() as u64,
                });
            }
            if !sha256_bytes(&bytes).eq_ignore_ascii_case(&self.offer.sha256) {
                return Err(TransferError::Sha256Mismatch);
            }
            Ok(bytes.into_boxed_slice())
        })();
        self.file.seek(SeekFrom::Start(original))?;
        result
    }

    pub fn commit(mut self) -> Result<FileResult> {
        self.file.flush()?;
        if self.received != self.offer.size {
            return Err(TransferError::SizeMismatch {
                expected: self.offer.size,
                actual: self.received,
            });
        }
        let actual = sha256_file(&self.temp_path)?;
        if !actual.eq_ignore_ascii_case(&self.offer.sha256) {
            return Err(TransferError::Sha256Mismatch);
        }
        // Atomic replace on the same filesystem.
        fs::rename(&self.temp_path, &self.final_path)?;
        Ok(FileResult {
            file_id: self.offer.file_id,
            status: FileStatus::Complete,
        })
    }

    pub fn reject(self) -> FileResult {
        let _ = fs::remove_file(&self.temp_path);
        FileResult {
            file_id: self.offer.file_id,
            status: FileStatus::Rejected,
        }
    }
}

pub fn sha256_file(path: impl AsRef<Path>) -> Result<String> {
    let mut f = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex_lower(&hasher.finalize()))
}

pub fn sha256_bytes(bytes: &[u8]) -> String {
    hex_lower(&Sha256::digest(bytes))
}

fn hex_lower(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write;
        write!(&mut s, "{b:02x}").expect("hex write");
    }
    s
}

fn sanitize_name(name: &str) -> Result<String> {
    let name = name.trim();
    if name.is_empty()
        || name == "."
        || name == ".."
        || name.contains('/')
        || name.contains('\\')
        || name.contains('\0')
    {
        return Err(TransferError::InvalidFileName);
    }
    Ok(name.to_string())
}

/// DataChannel send-buffer backpressure state machine.
#[derive(Debug, Clone)]
pub struct Backpressure {
    outstanding: u64,
    paused: bool,
}

impl Default for Backpressure {
    fn default() -> Self {
        Self::new()
    }
}

impl Backpressure {
    pub fn new() -> Self {
        Self {
            outstanding: 0,
            paused: false,
        }
    }

    pub fn outstanding(&self) -> u64 {
        self.outstanding
    }

    pub fn is_paused(&self) -> bool {
        self.paused
    }

    pub fn can_send(&self) -> bool {
        !self.paused
    }

    /// Account for bytes handed to the channel. Returns true if this
    /// transition crossed the high-water mark and sending must pause.
    pub fn on_queued(&mut self, bytes: u64) -> bool {
        self.outstanding = self.outstanding.saturating_add(bytes);
        if !self.paused && self.outstanding >= BACKPRESSURE_HIGH {
            self.paused = true;
            true
        } else {
            false
        }
    }

    /// Account for bytes acknowledged by the channel. Returns true if this
    /// transition crossed the low-water mark and sending may resume.
    pub fn on_flushed(&mut self, bytes: u64) -> bool {
        self.outstanding = self.outstanding.saturating_sub(bytes);
        if self.paused && self.outstanding <= BACKPRESSURE_LOW {
            self.paused = false;
            true
        } else {
            false
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ClipboardDirection {
    Off,
    Send,
    Receive,
    Both,
}

impl ClipboardDirection {
    fn can_send(self) -> bool {
        matches!(self, Self::Send | Self::Both)
    }
    fn can_receive(self) -> bool {
        matches!(self, Self::Receive | Self::Both)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardText {
    pub text: String,
}

/// Direction-aware clipboard synchronization with echo suppression.
#[derive(Debug, Clone)]
pub struct ClipboardSync {
    direction: ClipboardDirection,
    last_hash: Option<[u8; 32]>,
}

impl ClipboardSync {
    pub fn new(direction: ClipboardDirection) -> Self {
        Self {
            direction,
            last_hash: None,
        }
    }

    pub fn direction(&self) -> ClipboardDirection {
        self.direction
    }

    pub fn set_direction(&mut self, direction: ClipboardDirection) {
        self.direction = direction;
    }

    pub fn outbound(&mut self, text: &str) -> Result<Option<ClipboardText>> {
        if !self.direction.can_send() {
            return Ok(None);
        }
        validate_clipboard(text)?;
        let hash = sha256_bytes(text.as_bytes());
        let hash = hex_to_32(&hash);
        if self.last_hash == Some(hash) {
            return Ok(None);
        }
        self.last_hash = Some(hash);
        Ok(Some(ClipboardText {
            text: text.to_string(),
        }))
    }

    pub fn inbound(&mut self, text: &str) -> Result<Option<String>> {
        if !self.direction.can_receive() {
            return Ok(None);
        }
        validate_clipboard(text)?;
        let hash = hex_to_32(&sha256_bytes(text.as_bytes()));
        if self.last_hash == Some(hash) {
            return Ok(None);
        }
        self.last_hash = Some(hash);
        Ok(Some(text.to_string()))
    }
}

fn validate_clipboard(text: &str) -> Result<()> {
    let chars = text.chars().count();
    if chars > CLIPBOARD_TEXT_MAX_CHARS {
        return Err(TransferError::ClipboardTooLong(chars));
    }
    Ok(())
}

fn hex_to_32(hex: &str) -> [u8; 32] {
    let mut out = [0u8; 32];
    for i in 0..32 {
        out[i] = u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).expect("hex");
    }
    out
}
