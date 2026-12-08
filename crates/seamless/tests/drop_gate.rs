use rd_seamless::drop_gate::*;
use std::time::{Duration, Instant};

fn attachment() -> Attachment {
    Attachment {
        account: "same-account".into(),
        peer_key: "authenticated-key".into(),
        session: "window-session".into(),
        generation: 2,
        window: "factory-generated-window-key".into(),
        lease: 17,
        native_target: 52,
        target_pid: 41,
        focus_epoch: 9,
    }
}
fn live(a: &Attachment) -> LiveTarget<'_> {
    LiveTarget {
        attachment: a,
        signed_same_account: true,
        enabled: true,
        focused: true,
        input_allowed: true,
        cooperating_app: true,
    }
}
fn staged(files: &[StagedFile], direction: Direction) -> VerifiedTransfer<'_> {
    VerifiedTransfer {
        account: "same-account",
        peer_key: "authenticated-key",
        session: "file-session",
        generation: 4,
        grant_epoch: 6,
        live: true,
        signed_same_account: true,
        direction,
        read: true,
        write: true,
        files,
    }
}
#[derive(Default)]
struct Sink {
    attempts: usize,
    ack: bool,
}
impl AppSink for Sink {
    fn drop_staged_files(&mut self, _: &Attachment, _: &[StagedFile], _: Direction) -> bool {
        self.attempts += 1;
        self.ack
    }
}
fn receipt(id: u8) -> [StagedFile; 1] {
    [StagedFile {
        receipt_id: [id; 16],
        sha256: [7; 32],
    }]
}

#[test]
fn both_directions_require_right_and_app_acknowledgement_then_consume() {
    let a = attachment();
    let t = live(&a);
    let now = Instant::now();
    let mut sink = Sink {
        ack: true,
        ..Sink::default()
    };
    let mut gate = DropGate::default();
    for (i, d) in [Direction::ToRemoteApp, Direction::ToLocalApp]
        .into_iter()
        .enumerate()
    {
        let files = receipt(i as u8 + 1);
        let mut f = staged(&files, d);
        match d {
            Direction::ToRemoteApp => f.read = false,
            Direction::ToLocalApp => f.write = false,
        }
        gate.arm(now, &t, &f).unwrap();
        gate.deliver(now, &t, &f, &mut sink).unwrap();
        assert_eq!(
            gate.deliver(now, &t, &f, &mut sink),
            Err(Denied::NoPendingDrop)
        );
    }
    assert_eq!(sink.attempts, 2);
    let files = receipt(3);
    let f = staged(&files, Direction::ToRemoteApp);
    gate.arm(now, &t, &f).unwrap();
    sink.ack = false;
    assert_eq!(
        gate.deliver(now, &t, &f, &mut sink),
        Err(Denied::NotAcknowledged)
    );
    assert_eq!(
        gate.deliver(now, &t, &f, &mut sink),
        Err(Denied::NoPendingDrop)
    );
    assert_eq!(gate.arm(now, &t, &f), Err(Denied::InvalidReceipt));
}

