#[cfg(any(target_os = "macos", windows))]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    use rd_seamless::client::{DesktopMapping, NativeWindows, WindowManager};
    use rd_seamless::{BackendError, Bounds, Frame, Operation, WindowInfo, WindowState};
    use std::time::Duration;
    let factory = NativeWindows::new()?;
    let starting_count = factory.live_surface_count();
    let work = factory.work_area()?;
    let mapping = DesktopMapping::new((-2048, 0), (work.x + 20, work.y + 20), 1.)?;
    let mut manager = WindowManager::with_mapping(factory, mapping);
    let info = |id: &str, x| WindowInfo {
        window_id: id.into(),
        app_name: "Seamless GUI probe".into(),
        bundle_or_exe: String::new(),
        title: format!("Seamless probe {id}"),
        bounds: Bounds {
            x,
            y: 30,
            w: 240,
            h: 150,
        },
        scale: 1.,
        state: WindowState::Normal,
        z_order: 0,
        closable: true,
    };
    let solid = |rgb: [u8; 3]| Frame {
        width: 3,
        height: 2,
        stride: 16,
        bgra: [[rgb[2], rgb[1], rgb[0], 255].repeat(3), vec![170; 4]]
            .concat()
            .repeat(2),
    };
    manager.attach(info("red", -2048), 71)?;
    manager.attach(info("blue", -1788), 72)?;
    manager.present("red", 71, &solid([255, 0, 0]))?;
    manager.present("blue", 72, &solid([0, 0, 255]))?;
    for n in 0..4 {
        manager.poll(Duration::from_millis(n * 10))?;
        std::thread::sleep(Duration::from_millis(10));
    }
    let red = manager.surface("red", 71)?.center_pixel()?;
    let blue = manager.surface("blue", 72)?.center_pixel()?;
    println!("Two rendered window centers RGB: {red:?}, {blue:?}");
    assert!(red[0] >= 250 && red[1] <= 4 && red[2] <= 4);
    assert!(blue[2] >= 250 && blue[0] <= 4 && blue[1] <= 4);
    for (id, lease) in [("red", 71), ("blue", 72)] {
        let viewport = manager
            .surface(id, lease)?
            .content_viewport()
            .ok_or("missing viewport")?;
        assert!((viewport.w / viewport.h - 1.5).abs() < 0.02);
    }
    let mut change = info("red", -2030);
    change.bounds.w = 280;
    manager.update(change, 71)?;
    for n in 0..6 {
        let results = manager.poll(Duration::from_millis(60 + n * 10))?;
        assert!(!results.iter().any(|e| matches!(
            e.operation,
            Operation::Move { .. } | Operation::Resize { .. }
        )));
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(manager.factory().live_surface_count(), starting_count + 2);
    let local_remote = Bounds {
        x: -2012,
        y: 37,
        w: 360,
        h: 240,
    };
    manager
        .surface("red", 71)?
        .set_local_bounds(mapping.to_local(local_remote)?)?;
    let mut intents = Vec::new();
    for n in 0..8 {
        intents.extend(manager.poll(Duration::from_millis(140 + n * 10))?);
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(
        intents.iter().any(|i| i.window_id == "red"
            && i.operation
                == Operation::Move {
                    x: local_remote.x,
                    y: local_remote.y
                }),
        "local move events {intents:?}"
    );
    assert!(
        intents.iter().any(|i| i.window_id == "red"
            && i.operation
                == Operation::Resize {
                    w: local_remote.w,
                    h: local_remote.h
                }),
        "local resize events {intents:?}"
    );
    manager.surface("blue", 72)?.request_close();
    let intents = manager.poll(Duration::from_millis(240))?;
    assert!(intents
        .iter()
        .any(|i| i.window_id == "blue" && i.lease == 72 && i.operation == Operation::Close));
    assert_eq!(manager.len(), 2);
    manager.detach("blue", 72)?;
    assert_eq!(manager.factory().live_surface_count(), starting_count + 1);
    assert!(matches!(
        manager.present("blue", 72, &solid([0, 0, 0])),
        Err(BackendError::NotFound)
    ));
    manager.disconnect();
    assert!(manager.is_empty());
    assert_eq!(manager.factory().live_surface_count(), starting_count);
    println!(
        "Native move, resize and close intents, remote update suppression, stale lease and OS surface count 2→1→0 passed."
    );
    Ok(())
}
#[cfg(not(any(target_os = "macos", windows)))]
fn main() {
    eprintln!("The native window probe requires a macOS or Windows desktop.");
}
