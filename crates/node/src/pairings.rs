//! Only an authenticated peer session can enroll a pin. The index and its
//! inter-process lock are local to one server, account and device identity.
use anyhow::{bail, ensure, Context, Result};
use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    io::ErrorKind,
    path::{Path, PathBuf},
    sync::Mutex,
};
use uuid::Uuid;

type Pins = BTreeMap<Uuid, String>;

pub(super) enum Pairings {
    Disk(PathBuf),
    Volatile(Mutex<Pins>),
}

impl Pairings {
    pub(super) fn new(
        dir: Option<&Path>,
        server: &str,
        account: Uuid,
        local_id: Uuid,
        public_key: &str,
    ) -> Self {
        match dir {
            Some(dir) => {
                let scope = rd_identity::sha256_hex(
                    format!("{server}\n{account}\n{local_id}\n{public_key}\npairings").as_bytes(),
                );
                Self::Disk(dir.join(format!("{scope}.pairings")))
            }
            None => Self::Volatile(Mutex::default()),
        }
    }

    // Lock a stable sibling of the index. Locking the index itself loses
    // exclusion when atomic publication replaces it with a new file.
    fn access<T>(&self, f: impl FnOnce(&mut Pins) -> Result<(T, bool)>) -> Result<T> {
        let dir = match self {
            Self::Disk(dir) => dir,
            Self::Volatile(records) => {
                let mut pins = records
                    .lock()
                    .map_err(|_| anyhow::anyhow!("pairing store unavailable"))?;
                return f(&mut pins).map(|(result, _)| result);
            }
        };
        fs::create_dir_all(dir)?;
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(dir.join("index.lock"))?;
        fs2::FileExt::lock_exclusive(&lock)?;
        let path = dir.join("pins.json");
        let mut records: Pins = match fs::File::open(&path) {
            Ok(f) => serde_json::from_reader(f).context("invalid saved pairings")?,
            Err(e) if e.kind() == ErrorKind::NotFound => Pins::new(),
            Err(e) => return Err(e.into()),
        };
        let (result, changed) = f(&mut records)?;
        if changed {
            let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
            serde_json::to_writer(&mut tmp, &records)?;
            tmp.as_file().sync_all()?;
            tmp.persist(path)?;
        }
        Ok(result)
    }

    pub(super) fn list(&self) -> Result<Pins> {
        self.access(|pins| Ok((pins.clone(), false)))
    }

    fn check_record(pins: &Pins, id: Uuid, key: &str) -> Result<()> {
        ensure!(
            pins.get(&id).is_none_or(|old| old == key),
            "IDENTITY_MISMATCH: peer key differs from the verified pairing"
        );
        Ok(())
    }

    pub(super) fn check(&self, id: Uuid, key: &str) -> Result<()> {
        self.access(|pins| {
            Self::check_record(pins, id, key)?;
            Ok(((), false))
        })
    }

    pub(super) fn remember_verified(&self, id: Uuid, key: &str) -> Result<()> {
        rd_identity::verifying_key_from_b64(key)?;
        self.access(|pins| {
            Self::check_record(pins, id, key)?;
            let changed = !pins.contains_key(&id);
            if changed {
                pins.insert(id, key.to_owned());
            }
            Ok(((), changed))
        })
    }

    pub(super) fn forget(&self, id: Uuid, expected_key: &str) -> Result<()> {
        self.access(|pins| {
            match pins.get(&id) {
                None => bail!("NOT_FOUND: no saved pairing"),
                Some(current) if current != expected_key => {
                    bail!("CONFLICT: saved pairing changed")
                }
                _ => {}
            }
            pins.remove(&id);
            Ok(((), true))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key() -> String {
        rd_identity::DeviceKeypair::generate().public_key_b64()
    }

    #[test]
    fn verified_pairing_survives_restart_and_requires_explicit_compare_and_forget() {
        let dir = tempfile::tempdir().unwrap();
        let (account, local, remote) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        let (local_key, original, replacement) = (key(), key(), key());
        let store = |server: &str, a: Uuid, l: Uuid, k: &str| {
            Pairings::new(Some(dir.path()), server, a, l, k)
        };
        let db = store("server", account, local, &local_key);
        db.check(remote, &original).unwrap();
        assert!(db.list().unwrap().is_empty());
        db.remember_verified(remote, &original).unwrap();
        let reload = store("server", account, local, &local_key);
        assert_eq!(reload.list().unwrap().get(&remote), Some(&original));
        reload.remember_verified(remote, &original).unwrap();
        assert!(reload.check(remote, &replacement).is_err());
        assert!(reload.remember_verified(remote, &replacement).is_err());
        assert!(reload.forget(remote, &replacement).is_err());
        for other in [
            store("server2", account, local, &local_key),
            store("server", Uuid::new_v4(), local, &local_key),
            store("server", account, Uuid::new_v4(), &local_key),
            store("server", account, local, &key()),
        ] {
            assert!(other.list().unwrap().is_empty());
        }
        reload.forget(remote, &original).unwrap();
        assert!(db.list().unwrap().is_empty());
        reload.remember_verified(remote, &replacement).unwrap();
        assert!(db.check(remote, &original).is_err());
    }

    #[test]
    fn concurrent_initial_enrollment_keeps_one_winner() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path();
        let remote = Uuid::new_v4();
        let barrier = std::sync::Barrier::new(2);
        let (a, b) = (key(), key());
        let run = |key: &String| {
            barrier.wait();
            Pairings::Disk(path.to_path_buf())
                .remember_verified(remote, key)
                .is_ok()
        };
        let winners = std::thread::scope(|s| {
            let one = s.spawn(|| run(&a));
            let two = s.spawn(|| run(&b));
            [one.join().unwrap(), two.join().unwrap()]
        });
        assert!(winners[0] ^ winners[1]);
        let stored = Pairings::Disk(path.to_path_buf()).list().unwrap();
        assert_eq!(stored.get(&remote), Some(if winners[0] { &a } else { &b }));
    }
}
