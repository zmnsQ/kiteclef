#include "tray_icon.h"

#include <shellapi.h>
#include <flutter/standard_method_codec.h>
#include <string>

#include "resource.h"

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
constexpr UINT kCallback = WM_APP + 59;
constexpr wchar_t kPrefs[] = L"Software\\Kiteclef\\Desktop";
constexpr wchar_t kClose[] = L"CloseToTray";
bool Flag(const Map& map, const char* key) {
  const auto it = map.find(Value(key));
  const auto* value = it == map.end() ? nullptr : std::get_if<bool>(&it->second);
  return value && *value;
}
NOTIFYICONDATAW IconData(HWND window) {
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = IDI_APP_ICON;
  return data;
}
bool OpenHttps(HWND window, const std::string& url) {
  if (url.rfind("https://", 0) != 0 || url.size() <= 8 || url.size() > 8192 ||
      url.find_first_of(" \t\r\n\\\"") != std::string::npos ||
      url.find('\0') != std::string::npos) return false;
  const auto authority = url.substr(8, url.find_first_of("/?#", 8) - 8);
  if (authority.empty() || authority.find('@') != std::string::npos) return false;
  const int bytes = static_cast<int>(url.size());
  std::wstring wide(url.size(), L'\0');
  const int chars = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, url.data(),
                                         bytes, wide.data(), bytes);
  if (!chars) return false;
  wide.resize(chars);
  return reinterpret_cast<INT_PTR>(ShellExecuteW(window, L"open", wide.c_str(),
         nullptr, nullptr, SW_SHOWNORMAL)) > 32;
}
}  // namespace

TrayIcon::TrayIcon(flutter::BinaryMessenger* messenger, HWND window)
    : window_(window), channel_(messenger, "dev.remotedesktop/tray",
        &flutter::StandardMethodCodec::GetInstance()),
      taskbar_created_(RegisterWindowMessageW(L"TaskbarCreated")) {
  DWORD pref = 1;
  DWORD bytes = sizeof(pref);
  if (RegGetValueW(HKEY_CURRENT_USER, kPrefs, kClose, RRF_RT_REG_DWORD,
                   nullptr, &pref, &bytes) == ERROR_SUCCESS) close_to_tray_ = pref != 0;
  Install();
  channel_.SetMethodCallHandler([this](const auto& call, auto result) {
    const auto* args = call.arguments();
    if (call.method_name() == "getCloseToTray") {
      result->Success(Value(close_to_tray_));
    } else if (call.method_name() == "setCloseToTray") {
      const auto* enabled = args ? std::get_if<bool>(args) : nullptr;
      if (!enabled) { result->Error("ARGUMENT", "Expected boolean"); return; }
      const DWORD pref_value = *enabled ? 1u : 0u;
      if (RegSetKeyValueW(HKEY_CURRENT_USER, kPrefs, kClose, REG_DWORD,
                          &pref_value, sizeof(pref_value)) != ERROR_SUCCESS) {
        result->Error("PREFERENCE", "Could not save tray preference"); return;
      }
      close_to_tray_ = *enabled;
      result->Success(Value(close_to_tray_));
    } else if (call.method_name() == "sync") {
      const auto* map = args ? std::get_if<Map>(args) : nullptr;
      if (!map) { result->Error("ARGUMENT", "Expected state"); return; }
      online_ = Flag(*map, "online");
      incoming_ = Flag(*map, "incoming");
      can_toggle_ = Flag(*map, "canToggle");
      result->Success();
    } else if (call.method_name() == "openHttps") {
      const auto* url = args ? std::get_if<std::string>(args) : nullptr;
      if (!url || !OpenHttps(window_, *url)) { result->Error("OPEN", "Cannot open URL"); return; }
      result->Success();
    } else {
      result->NotImplemented();
    }
  });
}

void TrayIcon::Install() {
  auto data = IconData(window_);
  data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  data.uCallbackMessage = kCallback;
  data.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcscpy_s(data.szTip, L"筝序 · Kiteclef");
  installed_ = Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
}

TrayIcon::~TrayIcon() {
  channel_.SetMethodCallHandler(nullptr);
  auto data = IconData(window_);
  if (installed_) Shell_NotifyIconW(NIM_DELETE, &data);
}

void TrayIcon::Show() {
  ShowWindow(window_, IsIconic(window_) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(window_);
}

void TrayIcon::Menu() {
  HMENU menu = CreatePopupMenu();
  if (!menu) return;
  const wchar_t* status = !online_ ? L"筝序 · 离线" :
      (incoming_ ? L"筝序 · 在线（允许被控）" : L"筝序 · 仅主控");
  AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, status);
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, 1, L"显示主窗口");
  AppendMenuW(menu, MF_STRING | (incoming_ ? MF_CHECKED : MF_UNCHECKED) |
      (can_toggle_ ? MF_ENABLED : MF_GRAYED), 2, L"允许本机被控");
  AppendMenuW(menu, MF_STRING, 3, L"检查更新…");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, 4, L"退出筝序");
  POINT pt{};
  GetCursorPos(&pt);
  SetForegroundWindow(window_);
  const int selection = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON,
                                        pt.x, pt.y, 0, window_, nullptr);
  DestroyMenu(menu);
  PostMessageW(window_, WM_NULL, 0, 0);
  if (selection >= 1 && selection <= 3) Show();
  if (selection == 2 && can_toggle_) channel_.InvokeMethod("toggleIncoming", nullptr);
  if (selection == 3) channel_.InvokeMethod("checkUpdates", nullptr);
  if (selection == 4) {
    quitting_ = true;
    PostMessageW(window_, WM_CLOSE, 0, 0);
  }
}

bool TrayIcon::Handle(UINT message, LPARAM data) {
  if (taskbar_created_ != 0 && message == taskbar_created_) {
    Install();
    if (!installed_ && !IsWindowVisible(window_)) Show();
    return true;
  }
  if (message == WM_CLOSE && installed_ && close_to_tray_ && !quitting_) {
    ShowWindow(window_, SW_HIDE);
    return true;
  }
  if (message != kCallback) return false;
  if (data == WM_LBUTTONDBLCLK) Show();
  if (data == WM_RBUTTONUP || data == WM_CONTEXTMENU) Menu();
  return true;
}
