#ifndef RUNNER_BGRA_TEXTURES_H_
#define RUNNER_BGRA_TEXTURES_H_

#include <flutter/flutter_engine.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <flutter_texture_registrar.h>
#include <d3d11.h>
#include <wrl/client.h>

#include <map>
#include <memory>

// Per-engine Flutter texture registry. Methods run on the platform thread.
// The engine acquires immutable DXGI surfaces on its raster thread.
class BgraTextures {
 public:
  explicit BgraTextures(flutter::FlutterEngine* engine);
  ~BgraTextures();

 private:
  struct Surface;
  using Value = flutter::EncodableValue;
  using Result = std::unique_ptr<flutter::MethodResult<Value>>;
  void Handle(const flutter::MethodCall<Value>& call, Result result);
  void Remove(int64_t id);
  flutter::FlutterEngine* engine_;
  FlutterDesktopTextureRegistrarRef registrar_;
  flutter::MethodChannel<Value> channel_;
  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
  std::map<int64_t, std::unique_ptr<Surface>> surfaces_;
};

#endif
