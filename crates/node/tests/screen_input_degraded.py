"""Run on a Mac with Screen Recording granted and Accessibility denied.

Build rd-host/rd-viewer and the Go control binary first, then supply the real
screen helper and control binary. The local control service uses disposable
credentials. WebRTC uses the normal network interfaces and real desktop frames.
"""

import argparse
import base64
import contextlib
import hashlib
import ipaddress
import json
import os
import pathlib
import secrets
import shlex
import socket
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tests/interop"))
import m3


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", required=True, type=pathlib.Path)
    parser.add_argument("--control", required=True, type=pathlib.Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--deny-screen",
        action="store_true",
        help="test the local and wire reason for denied screen capture",
    )
    mode.add_argument(
        "--fail-audio",
        action="store_true",
        help="simulate a system audio helper startup failure",
    )
    parser.add_argument("--nodes", default=ROOT / "target/debug", type=pathlib.Path)
    args = parser.parse_args()
    helper = args.helper.resolve()
    permission = json.loads(subprocess.check_output([helper, "--permissions"]))
    assert permission["screen"] and not permission["input"], permission
    with tempfile.TemporaryDirectory() as temporary, contextlib.ExitStack() as stack:
        work = pathlib.Path(temporary)
        common = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith(("RD_", "TURN_", "SEED_"))
            and k not in ("DATABASE_URL", "CONTROL_KEY")
        }
        cert, key = m3.certificates(work)
        port = m3.ephemeral_port()
        login = dict(
            server=f"https://127.0.0.1:{port}/v1",
            email="screen@example.test",
            password=secrets.token_urlsafe(24),
        )
        service = subprocess.Popen(
            [args.control.resolve()],
            env=dict(
                common,
                CONTROL_ADDR=f"127.0.0.1:{port}",
                SEED_EMAIL=login["email"],
                SEED_PASSWORD=login["password"],
                TLS_CERT=str(cert),
                TLS_KEY=str(key),
            ),
        )
        stack.callback(m3.close_process, service)
        for _ in range(100):
            try:
                with socket.create_connection(("127.0.0.1", port), 0.1):
                    break
            except OSError:
                time.sleep(0.05)
        common.update(RD_CA_DER=str(work / "ca.der"), RD_SCREEN_HELPER=str(helper))
        if args.fail_audio or args.deny_screen:
            wrapper = work / "capture-failure"
            fault = (
                'for arg do [ "$arg" != "--audio" ] || exit 2; done'
                if args.fail_audio
                else """if [ "$1" = "--permissions" ]; then echo '{"screen":false,"input":false}'; exit; fi"""
            )
            wrapper.write_text(
                "#!/bin/sh\n" + fault + "\nexec " + shlex.quote(str(helper)) + ' "$@"\n'
            )
            wrapper.chmod(0o700)
            common["RD_SCREEN_HELPER"] = str(wrapper)
        host_bin = work / "rd-host"
        host_bin.write_text(
            "#!/bin/sh\nexec "
            + shlex.quote(str(args.nodes.resolve() / "rd-host"))
            + ' --input-backend os "$@"\n'
        )
        host_bin.chmod(0o700)
        host = m3.Node(
            stack,
            "host",
            dict(common, RD_INBOX=str(work / "host")),
            "screen",
            node_dir=work,
        )
        viewer = m3.Node(
            stack,
            "viewer",
            dict(common, RD_INBOX=str(work / "viewer")),
            node_dir=args.nodes,
        )
        host_id, viewer_id = host.rpc("login", login), viewer.rpc("login", login)
        scopes = ["view", "audio", "input", "file.read", "clipboard.write"]
        sid = m3.start_session(host, viewer, host_id, viewer_id, scopes=scopes)
        host.sid = viewer.sid = sid
        if args.deny_screen:
            local, remote = host.event("session.closed"), viewer.event("session.closed")
            assert local["reason"] == "host_screen_permission" and local["detail"]
            assert remote["reason"] == "unsupported" and remote["detail"]
            print(json.dumps(dict(host=local["reason"], viewer=remote["reason"])))
            return
        ready = m3.secure(host, viewer, sid, with_ready=True)
        for node, state in zip((host, viewer), ready):
            assert node.event("session.input_degraded") == dict(
                sid=sid, generation=1, reason="host_input_permission"
            )
            change = node.event("session.permissions.changed")
            assert change["reason"] == "host_input_permission" and not change["input"]
            assert state["permissions"]["approved_scopes"] == scopes
            assert (
                state["scopes"]
                == state["permissions"]["effective_scopes"]
                == [s for s in scopes if s != "input"]
            )
            for end in ("local", "remote"):
                assert not ipaddress.ip_address(
                    state["path"][end + "_address"]
                ).is_loopback
        assert (
            viewer.rpc("input.key", {"usage": 4, "down": True}, error=True)["data"][
                "code"
            ]
            == "FORBIDDEN"
        )
        assert (
            host.rpc("session.permissions.set", {"input": True}, error=True)["data"][
                "code"
            ]
            == "CAPABILITY_UNAVAILABLE"
        )
        try:
            preview = viewer.event("media.preview", timeout=12)
        except RuntimeError:
            print(
                "Host status:",
                [
                    payload
                    for method, payload in host.history
                    if method == "session.closed"
                ],
                file=sys.stderr,
            )
            raise
        jpeg = base64.b64decode(preview["data"], validate=True)
        assert jpeg.startswith(b"\xff\xd8") and jpeg.endswith(b"\xff\xd9")
        video = viewer.event("media.video", lambda v: v["frames"] >= 30)
        samples = None
        if args.fail_audio:
            assert (
                host.event("session.audio_degraded")["reason"]
                == "system_audio_unavailable"
            )
            video = viewer.event("media.video", lambda v: v["frames"] >= 60)
        else:
            samples = viewer.event("media.audio", lambda a: a["total_samples"] > 0)[
                "total_samples"
            ]
        # Exercise the retained directions with fixture data; no OS input injection.
        viewer.rpc("clipboard.set", {"text": "screen-test"})
        assert host.event("clipboard.changed")["text"] == "screen-test"
        item = work / "scope-check.bin"
        item.write_bytes(secrets.token_bytes(16384))
        host.rpc("file.send", {"path": str(item)})
        offer = viewer.event("file.offered")
        viewer.rpc("file.accept", {"file_id": offer["file_id"]})
        received = viewer.event("file.received")
        assert received["sha256"] == hashlib.sha256(item.read_bytes()).hexdigest()
        assert host.rpc("session.permissions.get")["input"] is False
        viewer.rpc("disconnect")
        print(
            json.dumps(
                dict(
                    source="screen",
                    backend="os",
                    permission=permission,
                    path=ready[1]["path"],
                    effective_scopes=ready[1]["scopes"],
                    width=video["width"],
                    height=video["height"],
                    decoded_frames=video["frames"],
                    audio_samples=samples,
                    preview_bytes=len(jpeg),
                    degraded_events=2,
                    clipboard_delivered=True,
                    file_digest_verified=True,
                    turn_configured=False,
                )
            )
        )


if __name__ == "__main__":
    main()
