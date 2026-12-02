#include "win_video_decoder.h"

#include <d3d10.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <map>
#include <utility>

using Microsoft::WRL::ComPtr;

namespace {
#define RD_TRY(call)                         \
  do {                                       \
    const HRESULT rd_result = (call);        \
    if (FAILED(rd_result)) return rd_result; \
  } while (false)
const UINT kMaxDimension = 8192;
// One generated solid-gray Annex-B IDR including SPS/PPS (and HEVC VPS).
// This 320x180 fixture never reaches the user-visible texture or statistics.
constexpr uint8_t kAvcGray[] = {
    0x00, 0x00, 0x00, 0x01, 0x67, 0x4d, 0x40, 0x15, 0xd9, 0x01, 0x41, 0x9f,
    0x9f, 0x01, 0x10, 0x00, 0x00, 0x03, 0x00, 0x10, 0x00, 0x00, 0x07, 0x80,
    0xf1, 0x62, 0xe4, 0x80, 0x00, 0x00, 0x00, 0x01, 0x68, 0xeb, 0xc3, 0xcb,
    0x20, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x1f, 0xff, 0xfe, 0xf4, 0xa3,
    0xfb, 0xfd, 0x21, 0xd7, 0xe5, 0xc7, 0xfc, 0xf2, 0x28, 0xd1, 0x0a, 0x32,
    0x59, 0x20, 0x33, 0x0a, 0x64, 0x00, 0x04, 0x40, 0x34, 0x04, 0x44, 0x51,
    0xb7, 0xb4, 0xe7, 0xd6, 0x00, 0x65, 0x40, 0x00, 0x0d, 0x48, 0xb3, 0x80,
    0x95, 0xc1, 0x65, 0x20, 0x80, 0xec, 0x81,
};
constexpr uint8_t kHevcGray[] = {
    0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0c, 0x01, 0xff, 0xff, 0x01, 0x60,
    0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00,
    0x3c, 0x92, 0x80, 0x90, 0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01, 0x01,
    0x60, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03,
    0x00, 0x3c, 0xa0, 0x0a, 0x08, 0x0b, 0x9f, 0x79, 0x64, 0xa9, 0x24, 0xca,
    0xf0, 0x16, 0x80, 0x80, 0x00, 0x00, 0x03, 0x00, 0x80, 0x00, 0x00, 0x1e,
    0x04, 0x00, 0x00, 0x00, 0x01, 0x44, 0x01, 0xc1, 0x72, 0xb4, 0x62, 0x40,
    0x00, 0x00, 0x01, 0x28, 0x01, 0xaf, 0x0a, 0x59, 0x36, 0x20, 0xf9, 0x71,
    0xc7, 0x63, 0x70, 0xaa, 0x84, 0x67, 0x10, 0x7a, 0x01, 0xca, 0x71, 0xc0,
    0xaa, 0x28, 0xeb, 0x0b, 0x31, 0x72, 0x99, 0xc7, 0x80, 0x93, 0x00, 0x00,
    0x03, 0x00, 0x84, 0x00, 0x00, 0x83, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03,
    0x00, 0x00, 0x51, 0xc0,
};
struct ActivationList {
  IMFActivate** items = nullptr;
  UINT32 count = 0;
  ~ActivationList() {
    for (UINT32 i = 0; i < count; ++i) items[i]->Release();
    CoTaskMemFree(items);
  }
};
}  // namespace

struct WinVideoDecoder::State {
  ComPtr<ID3D11Device> device;
  ComPtr<ID3D11DeviceContext> immediate;
  ComPtr<ID3D11VideoDevice> video;
  ComPtr<ID3D11VideoContext> context;
  ComPtr<IMFDXGIDeviceManager> manager;
  ComPtr<IMFTransform> decoder;
  ComPtr<ID3D11VideoProcessorEnumerator> enumerator;
  ComPtr<ID3D11VideoProcessor> processor;
  GUID profile{};
  Output output;
  UINT width = 0, height = 0;
  UINT processor_width = 0, processor_height = 0;
  RECT aperture{};
  bool bt709 = false, full_range = false;
  DWORD input_id = 0, output_id = 0;
  bool com = false, mf = false, first = true;
  LONGLONG next_time = 0;
  using Clock = std::chrono::steady_clock;
  struct Submission {
    uint32_t pts;
    Clock::time_point entered;
  };
  std::map<LONGLONG, Submission> timestamps;

