use super::{ChildProcess, Control, Spawned};
use std::ffi::{CStr, OsStr};
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::{Arc, Mutex};

pub(super) fn default_shell() -> io::Result<PathBuf> {
    std::env::var_os("SHELL")
        .into_iter()
        .map(PathBuf::from)
        .chain(["/bin/zsh", "/bin/bash", "/bin/sh"].map(PathBuf::from))
        .find(|path| {
            path.is_absolute()
                && path
                    .metadata()
                    .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        })
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no executable default shell"))
}

fn checked(result: libc::c_int) -> io::Result<()> {
    if result == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

fn set_size(fd: RawFd, cols: u16, rows: u16) -> io::Result<()> {
    let size = libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    // The kernel copies the fixed-size winsize before returning.
    checked(unsafe { libc::ioctl(fd, libc::TIOCSWINSZ, &size) })
}

fn open_pty(cols: u16, rows: u16) -> io::Result<(File, File)> {
    // Open both endpoints with O_CLOEXEC atomically. openpty followed by
    // fcntl leaves an inheritance window when other threads spawn a process.
    let mut options = OpenOptions::new();
    options.read(true).write(true).custom_flags(libc::O_NOCTTY);
    let master = options.open("/dev/ptmx")?;
    let fd = master.as_raw_fd();
    checked(unsafe { libc::grantpt(fd) })?;
    checked(unsafe { libc::unlockpt(fd) })?;
    let mut name = [0u8; 128];
    #[cfg(target_os = "macos")]
    {
        // Darwin <sys/ttycom.h>: _IOC(IOC_OUT, 't', 83, 128). Unlike ptsname
        // this writes into a caller-owned buffer and can run concurrently.
        const TIOCPTYGNAME: libc::c_ulong = 0x4080_7453;
        checked(unsafe { libc::ioctl(fd, TIOCPTYGNAME, name.as_mut_ptr()) })?;
    }
    #[cfg(target_os = "linux")]
    {
        let result = unsafe { libc::ptsname_r(fd, name.as_mut_ptr().cast(), name.len()) };
        if result != 0 {
            return Err(io::Error::from_raw_os_error(result));
        }
    }
    let path = CStr::from_bytes_until_nul(&name).map_err(io::Error::other)?;
    let slave = options.open(OsStr::from_bytes(path.to_bytes()))?;
    set_size(slave.as_raw_fd(), cols, rows)?;
    Ok((master, slave))
}

// poll an explicit end-of-session notifier as well as the PTY. A program
// that called setsid can keep a slave descriptor open after the shell exits.
struct Endpoint {
    file: File,
    stopped: Arc<UnixStream>,
    drain_remaining: usize,
}

impl Endpoint {
    fn ready(&self, events: libc::c_short) -> io::Result<bool> {
        let mut fds = [
            libc::pollfd {
                fd: self.file.as_raw_fd(),
                events,
                revents: 0,
            },
            libc::pollfd {
                fd: self.stopped.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        loop {
            match checked(unsafe { libc::poll(fds.as_mut_ptr(), 2, -1) }) {
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(err) => return Err(err),
                Ok(()) => return Ok(fds[1].revents != 0),
            }
        }
    }
}

impl Read for Endpoint {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        loop {
            let stopping = self.ready(libc::POLLIN)?;
            let size = if stopping {
                buf.len().min(self.drain_remaining)
            } else {
                buf.len()
            };
            match self.file.read(&mut buf[..size]) {
                Err(err) if err.kind() == io::ErrorKind::WouldBlock => {
                    if stopping {
                        return Ok(0);
                    }
                }
                // Linux PTYs report EIO when their last slave descriptor closes.
                Err(err) if err.raw_os_error() == Some(libc::EIO) => return Ok(0),
                Ok(n) => {
                    if stopping {
                        self.drain_remaining -= n;
                    }
                    return Ok(n);
                }
                other => return other,
            }
        }
    }
}

impl Write for Endpoint {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        loop {
            if self.ready(libc::POLLOUT)? {
                return Err(io::Error::new(
                    io::ErrorKind::BrokenPipe,
                    "terminal has exited",
                ));
            }
            match self.file.write(buf) {
                Err(err) if err.kind() == io::ErrorKind::WouldBlock => continue,
                result => return result,
            }
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub(super) fn spawn(shell: &Path, cwd: &Path, cols: u16, rows: u16) -> io::Result<Spawned> {
    let (master, slave) = open_pty(cols, rows)?;
    let fd = master.as_raw_fd();
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    checked(flags)?;
    checked(unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) })?;
    let (notifier, stopped) = UnixStream::pair()?;
    let stopped = Arc::new(stopped);
    let endpoint = || -> io::Result<Endpoint> {
        Ok(Endpoint {
            file: master.try_clone()?,
            stopped: Arc::clone(&stopped),
            // More than the kernel's PTY backlog, but finite even if a
            // detached process continues flooding the old slave.
            drain_remaining: 1024 * 1024,
        })
    };
    let reader = endpoint()?;
    let writer = endpoint()?;
    let mut command = Command::new(shell);
    command
        .current_dir(cwd)
        .env("TERM", "xterm-256color")
        .env("SHELL", shell)
        .stdin(slave.try_clone()?)
        .stdout(slave.try_clone()?)
        .stderr(slave);
    // pre_exec runs after std has dup2'd the slave onto stdin/stdout/stderr.
    // Only async-signal-safe system operations belong between fork and exec.
    unsafe {
        command.pre_exec(|| {
            checked(libc::setsid())?;
            checked(libc::ioctl(libc::STDIN_FILENO, libc::TIOCSCTTY as _, 0))?;
            let mut mask = std::mem::zeroed();
            checked(libc::sigemptyset(&mut mask))?;
            checked(libc::sigprocmask(
                libc::SIG_SETMASK,
                &mask,
                std::ptr::null_mut(),
            ))?;
            for signal in [
                libc::SIGHUP,
                libc::SIGINT,
                libc::SIGQUIT,
                libc::SIGTERM,
                libc::SIGPIPE,
                libc::SIGCHLD,
                libc::SIGTSTP,
                libc::SIGTTOU,
                libc::SIGTTIN,
            ] {
                if libc::signal(signal, libc::SIG_DFL) == libc::SIG_ERR {
                    return Err(io::Error::last_os_error());
                }
            }
            Ok(())
        });
    }
    let leader = Arc::new(Mutex::new(Leader {
        child: command.spawn()?,
        notifier,
        exit: None,
    }));
    Ok(Spawned {
        reader: Box::new(reader),
        writer: Box::new(writer),
        control: Box::new(Pty {
            master,
            leader: leader.clone(),
        }),
        child: Box::new(Waiter(leader)),
    })
}

#[cfg(target_os = "macos")]
fn process_ids() -> io::Result<Vec<libc::pid_t>> {
    // proc_listallpids returns a count of pids, rather than a byte count.
    let estimate = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
    checked(estimate)?;
    let mut ids = vec![0i32; (estimate as usize).saturating_add(64)];
    loop {
        let bytes = std::mem::size_of_val(ids.as_slice())
            .try_into()
            .map_err(io::Error::other)?;
        let count = unsafe { libc::proc_listallpids(ids.as_mut_ptr().cast(), bytes) };
        checked(count)?;
        if (count as usize) < ids.len() {
            ids.truncate(count as usize);
            return Ok(ids);
        }
        ids.resize(ids.len() * 2, 0);
    }
}

#[cfg(target_os = "linux")]
fn process_ids() -> io::Result<Vec<libc::pid_t>> {
    Ok(std::fs::read_dir("/proc")?
        .filter_map(|entry| entry.ok()?.file_name().to_str()?.parse().ok())
        .collect())
}

fn signal_pid(pid: libc::pid_t, signal: libc::c_int) -> io::Result<()> {
    match checked(unsafe { libc::kill(pid, signal) }) {
        Err(e) if e.raw_os_error() == Some(libc::ESRCH) => Ok(()),
        other => other,
    }
}

struct Leader {
    child: Child,
    notifier: UnixStream,
    exit: Option<i32>,
}

impl Leader {
    fn has_exited(&self) -> io::Result<bool> {
        // Inspect without reaping, so the session ID cannot be reused between
        // shell exit and cleaning up remaining jobs (e.g. a disowned pipeline).
        let mut info = unsafe { std::mem::zeroed() };
        loop {
            match checked(unsafe {
                libc::waitid(
                    libc::P_PID,
                    self.child.id(),
                    &mut info,
                    libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
                )
            }) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                result => result?,
            }
            break;
        }
        Ok(unsafe { info.si_pid() } != 0)
    }

    fn signal_jobs(&self, signal: libc::c_int) -> io::Result<()> {
        if self.exit.is_some() {
            return Ok(());
        }
        // Hosts that ignore SIGCHLD or run a separate wildcard reaper can
        // lose ownership. Do not send a stale PID/SID a signal in that case.
        self.has_exited()?;
        // The unreaped session leader pins this SID. An interactive shell's
        // background and foreground jobs may each have their own process group.
        let sid = self.child.id() as libc::pid_t;
        let jobs = process_ids().and_then(|ids| {
            let mut result = Ok(());
            for pid in ids {
                if pid > 1 && pid != sid && unsafe { libc::getsid(pid) } == sid {
                    if let Err(err) = signal_pid(pid, signal) {
                        result = Err(err);
                    }
                }
            }
            result
        });
        // Even if process enumeration failed, the shell should still stop.
        signal_pid(sid, signal)?;
        jobs
    }

    fn try_wait(&mut self) -> io::Result<Option<i32>> {
        if self.exit.is_some() {
            return Ok(self.exit);
        }
        if !self.has_exited()? {
            return Ok(None);
        }
        let _ = self.notifier.shutdown(Shutdown::Write);
        let cleanup = self.signal_jobs(libc::SIGKILL);
        let status = self.child.wait()?;
        let code = status
            .code()
            .unwrap_or_else(|| 128 + status.signal().unwrap_or(0));
        self.exit = Some(code);
        cleanup?;
        Ok(self.exit)
    }
}

struct Pty {
    master: File,
    leader: Arc<Mutex<Leader>>,
}
impl Control for Pty {
    fn resize(&self, cols: u16, rows: u16) -> io::Result<()> {
        set_size(self.master.as_raw_fd(), cols, rows)
    }

    fn shutdown(&self, force: bool) -> io::Result<()> {
        let leader = self.leader.lock().unwrap_or_else(|e| e.into_inner());
        if force {
            let _ = leader.notifier.shutdown(Shutdown::Write);
        }
        leader.signal_jobs(if force { libc::SIGKILL } else { libc::SIGHUP })
    }
}

struct Waiter(Arc<Mutex<Leader>>);
impl ChildProcess for Waiter {
    fn try_wait(&mut self) -> io::Result<Option<i32>> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).try_wait()
    }
}

impl Drop for Waiter {
    fn drop(&mut self) {
        let mut leader = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if leader.exit.is_none() {
            let _ = leader.notifier.shutdown(Shutdown::Write);
            let _ = leader.signal_jobs(libc::SIGKILL);
            if let Ok(status) = leader.child.wait() {
                leader.exit = Some(
                    status
                        .code()
                        .unwrap_or_else(|| 128 + status.signal().unwrap_or(0)),
                );
            }
        }
    }
}
