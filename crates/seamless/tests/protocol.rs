use rd_seamless::{
    protocol::{aspect_fit, FrameHeader, Outcome, Success},
    AppTarget, BackendError, BackgroundAccess, Binding, Bounds, Command, ControlError, Frame,
    Grants, Host, NativeWindow, Operation, Request, WindowBackend, WindowScope, WindowState,
};
use std::{
    cell::RefCell,
    collections::{BTreeMap, BTreeSet},
    rc::Rc,
};

#[derive(Default)]
struct Desktop {
    windows: Vec<NativeWindow>,
    actions: Vec<(u64, Operation)>,
    launches: usize,
    kill_on_capture: bool,
    capture_stops: Vec<u64>,
    inventory_denied: bool,
    fail_control: bool,
    presses: Vec<u64>,
    keys: Vec<(u64, u64, rd_seamless::protocol::KeyAction)>,
}
#[derive(Clone, Default)]
struct TestBackend(Rc<RefCell<Desktop>>);
impl WindowBackend for TestBackend {
    fn list(&mut self) -> Result<Vec<NativeWindow>, BackendError> {
        if self.0.borrow().inventory_denied {
            return Err(BackendError::PermissionDenied);
        }
        Ok(self.0.borrow().windows.clone())
    }
    fn control(&mut self, id: u64, op: &Operation) -> Result<(), BackendError> {
        let mut d = self.0.borrow_mut();
        if d.fail_control {
            return Err(BackendError::PermissionDenied);
        }
        d.actions.push((id, op.clone()));
        let win = d
            .windows
            .iter_mut()
            .find(|w| w.id == id)
            .ok_or(BackendError::NotFound)?;
        match op {
            Operation::Move { x, y } => {
                win.bounds.x = *x;
                win.bounds.y = *y;
            }
            Operation::Resize { w, h } => {
                win.bounds.w = *w;
                win.bounds.h = *h;
            }
            Operation::Focus => win.state = WindowState::Focused,
            Operation::Minimize => win.state = WindowState::Minimized,
            Operation::Close => {} // The OS can still display a save prompt.
        }
        Ok(())
    }
    fn background(
        &mut self,
        window: &NativeWindow,
        _: &FrameHeader,
        _: rd_seamless::MappedPoint,
        _: &rd_seamless::protocol::BackgroundAction,
    ) -> Result<(), BackendError> {
        self.0.borrow_mut().presses.push(window.id);
        Ok(())
    }
    fn key_in_window(
        &mut self,
        window: &NativeWindow,
        lease: u64,
        action: &rd_seamless::protocol::KeyAction,
    ) -> Result<(), BackendError> {
        self.0
            .borrow_mut()
            .keys
            .push((window.id, lease, action.clone()));
        Ok(())
    }
    fn release_capture(&mut self, id: u64) {
        self.0.borrow_mut().capture_stops.push(id);
    }
    fn capture(&mut self, _: u64) -> Result<Frame, BackendError> {
        let mut d = self.0.borrow_mut();
        if d.kill_on_capture {
            d.windows.clear();
        }
        Ok(Frame {
            width: 400,
            height: 200,
            stride: 1600,
            bgra: vec![0; 320000],
        })
    }
    fn launch(&mut self, _: &AppTarget) -> Result<(), BackendError> {
        self.0.borrow_mut().launches += 1;
        Ok(())
    }
}
fn window(id: u64, pid: u32) -> NativeWindow {
    NativeWindow {
        id,
        pid,
        app_name: "fixture".into(),
        bundle_or_exe: "example.fixture".into(),
        title: "Document".into(),
        bounds: Bounds {
            x: -300,
            y: 25,
            w: 200,
            h: 100,
        },
        scale: 2.0,
        state: WindowState::Normal,
        z_order: 1,
        closable: true,
    }
}
fn setup() -> (TestBackend, Host<TestBackend>) {
    let b = TestBackend::default();
    b.0.borrow_mut().windows = vec![window(88, 3), window(49, 5)];
    let grants = Grants {
        scope: WindowScope::AllWindows,
        capture: true,
        control: true,
        launch_catalog: BTreeMap::from([(
            "notes".into(),
            AppTarget::MacBundle("example.fixture".into()),
        )]),
        background: BackgroundAccess::Allowlist,
        background_control: true,
    };
    (b.clone(), Host::new(b, grants))
}
fn ok<B: WindowBackend>(h: &mut Host<B>, i: u64, c: Command) -> Success {
    let r = h.handle(Request::new(i, c));
    match r.outcome {
        Outcome::Ok { result } => result,
        x => panic!("expected success: {x:?}"),
    }
}
fn err<B: WindowBackend>(h: &mut Host<B>, i: u64, c: Command) -> ControlError {
    match h.handle(Request::new(i, c)).outcome {
        Outcome::Err { error } => error,
        x => panic!("expected rejection: {x:?}"),
    }
}
fn first(h: &mut Host<TestBackend>) -> Binding {
    let Success::Snapshot(s) = ok(h, 1, Command::List {}) else {
        panic!()
    };
    let Success::Attached { binding, .. } = ok(
        h,
        2,
        Command::Attach {
            window_id: s.windows[0].window_id.clone(),
        },
    ) else {
        panic!()
    };
    binding
}
fn sample(frame: &FrameHeader, x: f64, y: f64) -> Command {
    Command::MapInput {
        frame: frame.clone(),
        viewport: aspect_fit(400., 400., (400, 200)).unwrap(),
        x,
        y,
    }
}

