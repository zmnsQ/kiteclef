"""Measure actual macOS Flutter raster and audio output in authenticated RTC sessions.

Run from any directory: python3 apps/client/tool/measure_native_media.py
Requires a logged-in macOS desktop, Flutter, Cargo, Go, Xcode and Screen Recording
permission for the isolated test window. Only that window is streamed, with no input
or clipboard grant. Audio in the synthetic case uses a muted application mixer.
"""

import argparse
import contextlib
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time

CLIENT = Path(__file__).resolve().parents[1]
ROOT = CLIENT.parent.parent
sys.path.insert(0, str(ROOT / "tests/interop"))
from m3 import Node, certificates, close_process, ephemeral_port, secure, start_session


def wait(check, label, timeout=25):
    deadline = time.monotonic() + timeout
    previous = None
    while time.monotonic() < deadline:
        try:
            previous = check()
        except (FileNotFoundError, ConnectionRefusedError, json.JSONDecodeError):
            previous = None
        if previous:
            return previous
        time.sleep(0.05)
    raise RuntimeError(f"timeout waiting for {label}")


def build_runner(work, entrypoint="tool/native_texture_harness.dart", *, release=False):
    # Build the dedicated Dart entrypoint outside the normal project. This
    # keeps a user's signed/debug desktop application and Flutter-generated
    # build settings intact. The native bundling phase sees the same Cargo
    # workspace layout and reuses its dependency cache.
    tree = work / "workspace"
    stage = tree / "apps/client"
    stage.mkdir(parents=True)
    for name in (
        "Cargo.toml",
        "Cargo.lock",
        "crates",
        "native",
        "protocol",
        "target",
    ):
        (tree / name).symlink_to(ROOT / name)
    for name in ("host", "viewer"):
        (tree / "apps" / name).symlink_to(ROOT / "apps" / name)
    for name in ("pubspec.yaml", "pubspec.lock", ".metadata"):
        shutil.copy2(CLIENT / name, stage / name)
    for name in ("assets", "lib", "macos", "tool"):
        shutil.copytree(
            CLIENT / name,
            stage / name,
            symlinks=True,
            ignore=shutil.ignore_patterns("ephemeral", "__pycache__", "xcuserdata"),
        )
    subprocess.run(
        [
            "flutter",
            "build",
            "macos",
            "--release" if release else "--debug",
            "--target",
            entrypoint,
        ],
        cwd=stage,
        check=True,
    )
    configuration = "Release" if release else "Debug"
    return stage / "build/macos/Build/Products" / configuration / "remote_desktop.app"


