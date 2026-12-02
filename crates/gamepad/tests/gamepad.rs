use rd_gamepad::*;
use std::{cell::RefCell, io, rc::Rc, time::Duration};
fn now(ms: u64) -> Duration {
    Duration::from_millis(ms)
}
fn f(slot: u8, generation: u32, seq: u32, input: Input) -> Frame {
    Frame {
        slot,
        generation,
        seq,
        input,
    }
}
fn state() -> PadState {
    PadState {
        buttons: button::MASK,
        sticks: [i16::MIN, -12, 34, i16::MAX],
        triggers: [0, 255],
        dpad: dpad::UP | dpad::RIGHT,
    }
}
fn motor() -> Motors {
    Motors {
        left: 0xe234,
        right: 0x1256,
        duration_ms: 30,
    }
}

#[test]
fn wire_golden_and_lengths() {
    let frame = f(3, 2, 1, Input::State(state()));
    assert_eq!(
        frame.encode().unwrap(),
        [
            0x11, 3, 0, 0, 0, 2, 0, 0, 0, 1, 0xf7, 0xf0, 0x80, 0, 0xff, 0xf4, 0, 34, 0x7f, 0xff, 0,
            255, 9
        ]
    );
    for input in [
        Input::Connect,
        Input::State(state()),
        Input::Rumble(motor()),
        Input::Disconnect,
    ] {
        let frame = f(2, u32::MAX, 0, input);
        let wire = frame.encode().unwrap();
        assert_eq!(Frame::decode(&wire).unwrap(), frame);
        for len in 0..wire.len() {
            assert!(Frame::decode(&wire[..len]).is_err());
        }
        let mut extra = wire.clone();
        extra.push(0);
        assert!(Frame::decode(&extra).is_err());
        for (i, v) in [(0, 0xff), (1, 4)] {
            let mut bad = wire.clone();
            bad[i] = v;
            assert!(Frame::decode(&bad).is_err());
        }
    }
    assert!(f(0, 0, 1, Input::Connect).encode().is_err());
    for s in [
        PadState {
            buttons: 1,
            ..state()
        },
        PadState {
            dpad: 0x10,
            ..state()
        },
    ] {
        assert!(f(0, 0, 1, Input::State(s)).encode().is_err());
    }
}

#[test]
fn four_slots_rumble_expiry_reordering_and_disconnect() {
    let mut bank = Bank::default();
    for slot in 0..4 {
        bank.apply(f(slot, 8, 0, Input::Connect), now(10))
            .unwrap()
            .unwrap();
        bank.apply(f(slot, 8, 1, Input::State(state())), now(20))
            .unwrap()
            .unwrap();
        bank.apply(f(slot, 8, 3, Input::Rumble(motor())), now(30))
            .unwrap()
            .unwrap();
    }
    assert!(bank
        .apply(f(2, 8, 1, Input::State(PadState::default())), now(40))
        .unwrap()
        .is_none());
    assert!(bank
        .apply(f(2, 8, 2, Input::Rumble(Motors::default())), now(40))
        .unwrap()
        .is_none());
    let up = bank
        .apply(f(1, 8, 2, Input::Disconnect), now(40))
        .unwrap()
        .unwrap();
    assert_eq!(
        up,
        Update {
            slot: 1,
            connected: false,
            state: PadState::default(),
            motors: Motors::default()
        }
    );
    assert_eq!(bank.snapshot(2).unwrap().motors, motor());
    assert!(bank.tick(now(59), now(100)).is_empty());
    let stops = bank.tick(now(60), now(100));
    assert_eq!(stops.len(), 3);
    assert!(stops
        .iter()
        .all(|s| s.connected && s.state == state() && s.motors == Motors::default()));
    bank.apply(f(0, 8, 2, Input::State(state())), now(80))
        .unwrap()
        .unwrap();
    assert_eq!(bank.tick(now(120), now(100)).len(), 2);
    assert!(bank
        .apply(f(2, 8, 0, Input::Connect), now(121))
        .unwrap()
        .is_none());
    assert!(bank
        .apply(f(2, 8, 9, Input::State(state())), now(122))
        .unwrap()
        .is_none());
    bank.apply(f(2, 9, 0, Input::Connect), now(123))
        .unwrap()
        .unwrap();
    assert!(bank
        .apply(f(2, 8, 10, Input::Rumble(motor())), now(124))
        .unwrap()
        .is_none());
    assert_eq!(bank.disconnect_all().len(), 2);
    assert!(bank.disconnect_all().is_empty());
}

