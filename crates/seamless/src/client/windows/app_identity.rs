//! Window-level taskbar identity. No registry changes or shortcuts.
use super::HWND;
use std::{ffi::c_void, ptr};

#[repr(C)]
struct Guid(u32, u16, u16, [u8; 8]);
#[repr(C)]
struct Key(Guid, u32);
#[repr(C)]
union Value {
    string: *const u16,
    // PROPVARIANT's union is at least a (count, pointer) pair.
    align: [usize; 2],
}
#[repr(C)]
struct PropertyValue {
    variant: u16,
    reserved: [u16; 3],
    value: Value,
}
#[repr(C)]
struct PropertyStore {
    vtable: *const PropertyStoreVtable,
}
#[repr(C)]
struct PropertyStoreVtable {
    query_interface: *const c_void,
    add_ref: *const c_void,
    release: unsafe extern "system" fn(*mut PropertyStore) -> u32,
    get_count: *const c_void,
    get_at: *const c_void,
    get_value: *const c_void,
    set_value:
        unsafe extern "system" fn(*mut PropertyStore, *const Key, *const PropertyValue) -> i32,
    commit: *const c_void,
}
const PROPERTY_STORE: Guid = Guid(
    0x886d8eeb,
    0x8cf2,
    0x4446,
    [0x8d, 0x02, 0xcd, 0xba, 0x1d, 0xbd, 0xcf, 0x99],
);
const APP_USER_MODEL_ID: Key = Key(
    Guid(
        0x9f4c2855,
        0x9f79,
        0x4b39,
        [0xa8, 0xd0, 0xe1, 0xd4, 0x2d, 0xe1, 0xd5, 0xf3],
    ),
    5,
);
#[link(name = "shell32")]
extern "system" {
    fn SHGetPropertyStoreForWindow(hwnd: HWND, riid: *const Guid, out: *mut *mut c_void) -> i32;
}
#[link(name = "ole32")]
extern "system" {
    fn CoInitializeEx(reserved: *mut c_void, multithread: u32) -> i32;
    fn CoUninitialize();
}

pub(super) fn apply(hwnd: HWND) -> Result<(), &'static str> {
    const PREFIX: &str = "dev.kiteclef.seamless-window.";
    const COINIT_APARTMENTTHREADED: u32 = 2;
    const RPC_E_CHANGED_MODE: i32 = 0x80010106u32 as i32;
    const VT_LPWSTR: u16 = 31;
    let Some(id) = std::env::var("KITECLEF_NATIVE_APP_ID").ok() else {
        // Existing library/probe embedders do not opt into proxy identity.
        return Ok(());
    };
    if !id.strip_prefix(PREFIX).is_some_and(|s| {
        s.len() == 32
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    }) {
        return Err("invalid taskbar identity");
    }
    let wide: Vec<u16> = id.encode_utf16().chain([0]).collect();
    unsafe {
        let com = CoInitializeEx(ptr::null_mut(), COINIT_APARTMENTTHREADED);
        if com < 0 && com != RPC_E_CHANGED_MODE {
            return Err("cannot initialize taskbar identity");
        }
        let mut raw = ptr::null_mut();
        let get = SHGetPropertyStoreForWindow(hwnd, &PROPERTY_STORE, &mut raw);
        let result = if get < 0 || raw.is_null() {
            Err("cannot open the taskbar window property store")
        } else {
            let store = raw.cast::<PropertyStore>();
            let v = &*(*store).vtable;
            let value = PropertyValue {
                variant: VT_LPWSTR,
                reserved: [0; 3],
                value: Value {
                    string: wide.as_ptr(),
                },
            };
            // SetValue applies window properties immediately; it copies the value
            // and doesn't need Commit. The borrowed UTF-16 buffer stays live.
            let set = (v.set_value)(store, &APP_USER_MODEL_ID, &value);
            (v.release)(store);
            if set < 0 {
                Err("cannot set the taskbar application identity")
            } else {
                Ok(())
            }
        };
        if com >= 0 {
            CoUninitialize();
        }
        result
    }
}
