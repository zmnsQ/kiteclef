"""Exercise the same private JSON-RPC used by the desktop frontend, over real TLS."""

import argparse
import base64
import contextlib
import hashlib
import json
import os
import pathlib
import queue
import secrets
import selectors
import shutil
import socket
import subprocess
import struct
import tempfile
import sys
import threading
import time
import uuid

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCOPES = [
    "view",
    "audio",
    "input",
    "clipboard.read",
    "clipboard.write",
    "file.read",
    "file.write",
]


def ephemeral_port(udp=False):
    with socket.socket(type=socket.SOCK_DGRAM if udp else socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def close_process(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


class Node:
    def __init__(self, stack, role, env, source="synthetic", *, node_dir=None, input_backend=None):
        args = [(node_dir or ROOT / "target/debug") / ("rd-" + role), "--rpc", "--source", source]
        if role == "host" and input_backend is not None:
            args.extend(["--input-backend", input_backend])
        self.proc = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            encoding="utf8",
            env=env,
            bufsize=1,
        )
        stack.callback(close_process, self.proc)
        self.q = queue.Queue()
        self.pending = []
        self.history = []
        self.role = role
        self.sid = None
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        try:
            for line in self.proc.stdout:
                msg = json.loads(line)
                if "method" in msg:
                    p = msg["params"]
                    self.history.append(
                        (
                            msg["method"],
                            p
                            if msg["method"] in ("session.closed", "engine")
                            else None,
                        )
                    )
                self.q.put(msg)
        finally:
            self.q.put({"exit": True})

    def wait(self, predicate, timeout=25):
        end = time.monotonic() + timeout
        for i, item in enumerate(self.pending):
            if predicate(item):
                return self.pending.pop(i)
        while time.monotonic() < end:
            try:
                msg = self.q.get(timeout=max(0.01, end - time.monotonic()))
            except queue.Empty:
                break
            if msg.get("exit"):
                raise RuntimeError(f"{self.role} exited {self.proc.poll()}")
            if predicate(msg):
                return msg
            self.pending.append(msg)
            if msg.get("method") == "session.closed":
                print(self.role, "closed", msg["params"], file=sys.stderr)
        raise RuntimeError(f"{self.role} timeout, recent events {self.history[-9:]}")

    def rpc(self, method, params=None, error=False):
        params = dict(params or {})
        if method.startswith(("input.", "clipboard.", "file.")) or method in (
            "stats",
            "session.permissions.get",
            "session.permissions.set",
            "privacy.set",
            "mute.set",
            "preview.presented",
            "media.profile.set",
            "media.profile.request",
            "display.select",
            "host_input_lock.set",
            "virtual_display.create",
            "virtual_display.remove",
            "disconnect",
        ):
            params = {"sid": self.sid, "generation": 1, **params}
        rid = str(uuid.uuid4())
        self.proc.stdin.write(
            json.dumps(
                {"jsonrpc": "2.0", "id": rid, "method": method, "params": params or {}}
            )
            + "\n"
        )
        self.proc.stdin.flush()
        res = self.wait(lambda m: m.get("id") == rid)
        if error:
            assert "error" in res, method
            return res["error"]
        if "error" in res:
            raise RuntimeError(f"{self.role} {method}: {res['error']}")
        if method in ("connect", "approve"):
            self.sid = res["result"]["sid"]
        return res["result"]

    def event(self, method, check=lambda p: True, timeout=25):
        return self.wait(
            lambda m: m.get("method") == method and check(m["params"]), timeout
        )["params"]


def checked(cmd):
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


def certificates(w):
    cert, key = w / "server.pem", w / "server.key"
    checked(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-days",
            "1",
            "-subj",
            "/CN=RD local test CA",
            "-addext",
            "basicConstraints=critical,CA:TRUE",
            "-addext",
            "keyUsage=critical,keyCertSign,cRLSign",
            "-addext",
            "subjectKeyIdentifier=hash",
            "-keyout",
            w / "ca.key",
            "-out",
            w / "ca.pem",
        ]
    )
    checked(
        [
            "openssl",
            "req",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-subj",
            "/CN=localhost",
            "-keyout",
            key,
            "-out",
            w / "server.csr",
        ]
    )
    (w / "ext").write_text(
        "basicConstraints=critical,CA:FALSE\nsubjectAltName=IP:127.0.0.1,DNS:localhost\n"
        "keyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n"
        "subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid:always\n"
    )
    checked(
        [
            "openssl",
            "x509",
            "-req",
            "-in",
            w / "server.csr",
            "-CA",
            w / "ca.pem",
            "-CAkey",
            w / "ca.key",
            "-CAcreateserial",
            "-days",
            "1",
            "-extfile",
            w / "ext",
            "-out",
            cert,
        ]
    )
    checked(
        [
            "openssl",
            "x509",
            "-in",
            w / "ca.pem",
            "-outform",
            "DER",
            "-out",
            w / "ca.der",
        ]
    )
    return cert, key


