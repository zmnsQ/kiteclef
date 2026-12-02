// Native production-path test. Supply single-IDR Annex-B H.264 and HEVC samples
// generated from a 320x180 color chart (FFmpeg testsrc2, yuv420p, -frames:v 1).
// Exit 77 means the adapter cannot expose hardware decode. Never accept a CPU
// decoder as a passing GPU test. This fixture acquires a shared texture itself;
// Flutter presentation must be measured with the running desktop application.
#include <dxgi1_2.h>

#include <array>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <thread>
#include <vector>

#include "../windows/runner/win_video_pipe.h"

using Microsoft::WRL::ComPtr;

namespace {
std::vector<unsigned char> Read(const char* path) {
  std::ifstream file(path, std::ios::binary);
  return {std::istreambuf_iterator<char>(file),
          std::istreambuf_iterator<char>()};
}

bool MatchesChart(ID3D11Device* device, ID3D11Texture2D* frame) {
  // Read back only in this test to check the real content of the shared handle:
  // six known color bars at y=120 in the FFmpeg testsrc2 320x180 fixture.
  D3D11_TEXTURE2D_DESC desc{};
  frame->GetDesc(&desc);
  desc.Usage = D3D11_USAGE_STAGING;
  desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  desc.BindFlags = desc.MiscFlags = 0;
  ComPtr<ID3D11Texture2D> copy;
  if (FAILED(device->CreateTexture2D(&desc, nullptr, &copy))) return false;
  ComPtr<ID3D11DeviceContext> ctx;
  device->GetImmediateContext(&ctx);
  ctx->CopyResource(copy.Get(), frame);
  D3D11_MAPPED_SUBRESOURCE pixels{};
  if (FAILED(ctx->Map(copy.Get(), 0, D3D11_MAP_READ, 0, &pixels))) return false;
  const int xs[] = {27, 80, 130, 180, 240, 290};
  const BYTE bgra[][3] = {{0, 0, 255}, {0, 255, 0},   {0, 255, 255},
                          {255, 0, 0}, {255, 0, 255}, {255, 255, 0}};
  bool ok = true;
  for (size_t i = 0; i < 6; ++i) {
    const BYTE* pixel = static_cast<const BYTE*>(pixels.pData) +
                        120 * pixels.RowPitch + 4 * xs[i];
    for (size_t c = 0; c < 3; ++c) {
      if (std::abs(static_cast<int>(pixel[c]) - bgra[i][c]) > 50) ok = false;
    }
  }
  ctx->Unmap(copy.Get(), 0);
  return ok;
}

struct Client {
  HANDLE h = INVALID_HANDLE_VALUE;
  ~Client() {
    if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
  }
  bool Open(const std::string& path) {
    for (int i = 0; i < 100; ++i) {
      h = CreateFileA(path.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                      OPEN_EXISTING, 0, nullptr);
      if (h != INVALID_HANDLE_VALUE) return true;
      Sleep(10);
    }
    return false;
  }
  bool Send(const void* p, DWORD n) {
    DWORD moved = 0;
    return WriteFile(h, p, n, &moved, nullptr) && moved == n;
  }
  bool Receive(void* p, DWORD n) {
    auto* out = static_cast<BYTE*>(p);
    for (int i = 0; i < 500 && n; ++i) {
      DWORD available = 0;
      if (!PeekNamedPipe(h, nullptr, 0, nullptr, &available, nullptr))
        return false;
      if (!available) {
        Sleep(5);
        continue;
      }
      DWORD moved = 0;
      if (!ReadFile(h, out, (std::min)(available, n), &moved, nullptr) ||
          !moved)
        return false;
      n -= moved;
      out += moved;
    }
    return n == 0;
  }
};
void Put32(BYTE* p, uint32_t n) {
  for (int i = 3; i >= 0; --i) {
    p[i] = static_cast<BYTE>(n);
    n >>= 8;
  }
}
}  // namespace

