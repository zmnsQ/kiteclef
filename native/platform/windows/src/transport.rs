use anyhow::{ensure, Context, Result};
use std::io::{Read, Write};

/// FFmpeg sends video PID 256, with one H.264 access unit per PES start.
/// Strip both TS adaptation padding and PES headers before handing data to RTP.
pub fn demux(mut input: impl Read, mut out: impl Write, mut header: bool) -> Result<()> {
    let mut packet = [0u8; 188];
    let mut unit = Vec::new();
    let mut remaining = None;
    let mut started = false;
    let mut emit = |data: &[u8]| -> Result<()> {
        ensure!(
            data.starts_with(&[0, 0, 1]) || data.starts_with(&[0, 0, 0, 1]),
            "expected Annex B access unit"
        );
        if header {
            out.write_all(b"RDS1")?;
            header = false;
        }
        out.write_all(&(data.len() as u32).to_be_bytes())?;
        out.write_all(data)?;
        out.flush()?;
        Ok(())
    };
    loop {
        if input.read(&mut packet[..1])? == 0 {
            break;
        }
        input
            .read_exact(&mut packet[1..])
            .context("partial transport packet")?;
        ensure!(packet[0] == 0x47, "invalid MPEG-TS sync");
        let pid = (u16::from(packet[1] & 31) << 8) | u16::from(packet[2]);
        if pid != 256 || packet[3] & 0x10 == 0 {
            continue;
        }
        let offset = if packet[3] & 0x20 != 0 {
            5 + usize::from(packet[4])
        } else {
            4
        };
        ensure!(offset <= 188, "invalid transport adaptation length");
        let mut data = &packet[offset..];
        if packet[1] & 0x40 != 0 {
            if started {
                ensure!(remaining.is_none_or(|n| n == 0), "truncated PES payload");
                emit(&unit)?;
                unit.clear();
            }
            ensure!(
                data.len() >= 9 && data[..3] == [0, 0, 1] && (0xe0..=0xef).contains(&data[3]),
                "invalid video PES"
            );
            let length = u16::from_be_bytes([data[4], data[5]]) as usize;
            let hdr = 9 + usize::from(data[8]);
            ensure!(hdr <= data.len(), "truncated PES header");
            remaining = if length == 0 {
                None
            } else {
                Some(length.checked_sub(hdr - 6).context("PES length")?)
            };
            data = &data[hdr..];
            started = true;
        }
        if !started {
            continue;
        }
        let count = data.len().min(remaining.unwrap_or(usize::MAX));
        if let Some(r) = &mut remaining {
            *r -= count;
        }
        ensure!(unit.len() + count <= 8_000_000, "oversized access unit");
        unit.extend_from_slice(&data[..count]);
    }
    if started {
        ensure!(remaining.is_none_or(|n| n == 0), "truncated final PES");
        emit(&unit)?;
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    fn packet(start: bool, body: &[u8]) -> Vec<u8> {
        let mut buf = vec![0xff; 188];
        buf[0] = 0x47;
        buf[1] = if start { 0x41 } else { 1 };
        buf[2] = 0;
        buf[3] = 0x30;
        buf[4] = (183 - body.len()) as u8;
        buf[188 - body.len()..].copy_from_slice(body);
        buf
    }
    #[test]
    fn preserves_h264_encoder_access_unit_boundaries() {
        let prefix = [0, 0, 1, 0xe0, 0, 10, 0x80, 0, 0, 0, 0, 1, 0x65];
        let last = [0, 0, 1, 0xe0, 0, 0, 0x80, 0, 0, 0, 0, 1, 0x41, 8];
        let ts = [
            packet(true, &prefix),
            packet(false, &[1, 2, 3]),
            packet(true, &last),
        ]
        .concat();
        let mut out = vec![];
        demux(ts.as_slice(), &mut out, true).unwrap();
        assert_eq!(&out[..4], b"RDS1");
        assert_eq!(
            &out[4..],
            &[0, 0, 0, 7, 0, 0, 1, 0x65, 1, 2, 3, 0, 0, 0, 5, 0, 0, 1, 0x41, 8]
        );
    }
    #[test]
    fn rejects_short_transport_and_incomplete_pes() {
        assert!(demux(&[0x47][..], Vec::new(), false).is_err());
        assert!(demux(
            packet(true, &[0, 0, 1, 0xe0, 0, 24, 0x80, 0, 0, 0, 0, 1, 0x41]).as_slice(),
            Vec::new(),
            false
        )
        .is_err());
    }
}
