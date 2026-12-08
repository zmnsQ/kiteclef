use rd_seamless::client::{DesktopMapping, LocalEvents, LocalWindow, WindowFactory, WindowManager};
use rd_seamless::{BackendError, Bounds, Frame, Operation, WindowInfo, WindowState};
use std::{cell::RefCell, collections::BTreeMap, rc::Rc, time::Duration};

#[derive(Default)]
struct Log {
    events: BTreeMap<String, LocalEvents>,
    updates: Vec<WindowInfo>,
    frames: Vec<(String, u8)>,
    closed: Vec<String>,
    fail: bool,
}
struct Factory(Rc<RefCell<Log>>);
struct Surface {
    id: String,
    log: Rc<RefCell<Log>>,
}
impl Drop for Surface {
    fn drop(&mut self) {
        self.log.borrow_mut().closed.push(self.id.clone());
    }
}
impl LocalWindow for Surface {
    fn update(&mut self, info: &WindowInfo) -> Result<(), BackendError> {
        let mut log = self.log.borrow_mut();
        if log.fail {
            return Err(BackendError::Failed("display unavailable".into()));
        }
        log.updates.push(info.clone());
        Ok(())
    }
    fn present(&mut self, f: &Frame) -> Result<(), BackendError> {
        self.log
            .borrow_mut()
            .frames
            .push((self.id.clone(), f.bgra[0]));
        Ok(())
    }
    fn take_events(&mut self) -> LocalEvents {
        self.log
            .borrow_mut()
            .events
            .remove(&self.id)
            .unwrap_or_default()
    }
}
impl WindowFactory for Factory {
    type Surface = Surface;
    fn create(&mut self, i: &WindowInfo) -> Result<Surface, BackendError> {
        let mut s = Surface {
            id: i.window_id.clone(),
            log: self.0.clone(),
        };
        s.update(i)?;
        Ok(s)
    }
    fn pump(&mut self) {}
}
fn area(x: i32, y: i32, w: u32, h: u32) -> Bounds {
    Bounds { x, y, w, h }
}
fn info(id: &str) -> WindowInfo {
    WindowInfo {
        window_id: id.into(),
        app_name: "Remote".into(),
        bundle_or_exe: "demo.test".into(),
        title: "窗口".into(),
        bounds: area(-1880, 40, 400, 200),
        scale: 2.,
        state: WindowState::Normal,
        z_order: 2,
        closable: true,
    }
}
fn ms(n: u64) -> Duration {
    Duration::from_millis(n)
}
fn frame(byte: u8) -> Frame {
    Frame {
        width: 2,
        height: 1,
        stride: 12,
        bgra: vec![byte; 12],
    }
}

#[cfg(windows)]
#[test]
#[ignore = "requires an interactive Windows desktop"]
fn remote_focus_preserves_background_surfaces_and_frame_delivery() {
    use rd_seamless::client::NativeWindows;

    let mut manager = WindowManager::new(NativeWindows::new().unwrap());
    let mut green = info("green");
    green.bounds = area(60, 60, 320, 220);
    manager.attach(green.clone(), 1).unwrap();

    let mut red = info("red");
    red.bounds = green.bounds;
    red.state = WindowState::Focused;
    manager.attach(red.clone(), 2).unwrap();
    // A foreground request can either steal focus or be denied by Windows.
    // A passive attach must present in the background in both environments.
    for byte in [17, 41, 89] {
        manager.present("red", 2, &frame(byte)).unwrap();
        let surface = manager.surface("red", 2).unwrap();
        assert!(surface.remote_focused());
        assert!(!surface.local_foreground());
        assert_eq!(surface.center_pixel().unwrap(), [byte; 3]);
    }
    red.state = WindowState::Normal;
    manager.update(red, 2).unwrap();
    green.state = WindowState::Focused;
    manager.update(green, 1).unwrap();
    manager.present("green", 1, &frame(127)).unwrap();
    let surface = manager.surface("green", 1).unwrap();
    assert!(surface.remote_focused());
    assert!(!surface.local_foreground());
    assert_eq!(surface.center_pixel().unwrap(), [127; 3]);
    assert!(!manager.surface("red", 2).unwrap().remote_focused());
    assert_eq!(manager.factory().live_surface_count(), 2);
    manager.disconnect();
    assert_eq!(manager.factory().live_surface_count(), 0);
}
fn geom(log: &Rc<RefCell<Log>>, id: &str, b: Bounds) {
    log.borrow_mut()
        .events
        .entry(id.into())
        .or_default()
        .geometry = Some(b);
}