def start_session(h, v, hi, vi, approve=True, scopes=SCOPES):
    common = {"scopes": scopes}
    sid = v.rpc(
        "connect", dict(common, peer_id=hi["device_id"], pinned_key=hi["public_key"])
    )["sid"]
    h.event("session.invited", lambda p: p["sid"] == sid)
    if approve:
        h.rpc(
            "approve",
            dict(common, sid=sid, peer_id=vi["device_id"], pinned_key=vi["public_key"]),
        )
    return sid


def secure(h, v, sid, *, with_ready=False):
    for n in (h, v):
        cert = n.event("dtls.verified", lambda p: p["sid"] == sid)
        assert cert["signed"] == cert["der"] == cert["sdp"]
    ready = [n.event("session.ready", lambda p: p["sid"] == sid) for n in (h, v)]
    return ready if with_ready else [p["path"] for p in ready]


def framebuffer(frame):
    jpeg = base64.b64decode(frame["data"], validate=True)
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        raise RuntimeError(
            "ffmpeg required to verify the JPEG preview in an offscreen RGB framebuffer"
        )
    preview = subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-f",
            "mjpeg",
            "-i",
            "pipe:0",
            "-frames:v",
            "1",
            "-vf",
            "scale=320:180",
            "-pix_fmt",
            "rgb24",
            "-f",
            "rawvideo",
            "pipe:1",
        ],
        input=jpeg,
        capture_output=True,
        timeout=5,
        check=True,
    )
    assert len(preview.stdout) == 320 * 180 * 3 and max(preview.stdout) > min(
        preview.stdout
    )


def engine_trace(nodes, session_id, validator):
    count = 0
    for node in nodes:
        events = [
            p for name, p in node.history if name == "engine" and p["sid"] == session_id
        ]
        kinds = [p["type"] for p in events]
        assert kinds[:4] == ["probe", "capabilities", "start", "ready"], kinds
        assert kinds[-2:] == ["stop", "stopped"], kinds
        if node.role == "viewer":
            assert "presented" in kinds, kinds
        for p in events:
            if validator:
                validator.validate(p)
        count += len(events)
    return count


def renderer_disconnect(env, login, work):
    """Authenticate a real binary H.264 AU, close the pipe, then display JPEG in the same session."""
    with contextlib.ExitStack() as stack:
        directory = pathlib.Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="rd-render-", dir="/tmp")))
        listener = stack.enter_context(socket.socket(socket.AF_UNIX))
        path = directory / "s"
        listener.bind(str(path))
        path.chmod(0o600)
        listener.listen(1)
        listener.settimeout(12)
        token = secrets.token_bytes(32)
        env = dict(env, RD_INBOX=str(work/"inbox"), RD_LOOPBACK_ICE="1", RD_IDENTITY_DIR=str(work/"render-identity"))
        host = Node(stack, "host", env)
        viewer = Node(stack, "viewer", dict(env, RD_NATIVE_MEDIA_SOCKET=str(path), RD_NATIVE_MEDIA_TOKEN=token.hex(), RD_NATIVE_HEVC="0"))
        hi = host.rpc("login", dict(login, name="test capture"))
        vi = viewer.rpc("login", dict(login, name="test renderer"))
        sid = start_session(host, viewer, hi, vi, scopes=["view"])
        secure(host, viewer, sid)
        connection, _ = listener.accept()
        with connection, connection.makefile("rb") as wire:
            connection.settimeout(5)
            assert wire.read(37) == b"RDM1" + token + b"\x01"
            connection.sendall(b"OKAY")
            size, pts, flags = struct.unpack(">IIB", wire.read(9))
            assert flags == 1 and 0 < size <= 8_000_000
            au = wire.read(size)
            assert len(au) == size and au.startswith(b"\x00\x00\x00\x01")
        viewer.event("media.renderer", lambda p: p.get("active") is False)
        frame = viewer.event("media.preview",lambda p:p["sid"] == sid)
        framebuffer(frame)
        viewer.rpc("preview.presented",{"frame_id":frame["frame_id"]})
        viewer.event("engine",lambda e:e["type"]=="presented")
        viewer.rpc("disconnect")
        return {"authenticated_annex_b_bytes":size, "rtp_timestamp":pts, "jpeg_fallback_presented":True}


