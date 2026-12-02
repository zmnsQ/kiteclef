#include "win_video_pipe.h"

#include <aclapi.h>
#include <bcrypt.h>

#include <algorithm>
#include <array>
#include <cstring>
#include <mutex>
#include <system_error>
#include <thread>
#include <vector>

namespace {
class Handle {
 public:
  explicit Handle(HANDLE value = nullptr) : h(value) {}
  ~Handle() {
    if (h && h != INVALID_HANDLE_VALUE) CloseHandle(h);
  }
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;
  HANDLE h;
};

std::string Hex(const BYTE* bytes, size_t n) {
  const char digits[] = "0123456789abcdef";
  std::string text(2 * n, '0');
  for (size_t i = 0; i < n; ++i) {
    text[2 * i] = digits[bytes[i] >> 4];
    text[2 * i + 1] = digits[bytes[i] & 15];
  }
  return text;
}

HRESULT CreateLocalPipe(const std::string& path, HANDLE* result) {
  Handle token;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token.h))
    return HRESULT_FROM_WIN32(GetLastError());
  DWORD size = 0;
  GetTokenInformation(token.h, TokenUser, nullptr, 0, &size);
  std::vector<BYTE> storage(size);
  if (!size ||
      !GetTokenInformation(token.h, TokenUser, storage.data(), size, &size))
    return HRESULT_FROM_WIN32(GetLastError());
  auto* user = reinterpret_cast<TOKEN_USER*>(storage.data());
  EXPLICIT_ACCESSW rule{};
  rule.grfAccessPermissions = GENERIC_READ | GENERIC_WRITE;
  rule.grfAccessMode = SET_ACCESS;
  rule.Trustee.TrusteeForm = TRUSTEE_IS_SID;
  rule.Trustee.TrusteeType = TRUSTEE_IS_USER;
  rule.Trustee.ptstrName = static_cast<LPWSTR>(user->User.Sid);
  PACL acl = nullptr;
  DWORD error = SetEntriesInAclW(1, &rule, nullptr, &acl);
  if (error) return HRESULT_FROM_WIN32(error);
  SECURITY_DESCRIPTOR sd{};
  if (!InitializeSecurityDescriptor(&sd, SECURITY_DESCRIPTOR_REVISION) ||
      !SetSecurityDescriptorDacl(&sd, TRUE, acl, FALSE)) {
    error = GetLastError();
  } else {
    SECURITY_ATTRIBUTES sa{sizeof(sa), &sd, FALSE};
    std::wstring wide(path.begin(), path.end());
    *result = CreateNamedPipeW(wide.c_str(),
                               PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED |
                                   FILE_FLAG_FIRST_PIPE_INSTANCE,
                               PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT |
                                   PIPE_REJECT_REMOTE_CLIENTS,
                               1, 4096, 65536, 0, &sa);
    if (*result == INVALID_HANDLE_VALUE) error = GetLastError();
  }
  LocalFree(acl);
  return HRESULT_FROM_WIN32(error);
}

uint32_t ReadBE(const BYTE* b) {
  return (static_cast<uint32_t>(b[0]) << 24) |
         (static_cast<uint32_t>(b[1]) << 16) |
         (static_cast<uint32_t>(b[2]) << 8) | b[3];
}
}  // namespace

struct WinVideoPipe::State {
  Microsoft::WRL::ComPtr<ID3D11Device> device;
  Start start;
  Frame frame;
  End end;
  std::array<BYTE, 32> secret{};
  std::string token, path;
  bool hevc = false;
  Handle pipe, stop{CreateEventW(nullptr, TRUE, FALSE, nullptr)};
  Handle io{CreateEventW(nullptr, TRUE, FALSE, nullptr)};
  std::thread worker;
  std::mutex write_mutex;
  uint64_t active = 0;
  Handle wrote{CreateEventW(nullptr, TRUE, FALSE, nullptr)};
  OVERLAPPED write{};
  bool writing = false;
  std::array<BYTE, 9> ack{};

