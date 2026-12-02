use rd_fs_browser::{Kind, Request, Response, Sandbox};
use serde_json::{json, Value};
use std::{fs, io::Read};
use tempfile::tempdir;

fn rpc(sandbox: &Sandbox, request: Value) -> Response {
    sandbox
        .handle(serde_json::from_value::<Request>(request).unwrap())
        .unwrap()
}

#[test]
fn json_commands_list_metadata_and_only_recursively_delete_on_request() {
    let tmp = tempdir().unwrap();
    let sandbox = Sandbox::open(tmp.path()).unwrap();
    rpc(
        &sandbox,
        json!({"method":"fs.mkdir","params":{"path":"資料"}}),
    );
    fs::write(tmp.path().join("資料/one"), b"abc").unwrap();
    rpc(
        &sandbox,
        json!({"method":"fs.rename","params":{"from":"資料/one","to":"資料/two"}}),
    );
    let Response::Entries(entries) = rpc(
        &sandbox,
        json!({"method":"fs.list","params":{"path":"資料"}}),
    ) else {
        panic!()
    };
    assert_eq!(entries.len(), 1);
    let file = &entries[0];
    assert_eq!(file.path, "資料/two");
    assert_eq!(file.kind, Kind::File);
    assert_eq!(file.size, 3);
    assert!(file.modified_ms.unwrap() > 0);
    #[cfg(unix)]
    assert!(file.mode.is_some());
    assert_eq!(sandbox.list("").unwrap()[0].kind, Kind::Directory);
    let delete =
        |recursive| json!({"method":"fs.delete","params":{"path":"資料","recursive":recursive}});
    assert!(sandbox
        .handle(serde_json::from_value(delete(false)).unwrap())
        .is_err());
    rpc(&sandbox, delete(true));
    assert!(sandbox.list("").unwrap().is_empty());
}

#[test]
fn planner_includes_empty_dirs_coalesces_selections_and_reopens_file() {
    let tmp = tempdir().unwrap();
    for path in ["demo/empty", "demo/docs", "demo-z"] {
        fs::create_dir_all(tmp.path().join(path)).unwrap();
    }
    fs::write(tmp.path().join("demo/docs/note"), b"hello").unwrap();
    fs::write(tmp.path().join("demo-z/note"), b"!").unwrap();
    let sandbox = Sandbox::open(tmp.path()).unwrap();
    let Response::Plan(plan) = rpc(
        &sandbox,
        json!({"method":"fs.plan","params":{"paths":["demo-z/note","demo/docs","demo","demo/docs/note","demo"]}}),
    ) else {
        panic!()
    };
    assert_eq!(
        plan.entries
            .iter()
            .map(|e| e.path.as_str())
            .collect::<Vec<_>>(),
        [
            "demo",
            "demo/docs",
            "demo/docs/note",
            "demo/empty",
            "demo-z/note"
        ]
    );
    assert_eq!(plan.total_bytes, 6);
    assert!(plan.skipped.is_empty());
    let mut text = String::new();
    sandbox
        .open_file("demo/docs/note")
        .unwrap()
        .read_to_string(&mut text)
        .unwrap();
    assert_eq!(text, "hello");
    assert!(sandbox.open_file("demo/empty").is_err());
}

#[test]
fn rejects_escape_reserved_devices_empty_components_and_root_mutations() {
    let tmp = tempdir().unwrap();
    let sandbox = Sandbox::open(tmp.path()).unwrap();
    for path in [
        "../x",
        "/x",
        "C:/x",
        "dir/../x",
        "dir//x",
        "./x",
        "dir/",
        "a\\b",
        "a\0b",
        "COM1.txt",
        "LPT²",
        "nul .txt",
        "dir:stream",
        ".",
        "..",
    ] {
        assert!(sandbox.list(path).is_err(), "{path}");
        assert!(sandbox.mkdir(path).is_err(), "{path}");
        assert!(sandbox.plan(&[path.into()]).is_err(), "{path}");
    }
    assert!(sandbox.mkdir("").is_err());
    assert!(sandbox.rename("", "x").is_err());
    assert!(sandbox.delete("", true).is_err());
    assert!(sandbox.plan(&["x".repeat(4097)]).is_err());
}