def exercise(env, login, w, relay=False, fault="", screen=False, validator=None):
    with contextlib.ExitStack() as stack:
        env = dict(env, RD_INBOX=str(w / "inbox"), RD_LOOPBACK_ICE="1")
        env["RD_IDENTITY_DIR"] = str(w / ("identity-" + str(uuid.uuid4())))
        if relay:
            env["RD_FORCE_TURN"] = "1"
        # For a direct run, enroll a third device, take it offline and check the approved
        # proxy's exact 102-byte magic packet at a loopback-only test socket.
        wake_sink = None
        if not relay and not fault and not screen:
            sleeper = Node(stack, "host", dict(env, RD_IDENTITY_DIR=str(w / "sleeper")))
            sleeping = sleeper.rpc("login", dict(login, name="sleeping device"))
            close_process(sleeper.proc)
            wake_sink = stack.enter_context(
                socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            )
            wake_sink.bind(("127.0.0.1", 0))
            wake_sink.settimeout(4)
            wake_map = w / "wake-map.json"
            mac = [2, 0, 0, 0, 0, 1]
            wake_map.write_text(
                json.dumps(
                    {
                        sleeping["device_id"]: {
                            "mac": mac,
                            "destination": f"127.0.0.1:{wake_sink.getsockname()[1]}",
                        }
                    }
                )
            )
            env["RD_WOL_MAP"] = str(wake_map)
        if screen:
            # Fail exactly one otherwise-supported start to exercise rollback
            # after the old macOS capture has been cleanly reaped.
            actual = env["RD_SCREEN_HELPER"]
            shim = w / "fixture-capture-helper"
            shim.write_text(
                "#!" + sys.executable + "\nimport os, sys\n"
                "args=sys.argv[1:]\n"
                f"reject_smooth={str(w / 'reject-smooth-once')!r}\n"
                "if '--preflight' not in args and '--bitrate' in args and args[args.index('--bitrate')+1]=='8000000' and os.path.isfile(reject_smooth):\n"
                "    os.unlink(reject_smooth)\n    sys.exit(67)\n"
                "if '--preflight' not in args and '--bitrate' in args and args[args.index('--bitrate')+1]=='99999123': sys.exit(67)\n"
                f"path={actual!r}\nos.execv(path,[path,*args])\n"
            )
            shim.chmod(0o700)
            env["RD_SCREEN_HELPER"]=str(shim)
            # Keep one moving window alive while the Host replaces its capture pipeline.
            fixture = subprocess.Popen(
                [env["RD_SCREEN_HELPER"], "--fixture-owner"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env, text=True,
            )
            stack.callback(close_process, fixture)
            with selectors.DefaultSelector() as selector:
                selector.register(fixture.stdout, selectors.EVENT_READ)
                if not selector.select(8):
                    raise TimeoutError("timed out creating the ScreenCaptureKit test window")
            env["RD_SCREEN_FIXTURE_ID"] = str(json.loads(fixture.stdout.readline())["window_id"])
            env["RD_SCREEN_FIXTURE_PID"] = str(fixture.pid)
        h = Node(stack, "host", env, "screen" if screen else "synthetic")
        v = Node(
            stack,
            "viewer",
            dict(
                {k: v for k, v in env.items() if k != "RD_WOL_MAP"},
                RD_INTEROP_FAULT=fault,
            ),
        )
        hi = h.rpc("login", dict(login, name="test host"))
        vi = v.rpc("login", dict(login, name="test viewer"))
        h.event("heartbeat")
        v.event("heartbeat")
        h.event(
            "presence",
            lambda p: p["device_id"] == vi["device_id"] and p["state"] == "online",
        )
        if wake_sink:
            wake = v.rpc("wake", {"device_id": sleeping["device_id"]})
            assert wake["state"] == "queued"
            packet, _ = wake_sink.recvfrom(200)
            assert packet == b"\xff" * 6 + bytes(mac) * 16
            for _ in range(20):
                job = v.rpc("wake.status", {"wake_id": wake["wake_id"]})
                if job["state"] == "sent":
                    break
                time.sleep(0.05)
            assert job["state"] == "sent"
        assert hi["public_key"] != vi["public_key"]
        assert {d["device_id"] for d in v.rpc("devices.list")["devices"]} >= {
            hi["device_id"],
            vi["device_id"],
        }
        status = v.rpc(
            "engine.probe", {"preferred": "bridge.gamestream", "allow_fallback": True}
        )
        assert (
            status["selected"] == "builtin.rtc"
            and not status["engines"][1]["available"]
        )
        denied = v.rpc(
            "connect",
            {
                "preferred": "bridge.gamestream",
                "peer_id": hi["device_id"],
                "pinned_key": hi["public_key"],
                "scopes": ["view"],
            },
            error=True,
        )
        assert denied["data"]["code"] == "CAPABILITY_UNAVAILABLE"
        if screen:
            sid = start_session(h, v, hi, vi, scopes=["view"])
            _, viewer_ready = secure(h, v, sid, with_ready=True)
            assert viewer_ready["remote_profiles"] and viewer_ready["extended_profiles"]
            wire_modes = {(p["width"], p["height"], p["fps"]): p for p in viewer_ready["profile_formats"]}
            frame = v.event("media.preview", lambda p: p["sid"] == sid)
            framebuffer(frame)
            v.rpc("preview.presented", {"frame_id": frame["frame_id"]})
            v.event("engine", lambda p: p["type"] == "presented")
            video = v.event("media.video", lambda p: p["frames"] >= 10)
            assert video["source_ms"] is None
            inventory = h.rpc("displays.list")["displays"]
            primary = next(d for d in inventory if d["primary"])
            caps = h.rpc("platform.probe")
            assert not h.rpc("virtual_display.list")["configurable"]
            # Exercise a reversible active-stream reselect even on a single-monitor machine.
            assert h.rpc("display.select", {"display_id": primary["display_id"]})["display_id"] == primary["display_id"]
            h.rpc("display.select", {"display_id": "disconnected-test-screen"}, error=True)
            v.rpc("display.select", {"display_id": primary["display_id"]}, error=True)
            h.rpc("host_input_lock.set", {"enabled": True}, error=True)
            request = "media.profile.request"
            stale = v.rpc(request, {"preset": "hd", "generation": 0}, error=True)
            assert stale["data"]["code"] == "STALE_GENERATION"
            invalid = v.rpc(request, {"preset": "invalid"}, error=True)
            assert "unknown preset" in invalid["message"]
            wrong_role = h.rpc(request, {"preset": "hd"}, error=True)
            assert wrong_role["data"]["code"] == "CAPABILITY_UNAVAILABLE"
            tested = {
                (m["width"], m["height"], m["fps"])
                for m in caps["formats"] if m["hardware"] and m["codec"] == "h264"
            }
            eligible = set(wire_modes) & tested
            assert (1920,1080,60) in eligible, "requires a 1080p60 capture surface"
            presets = {
                (1920,1080,30): ("smooth",8),
                (1920,1080,60): ("hd",18),
                (2560,1440,60): ("qhd",28),
                (3840,2160,60): ("uhd",45),
            }
            # Exercise every advertised physical aspect ratio plus the highest
            # real refresh for each raster. Finish with the legacy cadence pair.
            resolutions = {(w,h) for w,h,_ in eligible if w >= 1920}
            modes = sorted({(w,h,60) for w,h in resolutions if (w,h,60) in eligible}
                           | {(w,h,max(r for x,y,r in eligible if (x,y)==(w,h))) for w,h in resolutions})
            modes.extend([(1920,1080,30), (1920,1080,60)])
            def result_for(preset):
                return v.event(
                    "media.profile.result",
                    lambda p: p["sid"] == sid and p["generation"] == 1 and p["preset"] == preset,
                )

            switched = []
            for width, height, requested_fps in modes:
                before = v.rpc("stats").get("video", {}).get("frames", 0)
                old_epoch = h.rpc("stats").get("sent.video", {}).get("capture_epoch", -1)
                mode = (width, height, requested_fps)
                profile = dict(wire_modes[mode])
                preset = None
                if mode in presets:
                    preset, mbps = presets[mode]
                    profile["bitrate"] = mbps*1_000_000
                switch_start = time.monotonic()
                v.rpc(request, {"preset": preset} if preset else profile)
                ack = result_for(preset)
                assert ack["applied"] and ack["profile"] == profile, ack
                h.event("capture.changed", lambda p: p["sid"] == sid and p["generation"] == 1 and p["settings"]["profile"] == profile)
                # A width alone cannot distinguish 1080p30 and 1080p60. Measure
                # transition latency separately, then sample one actual source epoch.
                for _ in range(100):
                    host_start = h.rpc("stats").get("sent.video", {})
                    if host_start.get("capture_epoch", -1)>old_epoch and host_start.get("pipe_pulled",0) >= 15:
                        break
                    time.sleep(0.05)
                else:
                    raise AssertionError("new capture epoch produced no frames")
                assert host_start["capture_epoch"] == old_epoch + 1, "capture restarted during handoff"
                settled_ms=round((time.monotonic()-switch_start)*1000)
                v.event("media.video", lambda p: (p["width"], p["height"]) == (width, height) and p["frames"] > before + 10)
                baseline = v.rpc("stats")["video"]
                host_start = h.rpc("stats")["sent.video"]
                start = time.monotonic()
                time.sleep(3)
                current = v.rpc("stats")["video"]
                host_video = h.rpc("stats")["sent.video"]
                elapsed = time.monotonic() - start
                sent_before=host_start["count"]
                sent_after=host_video["count"]
                assert host_video["capture_epoch"] == host_start["capture_epoch"], "capture unexpectedly restarted"
                assert host_video["source_pts_ns"] > host_start["source_pts_ns"], "duplicate source PTS"
                assert (current["width"], current["height"]) == (width, height)
                assert current["frames"] > baseline["frames"]
                switched.append({
                    "width": width, "height": height,
                    "requested_fps": requested_fps, "viewer_preset": preset, "viewer_applied": ack["applied"],
                    "sample_seconds": round(elapsed, 2),
                    "capture_epoch": host_video["capture_epoch"], "switch_through_15_frames_ms": settled_ms,
                    "source_fps": round((host_video["source_sequence"]-host_start["source_sequence"])/elapsed,1),
                    "pipe_fps": round((host_video["pipe_pulled"]-host_start["pipe_pulled"])/elapsed,1),
                    "source_pts_span_ms":round((host_video["source_pts_ns"]-host_start["source_pts_ns"])/1e6),

                    "sample_fps": round((current["frames"] - baseline["frames"]) / elapsed, 1),
                    "host_sent_fps": round((sent_after - sent_before) / elapsed, 1),
                    "decoded_frames": current["frames"],
                    "target_bitrate": profile["bitrate"],
                    "capture_interval_ms": round(host_video["source_interval_ms"], 2),
                    "packetize_send_ms": round(host_video["packetize_send_ms"], 2),
                    **{k: current.get(k) for k in ("packet_gaps", "queue_drops", "recovery_drops", "stale_drops")},
                })
            if len(switched)>=2 and [(m["width"],m["requested_fps"]) for m in switched[-2:]] == [(1920,30),(1920,60)]:
                slower,faster=switched[-2:]
                for metric in ("source_fps","pipe_fps","host_sent_fps","sample_fps"):
                    assert faster[metric] > slower[metric]*1.35, f"30 to 60 cadence regression: {metric}: {slower} -> {faster}"
            # Reject one otherwise valid remote switch in the capture worker.
            # The Host must report its failure and resume the previous live source.
            fault_file = w / "reject-smooth-once"
            fault_file.touch()
            last_capture = h.rpc("stats")["sent.video"]["capture_epoch"]
            v.rpc(request, {"preset": "smooth"})
            rejected = result_for("smooth")
            assert rejected["applied"] is False and not fault_file.exists(), rejected
            for _ in range(100):
                restored = h.rpc("stats")["sent.video"]
                if restored["capture_epoch"] == last_capture + 1 and restored["pipe_pulled"] >= 15:
                    break
                time.sleep(.05)
            else:
                raise AssertionError("remote preset failure did not restore capture")
            frame_count = v.rpc("stats")["video"]["frames"]
            v.event("media.video", lambda p: p["frames"] > frame_count + 10 and (p["width"],p["height"]) == (1920,1080))
            h.rpc("media.profile.set",{"width":3840,"height":2160,"fps":60,"bitrate":12000000,"codec":"hevc"},error=True)
            stable = h.rpc("stats")["sent.video"]
            h.rpc("media.profile.set", {**profile, "bitrate":99_999_123}, error=True)
            for _ in range(100):
                resumed=h.rpc("stats")["sent.video"]
                if resumed["capture_epoch"]==stable["capture_epoch"]+1 and resumed["pipe_pulled"]>12:
                    break
                time.sleep(0.05)
            else:
                raise AssertionError("previous capture did not recover after failed profile")
            if primary.get("refresh_hz", 0) and primary["refresh_hz"] < 143:
                assert (3840,2160,144) not in wire_modes
                v.rpc(request, {"preset":"uhd144"})
                high = result_for("uhd144")
                assert high["applied"] is False and "CAPABILITY_UNAVAILABLE" in high["reason"], high
            frames=v.rpc("stats")["video"]["frames"]
            v.event("media.video",lambda p:p["frames"]>frames+10)
            v.rpc("input.key", {"usage": 4, "down": True}, error=True)
            v.rpc("disconnect")
            for node in (h, v):
                node.event("session.closed", lambda p: p["sid"] == sid)
            n = engine_trace((h, v), sid, validator)
            return {
                "engine_events": n,
                "source": "ScreenCaptureKit own test window / VideoToolbox H.264",
                "confirmed_profile_switches": switched,
                "viewer_rejected_failed_capture": True,
                "failed_replacement_restored": True,
                "video": video,
                "audio": "scope not granted",
            }
        if fault == "revoked":
            sid = start_session(h, v, hi, vi, approve=False)
            h.rpc("devices.revoke", {"device_id": vi["device_id"]})
            h.rpc(
                "approve",
                {
                    "sid": sid,
                    "peer_id": vi["device_id"],
                    "pinned_key": vi["public_key"],
                    "scopes": SCOPES,
                },
                error=True,
            )
            h.rpc("input.key", {"usage": 4, "down": True}, error=True)
            assert not any(
                e.startswith("media.") or e == "input.state"
                for e, _ in h.history + v.history
            )
            return {"negative": fault, "blocked_before_media_and_input": True}
        sid = start_session(h, v, hi, vi)
        if fault:
            closed = v.event("session.closed", timeout=55)
            reason = f"{closed.get('reason', '')}: {closed.get('detail', '')}".strip(": ")
            if fault == "tamper":
                assert "UNAUTHENTICATED" in reason, closed
            if fault == "fingerprint":
                hclosed = h.event("session.closed", timeout=55)
                hreason = f"{hclosed.get('reason', '')}: {hclosed.get('detail', '')}".strip(": ")
                reasons = [reason, hreason]
                assert any("DTLS" in r or "fingerprint" in r for r in reasons), reasons
                reason = " | ".join(reasons)
            if fault == "stale":
                assert "STALE_GENERATION" in reason, closed
            assert not any(
                e == "session.ready" or e.startswith("media.") or e == "input.state"
                for e, _ in h.history + v.history
            )
            return {
                "negative": fault,
                "reason": reason,
                "blocked_before_media_and_input": True,
            }
        paths = secure(h, v, sid)
        assert (
            "STALE_GENERATION"
            in v.rpc(
                "input.key", {"usage": 4, "down": True, "generation": 2}, error=True
            )["message"]
        )
        assert all(p["badge"] == ("RELAY" if relay else "LAN") for p in paths), paths
        if relay:
            assert all(p["local_type"] == p["remote_type"] == "relay" for p in paths)
        v.rpc("input.key", {"usage": 4, "down": True})
        h.event("input.state", lambda p: p["state"]["keys"] == [4])
        v.rpc("input.state", {"keys": [], "buttons": []})
        h.event("input.state", lambda p: p["state"]["keys"] == [])
        v.rpc("input.motion", {"x_total": 14, "y_total": -7})
        h.event("input.motion", lambda p: (p["dx"], p["dy"]) == (14, -7))
        for sender, dest, text in [(v, h, "viewer → host"), (h, v, "host → viewer")]:
            sender.rpc("clipboard.set", {"text": text})
            dest.event(
                "clipboard.changed", lambda p, expected=text: p["text"] == expected
            )
            assert dest.rpc("clipboard.set", {"text": text})["suppressed"]
        pcm = v.event("media.pcm")
        assert (
            pcm["channels"] == 1
            and pcm["rate"] == 48000
            and len(base64.b64decode(pcm["data"])) == 1920
        )
        frame = v.event("media.preview")
        framebuffer(frame)
        v.rpc("preview.presented", {"frame_id": frame["frame_id"]})
        v.event("engine", lambda p: p["type"] == "presented")
        data = secrets.token_bytes(2 * 1024 * 1024)
        src = w / ("payload-" + str(uuid.uuid4()) + ".bin")
        src.write_bytes(data)
        offer = v.rpc("file.send", {"path": str(src)})
        h.event("file.offered")
        h.rpc("file.accept", {"file_id": offer["file_id"]})
        v.event("file.progress", lambda p: p["next_offset"] > 0)
        v.rpc("file.pause")
        v.rpc("disconnect")
        h.event("session.closed", lambda p: p["sid"] == sid)
        sid = start_session(h, v, hi, vi)
        secure(h, v, sid)
        v.rpc("file.send", {"path": str(src), "file_id": offer["file_id"]})
        h.event("file.offered", lambda p: p["file_id"] == offer["file_id"])
        preview = v.event("media.preview", lambda p: p["sid"] == sid)
        framebuffer(preview)
        v.rpc("preview.presented", {"frame_id": preview["frame_id"]})
        offset = h.rpc("file.accept", {"file_id": offer["file_id"]})["next_offset"]
        assert 0 < offset < len(data), offset
        received = h.event("file.received")
        assert pathlib.Path(received["path"]).read_bytes() == data
        assert received["sha256"] == hashlib.sha256(data).hexdigest() == offer["sha256"]
        v.event("file.result", lambda p: p["status"] == "complete")
        # Take metrics from the current connection, independent of previous event queues.
        end = time.monotonic() + 10
        while time.monotonic() < end:
            stats = v.rpc("stats")
            if (
                stats.get("video", {}).get("frames", 0) >= 100
                and stats.get("audio", {}).get("packets", 0) >= 50
            ):
                break
            time.sleep(0.05)
        sent = h.rpc("stats")
        assert (
            v.event("session.stats", lambda p: p["sid"] == sid)["path"]["badge"]
            == stats["path"]["badge"]
        )
        assert stats["video"]["frames"] >= 100 and stats["audio"]["peak"] > 0
        assert stats["video"]["frame_id"] > 50 and stats["video"]["source_ms"] > 0
        h.rpc("devices.revoke", {"device_id": vi["device_id"]})
        h.event("session.closed", lambda p: p["sid"] == sid)
        v.event("session.closed", lambda p: p["sid"] == sid)
        v.rpc("input.key", {"usage": 4, "down": True}, error=True)
        count = engine_trace((h, v), sid, validator)
        close_process(h.proc)
        again = Node(stack, "host", env)
        assert again.rpc("login", dict(login, name="same host")) == hi
        return {
            "engine_events": count,
            "stable_identity": True,
            "wake_packet_verified": bool(wake_sink),
            "path": stats["path"],
            "source": "synthetic",
            "video": stats["video"],
            "audio": stats["audio"],
            "sent_video": sent.get("sent.video"),
            "sent_audio": sent.get("sent.audio"),
            "resume_offset": offset,
            "file_sha256": offer["sha256"],
            "revoked_live": True,
        }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("work", type=pathlib.Path)
    parser.add_argument("--require-turn", action="store_true")
    parser.add_argument("--schema-check", action="store_true")
    parser.add_argument(
        "--case",
        choices=[
            "all",
            "direct",
            "permissions",
            "relay",
            "fingerprint",
            "tamper",
            "stale",
            "revoked",
            "screen-window",
            "mirror-window",
            "renderer-drop",
            "capture-cleanup",
        ],
        default="all",
    )
    args = parser.parse_args()
    validator = None
    if args.schema_check:
        from jsonschema import Draft202012Validator

        validator = Draft202012Validator(
            json.loads((ROOT / "protocol/v1/engine.schema.json").read_text())
        )
    w = args.work
    cert, key = certificates(w)
    with contextlib.ExitStack() as stack:
        env = os.environ.copy()
        for k in (
            "DATABASE_URL",
            "CONTROL_KEY",
            "RD_IDENTITY_DIR",
            "RD_SCREEN_FIXTURE",
            "RD_NATIVE_MEDIA_SOCKET",
            "RD_NATIVE_MEDIA_TOKEN",
            "RD_NATIVE_HEVC",
            "RD_WOL_MAP",
            "RD_INTEROP_FAULT",
            "RD_FORCE_TURN",
            "TURN_SECRET",
            "TURN_URLS",
        ):
            env.pop(k, None)
        turn = os.getenv("RD_TURNSERVER") or shutil.which("turnserver")
        if turn:
            port = ephemeral_port(True)
            secret = secrets.token_urlsafe(32)
            conf = w / "turn.conf"
            conf.write_text(
                f"listening-ip=127.0.0.1\nrelay-ip=127.0.0.1\nlistening-port={port}\nrealm=rd.local\nuse-auth-secret\nstatic-auth-secret={secret}\nno-cli\nno-tls\nno-dtls\nno-tcp\nno-tcp-relay\nno-multicast-peers\nallow-loopback-peers\nallowed-peer-ip=127.0.0.1\ndenied-peer-ip=0.0.0.0-255.255.255.255\ndenied-peer-ip=::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff\npidfile={w}/turn.pid\nlog-file=stdout\n"
            )
            log = stack.enter_context(open(w / "turn.log", "w"))
            turn_proc = subprocess.Popen([turn, "-c", conf], stdout=log, stderr=log)
            stack.callback(close_process, turn_proc)
            env.update(
                TURN_URLS=f"turn:127.0.0.1:{port}?transport=udp", TURN_SECRET=secret
            )
        elif args.require_turn or args.case == "relay":
            raise RuntimeError(
                "coturn unavailable: provide RD_TURNSERVER=/path/to/turnserver"
            )
        port = ephemeral_port()
        email = "m3@example.test"
        password = secrets.token_urlsafe(24)
        env.update(
            CONTROL_ADDR=f"127.0.0.1:{port}",
            SEED_EMAIL=email,
            SEED_PASSWORD=password,
            TLS_CERT=str(cert),
            TLS_KEY=str(key),
            RD_CA_DER=str(w / "ca.der"),
        )
        control = subprocess.Popen([w / "control"], env=env)
        stack.callback(close_process, control)
        for _ in range(100):
            try:
                with socket.create_connection(("127.0.0.1", port), 0.1):
                    break
            except OSError:
                time.sleep(0.05)
        # Keep account seed / TURN secret out of the endpoint processes.
        peer_env = {
            k: v
            for k, v in env.items()
            if k not in ("SEED_PASSWORD", "TURN_SECRET", "TLS_KEY")
        }
        login = {
            "server": f"https://127.0.0.1:{port}/v1",
            "email": email,
            "password": password,
        }
        cases_without_screen = (
            ["direct", "permissions", "tamper", "fingerprint", "stale", "revoked", "relay"]
            if args.case == "all"
            else [args.case]
        )
        for case in cases_without_screen:
            if case == "mirror-window":
                from mirror_session import exercise_mirror
                result = exercise_mirror(peer_env, login, w, ROOT, Node, start_session, secure)
                print(json.dumps(dict(case=case, **result)), flush=True)
                continue
            if case == "relay" and not turn:
                print(
                    json.dumps(
                        {
                            "case": "relay",
                            "skipped": "coturn unavailable; set RD_TURNSERVER and --require-turn",
                        }
                    ),
                    flush=True,
                )
                continue
            if case == "permissions":
                from session_permissions import check_permissions
                result = check_permissions(stack, peer_env, login, w, Node, start_session, secure)
                print(json.dumps(dict(case=case, **result)), flush=True)
                continue
            if case == "capture-cleanup":
                from capture_cleanup import exercise as exercise_cleanup
                print(json.dumps(dict(case=case, **exercise_cleanup(stack, peer_env, login, w))), flush=True)
                continue
            if case == "renderer-drop":
                print(json.dumps(dict(case=case, **renderer_disconnect(peer_env,login,w))),flush=True)
                continue
            if case == "screen-window":
                peer_env["RD_SCREEN_FIXTURE"] = "1"
            result = exercise(
                peer_env,
                login,
                w,
                case == "relay",
                case if case not in ("direct", "relay", "screen-window") else "",
                case == "screen-window",
                validator,
            )
            print(json.dumps(dict(case=case, **result), ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
