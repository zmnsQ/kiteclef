#include "win_audio_output.h"

#include <audioclient.h>
#include <mmdeviceapi.h>
#include <windows.h>
#include <wrl/client.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstring>
#include <mutex>
#include <thread>

namespace {
using Microsoft::WRL::ComPtr;
using Clock = std::chrono::steady_clock;
constexpr size_t kQueueFrames = 5760;  // 120 ms, also the longest Opus packet.

class Event {
 public:
  Event() : handle_(CreateEventW(nullptr, FALSE, FALSE, nullptr)) {}
  ~Event() {
    if (handle_) CloseHandle(handle_);
  }
  Event(const Event&) = delete;
  Event& operator=(const Event&) = delete;
  HANDLE get() const { return handle_; }

 private:
  HANDLE handle_;
};

struct Endpoint {
  ComPtr<IAudioClient> client;
  ComPtr<IAudioRenderClient> render;
  std::wstring id;
  UINT32 capacity = 0;
  bool started = false;
  int64_t submitted = 0;
  int64_t observed = 0;

  ~Endpoint() {
    if (started) client->Stop();
    if (client) client->Reset();
  }
};

HRESULT DefaultDevice(ComPtr<IMMDevice>& device, std::wstring& id) {
  ComPtr<IMMDeviceEnumerator> enumerator;
  HRESULT hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
                                CLSCTX_ALL, IID_PPV_ARGS(&enumerator));
  if (FAILED(hr)) return hr;
  hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device);
  if (FAILED(hr)) return hr;
  LPWSTR name = nullptr;
  hr = device->GetId(&name);
  if (SUCCEEDED(hr)) id.assign(name);
  CoTaskMemFree(name);
  return hr;
}

HRESULT Open(Endpoint& out, HANDLE ready) {
  ComPtr<IMMDevice> device;
  HRESULT hr = DefaultDevice(device, out.id);
  if (FAILED(hr)) return hr;
  hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                        reinterpret_cast<void**>(out.client.GetAddressOf()));
  if (FAILED(hr)) return hr;
  WAVEFORMATEX pcm{};
  pcm.wFormatTag = WAVE_FORMAT_PCM;
  pcm.nChannels = 1;
  pcm.nSamplesPerSec = 48000;
  pcm.wBitsPerSample = 16;
  pcm.nBlockAlign = 2;
  pcm.nAvgBytesPerSec = 96000;
  // Shared event mode uses the endpoint's default period. Windows handles
  // conversion to its mix sample rate, channel layout and sample format.
  const DWORD flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK |
                      AUDCLNT_STREAMFLAGS_NOPERSIST |
                      AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                      AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
  hr = out.client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 0, 0, &pcm,
                              nullptr);
  if (FAILED(hr)) return hr;
  hr = out.client->SetEventHandle(ready);
  if (FAILED(hr)) return hr;
  hr = out.client->GetBufferSize(&out.capacity);
  if (FAILED(hr)) return hr;
  return out.client->GetService(IID_PPV_ARGS(&out.render));
}
}  // namespace

struct WinAudioOutput::Worker {
  std::mutex mutex;
  Event update;
  bool exiting = false;
  uint64_t revision = 0;
  std::string stream;
  WinAudioStats stats;
  HRESULT startup_error = S_OK;
  std::array<int16_t, kQueueFrames> queue{};
  size_t head = 0;
  size_t count = 0;
  std::thread thread;

  Worker() : thread([this] { Run(); }) {}
  ~Worker() {
    {
      std::lock_guard<std::mutex> lock(mutex);
      exiting = true;
      if (update.get()) SetEvent(update.get());
    }
    thread.join();
  }
  void ResetLocked() {
    stats.dropped_frames += static_cast<int64_t>(count);
    head = count = 0;
    stats.running = false;
    stats.buffer_frames = 0;
    ++revision;
    if (update.get()) SetEvent(update.get());
  }
  void Append(const uint8_t* data, size_t frames) {
    const size_t drop = (std::max)(count + frames, kQueueFrames) - kQueueFrames;
    head = (head + drop) % kQueueFrames;
    count -= drop;
    stats.dropped_frames += static_cast<int64_t>(drop);
    stats.received_frames += static_cast<int64_t>(frames);
    const size_t tail = (head + count) % kQueueFrames;
    const size_t first = (std::min)(frames, kQueueFrames - tail);
    std::memcpy(queue.data() + tail, data, first * 2);
    std::memcpy(queue.data(), data + first * 2, (frames - first) * 2);
    count += frames;
    if (update.get()) SetEvent(update.get());
  }

