#!/usr/bin/env python3
"""Stage a verified standalone FFmpeg encoder next to the Windows capture helper."""
import argparse
import hashlib
from pathlib import Path
import re
import shutil
import struct
import tempfile

MACHINE = {"x64": 0x8664, "arm64": 0xAA64}


def pe_machine(path: Path) -> int:
    with path.open("rb") as binary:
        header = binary.read(64)
        if len(header) != 64 or header[:2] != b"MZ":
            raise ValueError(f"{path.name} is not a PE executable")
        offset = struct.unpack_from("<I", header, 60)[0]
        if offset < 64 or offset > path.stat().st_size - 6:
            raise ValueError(f"{path.name} has an invalid PE header offset")
        binary.seek(offset)
        sig, machine = struct.unpack("<4sH", binary.read(6))
        if sig != b"PE\0\0":
            raise ValueError(f"{path.name} has an invalid PE signature")
        return machine


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as binary:
        for block in iter(lambda: binary.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def stage(bundle: Path, executable: Path, digest: str, license_dir: Path, arch: str):
    helper = bundle / "rd-platform.exe"
    final_exe = bundle / "ffmpeg.exe"
    final_notices = bundle / "ffmpeg-notices"
    if not bundle.is_dir() or not helper.is_file():
        raise ValueError("bundle must already contain rd-platform.exe")
    if not re.fullmatch(r"[0-9a-fA-F]{64}", digest):
        raise ValueError("provide the approved SHA-256 of ffmpeg.exe, not of its archive")
    if not executable.is_file() or executable.name.lower() != "ffmpeg.exe":
        raise ValueError("supply the verified standalone ffmpeg.exe")
    if pe_machine(helper) != MACHINE[arch]:
        raise ValueError("rd-platform.exe does not match the chosen architecture")
    if not license_dir.is_dir():
        raise ValueError("provide a notices directory from the verified FFmpeg build")
    notices = sorted(license_dir.iterdir())
    if not notices or any(not p.is_file() or p.is_symlink() for p in notices):
        raise ValueError("notices must be nonempty and contain only regular files")
    if not any("license" in p.name.lower() or "copying" in p.name.lower() for p in notices):
        raise ValueError("notices must include an upstream LICENSE or COPYING file")

    if final_exe.exists() or final_exe.is_symlink() or final_notices.exists() or final_notices.is_symlink():
        # Repeated CMake install is normal; permit only a byte-identical staging result.
        if (final_exe.is_file() and not final_exe.is_symlink()
                and not final_notices.is_symlink() and final_notices.is_dir()
                and sha256(final_exe) == digest.lower()
                and sha256(executable) == digest.lower()
                and pe_machine(final_exe) == MACHINE[arch]
                and {p.name for p in final_notices.iterdir()} == {p.name for p in notices}
                and all((final_notices / p.name).is_file() and not (final_notices / p.name).is_symlink()
                        and sha256(final_notices / p.name) == sha256(p) for p in notices)):
            return final_exe
        raise ValueError("use a clean bundle; refusing to replace a different staged encoder or notices")

    # Commit only after validating copied bytes, not just the source filename.
    with tempfile.TemporaryDirectory(prefix=".encoder-stage-", dir=bundle) as tmp:
        tmp = Path(tmp)
        pending = tmp / "ffmpeg.exe"
        shutil.copyfile(executable, pending)
        if sha256(pending) != digest.lower():
            raise ValueError("ffmpeg.exe SHA-256 does not match the approved build")
        if pe_machine(pending) != MACHINE[arch]:
            raise ValueError("ffmpeg.exe architecture does not match rd-platform.exe")
        pending_notices = tmp / final_notices.name
        pending_notices.mkdir()
        for notice in notices:
            shutil.copyfile(notice, pending_notices / notice.name)
        # No deletion or replacement of existing bundle files.
        pending_notices.rename(final_notices)
        pending.rename(final_exe)
    return final_exe


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--bundle", type=Path, required=True)
    cli.add_argument("--ffmpeg", type=Path, required=True)
    cli.add_argument("--sha256", required=True)
    cli.add_argument("--notices", type=Path, required=True)
    cli.add_argument("--arch", choices=MACHINE, required=True)
    args = cli.parse_args()
    try:
        output = stage(args.bundle, args.ffmpeg, args.sha256, args.notices, args.arch)
    except (OSError, ValueError) as error:
        cli.exit(1, f"Unable to stage Windows encoder: {error}\n")
    print(f"Verified and staged {output.name} for {args.arch}")


if __name__ == "__main__":
    main()
