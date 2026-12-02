#ifndef RUNNER_TRAY_ICON_H_
#define RUNNER_TRAY_ICON_H_

#include <windows.h>
#include <flutter/method_channel.h>
#include <flutter/encodable_value.h>

class TrayIcon {
 public:
  TrayIcon(flutter::BinaryMessenger* messenger, HWND window);
  ~TrayIcon();
  bool Handle(UINT message, LPARAM data);

 private:
  void Install();
  void Show();
  void Menu();
  HWND window_;
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  UINT taskbar_created_;
  bool installed_ = false;
  bool close_to_tray_ = true;
  bool quitting_ = false;
  bool online_ = false;
  bool incoming_ = false;
  bool can_toggle_ = false;
};

#endif  // RUNNER_TRAY_ICON_H_
