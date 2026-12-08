#ifndef RUNNER_USB_TOOL_WINDOWS_H_
#define RUNNER_USB_TOOL_WINDOWS_H_

#include <flutter/binary_messenger.h>
#include <memory>

// Lives beside the main engine. The only operations sent to Dart are intents
// tied to the current native window ID and rendered list revision.
class UsbToolWindows {
 public:
  explicit UsbToolWindows(flutter::BinaryMessenger* messenger);
  ~UsbToolWindows();
  UsbToolWindows(const UsbToolWindows&) = delete;
  UsbToolWindows& operator=(const UsbToolWindows&) = delete;

 private:
  class Impl;
  std::unique_ptr<Impl> impl_;
};
#endif
