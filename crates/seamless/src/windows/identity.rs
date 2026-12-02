use super::{denied, win_error, BackendError, Result};
use ::windows::Win32::{
    Foundation::*,
    Security::*,
    System::{RemoteDesktop::ProcessIdToSessionId, StationsAndDesktops::*, Threading::*},
};
use std::mem::size_of;

struct Handle(HANDLE);
impl Drop for Handle {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}
fn authentication_id(process: HANDLE) -> Result<LUID> {
    unsafe {
        let mut token = HANDLE::default();
        OpenProcessToken(process, TOKEN_QUERY, &mut token).map_err(denied)?;
        let token = Handle(token);
        let mut stats = TOKEN_STATISTICS::default();
        let mut bytes = 0;
        GetTokenInformation(
            token.0,
            TokenStatistics,
            Some((&mut stats as *mut TOKEN_STATISTICS).cast()),
            size_of::<TOKEN_STATISTICS>() as u32,
            &mut bytes,
        )
        .map_err(denied)?;
        Ok(stats.AuthenticationId)
    }
}
fn desktop_name(desktop: HDESK) -> Result<String> {
    unsafe {
        let mut bytes = 0;
        let _ = GetUserObjectInformationW(HANDLE(desktop.0), UOI_NAME, None, 0, Some(&mut bytes));
        if !(2..=4096).contains(&bytes) {
            return Err(BackendError::PermissionDenied);
        }
        let mut buf = vec![0u16; bytes.div_ceil(2) as usize];
        GetUserObjectInformationW(
            HANDLE(desktop.0),
            UOI_NAME,
            Some(buf.as_mut_ptr().cast()),
            bytes,
            None,
        )
        .map_err(denied)?;
        Ok(String::from_utf16_lossy(&buf)
            .trim_end_matches('\0')
            .to_owned())
    }
}
pub(super) struct Logon {
    session: u32,
    authentication: LUID,
}
pub(super) fn interactive() -> Result<Logon> {
    unsafe {
        let mut session = 0;
        ProcessIdToSessionId(GetCurrentProcessId(), &mut session).map_err(denied)?;
        if session == 0 {
            return Err(BackendError::PermissionDenied);
        }
        let desktop = OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, DESKTOP_READOBJECTS)
            .map_err(denied)?;
        let current = desktop_name(desktop);
        CloseDesktop(desktop).map_err(denied)?;
        let current = current?;
        if !current.eq_ignore_ascii_case("Default")
            || current != desktop_name(GetThreadDesktop(GetCurrentThreadId()).map_err(denied)?)?
        {
            return Err(BackendError::PermissionDenied);
        }
        Ok(Logon {
            session,
            authentication: authentication_id(GetCurrentProcess())?,
        })
    }
}

pub(super) struct WindowIdentity {
    process: Handle,
    pub(super) pid: u32,
    created: FILETIME,
    thread: u32,
    class: String,
}
impl WindowIdentity {
    pub(super) fn handle(&self) -> HANDLE {
        self.process.0
    }
    pub(super) fn same_window(&self, other: &Self) -> bool {
        self.pid == other.pid
            && self.thread == other.thread
            && self.created == other.created
            && self.class == other.class
    }
}

impl Logon {
    pub(super) fn identify(&self, hwnd: HWND) -> Result<WindowIdentity> {
        use ::windows::Win32::UI::WindowsAndMessaging::{GetClassNameW, GetWindowThreadProcessId};
        unsafe {
            let mut pid = 0;
            let thread = GetWindowThreadProcessId(hwnd, Some(&mut pid));
            if thread == 0 || pid == 0 {
                return Err(BackendError::NotFound);
            }
            let mut session = 0;
            ProcessIdToSessionId(pid, &mut session).map_err(denied)?;
            if session != self.session {
                return Err(BackendError::PermissionDenied);
            }
            let process =
                Handle(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).map_err(denied)?);
            if authentication_id(process.0)? != self.authentication {
                return Err(BackendError::PermissionDenied);
            }
            let mut class = [0; 256];
            let len = GetClassNameW(hwnd, &mut class);
            if len == 0 {
                return Err(BackendError::NotFound);
            }
            let (mut created, mut exit, mut kernel, mut user) = Default::default();
            GetProcessTimes(process.0, &mut created, &mut exit, &mut kernel, &mut user)
                .map_err(win_error)?;
            Ok(WindowIdentity {
                process,
                pid,
                thread,
                created,
                class: String::from_utf16_lossy(&class[..len as usize]),
            })
        }
    }
}
