//! USB/IP device management, network byte order. Import replies omit interface records.
use crate::invalid;
use bytes::{Buf, BufMut};
use std::{fmt, io, str::FromStr};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const VERSION: u16 = 0x0111;
pub const MAX_DEVICES: usize = 1024;
const DEVLIST: u16 = 0x0005;
const IMPORT: u16 = 0x0003;
const REQUEST: u16 = 0x8000;

#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd, Hash)]
pub struct BusId(String);

impl BusId {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for BusId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

impl FromStr for BusId {
    type Err = io::Error;
    fn from_str(s: &str) -> io::Result<Self> {
        if s.len() > 31
            || !s.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
            || !s
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"-.:_".contains(&c))
        {
            return Err(invalid("invalid USB bus ID"));
        }
        Ok(Self(s.to_owned()))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Device {
    /// Opaque OS path bytes, excluding the terminating NUL.
    pub path: Vec<u8>,
    pub bus_id: BusId,
    pub bus_num: u32,
    pub dev_num: u32,
    pub speed: u32,
    pub vendor: u16,
    pub product: u16,
    pub bcd_device: u16,
    pub class: u8,
    pub subclass: u8,
    pub protocol: u8,
    pub configuration: u8,
    pub configurations: u8,
    pub interfaces: u8,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ListedDevice {
    pub device: Device,
    /// Class, subclass and protocol per interface.
    pub interfaces: Vec<[u8; 3]>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Management {
    List,
    Devices(Vec<ListedDevice>),
    Import(BusId),
    Imported(Device),
    ListError(u32),
    ImportError(u32),
}

fn c_field(bytes: &[u8]) -> io::Result<&[u8]> {
    let end = bytes
        .iter()
        .position(|&b| b == 0)
        .ok_or_else(|| invalid("unterminated USB/IP string"))?;
    Ok(&bytes[..end])
}

fn bus_id(bytes: &[u8]) -> io::Result<BusId> {
    std::str::from_utf8(c_field(bytes)?)
        .map_err(|_| invalid("non-ASCII bus ID"))?
        .parse()
}

fn put_field(out: &mut Vec<u8>, bytes: &[u8], width: usize) -> io::Result<()> {
    if bytes.len() >= width || bytes.contains(&0) {
        return Err(invalid("USB/IP string does not fit"));
    }
    out.extend_from_slice(bytes);
    out.resize(out.len() + width - bytes.len(), 0);
    Ok(())
}

impl Device {
    async fn read<R: AsyncRead + Unpin>(r: &mut R) -> io::Result<Self> {
        let mut fixed = [0u8; 312];
        r.read_exact(&mut fixed).await?;
        let path = c_field(&fixed[..256])?.to_vec();
        let bus_id = bus_id(&fixed[256..288])?;
        let mut tail = &fixed[288..];
        Ok(Self {
            path,
            bus_id,
            bus_num: tail.get_u32(),
            dev_num: tail.get_u32(),
            speed: tail.get_u32(),
            vendor: tail.get_u16(),
            product: tail.get_u16(),
            bcd_device: tail.get_u16(),
            class: tail.get_u8(),
            subclass: tail.get_u8(),
            protocol: tail.get_u8(),
            configuration: tail.get_u8(),
            configurations: tail.get_u8(),
            interfaces: tail.get_u8(),
        })
    }

    fn encode(&self, out: &mut Vec<u8>) -> io::Result<()> {
        put_field(out, &self.path, 256)?;
        put_field(out, self.bus_id.as_str().as_bytes(), 32)?;
        out.put_u32(self.bus_num);
        out.put_u32(self.dev_num);
        out.put_u32(self.speed);
        out.put_u16(self.vendor);
        out.put_u16(self.product);
        out.put_u16(self.bcd_device);
        out.extend_from_slice(&[
            self.class,
            self.subclass,
            self.protocol,
            self.configuration,
            self.configurations,
            self.interfaces,
        ]);
        Ok(())
    }
}

impl Management {
    pub async fn read<R: AsyncRead + Unpin>(r: &mut R) -> io::Result<Self> {
        let mut header = [0u8; 8];
        r.read_exact(&mut header).await?;
        let mut h = &header[..];
        if h.get_u16() != VERSION {
            return Err(invalid("unsupported USB/IP version"));
        }
        let (op, status) = (h.get_u16(), h.get_u32());
        match (op, status) {
            (0x8005, 0) => Ok(Self::List),
            (0x8003, 0) => {
                let mut b = [0u8; 32];
                r.read_exact(&mut b).await?;
                Ok(Self::Import(bus_id(&b)?))
            }
            (DEVLIST, 0) => {
                let count = r.read_u32().await? as usize;
                if count > MAX_DEVICES {
                    return Err(invalid("device count exceeds limit"));
                }
                let mut list = Vec::with_capacity(count);
                for _ in 0..count {
                    let device = Device::read(r).await?;
                    let mut interfaces = Vec::with_capacity(device.interfaces.into());
                    for _ in 0..device.interfaces {
                        let mut record = [0u8; 4];
                        r.read_exact(&mut record).await?;
                        interfaces.push([record[0], record[1], record[2]]);
                    }
                    list.push(ListedDevice { device, interfaces });
                }
                Ok(Self::Devices(list))
            }
            (IMPORT, 0) => Ok(Self::Imported(Device::read(r).await?)),
            (IMPORT, s) => Ok(Self::ImportError(s)),
            (DEVLIST, s) => Ok(Self::ListError(s)),
            _ => Err(invalid("invalid USB/IP operation header")),
        }
    }

    pub fn encode(&self) -> io::Result<Vec<u8>> {
        let (op, status) = match self {
            Self::List => (REQUEST | DEVLIST, 0),
            Self::Devices(_) => (DEVLIST, 0),
            Self::Import(_) => (REQUEST | IMPORT, 0),
            Self::Imported(_) => (IMPORT, 0),
            Self::ListError(0) | Self::ImportError(0) => {
                return Err(invalid("zero USB/IP error status"))
            }
            Self::ListError(s) => (DEVLIST, *s),
            Self::ImportError(s) => (IMPORT, *s),
        };
        let mut out = Vec::new();
        out.put_u16(VERSION);
        out.put_u16(op);
        out.put_u32(status);
        match self {
            Self::Devices(list) => {
                if list.len() > MAX_DEVICES {
                    return Err(invalid("device count exceeds limit"));
                }
                out.put_u32(list.len() as u32);
                for item in list {
                    if item.interfaces.len() != usize::from(item.device.interfaces) {
                        return Err(invalid("interface count mismatch"));
                    }
                    item.device.encode(&mut out)?;
                    for interface in &item.interfaces {
                        out.extend_from_slice(interface);
                        out.put_u8(0);
                    }
                }
            }
            Self::Import(id) => put_field(&mut out, id.as_str().as_bytes(), 32)?,
            Self::Imported(dev) => dev.encode(&mut out)?,
            _ => {}
        }
        Ok(out)
    }

    pub async fn write<W: AsyncWrite + Unpin>(&self, w: &mut W) -> io::Result<()> {
        w.write_all(&self.encode()?).await?;
        w.flush().await
    }
}