#[test]
fn generation_and_sequence_wrap() {
    let mut bank = Bank::default();
    for g in [u32::MAX, 0] {
        assert!(bank
            .apply(f(0, g, 0, Input::Connect), now(0))
            .unwrap()
            .is_some());
        for seq in [i32::MAX as u32, u32::MAX - 1, u32::MAX, 0, 1] {
            assert!(bank
                .apply(f(0, g, seq, Input::State(state())), now(0))
                .unwrap()
                .is_some());
        }
    }
    assert!(bank
        .apply(f(0, u32::MAX, 0, Input::Connect), now(0))
        .unwrap()
        .is_none());
}

#[test]
fn live_adapter_neutralizes_on_drop_and_retries_driver_failure() {
    type Report = (u8, Option<PadState>);
    struct Sink {
        log: Rc<RefCell<Vec<Report>>>,
        fail_once: bool,
    }
    impl PadSink for Sink {
        fn submit(&mut self, slot: u8, s: Option<PadState>) -> io::Result<()> {
            if std::mem::take(&mut self.fail_once) {
                return Err(io::Error::other("device busy"));
            }
            self.log.borrow_mut().push((slot, s));
            Ok(())
        }
    }
    let log = Rc::new(RefCell::new(Vec::new()));
    let mut host = RemotePads::new(Sink {
        log: log.clone(),
        fail_once: true,
    });
    let connect = f(2, 1, 0, Input::Connect).encode().unwrap();
    assert!(host.receive(&connect, now(1)).is_err());
    assert!(host.receive(&connect, now(2)).unwrap());
    host.receive(&f(2, 1, 1, Input::State(state())).encode().unwrap(), now(3))
        .unwrap();
    assert!(host
        .receive(
            &f(2, 1, 1, Input::Rumble(motor())).encode().unwrap(),
            now(4)
        )
        .is_err());
    assert_eq!(
        host.feedback_frame(2, motor()).unwrap(),
        Some(f(2, 1, 0, Input::Rumble(motor())))
    );
    assert_eq!(
        host.feedback_frame(2, motor()).unwrap(),
        Some(f(2, 1, 1, Input::Rumble(motor())))
    );
    assert_eq!(host.feedback_frame(0, motor()).unwrap(), None);
    drop(host);
    assert_eq!(
        &*log.borrow(),
        &[
            (2, Some(PadState::default())),
            (2, Some(state())),
            (2, Some(PadState::default())),
            (2, None)
        ]
    );
}

#[cfg(target_os = "macos")]
#[test]
fn gamecontroller_framework_can_enumerate() {
    let pads = rd_gamepad::macos::PhysicalPad::connected();
    assert!(pads.len() <= SLOTS);
    for pad in pads {
        let _ = pad.sample();
    }
}

#[test]
fn physical_and_remote_endpoints_exchange_reports_and_feedback() {
    let mut sender = PhysicalSlots::default();
    let mut host = Bank::default();
    for slot in 0..4 {
        let messages = sender.sample(slot, Some(state()), now(1)).unwrap();
        assert_eq!(messages.len(), 2);
        for m in &messages {
            let data = Frame::decode(&m.encode().unwrap()).unwrap();
            host.apply(data, now(2)).unwrap().unwrap();
        }
        assert_eq!(host.snapshot(slot).unwrap().state, state());
        let feedback = f(slot, messages[0].generation, 0, Input::Rumble(motor()))
            .encode()
            .unwrap();
        assert_eq!(
            sender.feedback(&feedback, now(3)).unwrap(),
            Some((slot, motor()))
        );
        assert!(sender.feedback(&feedback, now(4)).unwrap().is_none());
        let off = sender.sample(slot, None, now(5)).unwrap();
        assert_eq!(off.len(), 1);
        assert!(!host.apply(off[0], now(5)).unwrap().unwrap().connected);
        assert!(sender.feedback(&feedback, now(6)).unwrap().is_none());
    }
    assert!(sender.sample(4, Some(state()), now(0)).is_err());
    for invalid in [3, 12, 16] {
        assert!(sender
            .sample(
                0,
                Some(PadState {
                    dpad: invalid,
                    ..state()
                }),
                now(0)
            )
            .is_err());
        assert_ne!(dpad::normalized(invalid), invalid);
    }
}

#[cfg(windows)]
#[test]
fn windows_xinput_read_only_enumeration() {
    let input = rd_gamepad::windows::XInput::default();
    let mut count = 0;
    for slot in 0..SLOTS as u8 {
        if let Some(state) = input.sample(slot).expect("XInputGetState") {
            count += 1;
            assert_eq!(state.buttons & !button::MASK, 0);
            assert_eq!(state.dpad, dpad::normalized(state.dpad));
        }
    }
    println!("XInput queried four slots, {count} connected");
    assert_eq!(
        input.sample(4).unwrap_err().kind(),
        io::ErrorKind::InvalidInput
    );
}
