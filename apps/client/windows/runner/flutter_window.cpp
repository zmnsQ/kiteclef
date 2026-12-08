#include "flutter_window.h"

#include <optional>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "incoming_panel.h"
#include "tray_icon.h"
#include "usb_tool_windows.h"
#include "win_audio.h"

namespace {
constexpr wchar_t kRunKey[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kStartupItem[] = L"Kiteclef";
constexpr wchar_t kLegacyItem[] = L"RemoteDesktopClient";

bool StartupMatches(const wchar_t* entry, const std::wstring& command) {
  std::vector<wchar_t> value(32768);
  DWORD bytes = static_cast<DWORD>(value.size() * sizeof(wchar_t));
  return RegGetValueW(HKEY_CURRENT_USER, kRunKey, entry, RRF_RT_REG_SZ,
                      nullptr, value.data(), &bytes) == ERROR_SUCCESS &&
         CompareStringOrdinal(value.data(), -1, command.c_str(), -1, TRUE) == CSTR_EQUAL;
}

void RegisterProcessSecurity(flutter::BinaryMessenger* messenger) {
  using Value = flutter::EncodableValue;
  flutter::MethodChannel<Value> process_security(
      messenger, "dev.remotedesktop/process-security",
      &flutter::StandardMethodCodec::GetInstance());
  process_security.SetMethodCallHandler([](const auto& call, auto result) {
    if (call.method_name() != "isElevated") {
      result->NotImplemented();
      return;
    }
    if (call.arguments() && !call.arguments()->IsNull()) {
      result->Error("INVALID_ARGUMENT", "isElevated takes no arguments");
      return;
    }
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) {
      result->Error("TOKEN_QUERY_FAILED", "Could not open the current process token");
      return;
    }
    TOKEN_ELEVATION elevation{};
    DWORD returned = 0;
    const BOOL queried = GetTokenInformation(
        token, TokenElevation, &elevation, sizeof(elevation), &returned);
    CloseHandle(token);
    if (!queried || returned != sizeof(elevation)) {
      result->Error("TOKEN_QUERY_FAILED", "Could not read the current process elevation");
      return;
    }
    result->Success(Value(elevation.TokenIsElevated != 0));
  });
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  bgra_textures_ = std::make_unique<BgraTextures>(flutter_controller_->engine());
  win_audio_ = std::make_unique<WinAudio>(flutter_controller_->engine());
  incoming_panel_ = std::make_unique<IncomingPanel>(
      flutter_controller_->engine()->messenger(), GetHandle());
  tray_ = std::make_unique<TrayIcon>(flutter_controller_->engine()->messenger(), GetHandle());
  usb_tool_windows_ = std::make_unique<UsbToolWindows>(flutter_controller_->engine()->messenger());
  using Value = flutter::EncodableValue;
  using Map = flutter::EncodableMap;
  RegisterProcessSecurity(flutter_controller_->engine()->messenger());
  auto prefs = flutter::MethodChannel<Value>(
      flutter_controller_->engine()->messenger(), "dev.remotedesktop/preferences",
      &flutter::StandardMethodCodec::GetInstance());
  prefs.SetMethodCallHandler([this](const auto& call, auto result) {
    const auto* args = call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
    bool enabled = false;
    if (args) {
      auto found = args->find(Value("enabled"));
      if (found != args->end()) {
        if (auto v = std::get_if<bool>(&found->second)) enabled = *v;
      }
    }
    if (call.method_name() == "minimize") {
      ShowWindow(GetHandle(), SW_MINIMIZE);
      result->Success(); return;
    }
    if (call.method_name() == "preventSleep") {
      if (!SetThreadExecutionState(enabled ? ES_CONTINUOUS | ES_SYSTEM_REQUIRED : ES_CONTINUOUS)) {
        result->Error("POWER", "Could not update power request"); return;
      }
      result->Success(); return;
    }
    if (call.method_name() != "startupStatus" && call.method_name() != "setStartup") {
      result->NotImplemented(); return;
    }
    std::vector<wchar_t> buffer(32768);
    DWORD length = GetModuleFileNameW(nullptr, buffer.data(), static_cast<DWORD>(buffer.size()));
    if (!length || length >= buffer.size()) { result->Error("STARTUP", "Application path unavailable"); return; }
    std::wstring command = L"\"" + std::wstring(buffer.data(), length) + L"\"";
    const bool legacy = StartupMatches(kLegacyItem, command);
    if (call.method_name() == "setStartup") {
      LONG code = enabled
          ? RegSetKeyValueW(HKEY_CURRENT_USER, kRunKey, kStartupItem, REG_SZ, command.c_str(), static_cast<DWORD>((command.size()+1)*sizeof(wchar_t)))
          : RegDeleteKeyValueW(HKEY_CURRENT_USER, kRunKey, kStartupItem);
      if (code != ERROR_SUCCESS && !(code == ERROR_FILE_NOT_FOUND && !enabled)) {
        result->Error("STARTUP", "Could not update this user's startup item"); return;
      }
      if (legacy) {
        code = RegDeleteKeyValueW(HKEY_CURRENT_USER, kRunKey, kLegacyItem);
        if (code != ERROR_SUCCESS && code != ERROR_FILE_NOT_FOUND) {
          result->Error("STARTUP", "Could not remove the legacy startup item"); return;
        }
      }
    }
    const bool active = StartupMatches(kStartupItem, command) ||
                        (call.method_name() == "startupStatus" && legacy);
    result->Success(Value(Map{{Value("supported"), Value(true)}, {Value("enabled"), Value(active)}}));
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  usb_tool_windows_.reset();
  tray_.reset();
  incoming_panel_.reset();
  win_audio_.reset();
  bgra_textures_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (tray_ && tray_->Handle(message, lparam)) return 0;
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
