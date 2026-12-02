//! Connection path preference and relay recheck state.
//!
//! Product order: LAN > IPv6 > IPv4/ICE (host/srflx/prflx) > TURN relay.
//! TURN is a fallback, not a peer of the direct paths.

use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum CandidateKind {
    Lan,
    Ipv6,
    Ipv4Host,
    ServerReflexive,
    PeerReflexive,
    Relay,
}

impl CandidateKind {
    pub fn rank(self) -> u8 {
        match self {
            Self::Lan => 0,
            Self::Ipv6 => 1,
            Self::Ipv4Host => 2,
            Self::ServerReflexive => 3,
            Self::PeerReflexive => 4,
            Self::Relay => 5,
        }
    }

    pub fn is_direct(self) -> bool {
        !matches!(self, Self::Relay)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate {
    pub kind: CandidateKind,
    pub address: SocketAddr,
    pub priority: u32,
}

impl Candidate {
    pub fn new(kind: CandidateKind, address: SocketAddr) -> Self {
        let priority = match address.ip() {
            IpAddr::V4(_) => 1,
            IpAddr::V6(_) => 2,
        };
        Self {
            kind,
            address,
            priority,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PathKind {
    Lan,
    Ipv6,
    P2p,
    Relay,
}

impl PathKind {
    pub fn label(self) -> &'static str {
        match self {
            Self::Lan => "LAN",
            Self::Ipv6 => "IPv6",
            Self::P2p => "P2P",
            Self::Relay => "RELAY",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PathDecision {
    pub path: PathKind,
    pub candidate: Candidate,
}

/// Pick the best candidate. Direct candidates always beat relay.
pub fn choose_path(candidates: &[Candidate]) -> Option<PathDecision> {
    let best = candidates
        .iter()
        .min_by_key(|c| (c.kind.rank(), std::cmp::Reverse(c.priority)))?;
    let path = match best.kind {
        CandidateKind::Lan => PathKind::Lan,
        CandidateKind::Ipv6 => PathKind::Ipv6,
        CandidateKind::Ipv4Host | CandidateKind::ServerReflexive | CandidateKind::PeerReflexive => {
            PathKind::P2p
        }
        CandidateKind::Relay => PathKind::Relay,
    };
    Some(PathDecision {
        path,
        candidate: best.clone(),
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PathPhase {
    Inviting,
    Approved,
    Checking,
    Securing,
    Active,
    Closing,
}

#[derive(Debug, Clone)]
pub struct PathMachine {
    phase: PathPhase,
    selected: Option<PathDecision>,
    relay: RelayRecheck,
}

impl PathMachine {
    pub fn new(now: Instant) -> Self {
        Self {
            phase: PathPhase::Inviting,
            selected: None,
            relay: RelayRecheck::new(now),
        }
    }

    pub fn phase(&self) -> PathPhase {
        self.phase
    }

    pub fn selected(&self) -> Option<&PathDecision> {
        self.selected.as_ref()
    }

    pub fn approve(&mut self) {
        if self.phase == PathPhase::Inviting {
            self.phase = PathPhase::Approved;
        }
    }

    pub fn start_checking(&mut self) {
        if matches!(self.phase, PathPhase::Approved | PathPhase::Checking) {
            self.phase = PathPhase::Checking;
        }
    }

    /// Choose a path and move to securing. Relay selection starts the recheck timer.
    pub fn select(&mut self, candidates: &[Candidate], now: Instant) -> Option<PathDecision> {
        let decision = choose_path(candidates)?;
        if decision.path == PathKind::Relay {
            self.relay = RelayRecheck::new(now);
        }
        self.phase = PathPhase::Securing;
        self.selected = Some(decision.clone());
        Some(decision)
    }

    pub fn secure(&mut self) {
        if self.phase == PathPhase::Securing {
            self.phase = PathPhase::Active;
        }
    }

    /// Relay can be rechecked while active. Returns true when a probe is due.
    pub fn relay_recheck_due(&mut self, now: Instant) -> bool {
        if self.selected.as_ref().map(|d| d.path) != Some(PathKind::Relay) {
            return false;
        }
        self.relay.due(now)
    }

    /// Record a failed relay recheck and back off.
    pub fn relay_recheck_failed(&mut self, now: Instant) {
        self.relay.failed(now);
    }

    /// Record a successful direct path during relay recheck.
    /// Returns true after the path has been stable for the required window.
    pub fn direct_path_stable(&mut self, now: Instant) -> bool {
        self.relay.direct_stable(now)
    }

    /// Switch to direct after a successful recheck.
    pub fn switch_to_direct(&mut self, decision: PathDecision) {
        self.selected = Some(decision);
        self.phase = PathPhase::Active;
        self.relay.reset();
    }

    pub fn close(&mut self) {
        self.phase = PathPhase::Closing;
    }
}

/// Relay recheck timer: first 30s, exponential to 5min, require 3s stable direct.
#[derive(Debug, Clone)]
pub struct RelayRecheck {
    next_at: Instant,
    interval: Duration,
    stable_since: Option<Instant>,
}

impl RelayRecheck {
    pub const INITIAL: Duration = Duration::from_secs(30);
    pub const MAX: Duration = Duration::from_secs(300);
    pub const STABLE: Duration = Duration::from_secs(3);

    pub fn new(now: Instant) -> Self {
        Self {
            next_at: now + Self::INITIAL,
            interval: Self::INITIAL,
            stable_since: None,
        }
    }

    pub fn due(&mut self, now: Instant) -> bool {
        if now >= self.next_at {
            // Move the deadline forward to avoid repeated firing while probing.
            self.next_at = now + self.interval;
            true
        } else {
            false
        }
    }

    pub fn failed(&mut self, now: Instant) {
        self.interval = (self.interval * 2).min(Self::MAX);
        self.next_at = now + self.interval;
        self.stable_since = None;
    }

    pub fn direct_stable(&mut self, now: Instant) -> bool {
        let since = *self.stable_since.get_or_insert(now);
        now.duration_since(since) >= Self::STABLE
    }

    pub fn reset(&mut self) {
        self.interval = Self::INITIAL;
        self.next_at = Instant::now() + Self::INITIAL;
        self.stable_since = None;
    }
}