def run(args, work):
    entrypoint = (
        "tool/desk_app_harness.dart"
        if args.desktop_ui
        else "tool/native_texture_harness.dart"
    )
    runner = (
        args.runner or build_runner(work, entrypoint, release=args.release)
    ).resolve() / "Contents"
    control_binary = work / "control"
    subprocess.run(
        ["go", "build", "-o", control_binary, "./cmd/control"],
        cwd=ROOT / "services/control",
        check=True,
    )
    control_addr = f"127.0.0.1:{ephemeral_port()}"
    email = "texture@example.test"
    password = secrets.token_urlsafe(24)
    cert, key = certificates(work)
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith("RD_")
        and k
        not in {
            "DATABASE_URL",
            "CONTROL_KEY",
            "TURN_SECRET",
            "TURN_URLS",
            "TLS_KEY",
            "SEED_PASSWORD",
        }
    }

    def read_stats():
        return json.loads((work / "texture.json").read_text())

    def when(predicate, label):
        def check():
            stats = read_stats()
            return stats if predicate(stats) else None

        return wait(check, label)

    node_dir = runner / "Helpers"
    helper = str(runner / "Helpers/rd-screen-helper")
    env.update(
        RD_CA_DER=str(work / "ca.der"),
        RD_LOOPBACK_ICE="1",
        RD_INBOX=str(work / "inbox"),
    )
    with contextlib.ExitStack() as stack:

        def process(cmd, process_env, **kwargs):
            proc = subprocess.Popen(cmd, env=process_env, **kwargs)
            stack.callback(close_process, proc)
            return proc

        process(
            [control_binary],
            dict(
                env,
                CONTROL_ADDR=control_addr,
                TLS_CERT=str(cert),
                TLS_KEY=str(key),
                SEED_EMAIL=email,
                SEED_PASSWORD=password,
            ),
        )
        wait(
            lambda: socket.create_connection(
                ("127.0.0.1", int(control_addr.split(":")[1])), 0.2
            ).close()
            is None,
            "control listening",
        )
        fixture_env = {}
        if args.desktop_ui:
            config = work / "control.json"
            config.touch(mode=0o600)
            config.write_text(
                json.dumps(
                    {
                        "server": f"https://{control_addr}/v1",
                        "email": email,
                        "password": password,
                    }
                )
            )
        if not args.synthetic_only and not args.desktop_ui:
            owner = process(
                [helper, "--fixture-owner"],
                env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                text=True,
            )
            import selectors

            with selectors.DefaultSelector() as selector:
                selector.register(owner.stdout, selectors.EVENT_READ)
                if not selector.select(8):
                    raise RuntimeError("fixture did not publish its window")
            window = json.loads(owner.stdout.readline())["window_id"]
            fixture_env = dict(
                RD_SCREEN_HELPER=helper,
                RD_SCREEN_FIXTURE="1",
                RD_SCREEN_FIXTURE_ID=str(window),
                RD_SCREEN_FIXTURE_PID=str(owner.pid),
            )
        # LaunchServices activates the test window in the user's GUI session.
        # Launching its executable as an ordinary child can leave AppKit occluded.
        app = process(
            [
                "/usr/bin/open",
                "-n",
                "-W",
                "--env",
                f"RD_NATIVE_TEST_DIR={work}",
                str(runner.parent),
            ],
            env,
        )

        def stop_harness():
            (work / "stop").touch()
            try:
                app.wait(8)
            except subprocess.TimeoutExpired:
                close_process(app)

        stack.callback(stop_harness)
        if args.desktop_ui:
            result = wait(
                lambda: json.loads((work / "desk.json").read_text()),
                "DeskApp desktop session",
                timeout=65,
            )
            if not all(
                result.get(k)
                for k in (
                    "ok",
                    "dtls_verified",
                    "window_visible",
                    "texture_in_session_widget",
                )
            ):
                raise RuntimeError(f"DeskApp session failed: {result}")
            print(json.dumps(result, indent=2), flush=True)
            return result
        creds = wait(
            lambda: json.loads((work / "endpoint.json").read_text()),
            "macOS texture endpoint",
        )
        assert not os.stat(Path(creds["RD_NATIVE_MEDIA_SOCKET"]).parent).st_mode & 0o077
        bad = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        with bad:
            bad.settimeout(3)
            bad.connect(creds["RD_NATIVE_MEDIA_SOCKET"])
            bad.sendall(b"RDM1" + bytes(32) + b"\x01")
            assert bad.recv(4) == b"", "invalid token accepted"
        login = {
            "server": f"https://{control_addr}/v1",
            "email": email,
            "password": password,
        }
        measurements = []
        cases = ["synthetic"] if args.synthetic_only else ["synthetic", "h264", "hevc"]
        for case in cases:
            screen = case != "synthetic"
            if case == "hevc" and creds.get("RD_NATIVE_HEVC") != "1":
                measurements.append(
                    {"codec": "hevc", "skipped": "hardware decoder unavailable"}
                )
                continue
            with contextlib.ExitStack() as peers:
                h = Node(
                    peers,
                    "host",
                    dict(
                        env,
                        **(fixture_env if screen else {}),
                        RD_IDENTITY_DIR=str(work / f"h-{case}"),
                    ),
                    "screen" if screen else "synthetic",
                    node_dir=node_dir,
                )
                native_env = (
                    creds
                    if case == "hevc"
                    else {k: v for k, v in creds.items() if k != "RD_NATIVE_HEVC"}
                )
                v = Node(
                    peers,
                    "viewer",
                    dict(env, **native_env, RD_IDENTITY_DIR=str(work / f"v-{case}")),
                    node_dir=node_dir,
                )
                hi = h.rpc("login", dict(login, name="test host"))
                vi = v.rpc("login", dict(login, name="test viewer"))
                previous_stream = read_stats().get("video_stream_id")
                # Both processes use this Mac's wall clock only for cross-process
                # timestamps. Per-mode FPS uses monotonic elapsed time.
                connect_us = time.time_ns() // 1_000
                sid = start_session(
                    h, v, hi, vi, scopes=["view"] if screen else ["view", "audio"]
                )
                secure(h, v, sid)
                v.event("engine", lambda p: p["type"] == "presented")
                first = when(
                    lambda s: s["video_stream_id"] != previous_stream
                    and s["first_copy_unix_us"] >= connect_us,
                    "new connection's first Flutter raster frame",
                )
                connect_ms = round(
                    (first["first_copy_unix_us"] - connect_us) / 1_000, 1
                )
                if not screen:
                    s = when(
                        lambda s: s["presented_frames"] >= 75
                        and s["audio_played"] >= 40,
                        "synthetic texture and audio playback",
                    )
                    assert s["window_visible"], "Flutter window is occluded"
                    if args.release:
                        assert (
                            s.get("build_mode") == "release"
                        ), "test Runner is not optimized Release"
                    assert (
                        s["hardware_decode"]
                        and s["width"] == 320
                        and s["height"] == 180
                    )
                    assert s["muted"] and s["decode_errors"] == 0, s
                    measurements.append(
                        {
                            "source": "synthetic",
                            "connect_to_first_copy_ms": connect_ms,
                            **s,
                        }
                    )
                    print(json.dumps(measurements[-1]), flush=True)
                else:
                    caps = h.rpc("platform.probe")
                    display = next(
                        d for d in h.rpc("displays.list")["displays"] if d["primary"]
                    )
                    modes = [
                        (w, h, fps)
                        for w, h in [(1920, 1080), (2560, 1440), (3840, 2160)]
                        for fps in [30, 60]
                    ]
                    # Revisit a previously used decoder size and then change only its cadence.
                    modes.extend([(1920, 1080, 30), (1920, 1080, 60)])
                    for w, height, fps in modes:
                        profile = dict(
                            width=w,
                            height=height,
                            fps=fps,
                            bitrate={
                                1920: 18_000_000,
                                2560: 28_000_000,
                                3840: 45_000_000,
                            }[w],
                            codec=case,
                        )
                        if (
                            w > display["width"]
                            or height > display["height"]
                            or not any(
                                all(
                                    m[k] == profile[k]
                                    for k in ["width", "height", "fps", "codec"]
                                )
                                and m["hardware"]
                                for m in caps["formats"]
                            )
                        ):
                            measurements.append(
                                {
                                    **profile,
                                    "skipped": "exceeds attached screen or encoder",
                                }
                            )
                            continue
                        switch_at = time.monotonic()
                        assert h.rpc("media.profile.set", profile)["profile"] == profile
                        # Same dimensions can survive a cadence switch. Require a
                        # new raster callback *after* the Host acknowledged the change.
                        applied_us = time.time_ns() // 1_000
                        when(
                            lambda s: s["video_connected"]
                            and s["width"] == w
                            and s["height"] == height
                            and s["codec"] == case
                            and s["video_stream_id"] == first["video_stream_id"]
                            and s["last_copy_unix_us"] >= applied_us,
                            str(profile),
                        )
                        switch_ms = round((time.monotonic() - switch_at) * 1000)
                        sample0, t0 = read_stats(), time.monotonic()
                        host0 = h.rpc("stats")["sent.video"]
                        windows = []
                        steady = []
                        prev_host, prev_texture, mark = host0, sample0, t0
                        while True:
                            time.sleep(1)
                            sample1 = read_stats()
                            host1 = h.rpc("stats")["sent.video"]
                            now = time.monotonic()
                            span = now - mark
                            windows.append(
                                {
                                    "host_fps": round(
                                        (host1["count"] - prev_host["count"]) / span, 1
                                    ),
                                    "texture_fps": round(
                                        (
                                            sample1["presented_frames"]
                                            - prev_texture["presented_frames"]
                                        )
                                        / span,
                                        1,
                                    ),
                                    "capture_epoch": host1.get("capture_epoch"),
                                }
                            )
                            if host1.get("capture_epoch") == prev_host.get(
                                "capture_epoch"
                            ):
                                steady.append(windows[-1])
                            else:
                                steady.clear()
                            prev_host, prev_texture, mark = host1, sample1, now
                            if now - t0 >= args.seconds + 10 or (
                                now - t0 >= args.seconds and len(steady) >= 3
                            ):
                                break
                        elapsed = now - t0
                        viewer_stats = v.rpc("stats").get("video", {})
                        measured = {
                            key: round((sample1[key] - sample0[key]) / elapsed, 1)
                            for key in ["decoded_frames", "presented_frames"]
                        }
                        assert sample1["window_visible"], "Flutter window is occluded"
                        assert (
                            measured["presented_frames"] > 0
                            and sample1["decode_errors"] == 0
                        ), sample1
                        measurements.append(
                            {
                                **profile,
                                "build_mode": sample1.get("build_mode", "unknown"),
                                "host_fps": round(
                                    (host1["count"] - host0["count"]) / elapsed, 1
                                ),
                                "packet_gaps": viewer_stats.get("packet_gaps"),
                                "queue_drops": viewer_stats.get("queue_drops"),
                                "recovery_drops": viewer_stats.get("recovery_drops"),
                                "per_second": windows,
                                "steady_texture_fps": (
                                    round(
                                        sum(w["texture_fps"] for w in steady[-3:]) / 3,
                                        1,
                                    )
                                    if len(steady) >= 3
                                    else None
                                ),
                                "steady_host_fps": (
                                    round(
                                        sum(w["host_fps"] for w in steady[-3:]) / 3, 1
                                    )
                                    if len(steady) >= 3
                                    else None
                                ),
                                "decode_fps": measured["decoded_frames"],
                                "texture_fps": measured["presented_frames"],
                                "switch_verified_ms": switch_ms,
                                "connect_to_first_copy_ms": connect_ms,
                                "window_visible": sample1["window_visible"],
                                "app_active": sample1["app_active"],
                                "native_start_ms": round(sample1["first_copy_ms"]),
                                "sample_seconds": round(elapsed, 2),
                                "presented_frames": sample1["presented_frames"],
                            }
                        )
                        print(json.dumps(measurements[-1]), flush=True)
                v.rpc("disconnect")
                h.event("session.closed")
                when(
                    lambda s: not s["video_connected"] and not s["audio_running"],
                    "playback stop",
                )
        (work / "unmute").touch()
        when(lambda s: not s["muted"], "local speaker mute off after disconnect")
        (work / "stop").touch()
        assert app.wait(8) == 0
        assert not Path(creds["RD_NATIVE_MEDIA_SOCKET"]).exists()
        return measurements


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument(
        "--desktop-ui",
        action="store_true",
        help="verify the production DeskApp session canvas and audio with two bundled synthetic/echo nodes",
    )
    p.add_argument(
        "--release",
        action="store_true",
        help="compile an optimized Flutter/Swift/Rust release bundle",
    )
    p.add_argument("--runner", type=Path, help="prebuilt Flutter texture harness .app")
    p.add_argument(
        "--synthetic-only",
        action="store_true",
        help="run without Screen Recording permission",
    )
    p.add_argument(
        "--seconds", type=float, default=4, help="sampling interval per screen mode"
    )
    p.add_argument("--output", type=Path)
    args = p.parse_args()
    with tempfile.TemporaryDirectory(prefix="rd-native-e2e-") as temp:
        data = run(args, Path(temp))
    if args.output:
        args.output.write_text(json.dumps(data, indent=2) + "\n")