#[test]
fn multiple_surfaces_frames_leases_and_disconnect() {
    let log = Rc::new(RefCell::new(Log::default()));
    let mut m = WindowManager::new(Factory(log.clone()));
    m.attach(info("A"), 19).unwrap();
    m.attach(info("B"), 20).unwrap();
    m.present("A", 19, &frame(3)).unwrap();
    m.present("B", 20, &frame(7)).unwrap();
    assert!(matches!(
        m.present("A", 20, &frame(1)),
        Err(BackendError::NotFound)
    ));
    assert!(matches!(
        m.update(info("A"), 99),
        Err(BackendError::NotFound)
    ));
    assert!(matches!(m.detach("A", 20), Err(BackendError::NotFound)));
    let invalid = Frame {
        stride: 3,
        ..frame(5)
    };
    assert!(m.present("A", 19, &invalid).is_err());
    assert_eq!(log.borrow().frames, [("A".into(), 3), ("B".into(), 7)]);
    m.detach("B", 20).unwrap();
    assert!(m.attach(info("B"), 20).is_err());
    m.attach(info("B"), 21).unwrap();
    assert!(m.present("B", 20, &frame(9)).is_err());
    m.disconnect();
    m.disconnect();
    assert!(m.is_empty());
    assert!(m.attach(info("C"), 22).is_err());
    assert_eq!(&log.borrow().closed, &["B", "A", "B"]);
}
#[test]
fn local_geometry_is_rate_limited_and_final_position_delivered() {
    let log = Rc::new(RefCell::new(Log::default()));
    let mut m = WindowManager::new(Factory(log.clone()));
    m.attach(info("A"), 3).unwrap();
    m.attach(info("B"), 4).unwrap();
    geom(&log, "A", area(1, 2, 400, 200));
    let intents = m.poll(ms(0)).unwrap();
    assert_eq!(intents.len(), 1);
    assert_eq!(intents[0].operation, Operation::Move { x: 1, y: 2 });
    geom(&log, "A", area(3, 4, 430, 210));
    assert!(m.poll(ms(10)).unwrap().is_empty());
    geom(&log, "A", area(5, 6, 450, 300));
    geom(&log, "B", area(9, 10, 400, 200));
    let b = m.poll(ms(20)).unwrap();
    assert_eq!(b.len(), 1);
    assert_eq!(b[0].lease, 4);
    assert!(m.poll(ms(39)).unwrap().is_empty());
    let a = m.poll(ms(40)).unwrap();
    assert_eq!(a.len(), 2);
    assert!(a.iter().all(|i| i.window_id == "A" && i.lease == 3));
    assert_eq!(a[0].operation, Operation::Move { x: 5, y: 6 });
    assert_eq!(a[1].operation, Operation::Resize { w: 450, h: 300 });
    assert!(m.poll(ms(120)).unwrap().is_empty());
}
#[test]
fn remote_updates_do_not_echo_and_metadata_does_not_discard_drag() {
    let log = Rc::new(RefCell::new(Log::default()));
    let mut m = WindowManager::new(Factory(log.clone()));
    let mut i = info("A");
    m.attach(i.clone(), 3).unwrap();
    i.bounds = area(500, 60, 400, 300);
    m.update(i.clone(), 3).unwrap();
    geom(&log, "A", i.bounds);
    assert!(m.poll(ms(2)).unwrap().is_empty());
    geom(&log, "A", area(501, 60, 400, 300));
    assert_eq!(m.poll(ms(3)).unwrap().len(), 1);
    geom(&log, "A", area(502, 61, 401, 301));
    assert!(m.poll(ms(4)).unwrap().is_empty());
    i.title = "New title".into();
    m.update(i.clone(), 3).unwrap();
    assert_eq!(m.poll(ms(43)).unwrap().len(), 2);
    i.bounds = area(600, 60, 410, 310);
    log.borrow_mut().fail = true;
    assert!(m.update(i.clone(), 3).is_err());
    log.borrow_mut().fail = false;
    m.update(i.clone(), 3).unwrap();
    geom(&log, "A", i.bounds);
    assert!(m.poll(ms(100)).unwrap().is_empty());
}
#[test]
fn an_intermediate_host_resize_does_not_drop_the_final_user_size() {
    let log = Rc::new(RefCell::new(Log::default()));
    let mut m = WindowManager::new(Factory(log.clone()));
    let mut host = info("A");
    m.attach(host.clone(), 3).unwrap();
    geom(&log, "A", area(host.bounds.x, host.bounds.y, 440, 240));
    assert_eq!(m.poll(ms(1)).unwrap()[0].operation, Operation::Resize { w: 440, h: 240 });
    geom(&log, "A", area(host.bounds.x, host.bounds.y, 480, 280));
    assert!(m.poll(ms(10)).unwrap().is_empty());
    host.bounds.w = 440;
    host.bounds.h = 240;
    m.update(host, 3).unwrap();
    let next = m.poll(ms(41)).unwrap();
    assert_eq!(next.len(), 1);
    assert_eq!(next[0].lease, 3);
    assert_eq!(next[0].operation, Operation::Resize { w: 480, h: 280 });
}