int main(int argc, char** argv) {
  if (argc != 3) {
    std::puts("usage: windows_video_smoke.exe sample.h264 sample.hevc");
    return 2;
  }
  ComPtr<IDXGIFactory1> factory;
  if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return 1;
  ComPtr<IDXGIAdapter1> adapter;
  if (FAILED(factory->EnumAdapters1(0, &adapter))) return 1;
  DXGI_ADAPTER_DESC1 desc{};
  adapter->GetDesc1(&desc);
  char name[384]{};
  WideCharToMultiByte(CP_UTF8, 0, desc.Description, -1, name, sizeof(name),
                      nullptr, nullptr);
  std::printf("adapter=%s vendor=%04x software=%u\n", name, desc.VendorId,
              !!(desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE));
  if (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) return 77;
  ComPtr<ID3D11Device> device;
  HRESULT hr = D3D11CreateDevice(
      adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
      D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
      nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, nullptr);
  if (FAILED(hr)) {
    std::printf("D3D11 video unavailable HRESULT=%08lx\n",
                static_cast<unsigned long>(hr));
    return 77;
  }
  ComPtr<ID3D11VideoDevice> video;
  hr = device.As(&video);
  BOOL avc = FALSE, hevc = FALSE;
  if (SUCCEEDED(hr)) {
    video->CheckVideoDecoderFormat(&D3D11_DECODER_PROFILE_H264_VLD_NOFGT,
                                   DXGI_FORMAT_NV12, &avc);
    video->CheckVideoDecoderFormat(&D3D11_DECODER_PROFILE_HEVC_VLD_MAIN,
                                   DXGI_FORMAT_NV12, &hevc);
  }
  std::printf("D3D11 decoder profiles=%u H264_NV12=%d HEVC_NV12=%d\n",
              video ? video->GetVideoDecoderProfileCount() : 0, avc, hevc);
  std::atomic<unsigned> frames{0}, ends{0}, accepts{0};
  std::atomic<bool> invalid{false}, refuse_frame{true};
  std::atomic<HRESULT> last_end{S_OK};
  std::unique_ptr<WinVideoPipe> pipe;
  hr = WinVideoPipe::Open(
      device.Get(), [&](uint64_t, bool) { ++accepts; },
      [&](uint64_t gen, WinVideoFrame frame) {
        if (refuse_frame) return false;
        ComPtr<ID3D11Texture2D> imported;
        if (FAILED(device->OpenSharedResource(frame.shared,
                                              IID_PPV_ARGS(&imported))) ||
            frame.width != 320 || frame.height != 180) {
          invalid = true;
          return false;
        }
        D3D11_TEXTURE2D_DESC tex{};
        imported->GetDesc(&tex);
        if (tex.Format != DXGI_FORMAT_B8G8R8A8_UNORM || tex.CPUAccessFlags ||
            !MatchesChart(device.Get(), imported.Get())) {
          invalid = true;
          return false;
        }
        ++frames;
        pipe->Presented(gen, frame.pts, frame.width, frame.height);
        return true;
      },
      [&](uint64_t, HRESULT e) {
        std::printf("pipe_end_hresult=%08lx\n", static_cast<unsigned long>(e));
        last_end = e;
        ++ends;
      },
      &pipe);
  if (FAILED(hr)) {
    std::printf("encoded_open=unavailable HRESULT=%08lx fallback=preview\n",
                static_cast<unsigned long>(hr));
    return avc ? 3 : 77;
  }
  std::array<BYTE, 37> hello{'R', 'D', 'M', '1'};
  for (size_t i = 0; i < 32; ++i)
    hello[i + 4] = static_cast<BYTE>(
        std::stoul(pipe->token().substr(2 * i, 2), nullptr, 16));
  hello[36] = 1;
  {
    Client wrong;
    auto bad = hello;
    bad[4] ^= 255;
    char reply[4]{};
    if (!wrong.Open(pipe->path()) || !wrong.Send(bad.data(), sizeof(bad)) ||
        wrong.Receive(reply, 4) || accepts.load() != 0)
      return 4;
  }
  // The first client cannot present. The next client uses the very same
  // listener and must decode, present and receive valid acknowledgements.
  for (unsigned phase = 0; phase <= (pipe->hevc() ? 2u : 1u); ++phase) {
    refuse_frame = phase == 0;
    const BYTE kind = static_cast<BYTE>(phase == 0 ? 1 : phase);
    const auto sample = Read(argv[kind]);
    if (sample.empty() || sample.size() > 4194304) return 5;
    hello[36] = kind;
    unsigned before = frames;
    {
      Client client;
      char reply[4]{};
      if (!client.Open(pipe->path()) ||
          !client.Send(hello.data(), sizeof(hello)) ||
          !client.Receive(reply, 4) || std::memcmp(reply, "OKAY", 4))
        return 6;
      const DWORD n = static_cast<DWORD>(sample.size());
      BYTE record[9]{};
      Put32(record, n);
      record[8] = 1;
      for (uint32_t i = 1; i <= 8; ++i) {
        Put32(record + 4, i * 1500);
        if (!client.Send(record, sizeof(record)) ||
            !client.Send(sample.data(), n)) {
          if (!phase) break;  // The rejected generation may already be gone.
          return 7;
        }
      }
      BYTE ack[9]{};
      const bool received = client.Receive(ack, sizeof(ack));
      if (phase == 0) {
        if (received || ends != 1 || last_end != HRESULT_FROM_WIN32(ERROR_NOT_READY))
          return 10;
        std::puts("renderer_refusal=pipe_closed listener_reusable=next_phase");
        continue;
      }
      if (!received || ack[0] != 'P' || ack[5] != 1 ||
          ack[6] != 64 || ack[7] != 0 || ack[8] != 180 ||
          (ack[1] | ack[2] | ack[3] | ack[4]) == 0 || invalid)
        return 8;
    }
    for (int i = 0; i < 400 && ends < phase + 1; ++i) Sleep(5);
    if (frames <= before || ends != phase + 1 || accepts != phase + 1) return 9;
    std::printf(
        "codec=%s hardware_frames=%u dimensions=320x180 color_patches=6 ack=ok "
        "disconnect=ok\n",
        kind == 1 ? "h264" : "hevc", frames.load() - before);
  }
  pipe->Stop();
  return 0;
}
