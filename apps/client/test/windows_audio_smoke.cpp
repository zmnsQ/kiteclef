// Run with win_audio_output.cpp on a Windows workstation with a default output.
// Silent samples drive the real shared-mode endpoint without audible test
// sound.
#include <array>
#include <chrono>
#include <iostream>
#include <thread>

#include "../windows/runner/win_audio_output.h"

int main() {
  using namespace std::chrono_literals;
  WinAudioOutput audio;
  std::array<uint8_t, 1920> silence{};
  audio.Start("fixture/1", false);
  for (int i = 0; i < 70; ++i) {
    audio.Push("fixture/1", silence.data(), silence.size());
    std::this_thread::sleep_for(20ms);
  }
  const auto rendered = audio.Stats("fixture/1");
  std::cout << "received=" << rendered.received_frames
            << " submitted=" << rendered.submitted_frames
            << " engine_consumed=" << rendered.consumed_frames
            << " endpoint_buffer=" << rendered.buffer_frames
            << " dropped=" << rendered.dropped_frames
            << " hresult=" << rendered.error << '\n';
  if (!rendered.running || rendered.error || rendered.consumed_frames < 4800 ||
      rendered.submitted_frames < rendered.consumed_frames ||
      rendered.buffer_frames <= 0)
    return 1;
  audio.Mute("fixture/1", true);
  audio.Push("fixture/1", silence.data(), silence.size());
  std::this_thread::sleep_for(50ms);
  const auto muted = audio.Stats("fixture/1");
  if (!muted.muted || muted.running || muted.queued_frames ||
      muted.received_frames != rendered.received_frames)
    return 2;
  audio.Mute("fixture/1", false);
  for (int i = 0; i < 15; ++i) {
    audio.Push("fixture/1", silence.data(), silence.size());
    std::this_thread::sleep_for(20ms);
  }
  if (audio.Stats("fixture/1").consumed_frames <= muted.consumed_frames)
    return 3;
  audio.Start("fixture/2", false);
  audio.Push("fixture/1", silence.data(), silence.size());
  audio.Stop("fixture/1");
  audio.Push("fixture/2", silence.data(), 1);
  if (audio.Stats("fixture/2").received_frames) return 4;
  audio.Push("fixture/2", silence.data(), silence.size());
  if (audio.Stats("fixture/2").received_frames != 960) return 5;
  audio.Stop("fixture/2");
  audio.Push("fixture/2", silence.data(), silence.size());
  if (audio.Stats("fixture/2").running ||
      audio.Stats("fixture/2").received_frames)
    return 6;
  std::cout
      << "mute, resume, stale stream, malformed frame and disconnect passed\n";
  return 0;
}
