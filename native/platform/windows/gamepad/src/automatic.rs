// The installer and desktop app can start the same helper concurrently.
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, Write};
use std::path::Path;
use std::time::{Duration, SystemTime};

const RETRY_AFTER: Duration = Duration::from_secs(24 * 60 * 60);

pub(crate) struct Attempt(File);

impl Attempt {
    pub(crate) fn begin(path: &Path) -> io::Result<Option<Self>> {
        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(path)?;
        match file.try_lock() {
            Ok(()) => (),
            Err(std::fs::TryLockError::WouldBlock) => return Ok(None),
            Err(std::fs::TryLockError::Error(e)) => return Err(e),
        }
        let mut state = String::new();
        (&mut file).take(32).read_to_string(&mut state)?;
        let modified = file.metadata()?.modified()?;
        if !should_attempt(&state, modified, SystemTime::now()) {
            return Ok(None);
        }
        let mut attempt = Self(file);
        attempt.record("attempting")?;
        Ok(Some(attempt))
    }

    pub(crate) fn record(&mut self, state: &str) -> io::Result<()> {
        self.0.rewind()?;
        self.0.set_len(0)?;
        self.0.write_all(state.as_bytes())?;
        self.0.sync_all()
    }
}

fn should_attempt(state: &str, modified: SystemTime, now: SystemTime) -> bool {
    match state {
        "" => true,
        "cancelled" | "restart" => false,
        _ => now
            .duration_since(modified)
            .map_or(true, |age| age >= RETRY_AFTER),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn automatic_attempts_are_serialized_and_shared_after_cancel() {
        let path =
            std::env::temp_dir().join(format!("kite-gamepad-auto-test-{}", std::process::id()));
        let mut installer = Attempt::begin(&path).unwrap().unwrap();
        assert!(Attempt::begin(&path).unwrap().is_none());
        installer.record("cancelled").unwrap();
        drop(installer);
        assert!(Attempt::begin(&path).unwrap().is_none());
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn transient_failure_can_retry_on_a_later_launch() {
        let now = SystemTime::now();
        assert!(!should_attempt("failed", now, now));
        assert!(should_attempt("failed", now, now + RETRY_AFTER));
        assert!(!should_attempt("restart", now, now + RETRY_AFTER));
    }
}
