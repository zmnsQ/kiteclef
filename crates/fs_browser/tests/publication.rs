use rd_fs_browser::Sandbox;
use std::{
    fs,
    io::{self, Write},
};
use tempfile::tempdir;

#[test]
fn atomic_publication_preserves_existing_destinations_and_removes_failed_temporaries() {
    let temp = tempdir().unwrap();
    let root = Sandbox::open(temp.path()).unwrap();
    root.ensure_directory("dest").unwrap();
    root.ensure_directory("dest").unwrap();
    let publish =
        |data: &[u8]| root.publish_new("dest/item", 1, |out| out.write_all(data), || Ok(()));
    publish(b"initial").unwrap();
    assert!(publish(b"replacement").is_err());
    assert_eq!(fs::read(temp.path().join("dest/item")).unwrap(), b"initial");
    root.publish_new(
        "dest/cancelled",
        2,
        |out| {
            out.write_all(b"partial")?;
            Err(io::Error::other("cancelled"))
        },
        || Ok(()),
    )
    .unwrap_err();
    root.publish_new(
        "dest/withdrawn",
        12,
        |out| out.write_all(b"verified"),
        || Err(io::Error::other("permission withdrawn")),
    )
    .unwrap_err();
    assert_eq!(fs::read_dir(temp.path().join("dest")).unwrap().count(), 1);
    assert!(root
        .publish_new("../outside", 3, |_| Ok(()), || Ok(()))
        .is_err());
    assert!(root
        .publish_new(".rd-publish-abcd", 4, |_| Ok(()), || Ok(()))
        .is_err());
}

#[cfg(unix)]
#[test]
fn publication_rechecks_directory_handles_and_never_follows_a_symlink() {
    let shared = tempdir().unwrap();
    let outside = tempdir().unwrap();
    let root = Sandbox::open(shared.path()).unwrap();
    std::os::unix::fs::symlink(outside.path(), shared.path().join("mount")).unwrap();
    assert!(root
        .publish_new("mount/file", 1, |f| f.write_all(b"no"), || Ok(()))
        .is_err());
    assert!(!outside.path().join("file").exists());
    std::os::unix::fs::symlink(outside.path().join("file"), shared.path().join("final")).unwrap();
    assert!(root
        .publish_new("final", 2, |f| f.write_all(b"no"), || Ok(()))
        .is_err());
    assert!(!outside.path().join("file").exists());
    root.ensure_directory("new").unwrap();
    root.publish_new(
        "new/file",
        3,
        |out| {
            fs::rename(shared.path().join("new"), shared.path().join("old"))?;
            std::os::unix::fs::symlink(outside.path(), shared.path().join("new"))?;
            out.write_all(b"checked-handle")
        },
        || Ok(()),
    )
    .unwrap();
    assert_eq!(
        fs::read(shared.path().join("old/file")).unwrap(),
        b"checked-handle"
    );
    assert!(!outside.path().join("file").exists());
}
