#ifndef RUNNER_WIN_VIDEO_PIPE_H_
#define RUNNER_WIN_VIDEO_PIPE_H_

#include <string>

#include "win_video_decoder.h"

class WinVideoPipe {
 public:
  // Generation separates late raster acknowledgements from a new pipe client.
  using Start = std::function<void(uint64_t, bool)>;
  // False means the renderer can no longer present this generation.
  using Frame = std::function<bool(uint64_t, WinVideoFrame)>;
  using End = std::function<void(uint64_t, HRESULT)>;
  static HRESULT Open(ID3D11Device* device, Start start, Frame frame, End end,
                      std::unique_ptr<WinVideoPipe>* result);
  ~WinVideoPipe();
  const std::string& path() const;
  const std::string& token() const;
  bool hevc() const;
  void Presented(uint64_t generation, uint32_t pts, UINT width, UINT height);
  void Stop();

 private:
  struct State;
  explicit WinVideoPipe(std::unique_ptr<State> state);
  std::unique_ptr<State> state_;
};

#endif
