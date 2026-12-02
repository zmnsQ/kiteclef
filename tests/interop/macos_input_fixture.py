"""Verify macOS permissions or exercise input against the Release app's own window."""

import argparse
import contextlib
import json
import os
import plistlib
import secrets
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

from m3 import ROOT, certificates, close_process, ephemeral_port


RELEASE = ROOT / "apps/client/build/macos/Build/Products/Release/remote_desktop.app"
BUNDLE_ID = "dev.remotedesktop.remoteDesktop"


def release_identity(app):
    with (app / "Contents/Info.plist").open("rb") as f:
        info = plistlib.load(f)
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        raise RuntimeError("expected the production Remote Desktop bundle identifier")
    subprocess.run(
        ["/usr/bin/codesign", "--verify", "--strict", "--deep", app], check=True,
        capture_output=True, text=True,
    )
    signature = subprocess.run(
        ["/usr/bin/codesign", "-dv", "--verbose=4", app], check=True,
        capture_output=True, text=True,
    ).stderr.splitlines()
    cdhash = next(line.partition("=")[2] for line in signature if line.startswith("CDHash="))
    return {"path": str(app), "bundle_id": BUNDLE_ID, "cdhash": cdhash}


def private_file(path, data=b""):
    with os.fdopen(
        os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb"
    ) as f:
        f.write(data)


def launch(app, work, flag, result, *, redirect=False, background=True):
    # Use the app path, not its identifier. Xcode, worktrees and installed copies
    # share a bundle identifier and may have different designated requirements.
    stdout = work / (result if redirect else flag.removeprefix("--") + ".stdout")
    stderr = work / (flag.removeprefix("--") + ".stderr")
    private_file(stdout)
    private_file(stderr)
    args = ["/usr/bin/open", "-n", "-W"]
    if background:
        args.append("-g")
    args.extend(["--stdout", stdout, "--stderr", stderr, "--env",
                 f"RD_INPUT_DIAGNOSTIC_DIR={work}", "-a", app, "--args", flag])
    try:
        subprocess.run(args, check=True, timeout=300 if flag == "--verify-input" else 30)
    except subprocess.TimeoutExpired as exc:
        (work / "stop").touch(mode=0o600, exist_ok=True)
        raise RuntimeError(f"Release timed out handling {flag}") from exc
    path = work / result
    try:
        report = json.loads(path.read_bytes())
    except (OSError, ValueError) as exc:
        raise RuntimeError(f"Release did not produce {result} for {flag}") from exc
    if not isinstance(report, dict):
        raise RuntimeError(f"invalid response to {flag}")
    return report


def start_control(stack, work):
    cert, key = certificates(work)
    executable = work / "control"
    subprocess.run(["go", "build", "-o", executable, "./cmd/control"],
                   cwd=ROOT / "services/control", check=True)
    server = f"127.0.0.1:{ephemeral_port()}"
    email, password = "input@example.test", secrets.token_urlsafe(32)
    # Start a new in-memory account with no external database or TURN endpoints.
    env = {"PATH": os.environ["PATH"], "CONTROL_ADDR": server,
           "SEED_EMAIL": email, "SEED_PASSWORD": password,
           "TLS_CERT": str(cert), "TLS_KEY": str(key)}
    log = stack.enter_context((work / "control.log").open("wb"))
    control = subprocess.Popen([executable], env=env, stdout=log, stderr=log)
    stack.callback(close_process, control)
    origin = "https://" + server
    tls = ssl.create_default_context(cafile=str(work / "ca.pem"))
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if control.poll() is not None:
            raise RuntimeError("temporary Go control service exited")
        try:
            with urllib.request.urlopen(origin + "/healthz", context=tls, timeout=1) as response:
                if response.status == 204:
                    break
        except (OSError, urllib.error.URLError):
            time.sleep(0.04)
    else:
        raise RuntimeError("temporary TLS control service did not become ready")
    private_file(work / "control.json", json.dumps({
        "server": origin + "/v1", "email": email, "password": password,
    }).encode())


