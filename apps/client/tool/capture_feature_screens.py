"""Capture 03–07 with a private loopback service, then paint the production Flutter widgets."""
import base64
import contextlib
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tests/interop"))
import m3


def target(stack):
    listener = stack.enter_context(socket.socket())
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    listener.settimeout(7)

    def serve():
        with listener.accept()[0] as client:
            while data := client.recv(8192):
                client.sendall(data)
    return listener.getsockname()[1], serve


def capture(stack, work):
    subprocess.run(["go", "build", "-o", str(work / "control"), "./cmd/control"], cwd=ROOT / "services/control", check=True)
    subprocess.run(["cargo", "build", "--locked", "--features", "interop-tests", "-p", "rd-host", "-p", "rd-viewer"], cwd=ROOT, check=True)
    cert, key = m3.certificates(work)
    port = m3.ephemeral_port()
    addr = f"127.0.0.1:{port}"
    email, password = "studio@example.test", secrets.token_urlsafe(24)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("RD_", "CONTROL_", "SEED_", "TLS_", "TURN_")) and k != "DATABASE_URL"}
    control = subprocess.Popen([work / "control"], env=dict(env, CONTROL_ADDR=addr, SEED_EMAIL=email, SEED_PASSWORD=password, TLS_CERT=str(cert), TLS_KEY=str(key)))
    stack.callback(m3.close_process, control)
    for _ in range(100):
        try:
            with socket.create_connection(("127.0.0.1", port), .12):
                break
        except OSError:
            time.sleep(.05)
    login = dict(server=f"https://{addr}/v1", email=email, password=password)
    env.update(RD_CA_DER=str(work / "ca.der"), RD_AVINPUT_FIXTURE="1", RD_LOOPBACK_ICE="1", RD_STUN_URL="", RD_FORCE_TURN="0")

    def node(role, name):
        peer = m3.Node(stack, role, dict(env, RD_IDENTITY_DIR=str(work / role / "identity"), RD_INBOX=str(work / role / "inbox")))
        identity = peer.rpc("login", dict(login, name=name))
        return peer, identity
    host, hi = node("host", "工作室 Mac")
    viewer, vi = node("viewer", "移动工作站")
    scopes = [*m3.SCOPES, "terminal"]
    sid = m3.start_session(host, viewer, hi, vi, scopes=scopes)
    m3.secure(host, viewer, sid)

    def rpc(peer, method, **fields):
        return peer.rpc(method, dict(sid=sid, generation=1, **fields))

    capture = dict(sid=sid, host=hi, viewer=vi, devices=host.rpc("devices.list")["devices"], scopes=scopes)
    for peer, folder, directories, files in [
        (host, "素材工作区", ["代理素材", "导出预设", "项目备份"], ["镜头清单.csv", "剪辑说明.txt"]),
        (viewer, "交付目录", ["待审版本", "历史交付"], ["交付清单.txt", "审片反馈.md"]),
    ]:
        shared = work / folder
        shared.mkdir()
        for name in directories:
            (shared / name).mkdir()
        for name in files:
            (shared / name).write_text("仅供界面验收的本地文件。\n", encoding="utf8")
        rpc(peer, "fs.share", path=str(shared))
    for side in ("local", "remote"):
        status = rpc(host, "fs.status", side=side)
        capture["fs.status." + side] = status
        capture["fs.list." + side] = rpc(host, "fs.list", side=side, lease=status["lease"], path="")
    for reverse, title in [(False, "审片预览服务"), (True, "本地交付预览")]:
        listen = m3.ephemeral_port()
        service, serve = target(stack)
        rule = rpc(host, "ports.create", direction="remote_to_local" if reverse else "local_to_remote", local_port=service if reverse else listen, name=title)
        rid = next(r["rule_id"] for r in rule["rules"] if r["name"] == title)
        def wait_rule(peer, state):
            for _ in range(120):
                if any(r["rule_id"] == rid and r["state"] == state for r in rpc(peer, "ports.list")["rules"]):
                    return
                time.sleep(.04)
            raise RuntimeError("port rule not ready")
        wait_rule(viewer, "awaiting_local")
        rpc(viewer, "ports.approve", rule_id=rid, local_port=listen if reverse else service)
        wait_rule(host, "active")
        wait_rule(viewer, "active")
        worker = threading.Thread(target=serve, daemon=True)
        worker.start()
        payload = bytes(range(256)) * (96 if reverse else 128)
        with socket.create_connection(("127.0.0.1", listen), 5) as client:
            client.settimeout(5)
            client.sendall(payload)
            received = bytearray()
            while len(received) < len(payload):
                block = client.recv(8192)
                if not block:
                    raise RuntimeError("unexpected end of TCP stream")
                received.extend(block)
            assert received == payload
        worker.join(6)
    capture["ports.list"] = rpc(host, "ports.list")
    assert all(r["uploaded"] > 0 and r["downloaded"] > 0 for r in capture["ports.list"]["rules"])
    capture["mic.status"] = rpc(host, "mic.status")
    capture["gamepad.status"] = rpc(host, "gamepad.status")
    capture["term.output"] = []
    for title, message in [
        ("交付记录", "会话内的标签可以挂到后台。\r"),
        ("连接验收", "中文输入与输出\r同一设备重新批准后，可以从上次的位置继续读取。\r"),
    ]:
        entry = rpc(viewer, "terminal.open", title=title)["term"]
        tid = entry["term_id"]
        rpc(viewer, "terminal.attach", term_id=tid)
        capture["term.output"].append(viewer.event("terminal.output", lambda p: p["term_id"] == tid))
        rpc(viewer, "terminal.data", term_id=tid, data=base64.b64encode(message.encode()).decode())
        capture["term.output"].append(viewer.event("terminal.output", lambda p: p["term_id"] == tid))
        rpc(viewer, "terminal.detach", term_id=tid)
    capture["terminal.list"] = rpc(viewer, "terminal.list")
    viewer.rpc("disconnect")
    return capture


def main():
    with tempfile.TemporaryDirectory(prefix="kiteclef-screens-") as temp:
        work = Path(temp)
        with contextlib.ExitStack() as stack:
            data = capture(stack, work)
        snapshot = work / "snapshots.json"
        snapshot.write_text(json.dumps(data, ensure_ascii=False), encoding="utf8")
        dest = ROOT / "docs/architecture/screenshots/final"
        dest.mkdir(parents=True, exist_ok=True)
        probe = 'import CoreText; import Foundation; let f=CTFontCreateWithName("PingFangSC-Regular" as CFString,14,nil); print((CTFontCopyAttribute(f,kCTFontURLAttribute) as! URL).path)'
        font = subprocess.check_output(["swift", "-e", probe], text=True).strip()
        subprocess.run(["flutter", "test", "--no-pub", "--reporter", "expanded", "tool/render_feature_screens_test.dart"], cwd=ROOT / "apps/client", env=dict(os.environ, RD_SCREEN_SNAPSHOTS=str(snapshot), RD_SCREEN_OUTPUT=str(dest), RD_SCREEN_CJK=font), check=True)

if __name__ == "__main__":
    main()
