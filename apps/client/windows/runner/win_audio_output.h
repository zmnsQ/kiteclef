#ifndef RUNNER_WIN_AUDIO_OUTPUT_H_
#define RUNNER_WIN_AUDIO_OUTPUT_H_

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>

struct WinAudioStats {
  int64_t received_frames = 0;
  int64_t dropped_frames = 0;
  int64_t submitted_frames = 0;
  int64_t consumed_frames = 0;
  int64_t queued_frames = 0;
  int64_t buffer_frames = 0;
  int64_t error = 0;
  bool muted = false;
  bool running = false;
};

// One Flutter engine owns one render stream. The platform thread never owns
// an audio COM interface. Frames use signed little-endian mono PCM at 48 kHz.
class WinAudioOutput {
 public:
  WinAudioOutput();
  ~WinAudioOutput();
  WinAudioOutput(const WinAudioOutput&) = delete;
  WinAudioOutput& operator=(const WinAudioOutput&) = delete;
  void Start(const std::string& stream, bool muted);
  void Mute(const std::string& stream, bool muted);
  void Stop(const std::string& stream);
  void Push(const std::string& stream, const uint8_t* data, size_t size);
  WinAudioStats Stats(const std::string& stream);

 private:
  struct Worker;
  std::unique_ptr<Worker> worker_;
};

#endif  // RUNNER_WIN_AUDIO_OUTPUT_H_
