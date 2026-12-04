"""Check four simultaneous signed sessions over one socket per bidirectional node.

Usage: python3 tests/interop/parallel_sessions.py /path/to/control /path/to/rd-host
The desktop uses synthetic media, input echo and temporary device identities.
"""
import argparse
import contextlib
import os
from pathlib import Path
import secrets
import shlex
import socket
import subprocess
import tempfile
import time

import m3
from account_tools import wait_until


@contextlib.contextmanager
def local_nodes(control, host_binary, extra_env=None, registration_mode="closed"):
    with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as cleanup:
        work = Path(tmp)
        crt, key = m3.certificates(work)
        port = m3.ephemeral_port()
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("RD_", "CONTROL_", "TLS_", "TURN_", "DATABASE_", "SEED_", "ADMIN_"))}
        email, password = "parallel@example.test", secrets.token_urlsafe(24)
        server = subprocess.Popen([control], stdout=subprocess.DEVNULL, env=dict(
            env, CONTROL_ADDR=f"127.0.0.1:{port}", TLS_CERT=str(crt), TLS_KEY=str(key),
            SEED_EMAIL=email, SEED_PASSWORD=password, REGISTRATION_MODE=registration_mode))
        cleanup.callback(m3.close_process, server)
        for _ in range(120):
            try:
                with socket.create_connection(("127.0.0.1", port), .12):
                    break
            except OSError:
                time.sleep(.05)
        wrapper = work / "rd-host"
        wrapper.write_text('#!/bin/sh\nexec ' + shlex.quote(str(host_binary.resolve())) +
                           ' --bidirectional "$@"\n')
        wrapper.chmod(0o700)
        env.update(extra_env or {})
        def new_device(name, new_account=None):
            home = work / name
            for sub in ["Documents", "Desktop", "Downloads"]:
                (home / sub).mkdir(parents=True)
            node = m3.Node(cleanup, "host", dict(env, HOME=str(home), RD_INBOX=str(home/"inbox"),
                           RD_IDENTITY_DIR=str(home/"identity"), RD_LOOPBACK_ICE="1",
                           RD_CA_DER=str(work/"ca.der")), source="synthetic", node_dir=work,
                           input_backend="echo")
            credentials=dict(server=f"https://127.0.0.1:{port}/v1",email=new_account or email,password=password)
            if new_account is not None:
                node.rpc("account.register",credentials)
            result=node.rpc("login",dict(credentials,name=name))
            node.event("heartbeat")
            return node, result["device_id"]

        yield new_device, cleanup


