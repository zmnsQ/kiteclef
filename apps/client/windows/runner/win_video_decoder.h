#ifndef RUNNER_WIN_VIDEO_DECODER_H_
#define RUNNER_WIN_VIDEO_DECODER_H_

#include <d3d11.h>
#include <wrl/client.h>

#include <cstdint>
#include <functional>
#include <memory>

struct WinVideoFrame {
  Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;
  HANDLE shared = nullptr;  // Legacy DXGI handle, owned by texture.
  UINT width = 0;
  UINT height = 0;
  uint32_t pts = 0;
  // Elapsed time from this AU entering the transform to its matching decoded
  // D3D11 sample becoming available, including MFT reorder/queue latency.
  double decode_ms = 0;
};

class WinVideoDecoder {
 public:
  using Output = std::function<void(WinVideoFrame)>;
  // Each instance owns MF startup, its MFT and DXVA manager on its calling
  // thread. Decode a local 320x180 gray IDR and verify it reaches a real shared
  // GPU texture before advertising a codec or supplying the native environment.
  static HRESULT Probe(ID3D11Device* device, bool hevc);
  static HRESULT Open(ID3D11Device* device, bool hevc, Output output,
                      std::unique_ptr<WinVideoDecoder>* result);
  ~WinVideoDecoder();
  HRESULT Push(const uint8_t* bytes, size_t size, uint32_t pts, bool clean);

 private:
  struct State;
  explicit WinVideoDecoder(std::unique_ptr<State> state);
  std::unique_ptr<State> state_;
};

#endif
