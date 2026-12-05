"""Real account tool contracts using the two account_files.py test nodes."""

import contextlib
import os
from pathlib import Path
import plistlib
import select
import socket
import subprocess
import sys
import tempfile
import time

import m3


def wait_until(check, message):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(.05)
    raise AssertionError(message)


@contextlib.contextmanager
def fixture_windows():
    # Only these two test windows are attached. Never log the full default catalog.
    with tempfile.TemporaryDirectory() as directory:
        contents = Path(directory) / "SeamlessSample.app" / "Contents"
        executable = contents / "MacOS" / "ToolFixture"
        executable.parent.mkdir(parents=True)
        identifier = f"dev.kiteclef.fixture.accounttools.{os.getpid()}"
        with (contents / "Info.plist").open("wb") as stream:
            plistlib.dump(dict(CFBundleIdentifier=identifier, CFBundleName="ToolFixture",
                               CFBundleExecutable="ToolFixture", CFBundlePackageType="APPL",
                               LSUIElement=True), stream)
        native = m3.ROOT / "crates/seamless/native/macos"
        frameworks = ["Cocoa", "ApplicationServices", "ScreenCaptureKit", "CoreMedia", "CoreVideo", "QuartzCore"]
        flags = [arg for fw in frameworks for arg in ["-framework", fw]]
        subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", *flags,
                        native / "fixture.m", native / "backend.m", "-o", executable], check=True)
        process = subprocess.Popen([executable], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            assert select.select([process.stdout], [], [], 10)[0] and process.stdout.readline()
            yield process.pid, identifier
        finally:
            m3.close_process(process)


def exercise_windows(host, viewer, ids, connect, closed):
    def stop(session):
        viewer.rpc("disconnect", session)
        closed(session)

    def state(session):
        return viewer.rpc("seamless.status", session)

    def open_fixture(session, pid):
        inventory = host.rpc("seamless.local.list", dict(session, owner_pid=pid))
        expected = {w["title"] for w in inventory["windows"]}
        assert expected == {"rd-seamless green", "rd-seamless red"}
        wait_until(lambda: expected.issubset({w["title"] for w in state(session)["windows"]}),
                   "fixture windows missing from authenticated catalog")
        value = state(session)
        assert value["enabled"] and not value["control"] and not value["allow_launch"]
        green = next(w for w in value["windows"] if w["title"] == "rd-seamless green")
        result = viewer.rpc("seamless.window.attach", dict(session, window_id=green["window_id"]))
        wait_until(lambda: any(a["frames"] >= 3 for a in state(session)["attached"]), "no window frames")
        surface = viewer.rpc("seamless.window.inspect", dict(session, **result["binding"]))
        red, g, blue = surface["center_rgb"]
        assert surface["native_surfaces"] == 1 and red < 65 and blue < 65 and g > 190
        return inventory

    with fixture_windows() as (pid, identifier):
        assert host.rpc("account.tools.get", {"peer_id": ids[1]})["apps"] is None
        session = connect("seamless")
        inventory = open_fixture(session, pid)
        selected = next(a for a in inventory["apps"] if a["identifier"] == identifier)
        host.rpc("seamless.share", dict(session, window_ids=[], app_ids=[selected["id"]],
                                        control=False, allow_launch=False, remember=True))
        stop(session)
        session = connect("seamless")
        open_fixture(session, pid)
        assert {w["title"] for w in state(session)["windows"]} == {"rd-seamless green", "rd-seamless red"}
        host.rpc("account.tools.set", {"peer_id": ids[1], "apps": []})
        closed(session)
        print("Default and remembered app catalogs rendered the selected green fixture window.")


def exercise_terminal(host, viewer, ids):
    policy = host.rpc("incoming.get", {})
    original = policy["account_capabilities"]
    assert "terminal" not in original
    def invite():
        return viewer.rpc("connect", {"peer_id": ids[0], "capability": "terminal"})["sid"]
    refused = invite()
    viewer.event("session.closed", lambda p: p["sid"] == refused)
    host.rpc("incoming.set", {"account_capabilities": [*original, "terminal"]})
    try:
        sid = invite()
        session = {"sid": sid, "generation": 1}
        invited = host.event("session.invited", lambda p: p["sid"] == sid)
        assert invited["same_account"] and invited["approval_policy"] == "auto"
        for ready in m3.secure(host, viewer, sid, with_ready=True):
            assert ready["extensions"] == ["rd.term.v1"] and ready["scopes"] == ["terminal"]
        tab = viewer.rpc("terminal.open", session)["term"]
        binding = dict(session, term_id=tab["term_id"])
        viewer.rpc("terminal.attach", binding)
        viewer.event("terminal.output", lambda p: p["term_id"] == tab["term_id"] and p["data"])
        assert viewer.rpc("input.key", dict(session, usage=4, down=True), error=True)
        viewer.rpc("terminal.close", binding)
        viewer.rpc("disconnect", session)
        for node in (host, viewer):
            node.event("session.closed", lambda p: p["sid"] == sid)
        print("Account terminal: host preference enforced, no per-visit approval, PTY output received.")
    finally:
        host.rpc("incoming.set", {"account_capabilities": original})


def exercise(host, viewer, ids):
    def connect(tool, manual=False):
        sid = viewer.rpc("connect", {"peer_id": ids[0], "capability": tool})["sid"]
        notice = host.event("session.invited", lambda p: p["sid"] == sid)
        assert notice["same_account"] and notice["capability"] == tool
        assert notice["approval_policy"] == ("ask" if manual else "auto")
        if manual:
            host.rpc("approve", {"sid": sid, "peer_id": ids[1], "scopes": notice["scopes"]})
        for ready in m3.secure(host, viewer, sid, with_ready=True):
            extension = "rd.seamless.v1" if tool == "seamless" else tool
            assert ready["extensions"] == [extension] and ready["scopes"] == [tool]
        return {"sid": sid, "generation": 1}

    def closed(session):
        for node in (host, viewer):
            node.event("session.closed", lambda p: p["sid"] == session["sid"])

    with socket.socket() as service:
        service.bind(("127.0.0.1", 0))
        service.listen()
        service.settimeout(3)
        port = service.getsockname()[1]
        rule = {"name": "echo", "local_role": "target", "local_port": port}
        host.rpc("account.tools.set", {"peer_id": ids[1], "ports": [rule]})
        session = connect("ports")
        assert viewer.rpc("terminal.list", session, error=True)
        assert viewer.rpc("input.key", dict(session, usage=4, down=True), error=True)
        def rules():
            return viewer.rpc("ports.list", session)
        wait_until(lambda: {"name": "echo", "direction": "local_to_remote"} in
                   rules()["available_rules"], "missing host-approved TCP service")
        local_port = m3.ephemeral_port()
        viewer.rpc("ports.create", dict(session, name="echo", direction="local_to_remote",
                                       local_port=local_port))
        wait_until(lambda: any(r["state"] == "active" for r in rules()["rules"]), "rule inactive")
        with socket.create_connection(("127.0.0.1", local_port), 3) as incoming:
            incoming.sendall(b"tool")
            connected, _ = service.accept()
            with connected:
                connected.settimeout(3)
                with connected.makefile("rb") as src:
                    assert src.read(4) == b"tool"
                connected.sendall(b"ack")
                with incoming.makefile("rb") as src:
                    assert src.read(3) == b"ack"
        host.rpc("account.tools.set", {"peer_id": ids[1], "ports": []})
        closed(session)
        with socket.socket() as released:
            assert released.connect_ex(("127.0.0.1", local_port)) != 0

    if sys.platform == "darwin":
        exercise_windows(host, viewer, ids, connect, closed)
    else:
        host.rpc("account.tools.set", {"peer_id": ids[1], "apps": []})
    host.rpc("incoming.set", {"account_capabilities": ["seamless"], "same_account_approval": "ask"})
    session = connect("seamless", manual=True)
    state = viewer.rpc("seamless.status", session)
    assert not state["enabled"] and not state["windows"]
    viewer.rpc("disconnect", session)
    closed(session)
    sid = viewer.rpc("connect", {"peer_id": ids[0], "capability": "ports"})["sid"]
    viewer.event("session.closed", lambda p: p["sid"] == sid)
    print("Data-only port round trip, live revoke, seamless catalog, ask and deny passed.")
