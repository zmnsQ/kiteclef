// Run in an interactive Windows session so Explorer owns a notification area.
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <cstdio>
#include <string>

#include "../windows/runner/tray_icon.h"

namespace {
using Value = flutter::EncodableValue;

class Messenger : public flutter::BinaryMessenger {
 public:
  void Send(const std::string&, const uint8_t*, size_t,
            flutter::BinaryReply) const override {}
  void SetMessageHandler(const std::string&, flutter::BinaryMessageHandler handler) override {
    receive_ = std::move(handler);
  }
  bool Preference(const char* method, bool arg, bool expected) {
    const auto& codec = flutter::StandardMethodCodec::GetInstance();
    auto bytes = codec.EncodeMethodCall(flutter::MethodCall<Value>(
        method, std::make_unique<Value>(arg)));
    bool matched = false;
    receive_(bytes->data(), bytes->size(), [&](const uint8_t* data, size_t size) {
      flutter::MethodResultFunctions<Value> reply([&](const Value* value) {
        matched = value && std::get<bool>(*value) == expected;
      }, nullptr, nullptr);
      codec.DecodeAndProcessResponseEnvelope(data, size, &reply);
    });
    return matched;
  }
 private:
  flutter::BinaryMessageHandler receive_;
};

bool Exercise(HWND window) {
  Messenger messenger;
  {
    TrayIcon tray(&messenger, window);
    if (!messenger.Preference("getCloseToTray", false, true)) { std::puts("default"); return false; }
    ShowWindow(window, SW_SHOW);
    if (!tray.Handle(WM_CLOSE, 0) || IsWindowVisible(window)) { std::puts("close did not hide"); return false; }
    tray.Handle(WM_APP + 59, WM_LBUTTONDBLCLK);
    if (!IsWindowVisible(window)) { std::puts("double click did not show"); return false; }
    if (!messenger.Preference("setCloseToTray", false, false)) { std::puts("preference write"); return false; }
  }
  TrayIcon restarted(&messenger, window);
  return messenger.Preference("getCloseToTray", true, false) && !restarted.Handle(WM_CLOSE, 0);
}
}  // namespace

int main() {
  const auto key = L"Software\\KiteclefTrayTest-" + std::to_wstring(GetCurrentProcessId());
  HKEY prefs{};
  DWORD disposition{};
  if (RegCreateKeyExW(HKEY_CURRENT_USER, key.c_str(), 0, nullptr, REG_OPTION_NON_VOLATILE,
      KEY_ALL_ACCESS, nullptr, &prefs, &disposition) != ERROR_SUCCESS ||
      disposition != REG_CREATED_NEW_KEY) return 1;
  if (RegOverridePredefKey(HKEY_CURRENT_USER, prefs) != ERROR_SUCCESS) return 2;
  HWND window = CreateWindowW(L"STATIC", L"Kiteclef tray test", WS_OVERLAPPEDWINDOW,
      CW_USEDEFAULT, CW_USEDEFAULT, 260, 100, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
  const bool ok = window && Exercise(window);
  if (window) DestroyWindow(window);
  RegOverridePredefKey(HKEY_CURRENT_USER, nullptr);
  RegCloseKey(prefs);
  RegDeleteTreeW(HKEY_CURRENT_USER, key.c_str());
  std::puts(ok ? "PASS close-to-tray, double-click restore, saved close-to-exit" : "FAIL tray lifecycle");
  return ok ? 0 : 3;
}