  HRESULT Render(Endpoint& out, uint64_t epoch) {
    UINT32 padding = 0;
    HRESULT hr = out.client->GetCurrentPadding(&padding);
    if (FAILED(hr)) return hr;
    if (padding > out.capacity) return E_UNEXPECTED;
    const int64_t consumed = (std::max)(int64_t{0}, out.submitted - padding);
    std::lock_guard<std::mutex> lock(mutex);
    if (revision != epoch || exiting) return S_OK;
    stats.consumed_frames += consumed - out.observed;
    out.observed = consumed;
    stats.buffer_frames = out.capacity;
    const size_t frames =
        (std::min)(count, static_cast<size_t>(out.capacity - padding));
    if (!frames) return S_OK;
    BYTE* buffer = nullptr;
    hr = out.render->GetBuffer(static_cast<UINT32>(frames), &buffer);
    if (FAILED(hr)) return hr;
    const size_t first = (std::min)(frames, kQueueFrames - head);
    std::memcpy(buffer, queue.data() + head, first * 2);
    std::memcpy(buffer + first * 2, queue.data(), (frames - first) * 2);
    hr = out.render->ReleaseBuffer(static_cast<UINT32>(frames), 0);
    if (FAILED(hr)) return hr;
    head = (head + frames) % kQueueFrames;
    count -= frames;
    stats.submitted_frames += static_cast<int64_t>(frames);
    out.submitted += static_cast<int64_t>(frames);
    if (!out.started) {
      hr = out.client->Start();
      if (FAILED(hr)) return hr;
      stats.running = out.started = true;
    }
    stats.error = 0;
    return S_OK;
  }

  void Loop() {
    Event ready;
    if (!ready.get() || !update.get()) {
      std::lock_guard<std::mutex> lock(mutex);
      stats.error = startup_error = HRESULT_FROM_WIN32(ERROR_NOT_ENOUGH_MEMORY);
      return;
    }
    std::unique_ptr<Endpoint> out;
    uint64_t epoch = 0;
    auto retry = Clock::time_point::min();
    auto check_default = retry;
    HANDLE events[] = {update.get(), ready.get()};
    for (;;) {
      uint64_t current;
      bool enabled, has_input;
      {
        std::lock_guard<std::mutex> lock(mutex);
        if (exiting) break;
        current = revision;
        enabled = !stream.empty() && !stats.muted;
        has_input = count > 0;
      }
      if (epoch != current) {
        out.reset();
        epoch = current;
        retry = Clock::time_point::min();
      }
      const auto now = Clock::now();
      HRESULT hr = S_OK;
      if (out && now >= check_default) {
        ComPtr<IMMDevice> device;
        std::wstring id;
        hr = DefaultDevice(device, id);
        if (SUCCEEDED(hr) && out->id != id) {
          out.reset();
          std::lock_guard<std::mutex> lock(mutex);
          if (revision == epoch) {
            stats.running = false;
            stats.buffer_frames = 0;
          }
        }
        check_default = now + std::chrono::seconds(1);
      }
      // Open a fresh Viewer route while its first Opus packet is in flight.
      // Following a device failure retry only while there is audio to play.
      if (SUCCEEDED(hr) && enabled && !out && now >= retry &&
          (has_input || retry == Clock::time_point::min())) {
        out = std::make_unique<Endpoint>();
        hr = Open(*out, ready.get());
        check_default = now + std::chrono::seconds(1);
      }
      if (SUCCEEDED(hr) && out) hr = Render(*out, epoch);
      if (FAILED(hr)) {
        out.reset();
        retry = now + std::chrono::milliseconds(500);
        std::lock_guard<std::mutex> lock(mutex);
        if (revision == epoch) {
          stats.error = hr;
          stats.running = false;
          stats.buffer_frames = 0;
        }
      }
      // An idle or muted session sleeps until new data/control arrives. Retry
      // available data on invalidation even if the source paused meanwhile.
      const DWORD wait = out ? 1000 : (enabled && has_input ? 500 : INFINITE);
      WaitForMultipleObjects(2, events, FALSE, wait);
    }
  }

  void Run() {
    const HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(hr)) {
      std::lock_guard<std::mutex> lock(mutex);
      stats.error = startup_error = hr;
      return;
    }
    Loop();  // Release every audio COM interface in this apartment first.
    CoUninitialize();
  }
};

WinAudioOutput::WinAudioOutput() : worker_(std::make_unique<Worker>()) {}
WinAudioOutput::~WinAudioOutput() = default;

void WinAudioOutput::Start(const std::string& stream, bool muted) {
  std::lock_guard<std::mutex> lock(worker_->mutex);
  if (stream.empty() || worker_->stream == stream) return;
  worker_->ResetLocked();
  worker_->stream = stream;
  worker_->stats = {};
  worker_->stats.error = worker_->startup_error;
  worker_->stats.muted = muted;
}
void WinAudioOutput::Mute(const std::string& stream, bool muted) {
  std::lock_guard<std::mutex> lock(worker_->mutex);
  if (stream.empty() || worker_->stream != stream ||
      worker_->stats.muted == muted)
    return;
  worker_->stats.muted = muted;
  worker_->ResetLocked();
}
void WinAudioOutput::Stop(const std::string& stream) {
  std::lock_guard<std::mutex> lock(worker_->mutex);
  if (stream.empty() || worker_->stream != stream) return;
  worker_->stream.clear();
  worker_->ResetLocked();
}
void WinAudioOutput::Push(const std::string& stream, const uint8_t* data,
                          size_t size) {
  if (!data || !size || size % 2 || size > kQueueFrames * 2) return;
  std::lock_guard<std::mutex> lock(worker_->mutex);
  if (stream.empty() || worker_->stream != stream || worker_->stats.muted)
    return;
  worker_->Append(data, size / 2);
}
WinAudioStats WinAudioOutput::Stats(const std::string& stream) {
  std::lock_guard<std::mutex> lock(worker_->mutex);
  if (stream.empty() || worker_->stream != stream) return {};
  auto stats = worker_->stats;
  stats.queued_frames = static_cast<int64_t>(worker_->count);
  return stats;
}
