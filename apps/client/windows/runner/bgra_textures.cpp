#include "bgra_textures.h"
#include "win_video_pipe.h"

#include <flutter_plugin_registrar.h>
#include <dxgi.h>

#include <chrono>
#include <deque>
#include <mutex>
#include <optional>
#include <vector>

using Microsoft::WRL::ComPtr;

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
const Value* Field(const Map* args, const char* key) {
  if (!args) return nullptr;
  auto it = args->find(Value(key));
  return it == args->end() ? nullptr : &it->second;
}
std::optional<int64_t> Integer(const Map* args, const char* key) {
  auto value = Field(args, key);
  if (value) {
    if (auto i = std::get_if<int32_t>(value)) return *i;
    if (auto i = std::get_if<int64_t>(value)) return *i;
  }
  return std::nullopt;
}
}  // namespace

struct BgraTextures::Surface {
  std::mutex mutex;
  ComPtr<ID3D11Texture2D> latest;
  HANDLE shared = nullptr;
  UINT width = 0, height = 0;
  int64_t submitted = 0;
  int64_t acquisitions = 0;
  int64_t presented_sequence = 0;
  uint64_t generation = 0;
  bool connected = false, hevc = false;
  HRESULT last_error = S_OK;
  uint32_t pts = 0;
  std::unique_ptr<WinVideoPipe> pipe;
  WinVideoFrame blank;
  using Clock = std::chrono::steady_clock;
  std::deque<Clock::time_point> decoded_recent, rendered_recent;
  double decode_ms = 0;

  void Expire(Clock::time_point now) {
    for (auto* samples : {&decoded_recent, &rendered_recent}) {
      while (!samples->empty() && now - samples->front() >= std::chrono::seconds(1))
        samples->pop_front();
    }
  }

  void Clear() {
    latest = blank.texture;
    shared = blank.shared;
    width = blank.width;
    height = blank.height;
    connected = false;
    acquisitions = submitted = presented_sequence = 0;
    decoded_recent.clear();
    rendered_recent.clear();
  }
  // Only accessed on Flutter's raster thread. The engine can still read this
  // descriptor after invoking release_callback, so keep the descriptor separate
  // from the COM resource reference released by that callback.
  FlutterDesktopGpuSurfaceDescriptor descriptor{};

  static const FlutterDesktopGpuSurfaceDescriptor* Acquire(size_t, size_t,
                                                            void* user) {
    auto* s = static_cast<Surface*>(user);
    std::lock_guard<std::mutex> lock(s->mutex);
    if (!s->latest) return nullptr;
    auto& d = s->descriptor;
    d.struct_size = sizeof(d);
    d.handle = s->shared;
    d.width = d.visible_width = s->width;
    d.height = d.visible_height = s->height;
    d.format = kFlutterDesktopPixelFormatBGRA8888;
    s->latest->AddRef();
    d.release_context = s->latest.Get();
    d.release_callback = [](void* p) { static_cast<ID3D11Texture2D*>(p)->Release(); };
    if (s->connected && s->submitted != s->presented_sequence) {
      s->presented_sequence = s->submitted;
      ++s->acquisitions;
      auto now = Clock::now();
      s->Expire(now);
      s->rendered_recent.push_back(now);
      s->pipe->Presented(s->generation, s->pts, s->width, s->height);
    } else if (!s->pipe) {
      ++s->acquisitions;
    }
    return &d;
  }
};

BgraTextures::BgraTextures(flutter::FlutterEngine* engine)
    : engine_(engine),
      registrar_(FlutterDesktopRegistrarGetTextureRegistrar(
          engine->GetRegistrarForPlugin("RDBgraTextures"))),
      channel_(engine->messenger(), "dev.remotedesktop/windows-texture",
               &flutter::StandardMethodCodec::GetInstance()) {
  channel_.SetMethodCallHandler([this](const auto& call, auto result) {
    Handle(call, std::move(result));
  });
}

BgraTextures::~BgraTextures() {
  channel_.SetMethodCallHandler(nullptr);
  while (!surfaces_.empty()) Remove(surfaces_.begin()->first);
}

void BgraTextures::Remove(int64_t id) {
  auto it = surfaces_.find(id);
  // Joins producer before destruction of the engine. Raster callbacks may still
  // hold the slot until the registrar's async unregister completion below.
  if (it->second->pipe) it->second->pipe->Stop();
  Surface* retired = it->second.release();
  surfaces_.erase(it);
  FlutterDesktopTextureRegistrarUnregisterExternalTexture(
      registrar_, id, [](void* p) { delete static_cast<Surface*>(p); }, retired);
}