#[test]
fn peer_focus_lease_and_rights_are_rechecked_without_touching_app() {
    let a = attachment();
    let t = live(&a);
    let now = Instant::now();
    let files = receipt(1);
    let f = staged(&files, Direction::ToRemoteApp);
    let mut gate = DropGate::default();
    let mut sink = Sink::default();
    let mut other = a.clone();
    other.lease += 1;
    let mut refocused = a.clone();
    refocused.focus_epoch += 1;
    let mut restarted = a.clone();
    restarted.generation += 1;
    let wrong_window = Attachment {
        native_target: 99,
        ..a.clone()
    };
    let wrong_pid = Attachment {
        target_pid: 99,
        ..a.clone()
    };
    for changed in [&other, &refocused, &restarted, &wrong_window, &wrong_pid] {
        gate.arm(now, &t, &f).unwrap();
        assert_eq!(
            gate.deliver(now, &live(changed), &f, &mut sink),
            Err(Denied::Stale)
        );
    }
    for (bad, why) in [
        (
            LiveTarget {
                focused: false,
                ..live(&a)
            },
            Denied::Unfocused,
        ),
        (
            LiveTarget {
                enabled: false,
                ..live(&a)
            },
            Denied::Unauthorized,
        ),
        (
            LiveTarget {
                input_allowed: false,
                ..live(&a)
            },
            Denied::Unauthorized,
        ),
        (
            LiveTarget {
                cooperating_app: false,
                ..live(&a)
            },
            Denied::UnsupportedApp,
        ),
    ] {
        gate.arm(now, &t, &f).unwrap();
        assert_eq!(gate.deliver(now, &bad, &f, &mut sink), Err(why));
    }
    for bad in [
        VerifiedTransfer {
            account: "different",
            ..staged(&files, f.direction)
        },
        VerifiedTransfer {
            peer_key: "rotated",
            ..staged(&files, f.direction)
        },
        VerifiedTransfer {
            signed_same_account: false,
            ..staged(&files, f.direction)
        },
        VerifiedTransfer {
            write: false,
            ..staged(&files, f.direction)
        },
    ] {
        gate.arm(now, &t, &f).unwrap();
        assert_eq!(
            gate.deliver(now, &t, &bad, &mut sink),
            Err(Denied::Unauthorized)
        );
    }
    assert_eq!(sink.attempts, 0);
}

#[test]
fn expiry_cancel_swap_and_duplicate_fail_closed() {
    let a = attachment();
    let t = live(&a);
    let files = receipt(1);
    let f = staged(&files, Direction::ToRemoteApp);
    let mut gate = DropGate::default();
    let mut sink = Sink::default();
    let now = Instant::now();
    gate.arm(now, &t, &f).unwrap();
    assert_eq!(
        gate.deliver(now + Duration::from_secs(10), &t, &f, &mut sink),
        Err(Denied::Stale)
    );
    gate.arm(now, &t, &f).unwrap();
    gate.cancel();
    assert_eq!(
        gate.deliver(now, &t, &f, &mut sink),
        Err(Denied::NoPendingDrop)
    );
    gate.arm(now, &t, &f).unwrap();
    let tampered = [StagedFile {
        sha256: [8; 32],
        ..files[0].clone()
    }];
    assert_eq!(
        gate.deliver(now, &t, &staged(&tampered, f.direction), &mut sink),
        Err(Denied::InvalidReceipt)
    );
    let dup = [files[0].clone(), files[0].clone()];
    assert_eq!(
        gate.arm(now, &t, &staged(&dup, f.direction)),
        Err(Denied::InvalidReceipt)
    );
    assert_eq!(sink.attempts, 0);
}

#[test]
fn current_separate_transfer_must_match_the_verified_receipt() {
    let a = attachment();
    let t = live(&a);
    let files = receipt(1);
    let f = staged(&files, Direction::ToRemoteApp);
    let mut gate = DropGate::default();
    let mut sink = Sink::default();
    let now = Instant::now();
    for bad in [
        VerifiedTransfer {
            session: "different-file-session",
            ..staged(&files, f.direction)
        },
        VerifiedTransfer {
            generation: 11,
            ..staged(&files, f.direction)
        },
        VerifiedTransfer {
            grant_epoch: 42,
            ..staged(&files, f.direction)
        },
    ] {
        gate.arm(now, &t, &f).unwrap();
        assert_eq!(gate.deliver(now, &t, &bad, &mut sink), Err(Denied::Stale));
    }
    gate.arm(now, &t, &f).unwrap();
    let revoked = VerifiedTransfer {
        live: false,
        ..staged(&files, f.direction)
    };
    assert_eq!(
        gate.deliver(now, &t, &revoked, &mut sink),
        Err(Denied::Unauthorized)
    );
    assert_eq!(sink.attempts, 0);
}
