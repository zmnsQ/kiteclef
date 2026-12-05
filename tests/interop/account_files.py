"""Exercise account-owned file browsing over a data-only DTLS association on macOS.

Supply locally built control and rd-host executables. Both endpoints use temporary homes.
"""
import argparse
import contextlib
import hashlib
import os
from pathlib import Path
import secrets
import shlex
import socket
import subprocess
import tempfile
import time

import m3
import account_tools


def run(control, host_binary, files_only=False):
    with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
        base = Path(tmp)
        cert, key = m3.certificates(base)
        port = m3.ephemeral_port()
        email, password = "files@example.test", secrets.token_urlsafe(24)
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("RD_", "CONTROL_", "TLS_", "TURN_", "DATABASE_", "SEED_", "ADMIN_"))}
        server = subprocess.Popen([control], stdout=subprocess.DEVNULL, env=dict(
            env, CONTROL_ADDR=f"127.0.0.1:{port}", TLS_CERT=str(cert), TLS_KEY=str(key),
            SEED_EMAIL=email, SEED_PASSWORD=password))
        stack.callback(m3.close_process, server)
        for _ in range(100):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=.15):
                    break
            except OSError:
                time.sleep(.05)
        wrapper = base / "rd-host"
        wrapper.write_text('#!/bin/sh\nexec ' + shlex.quote(str(host_binary)) +
                           ' --bidirectional --input-backend echo "$@"\n')
        wrapper.chmod(0o700)
        nodes, ids = [], []
        for name in ["host", "viewer"]:
            home = base / name
            (home / "Downloads").mkdir(parents=True)
            (home / "Documents").mkdir()
            # No screen helper exists. Any screen preflight or media capture is a failure.
            node = m3.Node(stack, "host", dict(env, HOME=str(home), RD_INBOX=str(home / "inbox"),
                           RD_IDENTITY_DIR=str(home / "identity"), RD_LOOPBACK_ICE="1",
                           RD_SCREEN_HELPER=str(base / "no-screen-helper"), RD_CA_DER=str(base / "ca.der")),
                           source="screen", node_dir=base)
            nodes.append(node)
            ids.append(node.rpc("login", dict(server=f"https://127.0.0.1:{port}/v1",
                                              email=email, password=password, name=name))["device_id"])
        host, viewer = nodes
        session = viewer.rpc("connect", dict(peer_id=ids[0], capability="files"))["sid"]
        notice = host.event("session.invited", lambda p: p["sid"] == session)
        assert notice["same_account"] and notice["approval_policy"] == "auto"
        for ready in m3.secure(host, viewer, session, with_ready=True):
            assert ready["capability"] == "files" and set(ready["scopes"]) == {"file.read", "file.write"}
        def rpc(name, **args):
            return viewer.rpc("fs." + name, dict(args, sid=session, generation=1))
        for side in ("remote", "local"):
            status = rpc("status", side=side)
            assert status["shared"] and status["root_id"] == "downloads", status
            assert {r["id"] for r in status["roots"]} == {"downloads", "documents"}
        docs = rpc("root.select", side="remote", root_id="documents", lease=rpc("status", side="remote")["lease"])
        assert docs["root_id"] == "documents"
        for i, (source, dest) in enumerate([("local", "remote"), ("remote", "local")]):
            text = secrets.token_bytes(65570 + i)
            name = f"sample-{i}.bin"
            directories = {"local": base / "viewer/Downloads", "remote": base / "host/Documents"}
            (directories[source] / name).write_bytes(text)
            tree = "项目资料-" + str(i)
            nested = Path(tree) / "子目录"
            (directories[source] / nested).mkdir(parents=True)
            (directories[source] / nested / "说明.txt").write_text("双向文件夹传输", encoding="utf-8")
            src, dst = [rpc("status", side=s) for s in (source, dest)]
            items = rpc("list", side=source, lease=src["lease"], path="")["entries"]
            assert name in [item["path"] for item in items]
            job = rpc("copy", side=source, paths=[name, tree], base="", destination="",
                      source_lease=src["lease"], destination_lease=dst["lease"])
            for _ in range(140):
                state = rpc("job", job_id=job["job_id"])
                if state["state"] != "running":
                    break
                time.sleep(.05)
            assert state["state"] == "complete", state
            assert (directories[dest] / name).read_bytes() == text
            assert (directories[dest] / nested / "说明.txt").read_text(encoding="utf-8") == "双向文件夹传输"
            print(f"{source} → {dest}: {len(text)} bytes SHA-256 {hashlib.sha256(text).hexdigest()}")
        assert not any(ev in ("media.preview", "media.pcm", "media.select", "engine") for n in nodes for ev, _ in n.history)
        viewer.rpc("disconnect", dict(sid=session, generation=1))
        for node in nodes:
            node.event("session.closed", lambda p: p["sid"] == session)
        print("Account-only files, mutual DTLS, no screen or input, two distinct default roots verified.")
        account_tools.exercise_terminal(host, viewer, ids)
        if not files_only:
            account_tools.exercise(host, viewer, ids)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("control", type=Path)
    parser.add_argument("host", type=Path)
    parser.add_argument("--files-only", action="store_true", help="Run without window-system fixtures.")
    args = parser.parse_args()
    run(args.control.resolve(), args.host.resolve(), files_only=args.files_only)