void BgraTextures::Handle(const flutter::MethodCall<Value>& call, Result result) {
  const auto& method = call.method_name();
  const auto* args = call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
  if (method == "open") {
    if (surfaces_.size() >= 8) {
      result->Error("CAPACITY", "Close an existing texture first");
      return;
    }
    const Value* mode = Field(args, "mode");
    const bool encoded = mode && std::get_if<std::string>(mode) &&
                         std::get<std::string>(*mode) == "encoded";
    ComPtr<ID3D11Device> video_device;
    if (encoded || !device_) {
      ComPtr<IDXGIAdapter> adapter;
      ComPtr<ID3D11Device> gpu;
      ComPtr<ID3D11DeviceContext> ctx;
      ComPtr<IDXGIAdapter1> dxgi;
      DXGI_ADAPTER_DESC1 desc{};
      if (!engine_->GetGraphicsAdapter(adapter.GetAddressOf()) ||
          (encoded && (FAILED(adapter.As(&dxgi)) || FAILED(dxgi->GetDesc1(&desc)) ||
                       (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE))) ||
          FAILED(D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
              D3D11_CREATE_DEVICE_BGRA_SUPPORT | (encoded ? D3D11_CREATE_DEVICE_VIDEO_SUPPORT : 0),
              nullptr, 0, D3D11_SDK_VERSION, &gpu, nullptr, &ctx))) {
        result->Error("D3D11", "Flutter's graphics adapter cannot provide the requested D3D11 device");
        return;
      }
      if (encoded) {
        video_device = gpu;
      } else {
        device_ = gpu;
        context_ = ctx;
      }
    }
    auto surface = std::make_unique<Surface>();
    FlutterDesktopTextureInfo info{};
    info.type = kFlutterDesktopGpuSurfaceTexture;
    info.gpu_surface_config.struct_size = sizeof(info.gpu_surface_config);
    info.gpu_surface_config.type = kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle;
    info.gpu_surface_config.callback = Surface::Acquire;
    info.gpu_surface_config.user_data = surface.get();
    const int64_t id = FlutterDesktopTextureRegistrarRegisterExternalTexture(registrar_, &info);
    if (id < 0) {
      result->Error("TEXTURE", "Flutter rejected the external texture");
      return;
    }
    Surface* slot = surface.get();
    surfaces_.emplace(id, std::move(surface));
    if (!encoded) {
      result->Success(Value(id));
      return;
    }
    // Black replaces a previously imported handle on EOF. Asking Flutter to
    // acquire a null descriptor would let the last remote desktop stay visible.
    D3D11_TEXTURE2D_DESC blank{};
    blank.Width = blank.Height = blank.ArraySize = blank.MipLevels = blank.SampleDesc.Count = 1;
    blank.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    blank.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    blank.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
    const uint32_t black = 0xff000000;
    D3D11_SUBRESOURCE_DATA pixel{&black, sizeof(black), 0};
    ComPtr<IDXGIResource> resource;
    if (FAILED(video_device->CreateTexture2D(&blank, &pixel, &slot->blank.texture)) ||
        FAILED(slot->blank.texture.As(&resource)) ||
        FAILED(resource->GetSharedHandle(&slot->blank.shared))) {
      Remove(id);
      result->Error("D3D11", "Cannot create a shared texture for this adapter");
      return;
    }
    slot->blank.width = slot->blank.height = 1;
    const auto notify = [reg = registrar_, id]() {
      return FlutterDesktopTextureRegistrarMarkExternalTextureFrameAvailable(reg, id);
    };
    const HRESULT hr = WinVideoPipe::Open(video_device.Get(), [slot](uint64_t gen, bool h265) {
      std::lock_guard<std::mutex> lock(slot->mutex);
      slot->Clear();
      slot->generation = gen;
      slot->connected = true;
      slot->hevc = h265;
      slot->last_error = S_OK;
    }, [slot, notify](uint64_t gen, WinVideoFrame f) {
      {
        std::lock_guard<std::mutex> lock(slot->mutex);
        if (gen != slot->generation || !slot->connected) return false;
        slot->latest = std::move(f.texture);
        slot->shared = f.shared;
        slot->width = f.width;
        slot->height = f.height;
        slot->pts = f.pts;
        slot->decode_ms = f.decode_ms;
        const auto now = Surface::Clock::now();
        slot->Expire(now);
        slot->decoded_recent.push_back(now);
        ++slot->submitted;
      }
      return notify();
    }, [slot, notify](uint64_t gen, HRESULT err) {
      {
        std::lock_guard<std::mutex> lock(slot->mutex);
        if (gen != slot->generation) return;
        slot->Clear();
        if (err != HRESULT_FROM_WIN32(ERROR_BROKEN_PIPE) &&
            err != HRESULT_FROM_WIN32(ERROR_OPERATION_ABORTED)) slot->last_error = err;
      }
      notify();
    }, &slot->pipe);
    if (FAILED(hr)) {
      Remove(id);
      result->Error("VIDEO_UNAVAILABLE", "Media Foundation DXVA or a private video pipe is unavailable",
                    Value(static_cast<int64_t>(hr)));
      return;
    }
    Map env{{Value("RD_NATIVE_MEDIA_PIPE"), Value(slot->pipe->path())},
            {Value("RD_NATIVE_MEDIA_TOKEN"), Value(slot->pipe->token())}};
    if (slot->pipe->hevc()) env[Value("RD_NATIVE_HEVC")] = Value("1");
    result->Success(Value(Map{{Value("texture_id"), Value(id)},
                              {Value("environment"), Value(env)}}));
    return;
  }
  auto id = Integer(args, "texture_id");
  auto it = id ? surfaces_.find(*id) : surfaces_.end();
  if (it == surfaces_.end()) {
    result->Error("TEXTURE", "Unknown texture ID");
    return;
  }
  auto& s = *it->second;
  if (method == "dispose") {
    Remove(*id);
    result->Success();
    return;
  }
  if (method == "stats") {
    std::lock_guard<std::mutex> lock(s.mutex);
    s.Expire(Surface::Clock::now());
    Map stats{{Value("submitted"), Value(s.submitted)},
              {Value("acquisitions"), Value(s.acquisitions)},
              {Value("decoded_frames"), Value(s.submitted)},
              {Value("presented_frames"), Value(s.acquisitions)},
              {Value("video_connected"), Value(s.connected)},
              {Value("codec"), Value(!s.connected ? "" : (s.hevc ? "hevc" : "h264"))},
              {Value("video_hresult"), Value(static_cast<int64_t>(s.last_error))}};
    if (!s.decoded_recent.empty()) {
      stats[Value("decode_ms")] = Value(s.decode_ms);
      stats[Value("fps")] = Value(static_cast<double>(s.decoded_recent.size()));
      stats[Value("width")] = Value(static_cast<int32_t>(s.width));
      stats[Value("height")] = Value(static_cast<int32_t>(s.height));
    }
    if (!s.rendered_recent.empty()) {
      stats[Value("render_fps")] = Value(static_cast<double>(s.rendered_recent.size()));
    }
    result->Success(Value(stats));
    return;
  }
  if (method != "submitBgra") {
    result->NotImplemented();
    return;
  }
  if (s.pipe) {
    result->Error("FRAME", "Encoded textures accept only compressed access units");
    return;
  }
  const auto w = Integer(args, "width"), h = Integer(args, "height");
  const auto pitch = Integer(args, "stride");
  auto payload = Field(args, "bytes");
  auto bytes = payload ? std::get_if<std::vector<uint8_t>>(payload) : nullptr;
  if (!w || !h || !pitch || *w <= 0 || *w > 8192 || *h <= 0 || *h > 8192 ||
      *pitch < *w * 4 || *pitch > 65536 || *pitch * *h > 64 * 1024 * 1024 ||
      !bytes || bytes->size() != static_cast<size_t>(*pitch * *h)) {
    result->Error("FRAME", "Invalid BGRA dimensions, stride or payload");
    return;
  }
  D3D11_TEXTURE2D_DESC desc{};
  desc.Width = static_cast<UINT>(*w);
  desc.Height = static_cast<UINT>(*h);
  desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.Usage = D3D11_USAGE_DEFAULT;
  desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
  desc.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
  D3D11_SUBRESOURCE_DATA data{};
  data.pSysMem = bytes->data();
  data.SysMemPitch = static_cast<UINT>(*pitch);
  ComPtr<ID3D11Texture2D> frame;
  ComPtr<IDXGIResource> resource;
  HANDLE shared = nullptr;
  if (FAILED(device_->CreateTexture2D(&desc, &data, frame.GetAddressOf())) ||
      FAILED(frame.As(&resource)) || FAILED(resource->GetSharedHandle(&shared))) {
    result->Error("D3D11", "Cannot allocate a shared BGRA surface");
    return;
  }
  context_->Flush();
  {
    std::lock_guard<std::mutex> lock(s.mutex);
    s.latest = std::move(frame);
    s.shared = shared;
    s.width = desc.Width;
    s.height = desc.Height;
    ++s.submitted;
  }
  if (!FlutterDesktopTextureRegistrarMarkExternalTextureFrameAvailable(registrar_, *id)) {
    result->Error("TEXTURE", "Flutter rejected the frame");
    return;
  }
  result->Success();
}
