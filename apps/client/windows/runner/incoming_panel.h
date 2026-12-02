#ifndef RUNNER_INCOMING_PANEL_H_
#define RUNNER_INCOMING_PANEL_H_

#include <flutter/binary_messenger.h>
#include <windows.h>

#include <memory>

// The panel lives on the Flutter platform thread. Destroy it before the engine.
class IncomingPanel {
 public:
  IncomingPanel(flutter::BinaryMessenger* messenger, HWND main_window);
  ~IncomingPanel();
  IncomingPanel(const IncomingPanel&) = delete;
  IncomingPanel& operator=(const IncomingPanel&) = delete;

 private:
  class Impl;
  std::shared_ptr<Impl> impl_;
};

#endif  // RUNNER_INCOMING_PANEL_H_