  ~State() {
    if (decoder) {
      decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, input_id);
      decoder->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
      decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
      decoder->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, 0);
    }
    decoder.Reset();
    manager.Reset();
    if (mf) MFShutdown();
    if (com) CoUninitialize();
  }

  HRESULT PickOutput() {
    for (DWORD i = 0;; ++i) {
      ComPtr<IMFMediaType> mt;
      RD_TRY(decoder->GetOutputAvailableType(output_id, i, &mt));
      GUID subtype{};
      if (FAILED(mt->GetGUID(MF_MT_SUBTYPE, &subtype)) ||
          subtype != MFVideoFormat_NV12)
        continue;
      if (FAILED(decoder->SetOutputType(output_id, mt.Get(), 0))) continue;
      UINT w = 0, h = 0;
      if (SUCCEEDED(MFGetAttributeSize(mt.Get(), MF_MT_FRAME_SIZE, &w, &h))) {
        if (w > kMaxDimension || h > kMaxDimension)
          return MF_E_INVALIDMEDIATYPE;
      }
      width = w;
      height = h;
      aperture = {};
      const UINT32 matrix = MFGetAttributeUINT32(mt.Get(), MF_MT_YUV_MATRIX,
                                                 MFVideoTransferMatrix_Unknown);
      bt709 =
          matrix == MFVideoTransferMatrix_BT709 ||
          (matrix == MFVideoTransferMatrix_Unknown && (w >= 1280 || h >= 720));
      full_range =
          MFGetAttributeUINT32(mt.Get(), MF_MT_VIDEO_NOMINAL_RANGE,
                               MFNominalRange_16_235) == MFNominalRange_0_255;
      MFVideoArea area{};
      UINT32 actual = 0;
      for (const GUID* key :
           {&MF_MT_MINIMUM_DISPLAY_APERTURE, &MF_MT_GEOMETRIC_APERTURE}) {
        if (SUCCEEDED(mt->GetBlob(*key, reinterpret_cast<UINT8*>(&area),
                                  sizeof(area), &actual)) &&
            actual == sizeof(area) && area.OffsetX.value >= 0 &&
            area.OffsetY.value >= 0 && area.Area.cx > 0 && area.Area.cy > 0 &&
            area.Area.cx <= static_cast<LONG>(w) - area.OffsetX.value &&
            area.Area.cy <= static_cast<LONG>(h) - area.OffsetY.value) {
          aperture = {area.OffsetX.value, area.OffsetY.value,
                      area.OffsetX.value + area.Area.cx,
                      area.OffsetY.value + area.Area.cy};
          break;
        }
      }
      processor.Reset();
      enumerator.Reset();
      return S_OK;
    }
  }

  HRESULT Configure(IMFActivate* activation, REFGUID subtype, bool size_hint) {
    ComPtr<IMFTransform> candidate;
    RD_TRY(activation->ActivateObject(IID_PPV_ARGS(&candidate)));
    ComPtr<IMFAttributes> attrs;
    RD_TRY(candidate->GetAttributes(&attrs));
    if (!MFGetAttributeUINT32(attrs.Get(), MF_SA_D3D11_AWARE, FALSE))
      return MF_E_UNSUPPORTED_D3D_TYPE;
    attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
    RD_TRY(
        candidate->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER,
                                  reinterpret_cast<ULONG_PTR>(manager.Get())));
    DWORD in = 0, out = 0;
    HRESULT ids = candidate->GetStreamIDs(1, &in, 1, &out);
    if (FAILED(ids) && ids != E_NOTIMPL) return ids;
    input_id = in;
    output_id = out;
    ComPtr<IMFMediaType> mt;
    RD_TRY(MFCreateMediaType(&mt));
    RD_TRY(mt->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
    RD_TRY(mt->SetGUID(MF_MT_SUBTYPE, subtype));
    if (size_hint) {
      // Some vendor MFTs require a frame size before offering NV12. Annex-B
      // parameter sets still drive the real output type via STREAM_CHANGE.
      RD_TRY(MFSetAttributeSize(mt.Get(), MF_MT_FRAME_SIZE, 1280, 720));
      RD_TRY(MFSetAttributeRatio(mt.Get(), MF_MT_FRAME_RATE, 60, 1));
      RD_TRY(mt->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive));
    }
    RD_TRY(candidate->SetInputType(input_id, mt.Get(), 0));
    decoder = std::move(candidate);
    HRESULT hr = PickOutput();
    if (FAILED(hr)) {
      decoder.Reset();
      return hr;
    }
    RD_TRY(decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0));
    return decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
  }

  HRESULT Start(ID3D11Device* d, bool hevc) {
    HRESULT init = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(init) && init != RPC_E_CHANGED_MODE) return init;
    com = SUCCEEDED(init);
    RD_TRY(MFStartup(MF_VERSION, MFSTARTUP_FULL));
    mf = true;
    device = d;
    device->GetImmediateContext(&immediate);
    ComPtr<ID3D10Multithread> guard;
    RD_TRY(immediate.As(&guard));
    guard->SetMultithreadProtected(TRUE);
    RD_TRY(device.As(&video));
    RD_TRY(immediate.As(&context));
    profile = hevc ? D3D11_DECODER_PROFILE_HEVC_VLD_MAIN
                   : D3D11_DECODER_PROFILE_H264_VLD_NOFGT;
    BOOL available = FALSE;
    RD_TRY(
        video->CheckVideoDecoderFormat(&profile, DXGI_FORMAT_NV12, &available));
    if (!available) return MF_E_UNSUPPORTED_D3D_TYPE;
    UINT token = 0;
    RD_TRY(MFCreateDXGIDeviceManager(&token, &manager));
    RD_TRY(manager->ResetDevice(d, token));
    MFT_REGISTER_TYPE_INFO type{MFMediaType_Video,
                                hevc ? MFVideoFormat_HEVC : MFVideoFormat_H264};
    ActivationList list;
    RD_TRY(MFTEnumEx(MFT_CATEGORY_VIDEO_DECODER,
                     MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER, &type,
                     nullptr, &list.items, &list.count));
    HRESULT hr = MF_E_TOPO_CODEC_NOT_FOUND;
    for (UINT i = 0; i < list.count; ++i) {
      for (bool size_hint : {false, true}) {
        hr = Configure(list.items[i], type.guidSubtype, size_hint);
        if (SUCCEEDED(hr)) return hr;
        decoder.Reset();
        list.items[i]->ShutdownObject();
      }
    }
    return hr;
  }

  HRESULT Convert(IMFSample* sample, WinVideoFrame* frame) {
    ComPtr<IMFMediaBuffer> buffer;
    RD_TRY(sample->GetBufferByIndex(0, &buffer));
    ComPtr<IMFDXGIBuffer> surface;
    RD_TRY(buffer.As(&surface));
    ComPtr<ID3D11Texture2D> src;
    RD_TRY(surface->GetResource(IID_PPV_ARGS(&src)));
    D3D11_TEXTURE2D_DESC source{};
    src->GetDesc(&source);
    if (source.Format != DXGI_FORMAT_NV12 ||
        !(source.BindFlags & D3D11_BIND_DECODER) || !source.Width ||
        !source.Height || source.Width > kMaxDimension ||
        source.Height > kMaxDimension)
      return MF_E_UNSUPPORTED_D3D_TYPE;
    ComPtr<ID3D11Device> owner;
    src->GetDevice(&owner);
    if (owner.Get() != device.Get()) return MF_E_UNSUPPORTED_D3D_TYPE;
    UINT sub = 0;
    RD_TRY(surface->GetSubresourceIndex(&sub));
    if (sub >= source.MipLevels * source.ArraySize || !source.MipLevels)
      return E_UNEXPECTED;
    RECT crop = aperture;
    if (crop.right == 0)
      crop = {0, 0, static_cast<LONG>(width ? width : source.Width),
              static_cast<LONG>(height ? height : source.Height)};
    if (crop.right > static_cast<LONG>(source.Width) ||
        crop.bottom > static_cast<LONG>(source.Height))
      return MF_E_INVALIDMEDIATYPE;
    const UINT w = static_cast<UINT>(crop.right - crop.left);
    const UINT h = static_cast<UINT>(crop.bottom - crop.top);
    if (!w || !h || static_cast<uint64_t>(w) * h > 16777216)
      return MF_E_INVALIDMEDIATYPE;
    if (!processor || processor_width != source.Width ||
        processor_height != source.Height) {
      D3D11_VIDEO_PROCESSOR_CONTENT_DESC content{};
      content.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
      content.InputFrameRate = content.OutputFrameRate = {60, 1};
      content.InputWidth = source.Width;
      content.InputHeight = source.Height;
      content.OutputWidth = w;
      content.OutputHeight = h;
      content.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;
      processor.Reset();
      enumerator.Reset();
      RD_TRY(video->CreateVideoProcessorEnumerator(&content, &enumerator));
      RD_TRY(video->CreateVideoProcessor(enumerator.Get(), 0, &processor));
      processor_width = source.Width;
      processor_height = source.Height;
      D3D11_VIDEO_PROCESSOR_COLOR_SPACE yuv{};
      yuv.YCbCr_Matrix = bt709;
      yuv.Nominal_Range = full_range
                              ? D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255
                              : D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
      context->VideoProcessorSetStreamColorSpace(processor.Get(), 0, &yuv);
      D3D11_VIDEO_PROCESSOR_COLOR_SPACE rgb{};
      rgb.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
      context->VideoProcessorSetOutputColorSpace(processor.Get(), &rgb);
    }
    RECT dest{0, 0, static_cast<LONG>(w), static_cast<LONG>(h)};
    context->VideoProcessorSetStreamFrameFormat(
        processor.Get(), 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
    context->VideoProcessorSetStreamSourceRect(processor.Get(), 0, TRUE, &crop);
    context->VideoProcessorSetStreamDestRect(processor.Get(), 0, TRUE, &dest);
    context->VideoProcessorSetOutputTargetRect(processor.Get(), TRUE, &dest);
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC input{};
    input.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    input.Texture2D.ArraySlice = sub / source.MipLevels;
    input.Texture2D.MipSlice = sub % source.MipLevels;
    ComPtr<ID3D11VideoProcessorInputView> iv;
    RD_TRY(video->CreateVideoProcessorInputView(src.Get(), enumerator.Get(),
                                                &input, &iv));
    D3D11_TEXTURE2D_DESC desc{};
    desc.Width = w;
    desc.Height = h;
    desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    desc.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
    RD_TRY(device->CreateTexture2D(&desc, nullptr, &frame->texture));
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC output_desc{};
    output_desc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    ComPtr<ID3D11VideoProcessorOutputView> ov;
    RD_TRY(video->CreateVideoProcessorOutputView(
        frame->texture.Get(), enumerator.Get(), &output_desc, &ov));
    D3D11_VIDEO_PROCESSOR_STREAM stream{};
    stream.Enable = TRUE;
    stream.pInputSurface = iv.Get();
    RD_TRY(
        context->VideoProcessorBlt(processor.Get(), ov.Get(), 0, 1, &stream));
    immediate->Flush();
    ComPtr<IDXGIResource> resource;
    RD_TRY(frame->texture.As(&resource));
    RD_TRY(resource->GetSharedHandle(&frame->shared));
    frame->width = w;
    frame->height = h;
    return S_OK;
  }

  HRESULT Drain() {
    for (unsigned i = 0; i < 128; ++i) {
      MFT_OUTPUT_DATA_BUFFER out{};
      out.dwStreamID = output_id;
      DWORD status = 0;
      HRESULT hr = decoder->ProcessOutput(0, 1, &out, &status);
      ComPtr<IMFSample> sample;
      sample.Attach(out.pSample);
      if (out.pEvents) out.pEvents->Release();
      if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) return S_OK;
      if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
        RD_TRY(PickOutput());
        continue;
      }
      RD_TRY(hr);
      if (!sample) return E_UNEXPECTED;
      LONGLONG t = 0;
      RD_TRY(sample->GetSampleTime(&t));
      auto it = timestamps.find(t);
      if (it == timestamps.end()) return MF_E_INVALID_TIMESTAMP;
      WinVideoFrame frame;
      frame.pts = it->second.pts;
      frame.decode_ms = std::chrono::duration<double, std::milli>(
                            Clock::now() - it->second.entered)
                            .count();
      timestamps.erase(it);
      RD_TRY(Convert(sample.Get(), &frame));
      output(std::move(frame));
    }
    return E_UNEXPECTED;
  }
};