#[test]
fn json_wire_version_and_request_replay() {
    let (b, mut h) = setup();
    let r = h.handle_json(
        br#"{"v":1,"id":1,"method":"seamless.app.launch","params":{"app_id":"notes"}}"#,
    );
    assert_eq!(
        serde_json::to_value(&r).unwrap()["result"]["kind"],
        "applied"
    );
    assert_eq!(
        h.handle(Request::new(
            1,
            Command::Launch {
                app_id: "notes".into()
            }
        )),
        r
    );
    assert_eq!(b.0.borrow().launches, 1);
    assert_eq!(err(&mut h, 1, Command::Apps {}), ControlError::StaleRequest);
    assert_eq!(
        err(
            &mut h,
            2,
            Command::Launch {
                app_id: "/bin/sh".into()
            }
        ),
        ControlError::PermissionDenied
    );
    let r = h.handle_json(br#"{"v":9,"id":3,"method":"seamless.windows.list","params":{}}"#);
    assert_eq!(
        serde_json::to_value(r).unwrap()["error"]["code"],
        "unsupported_version"
    );
    for bytes in [br#"{"v":1,"id":3,"method":"seamless.app.launch","params":{"app_id":"notes","args":["extra"]}}"#.as_slice(),
                  br#"{"v":1,"id":3,"method":"other","params":{}}"#, b"[]", &[b' ';16385]] {
        assert!(matches!(h.handle_json(bytes).outcome,Outcome::Err{error:ControlError::BadRequest}));
    }
    let r = h.handle(Request::new(3, Command::List {}));
    let json = serde_json::to_vec(&r).unwrap();
    assert_eq!(
        serde_json::from_slice::<rd_seamless::Reply>(&json).unwrap(),
        r
    );
}

#[test]
fn coordinates_use_painted_rect_and_actual_capture_pixels() {
    let (_, mut h) = setup();
    let binding = first(&mut h);
    let (stamp, _) = h.capture(&binding).unwrap();
    let Success::Mapped { point, binding: b } = ok(&mut h, 3, sample(&stamp, 200., 150.)) else {
        panic!()
    };
    assert_eq!(b, binding);
    assert_eq!(
        (
            point.window_x,
            point.window_y,
            point.screen_x,
            point.screen_y,
            point.pixel_x,
            point.pixel_y
        ),
        (100, 25, -200, 50, 200, 50)
    );
    for (seq, x, y) in [
        (4, -0.1, 150.),
        (5, 400., 150.),
        (6, 100., 99.99),
        (7, 100., 300.),
    ] {
        assert_eq!(
            err(&mut h, seq, sample(&stamp, x, y)),
            ControlError::OutsideWindow
        );
    }
    let mut forged = stamp.clone();
    forged.width = 401;
    assert_eq!(
        err(&mut h, 8, sample(&forged, 20., 160.)),
        ControlError::StaleFrame
    );
    assert!(rd_seamless::map_point(
        rd_seamless::Viewport {
            x: 0.,
            y: 0.,
            w: 10.,
            h: 10.
        },
        f64::NAN,
        1.,
        Bounds {
            x: 0,
            y: 0,
            w: 10,
            h: 10
        },
        10,
        10
    )
    .is_err());
}

#[test]
fn geometry_reconnect_and_close_reject_stale_input() {
    let (b, mut h) = setup();
    let a = first(&mut h);
    let (old, _) = h.capture(&a).unwrap();
    ok(
        &mut h,
        3,
        Command::Move {
            window_id: a.window_id.clone(),
            lease: a.lease,
            x: -800,
            y: 10,
        },
    );
    assert_eq!(
        err(&mut h, 4, sample(&old, 100., 120.)),
        ControlError::StaleFrame
    );
    let (new, _) = h.capture(&a).unwrap();
    assert_ne!(new.geometry, old.geometry);
    ok(&mut h, 5, Command::Detach(a.clone()));
    let Success::Attached { binding: now, .. } = ok(
        &mut h,
        6,
        Command::Attach {
            window_id: a.window_id.clone(),
        },
    ) else {
        panic!()
    };
    assert_ne!(now.lease, a.lease);
    assert_eq!(err(&mut h, 7, Command::Focus(a)), ControlError::StaleLease);
    ok(&mut h, 8, Command::Close(now.clone()));
    assert_eq!(
        err(&mut h, 9, Command::Focus(now)),
        ControlError::StaleLease
    );
    assert!(matches!(
        b.0.borrow().actions.last(),
        Some((_, Operation::Close))
    ));
    h.disconnect();
    assert_eq!(
        err(&mut h, 10, Command::List {}),
        ControlError::Disconnected
    );
}

#[test]
fn changes_survive_intervening_capture_and_id_reuse() {
    let (b, mut h) = setup();
    let a = first(&mut h);
    assert!(h.poll().unwrap().is_none());
    b.0.borrow_mut()
        .windows
        .iter_mut()
        .for_each(|w| w.title = "new title".into());
    h.capture(&a).unwrap();
    let event = h.poll().unwrap().unwrap();
    assert!(event.validate());
    assert_eq!(event.params.upsert.len(), 2);
    assert!(h.poll().unwrap().is_none());
    for w in &mut b.0.borrow_mut().windows {
        w.pid += 100;
    }
    assert_eq!(h.capture(&a).unwrap_err(), ControlError::WindowGone);
    let delta = h.poll().unwrap().unwrap().params;
    assert!(delta.removed.contains(&a.window_id));
    assert!(!delta.upsert.iter().any(|w| w.window_id == a.window_id));
}
#[test]
fn checked_capture_and_os_permissions() {
    let (b, mut h) = setup();
    let a = first(&mut h);
    b.0.borrow_mut().fail_control = true;
    assert_eq!(
        err(&mut h, 3, Command::Focus(a.clone())),
        ControlError::PermissionDenied
    );
    b.0.borrow_mut().kill_on_capture = true;
    assert_eq!(h.capture(&a).unwrap_err(), ControlError::WindowGone);
}
#[test]
fn approval_is_scoped_to_app_and_operation() {
    let (b, _) = setup();
    b.0.borrow_mut().windows[0].bundle_or_exe = "private".into();
    let mut h = Host::new(
        b,
        Grants {
            scope: WindowScope::Applications(BTreeSet::from(["example.fixture".into()])),
            control: false,
            capture: false,
            launch_catalog: Default::default(),
            background: BackgroundAccess::Allowlist,
            background_control: false,
        },
    );
    let Success::Snapshot(s) = ok(&mut h, 1, Command::List {}) else {
        panic!()
    };
    assert_eq!(s.windows.len(), 1);
    let Success::Attached { binding, .. } = ok(
        &mut h,
        2,
        Command::Attach {
            window_id: s.windows[0].window_id.clone(),
        },
    ) else {
        panic!()
    };
    assert_eq!(
        h.capture(&binding).unwrap_err(),
        ControlError::PermissionDenied
    );
    assert_eq!(
        err(&mut h, 3, Command::Close(binding)),
        ControlError::PermissionDenied
    );
}

#[test]
fn viewer_applies_ordered_deltas_or_resynchronizes() {
    let (desktop, mut host) = setup();
    let Success::Snapshot(mut view) = ok(&mut host, 1, Command::List {}) else {
        panic!()
    };
    desktop.0.borrow_mut().windows.pop();
    desktop.0.borrow_mut().windows[0].title = "Updated".into();
    let delta = host.poll().unwrap().unwrap();
    let original = view.clone();
    let mut malformed = delta.clone();
    malformed
        .params
        .removed
        .push(malformed.params.upsert[0].window_id.clone());
    assert_eq!(view.apply(malformed), Err(ControlError::BadRequest));
    assert_eq!(view, original);
    view.apply(delta.clone()).unwrap();
    assert_eq!(view.windows.len(), 1);
    assert_eq!(view.windows[0].title, "Updated");
    assert_eq!(view.apply(delta), Err(ControlError::RevisionMismatch));
    assert_eq!(Success::Snapshot(view), ok(&mut host, 2, Command::List {}));
}

#[test]
fn background_control_needs_exact_application_grant_and_current_frame() {
    use rd_seamless::protocol::BackgroundAction;
    let (backend, mut host) = setup();
    let binding = first(&mut host);
    let (frame, _) = host.capture(&binding).unwrap();
    let cmd = |frame: FrameHeader| Command::Background {
        frame: frame.clone(),
        seq: 1,
        viewport: aspect_fit(400., 400., (400, 200)).unwrap(),
        x: 200.,
        y: 150.,
        action: BackgroundAction::Press,
    };
    assert_eq!(
        err(&mut host, 3, cmd(frame.clone())),
        ControlError::PermissionDenied
    );
    host.set_background_apps(BTreeSet::from(["example.other".into()]));
    assert_eq!(
        err(&mut host, 4, cmd(frame.clone())),
        ControlError::PermissionDenied
    );
    host.set_background_apps(BTreeSet::from(["example.fixture".into()]));
    ok(&mut host, 5, cmd(frame.clone()));
    let mut stale = frame.clone();
    stale.geometry += 1;
    assert_eq!(err(&mut host, 6, cmd(stale)), ControlError::StaleFrame);
    let mut stale = frame.clone();
    stale.lease += 1;
    assert_eq!(err(&mut host, 7, cmd(stale)), ControlError::StaleLease);
    host.set_background_apps(BTreeSet::new());
    assert_eq!(
        err(&mut host, 8, cmd(frame)),
        ControlError::PermissionDenied
    );
    assert_eq!(backend.0.borrow().presses.len(), 1);
}

#[test]
fn background_press_does_not_follow_a_detached_and_reopened_window() {
    use rd_seamless::protocol::BackgroundAction;

    let (backend, mut host) = setup();
    let original = first(&mut host);
    let (old_frame, _) = host.capture(&original).unwrap();
    let press = |frame: FrameHeader| Command::Background {
        frame,
        seq: 1,
        viewport: aspect_fit(400., 400., (400, 200)).unwrap(),
        x: 200.,
        y: 150.,
        action: BackgroundAction::Press,
    };

    host.set_background_apps(BTreeSet::from(["example.fixture".into()]));
    ok(&mut host, 3, Command::Detach(original.clone()));
    let Success::Attached { binding: reopened, .. } = ok(
        &mut host,
        4,
        Command::Attach {
            window_id: original.window_id.clone(),
        },
    ) else {
        panic!("expected a replacement window binding");
    };
    assert_eq!(original.window_id, reopened.window_id);
    assert_ne!(original.lease, reopened.lease);
    assert_eq!(err(&mut host, 5, press(old_frame)), ControlError::StaleLease);
    assert!(backend.0.borrow().presses.is_empty());

    let (new_frame, _) = host.capture(&reopened).unwrap();
    ok(&mut host, 6, press(new_frame.clone()));
    assert_eq!(backend.0.borrow().presses.len(), 1);

    host.set_background_apps(BTreeSet::new());
    assert_eq!(
        err(&mut host, 7, press(new_frame)),
        ControlError::PermissionDenied
    );
    assert_eq!(backend.0.borrow().presses.len(), 1);
}

fn setup_with_bound_window(control: bool) -> (TestBackend, Host<TestBackend>) {
    let b = TestBackend::default();
    b.0.borrow_mut().windows = vec![window(88, 3), window(49, 5)];
    let grants = Grants {
        scope: WindowScope::AllWindows,
        capture: true,
        control,
        launch_catalog: BTreeMap::new(),
        background: BackgroundAccess::BoundWindow,
        background_control: control,
    };
    (b.clone(), Host::new(b, grants))
}
#[test]
fn bound_window_background_follows_control_and_current_lease() {
    use rd_seamless::protocol::BackgroundAction;
    let (backend, mut host) = setup_with_bound_window(true);
    let original = first(&mut host);
    let (frame, _) = host.capture(&original).unwrap();
    let press = |frame: FrameHeader| Command::Background {
        frame,
        seq: 1,
        viewport: aspect_fit(400., 400., (400, 200)).unwrap(),
        x: 200.,
        y: 150.,
        action: BackgroundAction::Press,
    };
    // No per-application allowlist is installed: the current binding and the
    // session control grant are sufficient.
    ok(&mut host, 3, press(frame.clone()));
    assert_eq!(backend.0.borrow().presses.len(), 1);

    ok(&mut host, 4, Command::Detach(original.clone()));
    let Success::Attached {
        binding: reopened, ..
    } = ok(
        &mut host,
        5,
        Command::Attach {
            window_id: original.window_id.clone(),
        },
    ) else {
        panic!("expected a replacement window binding");
    };
    assert_eq!(err(&mut host, 6, press(frame)), ControlError::StaleLease);
    assert_eq!(backend.0.borrow().presses.len(), 1);
    let (new_frame, _) = host.capture(&reopened).unwrap();
    ok(&mut host, 7, press(new_frame));
    assert_eq!(backend.0.borrow().presses.len(), 2);

    let (read_only, mut host) = setup_with_bound_window(false);
    let window = first(&mut host);
    let (frame, _) = host.capture(&window).unwrap();
    assert_eq!(
        err(&mut host, 8, press(frame)),
        ControlError::PermissionDenied
    );
    assert!(read_only.0.borrow().presses.is_empty());
}
#[test]
fn teardown_releases_only_current_leases_even_after_inventory_permission_is_lost() {
    let (backend, mut host) = setup();
    let Success::Snapshot(snapshot) = ok(&mut host, 1, Command::List {}) else {
        panic!()
    };
    let mut leases = Vec::new();
    for (index, w) in snapshot.windows.iter().enumerate() {
        let Success::Attached { binding, .. } = ok(
            &mut host,
            2 + index as u64,
            Command::Attach {
                window_id: w.window_id.clone(),
            },
        ) else {
            panic!()
        };
        host.capture(&binding).unwrap();
        leases.push(binding);
    }
    backend.0.borrow_mut().inventory_denied = true;
    let mut stale = leases[0].clone();
    stale.lease += 10;
    assert!(host.detach(&stale).is_err());
    assert!(backend.0.borrow().capture_stops.is_empty());
    ok(&mut host, 4, Command::Detach(leases[0].clone()));
    assert_eq!(backend.0.borrow().capture_stops.len(), 1);
    drop(host);
    let mut released = backend.0.borrow().capture_stops.clone();
    released.sort_unstable();
    assert_eq!(released, vec![49, 88]);
}

#[test]
fn key_round_trips_without_a_frame_stamp() {
    use rd_seamless::protocol::KeyAction;
    let request = Request::new(
        7,
        Command::Key {
            seq: 1,
            window_id: "88".into(),
            lease: 3,
            action: KeyAction::Type {
                text: "你好".into(),
            },
        },
    );
    let wire = serde_json::to_value(&request).unwrap();
    assert_eq!(wire["method"], "seamless.window.key");
    assert_eq!(wire["params"]["action"]["kind"], "type");
    assert_eq!(wire["params"]["action"]["text"], "你好");
    assert!(wire["params"].get("frame").is_none());
    assert_eq!(serde_json::from_value::<Request>(wire).unwrap(), request);
    let back = serde_json::to_value(Request::new(
        8,
        Command::Key {
            seq: 1,
            window_id: "88".into(),
            lease: 3,
            action: KeyAction::Backspace,
        },
    ))
    .unwrap();
    assert_eq!(back["params"]["action"]["kind"], "backspace");
}

#[test]
fn keystrokes_follow_the_current_lease_and_background_policy() {
    use rd_seamless::protocol::{BackgroundAction, KeyAction};
    let key = |id: &str, lease: u64, seq: u64, action: KeyAction| Command::Key {
        window_id: id.into(),
        lease,
        seq,
        action,
    };
    let press = |frame: FrameHeader, seq: u64| Command::Background {
        frame,
        viewport: aspect_fit(400., 400., (400, 200)).unwrap(),
        x: 200.,
        y: 150.,
        seq,
        action: BackgroundAction::Press,
    };
    let type_zh = || KeyAction::Type { text: "中文".into() };

    let (backend, mut host) = setup_with_bound_window(true);
    let binding = first(&mut host);
    let (frame, _) = host.capture(&binding).unwrap();
    // No keystroke is accepted until a confirmed press arms the generation.
    assert_eq!(
        err(&mut host, 3, key(&binding.window_id, binding.lease, 7, type_zh())),
        ControlError::StaleSelection
    );
    ok(&mut host, 4, press(frame, 7));
    ok(&mut host, 5, key(&binding.window_id, binding.lease, 7, type_zh()));
    ok(&mut host, 6, key(&binding.window_id, binding.lease, 7, KeyAction::Backspace));
    assert_eq!(backend.0.borrow().keys.len(), 2);
    assert_eq!(backend.0.borrow().keys[0].1, binding.lease);

    // A different generation is refused even on the same live lease.
    assert_eq!(
        err(&mut host, 7, key(&binding.window_id, binding.lease, 8, type_zh())),
        ControlError::StaleSelection
    );
    assert_eq!(backend.0.borrow().keys.len(), 2);

    // A stale lease is rejected before generation checks.
    let stale = binding.lease + 1;
    assert_eq!(
        err(&mut host, 8, key(&binding.window_id, stale, 7, type_zh())),
        ControlError::StaleLease
    );
    assert_eq!(backend.0.borrow().keys.len(), 2);

    assert_eq!(
        err(
            &mut host,
            9,
            key(&binding.window_id, binding.lease, 7, KeyAction::Type { text: String::new() })
        ),
        ControlError::BadRequest
    );

    ok(&mut host, 10, Command::Detach(binding.clone()));
    assert_eq!(
        err(&mut host, 11, key(&binding.window_id, binding.lease, 7, type_zh())),
        ControlError::StaleLease
    );

    let (read_only, mut host) = setup_with_bound_window(false);
    let binding = first(&mut host);
    let (frame, _) = host.capture(&binding).unwrap();
    assert_eq!(
        err(&mut host, 12, press(frame, 9)),
        ControlError::PermissionDenied
    );
    assert!(read_only.0.borrow().keys.is_empty());
}
#[test]
fn caret_actions_round_trip() {
    use rd_seamless::protocol::{CaretEdge, KeyAction};
    let move_left = Request::new(
        9,
        Command::Key {
            seq: 1,
            window_id: "1".into(),
            lease: 2,
            action: KeyAction::Move { delta: -1 },
        },
    );
    let wire = serde_json::to_value(&move_left).unwrap();
    assert_eq!(wire["params"]["action"]["kind"], "move");
    assert_eq!(wire["params"]["action"]["delta"], -1);
    assert_eq!(serde_json::from_value::<Request>(wire).unwrap(), move_left);

    let move_end = Request::new(
        10,
        Command::Key {
            seq: 1,
            window_id: "1".into(),
            lease: 2,
            action: KeyAction::MoveTo {
                edge: CaretEdge::End,
            },
        },
    );
    let wire = serde_json::to_value(&move_end).unwrap();
    assert_eq!(wire["params"]["action"]["kind"], "move_to");
    assert_eq!(wire["params"]["action"]["edge"], "end");
    assert_eq!(serde_json::from_value::<Request>(wire).unwrap(), move_end);
}

// A backend that actually edits two text fields, so tests can read the final
// document rather than only inspecting parsed command contents.
#[derive(Default, Clone)]
struct TextBackend {
    fields: std::rc::Rc<std::cell::RefCell<std::collections::BTreeMap<String, String>>>,
    reject_window: std::rc::Rc<std::cell::RefCell<Option<String>>>,
}
impl WindowBackend for TextBackend {
    fn list(&mut self) -> Result<Vec<NativeWindow>, BackendError> {
        let mut a = window(88, 3); a.title = "A-field".into();
        let mut b = window(49, 5); b.title = "B-field".into();
        Ok(vec![a, b])
    }
    fn control(&mut self, _: u64, _: &Operation) -> Result<(), BackendError> { Ok(()) }
    fn background(
        &mut self,
        window: &NativeWindow,
        _: &FrameHeader,
        _: rd_seamless::MappedPoint,
        action: &rd_seamless::protocol::BackgroundAction,
    ) -> Result<(), BackendError> {
        let reject = self.reject_window.borrow();
        if matches!(action, rd_seamless::protocol::BackgroundAction::Press)
            && reject.as_deref() == Some(window.id.to_string().as_str())
        {
            return Err(BackendError::Failed("点击未命中可编辑字段".into()));
        }
        Ok(())
    }
    fn key_in_window(
        &mut self,
        window: &NativeWindow,
        _: u64,
        action: &rd_seamless::protocol::KeyAction,
    ) -> Result<(), BackendError> {
        let mut fields = self.fields.borrow_mut();
        let text = fields
            .get_mut(&window.id.to_string())
            .ok_or(BackendError::NotFound)?;
        match action {
            rd_seamless::protocol::KeyAction::Type { text: insert } => {
                // Insert at the click position inside the original sentence.
                let at = text.char_indices().nth(1).map(|(i, _)| i).unwrap_or(text.len());
                text.insert_str(at, insert);
            }
            rd_seamless::protocol::KeyAction::Backspace => { text.pop(); }
            _ => {}
        }
        Ok(())
    }
    fn capture_window_unchanged(&mut self, _: &NativeWindow) -> Result<bool, BackendError> {
        Ok(true)
    }
    fn capture(&mut self, _: u64) -> Result<Frame, BackendError> {
        Ok(Frame { width: 100, height: 100, stride: 400, bgra: vec![0; 40000] })
    }
    fn launch(&mut self, _: &AppTarget) -> Result<(), BackendError> { Ok(()) }
}

#[test]
fn host_edits_both_original_fields_in_user_order_and_refuses_failed_click() {
    use rd_seamless::protocol::{BackgroundAction, KeyAction};
    let b = TextBackend::default();
    let grants = Grants {
        scope: WindowScope::AllWindows,
        capture: true,
        control: true,
        launch_catalog: BTreeMap::new(),
        background: BackgroundAccess::BoundWindow,
        background_control: true,
    };
    let mut host = Host::new(b.clone(), grants);
    let Success::Snapshot(s) = ok(&mut host, 1, Command::List {}) else { panic!() };
    let id_a = s.windows.iter().find(|w| w.title == "A-field").unwrap().window_id.clone();
    let id_b = s.windows.iter().find(|w| w.title == "B-field").unwrap().window_id.clone();
    b.fields.borrow_mut().insert("88".into(), "前后".into());
    b.fields.borrow_mut().insert("49".into(), "左右".into());

    let Success::Attached { binding: a, .. } = ok(&mut host, 2, Command::Attach {
        window_id: id_a.clone(),
    }) else { panic!() };
    let Success::Attached { binding: bb, .. } = ok(&mut host, 3, Command::Attach {
        window_id: id_b.clone(),
    }) else { panic!() };
    let (fa, _) = host.capture(&a).unwrap();
    let (fb, _) = host.capture(&bb).unwrap();

    let press = |frame: FrameHeader, seq: u64| Command::Background {
        frame,
        viewport: aspect_fit(400., 400., (100, 100)).unwrap(),
        x: 10., y: 10., seq,
        action: BackgroundAction::Press,
    };
    let key = |id: &str, lease: u64, seq: u64, text: &str| Command::Key {
        window_id: id.into(), lease, seq,
        action: KeyAction::Type { text: text.into() },
    };

    // User order: click A, type 甲, click B, type 乙. Delayed replies do not
    // reorder either keystroke; each field keeps its own original text.
    ok(&mut host, 4, press(fa.clone(), 1));
    ok(&mut host, 5, key(&id_a, a.lease, 1, "甲"));
    ok(&mut host, 6, press(fb, 2));
    ok(&mut host, 7, key(&id_b, bb.lease, 2, "乙"));
    assert_eq!(b.fields.borrow()["88"], "前甲后");
    assert_eq!(b.fields.borrow()["49"], "左乙右");

    // A failed click leaves both original documents untouched even when a key
    // of that generation follows, because the host never arms that generation.
    *b.reject_window.borrow_mut() = Some("88".into());
    assert!(matches!(
        host.handle(Request::new(8, press(fa, 3))).outcome,
        Outcome::Err { .. }
    ));
    assert_eq!(
        err(&mut host, 9, key(&id_a, a.lease, 3, "丙")),
        ControlError::StaleSelection
    );
    assert_eq!(b.fields.borrow()["88"], "前甲后");
    assert_eq!(b.fields.borrow()["49"], "左乙右");
}

#[test]
fn stable_native_identity_keeps_binding_across_refreshes() {
    // A constant native identity (id + bundle token) must not lose its binding
    // when Host::refresh re-enumerates. This distinguishes a fixture that
    // mints a new identity each poll from a real refresh bug.
    #[derive(Clone)]
    struct StableBackend;
    impl WindowBackend for StableBackend {
        fn list(&mut self) -> Result<Vec<NativeWindow>, BackendError> {
            let mut w = window(77, 9);
            w.bundle_or_exe = "fixture.stable".into();
            w.title = "stable".into();
            Ok(vec![w])
        }
        fn control(&mut self, _: u64, _: &Operation) -> Result<(), BackendError> { Ok(()) }
        fn capture_window_unchanged(&mut self, _: &NativeWindow) -> Result<bool, BackendError> { Ok(true) }
        fn capture(&mut self, _: u64) -> Result<Frame, BackendError> {
            Ok(Frame { width: 100, height: 100, stride: 400, bgra: vec![0; 40000] })
        }
        fn launch(&mut self, _: &AppTarget) -> Result<(), BackendError> { Ok(()) }
    }
    let grants = Grants {
        scope: WindowScope::AllWindows, capture: true, control: true,
        launch_catalog: BTreeMap::new(),
        background: BackgroundAccess::BoundWindow, background_control: true,
    };
    let mut host = Host::new(StableBackend, grants);
    let Success::Snapshot(s) = ok(&mut host, 1, Command::List {}) else { panic!() };
    let id = s.windows[0].window_id.clone();
    let Success::Attached { binding, .. } = ok(&mut host, 2, Command::Attach { window_id: id.clone() })
    else { panic!() };
    let (frame, _) = host.capture(&binding).unwrap();
    // Several refreshes via host.handle must keep the same binding valid.
    for i in 0..6 {
        let r = host.handle(Request::new(3 + i, Command::MapInput {
            frame: frame.clone(),
            viewport: rd_seamless::Viewport { x: 0., y: 0., w: 100., h: 100. },
            x: 10., y: 10.,
        }));
        assert!(matches!(r.outcome, Outcome::Ok { .. }), "refresh {i} lost the binding: {:?}", r.outcome);
    }
}

#[test]
fn one_window_two_fields_edit_in_user_order_with_stable_identity() {
    #[derive(Clone)]
    struct OneWindowBackend {
        fields: std::rc::Rc<std::cell::RefCell<std::collections::BTreeMap<&'static str, String>>>,
        selected: std::rc::Rc<std::cell::RefCell<&'static str>>,
    }
    impl WindowBackend for OneWindowBackend {
        fn list(&mut self) -> Result<Vec<NativeWindow>, BackendError> {
            let mut w = window(77, 9);
            w.bundle_or_exe = "fixture.stable".into();
            w.title = "editor".into();
            Ok(vec![w])
        }
        fn control(&mut self, _: u64, _: &Operation) -> Result<(), BackendError> { Ok(()) }
        fn background(
            &mut self, _: &NativeWindow, _: &FrameHeader, point: rd_seamless::MappedPoint,
            action: &rd_seamless::protocol::BackgroundAction,
        ) -> Result<(), BackendError> {
            if matches!(action, rd_seamless::protocol::BackgroundAction::Press) {
                *self.selected.borrow_mut() = if point.window_x < 50 { "A" } else { "B" };
            }
            Ok(())
        }
        fn key_in_window(
            &mut self, _: &NativeWindow, _: u64, action: &rd_seamless::protocol::KeyAction,
        ) -> Result<(), BackendError> {
            let field = *self.selected.borrow();
            let mut fields = self.fields.borrow_mut();
            let text = fields.get_mut(field).ok_or(BackendError::NotFound)?;
            if let rd_seamless::protocol::KeyAction::Type { text: insert } = action {
                let at = text.char_indices().nth(1).map(|(i, _)| i).unwrap_or(text.len());
                text.insert_str(at, insert);
            }
            Ok(())
        }
        fn capture_window_unchanged(&mut self, _: &NativeWindow) -> Result<bool, BackendError> { Ok(true) }
        fn capture(&mut self, _: u64) -> Result<Frame, BackendError> {
            Ok(Frame { width: 100, height: 100, stride: 400, bgra: vec![0; 40000] })
        }
        fn launch(&mut self, _: &AppTarget) -> Result<(), BackendError> { Ok(()) }
    }
    use rd_seamless::protocol::{BackgroundAction, KeyAction};
    let b = OneWindowBackend {
        fields: std::rc::Rc::new(std::cell::RefCell::new(
            BTreeMap::from([("A", "前后".to_owned()), ("B", "左右".to_owned())]),
        )),
        selected: std::rc::Rc::new(std::cell::RefCell::new("A")),
    };
    let grants = Grants {
        scope: WindowScope::AllWindows, capture: true, control: true,
        launch_catalog: BTreeMap::new(),
        background: BackgroundAccess::BoundWindow, background_control: true,
    };
    let mut host = Host::new(b.clone(), grants);
    let Success::Snapshot(s) = ok(&mut host, 1, Command::List {}) else { panic!() };
    let id = s.windows[0].window_id.clone();
    let Success::Attached { binding, .. } = ok(&mut host, 2, Command::Attach { window_id: id.clone() })
    else { panic!() };
    let (frame, _) = host.capture(&binding).unwrap();
    let viewport = rd_seamless::Viewport { x: 0., y: 0., w: 100., h: 100. };
    let press = |x: f64, seq: u64| Command::Background {
        frame: frame.clone(), viewport, x, y: 10., seq,
        action: BackgroundAction::Press,
    };
    let key = |seq: u64, text: &str| Command::Key {
        window_id: id.clone(), lease: binding.lease, seq,
        action: KeyAction::Type { text: text.into() },
    };
    ok(&mut host, 3, press(10., 1));
    ok(&mut host, 4, key(1, "甲"));
    ok(&mut host, 5, press(90., 2));
    ok(&mut host, 6, key(2, "乙"));
    assert_eq!(b.fields.borrow()["A"], "前甲后");
    assert_eq!(b.fields.borrow()["B"], "左乙右");
}

#[test]
fn direct_window_input_validates_control_bounds_and_delivers_all_event_types() {
    use rd_seamless::{MouseButton, WindowInput};
    #[derive(Clone, Default)]
    struct InputBackend {
        received: std::rc::Rc<std::cell::RefCell<Vec<(u64, WindowInput)>>>,
    }
    impl WindowBackend for InputBackend {
        fn list(&mut self) -> Result<Vec<NativeWindow>, BackendError> {
            let mut w = window(42, 7);
            w.bundle_or_exe = "com.example.editor".into();
            w.title = "Editor".into();
            Ok(vec![w])
        }
        fn control(&mut self, _: u64, _: &Operation) -> Result<(), BackendError> {
            Ok(())
        }
        fn window_input(
            &mut self,
            window: &NativeWindow,
            event: &WindowInput,
        ) -> Result<(), BackendError> {
            self.received.borrow_mut().push((window.id, event.clone()));
            Ok(())
        }
        fn capture(&mut self, _: u64) -> Result<Frame, BackendError> {
            Ok(Frame {
                width: 100,
                height: 100,
                stride: 400,
                bgra: vec![0; 40000],
            })
        }
        fn launch(&mut self, _: &AppTarget) -> Result<(), BackendError> {
            Ok(())
        }
    }

    let backend = InputBackend::default();
    let mut host = Host::new(
        backend.clone(),
        Grants {
            scope: WindowScope::AllWindows,
            capture: true,
            control: false,
            launch_catalog: BTreeMap::new(),
            background: BackgroundAccess::BoundWindow,
            background_control: false,
        },
    );
    let Success::Snapshot(s) = ok(&mut host, 1, Command::List {}) else {
        panic!()
    };
    let wid = s.windows[0].window_id.clone();
    let Success::Attached { binding, .. } = ok(
        &mut host,
        2,
        Command::Attach {
            window_id: wid.clone(),
        },
    ) else {
        panic!()
    };

    // Denied while control is false.
    assert_eq!(
        err(
            &mut host,
            3,
            Command::Input {
                window_id: wid.clone(),
                lease: binding.lease,
                event: WindowInput::MouseDown {
                    nx: 0.5,
                    ny: 0.5,
                    button: MouseButton::Left,
                    clicks: 1,
                },
            }
        ),
        ControlError::PermissionDenied
    );

    // Enable live control without reconnecting.
    host.set_control(true);

    // Reject out-of-window normalized coordinates and invalid text/HID.
    assert_eq!(
        err(
            &mut host,
            4,
            Command::Input {
                window_id: wid.clone(),
                lease: binding.lease,
                event: WindowInput::MouseMove { nx: 1.2, ny: 0.5 },
            }
        ),
        ControlError::OutsideWindow
    );
    assert_eq!(
        err(
            &mut host,
            5,
            Command::Input {
                window_id: wid.clone(),
                lease: binding.lease,
                event: WindowInput::Text {
                    text: String::new(),
                },
            }
        ),
        ControlError::BadRequest
    );

    // Deliver click, drag, up, scroll, shortcut key, and Chinese IME text in order.
    let events = [
        WindowInput::MouseDown {
            nx: 0.25,
            ny: 0.4,
            button: MouseButton::Left,
            clicks: 2,
        },
        WindowInput::MouseDrag {
            nx: 0.75,
            ny: 0.4,
            button: MouseButton::Left,
        },
        WindowInput::MouseUp {
            nx: 0.75,
            ny: 0.4,
            button: MouseButton::Left,
            clicks: 2,
        },
        WindowInput::Scroll {
            nx: 0.5,
            ny: 0.5,
            dx: 0.0,
            dy: -12.0,
            precise: true,
        },
        WindowInput::Key {
            hid: 6,
            down: true,
            modifiers: 8,
        },
        WindowInput::Text {
            text: "你好筝序".into(),
        },
    ];
    for (idx, ev) in events.iter().enumerate() {
        ok(
            &mut host,
            10 + idx as u64,
            Command::Input {
                window_id: wid.clone(),
                lease: binding.lease,
                event: ev.clone(),
            },
        );
    }
    let delivered = backend.received.borrow();
    assert_eq!(delivered.len(), events.len());
    for (got, want) in delivered.iter().zip(events.iter()) {
        assert_eq!(got.0, 42);
        assert_eq!(&got.1, want);
    }

    // Stale lease is rejected after detach.
    ok(&mut host, 30, Command::Detach(binding.clone()));
    assert_eq!(
        err(
            &mut host,
            31,
            Command::Input {
                window_id: wid,
                lease: binding.lease,
                event: WindowInput::Text { text: "late".into() },
            }
        ),
        ControlError::StaleLease
    );
}