  DWORD Await(OVERLAPPED& op, DWORD timeout, DWORD* count) {
    HANDLE events[] = {stop.h, op.hEvent};
    const DWORD wait = WaitForMultipleObjects(2, events, FALSE, timeout);
    if (wait == WAIT_OBJECT_0 + 1)
      return GetOverlappedResult(pipe.h, &op, count, FALSE) ? ERROR_SUCCESS
                                                            : GetLastError();
    DWORD error =
        wait == WAIT_TIMEOUT ? ERROR_TIMEOUT : ERROR_OPERATION_ABORTED;
    CancelIoEx(pipe.h, &op);
    GetOverlappedResult(pipe.h, &op, count, TRUE);
    return error;
  }
  DWORD Transfer(BYTE* data, DWORD length, bool sending, DWORD timeout) {
    ULONGLONG deadline = GetTickCount64() + timeout;
    while (length) {
      if (WaitForSingleObject(stop.h, 0) == WAIT_OBJECT_0)
        return ERROR_OPERATION_ABORTED;
      OVERLAPPED op{};
      op.hEvent = io.h;
      ResetEvent(io.h);
      DWORD size = 0;
      BOOL done = sending ? WriteFile(pipe.h, data, length, &size, &op)
                          : ReadFile(pipe.h, data, length, &size, &op);
      if (!done) {
        DWORD error = GetLastError();
        if (error != ERROR_IO_PENDING) return error;
        ULONGLONG now = GetTickCount64();
        error =
            Await(op, now >= deadline ? 0 : static_cast<DWORD>(deadline - now),
                  &size);
        if (error) return error;
      }
      if (!size) return ERROR_BROKEN_PIPE;
      length -= size;
      data += size;
    }
    return ERROR_SUCCESS;
  }
  void ResetWriter() {
    std::lock_guard<std::mutex> lock(write_mutex);
    active = 0;
    if (writing) {
      CancelIoEx(pipe.h, &write);
      DWORD ignored = 0;
      GetOverlappedResult(pipe.h, &write, &ignored, TRUE);
      writing = false;
    }
  }
  void Ack(uint64_t generation, uint32_t pts, UINT w, UINT h) {
    std::lock_guard<std::mutex> lock(write_mutex);
    if (!active || generation != active) return;
    DWORD sent = 0;
    if (writing && !GetOverlappedResult(pipe.h, &write, &sent, FALSE) &&
        GetLastError() == ERROR_IO_INCOMPLETE)
      return;
    ack = {'P',
           static_cast<BYTE>(pts >> 24),
           static_cast<BYTE>(pts >> 16),
           static_cast<BYTE>(pts >> 8),
           static_cast<BYTE>(pts),
           static_cast<BYTE>(w >> 8),
           static_cast<BYTE>(w),
           static_cast<BYTE>(h >> 8),
           static_cast<BYTE>(h)};
    write = {};
    write.hEvent = wrote.h;
    ResetEvent(wrote.h);
    writing = !WriteFile(pipe.h, ack.data(), static_cast<DWORD>(ack.size()),
                         &sent, &write) &&
              GetLastError() == ERROR_IO_PENDING;
  }
  HRESULT Serve(uint64_t generation, bool* accepted) {
    BYTE hello[37]{};
    DWORD error = Transfer(hello, sizeof(hello), false, 3000);
    if (error) return HRESULT_FROM_WIN32(error);
    BYTE diff = 0;
    for (size_t i = 0; i < secret.size(); ++i) diff |= hello[4 + i] ^ secret[i];
    if (std::memcmp(hello, "RDM1", 4) || diff ||
        (hello[36] != 1 && hello[36] != 2) || (hello[36] == 2 && !hevc))
      return E_ACCESSDENIED;
    bool h265 = hello[36] == 2;
    bool renderer_available = true;
    std::unique_ptr<WinVideoDecoder> decoder;
    HRESULT hr = WinVideoDecoder::Open(
        device.Get(), h265,
        [this, generation, &renderer_available](WinVideoFrame f) {
          if (renderer_available) renderer_available = frame(generation, std::move(f));
        },
        &decoder);
    if (FAILED(hr)) return hr;
    BYTE ok[] = {'O', 'K', 'A', 'Y'};
    error = Transfer(ok, sizeof(ok), true, 3000);
    if (error) return HRESULT_FROM_WIN32(error);
    {
      std::lock_guard<std::mutex> lock(write_mutex);
      active = generation;
    }
    *accepted = true;
    start(generation, h265);
    std::vector<BYTE> au;
    while (true) {
      BYTE record[9]{};
      // An authenticated static desktop may have no fresh frames for minutes.
      // EOF/Stop immediately wakes the idle read; bound only partial records.
      error = Transfer(record, 1, false, INFINITE);
      if (!error) error = Transfer(record + 1, sizeof(record) - 1, false, 5000);
      if (error) return HRESULT_FROM_WIN32(error);
      const DWORD size = ReadBE(record);
      if (!size || size > 16 * 1024 * 1024 || record[8] > 1)
        return E_INVALIDARG;
      au.resize(size);
      error = Transfer(au.data(), size, false, 5000);
      if (error) return HRESULT_FROM_WIN32(error);
      hr = decoder->Push(au.data(), au.size(), ReadBE(record + 4),
                         record[8] != 0);
      if (FAILED(hr)) return hr;
      // The node observes EOF and can resume its H.264 software decoder. The
      // listener remains available to a subsequent authenticated connection.
      if (!renderer_available) return HRESULT_FROM_WIN32(ERROR_NOT_READY);
    }
  }
  void Listen() {
    uint64_t generation = 0;
    while (WaitForSingleObject(stop.h, 0) != WAIT_OBJECT_0) {
      OVERLAPPED op{};
      op.hEvent = io.h;
      ResetEvent(io.h);
      DWORD size = 0;
      DWORD e = ConnectNamedPipe(pipe.h, &op) ? ERROR_SUCCESS : GetLastError();
      if (e == ERROR_IO_PENDING) e = Await(op, INFINITE, &size);
      if (!e || e == ERROR_PIPE_CONNECTED) {
        bool accepted = false;
        const HRESULT hr = Serve(++generation, &accepted);
        ResetWriter();
        if (accepted) end(generation, hr);
      } else if (e != ERROR_NO_DATA) {
        break;
      }
      DisconnectNamedPipe(pipe.h);
    }
    SecureZeroMemory(secret.data(), secret.size());
  }
};

