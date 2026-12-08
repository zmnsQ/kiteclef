# Windows desktop encoder release gate

`rd-platform.exe` runs a separate FFmpeg executable for Windows screen encoding.
The Flutter build output alone is not a complete Windows host release: an
installation without a compatible FFmpeg can connect for signaling but fail
before any desktop picture. The release step must stage it for each target
architecture before signing and making the distribution archive.

1. In a disposable Windows QA environment of the matching architecture, verify
   the pinned upstream download checksum and check the standalone executable
   against the approved build record. Check that it lists `h264_mf`, then
   that the actual app preflight can produce a test frame. Do not assume
   encoder registration means it works on the machine.
2. Use the verified standalone build with no private DLL dependencies. Keep
   upstream license notices and the corresponding source/build information
   for that exact binary in the approved notices directory. An executable
   hash is distinct from its ZIP hash. Verify distribution obligations for the
   selected build separately; this script is not a notice or license audit.
3. Before configuring the Windows build, set build-machine variables
   `RD_WIN_FFMPEG_EXE`, `RD_WIN_FFMPEG_SHA256`, and `RD_WIN_FFMPEG_NOTICES`
   to the corresponding approved inputs. Use a fresh CMake build directory
   when changing the approved inputs. Release and Profile installation will
   run the staging step automatically and fail if anything is missing or
   invalid. Debug remains available without the bundle step. Python 3 is a
   build-machine dependency only.

   To check staging separately on a clean, non-public bundle:

   ```powershell
   python scripts/stage-windows-encoder.py --arch arm64 --bundle <bundle-dir> --ffmpeg <verified-ffmpeg.exe> --sha256 <exe-sha256> --notices <verified-notices-dir>
   ```

   Use `--arch x64` for a native x64 package. Fail packaging if this step
   fails. The output contains `rd-platform.exe`, the sibling `ffmpeg.exe`,
   and `ffmpeg-notices/`. The script does not download anything or modify
   environment variables.
4. Sign and package the final files according to the existing process.
   Install the **actual outgoing archive** on a clean QA machine with no
   `RD_FFMPEG` or system FFmpeg. Test Mac→Windows and Windows→Mac separately:
   first visible and changing video, real mouse/keyboard interaction in a test
   window, and reconnect. Do not treat `session.ready` as a video or input pass.
