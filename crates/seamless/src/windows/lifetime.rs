//! Out-of-context notifications run on the installing thread. No callback executes
//! inside the window owner's process and we never consume the caller's GUI messages.
use super::{win_error, BackendError, Result};
use ::windows::{
    core::Error,
    Win32::{
        Foundation::HWND,
        UI::{Accessibility::*, WindowsAndMessaging::*},
    },
};
use std::{
    cell::RefCell,
    collections::HashMap,
    rc::{Rc, Weak},
};
type Generations = RefCell<HashMap<usize, u64>>;
thread_local! { static HOOKS:RefCell<HashMap<usize,Weak<Generations>>>=RefCell::new(HashMap::new()); }

unsafe extern "system" fn destroyed(
    hook: HWINEVENTHOOK,
    _: u32,
    hwnd: HWND,
    object: i32,
    child: i32,
    _: u32,
    _: u32,
) {
    if object != OBJID_WINDOW.0 || child != 0 {
        return;
    }
    HOOKS.with(|hooks| {
        if let Some(tracked) = hooks
            .borrow()
            .get(&(hook.0 as usize))
            .and_then(Weak::upgrade)
        {
            tracked.borrow_mut().remove(&(hwnd.0 as usize));
        }
    });
}

pub(super) struct Watch {
    hook: HWINEVENTHOOK,
    generations: Rc<Generations>,
    next: u64,
}
impl Watch {
    pub(super) fn start() -> Result<Self> {
        let hook = unsafe {
            SetWinEventHook(
                EVENT_OBJECT_DESTROY,
                EVENT_OBJECT_DESTROY,
                None,
                Some(destroyed),
                0,
                0,
                WINEVENT_OUTOFCONTEXT,
            )
        };
        if hook.0.is_null() {
            return Err(win_error(Error::from_win32()));
        }
        let generations = Rc::new(RefCell::new(HashMap::new()));
        HOOKS.with(|hooks| {
            hooks
                .borrow_mut()
                .insert(hook.0 as usize, Rc::downgrade(&generations))
        });
        Ok(Self {
            hook,
            generations,
            next: 0,
        })
    }
    pub(super) fn poll(&self) {
        let mut message = MSG::default();
        unsafe {
            let _ = PeekMessageW(&mut message, None, 0, 0, PM_NOREMOVE);
        }
    }
    pub(super) fn id(&mut self, hwnd: HWND) -> Result<u64> {
        let mut generations = self.generations.borrow_mut();
        if let Some(id) = generations.get(&(hwnd.0 as usize)) {
            return Ok(*id);
        }
        self.next = self
            .next
            .checked_add(1)
            .ok_or_else(|| BackendError::Failed("window identities exhausted".into()))?;
        generations.insert(hwnd.0 as usize, self.next);
        Ok(self.next)
    }
    pub(super) fn forget(&self, hwnd: HWND) {
        self.generations.borrow_mut().remove(&(hwnd.0 as usize));
    }
    pub(super) fn matches(&self, hwnd: HWND, id: u64) -> bool {
        self.generations.borrow().get(&(hwnd.0 as usize)) == Some(&id)
    }
    pub(super) fn retain(&self, mut live: impl FnMut(u64) -> bool) {
        self.generations.borrow_mut().retain(|_, id| live(*id));
    }
}
impl Drop for Watch {
    fn drop(&mut self) {
        unsafe {
            let _ = UnhookWinEvent(self.hook);
        }
        HOOKS.with(|hooks| hooks.borrow_mut().remove(&(self.hook.0 as usize)));
    }
}
