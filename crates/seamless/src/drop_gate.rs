//! Local broker for a *cooperating app's* file drop. No network deserializer,
//! filesystem access, ambient desktop events, or platform open-with fallback.
use std::{
    collections::HashSet,
    time::{Duration, Instant},
};

const MAX_FILES: usize = 16;
const MAX_USED: usize = 1024;
const LIFETIME: Duration = Duration::from_secs(10);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Direction {
    ToRemoteApp,
    ToLocalApp,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Attachment {
    /// Authenticated account and device identity of the window-sharing peer.
    pub account: String,
    pub peer_key: String,
    pub session: String,
    pub generation: u32,
    pub window: String,
    pub lease: u64,
    /// Native identity, not a window caption or a caller-supplied path.
    pub native_target: u64,
    pub target_pid: u32,
    /// Changed on any focus transition, even if the same window is focused again.
    pub focus_epoch: u64,
}

pub struct LiveTarget<'a> {
    pub attachment: &'a Attachment,
    pub signed_same_account: bool,
    pub enabled: bool,
    pub focused: bool,
    pub input_allowed: bool,
    pub cooperating_app: bool,
}

/// An opaque ID and digest from the transfer engine's completed, staged file.
/// These are intentionally neither local paths nor names received from peers.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StagedFile {
    pub receipt_id: [u8; 16],
    pub sha256: [u8; 32],
}

/// Construct only after validating the file-session signature and consent.
/// A separate file session is allowed, but never a different account or peer.
pub struct VerifiedTransfer<'a> {
    pub account: &'a str,
    pub peer_key: &'a str,
    pub session: &'a str,
    pub generation: u32,
    pub grant_epoch: u64,
    pub live: bool,
    pub signed_same_account: bool,
    pub direction: Direction,
    pub read: bool,
    pub write: bool,
    pub files: &'a [StagedFile],
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Denied {
    Unauthorized,
    UnsupportedApp,
    Unfocused,
    Stale,
    InvalidReceipt,
    NoPendingDrop,
    NotAcknowledged,
}

/// An app integration must bind its own native target and use the staged file
/// handles from its trusted transfer engine. Returning true means the app
/// acknowledged this drop, not that a notification was posted to the OS.
pub trait AppSink {
    fn drop_staged_files(
        &mut self,
        target: &Attachment,
        files: &[StagedFile],
        direction: Direction,
    ) -> bool;
}

struct Pending {
    target: Attachment,
    direction: Direction,
    transfer_session: String,
    transfer_generation: u32,
    transfer_grant_epoch: u64,
    files: Vec<StagedFile>,
    expires: Instant,
}

/// Per window-sharing session. Never make this broker global across peers.
#[derive(Default)]
pub struct DropGate {
    pending: Option<Pending>,
    used: HashSet<[u8; 16]>,
}

fn validate(target: &LiveTarget<'_>, transfer: &VerifiedTransfer<'_>) -> Result<(), Denied> {
    let a = target.attachment;
    if a.session.is_empty()
        || a.window.is_empty()
        || a.generation == 0
        || a.native_target == 0
        || a.target_pid == 0
        || a.lease == 0
        || transfer.session.is_empty()
        || transfer.generation == 0
    {
        return Err(Denied::Stale);
    }
    if a.account.is_empty()
        || a.peer_key.is_empty()
        || !transfer.live
        || !target.enabled
        || !target.input_allowed
        || !target.signed_same_account
        || !transfer.signed_same_account
        || target.attachment.account != transfer.account
        || target.attachment.peer_key != transfer.peer_key
        || !(match transfer.direction {
            Direction::ToRemoteApp => transfer.write,
            Direction::ToLocalApp => transfer.read,
        })
    {
        return Err(Denied::Unauthorized);
    }
    if !target.cooperating_app {
        return Err(Denied::UnsupportedApp);
    }
    if !target.focused {
        return Err(Denied::Unfocused);
    }
    Ok(())
}

impl DropGate {
    /// Only call after a real local drag or another explicit gesture. The
    /// target and transfer evidence come from live, authenticated subsystems.
    pub fn arm(
        &mut self,
        now: Instant,
        target: &LiveTarget<'_>,
        transfer: &VerifiedTransfer<'_>,
    ) -> Result<(), Denied> {
        self.cancel();
        validate(target, transfer)?;
        let files = transfer.files;
        if files.is_empty()
            || files.len() > MAX_FILES
            || self.used.len().saturating_add(files.len()) > MAX_USED
            || files.iter().enumerate().any(|(i, f)| {
                f.receipt_id == [0; 16]
                    || self.used.contains(&f.receipt_id)
                    || files[..i]
                        .iter()
                        .any(|existing| existing.receipt_id == f.receipt_id)
            })
        {
            return Err(Denied::InvalidReceipt);
        }
        let expires = now.checked_add(LIFETIME).ok_or(Denied::Stale)?;
        self.pending = Some(Pending {
            target: target.attachment.clone(),
            direction: transfer.direction,
            transfer_session: transfer.session.to_owned(),
            transfer_generation: transfer.generation,
            transfer_grant_epoch: transfer.grant_epoch,
            files: files.to_vec(),
            expires,
        });
        Ok(())
    }

    /// Disable, revoke, disconnect or detach cancels the staged operation.
    pub fn cancel(&mut self) {
        self.pending = None;
    }

    /// Consume before attempting delivery. Caller must perform target recheck
    /// and delivery on the app bridge's serialized UI/authority context.
    pub fn deliver(
        &mut self,
        now: Instant,
        target: &LiveTarget<'_>,
        transfer: &VerifiedTransfer<'_>,
        sink: &mut impl AppSink,
    ) -> Result<(), Denied> {
        let pending = self.pending.take().ok_or(Denied::NoPendingDrop)?;
        validate(target, transfer)?;
        if pending.expires <= now
            || pending.target != *target.attachment
            || pending.transfer_session != transfer.session
            || pending.transfer_generation != transfer.generation
            || pending.transfer_grant_epoch != transfer.grant_epoch
        {
            return Err(Denied::Stale);
        }
        if pending.direction != transfer.direction || pending.files.as_slice() != transfer.files {
            return Err(Denied::InvalidReceipt);
        }
        // Even a missing or negative ACK may have applied side effects in the
        // app. Never retry the same receipt IDs against another window.
        self.used.extend(pending.files.iter().map(|f| f.receipt_id));
        sink.drop_staged_files(&pending.target, &pending.files, pending.direction)
            .then_some(())
            .ok_or(Denied::NotAcknowledged)
    }
}
