use rd_seamless::{drop_gate::*, drop_handoff::*};
use sha2::{Digest, Sha256};
use std::time::Instant;

fn attachment() -> Attachment {
    Attachment {
        account: "a".into(),
        peer_key: "peer-key".into(),
        session: "seamless-session".into(),
        generation: 1,
        window: "selected-window".into(),
        lease: 17,
        native_target: 301,
        target_pid: 3000,
        focus_epoch: 2,
    }
}

fn target(attachment: &Attachment) -> LiveTarget<'_> {
    LiveTarget {
        attachment,
        signed_same_account: true,
        enabled: true,
        focused: true,
        input_allowed: true,
        cooperating_app: true,
    }
}

fn transfer(files: &[StagedFile], direction: Direction) -> VerifiedTransfer<'_> {
    VerifiedTransfer {
        account: "a",
        peer_key: "peer-key",
        session: "file-session",
        generation: 1,
        grant_epoch: 2,
        live: true,
        signed_same_account: true,
        direction,
        read: true,
        write: true,
        files,
    }
}

fn staged(id: u8, bytes: &[u8]) -> StagedBytes {
    StagedBytes {
        receipt: StagedFile {
            receipt_id: [id; 16],
            sha256: Sha256::digest(bytes).into(),
        },
        bytes: bytes.into(),
    }
}

struct Receiver {
    target: Attachment,
    imported: Vec<(Direction, Box<[u8]>)>,
    include_ack: bool,
}
impl AppImporter for Receiver {
    fn current_attachment(&self) -> Option<&Attachment> {
        Some(&self.target)
    }
    fn import(
        &mut self,
        expected: &Attachment,
        direction: Direction,
        files: &[StagedBytes],
    ) -> Option<Vec<[u8; 16]>> {
        assert_eq!(expected, &self.target);
        self.imported
            .extend(files.iter().map(|f| (direction, f.bytes.clone())));
        Some(if self.include_ack {
            files.iter().map(|f| f.receipt.receipt_id).collect()
        } else {
            vec![[255; 16]]
        })
    }
}

#[test]
fn cooperating_window_receives_verified_bytes_in_both_directions() {
    let selected = attachment();
    let target = target(&selected);
    let mut app = Receiver {
        target: selected.clone(),
        imported: vec![],
        include_ack: true,
    };
    let mut handoff = AppDropHandoff::default();
    let now = Instant::now();
    for (n, dir) in [Direction::ToRemoteApp, Direction::ToLocalApp]
        .into_iter()
        .enumerate()
    {
        let payload = staged(n as u8 + 1, b"contents");
        let files = [payload.receipt.clone()];
        let transfer = transfer(&files, dir);
        handoff.arm(now, &target, &transfer, vec![payload]).unwrap();
        assert_eq!(app.imported.len(), n);
        handoff.deliver(now, &target, &transfer, &mut app).unwrap();
        assert_eq!(app.imported[n], (dir, Box::from(&b"contents"[..])));
        assert_eq!(
            handoff.deliver(now, &target, &transfer, &mut app),
            Err(HandoffError::Authorization(Denied::NoPendingDrop))
        );
    }
}

#[test]
fn changed_payload_and_over_limit_batch_never_reach_an_app() {
    let selected = attachment();
    let target = target(&selected);
    let mut handoff = AppDropHandoff::default();
    let mut payload = staged(1, b"expected");
    let files = [payload.receipt.clone()];
    let transfer = transfer(&files, Direction::ToRemoteApp);
    let now = Instant::now();
    payload.bytes = Box::from(&b"tampered"[..]);
    assert_eq!(
        handoff.arm(now, &target, &transfer, vec![payload]),
        Err(HandoffError::PayloadMismatch)
    );
    let payload = StagedBytes {
        receipt: files[0].clone(),
        bytes: vec![0; 32 * 1024 * 1024 + 1].into_boxed_slice(),
    };
    assert_eq!(
        handoff.arm(now, &target, &transfer, vec![payload]),
        Err(HandoffError::BatchTooLarge)
    );
}

