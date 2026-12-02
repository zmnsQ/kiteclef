use anyhow::{ensure, Result};
use std::{ffi::OsString, os::windows::ffi::OsStringExt, path::PathBuf};
use windows::{
    core::{w, HSTRING},
    Win32::{
        Devices::{DeviceAndDriverInstallation::*, Properties::*},
        Foundation::*,
        System::Registry::*,
    },
};

fn hardware_ids(dev: u32) -> Vec<String> {
    unsafe {
        let mut kind = DEVPROPTYPE::default();
        let mut size = 0;
        if CM_Get_DevNode_PropertyW(
            dev,
            &DEVPKEY_Device_HardwareIds,
            &mut kind,
            None,
            &mut size,
            0,
        ) != CR_BUFFER_SMALL
            || size > 65536
        {
            return vec![];
        }
        let mut data = vec![0u16; size.div_ceil(2) as usize];
        if CM_Get_DevNode_PropertyW(
            dev,
            &DEVPKEY_Device_HardwareIds,
            &mut kind,
            Some(data.as_mut_ptr().cast()),
            &mut size,
            0,
        ) != CR_SUCCESS
            || kind != DEVPROP_TYPE_STRING_LIST
        {
            return vec![];
        }
        data.split(|c| *c == 0)
            .filter(|s| !s.is_empty())
            .map(String::from_utf16_lossy)
            .collect()
    }
}
fn mtt(dev: u32) -> bool {
    hardware_ids(dev)
        .iter()
        .any(|s| s.eq_ignore_ascii_case(r"ROOT\MttVDD") || s.eq_ignore_ascii_case("MttVDD"))
}
fn locate(id: &str) -> Option<u32> {
    unsafe {
        let mut d = 0;
        (CM_Locate_DevNodeW(&mut d, &HSTRING::from(id), CM_LOCATE_DEVNODE_NORMAL) == CR_SUCCESS)
            .then_some(d)
    }
}
pub fn installed() -> Result<bool> {
    unsafe {
        let flags = CM_GETIDLIST_FILTER_CLASS | CM_GETIDLIST_FILTER_PRESENT;
        let filter = w!("{4d36e968-e325-11ce-bfc1-08002be10318}");
        for _ in 0..4 {
            let mut size = 0;
            ensure!(
                CM_Get_Device_ID_List_SizeW(&mut size, filter, flags) == CR_SUCCESS,
                "display device list unavailable"
            );
            let mut list = vec![0u16; size as usize];
            let result = CM_Get_Device_ID_ListW(filter, &mut list, flags);
            if result == CR_BUFFER_SMALL {
                continue;
            }
            ensure!(result == CR_SUCCESS, "cannot enumerate display adapters");
            return Ok(list
                .split(|x| *x == 0)
                .filter(|x| !x.is_empty())
                .filter_map(|x| locate(&String::from_utf16_lossy(x)))
                .any(mtt));
        }
        anyhow::bail!("display device list changed repeatedly")
    }
}
pub fn monitor(path: &str) -> bool {
    let id = path
        .trim_start_matches(r"\\?\")
        .split("#{")
        .next()
        .unwrap_or("")
        .replace('#', r"\");
    let Some(mut d) = locate(&id) else {
        return false;
    };
    for _ in 0..16 {
        if mtt(d) {
            return true;
        }
        let mut parent = 0;
        if unsafe { CM_Get_Parent(&mut parent, d, 0) } != CR_SUCCESS {
            break;
        }
        d = parent;
    }
    false
}
pub fn config_path() -> Result<PathBuf> {
    unsafe {
        let key = w!(r"SOFTWARE\MikeTheTech\VirtualDisplayDriver");
        let value = w!("VDDPATH");
        let flags = RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY;
        let mut bytes = 0;
        let result = RegGetValueW(
            HKEY_LOCAL_MACHINE,
            key,
            value,
            flags,
            None,
            None,
            Some(&mut bytes),
        );
        if result == ERROR_FILE_NOT_FOUND || result == ERROR_PATH_NOT_FOUND {
            return Ok(PathBuf::from(r"C:\VirtualDisplayDriver\vdd_settings.xml"));
        }
        result.ok()?;
        ensure!((2..65536).contains(&bytes), "invalid VDDPATH");
        let mut data = vec![0u16; bytes.div_ceil(2) as usize];
        RegGetValueW(
            HKEY_LOCAL_MACHINE,
            key,
            value,
            flags,
            None,
            Some(data.as_mut_ptr().cast()),
            Some(&mut bytes),
        )
        .ok()?;
        let os =
            OsString::from_wide(&data[..data.iter().position(|b| *b == 0).unwrap_or(data.len())]);
        let dir = PathBuf::from(os);
        ensure!(dir.is_absolute(), "invalid VDDPATH");
        Ok(dir.join("vdd_settings.xml"))
    }
}
