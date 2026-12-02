#![cfg(windows)]
use rd_seamless::{
    windows::WinBackend, AppTarget, BackendError, NativeWindow, Operation, WindowBackend,
    WindowState,
};
use std::{
    fs,
    path::{Path, PathBuf},
    process::{Child, Command},
    thread,
    time::{Duration, Instant},
};
use windows::{
    core::{w, PCWSTR},
    Win32::{
        Foundation::*,
        Graphics::{Dwm::DwmFlush, Gdi::*},
        System::{LibraryLoader::GetModuleHandleW, RemoteDesktop::ProcessIdToSessionId},
        UI::{HiDpi::*, WindowsAndMessaging::*},
    },
};

const SOURCE_COLOR: [u8; 4] = [32, 80, 210, 255];
const COVER_COLOR: [u8; 4] = [210, 70, 30, 255];

fn session() -> u32 {
    let mut value = 0;
    unsafe { ProcessIdToSessionId(std::process::id(), &mut value) }.unwrap();
    value
}

fn await_value<T>(label: &str, mut probe: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(value) = probe() {
            return value;
        }
        assert!(Instant::now() < deadline, "timeout: {label}");
        thread::sleep(Duration::from_millis(25));
    }
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(Some(0)).collect()
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    DefWindowProcW(hwnd, msg, wp, lp)
}
unsafe fn make_window(class: PCWSTR, title: &str, brush: COLORREF, instance: HINSTANCE) -> HWND {
    let wc = WNDCLASSW {
        hInstance: instance,
        lpszClassName: class,
        lpfnWndProc: Some(wndproc),
        hbrBackground: CreateSolidBrush(brush),
        ..Default::default()
    };
    assert_ne!(RegisterClassW(&wc), 0);
    let title = wide(title);
    let hwnd = CreateWindowExW(
        WINDOW_EX_STYLE(0),
        class,
        PCWSTR(title.as_ptr()),
        WS_OVERLAPPEDWINDOW,
        80,
        80,
        560,
        380,
        None,
        None,
        Some(instance),
        None,
    )
    .unwrap();
    let _ = ShowWindow(hwnd, SW_SHOW);
    let _ = UpdateWindow(hwnd);
    hwnd
}

#[test]
#[ignore = "child GUI fixture launched by native_window_operations"]
fn fixture_process() {
    let folder = PathBuf::from(
        std::env::var_os("RD_SEAMLESS_WINDOW_TEST").expect("fixture directory required"),
    );
    let parent = std::env::var("RD_SEAMLESS_TEST_PARENT")
        .unwrap()
        .parse::<u32>()
        .unwrap();
    unsafe {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let instance: HINSTANCE = GetModuleHandleW(None).unwrap().into();
        let foreground = GetForegroundWindow();
        let source = make_window(
            w!("RD.Seamless.Fixture.Source"),
            "RD Seamless test source",
            COLORREF(0x2050d2),
            instance,
        );
        let cover = make_window(
            w!("RD.Seamless.Fixture.Cover"),
            "RD Seamless test cover",
            COLORREF(0xd2461e),
            instance,
        );
        // A launcher or terminal can stay in front of both normal fixture windows.
        // Keep this fixture's cover on top until the occluded captures finish.
        SetWindowPos(cover, Some(HWND_TOPMOST), 80, 80, 560, 380, SWP_SHOWWINDOW).unwrap();
        let _ = SetForegroundWindow(cover);
        let _ = AllowSetForegroundWindow(parent);
        DwmFlush().unwrap();
        let marker = folder.join("marker.tmp");
        fs::write(
            &marker,
            format!("{} {}", source.0 as usize, cover.0 as usize),
        )
        .unwrap();
        fs::rename(marker, folder.join("ready")).unwrap();
        use windows::Win32::System::Threading::{
            OpenProcess, WaitForSingleObject, PROCESS_SYNCHRONIZE,
        };
        let parent_handle = OpenProcess(PROCESS_SYNCHRONIZE, false, parent).unwrap();
        SetTimer(Some(cover), 1, 250, None);
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
            if !IsWindow(Some(source)).as_bool()
                || WaitForSingleObject(parent_handle, 0) == WAIT_OBJECT_0
            {
                break;
            }
        }
        let _ = CloseHandle(parent_handle);
        let _ = DestroyWindow(cover);
        if IsWindow(Some(foreground)).as_bool() {
            let _ = SetForegroundWindow(foreground);
        }
    }
}

