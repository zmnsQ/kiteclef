//! Wire-compatible desktop profiles shared with the standalone Windows capture helper.

pub const MAX_BITRATE: u32 = 150_000_000;
pub const MODES: [(u32, u32); 7] = [
    (320, 180),
    (1920, 1080),
    (2560, 1440),
    (3840, 2160),
    (2560, 1600),
    (2880, 1800),
    (3440, 1440),
];

pub fn rates_for(width: u32, height: u32) -> &'static [u32] {
    match (width, height) {
        (320, 180) => &[60, 30],
        (1920, 1080) | (2560, 1440) => &[60, 30, 90, 120, 144, 240],
        (3840, 2160) => &[60, 30, 90, 120, 144],
        (2560, 1600) | (2880, 1800) | (3440, 1440) => &[60, 120, 144],
        _ => &[],
    }
}

pub fn bitrate_for_rate(width: u32, fps: u32) -> u32 {
    let base: u64 = match width {
        3840 => 45_000_000,
        3440 => 34_000_000,
        2880 => 32_000_000,
        2560 => 28_000_000,
        1920 => 18_000_000,
        _ => 800_000,
    };
    (base * u64::from(fps.max(60)) / 60).min(u64::from(MAX_BITRATE)) as u32
}
