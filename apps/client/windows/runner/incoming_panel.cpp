// The desktop runner supports Windows 10 and newer.
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#ifndef WINVER
#define WINVER _WIN32_WINNT
#endif
#include "incoming_panel.h"

#include <commctrl.h>
#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <cwchar>
#include <set>
#include <string>

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using Channel = flutter::MethodChannel<Value>;
using Reply = flutter::MethodResultFunctions<Value>;
constexpr wchar_t kClass[] = L"KiteclefIncomingPanel";
constexpr int kFold = 101, kEnd = 102, kTitle = 103, kTime = 104,
              kActivity = 105, kFeedback = 106, kFirstControl = 200;
struct Control {
  const char* key;
  const wchar_t* label;
};
constexpr std::array<Control, 7> kControls{{
    {"input", L"允许操作键盘与鼠标"},
    {"clipboard", L"共享剪贴板"},
    {"file", L"传输文件"},
    {"mic", L"接收对端麦克风"},
    {"privacy", L"防窥遮罩"},
    {"mute", L"本机静音"},
    {"input_lock", L"临时锁定本机键鼠"},
}};
const Value* Field(const Map* data, const char* key) {
  if (!data) return nullptr;
  auto it = data->find(Value(key));
  return it == data->end() ? nullptr : &it->second;
}
template <class T>
const T* Get(const Map* data, const char* key) {
  auto value = Field(data, key);
  return value ? std::get_if<T>(value) : nullptr;
}
bool Flag(const Map* data, const char* key) {
  auto b = Get<bool>(data, key);
  return b && *b;
}
int64_t Number(const Map* data, const char* key) {
  if (auto i = Get<int32_t>(data, key)) return *i;
  if (auto i = Get<int64_t>(data, key)) return *i;
  return 0;
}
std::wstring Label(const Map* data, const char* key, const wchar_t* fallback) {
  auto s = Get<std::string>(data, key);
  if (!s || s->empty() || s->size() > 4096) return fallback;
  int len = static_cast<int>(s->size());
  std::wstring out(s->size(), L'\0');
  int used = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s->data(), len,
                                 out.data(), len);
  if (used <= 0) return fallback;
  out.resize(used);
  for (auto& ch : out)
    if (ch < L' ') ch = L' ';
  return out;
}
bool InjectedInput() {
  if (GetMessageExtraInfo() == 0x5244494e) return true;
  INPUT_MESSAGE_SOURCE source{};
  return GetCurrentInputMessageSource(&source) &&
         source.originId == IMO_INJECTED;
}
bool InputMessage(UINT msg) {
  return (msg >= WM_KEYFIRST && msg <= WM_KEYLAST) ||
         (msg >= WM_MOUSEFIRST && msg <= WM_MOUSELAST) ||
         (msg >= WM_POINTERUPDATE && msg <= WM_POINTERLEAVE);
}
LRESULT CALLBACK ButtonProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp,
                            UINT_PTR subclass, DWORD_PTR) {
  if (InputMessage(msg) && InjectedInput()) return 0;
  if (msg == WM_KEYDOWN && wp == VK_TAB) {
    HWND next =
        GetNextDlgTabItem(GetParent(hwnd), hwnd, GetKeyState(VK_SHIFT) < 0);
    if (next) SetFocus(next);
    return 0;
  }
  if (msg == WM_KEYDOWN && wp == VK_ESCAPE) {
    SendMessageW(GetParent(hwnd), WM_CLOSE, 0, 0);
    return 0;
  }
  if (msg == WM_KEYDOWN && wp == VK_RETURN) {
    if (!(lp & (1L << 30))) SendMessageW(hwnd, BM_CLICK, 0, 0);
    return 0;
  }
  if (msg == WM_NCDESTROY) RemoveWindowSubclass(hwnd, ButtonProc, subclass);
  return DefSubclassProc(hwnd, msg, wp, lp);
}
}  // namespace