#[test]
fn stale_app_and_wrong_ack_do_not_allow_retry_or_retarget() {
    let selected = attachment();
    let target = target(&selected);
    let mut app = Receiver {
        target: selected.clone(),
        imported: vec![],
        include_ack: false,
    };
    let mut handoff = AppDropHandoff::default();
    let now = Instant::now();
    let files = [staged(1, b"contents").receipt];
    let transfer = transfer(&files, Direction::ToRemoteApp);
    handoff
        .arm(now, &target, &transfer, vec![staged(1, b"contents")])
        .unwrap();
    app.target.focus_epoch += 1;
    assert_eq!(
        handoff.deliver(now, &target, &transfer, &mut app),
        Err(HandoffError::Authorization(Denied::NotAcknowledged))
    );
    assert!(app.imported.is_empty());
    assert_eq!(
        handoff.arm(now, &target, &transfer, vec![staged(1, b"contents")]),
        Err(HandoffError::Authorization(Denied::InvalidReceipt))
    );

    app.target = selected.clone();
    let files = [staged(2, b"contents").receipt];
    let transfer = self::transfer(&files, Direction::ToRemoteApp);
    handoff
        .arm(now, &target, &transfer, vec![staged(2, b"contents")])
        .unwrap();
    assert_eq!(
        handoff.deliver(now, &target, &transfer, &mut app),
        Err(HandoffError::Authorization(Denied::NotAcknowledged))
    );
    assert_eq!(app.imported.len(), 1);
    assert_eq!(
        handoff.arm(now, &target, &transfer, vec![staged(2, b"contents")]),
        Err(HandoffError::Authorization(Denied::InvalidReceipt))
    );
}

#[test]
fn real_file_receiver_feeds_only_the_validated_snapshot_to_the_app() {
    use rd_transfer::{sha256_bytes, FileChunkHeader, FileOffer, FileReceiver, TransferError};
    use uuid::Uuid;
    let selected = attachment();
    let target = target(&selected);
    let mut app = Receiver {
        target: selected.clone(),
        imported: vec![],
        include_ack: true,
    };
    let dir = tempfile::tempdir().unwrap();
    let bytes = b"trusted transfer fixture";
    let digest: [u8; 32] = Sha256::digest(bytes).into();
    let file_id = Uuid::new_v4();
    let mut receiver = FileReceiver::new(
        FileOffer {
            file_id,
            name: "demo.txt".into(),
            size: bytes.len() as u64,
            sha256: sha256_bytes(bytes),
        },
        dir.path(),
    )
    .unwrap();
    assert!(matches!(
        receiver.verified_app_snapshot(1024),
        Err(TransferError::SizeMismatch { .. })
    ));
    let header = FileChunkHeader {
        version: 1,
        sid: Uuid::new_v4(),
        generation: 1,
        file_id,
        offset: 0,
    };
    receiver.write_chunk(header, bytes).unwrap();
    assert!(matches!(
        receiver.verified_app_snapshot(bytes.len() - 1),
        Err(TransferError::FileTooLarge { .. })
    ));
    let receipt = StagedFile {
        receipt_id: *file_id.as_bytes(),
        sha256: digest,
    };
    let payload = StagedBytes {
        receipt: receipt.clone(),
        bytes: receiver.verified_app_snapshot(1024).unwrap(),
    };
    assert!(!dir.path().join("demo.txt").exists());
    assert!(app.imported.is_empty());
    assert_eq!(
        receiver.commit().unwrap().status,
        rd_transfer::FileStatus::Complete
    );

    let files = [receipt];
    let transfer = transfer(&files, Direction::ToRemoteApp);
    let mut handoff = AppDropHandoff::default();
    let now = Instant::now();
    handoff.arm(now, &target, &transfer, vec![payload]).unwrap();
    handoff.deliver(now, &target, &transfer, &mut app).unwrap();
    assert_eq!(&*app.imported[0].1, bytes);
    assert_eq!(std::fs::read(dir.path().join("demo.txt")).unwrap(), bytes);
}
