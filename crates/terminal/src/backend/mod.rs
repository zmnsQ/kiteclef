use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

#[cfg(unix)]
#[path = "unix.rs"]
mod platform;
#[cfg(windows)]
#[path = "windows.rs"]
mod platform;

pub(crate) trait Control: Send + Sync {
    fn resize(&self, cols: u16, rows: u16) -> io::Result<()>;
    fn shutdown(&self, force: bool) -> io::Result<()>;
}

pub(crate) trait ChildProcess: Send {
    fn try_wait(&mut self) -> io::Result<Option<i32>>;
}

pub(crate) struct Spawned {
    pub reader: Box<dyn Read + Send>,
    pub writer: Box<dyn Write + Send>,
    pub control: Box<dyn Control>,
    pub child: Box<dyn ChildProcess>,
}

pub(crate) fn default_shell() -> io::Result<PathBuf> {
    platform::default_shell()
}

pub(crate) fn spawn(shell: &Path, cwd: &Path, cols: u16, rows: u16) -> io::Result<Spawned> {
    platform::spawn(shell, cwd, cols, rows)
}