class IncomingPanel::Impl : public std::enable_shared_from_this<Impl> {
 public:
  Impl(flutter::BinaryMessenger* messenger, HWND main_window)
      : main_(main_window),
        channel_(messenger, "dev.remotedesktop/incoming-panel",
                 &flutter::StandardMethodCodec::GetInstance()) {
    channel_.SetMethodCallHandler([this](const auto& call, auto reply) {
      const auto* args =
          call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
      const auto& method = call.method_name();
      bool ok = false;
      if (method == "show" || method == "update") {
        const auto* id = Get<std::string>(args, "sid");
        if (id && !id->empty() && Number(args, "generation") > 0) {
          if (method == "show" && !Matches(args)) Close();
          if ((method == "show" || Matches(args)) && (window_ || Create())) {
            state_ = *args;
            Render();
            ok = true;
          }
        }
      } else if (method == "hide") {
        if (Matches(args)) Close();
        ok = true;
      } else if (method == "expand") {
        if (Matches(args)) {
          expanded_ = true;
          Render();
          SetForegroundWindow(window_);
          SetFocus(Item(kFold));
          ok = true;
        }
      } else {
        reply->NotImplemented();
        return;
      }
      reply->Success(Value(ok));
    });
  }
  ~Impl() {
    channel_.SetMethodCallHandler(nullptr);
    Close();
    UnregisterClassW(kClass, GetModuleHandleW(nullptr));
  }

 private:
  HWND main_;
  Channel channel_;
  HWND window_ = nullptr;
  HFONT font_ = nullptr;
  UINT dpi_ = 0;
  Map state_;
  bool expanded_ = false;
  ULONGLONG confirm_until_ = 0;
  uint64_t epoch_ = 0;
  std::set<std::string> pending_;
  std::wstring feedback_;

