use anyhow::{bail, ensure, Result};
use serde_json::{json, Value};
use windows::Win32::Foundation::{ERROR_INSUFFICIENT_BUFFER, LUID};
use windows::Win32::{
    Devices::Display::*,
    Graphics::{Dxgi::*, Gdi::*},
    UI::HiDpi::*,
};

pub fn wide(x: &[u16]) -> String {
    String::from_utf16_lossy(&x[..x.iter().position(|&c| c == 0).unwrap_or(x.len())])
}
pub struct Topology {
    pub paths: Vec<DISPLAYCONFIG_PATH_INFO>,
    pub modes: Vec<DISPLAYCONFIG_MODE_INFO>,
}
impl Topology {
    pub fn read() -> Result<Self> {
        Self::query(QDC_ONLY_ACTIVE_PATHS)
    }
    pub fn query(flags: QUERY_DISPLAY_CONFIG_FLAGS) -> Result<Self> {
        unsafe {
            for _ in 0..5 {
                let (mut np, mut nm) = (0, 0);
                GetDisplayConfigBufferSizes(flags, &mut np, &mut nm).ok()?;
                let mut paths = vec![Default::default(); np as usize];
                let mut modes = vec![Default::default(); nm as usize];
                let rc = QueryDisplayConfig(
                    flags,
                    &mut np,
                    paths.as_mut_ptr(),
                    &mut nm,
                    modes.as_mut_ptr(),
                    None,
                );
                if rc == ERROR_INSUFFICIENT_BUFFER {
                    continue;
                }
                rc.ok()?;
                paths.truncate(np as usize);
                modes.truncate(nm as usize);
                return Ok(Self { paths, modes });
            }
            bail!("display topology changed repeatedly")
        }
    }
    pub fn apply(&self, paths: &[DISPLAYCONFIG_PATH_INFO]) -> Result<()> {
        unsafe {
            ensure!(!paths.is_empty(), "at least one active display required");
            for stage in [SDC_VALIDATE, SDC_APPLY] {
                let rc = SetDisplayConfig(
                    Some(paths),
                    Some(&self.modes),
                    stage | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES,
                );
                ensure!(rc == 0, "SetDisplayConfig error {rc}");
            }
            Ok(())
        }
    }
}
fn header<T>(
    kind: DISPLAYCONFIG_DEVICE_INFO_TYPE,
    adapter: LUID,
    id: u32,
) -> DISPLAYCONFIG_DEVICE_INFO_HEADER {
    DISPLAYCONFIG_DEVICE_INFO_HEADER {
        r#type: kind,
        size: std::mem::size_of::<T>() as u32,
        adapterId: adapter,
        id,
    }
}
pub fn names(path: &DISPLAYCONFIG_PATH_INFO) -> Result<(String, String, String)> {
    unsafe {
        let mut src = DISPLAYCONFIG_SOURCE_DEVICE_NAME {
            header: header::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>(
                DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME,
                path.sourceInfo.adapterId,
                path.sourceInfo.id,
            ),
            ..Default::default()
        };
        ensure!(
            DisplayConfigGetDeviceInfo(&mut src.header) == 0,
            "inactive display source"
        );
        let (name, id) = target_name(path)?;
        Ok((wide(&src.viewGdiDeviceName), name, id))
    }
}
pub fn target_name(path: &DISPLAYCONFIG_PATH_INFO) -> Result<(String, String)> {
    unsafe {
        let mut dst = DISPLAYCONFIG_TARGET_DEVICE_NAME {
            header: header::<DISPLAYCONFIG_TARGET_DEVICE_NAME>(
                DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME,
                path.targetInfo.adapterId,
                path.targetInfo.id,
            ),
            ..Default::default()
        };
        ensure!(
            DisplayConfigGetDeviceInfo(&mut dst.header) == 0,
            "monitor identity unavailable"
        );
        Ok((
            wide(&dst.monitorFriendlyDeviceName),
            wide(&dst.monitorDevicePath),
        ))
    }
}
pub struct Output {
    pub info: Value,
    pub dxgi: Option<(IDXGIAdapter1, IDXGIOutput)>,
    pub monitor: HMONITOR,
}
pub fn adapters() -> Result<Vec<DXGI_ADAPTER_DESC1>> {
    unsafe {
        let f: IDXGIFactory1 = CreateDXGIFactory1()?;
        let mut result = Vec::new();
        for i in 0.. {
            match f.EnumAdapters1(i) {
                Ok(a) => {
                    let d = a.GetDesc1()?;
                    if d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE.0 as u32 == 0 {
                        result.push(d);
                    }
                }
                Err(e) if e.code() == DXGI_ERROR_NOT_FOUND => break,
                Err(e) => return Err(e.into()),
            }
        }
        Ok(result)
    }
}
fn dxgi_outputs() -> Result<Vec<(String, IDXGIAdapter1, IDXGIOutput)>> {
    let mut all = Vec::new();
    unsafe {
        let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
        for i in 0.. {
            let adapter = match factory.EnumAdapters1(i) {
                Ok(a) => a,
                Err(e) if e.code() == DXGI_ERROR_NOT_FOUND => break,
                Err(e) => return Err(e.into()),
            };
            for j in 0.. {
                let output = match adapter.EnumOutputs(j) {
                    Ok(o) => o,
                    Err(e) if e.code() == DXGI_ERROR_NOT_FOUND => break,
                    Err(e) => return Err(e.into()),
                };
                let d = output.GetDesc()?;
                if d.AttachedToDesktop.as_bool() {
                    all.push((wide(&d.DeviceName), adapter.clone(), output));
                }
            }
        }
    }
    Ok(all)
}
unsafe extern "system" fn collect(
    monitor: HMONITOR,
    _: HDC,
    _: *mut windows::Win32::Foundation::RECT,
    context: windows::Win32::Foundation::LPARAM,
) -> windows::core::BOOL {
    let monitors = &mut *(context.0 as *mut Vec<(HMONITOR, MONITORINFOEXW)>);
    let mut info = MONITORINFOEXW::default();
    info.monitorInfo.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;
    if GetMonitorInfoW(monitor, &mut info.monitorInfo).as_bool() {
        monitors.push((monitor, info));
    }
    true.into()
}
pub fn outputs() -> Result<Vec<Output>> {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let topology = Topology::read()?;
        let dxgi = dxgi_outputs()?;
        let mut monitors = Vec::<(HMONITOR, MONITORINFOEXW)>::new();
        EnumDisplayMonitors(
            None,
            None,
            Some(collect),
            windows::Win32::Foundation::LPARAM((&mut monitors as *mut Vec<_>) as isize),
        )
        .ok()?;
        let mut all = Vec::new();
        for path in &topology.paths {
            let Ok((gdi, name, id)) = names(path) else {
                continue;
            };
            if id.is_empty() {
                continue;
            }
            let Some((monitor, m)) = monitors.iter().find(|(_, v)| wide(&v.szDevice) == gdi) else {
                continue;
            };
            let binding = dxgi.iter().find(|(g, _, _)| g == &gdi);
            let gpu = binding.and_then(|(_, a, _)| a.GetDesc1().ok());
            let (mut dpi, mut y) = (96, 96);
            let _ = GetDpiForMonitor(*monitor, MDT_EFFECTIVE_DPI, &mut dpi, &mut y);
            let scale = dpi.max(1) as f64 / 96.;
            let r = m.monitorInfo.rcMonitor;
            let w = r.right - r.left;
            let h = r.bottom - r.top;
            let rate = path.targetInfo.refreshRate;
            let hz =
                (rate.Denominator != 0).then(|| rate.Numerator as f64 / rate.Denominator as f64);
            let indirect =
                path.targetInfo.outputTechnology == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_WIRED;
            let info = json!({"display_id":id,"name":if name.is_empty(){&gdi}else{&name},"gdi":gdi,
            "primary":m.monitorInfo.dwFlags&1!=0,"width":w,"height":h,"logical_width":(w as f64/scale).round(),
            "logical_height":(h as f64/scale).round(),"scale":scale,"rotation":(path.targetInfo.rotation.0-1).max(0)*90,
            "refresh_hz":hz,"kind":if indirect{"indirect"}else{"physical"},"adapter":gpu.map(|g|wide(&g.Description)),"vendor_id":gpu.map(|g|g.VendorId)});
            all.push(Output {
                info,
                dxgi: binding.map(|(_, a, o)| (a.clone(), o.clone())),
                monitor: *monitor,
            });
        }
        Ok(all)
    }
}
pub fn selected(id: Option<&str>) -> Result<Output> {
    outputs()?
        .into_iter()
        .find(|o| id.map_or(o.info["primary"] == true, |s| o.info["display_id"] == s))
        .ok_or_else(|| anyhow::anyhow!("selected display disconnected"))
}
pub fn set_mode(id: &str, requested: (u32, u32, u32), persist: bool) -> Result<()> {
    let target = selected(Some(id))?;
    let name = windows::core::HSTRING::from(target.info["gdi"].as_str().unwrap());
    let (w, h, hz) = requested;
    let mut mode = DEVMODEW {
        dmSize: std::mem::size_of::<DEVMODEW>() as u16,
        ..Default::default()
    };
    unsafe {
        EnumDisplaySettingsW(&name, ENUM_CURRENT_SETTINGS, &mut mode).ok()?;
        mode.dmPelsWidth = w;
        mode.dmPelsHeight = h;
        mode.dmDisplayFrequency = hz;
        mode.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
        for flags in [
            CDS_TEST,
            if persist {
                CDS_UPDATEREGISTRY
            } else {
                CDS_TYPE(0)
            },
        ] {
            let rc = ChangeDisplaySettingsExW(&name, Some(&mode), None, flags, None);
            ensure!(
                rc == DISP_CHANGE_SUCCESSFUL,
                "virtual monitor mode rejected: {}",
                rc.0
            );
        }
    }
    Ok(())
}
