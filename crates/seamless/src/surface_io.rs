//! Bounded records for the private native-surface pipe and ordered session stream.
use crate::{protocol::FrameHeader, BackendError, Frame};
use image::{
    codecs::jpeg::{JpegDecoder, JpegEncoder},
    ExtendedColorType, ImageDecoder,
};
use serde_json::Value;
use std::io::{self, Cursor, Read, Write};

pub const MAX_META: usize = 96 * 1024;
pub const MAX_JPEG: usize = 4 * 1024 * 1024;
const MAX_PIXELS: u64 = 12 * 1024 * 1024;
pub fn check_sizes(meta: u32, payload: u32) -> io::Result<()> {
    if meta == 0 || meta as usize > MAX_META || payload as usize > MAX_JPEG {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid seamless record size",
        ));
    }
    Ok(())
}
pub fn read_record(input: &mut impl Read) -> io::Result<(Value, Vec<u8>)> {
    let mut header = [0u8; 8];
    input.read_exact(&mut header)?;
    let m = u32::from_be_bytes(header[..4].try_into().unwrap());
    let p = u32::from_be_bytes(header[4..].try_into().unwrap());
    check_sizes(m, p)?;
    let mut meta = vec![0; m as usize];
    input.read_exact(&mut meta)?;
    let mut payload = vec![0; p as usize];
    input.read_exact(&mut payload)?;
    Ok((serde_json::from_slice(&meta)?, payload))
}
pub fn write_record(out: &mut impl Write, meta: &Value, payload: &[u8]) -> io::Result<()> {
    let m = serde_json::to_vec(meta)?;
    check_sizes(
        m.len().try_into().map_err(io::Error::other)?,
        payload.len().try_into().map_err(io::Error::other)?,
    )?;
    out.write_all(&(m.len() as u32).to_be_bytes())?;
    out.write_all(&(payload.len() as u32).to_be_bytes())?;
    out.write_all(&m)?;
    out.write_all(payload)?;
    out.flush()
}
fn bad() -> BackendError {
    BackendError::Failed("window image exceeds negotiated format or size".into())
}
fn dimensions(w: u32, h: u32) -> Result<(), BackendError> {
    if w == 0 || h == 0 || w > 8192 || h > 8192 || u64::from(w) * u64::from(h) > MAX_PIXELS {
        return Err(bad());
    }
    Ok(())
}
pub fn encode(frame: &Frame) -> Result<Vec<u8>, BackendError> {
    frame.validate()?;
    dimensions(frame.width, frame.height)?;
    let mut rgb = Vec::with_capacity((frame.width * frame.height * 3) as usize);
    for row in frame.bgra.chunks_exact(frame.stride as usize) {
        for p in row[..frame.width as usize * 4].chunks_exact(4) {
            rgb.extend([p[2], p[1], p[0]]);
        }
    }
    let mut encoded = Vec::new();
    JpegEncoder::new_with_quality(&mut encoded, 78)
        .encode(&rgb, frame.width, frame.height, ExtendedColorType::Rgb8)
        .map_err(|_| bad())?;
    if encoded.len() > MAX_JPEG {
        return Err(bad());
    }
    Ok(encoded)
}
pub fn decode(stamp: &FrameHeader, data: &[u8]) -> Result<Frame, BackendError> {
    dimensions(stamp.width, stamp.height)?;
    let decoder = JpegDecoder::new(Cursor::new(data)).map_err(|_| bad())?;
    if decoder.dimensions() != (stamp.width, stamp.height)
        || decoder.color_type() != image::ColorType::Rgb8
    {
        return Err(bad());
    }
    let mut rgb = vec![0; decoder.total_bytes() as usize];
    decoder.read_image(&mut rgb).map_err(|_| bad())?;
    let mut bgra = Vec::with_capacity((stamp.width * stamp.height * 4) as usize);
    for p in rgb.chunks_exact(3) {
        bgra.extend([p[2], p[1], p[0], 255]);
    }
    Ok(Frame {
        width: stamp.width,
        height: stamp.height,
        stride: stamp.width * 4,
        bgra,
    })
}
