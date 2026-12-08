//! Pure geometry for the seamless client window.
//!
//! The Win32 window is frameless: its client area is the whole window, the
//! remote pixels are letterboxed inside it, and a click is normalized through
//! that same displayed rectangle. Keeping the arithmetic here (no Win32 types)
//! lets the DPI, negative-origin and hit-testing cases run as ordinary unit
//! tests on any host.

/// Grab edge in logical (96 DPI) pixels.
pub const EDGE_LOGICAL: i32 = 6;
/// The rectangle the remote image actually occupies inside the client area,
/// preserving aspect ratio and centering it (letterboxing when they differ).
pub fn fit_rect(client_w: i32, client_h: i32, image_w: i32, image_h: i32) -> (i32, i32, i32, i32) {
    if client_w <= 0 || client_h <= 0 || image_w <= 0 || image_h <= 0 {
        return (0, 0, client_w.max(0), client_h.max(0));
    }
    let scale = f64::from(client_w) / f64::from(image_w);
    let scale = scale.min(f64::from(client_h) / f64::from(image_h));
    let w = (f64::from(image_w) * scale).round() as i32;
    let h = (f64::from(image_h) * scale).round() as i32;
    ((client_w - w) / 2, (client_h - h) / 2, w, h)
}

/// Normalize a client point through the displayed image rectangle.
/// Returns `None` when the point is outside the image and clamping is off.
pub fn normalize(video: (i32, i32, i32, i32), x: i32, y: i32, clamp: bool) -> Option<(f64, f64)> {
    let (vx, vy, vw, vh) = video;
    if vw <= 0 || vh <= 0 {
        return None;
    }
    if !clamp && (x < vx || x >= vx + vw || y < vy || y >= vy + vh) {
        return None;
    }
    let nx = (f64::from(x - vx) / f64::from(vw)).clamp(0.0, 1.0);
    let ny = (f64::from(y - vy) / f64::from(vh)).clamp(0.0, 1.0);
    Some((nx, ny))
}

/// Where a point in the frameless window belongs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Hit {
    Left,
    Right,
    Top,
    Bottom,
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
    /// Unused letterbox space can be used to move a frameless window.
    Caption,
    Client,
}

/// Remote pixels always receive client input, even the hidden edge and title
/// area. Resize/move hit targets only occupy space not showing remote pixels.
pub fn hit_test(
    client_w: i32,
    client_h: i32,
    dpi: u32,
    video: (i32, i32, i32, i32),
    x: i32,
    y: i32,
) -> Hit {
    if x < 0 || y < 0 || x >= client_w || y >= client_h
        || normalize(video, x, y, false).is_some()
    {
        return Hit::Client;
    }
    let edge = (EDGE_LOGICAL * dpi.clamp(48, 480) as i32 / 96).max(1);
    let left = x < edge;
    let right = x >= client_w - edge;
    let top = y < edge;
    let bottom = y >= client_h - edge;
    match (left, right, top, bottom) {
        (true, _, true, _) => Hit::TopLeft,
        (_, true, true, _) => Hit::TopRight,
        (true, _, _, true) => Hit::BottomLeft,
        (_, true, _, true) => Hit::BottomRight,
        (true, _, _, _) => Hit::Left,
        (_, true, _, _) => Hit::Right,
        (_, _, true, _) => Hit::Top,
        (_, _, _, true) => Hit::Bottom,
        _ => Hit::Caption,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn video_rect_letterboxes_and_centers() {
        assert_eq!(fit_rect(1000, 500, 1000, 500), (0, 0, 1000, 500));
        assert_eq!(fit_rect(1000, 1000, 1000, 500), (0, 250, 1000, 500));
        assert_eq!(fit_rect(500, 1000, 1000, 500), (0, 375, 500, 250));
        assert_eq!(fit_rect(0, 0, 10, 10), (0, 0, 0, 0));
    }

    #[test]
    fn points_map_through_the_displayed_rect_at_every_dpi() {
        // The image is 1800x1280 but the 100% client is 900x640: the mapping
        // still uses the displayed rect, so a click in its center is (0.5,0.5).
        for (client, image) in [
            ((900, 640), (1800, 1280)),
            ((1125, 800), (1800, 1280)),
            ((1350, 960), (1800, 1280)),
            ((1800, 1280), (1800, 1280)),
        ] {
            let video = fit_rect(client.0, client.1, image.0, image.1);
            let (cx, cy) = (client.0 / 2, client.1 / 2);
            let (nx, ny) = normalize(video, cx, cy, false).unwrap();
            assert!((nx - 0.5).abs() < 0.01 && (ny - 0.5).abs() < 0.01);
            // The letterbox margins are outside the image.
            assert!(normalize(video, 0, 0, false).is_none() || video.0 == 0 && video.1 == 0);
            assert_eq!(normalize(video, 0, 0, true), Some((0.0, 0.0)));
        }
    }

    #[test]
    fn remote_title_buttons_and_content_edges_are_not_local_drag_zones() {
        for dpi in [96, 120, 144, 192] {
            let video = (0, 0, 900, 640);
            for (x, y) in [(2, 4), (450, 10), (898, 10), (898, 638), (450, 300)] {
                assert_eq!(hit_test(900, 640, dpi, video, x, y), Hit::Client);
            }
        }
    }

    #[test]
    fn only_unused_letterbox_space_can_move_or_resize_the_local_window() {
        let video = (0, 95, 900, 450);
        for dpi in [96, 120, 144, 192] {
            assert_eq!(hit_test(900, 640, dpi, video, 450, 25), Hit::Caption);
            assert_eq!(hit_test(900, 640, dpi, video, 2, 2), Hit::TopLeft);
            assert_eq!(hit_test(900, 640, dpi, video, 898, 2), Hit::TopRight);
            assert_eq!(hit_test(900, 640, dpi, video, 450, 638), Hit::Bottom);
            assert_eq!(hit_test(900, 640, dpi, video, 450, 95), Hit::Client);
            assert_eq!(hit_test(900, 640, dpi, video, 0, 400), Hit::Client);
        }
    }
}
