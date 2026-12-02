//! Session generation and replay protection for signed endpoint frames.

use std::collections::HashSet;

use serde_json::Value;
use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum GenerationReject {
    #[error("missing field: {0}")]
    Missing(&'static str),
    #[error("unsupported version: {0}")]
    Version(u64),
    #[error("invalid uuid: {0}")]
    Uuid(String),
    #[error("session id mismatch")]
    WrongSession,
    #[error("stale generation: current {current}, frame {frame}")]
    StaleGeneration { current: u32, frame: u32 },
    #[error("duplicate frame")]
    Duplicate,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameMeta {
    pub sid: Uuid,
    pub generation: u32,
    pub from: Uuid,
    pub id: Uuid,
}

/// Tracks the current sid/generation and rejects duplicates per (from,id).
pub struct GenerationGuard {
    sid: Uuid,
    generation: u32,
    seen: HashSet<(Uuid, Uuid)>,
    max_seen: usize,
}

impl GenerationGuard {
    pub fn new(sid: Uuid) -> Self {
        Self {
            sid,
            generation: 1,
            seen: HashSet::new(),
            max_seen: 4096,
        }
    }

    pub fn sid(&self) -> Uuid {
        self.sid
    }

    pub fn generation(&self) -> u32 {
        self.generation
    }

    /// Start a new session. The caller must have already stopped the old engine.
    pub fn new_session(&mut self, sid: Uuid) {
        self.sid = sid;
        self.generation = 1;
        self.seen.clear();
    }

    /// Advance to the next generation (ICE restart or re-invite).
    pub fn next_generation(&mut self) -> u32 {
        self.generation = self.generation.saturating_add(1);
        self.generation
    }

    /// Validate a frame. Must be called before signature verification or after;
    /// either way the duplicate is only inserted on success.
    pub fn accept(&mut self, frame: &Value) -> Result<FrameMeta, GenerationReject> {
        let v = frame
            .get("v")
            .and_then(Value::as_u64)
            .ok_or(GenerationReject::Missing("v"))?;
        if v != 1 {
            return Err(GenerationReject::Version(v));
        }
        let sid = parse_uuid(frame, "sid")?;
        if sid != self.sid {
            return Err(GenerationReject::WrongSession);
        }
        let generation = frame
            .get("generation")
            .and_then(Value::as_u64)
            .ok_or(GenerationReject::Missing("generation"))? as u32;
        if generation != self.generation {
            return Err(GenerationReject::StaleGeneration {
                current: self.generation,
                frame: generation,
            });
        }
        let from = parse_uuid(frame, "from")?;
        let id = parse_uuid(frame, "id")?;
        if self.seen.contains(&(from, id)) {
            return Err(GenerationReject::Duplicate);
        }
        if self.seen.len() >= self.max_seen {
            // Bound memory; drop oldest is not needed for v1 frame rates.
            self.seen.clear();
        }
        self.seen.insert((from, id));
        Ok(FrameMeta {
            sid,
            generation,
            from,
            id,
        })
    }

    pub fn seen_count(&self) -> usize {
        self.seen.len()
    }
}

fn parse_uuid(frame: &Value, key: &'static str) -> Result<Uuid, GenerationReject> {
    let s = frame
        .get(key)
        .and_then(Value::as_str)
        .ok_or(GenerationReject::Missing(key))?;
    Uuid::parse_str(s).map_err(|e| GenerationReject::Uuid(e.to_string()))
}
