//! USB request blocks. RET_SUBMIT has no usable direction on the wire. Its
//! sequence number selects the original request context, including for out-of-order replies.
use crate::invalid;
use bytes::{Buf, BufMut};
use std::io;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const MAX_TRANSFER: u32 = 16 * 1024 * 1024;
pub const MAX_ISO: usize = 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Direction {
    Out,
    In,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Transfer {
    pub direction: Direction,
    pub length: u32,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct IsoPacket {
    pub offset: u32,
    pub length: u32,
    pub actual: u32,
    pub status: i32,
}

/// Both -1 (None) and 0 (Some(empty)) occur on real non-isochronous devices.
pub type IsoPackets = Option<Vec<IsoPacket>>;

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Urb {
    Submit {
        seq: u32,
        device_id: u32,
        endpoint: u8,
        transfer: Transfer,
        flags: u32,
        start_frame: i32,
        interval: i32,
        setup: [u8; 8],
        data: Vec<u8>,
        iso: IsoPackets,
    },
    Returned {
        seq: u32,
        transfer: Transfer,
        status: i32,
        actual: u32,
        start_frame: i32,
        error_count: i32,
        data: Vec<u8>,
        iso: IsoPackets,
    },
    Unlink {
        seq: u32,
        device_id: u32,
        target: u32,
    },
    Unlinked {
        seq: u32,
        status: i32,
    },
}

fn direction(raw: u32) -> io::Result<Direction> {
    match raw {
        0 => Ok(Direction::Out),
        1 => Ok(Direction::In),
        _ => Err(invalid("invalid URB direction")),
    }
}

fn iso_count(n: i32) -> io::Result<Option<usize>> {
    match n {
        -1 => Ok(None),
        0..=1024 => Ok(Some(n as usize)),
        _ => Err(invalid("invalid ISO packet count")),
    }
}

fn check_buffer(transfer: Transfer, length: u32) -> io::Result<()> {
    if transfer.length > MAX_TRANSFER || length > transfer.length {
        Err(invalid("invalid URB buffer length"))
    } else {
        Ok(())
    }
}

fn validate_iso(packets: &IsoPackets, length: u32) -> io::Result<()> {
    if let Some(packets) = packets {
        if packets.len() > MAX_ISO {
            return Err(invalid("too many ISO packets"));
        }
        for p in packets {
            if p.actual > p.length
                || p.offset
                    .checked_add(p.length)
                    .is_none_or(|end| end > length)
            {
                return Err(invalid("ISO packet exceeds transfer buffer"));
            }
        }
    }
    Ok(())
}

async fn read_tail<R: AsyncRead + Unpin>(
    r: &mut R,
    transfer: Transfer,
    length: u32,
    has_data: bool,
    count: i32,
) -> io::Result<(Vec<u8>, IsoPackets)> {
    check_buffer(transfer, length)?;
    let count = iso_count(count)?;
    let mut data = vec![0u8; if has_data { length as usize } else { 0 }];
    r.read_exact(&mut data).await?;
    let iso = if let Some(n) = count {
        let mut records = vec![0u8; n * 16];
        r.read_exact(&mut records).await?;
        Some(
            records
                .chunks_exact(16)
                .map(|mut bytes| IsoPacket {
                    offset: bytes.get_u32(),
                    length: bytes.get_u32(),
                    actual: bytes.get_u32(),
                    status: bytes.get_i32(),
                })
                .collect(),
        )
    } else {
        None
    };
    validate_iso(&iso, transfer.length)?;
    Ok((data, iso))
}

fn put_base(out: &mut Vec<u8>, cmd: u32, seq: u32, device: u32, dir: Direction, ep: u8) {
    out.put_u32(cmd);
    out.put_u32(seq);
    out.put_u32(device);
    out.put_u32(u32::from(dir == Direction::In));
    out.put_u32(ep.into());
}

fn put_count(out: &mut Vec<u8>, iso: &IsoPackets) {
    out.put_i32(iso.as_ref().map_or(-1, |packets| packets.len() as i32));
}

fn put_tail(out: &mut Vec<u8>, data: &[u8], iso: &IsoPackets, expected: usize) -> io::Result<()> {
    if data.len() != expected {
        return Err(invalid("URB payload length mismatch"));
    }
    out.extend_from_slice(data);
    for p in iso.iter().flatten() {
        out.put_u32(p.offset);
        out.put_u32(p.length);
        out.put_u32(p.actual);
        out.put_i32(p.status);
    }
    Ok(())
}

impl Urb {
    pub async fn read<R: AsyncRead + Unpin>(
        r: &mut R,
        submitted: impl FnOnce(u32) -> Option<Transfer>,
    ) -> io::Result<Self> {
        let mut fixed = [0u8; 48];
        r.read_exact(&mut fixed).await?;
        let mut h = &fixed[..];
        let (cmd, seq, device_id, dir, ep) = (
            h.get_u32(),
            h.get_u32(),
            h.get_u32(),
            h.get_u32(),
            h.get_u32(),
        );
        match cmd {
            1 => {
                if ep > 15 {
                    return Err(invalid("invalid USB endpoint"));
                }
                let flags = h.get_u32();
                let transfer = Transfer {
                    direction: direction(dir)?,
                    length: h.get_u32(),
                };
                let (start_frame, count, interval) = (h.get_i32(), h.get_i32(), h.get_i32());
                let mut setup = [0; 8];
                h.copy_to_slice(&mut setup);
                let (data, iso) = read_tail(
                    r,
                    transfer,
                    transfer.length,
                    transfer.direction == Direction::Out,
                    count,
                )
                .await?;
                Ok(Self::Submit {
                    seq,
                    device_id,
                    endpoint: ep as u8,
                    transfer,
                    flags,
                    start_frame,
                    interval,
                    setup,
                    data,
                    iso,
                })
            }
            2 => Ok(Self::Unlink {
                seq,
                device_id,
                target: h.get_u32(),
            }),
            3 => {
                let transfer =
                    submitted(seq).ok_or_else(|| invalid("no matching submitted URB"))?;
                let (status, actual, start_frame, count, error_count) = (
                    h.get_i32(),
                    h.get_u32(),
                    h.get_i32(),
                    h.get_i32(),
                    h.get_i32(),
                );
                let (data, iso) = read_tail(
                    r,
                    transfer,
                    actual,
                    transfer.direction == Direction::In,
                    count,
                )
                .await?;
                Ok(Self::Returned {
                    seq,
                    transfer,
                    status,
                    actual,
                    start_frame,
                    error_count,
                    data,
                    iso,
                })
            }
            4 => Ok(Self::Unlinked {
                seq,
                status: h.get_i32(),
            }),
            _ => Err(invalid("unknown USB/IP URB command")),
        }
    }

    pub fn encode(&self) -> io::Result<Vec<u8>> {
        let mut out = Vec::with_capacity(48);
        match self {
            Self::Submit {
                seq,
                device_id,
                endpoint,
                transfer,
                flags,
                start_frame,
                interval,
                setup,
                data,
                iso,
            } => {
                if *endpoint > 15 {
                    return Err(invalid("invalid USB endpoint"));
                }
                check_buffer(*transfer, transfer.length)?;
                validate_iso(iso, transfer.length)?;
                put_base(&mut out, 1, *seq, *device_id, transfer.direction, *endpoint);
                out.put_u32(*flags);
                out.put_u32(transfer.length);
                out.put_i32(*start_frame);
                put_count(&mut out, iso);
                out.put_i32(*interval);
                out.extend_from_slice(setup);
                put_tail(
                    &mut out,
                    data,
                    iso,
                    if transfer.direction == Direction::Out {
                        transfer.length as usize
                    } else {
                        0
                    },
                )?;
            }
            Self::Returned {
                seq,
                transfer,
                status,
                actual,
                start_frame,
                error_count,
                data,
                iso,
            } => {
                check_buffer(*transfer, *actual)?;
                validate_iso(iso, transfer.length)?;
                put_base(&mut out, 3, *seq, 0, Direction::Out, 0);
                out.put_i32(*status);
                out.put_u32(*actual);
                out.put_i32(*start_frame);
                put_count(&mut out, iso);
                out.put_i32(*error_count);
                out.put_u64(0);
                put_tail(
                    &mut out,
                    data,
                    iso,
                    if transfer.direction == Direction::In {
                        *actual as usize
                    } else {
                        0
                    },
                )?;
            }
            Self::Unlink {
                seq,
                device_id,
                target,
            } => {
                put_base(&mut out, 2, *seq, *device_id, Direction::Out, 0);
                out.put_u32(*target);
                out.resize(48, 0);
            }
            Self::Unlinked { seq, status } => {
                put_base(&mut out, 4, *seq, 0, Direction::Out, 0);
                out.put_i32(*status);
                out.resize(48, 0);
            }
        }
        Ok(out)
    }

    pub async fn write<W: AsyncWrite + Unpin>(&self, w: &mut W) -> io::Result<()> {
        w.write_all(&self.encode()?).await?;
        w.flush().await
    }
}
