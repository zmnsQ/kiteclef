#ifndef RUNNER_WIN_AUDIO_H_
#define RUNNER_WIN_AUDIO_H_

#include <flutter/flutter_engine.h>
#include <flutter/method_channel.h>

#include "win_audio_output.h"

class WinAudio {
 public:
  explicit WinAudio(flutter::FlutterEngine* engine);
  ~WinAudio();

 private:
  using Value = flutter::EncodableValue;
  WinAudioOutput output_;
  flutter::MethodChannel<Value> channel_;
};

#endif  // RUNNER_WIN_AUDIO_H_
