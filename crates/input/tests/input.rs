use rd_input::*;

#[test]
fn pressed_set_and_release_all() {
    let mut s = InputState::new(1);
    assert!(s.on_key(0x04, true));
    assert!(s.on_key(0x05, true));
    assert!(!s.on_key(0x04, true));
    assert!(s.on_button(MouseButton::Left, true));
    let snap = s.snapshot();
    assert_eq!(snap.keys, vec![0x04, 0x05]);
    assert_eq!(snap.buttons, vec![MouseButton::Left]);
    assert!(s.release_all().is_empty());
    assert!(s.snapshot().is_empty());
}

#[test]
fn focus_loss_and_revoke_clear_state() {
    let mut s = InputState::new(1);
    s.on_key(0x04, true);
    s.on_button(MouseButton::Right, true);
    assert!(s.on_focus_lost().is_empty());
    s.on_key(0x06, true);
    assert!(s.on_revoke().is_empty());
    assert!(s.snapshot().is_empty());
}

#[test]
fn generation_change_clears_state() {
    let mut s = InputState::new(1);
    s.on_key(0x04, true);
    let empty = s.on_generation_change(2);
    assert!(empty.is_empty());
    assert_eq!(s.generation(), 2);
    assert!(!s.is_key_down(0x04));
}

#[test]
fn motion_delta_and_out_of_order_drop() {
    let mut m = MotionAccumulator::new(1);
    assert_eq!(
        m.on_packet(
            1,
            MotionPayload {
                x_total: 10,
                y_total: -5
            }
        ),
        Some((10, -5))
    );
    assert_eq!(
        m.on_packet(
            3,
            MotionPayload {
                x_total: 25,
                y_total: 5
            }
        ),
        Some((15, 10))
    );
    // stale seq
    assert_eq!(
        m.on_packet(
            2,
            MotionPayload {
                x_total: 999,
                y_total: 999
            }
        ),
        None
    );
    // duplicate / zero delta
    assert_eq!(
        m.on_packet(
            4,
            MotionPayload {
                x_total: 25,
                y_total: 5
            }
        ),
        None
    );
    // cumulative jump still yields a delta
    assert_eq!(
        m.on_packet(
            5,
            MotionPayload {
                x_total: 30,
                y_total: 0
            }
        ),
        Some((5, -5))
    );
}

#[test]
fn motion_generation_reset() {
    let mut m = MotionAccumulator::new(1);
    m.on_packet(
        1,
        MotionPayload {
            x_total: 100,
            y_total: 100,
        },
    );
    m.on_generation_change(2);
    assert_eq!(
        m.on_packet(
            1,
            MotionPayload {
                x_total: 5,
                y_total: 6
            }
        ),
        Some((5, 6))
    );
}

#[test]
fn pointer_and_scroll_validate_bounds_and_reject_remote_display_selection() {
    use rd_input::{AbsolutePointer, Wheel};
    use serde_json::json;
    for (x, y) in [(0., 0.), (1., 1.), (0.8, 0.2)] {
        assert!(AbsolutePointer::checked(&json!({"x":x,"y":y})).is_ok());
    }
    for p in [
        json!({"x":1.1,"y":0}),
        json!({"x":0,"y":0,"display_id":"unapproved"}),
    ] {
        assert!(AbsolutePointer::checked(&p).is_err());
    }
    assert!(Wheel::checked(&json!({"dx":-2,"dy":120})).is_ok());
    assert!(Wheel::checked(&json!({"dx":0,"dy":121})).is_err());
}