def verify_window(observation):
    if observation.get("ok") is not True:
        raise RuntimeError(observation.get("error", "Release input diagnostic failed"))
    if observation.get("source") != "synthetic" or set(observation.get("scopes", [])) != {"view", "input"}:
        raise RuntimeError("unexpected capture source or session permissions")
    if observation.get("dtls_verified") is not True or observation.get("released_on_disconnect") is not True:
        raise RuntimeError("missing verified session or disconnect release")
    window = observation["window"]
    target = observation["input_target"]
    if target["mode"] != "postToPid" or (target["pid"],target["window"]) != (window["pid"],window["window"]):
        raise RuntimeError("the live Rust Host did not confirm PID-directed delivery")
    if target["helper_pid"] <= 1 or target["helper_pid"] == window["pid"]:
        raise RuntimeError("expected independent sender and fixture processes")
    for name in ("host_dtls","viewer_dtls"):
        proof = observation[name]
        if not proof.get("signed") or proof["signed"] != proof.get("der") or proof["signed"] != proof.get("sdp"):
            raise RuntimeError(f"missing three-way DTLS evidence from {name}")
    events = observation["events"]
    if not events or any(
        e["pid"] != window["pid"] or e["target_window"] != window["window"] for e in events
    ):
        raise RuntimeError("input event did not belong to the owned fixture")
    pointer = {1, 2, 3, 4, 5, 6, 22, 25, 26}
    if not any(e["type"] in pointer and e["appkit_window"] == window["window"] for e in events):
        raise RuntimeError("no pointer event arrived at the AppKit fixture window")
    kinds = {e["type"] for e in events}
    if not pointer.union({10, 11, 12}).issubset(kinds):
        raise RuntimeError(f"missing event classes: {sorted(pointer.union({10,11,12}) - kinds)}")
    edges = [(e["type"], e["key"]) for e in events]
    for pair in [(10, 0), (11, 0), (10, 11), (11, 11)]:
        if pair not in edges:
            raise RuntimeError(f"missing keyboard transition {pair}")
    if not any(e["type"] == 10 and e["key"] == 0 and e["flags"] & (1 << 17) for e in events):
        raise RuntimeError("Shift+A modifier did not reach the window")
    if not any(e["type"] == 22 and e["dy"] == -2 and e["dx"] == -1 for e in events):
        raise RuntimeError("both scroll axes did not reach the window")
    split = observation["before_disconnect_events"]
    if not 0 < split <= len(edges) or (10, 11) not in edges[:split] or (11, 11) not in edges[split:]:
        raise RuntimeError("held key release crossed the wrong disconnect boundary")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=RELEASE, help="existing signed production Release .app")
    parser.add_argument("--run", action="store_true", help="exercise the approved session against its own window")
    parser.add_argument("--output", type=Path, help="write the resulting JSON observation")
    args = parser.parse_args()
    report = {}
    try:
        if sys.platform != "darwin":
            raise RuntimeError("requires macOS with a logged-in graphical session")
        app = args.app.resolve(strict=True)
        report["release"] = release_identity(app)
        with tempfile.TemporaryDirectory(prefix="rd-input-") as tmp, contextlib.ExitStack() as stack:
            work = Path(tmp)
            runner = launch(app, work, "--permission-status", "runner.json", redirect=True)
            helper = launch(app, work, "--input-helper-status", "helper-status.json")
            if not all(isinstance(runner.get(k), bool) for k in ("screen","input")):
                raise RuntimeError("unexpected native Runner permission report")
            if not isinstance(helper.get("helper",{}).get("input"), bool):
                raise RuntimeError("missing permission preflight from the bundled input helper")
            expected = app / "Contents/Helpers/rd-screen-helper"
            if Path(helper["path"]).resolve() != expected.resolve():
                raise RuntimeError("input helper path does not belong to the selected Release")
            report["permissions"] = {"runner": runner, "app_child": helper}
            report["initial_ready_for_input"] = helper.get("input") is True
            report["ready_for_input"] = report["initial_ready_for_input"]
            if args.run:
                start_control(stack, work)
                observed = launch(app, work, "--verify-input", "result.json", background=False)
                report["observation"] = observed
                if "permissions" in observed:
                    report["ready_for_input"] = observed["permissions"].get("input") is True
                verify_window(observed)
            report["ok"] = True
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as exc:
        report.update(ok=False, error=str(exc))
    data = json.dumps(report, ensure_ascii=False, indent=2)
    print(data)
    if args.output:
        args.output.write_text(data + "\n")
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