#[test]
fn close_waits_for_remote_removal_and_obeys_closable() {
    let log = Rc::new(RefCell::new(Log::default()));
    let mut m = WindowManager::new(Factory(log.clone()));
    let mut i = info("A");
    i.closable = false;
    m.attach(i.clone(), 33).unwrap();
    log.borrow_mut().events.insert(
        "A".into(),
        LocalEvents {
            focused: true,
            minimized: true,
            close: true,
            ..Default::default()
        },
    );
    let events = m.poll(ms(1)).unwrap();
    assert_eq!(events.len(), 2);
    assert_eq!(events[0].operation, Operation::Focus);
    assert_eq!(events[1].operation, Operation::Minimize);
    i.closable = true;
    m.update(i, 33).unwrap();
    log.borrow_mut().events.entry("A".into()).or_default().close = true;
    assert_eq!(m.poll(ms(2)).unwrap()[0].operation, Operation::Close);
    log.borrow_mut().events.entry("A".into()).or_default().close = true;
    assert!(m.poll(ms(3)).unwrap().is_empty());
    assert_eq!(m.len(), 1);
    drop(m);
    assert_eq!(&log.borrow().closed, &["A"]);
}
#[test]
fn negative_origin_and_different_density_round_trip() {
    let d = DesktopMapping::fit(area(-1920, 0, 1920, 1080), area(40, 80, 960, 540)).unwrap();
    let log = Rc::new(RefCell::new(Log::default()));
    let mut m = WindowManager::with_mapping(Factory(log.clone()), d);
    m.attach(info("A"), 5).unwrap();
    assert_eq!(log.borrow().updates[0].bounds, area(60, 100, 200, 100));
    geom(&log, "A", area(65, 113, 220, 120));
    let ops = m.poll(ms(1)).unwrap();
    assert_eq!(ops[0].operation, Operation::Move { x: -1870, y: 66 });
    assert_eq!(ops[1].operation, Operation::Resize { w: 440, h: 240 });
    assert!(DesktopMapping::new((0, 0), (0, 0), f64::NAN).is_err());
    assert!(d.to_remote(area(i32::MAX, 0, 100, 100)).is_err());
}

#[test]
fn stamped_frames_reject_stale_geometry_and_clear_on_reattach() {
    use rd_seamless::{protocol::FrameHeader, ControlError};
    let log = Rc::new(RefCell::new(Log::default()));
    let mut m = WindowManager::new(Factory(log.clone()));
    m.attach(info("A"), 41).unwrap();
    m.attach(info("B"), 42).unwrap();
    let head = FrameHeader {
        window_id: "A".into(),
        lease: 41,
        geometry: 9,
        width: 2,
        height: 1,
    };
    m.present_captured(&head, &frame(1)).unwrap();
    let newer = FrameHeader {
        geometry: 11,
        ..head.clone()
    };
    m.present_captured(&newer, &frame(2)).unwrap();
    assert_eq!(
        m.present_captured(&head, &frame(3)),
        Err(ControlError::StaleFrame)
    );
    assert_eq!(
        m.present_captured(
            &FrameHeader {
                width: 3,
                ..newer.clone()
            },
            &frame(4)
        ),
        Err(ControlError::StaleFrame)
    );
    assert_eq!(
        m.present_captured(
            &FrameHeader {
                window_id: "B".into(),
                ..newer.clone()
            },
            &frame(5)
        ),
        Err(ControlError::StaleLease)
    );
    assert_eq!(m.presented_stamp("A", 41).unwrap(), Some(&newer));
    m.present("A", 41, &frame(6)).unwrap();
    assert!(m.presented_stamp("A", 41).unwrap().is_none());
    assert_eq!(
        m.present_captured(&head, &frame(7)),
        Err(ControlError::StaleFrame)
    );
    m.detach("A", 41).unwrap();
    m.attach(info("A"), 55).unwrap();
    assert!(m.presented_stamp("A", 55).unwrap().is_none());
    assert_eq!(
        m.present_captured(&newer, &frame(8)),
        Err(ControlError::StaleLease)
    );
    let first = FrameHeader {
        lease: 55,
        geometry: 1,
        ..head
    };
    m.present_captured(&first, &frame(9)).unwrap();
    assert_eq!(m.presented_stamp("A", 55).unwrap(), Some(&first));
    assert_eq!(log.borrow().frames.len(), 4);
}