WinVideoDecoder::WinVideoDecoder(std::unique_ptr<State> state)
    : state_(std::move(state)) {}
WinVideoDecoder::~WinVideoDecoder() = default;

HRESULT WinVideoDecoder::Open(ID3D11Device* device, bool hevc, Output output,
                              std::unique_ptr<WinVideoDecoder>* result) {
  auto state = std::make_unique<State>();
  state->output = std::move(output);
  RD_TRY(state->Start(device, hevc));
  result->reset(new WinVideoDecoder(std::move(state)));
  return S_OK;
}

HRESULT WinVideoDecoder::Probe(ID3D11Device* device, bool hevc) {
  bool produced = false;
  std::unique_ptr<WinVideoDecoder> decoder;
  RD_TRY(Open(
      device, hevc,
      [&produced](WinVideoFrame frame) {
        produced = frame.shared && frame.texture && frame.width == 320 &&
                   frame.height == 180;
      },
      &decoder));
  const uint8_t* bytes = hevc ? kHevcGray : kAvcGray;
  const size_t size = hevc ? sizeof(kHevcGray) : sizeof(kAvcGray);
  // A synchronous decoder is allowed to buffer input even for an all-IDR clip.
  for (uint32_t i = 0; i < 4 && !produced; ++i)
    RD_TRY(decoder->Push(bytes, size, 1500 * i, true));
  if (!produced) {
    State& s = *decoder->state_;
    RD_TRY(s.decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM,
                                     s.input_id));
    RD_TRY(s.decoder->ProcessMessage(MFT_MESSAGE_COMMAND_DRAIN, 0));
    RD_TRY(s.Drain());
  }
  return produced ? S_OK : MF_E_UNSUPPORTED_D3D_TYPE;
}

