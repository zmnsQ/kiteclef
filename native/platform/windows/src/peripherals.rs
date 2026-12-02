//! Portable validation for the Windows helper's stdin/stdout protocols.
use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use serde_json::Value;
use std::io::{BufRead, Read};

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct XusbReport {
    pub buttons: u16,
    pub left_trigger: u8,
    pub right_trigger: u8,
    pub lx: i16,
    pub ly: i16,
    pub rx: i16,
    pub ry: i16,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum PadCommand {
    Attach {
        slot: u8,
    },
    Report {
        slot: u8,
        buttons: u16,
        dpad: u8,
        sticks: [i16; 4],
        triggers: [u8; 2],
    },
    Detach {
        slot: u8,
    },
}

impl PadCommand {
    pub fn slot(&self) -> Result<usize> {
        let slot = match *self {
            Self::Attach { slot } | Self::Report { slot, .. } | Self::Detach { slot } => slot,
        };
        ensure!(slot < 4, "slot must be in 0..4");
        Ok(usize::from(slot))
    }
}

pub fn xusb_report(
    buttons: u16,
    dpad: u8,
    sticks: [i16; 4],
    triggers: [u8; 2],
) -> Result<XusbReport> {
    ensure!(
        buttons & 0x080f == 0 && dpad <= 15 && dpad & 3 != 3 && dpad & 12 != 12,
        "invalid XUSB buttons or D-pad"
    );
    let [lx, ly, rx, ry] = sticks;
    let [left_trigger, right_trigger] = triggers;
    Ok(XusbReport {
        buttons: buttons | u16::from(dpad),
        left_trigger,
        right_trigger,
        lx,
        ly,
        rx,
        ry,
    })
}

/// Cap untrusted records before allocating or parsing JSON.
pub fn read_pad(input: &mut impl BufRead) -> Result<Option<PadCommand>> {
    let mut line = Vec::new();
    if input.take(2049).read_until(b'\n', &mut line)? == 0 {
        return Ok(None);
    }
    ensure!(
        line.len() <= 2048 && line.last() == Some(&b'\n'),
        "invalid gamepad record length"
    );
    let cmd: PadCommand = serde_json::from_slice(&line)?;
    cmd.slot()?;
    Ok(Some(cmd))
}

pub fn usbip_state(bytes: &[u8]) -> Result<Value> {
    let input = bytes.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(bytes);
    let state: Value = serde_json::from_slice(input)?;
    let devices = state
        .get("Devices")
        .and_then(Value::as_array)
        .context("usbipd state missing Devices array")?;
    let devices: Vec<_> = devices.iter().map(|device| {
        serde_json::json!({
            "bus_id": device["BusId"], "description": device["Description"],
            "instance_id": device["InstanceId"], "bound": device["PersistedGuid"].is_string(),
            "present": device["BusId"].is_string(), "attached": device["ClientIPAddress"].is_string()
        })
    }).collect();
    Ok(serde_json::json!({"installed": true, "devices": devices}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    #[test]
    fn xusb_abi_and_directions() {
        assert_eq!(size_of::<XusbReport>(), 12);
        let r = xusb_report(0x1000, 9, [-32768, 10, 33, 32767], [255, 42]).unwrap();
        assert_eq!(
            (r.buttons, r.lx, r.ry, r.right_trigger),
            (0x1009, -32768, 32767, 42)
        );
        for dpad in [3, 12, 16] {
            assert!(xusb_report(0, dpad, [0; 4], [0; 2]).is_err());
        }
    }
    #[test]
    fn rejects_overlong_truncated_and_invalid_slot_records() {
        let mut input = Cursor::new(b"{\"op\":\"attach\",\"slot\":3}\n");
        assert!(matches!(
            read_pad(&mut input).unwrap(),
            Some(PadCommand::Attach { slot: 3 })
        ));
        assert!(read_pad(&mut input).unwrap().is_none());
        for bytes in [
            vec![b' '; 2050],
            b"{\"op\":\"detach\",\"slot\":4}\n".to_vec(),
            b"{}".to_vec(),
        ] {
            assert!(read_pad(&mut Cursor::new(bytes)).is_err());
        }
    }
    #[test]
    fn usb_state_distinguishes_persisted_from_attached() {
        let value = usbip_state(br#"{"Devices":[{"BusId":null,"PersistedGuid":"id"},{"BusId":"1-3","ClientIPAddress":"127.0.0.1"}]}"#).unwrap();
        assert_eq!(value["devices"][0]["present"], false);
        assert_eq!(value["devices"][0]["bound"], true);
        assert_eq!(value["devices"][1]["attached"], true);
        assert!(usbip_state(b"{}").is_err());
    }
}