#[cfg(unix)]
#[test]
fn symlink_and_swapped_components_never_supply_external_content() {
    use std::os::unix::fs::symlink;
    let tmp = tempdir().unwrap();
    let outside = tempdir().unwrap();
    fs::write(outside.path().join("secret"), b"protected").unwrap();
    fs::create_dir(tmp.path().join("inside")).unwrap();
    fs::write(tmp.path().join("inside/file"), b"ok").unwrap();
    symlink(outside.path(), tmp.path().join("inside/out")).unwrap();
    let sandbox = Sandbox::open(tmp.path()).unwrap();
    let plan = sandbox.plan(&["inside".into()]).unwrap();
    assert_eq!(plan.skipped[0].path, "inside/out");
    assert!(sandbox.open_file("inside/out/secret").is_err());
    assert!(sandbox.list("inside/out").is_err());
    assert!(sandbox.mkdir("inside/out/new").is_err());
    assert!(sandbox.delete("inside/out/secret", false).is_err());
    assert!(sandbox.rename("inside/out/secret", "inside/copy").is_err());
    assert!(sandbox.rename("inside/file", "inside/out/copy").is_err());
    fs::remove_file(tmp.path().join("inside/file")).unwrap();
    symlink(
        outside.path().join("secret"),
        tmp.path().join("inside/file"),
    )
    .unwrap();
    assert!(sandbox.open_file("inside/file").is_err());
    sandbox.delete("inside", true).unwrap();
    assert_eq!(
        fs::read(outside.path().join("secret")).unwrap(),
        b"protected"
    );
}

#[cfg(unix)]
#[test]
fn resists_racing_directory_and_link_replacements() {
    use std::os::unix::fs::symlink;
    use std::sync::atomic::{AtomicBool, Ordering};
    let tmp = tempdir().unwrap();
    let outside = tempdir().unwrap();
    let path = tmp.path().join("changing");
    let parked = tmp.path().join("parked");
    fs::create_dir(&path).unwrap();
    fs::write(path.join("marker"), b"inside").unwrap();
    fs::write(outside.path().join("marker"), b"outside").unwrap();
    let sandbox = Sandbox::open(tmp.path()).unwrap();
    let done = AtomicBool::new(false);
    std::thread::scope(|s| {
        s.spawn(|| {
            while !done.load(Ordering::Relaxed) {
                fs::rename(&path, &parked).unwrap();
                symlink(outside.path(), &path).unwrap();
                fs::remove_file(&path).unwrap();
                fs::rename(&parked, &path).unwrap();
            }
        });
        let mut escaped = false;
        for _ in 0..1000 {
            if let Ok(mut file) = sandbox.open_file("changing/marker") {
                let mut bytes = Vec::new();
                file.read_to_end(&mut bytes).unwrap();
                escaped |= bytes != b"inside";
            }
        }
        done.store(true, Ordering::Relaxed);
        assert!(!escaped);
    });
}

#[test]
fn rename_preserves_an_existing_destination_atomically() {
    let tmp = tempdir().unwrap();
    fs::write(tmp.path().join("one"), b"original").unwrap();
    fs::write(tmp.path().join("two"), b"destination").unwrap();
    let sandbox = Sandbox::open(tmp.path()).unwrap();
    assert_eq!(
        sandbox.rename("one", "two").unwrap_err().kind(),
        std::io::ErrorKind::AlreadyExists
    );
    assert_eq!(fs::read(tmp.path().join("one")).unwrap(), b"original");
    assert_eq!(fs::read(tmp.path().join("two")).unwrap(), b"destination");
    sandbox.mkdir("a").unwrap();
    sandbox.mkdir("b").unwrap();
    assert!(sandbox.rename("a", "b").is_err());
    sandbox.rename("a", "b/new").unwrap();
    assert_eq!(sandbox.list("b").unwrap()[0].kind, Kind::Directory);
}

#[cfg(unix)]
#[test]
fn nonportable_names_are_listed_without_hiding_transferable_siblings() {
    let tmp = tempdir().unwrap();
    let dir = tmp.path().join("folder");
    fs::create_dir(&dir).unwrap();
    for name in ["ok", "CON.txt", "x:y"] {
        fs::write(dir.join(name), b"data").unwrap();
    }
    let sandbox = Sandbox::open(tmp.path()).unwrap();
    assert_eq!(sandbox.list("folder").unwrap().len(), 3);
    let plan = sandbox.plan(&["folder".into()]).unwrap();
    assert_eq!(plan.total_bytes, 4);
    assert_eq!(plan.skipped.len(), 2);
    for item in plan.skipped {
        assert_eq!(item.kind, Kind::UnsupportedName);
        assert!(sandbox.open_file(&item.path).is_err());
    }
}
