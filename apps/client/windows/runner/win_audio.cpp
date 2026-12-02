#include "win_audio.h"

#include <flutter/standard_method_codec.h>

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;

template <typename T>
const T* Read(const Map* args, const char* key) {
  if (!args) return nullptr;
  auto it = args->find(Value(key));
  return it == args->end() ? nullptr : std::get_if<T>(&it->second);
}
}  // namespace

WinAudio::WinAudio(flutter::FlutterEngine* engine)
    : channel_(engine->messenger(), "dev.remotedesktop/audio",
               &flutter::StandardMethodCodec::GetInstance()) {
  channel_.SetMethodCallHandler([this](const auto& call, auto result) {
    const auto& name = call.method_name();
    if (name != "start" && name != "pcm" && name != "mute" && name != "stop" &&
        name != "stats") {
      result->NotImplemented();
      return;
    }
    const auto* args =
        call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
    const auto* id = Read<std::string>(args, "stream_id");
    if (!id || id->empty() || id->size() > 180) {
      result->Error("INVALID_ARGUMENT", "Missing Viewer audio stream identity");
      return;
    }
    if (name == "start" || name == "mute") {
      const bool* muted = Read<bool>(args, "muted");
      if (!muted) {
        result->Error("INVALID_ARGUMENT", "Expected a mute flag");
        return;
      }
      if (name == "start")
        output_.Start(*id, *muted);
      else
        output_.Mute(*id, *muted);
    } else if (name == "pcm") {
      const auto* bytes = Read<std::vector<uint8_t>>(args, "data");
      if (!bytes || bytes->empty() || bytes->size() > 11520 ||
          bytes->size() % 2) {
        result->Error("INVALID_ARGUMENT",
                      "Expected one mono S16LE Opus decode block");
        return;
      }
      output_.Push(*id, bytes->data(), bytes->size());
    } else if (name == "stop") {
      output_.Stop(*id);
    } else {
      const auto s = output_.Stats(*id);
      result->Success(Value(Map{
          {Value("received_frames"), Value(s.received_frames)},
          {Value("dropped_frames"), Value(s.dropped_frames)},
          {Value("submitted_frames"), Value(s.submitted_frames)},
          {Value("engine_consumed_frames"), Value(s.consumed_frames)},
          {Value("queued_frames"), Value(s.queued_frames)},
          {Value("endpoint_buffer_frames"), Value(s.buffer_frames)},
          {Value("last_hresult"), Value(s.error)},
          {Value("muted"), Value(s.muted)},
          {Value("running"), Value(s.running)},
      }));
      return;
    }
    result->Success();
  });
}
WinAudio::~WinAudio() { channel_.SetMethodCallHandler(nullptr); }