def run(control, host_binary):
    with local_nodes(control,host_binary) as (new_device,cleanup):
        endpoints, ids = zip(*(new_device(name) for name in ("host", "viewer")))
        host, viewer = endpoints
        host.rpc("incoming.set", {"same_account_approval": "ask"})
        listener = cleanup.enter_context(socket.socket())
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(4)
        path_rule = {"name": "loopback-fixture", "local_role": "target",
                     "local_port": listener.getsockname()[1]}
        host.rpc("account.tools.set", {"peer_id": ids[1], "ports": [path_rule], "apps": []})

        def proposal(kind):
            return dict(peer_id=ids[0], **({"capability": kind} if kind else {"scopes": ["view"]}))

        # All four invites can remain pending. Approving one does not replace another.
        sessions = {}
        for kind in [None, "ports", "files", "seamless"]:
            sid = viewer.rpc("connect", proposal(kind))["sid"]
            invite = host.event("session.invited", lambda p: p["sid"] == sid)
            assert invite.get("capability") == kind and invite["approval_policy"] == "ask"
            sessions[kind] = ({"sid": sid, "generation": 1}, invite["scopes"])
            conflict = viewer.rpc("connect", proposal(kind), error=True)
            assert conflict["data"]["code"] == "CONFLICT", conflict
        assert len({s["sid"] for s, _ in sessions.values()}) == 4
        for kind in ["ports", None, "seamless", "files"]:
            cursor, scopes = sessions[kind]
            host.rpc("approve", dict(cursor, peer_id=ids[1], scopes=scopes))
            for ready in m3.secure(host, viewer, cursor["sid"], with_ready=True):
                assert ready.get("capability") == kind
        desktop, ports, files, fusion = (sessions[k][0] for k in [None, "ports", "files", "seamless"])
        def closed(cursor):
            for side in endpoints:
                side.event("session.closed", lambda p: p["sid"] == cursor["sid"])
        def frames():
            return viewer.rpc("stats", desktop).get("video", {}).get("frames", 0)
        wait_until(lambda: frames() > 2, "no live synthetic video")
        file_status = viewer.rpc("fs.status", dict(files, side="remote"))
        assert file_status["shared"]
        assert viewer.rpc("fs.status", dict(ports, side="remote"), error=True)
        assert viewer.rpc("ports.list", dict(files, generation=2), error=True)["data"]["code"] == "STALE_GENERATION"
        assert not viewer.rpc("seamless.status", fusion)["windows"]
        rule = {"name": path_rule["name"], "direction": "local_to_remote"}
        wait_until(lambda: rule in viewer.rpc("ports.list", ports)["available_rules"], "rule missing")
        local = m3.ephemeral_port()
        viewer.rpc("ports.create", dict(ports, **rule, local_port=local))
        wait_until(lambda: any(r["state"] == "active" for r in viewer.rpc("ports.list", ports)["rules"]),
                   "fixture port listener inactive")
        outgoing = cleanup.enter_context(socket.create_connection(("127.0.0.1", local), 3))
        outgoing.sendall(b"one")
        incoming = cleanup.enter_context(listener.accept()[0])
        incoming.settimeout(4)
        def consume(sock, expected):
            received = bytearray()
            while len(received) < len(expected):
                piece = sock.recv(len(expected) - len(received))
                assert piece, "fixture stream closed"
                received.extend(piece)
            assert received == expected
        consume(incoming, b"one")
        before = frames()
        viewer.rpc("disconnect", files)
        closed(files)
        outgoing.sendall(b"still-open")
        consume(incoming, b"still-open")
        incoming.sendall(b"reply")
        consume(outgoing, b"reply")
        wait_until(lambda: frames() > before, "desktop paused on file close")
        assert viewer.rpc("stats", files, error=True)["data"]["code"] == "STALE_GENERATION"
        # Revocation of just the port rule leaves desktop and window tools alive.
        host.rpc("account.tools.set", {"peer_id": ids[1], "ports": []})
        closed(ports)
        assert not viewer.rpc("seamless.status", fusion)["windows"]
        before = frames()
        wait_until(lambda: frames() > before, "desktop stopped on port revoke")
        # Reverse-direction file session stays live when the viewer disables its Host side.
        reverse = host.rpc("connect", {"peer_id": ids[1], "capability": "files"})["sid"]
        invite = viewer.event("session.invited", lambda p: p["sid"] == reverse)
        assert invite["approval_policy"] == "auto"
        m3.secure(viewer, host, reverse)
        viewer.rpc("incoming.set", {"enabled": False})
        closed({"sid": reverse})
        before = frames()
        wait_until(lambda: frames() > before, "outgoing desktop stopped on incoming disable")
        assert not viewer.rpc("seamless.status", fusion)["windows"]
        # A third identity is revoked by the viewer. The host learns of its
        # active file session revocation through its existing authenticated WSS.
        third, third_id = new_device("revoked-test-device")
        extra = third.rpc("connect", {"peer_id": ids[0], "capability": "files"})["sid"]
        ask = host.event("session.invited", lambda p: p["sid"] == extra)
        host.rpc("approve", {"sid": extra, "peer_id": third_id, "scopes": ask["scopes"]})
        m3.secure(host, third, extra)
        before = frames()
        viewer.rpc("devices.revoke", {"device_id": third_id})
        ended = host.event("session.closed", lambda p: p["sid"] == extra)
        assert ended["reason"] == "revoked", ended
        wait_until(lambda: frames() > before, "desktop interrupted by unrelated device revocation")
        assert viewer.rpc("seamless.status", fusion)["windows"] == []
        # Logout tears down all remaining associations via the same control socket.
        viewer.rpc("logout")
        closed(fusion)
        closed(desktop)
        print("4 distinct simultaneous DTLS sessions, synthetic desktop frames, live TCP across file close,"
              " scoped port removal, authenticated WSS revocation of a third device, reverse-session disable and full logout verified.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("host", type=Path)
    args = parser.parse_args()
    run(args.control.resolve(), args.host.resolve())
