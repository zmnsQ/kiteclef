//! USB/IP 1.1.1 streams on a locally authorized, reliable, ordered peer channel.
#![forbid(unsafe_code)]

pub mod link;
pub mod mount;
pub mod platform;
pub mod urb;
pub mod wire;

pub const CHANNEL: &str = "rd.usb.v1";

fn invalid(reason: &'static str) -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::InvalidData, reason)
}