struct TestChild {
    process: Child,
    folder: PathBuf,
}
impl Drop for TestChild {
    fn drop(&mut self) {
        if self.process.try_wait().ok().flatten().is_none() {
            let _ = self.process.kill();
        }
        let _ = self.process.wait();
        for file in [
            "ready",
            "marker.tmp",
            "launch-proof.exe",
            "launch-proof.ran",
        ] {
            let _ = fs::remove_file(self.folder.join(file));
        }
        let _ = fs::remove_dir(&self.folder);
    }
}
fn pick(backend: &mut WinBackend, pid: u32, name: &str) -> Option<NativeWindow> {
    backend
        .list()
        .expect("enumerate interactive desktop")
        .into_iter()
        .find(|w| w.pid == pid && w.title == name)
}
fn pixel(frame: &rd_seamless::Frame) -> [u8; 4] {
    let midpoint = (frame.height / 2 * frame.stride + frame.width / 2 * 4) as usize;
    frame.bgra[midpoint..midpoint + 4].try_into().unwrap()
}

#[test]
#[ignore = "requires an unlocked Windows user desktop with WGC"]
fn native_window_operations() {
    assert_ne!(session(), 0, "test requires a signed-in user desktop");
    let folder =
        std::env::temp_dir().join(format!("rd-seamless-window-test-{}", uuid::Uuid::new_v4()));
    fs::create_dir(&folder).unwrap();
    let exe = std::env::current_exe().unwrap();
    let process = Command::new(&exe)
        .args(["--ignored", "--exact", "fixture_process", "--nocapture"])
        .env("RD_SEAMLESS_WINDOW_TEST", &folder)
        .env("RD_SEAMLESS_TEST_PARENT", std::process::id().to_string())
        .spawn()
        .unwrap();
    let mut fixture = TestChild { process, folder };
    let pid = fixture.process.id();
    let ready = fixture.folder.join("ready");
    let (source, cover) = await_value("fixture created both windows", || {
        let data = fs::read_to_string(&ready).ok()?;
        let (a, b) = data.split_once(' ')?;
        Some((
            HWND(a.parse::<usize>().ok()? as *mut _),
            HWND(b.parse::<usize>().ok()? as *mut _),
        ))
    });
    let _scope =
        unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
    let mut backend = WinBackend::default();
    let info = pick(&mut backend, pid, "RD Seamless test source").unwrap();
    let occluder = pick(&mut backend, pid, "RD Seamless test cover").unwrap();
    assert_eq!(info.pid, pid);
    assert!(info.scale > 0.0 && info.closable);
    assert!(Path::new(&info.bundle_or_exe).file_name() == exe.file_name());
    assert!(!info.app_name.is_empty());
    assert!(occluder.z_order < info.z_order);
    let point = POINT {
        x: info.bounds.x + info.bounds.w as i32 / 2,
        y: info.bounds.y + info.bounds.h as i32 / 2,
    };
    assert_eq!(
        unsafe { GetAncestor(WindowFromPoint(point), GA_ROOT) },
        cover,
        "source must actually be occluded"
    );
    let captured = backend
        .capture(info.id)
        .expect("WGC snapshot of occluded fixture");
    captured.validate().unwrap();
    assert_eq!(pixel(&captured), SOURCE_COLOR);
    let cover_frame = backend.capture(occluder.id).unwrap();
    assert_eq!(pixel(&cover_frame), COVER_COLOR);
    // WGC frame dimensions track the composed extended bounds (one-pixel rounding
    // on some DPI settings) independently of the point on the desktop.
    assert!(
        captured.width.abs_diff(info.bounds.w) <= 2 && captured.height.abs_diff(info.bounds.h) <= 2,
        "captured {}x{}, DWM {:?}",
        captured.width,
        captured.height,
        info.bounds
    );
    eprintln!(
        "session={} source PID verified; occluded WGC={}x{} center={:?}, overlay={:?}, scale={}",
        session(),
        captured.width,
        captured.height,
        pixel(&captured),
        pixel(&cover_frame),
        info.scale
    );
    // A full COM uninitialize/reinitialize cycle must not leave a stale WGC factory.
    // Each new backend acquires its own apartment and D3D device, then reuses them.
    drop(backend);
    let mut checkpoints = Vec::new();
    for _ in 0..3 {
        let mut cycle = WinBackend::default();
        let id = pick(&mut cycle, pid, "RD Seamless test source").unwrap().id;
        for _ in 0..5 {
            assert_eq!(pixel(&cycle.capture(id).unwrap()), SOURCE_COLOR);
        }
        drop(cycle);
        thread::sleep(Duration::from_millis(200));
        let mut count = 0;
        unsafe {
            use windows::Win32::System::Threading::{GetCurrentProcess, GetProcessHandleCount};
            GetProcessHandleCount(GetCurrentProcess(), &mut count).unwrap();
        }
        checkpoints.push(count);
    }
    eprintln!("15 additional WGC snapshots over 3 complete backend lifetimes; process handles after each drop: {checkpoints:?}");
    unsafe {
        SetWindowPos(
            cover,
            Some(HWND_NOTOPMOST),
            0,
            0,
            0,
            0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
        )
        .unwrap();
    }
    let mut backend = WinBackend::default();
    let info = pick(&mut backend, pid, "RD Seamless test source").unwrap();
    backend.control(info.id, &Operation::Focus).unwrap();
    await_value("focused window", || unsafe {
        (GetForegroundWindow() == source).then_some(())
    });
    let (x, y) = (info.bounds.x + 30, info.bounds.y + 20);
    backend.control(info.id, &Operation::Move { x, y }).unwrap();
    await_value("physical move", || {
        pick(&mut backend, pid, "RD Seamless test source")
            .filter(|w| w.bounds.x == x && w.bounds.y == y)
    });
    backend
        .control(info.id, &Operation::Resize { w: 490, h: 325 })
        .unwrap();
    await_value("physical resize", || {
        pick(&mut backend, pid, "RD Seamless test source")
            .filter(|w| w.bounds.w == 490 && w.bounds.h == 325)
    });
    let resized = backend.capture(info.id).unwrap();
    assert!(resized.width.abs_diff(490) <= 2 && resized.height.abs_diff(325) <= 2);
    assert_eq!(pixel(&resized), SOURCE_COLOR);
    eprintln!("Resized WGC={}x{}", resized.width, resized.height);
    backend.control(info.id, &Operation::Minimize).unwrap();
    await_value("minimized window", || {
        pick(&mut backend, pid, "RD Seamless test source")
            .filter(|w| w.state == WindowState::Minimized)
    });
    assert!(matches!(
        backend.capture(info.id),
        Err(BackendError::Unsupported)
    ));
    backend.control(info.id, &Operation::Close).unwrap();
    await_value("application closed its window", || {
        (!unsafe { IsWindow(Some(source)).as_bool() }).then_some(())
    });
    assert!(matches!(
        backend.control(info.id, &Operation::Focus),
        Err(BackendError::NotFound)
    ));
    assert!(fixture.process.wait().unwrap().success());
    let app = fixture.folder.join("launch-proof.exe");
    fs::copy(&exe, &app).unwrap();
    backend.launch(&AppTarget::WindowsExe(app.clone())).unwrap();
    await_value("catalog application ran", || {
        fixture
            .folder
            .join("launch-proof.ran")
            .exists()
            .then_some(())
    });
    await_value("catalog application exited", || fs::remove_file(&app).ok());
    assert!(backend
        .launch(&AppTarget::WindowsExe("bad.cmd".into()))
        .is_err());
}

#[test]
#[ignore = "run as a service-account process in Windows Session 0"]
fn session_zero_rejects_native_access() {
    assert_eq!(session(), 0, "run this test from a noninteractive service");
    let mut backend = WinBackend::default();
    assert!(matches!(
        backend.list(),
        Err(BackendError::PermissionDenied)
    ));
    assert!(matches!(
        backend.capture(1),
        Err(BackendError::PermissionDenied)
    ));
    assert!(matches!(
        backend.control(1, &Operation::Focus),
        Err(BackendError::PermissionDenied)
    ));
}

#[test]
fn launch_probe() {
    let exe = std::env::current_exe().unwrap();
    if exe.file_name().and_then(|n| n.to_str()) == Some("launch-proof.exe") {
        fs::write(exe.with_extension("ran"), b"ok").unwrap();
    }
}