WinVideoPipe::WinVideoPipe(std::unique_ptr<State> state)
    : state_(std::move(state)) {}
WinVideoPipe::~WinVideoPipe() { Stop(); }
HRESULT WinVideoPipe::Open(ID3D11Device* device, Start start, Frame frame,
                           End end, std::unique_ptr<WinVideoPipe>* result) {
  auto s = std::make_unique<State>();
  if (!s->stop.h || !s->io.h || !s->wrote.h) return E_OUTOFMEMORY;
  s->device = device;
  s->start = std::move(start);
  s->frame = std::move(frame);
  s->end = std::move(end);
  HRESULT hr = WinVideoDecoder::Probe(device, false);
  if (FAILED(hr)) return hr;
  s->hevc = SUCCEEDED(WinVideoDecoder::Probe(device, true));
  std::array<BYTE, 16> name{};
  if (BCryptGenRandom(nullptr, s->secret.data(),
                      static_cast<ULONG>(s->secret.size()),
                      BCRYPT_USE_SYSTEM_PREFERRED_RNG) ||
      BCryptGenRandom(nullptr, name.data(), static_cast<ULONG>(name.size()),
                      BCRYPT_USE_SYSTEM_PREFERRED_RNG))
    return E_UNEXPECTED;
  s->path = R"(\\.\pipe\kiteclef-video-)" + Hex(name.data(), name.size());
  s->token = Hex(s->secret.data(), s->secret.size());
  hr = CreateLocalPipe(s->path, &s->pipe.h);
  if (FAILED(hr)) return hr;
  try {
    s->worker = std::thread(&State::Listen, s.get());
  } catch (const std::system_error&) {
    return E_OUTOFMEMORY;
  }
  result->reset(new WinVideoPipe(std::move(s)));
  return S_OK;
}
void WinVideoPipe::Stop() {
  if (!state_->worker.joinable()) return;
  SetEvent(state_->stop.h);
  state_->worker.join();
}
void WinVideoPipe::Presented(uint64_t generation, uint32_t pts, UINT w,
                             UINT h) {
  state_->Ack(generation, pts, w, h);
}
const std::string& WinVideoPipe::path() const { return state_->path; }
const std::string& WinVideoPipe::token() const { return state_->token; }
bool WinVideoPipe::hevc() const { return state_->hevc; }
