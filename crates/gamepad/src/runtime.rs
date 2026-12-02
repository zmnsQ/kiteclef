//! Session-local native endpoints. Enumeration does not create a controller.
use crate::{Motors, PadSink, PadState, SLOTS};
use std::io;

#[derive(Clone, Debug)]
pub struct Device {
    pub id: String,
    pub name: String,
}

pub fn devices() -> Vec<Device> {
    #[cfg(target_os = "macos")]
    {
        crate::macos::PhysicalPad::pump_events();
        crate::macos::PhysicalPad::connected()
            .iter()
            .map(|p| {
                let (id, name) = p.description();
                Device { id, name }
            })
            .collect()
    }
    #[cfg(target_os = "linux")]
    {
        crate::linux::PhysicalPad::devices()
            .into_iter()
            .map(|(p, name)| Device {
                id: p.to_string_lossy().into_owned(),
                name,
            })
            .collect()
    }
    #[cfg(windows)]
    {
        (0..SLOTS as u8)
            .filter(|slot| crate::windows::XInput::connected(*slot))
            .map(|slot| Device {
                id: slot.to_string(),
                name: format!("XInput {}", slot + 1),
            })
            .collect()
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
    {
        vec![]
    }
}

pub struct Physical {
    #[cfg(target_os = "macos")]
    native: crate::macos::PhysicalPad,
    #[cfg(target_os = "linux")]
    native: crate::linux::PhysicalPad,
    #[cfg(windows)]
    native: (crate::windows::XInput, u8),
}
impl Physical {
    pub fn open(id: &str) -> io::Result<Self> {
        #[cfg(target_os = "macos")]
        if let Some(mut native) = crate::macos::PhysicalPad::connected()
            .into_iter()
            .find(|p| p.description().0 == id)
        {
            native.enable_background_sampling();
            return Ok(Self { native });
        }
        #[cfg(target_os = "linux")]
        if let Some((path, _)) = crate::linux::PhysicalPad::devices()
            .into_iter()
            .find(|(p, _)| p.to_str() == Some(id))
        {
            return Ok(Self {
                native: crate::linux::PhysicalPad::open(path)?,
            });
        }
        #[cfg(windows)]
        if let Ok(slot) = id.parse::<u8>() {
            if slot < 4 && crate::windows::XInput::connected(slot) {
                return Ok(Self {
                    native: (Default::default(), slot),
                });
            }
        }
        Err(io::Error::new(
            io::ErrorKind::NotConnected,
            "selected controller disconnected",
        ))
    }
    pub fn sample(&mut self) -> io::Result<Option<PadState>> {
        #[cfg(target_os = "macos")]
        {
            crate::macos::PhysicalPad::pump_events();
            Ok(self.native.sample())
        }
        #[cfg(target_os = "linux")]
        {
            self.native.sample().map(Some)
        }
        #[cfg(windows)]
        {
            self.native.0.tick()?;
            self.native.0.sample(self.native.1)
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
        {
            Ok(None)
        }
    }
    pub fn rumble(&mut self, motors: Motors) -> io::Result<()> {
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            self.native.rumble(motors)
        }
        #[cfg(windows)]
        {
            self.native.0.rumble(self.native.1, motors)
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
        {
            let _ = motors;
            Err(io::ErrorKind::Unsupported.into())
        }
    }
}
impl Drop for Physical {
    fn drop(&mut self) {
        let _ = self.rumble(Motors::default());
    }
}

/// Check access without allocating a virtual controller.
pub fn output_available() -> bool {
    #[cfg(windows)]
    {
        let Ok(exe) = std::env::current_exe() else {
            return false;
        };
        std::process::Command::new(exe.with_file_name("rd-gamepad-win.exe"))
            .arg("--probe")
            .output()
            .is_ok_and(|out| {
                out.status.success()
                    && serde_json::from_slice::<serde_json::Value>(&out.stdout)
                        .is_ok_and(|v| v["available"] == true)
            })
    }
    #[cfg(target_os = "linux")]
    {
        std::fs::OpenOptions::new()
            .write(true)
            .open("/dev/uinput")
            .is_ok()
    }
    #[cfg(not(any(target_os = "linux", windows)))]
    {
        false
    }
}

pub struct NativeSink {
    #[cfg(windows)]
    inner: crate::windows::ViGEmSink,
    #[cfg(target_os = "linux")]
    inner: crate::linux::VirtualSlots,
    active: [bool; SLOTS],
}
impl NativeSink {
    pub fn open() -> io::Result<Self> {
        #[cfg(windows)]
        {
            let path = std::env::current_exe()?.with_file_name("rd-gamepad-win.exe");
            Ok(Self {
                inner: crate::windows::ViGEmSink::open(&path)?,
                active: [false; SLOTS],
            })
        }
        #[cfg(target_os = "linux")]
        {
            std::fs::OpenOptions::new()
                .write(true)
                .open("/dev/uinput")?;
            Ok(Self {
                inner: Default::default(),
                active: [false; SLOTS],
            })
        }
        #[cfg(not(any(target_os = "linux", windows)))]
        {
            Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "system-wide virtual gamepad output unavailable",
            ))
        }
    }
    pub fn feedback(&mut self) -> io::Result<Vec<(u8, Motors)>> {
        #[cfg(windows)]
        {
            self.inner.feedback()
        }
        #[cfg(target_os = "linux")]
        {
            let mut events = Vec::new();
            for slot in 0..SLOTS as u8 {
                if self.active[slot as usize] {
                    events.extend(self.inner.feedback(slot)?.into_iter().map(|v| (slot, v)));
                }
            }
            Ok(events)
        }
        #[cfg(not(any(target_os = "linux", windows)))]
        {
            Ok(vec![])
        }
    }
}
impl PadSink for NativeSink {
    fn submit(&mut self, slot: u8, state: Option<PadState>) -> io::Result<()> {
        let active = self
            .active
            .get_mut(usize::from(slot))
            .ok_or(io::ErrorKind::InvalidInput)?;
        #[cfg(any(windows, target_os = "linux"))]
        self.inner.submit(slot, state)?;
        *active = state.is_some();
        Ok(())
    }
}