  bool Matches(const Map* args) const {
    const auto* id = Get<std::string>(args, "sid");
    const auto* current = Get<std::string>(&state_, "sid");
    return window_ && id && current && *id == *current &&
           Number(args, "generation") == Number(&state_, "generation");
  }
  HWND Item(int id) const { return GetDlgItem(window_, id); }
  const Map* ControlState(const char* key) const {
    return Get<Map>(Get<Map>(&state_, "controls"), key);
  }
  void Close() {
    ++epoch_;
    if (window_) {
      KillTimer(window_, 1);
      DestroyWindow(window_);
      window_ = nullptr;
    }
    if (font_) {
      DeleteObject(font_);
      font_ = nullptr;
    }
    dpi_ = 0;
    state_.clear();
    pending_.clear();
    feedback_.clear();
    expanded_ = false;
    confirm_until_ = 0;
  }
  static LRESULT CALLBACK Proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_NCCREATE) {
      auto* create = reinterpret_cast<CREATESTRUCTW*>(lp);
      SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                        reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    auto* self =
        reinterpret_cast<Impl*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (!self || !self->window_) return DefWindowProcW(hwnd, msg, wp, lp);
    switch (msg) {
      case WM_COMMAND:
        if (HIWORD(wp) == BN_CLICKED && lp && !InjectedInput())
          self->Click(LOWORD(wp));
        return 0;
      case WM_TIMER:
        if (self->confirm_until_ && GetTickCount64() > self->confirm_until_) {
          self->confirm_until_ = 0;
          self->Render();
        } else {
          self->UpdateTime();
        }
        return 0;
      case WM_DISPLAYCHANGE:
      case WM_SETTINGCHANGE:
      case WM_DPICHANGED:
        if (!self->state_.empty()) self->Render();
        return 0;
      case WM_CLOSE:
        self->expanded_ = false;
        self->confirm_until_ = 0;
        self->Render();
        SetFocus(self->Item(kFold));
        return 0;
      case WM_CTLCOLORSTATIC:
        SetBkMode(reinterpret_cast<HDC>(wp), TRANSPARENT);
        SetTextColor(reinterpret_cast<HDC>(wp), GetSysColor(COLOR_WINDOWTEXT));
        return reinterpret_cast<LRESULT>(GetSysColorBrush(COLOR_WINDOW));
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
  }
  bool Create() {
    HINSTANCE instance = GetModuleHandleW(nullptr);
    WNDCLASSW wc{};
    wc.lpfnWndProc = Proc;
    wc.hInstance = instance;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = GetSysColorBrush(COLOR_WINDOW);
    wc.lpszClassName = kClass;
    if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
      return false;
    // Deliberately unowned: Windows hides owned popups when their owner is
    // minimized.
    window_ =
        CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW, kClass, L"来访控制",
                        WS_POPUP | WS_BORDER | WS_CLIPCHILDREN, 0, 0, 1, 1,
                        nullptr, nullptr, instance, this);
    if (!window_) return false;
    auto add = [&](int id, bool button, const wchar_t* title, DWORD style) {
      HWND child = CreateWindowExW(
          0, button ? L"BUTTON" : L"STATIC", title,
          WS_CHILD | style | (button ? WS_TABSTOP : 0), 0, 0, 1, 1, window_,
          reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), instance, nullptr);
      return child && (!button || SetWindowSubclass(child, ButtonProc, 1, 0));
    };
    bool ok = add(kTitle, false, L"", SS_ENDELLIPSIS | SS_NOPREFIX) &&
              add(kTime, false, L"", SS_NOPREFIX) &&
              add(kFold, true, L"展开", BS_PUSHBUTTON) &&
              add(kEnd, true, L"断开", BS_PUSHBUTTON) &&
              add(kActivity, false, L"", SS_ENDELLIPSIS | SS_NOPREFIX) &&
              add(kFeedback, false, L"", SS_ENDELLIPSIS | SS_NOPREFIX);
    for (int i = 0; ok && i < static_cast<int>(kControls.size()); ++i) {
      ok = add(kFirstControl + i, true, kControls[i].label,
               BS_CHECKBOX | BS_LEFT);
    }
    if (!ok || !SetTimer(window_, 1, 1000, nullptr)) {
      Close();
      return false;
    }
    return true;
  }
  void UpdateTime() {
    const auto now = std::chrono::duration_cast<std::chrono::milliseconds>(
                         std::chrono::system_clock::now().time_since_epoch())
                         .count();
    const auto start = Number(&state_, "started_at_ms");
    const auto seconds = start > 0 && now > start ? (now - start) / 1000 : 0;
    wchar_t clock[48]{};
    swprintf(clock, 48, L"%02lld:%02lld", static_cast<long long>(seconds / 60),
             static_cast<long long>(seconds % 60));
    const auto path = Label(&state_, "path", L"连接中");
    SetWindowTextW(Item(kTime), (path + L"  ·  " + clock).c_str());
  }
  void Render() {
    MONITORINFO monitor{};
    monitor.cbSize = sizeof(monitor);
    if (!GetMonitorInfoW(MonitorFromWindow(main_, MONITOR_DEFAULTTONEAREST),
                         &monitor))
      return;
    UINT dpi = GetDpiForWindow(main_);
    if (!dpi) dpi = 96;
    auto px = [dpi](int v) { return MulDiv(v, static_cast<int>(dpi), 96); };
    if (dpi_ != dpi) {
      HFONT next = CreateFontW(-px(14), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                               DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                               CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                               DEFAULT_PITCH | FF_DONTCARE, L"Segoe UI");
      if (next) {
        for (HWND child = GetWindow(window_, GW_CHILD); child;
             child = GetWindow(child, GW_HWNDNEXT)) {
          SendMessageW(child, WM_SETFONT, reinterpret_cast<WPARAM>(next), TRUE);
        }
        if (font_) DeleteObject(font_);
        font_ = next;
        dpi_ = dpi;
      }
    }
    auto place = [&](int id, int x, int y, int w, int h, bool visible = true) {
      SetWindowPos(Item(id), nullptr, px(x), px(y), px(w), px(h),
                   SWP_NOZORDER | SWP_NOACTIVATE |
                       (visible ? SWP_SHOWWINDOW : SWP_HIDEWINDOW));
    };
    const int width = expanded_ ? 328 : 294;
    const auto title =
        Label(&state_, "peer_name", L"远程设备") +
        (Flag(&state_, "ready") ? L" · 正在访问" : L" · 正在连接");
    SetWindowTextW(Item(kTitle), title.c_str());
    SetWindowTextW(Item(kFold), expanded_ ? L"收起" : L"展开");
    EnableWindow(Item(kEnd), !pending_.count("disconnect"));
    place(kTitle, 12, 7, width - 140, 20);
    UpdateTime();
    place(kTime, 12, 28, width - 140, 20);
    place(kFold, width - 122, 9, 52, 32);
    place(kEnd, width - 62, 9, 52, 32);
    int y = 54;
    auto activity = Label(&state_, "tool_activity", L"");
    SetWindowTextW(Item(kActivity), activity.c_str());
    place(kActivity, 12, y, width - 24, 20, expanded_ && !activity.empty());
    if (!activity.empty()) y += 24;
    for (int i = 0; i < static_cast<int>(kControls.size()); ++i) {
      const auto& row = kControls[i];
      const auto* control = ControlState(row.key);
      int id = kFirstControl + i;
      bool visible = expanded_ && control;
      place(id, 12, y, width - 24, 26, visible);
      if (!visible) continue;
      std::wstring label = row.label;
      if (std::string(row.key) == "mic") {
        label += L"  " +
                 std::to_wstring(
                     std::clamp<int64_t>(Number(&state_, "mic_level"), 0, 10)) +
                 L"/10";
      } else if (std::string(row.key) == "input_lock" && confirm_until_) {
        label = L"再次确认锁定（15 秒后自动解锁）";
      }
      SetWindowTextW(Item(id), label.c_str());
      SendMessageW(Item(id), BM_SETCHECK,
                   Flag(control, "enabled") ? BST_CHECKED : BST_UNCHECKED, 0);
      EnableWindow(Item(id),
                   Flag(control, "available") && !pending_.count(row.key));
      y += 29;
    }
    SetWindowTextW(Item(kFeedback), feedback_.c_str());
    place(kFeedback, 12, y, width - 24, 24, expanded_ && !feedback_.empty());
    if (!feedback_.empty()) y += 26;
    int w = px(width), h = px(expanded_ ? y + 8 : 53);
    const auto& r = monitor.rcWork;
    SetWindowPos(window_, HWND_TOPMOST,
                 std::max<LONG>(r.left, r.right - w - px(12)), r.top + px(10),
                 w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
  }
  void Click(int id) {
    if (state_.empty()) return;
    if (id == kFold) {
      expanded_ = !expanded_;
      confirm_until_ = 0;
      Render();
      return;
    }
    std::string action;
    bool enabled = false;
    if (id == kEnd) {
      action = "disconnect";
    } else {
      const int index = id - kFirstControl;
      if (!expanded_ || index < 0 ||
          index >= static_cast<int>(kControls.size()))
        return;
      action = kControls[index].key;
      auto ctrl = ControlState(action.c_str());
      if (!Flag(ctrl, "available")) return;
      enabled = !Flag(ctrl, "enabled");
      if (action == "input_lock" && enabled &&
          GetTickCount64() >= confirm_until_) {
        confirm_until_ = GetTickCount64() + 8000;
        Render();
        return;
      }
    }
    confirm_until_ = 0;
    if (!pending_.insert(action).second) return;
    Map args{{Value("sid"), *Field(&state_, "sid")},
             {Value("generation"), *Field(&state_, "generation")},
             {Value("action"), Value(action)}};
    if (action != "disconnect") args.emplace(Value("enabled"), Value(enabled));
    feedback_.clear();
    Render();
    auto done = [weak = weak_from_this(), session = epoch_,
                 action](const Value* result) {
      auto self = weak.lock();
      if (!self || self->epoch_ != session || !self->window_) return;
      self->pending_.erase(action);
      const Map* response = result ? std::get_if<Map>(result) : nullptr;
      if (!Flag(response, "ok")) {
        self->feedback_ = Label(response, "error", L"操作未完成，请重试");
        self->expanded_ = true;
      }
      auto updated = Get<Map>(response, "state");
      if (self->Matches(updated)) self->state_ = *updated;
      self->Render();
    };
    channel_.InvokeMethod(
        "action", std::make_unique<Value>(std::move(args)),
        std::make_unique<Reply>(
            done,
            [done](const auto&, const auto&, const auto*) { done(nullptr); },
            [done] { done(nullptr); }));
  }
};

IncomingPanel::IncomingPanel(flutter::BinaryMessenger* messenger,
                             HWND main_window)
    : impl_(std::make_shared<Impl>(messenger, main_window)) {}
IncomingPanel::~IncomingPanel() = default;
