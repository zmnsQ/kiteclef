"""Run with python3 test_hidpi.py <compiled Capture.swift helper> on a 2x Mac display.

Uses ffmpeg/ffprobe and Screen Recording access. Only the helper's own window
is captured. Neither video nor images are written to disk.
"""
import contextlib
import json
import os
import signal
import statistics
import struct
import subprocess
import sys


@contextlib.contextmanager
def process(args, **options):
    child = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, **options)
    try:
        yield child
    finally:
        child.stdin.close()
        try:
            child.wait(timeout=1)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
        child.stdout.close()


def measure(helper, screen, window, env, size, codec):
    width, height = size
    settings = ["--width", str(width), "--height", str(height), "--fps", "60",
                "--codec", codec, "--bitrate", str(max(100000, width * height * 45_000_000 // (3840 * 2160)))]
    check = json.loads(subprocess.check_output([helper, "--preflight", "--display", screen, *settings]))
    assert check["screen"] and check["encoder"]["hardware"], "hardware preflight unavailable"
    args = [helper, "--fixture-window", "--display", screen, "--timed-output",
            "--encoder-stats", "--capture-timing", "--watch-stdin", *settings]
    with process(args, env=env) as capture:
        assert capture.stdout.read(4) == b"RDS4"
        prefix = bytearray()
        latency, delivery, times = [], [], []
        for i in range(34):
            _, pts, elapsed, delivered, actual_w, actual_h, n = struct.unpack(
                ">QQQQIII", capture.stdout.read(44))
            assert (actual_w, actual_h) == size and 0 < n <= 8_000_000
            au = capture.stdout.read(n)
            assert len(au) == n
            if i < 3:
                prefix.extend(au)
            else:
                latency.append(elapsed / 1e6)
                times.append(pts)
                if delivered != 2**64 - 1:
                    delivery.append(delivered / 1e6)
    info = json.loads(subprocess.check_output(
        ["ffprobe", "-v", "error", "-show_entries", "stream=width,height,codec_name",
         "-of", "json", "pipe:"], input=prefix))["streams"][0]
    assert (info["width"], info["height"], info["codec_name"]) == (width, height, codec)
    plane = subprocess.check_output(["ffmpeg", "-nostdin", "-v", "error", "-i", "pipe:",
                                    "-frames:v", "1", "-vf", "extractplanes=y", "-f", "rawvideo", "pipe:"],
                                   input=prefix)
    middle = (height // 2) * width + width // 2
    line = plane[middle - 32:middle + 32]
    contrast = abs(statistics.mean(line[::2]) - statistics.mean(line[1::2]))
    full = width == 2 * window["logical_width"]
    assert (contrast > 120 if full else contrast < 25), "decoded pixel chart disagrees with scaling"
    assert times == sorted(set(times))
    print(json.dumps(dict(codec=codec, coded_pixels=size, logical_points=[window["logical_width"],
          window["logical_height"]], actual_encoder=check["encoder"], luma_difference=round(contrast, 1),
          encode_median_ms=round(statistics.median(latency), 2),
          capture_delivery_median_ms=round(statistics.median(delivery), 2) if delivery else None)))


def main(helper):
    def timeout(*_):
        raise TimeoutError("fixture timeout")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(20)
    displays = json.loads(subprocess.check_output([helper, "--displays"]))["displays"]
    d = next((d for d in displays if d["scale"] == 2 and d["refresh_hz"] >= 59.9
              and max(d["width"],d["height"]) <= 5120
              and d["width"] * d["height"] <= 5120 * 2880), None)
    if d is None:
        sys.exit("requires a 2x, 60 Hz display inside the supported encoder pixel budget")
    screen = d["display_id"]
    with process([helper, "--fixture-owner", "--fixture-pixel-chart", "--display", screen]) as owner:
        window = json.loads(owner.stdout.readline())
        assert window["scale"] == 2 and window["logical_width"] * 2 == d["width"]
        env = dict(os.environ, RD_SCREEN_FIXTURE_PID=str(owner.pid),
                   RD_SCREEN_FIXTURE_ID=str(window["window_id"]))
        cases = [("h264", 2), ("hevc", 1)]
        if d["width"] * d["height"] <= 3840 * 2160 and max(d["width"], d["height"]) <= 4096:
            cases.insert(1, ("h264", 1))
        for codec, divisor in cases:
            signal.alarm(30)
            measure(helper, screen, window, env, (d["width"] // divisor, d["height"] // divisor), codec)
    signal.alarm(0)


if __name__ == "__main__":
    main(os.path.abspath(sys.argv[1]))
