use super::{ChildProcess, Control, Spawned};
use std::env;
use std::ffi::c_void;
use std::fs::File;
use std::io::{self, Read};
use std::mem::size_of;
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::{Path, PathBuf};
use std::ptr::{from_ref, null, null_mut};
use std::sync::{mpsc, Mutex};
use std::thread;
use windows_sys::Win32::Foundation::{
    ERROR_INSUFFICIENT_BUFFER, HANDLE, WAIT_FAILED, WAIT_OBJECT_0, WAIT_TIMEOUT,
};
use windows_sys::Win32::System::Console::{
    ClosePseudoConsole, CreatePseudoConsole, ResizePseudoConsole, COORD, HPCON,
};
use windows_sys::Win32::System::JobObjects::{
    CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject,
    TerminateJobObject, JOBOBJECT_BASIC_LIMIT_INFORMATION, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows_sys::Win32::System::Pipes::CreatePipe;
use windows_sys::Win32::System::Threading::{
    CreateProcessW, DeleteProcThreadAttributeList, GetExitCodeProcess,
    InitializeProcThreadAttributeList, UpdateProcThreadAttribute, WaitForSingleObject,
    EXTENDED_STARTUPINFO_PRESENT, LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_INFORMATION,
    PROC_THREAD_ATTRIBUTE_JOB_LIST, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, STARTF_USESTDHANDLES,
    STARTUPINFOEXW, STARTUPINFOW,
};

pub(super) fn default_shell() -> io::Result<PathBuf> {
    let path = env::var_os("PATH").unwrap_or_default();
    let directories: Vec<_> = env::split_paths(&path)
        .filter(|dir| dir.is_absolute())
        .collect();
    let program_files = env::var_os("ProgramFiles").map(PathBuf::from);
    let system32 = env::var_os("SystemRoot").map(|root| PathBuf::from(root).join("System32"));
    let shells = [
        ("pwsh.exe", program_files.map(|p| p.join(r"PowerShell\7"))),
        (
            "powershell.exe",
            system32.as_ref().map(|p| p.join(r"WindowsPowerShell\v1.0")),
        ),
        ("cmd.exe", system32),
    ];
    for (name, default_dir) in shells {
        if let Some(shell) = default_dir
            .iter()
            .chain(&directories)
            .map(|dir| dir.join(name))
            .find(|path| path.is_absolute() && path.is_file())
        {
            return Ok(shell);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        "Windows shell executable not found",
    ))
}

fn check_bool(success: i32) -> io::Result<()> {
    if success == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

fn check_hresult(result: i32) -> io::Result<()> {
    if result >= 0 {
        Ok(())
    } else if (result as u32 >> 16) == 0x8007 {
        Err(io::Error::from_raw_os_error(result & 0xffff))
    } else {
        Err(io::Error::other(format!("ConPTY HRESULT 0x{result:08x}")))
    }
}

fn size(cols: u16, rows: u16) -> io::Result<COORD> {
    if cols == 0 || rows == 0 || cols > i16::MAX as u16 || rows > i16::MAX as u16 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid ConPTY dimensions",
        ));
    }
    Ok(COORD {
        X: cols as i16,
        Y: rows as i16,
    })
}

fn pipe() -> io::Result<(File, File)> {
    let mut read = null_mut();
    let mut write = null_mut();
    // CreatePipe supplies two distinct, non-inheritable synchronous handles.
    unsafe {
        check_bool(CreatePipe(&mut read, &mut write, null(), 0))?;
        Ok((File::from_raw_handle(read), File::from_raw_handle(write)))
    }
}

struct Output(File);

impl Read for Output {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        match self.0.read(bytes) {
            Err(err) if err.kind() == io::ErrorKind::BrokenPipe => Ok(0),
            result => result,
        }
    }
}

struct Console(HPCON);

impl Drop for Console {
    fn drop(&mut self) {
        // HPCON belongs to ConPTY and cannot be released using CloseHandle.
        unsafe { ClosePseudoConsole(self.0) };
    }
}

struct WindowsControl {
    // The worker owns the HPCON. Holding this lock and observing Some guarantees
    // it is still live for ResizePseudoConsole. Removing the sender starts close.
    active: Mutex<Option<(HPCON, mpsc::Sender<()>)>>,
    job: OwnedHandle,
}

impl Control for WindowsControl {
    fn resize(&self, cols: u16, rows: u16) -> io::Result<()> {
        let size = size(cols, rows)?;
        let active = self.active.lock().unwrap();
        let (console, _) = active
            .as_ref()
            .ok_or_else(|| io::Error::new(io::ErrorKind::BrokenPipe, "ConPTY has closed"))?;
        check_hresult(unsafe { ResizePseudoConsole(*console, size) })
    }

    fn shutdown(&self, force: bool) -> io::Result<()> {
        self.active.lock().unwrap().take();
        if force {
            check_bool(unsafe { TerminateJobObject(self.job.as_raw_handle(), 1) })?;
        }
        Ok(())
    }
}

fn job() -> io::Result<OwnedHandle> {
    let handle = unsafe { CreateJobObjectW(null(), null()) };
    if handle.is_null() {
        return Err(io::Error::last_os_error());
    }
    let job = unsafe { OwnedHandle::from_raw_handle(handle) };
    let limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
        BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION {
            LimitFlags: JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            ..Default::default()
        },
        ..Default::default()
    };
    check_bool(unsafe {
        SetInformationJobObject(
            handle,
            JobObjectExtendedLimitInformation,
            from_ref(&limits).cast(),
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        )
    })?;
    Ok(job)
}

struct Process(OwnedHandle);

