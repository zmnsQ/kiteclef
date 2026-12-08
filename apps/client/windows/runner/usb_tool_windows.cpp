#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#ifndef WINVER
#define WINVER _WIN32_WINNT
#endif
#include "usb_tool_windows.h"

#include <windows.h>
#include <commctrl.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cstdint>
#include <map>
#include <string>
#include <utility>
#include <vector>

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using List = flutter::EncodableList;
using Channel = flutter::MethodChannel<Value>;
constexpr wchar_t kClass[] = L"KiteclefUsbToolWindow";
constexpr int kRefresh = 201, kShare = 202, kAct = 203, kRows = 204;

template <typename T>
const T* Get(const Map* map, const char* key) {
  if (!map) return nullptr;
  const auto it = map->find(Value(key));
  return it == map->end() ? nullptr : std::get_if<T>(&it->second);
}

int64_t Number(const Map* map, const char* key) {
  if (const auto* n = Get<int32_t>(map, key)) return *n;
  if (const auto* n = Get<int64_t>(map, key)) return *n;
  return 0;
}

bool Flag(const Map* map, const char* key) {
  const auto* b = Get<bool>(map, key);
  return b && *b;
}

std::wstring Label(const Map* map, const char* key, const wchar_t* fallback) {
  const auto* s = Get<std::string>(map, key);
  if (!s || s->empty() || s->size() > 4096) return fallback;
  std::wstring out(s->size(), L'\0');
  const auto len = static_cast<int>(s->size());
  const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s->data(),
                                       len, out.data(), len);
  if (size <= 0) return fallback;
  out.resize(size);
  for (auto& ch : out) if (ch < L' ') ch = L' ';
  return out;
}

bool IsInjected() {
  if (GetMessageExtraInfo() == 0x5244494e) return true;
  INPUT_MESSAGE_SOURCE source{};
  return GetCurrentInputMessageSource(&source) &&
         source.originId == IMO_INJECTED;
}
bool IsInput(UINT msg) {
  return (msg >= WM_KEYFIRST && msg <= WM_KEYLAST) ||
         (msg >= WM_MOUSEFIRST && msg <= WM_MOUSELAST) ||
         (msg >= WM_POINTERUPDATE && msg <= WM_POINTERLEAVE);
}
LRESULT CALLBACK LocalControl(HWND hwnd, UINT msg, WPARAM w, LPARAM l,
                              UINT_PTR tag, DWORD_PTR) {
  if (IsInput(msg) && IsInjected()) return 0;
  if (msg == WM_KEYDOWN && w == VK_TAB) {
    if (HWND next = GetNextDlgTabItem(GetParent(hwnd), hwnd,
                                    GetKeyState(VK_SHIFT) < 0)) SetFocus(next);
    return 0;
  }
  if (msg == WM_NCDESTROY) RemoveWindowSubclass(hwnd, LocalControl, tag);
  return DefSubclassProc(hwnd, msg, w, l);
}
}  // namespace

class UsbToolWindows::Impl {
 public:
  explicit Impl(flutter::BinaryMessenger* messenger)
      : channel_(messenger, "dev.remotedesktop/windows-usb-tool",
                 &flutter::StandardMethodCodec::GetInstance()) {
    channel_.SetMethodCallHandler([this](const auto& call, auto response) {
      const auto* args = call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
      const int64_t id = Number(args, "id");
      const auto& method = call.method_name();
      if (method == "open") {
        response->Success(Value(id > 0 && Open(id, Label(args, "title", L"USB 工具"))));
        return;
      }
      auto found = panels_.find(id);
      if (method == "focus") {
        if (found != panels_.end()) Focus(found->second->window);
      } else if (method == "update") {
        if (found != panels_.end()) found->second->Render(args);
      } else if (method == "hide") {
        if (found != panels_.end()) {
          found->second->notify_close = false;
          if (found->second->window) DestroyWindow(found->second->window);
        }
      } else {
        response->NotImplemented();
        return;
      }
      response->Success();
    });
  }

