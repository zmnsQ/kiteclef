"""Exercise macOS mirror leases using two disposable displays, on a logged-in Mac.

Pass the built rd-screen-helper path. The test does not select a physical screen.
"""
import argparse
import contextlib
import json
from pathlib import Path
import select
import subprocess
import tempfile
import time


def read(proc):
    if not select.select([proc.stdout], [], [], 10)[0]:
        raise TimeoutError("display guardian did not answer")
    data = proc.stdout.readline()
    if not data:
        raise RuntimeError(f"display guardian closed output: {proc.poll()}")
    return json.loads(data)


def write_command(proc, name):
    proc.stdin.write(json.dumps({name: True}) + "\n")
    proc.stdin.flush()


def target_state(target):
    target.stdin.write("q")
    target.stdin.flush()
    return read(target)


@contextlib.contextmanager
def process(*args):
    proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        yield proc
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        proc.stdout.close()


def run(screen_helper):
    root = Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory() as tmp:
        guardian, target = [Path(tmp) / name for name in ("rd-mirror-helper", "target")]
        for binary, src in [(guardian, "crates/media/macos/MirrorDisplay.m"),
                            (target, "tests/interop/mirror_target.m")]:
            subprocess.run(["xcrun", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                            "-framework", "CoreGraphics", "-framework", "Foundation",
                            "-framework", "ColorSync", root / src, "-o", binary], check=True)

        with process(target) as follower:
            uid = read(follower)["id"]
            original = target_state(follower)
            for ending in ["release", "eof", "kill"]:
                with process(guardian, "--lease", "1920", "1200", "60", uid) as lease:
                    assert read(lease)["ready"]
                    write_command(lease, "apply")
                    proposed = read(lease)["proposed"]
                    assert proposed["mode"] == {"width": 1920, "height": 1200, "fps": 60}
                    source = proposed["display_id"]
                    write_command(lease, "hold")
                    assert read(lease)["leased"]
                    fresh = json.loads(subprocess.check_output([screen_helper, "--displays"]))
                    d = next(d for d in fresh["displays"] if d["display_id"] == source)
                    assert (d["width"], d["height"], d["scale"]) == (1920, 1200, 2)
                    state = target_state(follower)
                    assert state["mirror"] and state["master"] == source
                    if ending == "kill":
                        lease.kill()
                    else:
                        if ending == "release":
                            write_command(lease, "release")
                        else:
                            lease.stdin.close()
                        assert read(lease)["released"]
                subprocess.run([guardian, "--verify-released", source], check=True)
                for _ in range(100):
                    if target_state(follower) == original:
                        break
                    time.sleep(.025)
                else:
                    raise AssertionError("original display mode and placement were not restored")
                print(f"{ending}: 1920×1200 @2x, follower restored")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("screen_helper", type=Path)
    run(parser.parse_args().screen_helper.resolve())
