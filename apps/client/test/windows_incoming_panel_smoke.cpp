// A Windows desktop smoke test for the production HWND and method channel.
// Only sends button messages to the test's own windows; no input is injected.
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>

#include <chrono>
#include <cstdio>
#include <string>
#include <vector>

#include "../windows/runner/incoming_panel.h"

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
const auto& codec = flutter::StandardMethodCodec::GetInstance();

class Messenger : public flutter::BinaryMessenger {
 public:
  mutable flutter::BinaryReply pending;
  mutable std::vector<Map> actions;
  flutter::BinaryMessageHandler receive;

  void Send(const std::string&, const uint8_t* bytes, size_t count,
            flutter::BinaryReply reply) const override {
    auto call = codec.DecodeMethodCall(bytes, count);
    if (call && call->method_name() == "action") {
      actions.push_back(std::get<Map>(*call->arguments()));
      pending = std::move(reply);
    }
  }
  void SetMessageHandler(const std::string&,
                         flutter::BinaryMessageHandler handler) override {
    receive = std::move(handler);
  }
  bool Call(const char* name, Map args) {
    bool result = false;
    auto bytes = codec.EncodeMethodCall(flutter::MethodCall<Value>(
        name, std::make_unique<Value>(std::move(args))));
    receive(bytes->data(), bytes->size(), [&](const uint8_t* data, size_t len) {
      flutter::MethodResultFunctions<Value> response(
          [&](const Value* v) { result = v && std::get<bool>(*v); }, nullptr,
          nullptr);
      codec.DecodeAndProcessResponseEnvelope(data, len, &response);
    });
    return result;
  }
};
Map Visit(const char* sid) {
  using namespace std::chrono;
  auto started =
      duration_cast<milliseconds>(system_clock::now().time_since_epoch())
          .count();
  auto control = [](bool available) {
    return Value(Map{{Value("available"), Value(available)},
                     {Value("enabled"), Value(available)}});
  };
  return {{Value("sid"), Value(sid)},
          {Value("generation"), Value(1)},
          {Value("peer_name"), Value("Fixture")},
          {Value("path"), Value("LAN")},
          {Value("started_at_ms"), Value(static_cast<int64_t>(started))},
          {Value("ready"), Value(true)},
          {Value("controls"), Value(Map{{Value("input"), control(true)},
                                        {Value("file"), control(false)}})}};
}
HWND Panel() {
  HWND hwnd = nullptr;
  EnumThreadWindows(
      GetCurrentThreadId(),
      [](HWND w, LPARAM out) -> BOOL {
        wchar_t cls[64]{};
        GetClassNameW(w, cls, 64);
        if (wcscmp(cls, L"KiteclefIncomingPanel") != 0) return TRUE;
        *reinterpret_cast<HWND*>(out) = w;
        return FALSE;
      },
      reinterpret_cast<LPARAM>(&hwnd));
  return hwnd;
}
void Pump(DWORD ms) {
  const auto end = GetTickCount64() + ms;
  while (GetTickCount64() < end) {
    MSG msg{};
    while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }
    Sleep(10);
  }
}
std::wstring Caption(HWND hwnd) {
  wchar_t value[128]{};
  GetWindowTextW(hwnd, value, 128);
  return value;
}
}  // namespace

int main() {
  Messenger rpc;
  HWND main = CreateWindowExW(WS_EX_TOOLWINDOW, L"STATIC", L"Panel fixture",
                              WS_OVERLAPPEDWINDOW, 0, 0, 300, 200, nullptr,
                              nullptr, GetModuleHandleW(nullptr), nullptr);
  if (!main) return 1;
  {
    IncomingPanel bridge(&rpc, main);
    auto first = Visit("first"), next = Visit("next");
    if (!rpc.Call("show", first)) return 2;
    HWND panel = Panel();
    if (!panel || GetWindow(panel, GW_OWNER) ||
        !(GetWindowLongPtrW(panel, GWL_EXSTYLE) & WS_EX_TOPMOST))
      return 3;
    ShowWindow(main, SW_SHOWMINNOACTIVE);
    if (!IsIconic(main) || !IsWindowVisible(panel)) return 4;
    auto info = GetDlgItem(panel, 104);
    auto initial = Caption(info);
    Pump(2100);
    if (initial == Caption(info)) return 5;
    HWND expand = FindWindowExW(panel, nullptr, L"BUTTON", L"展开");
    if (!expand) return 6;
    SendMessageW(expand, BM_CLICK, 0, 0);
    HWND file = FindWindowExW(panel, nullptr, L"BUTTON", L"传输文件");
    HWND input =
        FindWindowExW(panel, nullptr, L"BUTTON", L"允许操作键盘与鼠标");
    if (!IsWindowVisible(file) || IsWindowEnabled(file) ||
        !IsWindowEnabled(input))
      return 7;
    // Posts only to this fixture button. The marker matches rd-platform's
    // SendInput events and must never change the host's permissions.
    const auto previous = SetMessageExtraInfo(0x5244494e);
    SendMessageW(input, BM_CLICK, 0, 0);
    SetMessageExtraInfo(previous);
    if (!rpc.actions.empty()) return 16;
    SendMessageW(input, BM_CLICK, 0, 0);
    if (rpc.actions.size() != 1 ||
        std::get<bool>(rpc.actions.back().at(Value("enabled"))))
      return 8;
    auto delayed = std::move(rpc.pending);
    if (!rpc.Call("show", next) || rpc.Call("update", first) ||
        rpc.Call("expand", first))
      return 9;
    rpc.Call("hide", first);
    panel = Panel();
    if (!panel || !IsWindowVisible(panel)) return 10;
    Value stale(
        Map{{Value("ok"), Value(false)}, {Value("error"), Value("stale")}});
    auto reply = codec.EncodeSuccessEnvelope(&stale);
    delayed(reply->data(), reply->size());
    if (!FindWindowExW(panel, nullptr, L"BUTTON", L"展开")) return 11;
    HWND end = FindWindowExW(panel, nullptr, L"BUTTON", L"断开");
    if (!IsIconic(main) || !IsWindowVisible(end)) return 12;
    SendMessageW(end, BM_CLICK, 0, 0);
    if (rpc.actions.size() != 2 ||
        std::get<std::string>(rpc.actions.back().at(Value("sid"))) != "next" ||
        std::get<std::string>(rpc.actions.back().at(Value("action"))) !=
            "disconnect")
      return 13;
    if (!rpc.Call("hide", next) || Panel()) return 14;
  }
  if (rpc.receive) return 15;
  // An engine reply may still arrive after the runner has been destroyed.
  auto late = codec.EncodeSuccessEnvelope();
  rpc.pending(late->data(), late->size());
  DestroyWindow(main);
  std::puts(
      "PASS minimized-main, unowned-topmost, timer, expand, signed controls, "
      "injected input refused, "
      "stale-session, disconnect, teardown");
  return 0;
}