  ~Impl() {
    channel_.SetMethodCallHandler(nullptr);
    while (!panels_.empty()) {
      auto first = panels_.begin();
      first->second->notify_close = false;
      if (first->second->window) DestroyWindow(first->second->window);
      else panels_.erase(first);
    }
  }

 private:
  struct Row { std::wstring label; std::wstring button; bool enabled; };
  struct Panel {
    Impl* owner;
    int64_t id;
    int64_t revision = 0;
    bool notify_close = true;
    HWND window = nullptr, status = nullptr, rows = nullptr;
    HWND refresh = nullptr, share = nullptr, action = nullptr;
    std::vector<Row> items;

    HWND Control(const wchar_t* type, const wchar_t* text, DWORD style, int control_id = 0) {
      HWND control = CreateWindowExW(0, type, text, WS_CHILD | WS_VISIBLE | style,
          0, 0, 0, 0, window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(control_id)),
          GetModuleHandleW(nullptr), nullptr);
      if (control) {
        SendMessageW(control, WM_SETFONT,
            reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
        if (style & WS_TABSTOP) SetWindowSubclass(control, LocalControl, 1, 0);
      }
      return control;
    }

    void Layout() {
      RECT rect{};
      GetClientRect(window, &rect);
      int width = std::max<int>(100, rect.right - 24);
      int buttons = std::max<int>(60, (width - 16) / 3);
      MoveWindow(status, 12, 12, width, 30, TRUE);
      MoveWindow(rows, 12, 48, width, std::max<int>(36, rect.bottom - 100), TRUE);
      const int y = std::max<int>(84, rect.bottom - 44);
      MoveWindow(refresh, 12, y, buttons, 28, TRUE);
      MoveWindow(share, 20 + buttons, y, buttons, 28, TRUE);
      MoveWindow(action, 28 + buttons * 2, y, buttons, 28, TRUE);
    }

    bool MakeControls() {
      status = Control(L"STATIC", L"正在连接 USB · 不启动远程画面", SS_LEFT);
      rows = Control(L"LISTBOX", L"", WS_TABSTOP | WS_BORDER | WS_VSCROLL |
                        LBS_NOTIFY | LBS_NOINTEGRALHEIGHT, kRows);
      refresh = Control(L"BUTTON", L"刷新外设", WS_TABSTOP | BS_PUSHBUTTON, kRefresh);
      share = Control(L"BUTTON", L"向对端展示目录", WS_TABSTOP | BS_PUSHBUTTON, kShare);
      action = Control(L"BUTTON", L"请选择设备", WS_TABSTOP | BS_PUSHBUTTON, kAct);
      if (!status || !rows || !refresh || !share || !action) return false;
      EnableWindow(share, FALSE);
      EnableWindow(action, FALSE);
      Layout();
      return true;
    }

    int Selection() const {
      return static_cast<int>(SendMessageW(rows, LB_GETCURSEL, 0, 0));
    }
    void SyncButton() {
      const int i = Selection();
      const bool valid = i >= 0 && static_cast<size_t>(i) < items.size();
      SetWindowTextW(action, valid ? items[i].button.c_str() : L"请选择设备");
      EnableWindow(action, valid && items[i].enabled);
    }
    void Render(const Map* state) {
      const int64_t next = Number(state, "revision");
      if (next < revision) return;
      SetWindowTextW(status, Label(state, "status", L"").c_str());
      SetWindowTextW(share, Label(state, "toggle", L"向对端展示目录").c_str());
      EnableWindow(share, Flag(state, "available"));
      const auto* list = Get<List>(state, "rows");
      std::vector<Row> replacement;
      if (list) {
        for (const auto& value : *list) {
          if (replacement.size() >= 256) break;
          const auto* row = std::get_if<Map>(&value);
          replacement.push_back({Label(row, "label", L"USB 设备"),
                                 Label(row, "button", L"不可操作"),
                                 Flag(row, "enabled")});
        }
      }
      bool same_labels = items.size() == replacement.size();
      for (size_t i = 0; same_labels && i < items.size(); ++i)
        same_labels = items[i].label == replacement[i].label;
      // A refresh that changes the device identity must never leave an action
      // armed at an old index, even if the two devices have identical labels.
      if (!same_labels || revision != next) {
        SendMessageW(rows, LB_RESETCONTENT, 0, 0);
        for (size_t i = 0; i < replacement.size(); ++i) {
          const auto inserted = SendMessageW(rows, LB_ADDSTRING, 0,
              reinterpret_cast<LPARAM>(replacement[i].label.c_str()));
          if (inserted != static_cast<LRESULT>(i)) {
            SendMessageW(rows, LB_RESETCONTENT, 0, 0);
            replacement.clear();
            break;
          }
        }
      }
      revision = next;
      items = std::move(replacement);
      SyncButton();
    }
    void Action(const char* name, int row = -1) {
      owner->Emit(name, id, revision, row);
    }
  };

