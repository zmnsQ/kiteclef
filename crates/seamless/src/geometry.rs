use crate::{Bounds, ControlError};
use serde::{Deserialize, Serialize};

/// Actual rendered content rectangle inside the local window, in local points/DIPs.
/// Its origin accounts for the title bar, padding and any letterboxing.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Viewport {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct MappedPoint {
    /// Offset from the frame's top-left in remote native desktop units.
    pub window_x: u32,
    pub window_y: u32,
    pub screen_x: i32,
    pub screen_y: i32,
    /// Position in the specific captured image, including Retina scaling.
    pub pixel_x: u32,
    pub pixel_y: u32,
}

/// The right and bottom edges are excluded. Never clamp an outside click onto a window.
pub fn map_point(
    view: Viewport,
    x: f64,
    y: f64,
    remote: Bounds,
    image_width: u32,
    image_height: u32,
) -> Result<MappedPoint, ControlError> {
    if ![view.x, view.y, view.w, view.h, x, y]
        .into_iter()
        .all(f64::is_finite)
        || view.w <= 0.0
        || view.h <= 0.0
        || remote.w == 0
        || remote.h == 0
        || image_width == 0
        || image_height == 0
    {
        return Err(ControlError::InvalidGeometry);
    }
    let (dx, dy) = (x - view.x, y - view.y);
    if !(0.0..view.w).contains(&dx) || !(0.0..view.h).contains(&dy) {
        return Err(ControlError::OutsideWindow);
    }
    // Only round already accepted points, including those within one ULP of the edge.
    let coordinate = |delta: f64, extent: f64, units: u32| {
        ((delta / extent * f64::from(units)).floor() as u32).min(units - 1)
    };
    let window_x = coordinate(dx, view.w, remote.w);
    let window_y = coordinate(dy, view.h, remote.h);
    let global = |origin: i32, offset: u32| {
        i32::try_from(i64::from(origin) + i64::from(offset))
            .map_err(|_| ControlError::InvalidGeometry)
    };
    Ok(MappedPoint {
        window_x,
        window_y,
        screen_x: global(remote.x, window_x)?,
        screen_y: global(remote.y, window_y)?,
        pixel_x: coordinate(dx, view.w, image_width),
        pixel_y: coordinate(dy, view.h, image_height),
    })
}