HRESULT WinVideoDecoder::Push(const uint8_t* bytes, size_t size, uint32_t pts,
                              bool clean) {
  if (!size || size > 16 * 1024 * 1024) return E_INVALIDARG;
  State& s = *state_;
  if (s.first && !clean) return S_FALSE;
  if (s.timestamps.size() >= 128) return MF_E_INVALID_STREAM_DATA;
  ComPtr<IMFSample> sample;
  ComPtr<IMFMediaBuffer> buf;
  RD_TRY(MFCreateSample(&sample));
  RD_TRY(MFCreateMemoryBuffer(static_cast<DWORD>(size), &buf));
  BYTE* addr = nullptr;
  RD_TRY(buf->Lock(&addr, nullptr, nullptr));
  std::memcpy(addr, bytes, size);
  RD_TRY(buf->Unlock());
  RD_TRY(buf->SetCurrentLength(static_cast<DWORD>(size)));
  RD_TRY(sample->AddBuffer(buf.Get()));
  // A distinct sample timestamp survives decoder reordering. Acknowledgements
  // carry the original RTP timestamp, including wrap at UINT32_MAX.
  const LONGLONG t = s.next_time;
  s.next_time += 166667;
  RD_TRY(sample->SetSampleTime(t));
  RD_TRY(sample->SetSampleDuration(166667));
  RD_TRY(sample->SetUINT32(MFSampleExtension_CleanPoint, clean ? TRUE : FALSE));
  if (s.first) RD_TRY(sample->SetUINT32(MFSampleExtension_Discontinuity, TRUE));
  auto entered = State::Clock::now();
  HRESULT hr = s.decoder->ProcessInput(s.input_id, sample.Get(), 0);
  if (hr == MF_E_NOTACCEPTING) {
    RD_TRY(s.Drain());
    entered = State::Clock::now();
    hr = s.decoder->ProcessInput(s.input_id, sample.Get(), 0);
  }
  RD_TRY(hr);
  s.first = false;
  s.timestamps.emplace(t, State::Submission{pts, entered});
  return s.Drain();
}