  Channel channel_;
  std::map<int64_t, std::unique_ptr<Panel>> panels_;

  static void Focus(HWND hwnd) {
    ShowWindow(hwnd, IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(hwnd);
  }
  bool Open(int64_t id, const std::wstring& title) {
    if (const auto existing = panels_.find(id); existing != panels_.end()) {
      Focus(existing->second->window);
      return true;
    }
    if (panels_.size() >= 16) return false;
    HINSTANCE instance = GetModuleHandleW(nullptr);
    WNDCLASSW cls{};
    cls.hInstance = instance;
    cls.lpfnWndProc = Proc;
    cls.lpszClassName = kClass;
    cls.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    cls.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
    auto panel = std::make_unique<Panel>();
    panel->owner = this;
    panel->id = id;
    const HWND window = CreateWindowExW(0, kClass, title.c_str(), WS_OVERLAPPEDWINDOW,
        CW_USEDEFAULT, CW_USEDEFAULT, 700, 510, nullptr, nullptr, instance, panel.get());
    if (!window) return false;
    panels_.emplace(id, std::move(panel));
    Focus(window);
    return true;
  }
  void Emit(const char* name, int64_t id, int64_t revision, int row) {
    channel_.InvokeMethod(name, std::make_unique<Value>(Map{
        {Value("id"), Value(id)}, {Value("revision"), Value(revision)},
        {Value("row"), Value(static_cast<int32_t>(row))}}));
  }
  void Closed(int64_t id, bool notify) {
    panels_.erase(id);
    if (notify) Emit("closed", id, 0, -1);
  }
  static LRESULT CALLBACK Proc(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
    if (msg == WM_NCCREATE) {
      auto* create = reinterpret_cast<CREATESTRUCTW*>(l);
      auto* panel = static_cast<Panel*>(create->lpCreateParams);
      panel->window = hwnd;
      SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(panel));
    }
    auto* panel = reinterpret_cast<Panel*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (!panel) return DefWindowProcW(hwnd, msg, w, l);
    if (IsInput(msg) && IsInjected()) return 0;
    switch (msg) {
      case WM_CREATE:
        return panel->MakeControls() ? 0 : -1;
      case WM_SIZE:
        panel->Layout();
        return 0;
      case WM_COMMAND:
        if (IsInjected()) return 0;
        switch (LOWORD(w)) {
          case kRows:
            if (HIWORD(w) == LBN_SELCHANGE) panel->SyncButton();
            return 0;
          case kRefresh: panel->Action("refresh"); return 0;
          case kShare: panel->Action("toggle"); return 0;
          case kAct: {
            const int i = panel->Selection();
            if (i >= 0 && static_cast<size_t>(i) < panel->items.size() &&
                panel->items[i].enabled) panel->Action("act", i);
            return 0;
          }
        }
        break;
      case WM_NCDESTROY: {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        auto* owner = panel->owner;
        const int64_t id = panel->id;
        const bool notify = panel->notify_close;
        if (owner->panels_.find(id) != owner->panels_.end()) owner->Closed(id, notify);
        return DefWindowProcW(hwnd, msg, w, l);
      }
    }
    return DefWindowProcW(hwnd, msg, w, l);
  }
};

UsbToolWindows::UsbToolWindows(flutter::BinaryMessenger* messenger)
    : impl_(std::make_unique<Impl>(messenger)) {}
UsbToolWindows::~UsbToolWindows() = default;
