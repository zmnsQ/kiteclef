#![cfg(target_os = "macos")]
use rd_seamless::{
    macos::MacBackend, AppTarget, BackendError, BackgroundAccess, Binding, Bounds, Frame, Grants,
    Host, MouseButton, NativeWindow, Operation, WindowBackend, WindowInput, WindowScope,
};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

#[test]
fn rejects_unknown_window_and_inapplicable_launch_target() {
    let mut backend = MacBackend::default();
    assert_eq!(
        backend.control(u64::MAX, &Operation::Close),
        Err(BackendError::NotFound)
    );
    assert_eq!(backend.capture(u64::MAX), Err(BackendError::NotFound));
    assert_eq!(
        backend.launch(&AppTarget::WindowsExe("fixture.exe".into())),
        Err(BackendError::Unsupported)
    );
    assert_eq!(
        backend.launch(&AppTarget::MacBundle(
            "invalid.no-such-rd-seamless-test-app".into()
        )),
        Err(BackendError::NotFound)
    );
}

struct Fixture {
    child: Child,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    dir: PathBuf,
    pid: u32,
    bundle: String,
    target: u64,
    cover: u64,
}
impl Fixture {
    fn start() -> Self {
        Self::start_with(None)
    }
    fn start_with(mode: Option<&str>) -> Self {
        let dir = std::env::temp_dir().join(format!("rd-seamless-{}", uuid::Uuid::new_v4()));
        let contents = dir.join("SeamlessFixture.app/Contents");
        let binary = contents.join("MacOS/SeamlessFixture");
        std::fs::create_dir_all(binary.parent().unwrap()).unwrap();
        let bundle = format!("test.rd.seamless.fixture.{}", uuid::Uuid::new_v4().simple());
        std::fs::write(contents.join("Info.plist"), format!(r#"<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>{bundle}</string><key>CFBundleName</key><string>SeamlessFixture</string><key>CFBundleExecutable</key><string>SeamlessFixture</string><key>CFBundlePackageType</key><string>APPL</string><key>LSUIElement</key><true/></dict></plist>"#)).unwrap();
        let source = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("native/macos/fixture.m");
        assert!(Command::new("xcrun")
            .args([
                "clang",
                "-fobjc-arc",
                "-fblocks",
                "-framework",
                "Cocoa",
                "-framework",
                "ApplicationServices",
                "-framework",
                "ScreenCaptureKit",
                "-framework",
                "CoreMedia",
                "-framework",
                "CoreVideo"
            ])
            .arg(source.with_file_name("backend.m"))
            .arg(source)
            .arg("-o")
            .arg(&binary)
            .status()
            .unwrap()
            .success());
        let mut command = Command::new(binary);
        command.stdin(Stdio::piped()).stdout(Stdio::piped());
        if let Some(mode) = mode {
            command.arg(mode);
        }
        let mut child = command.spawn().unwrap();
        let input = child.stdin.take().unwrap();
        let mut output = BufReader::new(child.stdout.take().unwrap());
        let mut line = String::new();
        output.read_line(&mut line).unwrap();
        let ids: Vec<u64> = line
            .split_whitespace()
            .map(|v| v.parse().unwrap())
            .collect();
        assert_eq!(ids.len(), 3);
        Self {
            child,
            input,
            output,
            dir,
            pid: ids[0] as u32,
            bundle,
            target: ids[1],
            cover: ids[2],
        }
    }
    fn cmd(&mut self, cmd: &str) -> String {
        writeln!(self.input, "{cmd}").unwrap();
        self.input.flush().unwrap();
        let mut line = String::new();
        self.output.read_line(&mut line).unwrap();
        line.trim().to_owned()
    }

    // The oracle comes from NSWindow.frame in the independent fixture process.
    // Require both CG rows to agree in the same snapshot across successive polls.
    fn settled_bounds(&mut self, backend: &mut MacBackend) -> [Bounds; 2] {
        let expected: [Bounds; 2] = serde_json::from_str(&self.cmd("bounds")).unwrap();
        let until = Instant::now() + Duration::from_secs(5);
        let mut matches = 0;
        loop {
            let rows = backend.list().unwrap();
            let observed = [self.target, self.cover].map(|id| {
                rows.iter()
                    .find(|w| w.id == id && w.pid == self.pid)
                    .map(|w| w.bounds)
            });
            if observed == expected.map(Some) {
                matches += 1;
                if matches == 3 {
                    return expected;
                }
            } else {
                matches = 0;
            }
            assert!(
                Instant::now() < until,
                "CG window geometry did not settle: {observed:?}, AppKit expected {expected:?}"
            );
            std::thread::sleep(Duration::from_millis(40));
        }
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn window(backend: &mut MacBackend, id: u64) -> NativeWindow {
    let until = Instant::now() + Duration::from_secs(3);
    loop {
        let rows = backend.list().unwrap();
        if let Some(w) = rows.into_iter().find(|w| w.id == id) {
            return w;
        }
        assert!(Instant::now() < until, "fixture window {id} was not listed");
        std::thread::sleep(Duration::from_millis(50));
    }
}
fn center(frame: &Frame) -> [u8; 4] {
    frame.validate().unwrap();
    let i = ((frame.height / 2) * frame.stride + (frame.width / 2) * 4) as usize;
    frame.bgra[i..i + 4].try_into().unwrap()
}

#[test]
#[ignore = "opens two temporary Cocoa windows; requires a logged-in desktop and screen recording"]
fn sck_captures_the_occluded_window_at_native_scale() {
    let mut f = Fixture::start();
    let mut backend = MacBackend::default();
    assert_eq!(f.cmd("cover"), "ok");
    f.settled_bounds(&mut backend);
    assert_eq!(f.cmd("capture-cycle"), "stopped 3");
    let target = window(&mut backend, f.target);
    let cover = window(&mut backend, f.cover);
    assert_eq!(target.pid, f.pid);
    assert_eq!(target.bounds, cover.bounds);
    let order = f.cmd("order");
    let indices: Vec<i64> = order
        .split_whitespace()
        .map(|x| x.parse().unwrap())
        .collect();
    assert_eq!(indices.len(), 2);
    assert!(
        indices.iter().all(|x| *x >= 0 && *x < 10000),
        "both test windows must be on screen: {order}"
    );
    assert_ne!(indices[0], indices[1]);
    // Both windows have identical bounds and both remain on-screen. Whichever
    // is behind must still produce its own distinct center color.
    let green_result = backend.capture(f.target);
    let red_result = backend.capture(f.cover);
    if !unsafe { CGPreflightScreenCaptureAccess() } {
        assert_eq!(green_result, Err(BackendError::PermissionDenied));
        assert_eq!(red_result, Err(BackendError::PermissionDenied));
        for (cmd, green) in [("pixels-green", true), ("pixels-red", false)] {
            let reply = f.cmd(cmd);
            let fields: Vec<_> = reply.split_whitespace().collect();
            assert_eq!(fields.first(), Some(&"ok"), "own-process SCK: {reply}");
            let values: Vec<u32> = fields[1..].iter().map(|v| v.parse().unwrap()).collect();
            let [w, h, b, g, r, a] = values.as_slice() else {
                panic!("{reply}")
            };
            assert!((*w as f64 - target.bounds.w as f64 * target.scale).abs() <= 2.);
            assert!((*h as f64 - target.bounds.h as f64 * target.scale).abs() <= 2.);
            assert!(
                *b < 80
                    && *a > 220
                    && if green {
                        *g > 180 && *r < 80
                    } else {
                        *r > 180 && *g < 80
                    },
                "{reply}"
            );
            eprintln!("own-window {cmd}: {reply}");
        }
        eprintln!(
            "external screen recording denied; verified both windows using current-process SCK"
        );
        return;
    }
    let green = green_result.expect("SCK capture of green window");
    let red = red_result.expect("SCK capture of red window");
    let [b, g, r, a] = center(&green);
    assert!(
        g > 180 && r < 80 && b < 80 && a > 220,
        "BGRA {:?}",
        [b, g, r, a]
    );
    let [b, g, r, a] = center(&red);
    assert!(
        r > 180 && g < 80 && b < 80 && a > 220,
        "BGRA {:?}",
        [b, g, r, a]
    );
    assert!((f64::from(green.width) - f64::from(target.bounds.w) * target.scale).abs() <= 2.);
    assert!((f64::from(green.height) - f64::from(target.bounds.h) * target.scale).abs() <= 2.);
    eprintln!(
        "occluded BGRA {}x{}, {:.1}x",
        green.width, green.height, target.scale
    );
}

#[test]
#[ignore = "opens temporary Cocoa windows and exercises their AX controls; requires accessibility"]
fn ax_controls_only_the_exact_fixture_window_and_rejects_ambiguity() {
    let mut f = Fixture::start();
    let mut backend = MacBackend::default();
    f.settled_bounds(&mut backend);
    let cover = window(&mut backend, f.cover);
    let target = window(&mut backend, f.target);
    assert_eq!(target.pid, f.pid);
    assert_eq!(f.cmd("ambiguous"), "ok");
    let ambiguous = backend.control(f.target, &Operation::Close);
    if !unsafe { AXIsProcessTrusted() } {
        assert_eq!(ambiguous, Err(BackendError::PermissionDenied));
        for op in [
            Operation::Focus,
            Operation::Move { x: 90, y: 90 },
            Operation::Resize { w: 150, h: 100 },
            Operation::Minimize,
        ] {
            assert_eq!(
                backend.control(f.target, &op),
                Err(BackendError::PermissionDenied)
            );
        }
        assert_eq!(f.cmd("state"), "0 1 0 1");
        eprintln!("external accessibility denied; all five AX actions rejected and fixture windows stayed intact");
        return;
    }
    assert!(
        matches!(ambiguous, Err(BackendError::Failed(_))),
        "ambiguous AX result {ambiguous:?}"
    );
    assert_eq!(f.cmd("state"), "0 1 0 1");
    assert_eq!(f.cmd("unique"), "ok");
    let x = target.bounds.x + 35;
    let y = target.bounds.y - 15;
    let w = target.bounds.w + 20;
    let h = target.bounds.h + 10;
    backend
        .control(f.target, &Operation::Move { x, y })
        .unwrap();
    backend
        .control(f.target, &Operation::Resize { w, h })
        .unwrap();
    let actual = window(&mut backend, f.target);
    assert_eq!(
        (
            actual.bounds.x,
            actual.bounds.y,
            actual.bounds.w,
            actual.bounds.h
        ),
        (x, y, w, h)
    );
    assert_eq!(window(&mut backend, f.cover).bounds, cover.bounds);
    backend.control(f.target, &Operation::Focus).unwrap();
    backend.control(f.target, &Operation::Minimize).unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while !f.cmd("state").starts_with("1 ") {
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(30));
    }
    assert_eq!(f.cmd("restore"), "ok");
    backend.control(f.target, &Operation::Close).unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while f.cmd("state") != "0 0 0 1" {
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(30));
    }
}

extern "C" {
    fn CGPreflightScreenCaptureAccess() -> bool;
    fn AXIsProcessTrusted() -> bool;
}

#[test]
#[ignore = "opens temporary Cocoa windows and reads their live global geometry"]
fn cg_reports_fixture_moves_and_resizes_in_global_points() {
    let mut f = Fixture::start();
    let mut backend = MacBackend::default();
    f.settled_bounds(&mut backend);
    let target = window(&mut backend, f.target);
    let cover = window(&mut backend, f.cover);
    assert_eq!(target.pid, f.pid);
    assert!(target
        .bundle_or_exe
        .starts_with("test.rd.seamless.fixture."));
    backend
        .launch(&AppTarget::MacBundle(target.bundle_or_exe.clone()))
        .expect("open local registered fixture bundle");
    assert_eq!(f.cmd("geometry"), "ok");
    let until = Instant::now() + Duration::from_secs(3);
    loop {
        let bounds = window(&mut backend, f.target).bounds;
        if bounds.w == target.bounds.w + 30
            && bounds.h == target.bounds.h + 8
            && bounds.x == target.bounds.x + 20
            && bounds.y == target.bounds.y - 20
        {
            break;
        }
        assert!(
            Instant::now() < until,
            "fixture move/resize did not reach CGWindowList"
        );
        std::thread::sleep(Duration::from_millis(35));
    }
    assert_eq!(window(&mut backend, f.cover).bounds, cover.bounds);
    assert_eq!(f.cmd("hide"), "ok");
    let until = Instant::now() + Duration::from_secs(3);
    while backend.list().unwrap().iter().any(|w| w.id == f.target) {
        assert!(
            Instant::now() < until,
            "an ordered-out window must disappear from the public list"
        );
        std::thread::sleep(Duration::from_millis(35));
    }
    assert_eq!(backend.capture(f.target), Err(BackendError::NotFound));
    assert_eq!(window(&mut backend, f.cover).pid, f.pid);
}

fn json_rpc(host: &mut Host<MacBackend>, id: &mut u64, method: &str, params: Value) -> Value {
    *id += 1;
    let request = json!({ "v":1, "id":*id, "method":method, "params":params });
    let reply = host.handle_json(&serde_json::to_vec(&request).unwrap());
    assert_eq!(reply.id, *id);
    serde_json::to_value(reply).unwrap()
}

#[test]
#[ignore = "opens two Cocoa windows and captures the occluded one through the real authorized host"]
fn protocol_attaches_maps_and_detaches_an_occluded_fixture_window() {
    let mut f = Fixture::start();
    let grants = Grants {
        scope: WindowScope::Applications([f.bundle.clone()].into()),
        capture: true,
        control: true,
        launch_catalog: Default::default(),
        background: BackgroundAccess::Allowlist,
        background_control: true,
    };
    let mut backend = MacBackend::default();
    assert_eq!(f.cmd("cover"), "ok");
    let [green_bounds, red_bounds] = f.settled_bounds(&mut backend);
    assert_eq!(green_bounds, red_bounds);
    let mut host = Host::new(backend, grants);
    let mut id = 0;
    let until = Instant::now() + Duration::from_secs(3);
    let (green, red) = loop {
        let reply = json_rpc(&mut host, &mut id, "seamless.windows.list", json!({}));
        assert_eq!(reply["result"]["kind"], "snapshot", "{reply}");
        let rows = reply["result"]["windows"].as_array().unwrap();
        assert!(
            rows.iter().all(|entry| entry["bundle_or_exe"] == f.bundle),
            "fixture grant leaked another application's window"
        );
        let find = |title: &str| {
            let mut matches = rows.iter().filter(|w| w["title"] == title);
            let entry = matches.next().cloned();
            assert!(matches.next().is_none(), "ambiguous fixture title");
            entry
        };
        if let (Some(green), Some(red)) = (find("rd-seamless green"), find("rd-seamless red")) {
            break (green, red);
        }
        assert!(
            Instant::now() < until,
            "did not discover both titled test windows; screen recording permission is required"
        );
        std::thread::sleep(Duration::from_millis(30));
    };
    assert_eq!(green["bounds"], json!(green_bounds));
    assert_eq!(red["bounds"], json!(red_bounds));
    let order = f.cmd("order");
    let ranks: Vec<usize> = order
        .split_whitespace()
        .map(|n| n.parse().unwrap())
        .collect();
    assert_eq!(ranks.len(), 2);
    assert!(
        ranks.iter().all(|r| *r < 10000) && ranks[0] != ranks[1],
        "both windows must be onscreen at distinct z positions: {order}"
    );
    let want_green = ranks[0] > ranks[1];
    let target = if want_green { green } else { red };
    let attached = json_rpc(
        &mut host,
        &mut id,
        "seamless.window.attach",
        json!({"window_id":target["window_id"]}),
    );
    assert_eq!(attached["result"]["kind"], "attached", "{attached}");
    let binding: Binding = serde_json::from_value(attached["result"]["binding"].clone()).unwrap();
    assert_eq!(binding.window_id, target["window_id"].as_str().unwrap());
    let (stamp, frame) = host
        .capture(&binding)
        .expect("host must produce a real cross-process SCK frame");
    let [b, g, r, a] = center(&frame);
    assert!(
        b < 80
            && a > 220
            && if want_green {
                g > 180 && r < 80
            } else {
                r > 180 && g < 80
            },
        "rear window BGRA {:?}",
        [b, g, r, a]
    );
    assert_eq!((stamp.width, stamp.height), (frame.width, frame.height));
    let bounds = if want_green { green_bounds } else { red_bounds };
    let vw = f64::from(frame.width) * 0.75;
    let vh = f64::from(frame.height) * 0.75;
    let input = json!({"frame":stamp,"viewport":{"x":24.0,"y":17.0,"w":vw,"h":vh},"x":24.0+vw/2.0,"y":17.0+vh/2.0});
    let mapped = json_rpc(
        &mut host,
        &mut id,
        "seamless.window.map_input",
        input.clone(),
    );
    assert_eq!(mapped["result"]["kind"], "mapped", "{mapped}");
    assert_eq!(mapped["result"]["binding"], json!(binding));
    let expected = json!({"window_x":bounds.w/2,"window_y":bounds.h/2,
        "screen_x":bounds.x + (bounds.w/2) as i32,"screen_y":bounds.y + (bounds.h/2) as i32,
        "pixel_x":frame.width/2,"pixel_y":frame.height/2});
    assert_eq!(mapped["result"]["point"], expected);
    let detached = json_rpc(&mut host, &mut id, "seamless.window.detach", json!(binding));
    assert_eq!(detached["result"]["kind"], "applied", "{detached}");
    let rejected = json_rpc(&mut host, &mut id, "seamless.window.map_input", input);
    assert_eq!(rejected["error"]["code"], "stale_lease", "{rejected}");
    eprintln!(
        "real host mapped {}x{} rear-window frame {:?} to {}, revoked lease rejected",
        frame.width,
        frame.height,
        [b, g, r, a],
        expected
    );
}

#[test]
#[ignore = "posts real pointer and keyboard events into temporary Cocoa windows; requires accessibility and event posting"]
fn direct_input_reaches_the_leased_window_and_refuses_a_covered_point() {
    let mut f = Fixture::start_with(Some("--input"));
    let mut backend = MacBackend::default();
    assert_eq!(f.cmd("solo"), "ok");
    let target = window(&mut backend, f.target);

    let point = |raw: String| -> (f64, f64) {
        let values: Vec<f64> = raw
            .split_whitespace()
            .map(|v| v.parse().unwrap())
            .collect();
        assert_eq!(values.len(), 2, "unexpected point answer {raw}");
        (values[0], values[1])
    };
    let (fx, fy) = point(f.cmd("field-point"));
    let (bx, by) = point(f.cmd("button-point"));

    // Another application may be frontmost on the host; the click still has to
    // land on the leased window and must not be refused for that reason.
    backend
        .window_input(
            &target,
            &WindowInput::MouseDown { nx: fx, ny: fy, button: MouseButton::Left, clicks: 1 },
        )
        .expect("click on the leased window was refused");
    backend
        .window_input(
            &target,
            &WindowInput::MouseUp { nx: fx, ny: fy, button: MouseButton::Left, clicks: 1 },
        )
        .expect("release on the leased window was refused");
    std::thread::sleep(Duration::from_millis(200));
    backend
        .window_input(&target, &WindowInput::Text { text: "kite".into() })
        .expect("typing into the leased window was refused");
    std::thread::sleep(Duration::from_millis(200));
    let fields = f.cmd("fields");
    assert!(fields.contains("text=kite"), "typed text did not arrive: {fields}");

    backend
        .window_input(
            &target,
            &WindowInput::MouseDown { nx: bx, ny: by, button: MouseButton::Left, clicks: 1 },
        )
        .expect("button click on the leased window was refused");
    backend
        .window_input(
            &target,
            &WindowInput::MouseUp { nx: bx, ny: by, button: MouseButton::Left, clicks: 1 },
        )
        .expect("button release on the leased window was refused");
    std::thread::sleep(Duration::from_millis(200));
    let fields = f.cmd("fields");
    assert!(fields.contains("clicks=1"), "button press did not arrive: {fields}");

    // A point the leased window does not own stays refused.
    assert_eq!(f.cmd("cover-front"), "ok");
    std::thread::sleep(Duration::from_millis(200));
    let covered = backend.window_input(
        &target,
        &WindowInput::MouseDown { nx: bx, ny: by, button: MouseButton::Left, clicks: 1 },
    );
    assert!(covered.is_err(), "click through a covering window must stay refused");
}

#[test]
#[ignore = "posts real pointer events under a foreign overlay; requires accessibility and event posting"]
fn direct_input_refuses_a_point_owned_by_a_foreign_overlay() {
    let mut f = Fixture::start_with(Some("--input"));
    let mut backend = MacBackend::default();
    assert_eq!(f.cmd("solo"), "ok");
    let target = window(&mut backend, f.target);
    let values: Vec<f64> = f
        .cmd("field-point")
        .split_whitespace()
        .map(|v| v.parse().unwrap())
        .collect();
    assert_eq!(values.len(), 2);
    let (fx, fy) = (values[0], values[1]);

    // A floating panel owned by another process now covers the whole fixture.
    let _overlay = Fixture::start_with(Some("--overlay"));
    std::thread::sleep(Duration::from_millis(600));

    let refused = backend.window_input(
        &target,
        &WindowInput::MouseDown { nx: fx, ny: fy, button: MouseButton::Left, clicks: 1 },
    );
    assert!(refused.is_err(), "a click under a foreign overlay must stay refused");

    // The refusal has to be a refusal, not a click that lands somewhere else.
    std::thread::sleep(Duration::from_millis(300));
    let fields = f.cmd("fields");
    assert!(fields.contains("text=") && !fields.contains("kite"), "input leaked: {fields}");
    assert!(fields.contains("clicks=0"), "click reached the leased window: {fields}");
}

#[test]
#[ignore = "posts real keyboard events while a sibling window of the same app is focused; requires accessibility and event posting"]
fn typing_never_leaves_the_leased_window_when_a_sibling_is_focused() {
    let mut f = Fixture::start_with(Some("--input"));
    let mut backend = MacBackend::default();
    assert_eq!(f.cmd("solo"), "ok");
    let target = window(&mut backend, f.target);

    // The same application focuses another one of its windows.
    assert_eq!(f.cmd("focus-cover"), "ok");
    std::thread::sleep(Duration::from_millis(400));

    let outcome = backend.window_input(&target, &WindowInput::Text { text: "kite".into() });
    std::thread::sleep(Duration::from_millis(300));

    let cover = f.cmd("cover-fields");
    assert!(
        !cover.contains("kite"),
        "typed text leaked into a sibling window of the same application: {cover}"
    );
    if outcome.is_ok() {
        let fields = f.cmd("fields");
        assert!(
            fields.contains("text=kite"),
            "typing was accepted but did not reach the leased window: {fields}"
        );
    }
}

fn parse_point(raw: String) -> (f64, f64) {
    let values: Vec<f64> = raw.split_whitespace().map(|v| v.parse().unwrap()).collect();
    assert_eq!(values.len(), 2, "unexpected point answer {raw}");
    (values[0], values[1])
}

#[test]
#[ignore = "posts a real pointer event onto plain window background; requires accessibility and event posting"]
fn direct_input_still_clicks_plain_window_background() {
    let mut f = Fixture::start_with(Some("--input"));
    let mut backend = MacBackend::default();
    assert_eq!(f.cmd("solo"), "ok");
    let target = window(&mut backend, f.target);
    let (nx, ny) = parse_point(f.cmd("bg-point"));
    backend
        .window_input(
            &target,
            &WindowInput::MouseDown { nx, ny, button: MouseButton::Left, clicks: 1 },
        )
        .expect("a click on plain window background was refused");
    backend
        .window_input(
            &target,
            &WindowInput::MouseUp { nx, ny, button: MouseButton::Left, clicks: 1 },
        )
        .expect("a release on plain window background was refused");
}

#[test]
#[ignore = "posts real pointer events under a same-process floating panel; requires accessibility and event posting"]
fn direct_input_refuses_a_same_process_overlay_point() {
    let mut f = Fixture::start_with(Some("--input"));
    let mut backend = MacBackend::default();
    assert_eq!(f.cmd("solo"), "ok");
    let target = window(&mut backend, f.target);
    let (fx, fy) = parse_point(f.cmd("field-point"));
    let (bx, by) = parse_point(f.cmd("button-point"));

    // The same process floats a non-layer-0 panel above its own leased window.
    assert_eq!(f.cmd("panel-on"), "ok");
    std::thread::sleep(Duration::from_millis(400));

    let field_click = backend.window_input(
        &target,
        &WindowInput::MouseDown { nx: fx, ny: fy, button: MouseButton::Left, clicks: 1 },
    );
    assert!(field_click.is_err(), "a click under a same-process panel must stay refused");
    let button_click = backend.window_input(
        &target,
        &WindowInput::MouseDown { nx: bx, ny: by, button: MouseButton::Left, clicks: 1 },
    );
    assert!(button_click.is_err(), "a click under a same-process panel must stay refused");
    std::thread::sleep(Duration::from_millis(300));
    let fields = f.cmd("fields");
    assert!(fields.contains("clicks=0"), "the button was pressed through the panel: {fields}");

    // The refusal is not permanent: the same point works once the panel is gone.
    assert_eq!(f.cmd("panel-off"), "ok");
    std::thread::sleep(Duration::from_millis(400));
    backend
        .window_input(
            &target,
            &WindowInput::MouseDown { nx: bx, ny: by, button: MouseButton::Left, clicks: 1 },
        )
        .expect("the click stayed refused after the panel was removed");
    backend
        .window_input(
            &target,
            &WindowInput::MouseUp { nx: bx, ny: by, button: MouseButton::Left, clicks: 1 },
        )
        .expect("the release stayed refused after the panel was removed");
    std::thread::sleep(Duration::from_millis(300));
    let fields = f.cmd("fields");
    assert!(fields.contains("clicks=1"), "the button press did not arrive: {fields}");
}

#[test]
#[ignore = "posts real pointer events while accessibility cannot resolve the window; requires accessibility and event posting"]
fn direct_input_refuses_when_the_ax_window_is_not_locatable() {
    let mut f = Fixture::start_with(Some("--input"));
    let mut backend = MacBackend::default();
    assert_eq!(f.cmd("solo"), "ok");
    let target = window(&mut backend, f.target);
    let (fx, fy) = parse_point(f.cmd("field-point"));

    // The CG row still owns the point, but accessibility can no longer resolve
    // a unique window for it. This is not a permission revocation.
    assert_eq!(f.cmd("untitled"), "ok");
    std::thread::sleep(Duration::from_millis(400));
    let refused = backend.window_input(
        &target,
        &WindowInput::MouseDown { nx: fx, ny: fy, button: MouseButton::Left, clicks: 1 },
    );
    assert!(
        refused.is_err(),
        "an unresolvable accessibility window must refuse the click instead of delivering it"
    );
    std::thread::sleep(Duration::from_millis(300));
    let fields = f.cmd("fields");
    assert!(fields.contains("clicks=0"), "input was delivered without an AX window: {fields}");

    assert_eq!(f.cmd("retitle"), "ok");
    std::thread::sleep(Duration::from_millis(400));
    backend
        .window_input(
            &target,
            &WindowInput::MouseDown { nx: fx, ny: fy, button: MouseButton::Left, clicks: 1 },
        )
        .expect("the click stayed refused after the window became resolvable again");
}