impl ChildProcess for Process {
    fn try_wait(&mut self) -> io::Result<Option<i32>> {
        let process = self.0.as_raw_handle();
        match unsafe { WaitForSingleObject(process, 0) } {
            WAIT_TIMEOUT => Ok(None),
            WAIT_OBJECT_0 => {
                let mut code = 0;
                check_bool(unsafe { GetExitCodeProcess(process, &mut code) })?;
                Ok(Some(code as i32))
            }
            WAIT_FAILED => Err(io::Error::last_os_error()),
            result => Err(io::Error::other(format!(
                "unexpected process wait result {result}"
            ))),
        }
    }
}

// Win32 owns the contents while the aligned backing allocation stays in place.
struct Attributes(Vec<u128>);

impl Attributes {
    fn new(count: u32) -> io::Result<Self> {
        let mut bytes = 0;
        unsafe { InitializeProcThreadAttributeList(null_mut(), count, 0, &mut bytes) };
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(ERROR_INSUFFICIENT_BUFFER as i32) || bytes == 0 {
            return Err(error);
        }
        let mut storage = vec![0u128; bytes.div_ceil(size_of::<u128>())];
        check_bool(unsafe {
            InitializeProcThreadAttributeList(storage.as_mut_ptr().cast(), count, 0, &mut bytes)
        })?;
        Ok(Self(storage))
    }

    fn as_mut_ptr(&mut self) -> LPPROC_THREAD_ATTRIBUTE_LIST {
        self.0.as_mut_ptr().cast()
    }
}

impl Drop for Attributes {
    fn drop(&mut self) {
        unsafe { DeleteProcThreadAttributeList(self.as_mut_ptr()) };
    }
}

fn wide(path: &Path) -> io::Result<Vec<u16>> {
    let mut path: Vec<_> = path.as_os_str().encode_wide().collect();
    if path.contains(&0) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "NUL in Windows path",
        ));
    }
    path.push(0);
    Ok(path)
}

fn spawn_process(
    console: HPCON,
    job: &OwnedHandle,
    shell: &Path,
    cwd: &Path,
) -> io::Result<Process> {
    let executable = wide(shell)?;
    let directory = wide(cwd)?;
    let quote = u16::from(b'"');
    let mut command_line = vec![quote];
    command_line.extend_from_slice(&executable[..executable.len() - 1]);
    command_line.extend([quote, 0]);
    // Keep the job list and both underlying handles alive until DeleteProcThreadAttributeList.
    let jobs = [job.as_raw_handle()];
    let mut attrs = Attributes::new(2)?;
    check_bool(unsafe {
        UpdateProcThreadAttribute(
            attrs.as_mut_ptr(),
            0,
            PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize,
            console as *const c_void,
            size_of::<HPCON>(),
            null_mut(),
            null(),
        )
    })?;
    // Assign the job as part of CreateProcessW, before any shell code can spawn children.
    check_bool(unsafe {
        UpdateProcThreadAttribute(
            attrs.as_mut_ptr(),
            0,
            PROC_THREAD_ATTRIBUTE_JOB_LIST as usize,
            jobs.as_ptr().cast(),
            size_of::<HANDLE>(),
            null_mut(),
            null(),
        )
    })?;
    let startup = STARTUPINFOEXW {
        StartupInfo: STARTUPINFOW {
            cb: size_of::<STARTUPINFOEXW>() as u32,
            // When the host's standard streams are redirected, CreateProcessW
            // can duplicate those pipes into a console child even with handle
            // inheritance disabled. Explicit NULL standard handles let ConPTY
            // supply the console handles instead (microsoft/terminal#11276).
            dwFlags: STARTF_USESTDHANDLES,
            ..Default::default()
        },
        lpAttributeList: attrs.as_mut_ptr(),
    };
    let mut info = PROCESS_INFORMATION::default();
    check_bool(unsafe {
        CreateProcessW(
            executable.as_ptr(),
            command_line.as_mut_ptr(),
            null(),
            null(),
            0,
            EXTENDED_STARTUPINFO_PRESENT,
            null(),
            directory.as_ptr(),
            from_ref(&startup).cast(),
            &mut info,
        )
    })?;
    // A successful CreateProcessW transfers ownership of both handles to us.
    unsafe {
        drop(OwnedHandle::from_raw_handle(info.hThread));
        Ok(Process(OwnedHandle::from_raw_handle(info.hProcess)))
    }
}

pub(super) fn spawn(shell: &Path, cwd: &Path, cols: u16, rows: u16) -> io::Result<Spawned> {
    let size = size(cols, rows)?;
    let job = job()?;
    let (input, writer) = pipe()?;
    let (reader, output) = pipe()?;
    let mut handle = 0;
    check_hresult(unsafe {
        CreatePseudoConsole(
            size,
            input.as_raw_handle(),
            output.as_raw_handle(),
            0,
            &mut handle,
        )
    })?;
    let console = Console(handle);
    let (close, closing) = mpsc::channel::<()>();
    // On pre-24H2 systems ClosePseudoConsole can block on application shutdown.
    // A dedicated closer lets the supervisor enforce its deadline and kill the job
    // while the normal output reader drains all remaining ConPTY bytes.
    thread::Builder::new()
        .name("terminal-conpty-close".into())
        .spawn(move || {
            let _ = closing.recv();
            drop(console);
        })?;
    let process = spawn_process(handle, &job, shell, cwd)?;
    Ok(Spawned {
        reader: Box::new(Output(reader)),
        writer: Box::new(writer),
        control: Box::new(WindowsControl {
            active: Mutex::new(Some((handle, close))),
            job,
        }),
        child: Box::new(process),
    })
}
