"""Capture four production macOS windows with isolated real Go/Rust endpoints.

Run on a logged-in Mac: python3 apps/client/tool/capture_redesign.py
The temporary Release build does not overwrite the installed desktop app.
"""
import argparse
import contextlib
import json
import os
import secrets
import shutil
import ssl
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import urllib.request

from measure_native_media import build_runner

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tests/interop"))
from m3 import Node, certificates, close_process, ephemeral_port

PHASES = ("01-login", "02-register", "03-device-stage-dock", "04-all-devices")
WINDOW_ID = """
import AppKit
import CoreGraphics
let pid = pid_t(CommandLine.arguments[1])!
let expected = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
guard let app = NSRunningApplication(processIdentifier: pid),
      app.bundleURL?.resolvingSymlinksInPath() == expected else { exit(1) }
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                      kCGNullWindowID) as? [[String: Any]] ?? []
let own = list.filter { $0[kCGWindowOwnerPID as String] as? Int32 == pid &&
                        $0[kCGWindowLayer as String] as? Int == 0 &&
                        $0[kCGWindowName as String] as? String == "筝序 · Kiteclef" }
guard own.count == 1, let id = own[0][kCGWindowNumber as String] as? Int else { exit(2) }
print(id)
"""


def start_design_control(stack, work):
    cert, key = certificates(work)
    control = work / "control"
    subprocess.run(["go", "build", "-o", control, "./cmd/control"],
                   cwd=ROOT / "services/control", check=True)
    account = {"email": "studio@example.test", "password": secrets.token_urlsafe(32)}
    address = f"127.0.0.1:{ephemeral_port()}"
    # The empty form shows the enabled policy. This capture never sends mail.
    env = {"PATH": os.environ["PATH"], "CONTROL_ADDR": address, "TLS_CERT": str(cert),
           "TLS_KEY": str(key), "REGISTRATION_MODE": "open", "SEED_EMAIL": account["email"],
           "SEED_PASSWORD": account["password"], "RD_REGISTRATION_EMAIL_VERIFICATION": "true",
           "RD_SMTP_HOST": "127.0.0.1", "RD_SMTP_PORT": "1",
           "RD_SMTP_USERNAME": "fixture@example.test", "RD_SMTP_PASSWORD": secrets.token_urlsafe(24)}
    log = stack.enter_context((work / "control.log").open("wb"))
    server = subprocess.Popen([control], env=env, stdout=log, stderr=log)
    stack.callback(close_process, server)
    account["server"] = "https://" + address + "/v1"
    trust = ssl.create_default_context(cafile=str(work / "ca.pem"))
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline and server.poll() is None:
        try:
            with urllib.request.urlopen(account["server"] + "/instance", context=trust, timeout=1) as reply:
                if json.load(reply).get("registration_email_verification") is True:
                    break
        except OSError:
            time.sleep(.05)
    else:
        raise RuntimeError("Local verified-registration instance did not start")
    config = work / "control.json"
    config.touch(mode=0o600)
    config.write_text(json.dumps(account))
    return account


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--runner", type=Path, help="an isolated app built with tool/redesign_window.dart")
    ap.add_argument("--output", type=Path, default=ROOT / "docs/architecture/screenshots/redesign")
    args = ap.parse_args()
    with tempfile.TemporaryDirectory(prefix="kiteclef-design-") as tmp, contextlib.ExitStack() as stack:
        work = Path(tmp)
        app = (args.runner or build_runner(work, "tool/redesign_window.dart", release=True)).resolve()
        if app == Path("/Applications") or Path("/Applications") in app.parents:
            raise RuntimeError("Use the isolated redesign fixture build")
        swift = work / "window.swift"
        swift.write_text(WINDOW_ID)
        helper = work / "find-window"
        subprocess.run(["xcrun", "swiftc", swift, "-o", helper], check=True)
        account = start_design_control(stack, work)
        env = {k: os.environ[k] for k in ("HOME", "PATH", "TMPDIR", "LANG", "USER") if k in os.environ}
        env.update(RD_CA_DER=str(work / "ca.der"), RD_LOOPBACK_ICE="1")
        for i, name in enumerate(("剪辑工作站", "审片 Mac mini")):
            peer = Node(stack, "host", dict(env, RD_IDENTITY_DIR=str(work / str(i) / "id"),
                                           RD_INBOX=str(work / str(i) / "inbox")), node_dir=app/"Contents/Helpers")
            peer.rpc("login", dict(account, name=name))
        gui = subprocess.Popen([app / "Contents/MacOS/remote_desktop"],
                               env=dict(env, RD_REDESIGN_DIR=str(work), RD_DATA_DIR=str(work/"viewer")))
        stack.callback(close_process, gui)
        args.output.mkdir(parents=True, exist_ok=True)
        for phase in PHASES:
            deadline = time.monotonic() + 60
            while not (work / f"ready-{phase}").exists():
                if gui.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError(f"fixture ended or timed out before {phase}")
                time.sleep(.1)
            window = subprocess.check_output([helper, str(gui.pid), app], text=True).strip()
            if not window.isdecimal() or int(window) < 1:
                raise RuntimeError("no verified fixture window")
            shot = work / f"{phase}.png"
            subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l", window, shot], check=True)
            if shot.stat().st_size < 10000:
                raise RuntimeError(f"Empty or incomplete window capture: {phase}")
            (work / f"saved-{phase}").touch()
        if gui.wait(timeout=20):
            raise RuntimeError("Fixture failed during shutdown")
        for phase in PHASES:
            name = phase + ".png"
            shutil.copyfile(work / name, args.output / name)
            print(f"Saved {name}", flush=True)


if __name__ == "__main__":
    main()
