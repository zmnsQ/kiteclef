import CoreGraphics
import Foundation

enum RemoteCanvasLayout {
  /// NSScreen.visibleFrame and NSWindow.frame are both in global desktop points.
  static func frame(in visible: CGRect, chrome: CGSize, aspect: CGFloat) -> CGRect {
    let width = max(1, visible.width * 0.94 - chrome.width)
    let height = max(1, visible.height * 0.94 - chrome.height)
    let videoWidth = min(width, height * aspect)
    let size = CGSize(width: floor(videoWidth) + chrome.width,
                      height: floor(videoWidth / aspect) + chrome.height)
    return CGRect(x: floor(visible.midX - size.width / 2), y: floor(visible.midY - size.height / 2),
                  width: size.width, height: size.height)
  }
}
