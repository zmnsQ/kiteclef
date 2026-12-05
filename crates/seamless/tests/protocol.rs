use rd_seamless::{
    protocol::{aspect_fit, FrameHeader, Outcome, Success},
    AppTarget, BackendError, Binding, Bounds, Command, ControlError, Frame, Grants, Host,
    NativeWindow, Operation, Request, WindowBackend, WindowScope, WindowState,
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
    };
    (b.clone(), Host::new(b, grants))
}
fn ok(h: &mut Host<TestBackend>, i: u64, c: Command) -> Success {
    let r = h.handle(Request::new(i, c));
    match r.outcome {
        Outcome::Ok { result } => result,
        x => panic!("expected success: {x:?}"),
    }
}
fn err(h: &mut Host<TestBackend>, i: u64, c: Command) -> ControlError {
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
        frame,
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
