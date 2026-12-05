"""Check the lifetime of macOS capture processes across disconnect, host revocation and viewer loss."""
import json
import os
import select
import signal
import subprocess
import sys
import time
from pathlib import Path

import m3


def exercise(stack, env, login, work):
    actual = str(Path(env["RD_SCREEN_HELPER"]).resolve(strict=True))
    log = work / "capture-pids"
    wrapper = work / "capture-pid-helper"
    revoke = work / "simulate-system-stop"
    wrapper.write_text(f"""#!{sys.executable}
import os, signal, subprocess, sys
args = sys.argv[1:]
binary = {actual!r}
if '--watch-stdin' in args and '--audio' not in args:
    pid = os.getpid()
    if os.path.exists({str(revoke)!r}):
        child = subprocess.Popen([binary, *args])
        revoked = False
        def stop(signum, frame):
            global revoked
            revoked = True
            os.kill(child.pid, signal.SIGTERM)
        signal.signal(signal.SIGUSR1, stop)
        with open({str(log)!r}, 'a') as log: print(pid, child.pid, file=log)
        code = child.wait()
        sys.exit(77 if revoked else code)
    with open({str(log)!r}, 'a') as log: print(pid, file=log)
os.execv(binary, [binary, *args])
""")
    wrapper.chmod(0o700)
    fixture = subprocess.Popen(
        [actual, "--fixture-owner"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
    )
    stack.callback(m3.close_process, fixture)
    if not select.select([fixture.stdout], [], [], 8)[0]:
        raise TimeoutError("fixture owner did not open a test window")
    wid = json.loads(fixture.stdout.readline())["window_id"]
    for role in ("host", "viewer"):
        (work / role / "inbox").mkdir(mode=0o700, parents=True, exist_ok=True)
    host_env = dict(env, RD_SCREEN_FIXTURE="1", RD_SCREEN_FIXTURE_PID=str(fixture.pid),
                    RD_SCREEN_FIXTURE_ID=str(wid), RD_SCREEN_HELPER=str(wrapper),
                    RD_LOOPBACK_ICE="1", RD_IDENTITY_DIR=str(work / "host"), RD_INBOX=str(work / "host/inbox"))
    node_dir = Path(env["RD_TEST_NODE_DIR"]) if "RD_TEST_NODE_DIR" in env else None
    host = m3.Node(stack, "host", host_env, "screen", node_dir=node_dir)
    viewer = m3.Node(stack, "viewer", dict(env, RD_LOOPBACK_ICE="1", RD_IDENTITY_DIR=str(work / "viewer"), RD_INBOX=str(work / "viewer/inbox")), node_dir=node_dir)
    hi = host.rpc("login", dict(login, name="capture lifecycle host"))
    vi = viewer.rpc("login", dict(login, name="capture lifecycle viewer"))
    for node in (host, viewer):
        node.event("heartbeat")
    starts = 0
    for ending in ("disconnect", "system_stop", "viewer_exit"):
        if ending == "system_stop":
            revoke.touch()
        else:
            revoke.unlink(missing_ok=True)
        sid = m3.start_session(host, viewer, hi, vi, scopes=["view"])
        m3.secure(host, viewer, sid)
        preview = viewer.event("media.preview", lambda p: p["sid"] == sid)
        m3.framebuffer(preview)
        starts_log = [[int(n) for n in line.split()] for line in log.read_text().splitlines()]
        assert len(starts_log) > starts
        os.kill(starts_log[-1][-1], 0)
        if ending == "system_stop":
            os.kill(starts_log[-1][0], signal.SIGUSR1)
        elif ending == "viewer_exit":
            viewer.proc.kill()
            viewer.proc.wait(timeout=5)
        else:
            viewer.rpc("disconnect", {"sid": sid})
        closed = host.event("session.closed", lambda p: p["sid"] == sid, timeout=45)
        if ending == "system_stop":
            assert closed["reason"] == "revoked", closed["reason"]
            # The reliable-channel EOF and the signed revocation travel over
            # different transports. In either order both endpoints must close.
            viewer.event("session.closed", lambda p: p["sid"] == sid)
            time.sleep(3)
            assert len(log.read_text().splitlines()) == len(starts_log), "unexpected restart"
        starts_log = [[int(n) for n in line.split()] for line in log.read_text().splitlines()]
        for pid in (pid for row in starts_log[starts:] for pid in row):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            raise AssertionError("capture process still alive at host session.closed")
        starts = len(starts_log)
        assert host.proc.poll() is None
    return {"decoded_sessions": 3, "simulated_system_stop_no_restart": True, "capture_helpers_reaped": starts, "normal_disconnect": True,
            "viewer_process_loss": True, "host_stayed_online": True}
