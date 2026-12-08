#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "win32_window.h"
#include "bgra_textures.h"

class IncomingPanel;
class WinAudio;
class TrayIcon;
class UsbToolWindows;

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<BgraTextures> bgra_textures_;
  std::unique_ptr<WinAudio> win_audio_;
  std::unique_ptr<TrayIcon> tray_;
  std::unique_ptr<IncomingPanel> incoming_panel_;
  std::unique_ptr<UsbToolWindows> usb_tool_windows_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
