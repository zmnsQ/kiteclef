//! Local handoff to an explicitly cooperating app. This does not register a
//! network command, read arbitrary paths, or simulate operating-system drops.
use crate::drop_gate::{
    AppSink, Attachment, Denied, Direction, DropGate, LiveTarget, StagedFile, VerifiedTransfer,
};
use sha2::{Digest, Sha256};
use std::time::Instant;

const MAX_BATCH_BYTES: usize = 32 * 1024 * 1024;

pub struct StagedBytes {
    pub receipt: StagedFile,
    pub bytes: Box<[u8]>,
}

/// A local adapter owned by the target app, with a live native identity. The
/// acknowledgement must list the exact receipts it actually imported.
/// Implementations must check identity, focus and acceptance on their UI queue.
pub trait AppImporter {
    fn current_attachment(&self) -> Option<&Attachment>;
    fn import(
        &mut self,
        expected: &Attachment,
        direction: Direction,
        verified: &[StagedBytes],
    ) -> Option<Vec<[u8; 16]>>;
}

#[derive(Debug, PartialEq, Eq)]
pub enum HandoffError {
    Authorization(Denied),
    BatchTooLarge,
    PayloadMismatch,
}

impl From<Denied> for HandoffError {
    fn from(denied: Denied) -> Self {
        Self::Authorization(denied)
    }
}

#[derive(Default)]
pub struct AppDropHandoff {
    gate: DropGate,
    batch: Option<Vec<StagedBytes>>,
}

impl AppDropHandoff {
    /// Takes immutable payload ownership after a local gesture and completed
    /// signed transfer. No bytes reach the importer during staging.
    pub fn arm(
        &mut self,
        now: Instant,
        target: &LiveTarget<'_>,
        transfer: &VerifiedTransfer<'_>,
        batch: Vec<StagedBytes>,
    ) -> Result<(), HandoffError> {
        self.cancel();
        self.gate.arm(now, target, transfer)?;
        if let Err(error) = verify_batch(transfer.files, &batch) {
            self.gate.cancel();
            return Err(error);
        }
        self.batch = Some(batch);
        Ok(())
    }

    pub fn cancel(&mut self) {
        self.gate.cancel();
        self.batch = None;
    }

    pub fn deliver(
        &mut self,
        now: Instant,
        target: &LiveTarget<'_>,
        transfer: &VerifiedTransfer<'_>,
        app: &mut impl AppImporter,
    ) -> Result<(), HandoffError> {
        let batch = self.batch.take().ok_or(Denied::NoPendingDrop)?;
        self.gate
            .deliver(now, target, transfer, &mut ImportSink { app, batch })?;
        Ok(())
    }
}

fn verify_batch(expected: &[StagedFile], batch: &[StagedBytes]) -> Result<(), HandoffError> {
    if expected.len() != batch.len() || !expected.iter().zip(batch).all(|(r, b)| *r == b.receipt) {
        return Err(HandoffError::PayloadMismatch);
    }
    let total = batch
        .iter()
        .try_fold(0usize, |size, file| size.checked_add(file.bytes.len()));
    if total.is_none_or(|bytes| bytes > MAX_BATCH_BYTES) {
        return Err(HandoffError::BatchTooLarge);
    }
    for file in batch {
        let digest: [u8; 32] = Sha256::digest(&file.bytes).into();
        if digest != file.receipt.sha256 {
            return Err(HandoffError::PayloadMismatch);
        }
    }
    Ok(())
}

struct ImportSink<'a, A> {
    app: &'a mut A,
    batch: Vec<StagedBytes>,
}

impl<A: AppImporter> AppSink for ImportSink<'_, A> {
    fn drop_staged_files(
        &mut self,
        target: &Attachment,
        files: &[StagedFile],
        direction: Direction,
    ) -> bool {
        if self.app.current_attachment() != Some(target) {
            return false;
        }
        let Some(ack) = self.app.import(target, direction, &self.batch) else {
            return false;
        };
        ack.into_iter().eq(files.iter().map(|file| file.receipt_id))
    }
}
