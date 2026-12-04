"""Opt in with scripts/e2e_m3.sh --case mirror-window on a logged-in Mac.

Exercise a real session using a disposable follower and a single allowlisted
project window. The host uses echo input. No user display is selected for mirroring.
"""
import contextlib
import json
import subprocess
import sys
import time

from test_macos_mirror import process, read, target_state


def build_helpers(root, work):
    screen, guardian, target = [work / name for name in ("rd-screen-helper", "rd-mirror-helper", "test-target")]
    subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", root / "crates/media/macos/Capture.swift",
                    "-o", screen], check=True)
    for binary, src in [(guardian, "crates/media/macos/MirrorDisplay.m"),
                        (target, "tests/interop/mirror_target.m")]:
        subprocess.run(["xcrun", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                        "-framework", "CoreGraphics", "-framework", "Foundation",
                        "-framework", "ColorSync", root / src, "-o", binary], check=True)
    return screen, target


def eventually(check, message):
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(0.07)
    raise AssertionError(message)


def exercise_mirror(env, login, work, root, node, start_session, secure):
    if sys.platform != "darwin":
        raise RuntimeError("mirror-window requires macOS ScreenCaptureKit and VideoToolbox")
    screen, target_binary = build_helpers(root, work)

    def helper(*args):
        return json.loads(subprocess.check_output([screen, *args]))

    assert helper("--preflight")["screen"], "Screen Recording permission required"

    def topology():
        return {d["display_id"]: (d["width"], d["height"], d["primary"]) for d in helper("--displays")["displays"]}

    existing = topology()
    with contextlib.ExitStack() as stack:
        target = stack.enter_context(process(target_binary))
        target_id = read(target)["id"]
        assert target_id not in existing
        before = target_state(target)
        assert before["master"] == target_id and not before["mirror"]
        window = stack.enter_context(process(screen, "--fixture-owner", "--fixture-pixel-chart", "--display", target_id))
        fixture = read(window)
        env = dict(env, RD_SCREEN_HELPER=str(screen), RD_SCREEN_FIXTURE="1", RD_INBOX=str(work / "inbox"),
                   RD_SCREEN_FIXTURE_PID=str(window.pid), RD_SCREEN_FIXTURE_ID=str(fixture["window_id"]),
                   RD_SCREEN_FIXTURE_DISPLAY_ID=target_id)
        host = node(stack, "host", dict(env, RD_IDENTITY_DIR=str(work / "host-identity")), "screen", input_backend="echo")
        viewer = node(stack, "viewer", dict(env, RD_IDENTITY_DIR=str(work / "viewer-identity")))
        hi = host.rpc("login", dict(login, name="isolated mirror host"))
        vi = viewer.rpc("login", dict(login, name="isolated mirror viewer"))
        host.event("heartbeat")
        viewer.event("heartbeat")
        sid = start_session(host, viewer, hi, vi, scopes=["view", "input"])
        _, caps = secure(host, viewer, sid, with_ready=True)
        assert caps["virtual_display_platform"] == "macos" and not caps["virtual_display_authorized"]
        assert caps["max_bitrate"] >= 150_000_000 and "manual" in caps["bitrate_modes"]
        viewer.event("media.video", lambda p: p["frames"] >= 3)
        selected = host.rpc("display.select", {"display_id": target_id})
        assert selected["display_id"] == target_id
        source = next(d for d in host.rpc("displays.list")["displays"] if d["display_id"] == target_id)
        caps = viewer.event("session.display_capabilities",
                            lambda p: all((p.get("native_display_size") or {}).get(k) == source[k] for k in ("width", "height")))
        # WindowServer can boot the disposable target into its larger fallback
        # mode. Exercise a resolution the selected target genuinely lacks.
        supported = {(item["width"], item["height"]) for item in caps["profile_formats"]}
        width, height = next(size for size in [(1920, 1200), (2560, 1440)] if size not in supported)
        wanted = {"width": width, "height": height, "fps": 60}
        matches = lambda m: all(m.get(k) == v for k, v in wanted.items())
        assert any(matches(m) for m in caps["mirror_profiles"])
        assert not any(matches(m) for m in caps["profile_formats"])
        mirror = dict(wanted, sid=sid, generation=1, target="host", mirror=True, select=True,
                      auto_remove_on_disconnect=True)
        denied = viewer.rpc("virtual_display.create", mirror, error=True)
        assert denied["data"]["code"] == "FORBIDDEN" and target_state(target) == before
        host.rpc("virtual_display.allow", dict(sid=sid, generation=1, enabled=True))
        viewer.event("session.display_capabilities", lambda p: p["virtual_display_authorized"])
        choices = viewer.rpc("virtual_display.list", dict(wanted, target="host", sid=sid, generation=1))
        assert choices["configurable"] and any(matches(m) for m in choices["supported_modes"])

        def create(params):
            result = viewer.rpc("virtual_display.create", params)
            assert result["selected"] and all(result["profile"][k] == params[k] for k in wanted)
            uid = result["display_id"]
            assert uid not in existing and uid != target_id
            assert target_state(target)["master"] == uid
            actual = next(d for d in host.rpc("displays.list")["displays"] if d["display_id"] == uid)
            assert (actual["width"], actual["height"], actual["scale"]) == (result["mode"]["width"], result["mode"]["height"], 2)
            assert all(result["stream_mode"][k] == params[k] for k in wanted)
            viewer.event("media.video", lambda p: p["width"] == params["width"] and p["height"] == params["height"])
            return uid

        master = create(mirror)
        rates = []
        for mbps in [3, 8, 15, 30, 50, 80, 150, None]:
            request = dict(wanted)
            if mbps is not None:
                request["bitrate"] = mbps * 1_000_000
            viewer.rpc("media.profile.request", request)
            ack = viewer.event("media.profile.result", lambda p: p["sid"] == sid)
            assert ack["applied"] and ack["bitrate_mode"] == ("auto" if mbps is None else "manual")
            if mbps is not None:
                assert ack["profile"]["bitrate"] == request["bitrate"]
            rates.append(ack["profile"]["bitrate"])
            if mbps is not None:
                time.sleep(2.05)  # The host enforces a two-second profile-switch interval.
        replacement = create(dict(mirror, width=1920, height=1080))
        assert replacement != master and master not in topology()
        low = create(dict(mirror, width=1280, height=720))
        assert low != replacement and replacement not in topology()
        low_actual = next(d for d in host.rpc("displays.list")["displays"] if d["display_id"] == low)
        assert (low_actual["width"], low_actual["height"], low_actual["scale"]) == (2560,1440,2)
        removed = viewer.rpc("virtual_display.remove", dict(sid=sid, generation=1, target="host", display_id=low))
        assert not removed.get("selection_error") and target_state(target) == before
        previous = selected["profile"]
        eventually(lambda: all(host.rpc("stats")["sent.video"][k] == previous[k] for k in ("width", "height")),
                   "capture did not return to the original test target")
        create(mirror)
        viewer.rpc("disconnect")
        for peer in (host, viewer):
            peer.event("session.closed", lambda p: p["sid"] == sid)
        eventually(lambda: target_state(target) == before, "disconnect did not release the mirror")
        after = topology()
        assert all(after.get(i) == state for i, state in existing.items())
    return {"source": "owned WindowServer display / single fixture window", "decoded": [width, height],
            "denied_before_host_approval": True, "restored_on_remove_and_disconnect": True,
            "bitrate_targets_bps": rates}
