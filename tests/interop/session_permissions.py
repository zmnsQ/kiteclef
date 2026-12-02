"""Exercise a live Host policy against current and legacy viewers over real DTLS."""

import hashlib
import os
import pathlib
import time


def check_permissions(stack, env, login, work, node, start, secure):
    observations = [
        _check_viewer(stack, env, login, work, node, start, secure, legacy)
        for legacy in (False, True)
    ]
    return {
        "signed_dtls_sessions": 4,
        "viewer_observations": observations,
        "held_input_released": True,
        "inbound_and_outbound_office_blocked": True,
        "partial_file_frozen": True,
        "media_continued": True,
        "original_directions_restored": True,
        "new_session_reset": True,
    }


def _check_viewer(stack, env, login, work, node, start, secure, legacy):
    source = work / "permission-sample.bin"
    source.write_bytes(os.urandom(4 * 1024 * 1024))
    small = work / "restored.bin"
    small.write_bytes(b"explicitly accepted after restore")
    kind = "legacy" if legacy else "current"
    inbox = work / f"policy-{kind}-inbox"
    host = node(stack, "host", dict(env, RD_LOOPBACK_ICE="1", RD_INBOX=str(inbox)))
    viewer_env = dict(
        env, RD_LOOPBACK_ICE="1", RD_INBOX=str(work / f"policy-{kind}-viewer")
    )
    if legacy:
        viewer_env["RD_INTEROP_FAULT"] = "legacy-permissions"
    viewer = node(stack, "viewer", viewer_env)
    assert (
        host.rpc("session.permissions.get", error=True)["data"]["code"] == "FORBIDDEN"
    )
    hi = host.rpc("login", dict(login, name=f"policy-host-{kind}"))
    vi = viewer.rpc("login", dict(login, name=f"policy-viewer-{kind}"))
    assert (
        host.rpc("session.permissions.get", error=True)["data"]["code"]
        == "STALE_GENERATION"
    )
    sid = start(host, viewer, hi, vi)
    secure(host, viewer, sid)

    initial = host.rpc("session.permissions.get")
    assert set(initial["approved_scopes"]) == set(initial["effective_scopes"])
    assert initial["input"] and initial["clipboard"] and initial["file"]
    forbidden = viewer.rpc("session.permissions.set", {"input": False}, error=True)
    assert forbidden["data"]["code"] == "FORBIDDEN", forbidden
    assert (
        host.rpc(
            "session.permissions.set", {"input": False, "generation": 7}, error=True
        )["data"]["code"]
        == "STALE_GENERATION"
    )
    assert host.rpc("session.permissions.get") == initial
    viewer.rpc("input.key", {"usage": 7, "down": True})
    host.event("input.state", lambda p: p["state"]["keys"] == [7])
    viewer.rpc("input.button", {"button": "left", "down": True})
    host.event("input.state", lambda p: p["state"]["buttons"] == ["left"])
    outgoing = host.rpc("file.send", {"path": str(small), "paused": True})["file_id"]
    viewer.event("file.offered", lambda p: p["file_id"] == outgoing)
    viewer.rpc("file.accept", {"file_id": outgoing})
    host.event("file.progress", lambda p: p["file_id"] == outgoing)
    offer = viewer.rpc("file.send", {"path": str(source)})
    fid = offer["file_id"]
    host.event("file.offered", lambda p: p["file_id"] == fid)
    host.rpc("file.accept", {"file_id": fid})
    viewer.event(
        "file.progress",
        lambda p: p["file_id"] == fid and 0 < p["next_offset"] < offer["size"],
    )
    disabled = host.rpc(
        "session.permissions.set",
        {"input": False, "clipboard": False, "file": False},
    )
    assert set(disabled["effective_scopes"]) == {"view", "audio"}
    host.event("input.state", lambda p: p["state"] == {"keys": [], "buttons": []})
    host.event(
        "file.result",
        lambda p: p["file_id"] == fid and p["reason"] == "permission_revoked",
    )
    viewer.event(
        "file.result", lambda p: p["file_id"] == fid and p["status"] == "rejected"
    )
    if legacy:
        host.event(
            "file.paused",
            lambda p: p["file_id"] == outgoing and p["reason"] == "permission_revoked",
        )
    else:
        host.event(
            "file.result",
            lambda p: p["file_id"] == outgoing and p["reason"] == "permission_revoked",
        )
        viewer.event(
            "file.result",
            lambda p: p["file_id"] == outgoing and p["reason"] == "permission_revoked",
        )
        assert viewer.event("session.permissions.changed") == disabled
    receiver_folder = inbox / vi["device_id"] / fid
    partial = receiver_folder / f".{fid}.part"
    partial_size = partial.stat().st_size
    assert 0 < partial_size < offer["size"]
    assert (
        host.rpc("clipboard.set", {"text": "blocked local"}, error=True)["data"]["code"]
        == "FORBIDDEN"
    )
    assert (
        host.rpc("file.send", {"path": str(source)}, error=True)["data"]["code"]
        == "FORBIDDEN"
    )
    counts = {
        name: sum(k == name for k, _ in host.history)
        for name in (
            "input.state",
            "input.motion",
            "clipboard.changed",
            "file.offered",
        )
    }
    office = [
        ("input.key", {"usage": 12, "down": True}),
        ("input.motion", {"x_total": 500, "y_total": 700}),
        ("clipboard.set", {"text": "blocked remote"}),
        ("file.send", {"path": str(small)}),
    ]
    for m, p in office:
        res = viewer.rpc(m, p, error=not legacy)
        if not legacy:
            assert res["data"]["code"] == "FORBIDDEN"
        elif m == "file.send":
            viewer.event(
                "file.result",
                lambda v, file_id=res["file_id"]: (
                    v["file_id"] == file_id and v["status"] == "rejected"
                ),
            )
    # On the legacy peer these messages were actually transmitted. Continuing
    # media and an ordered file rejection show the Host serviced its channels.
    first = viewer.event("media.preview", lambda p: p["sid"] == sid)["frame_id"]
    viewer.event(
        "media.preview", lambda p: p["sid"] == sid and p["frame_id"] > first + 3
    )
    viewer.event("media.pcm", lambda p: p["sid"] == sid)
    # Sample counters after revocation, so queued JPEG/PCM from before the
    # switch cannot be counted as continued delivery.
    baseline = viewer.rpc("stats")
    deadline = time.monotonic() + 6
    while True:
        now = viewer.rpc("stats")
        frames = now.get("video", {}).get("frames", 0) - baseline.get("video", {}).get(
            "frames", 0
        )
        packets = now.get("audio", {}).get("packets", 0) - baseline.get(
            "audio", {}
        ).get("packets", 0)
        if frames >= 3 and packets >= 3:
            break
        assert time.monotonic() < deadline, (baseline, now)
        time.sleep(0.08)
    assert all(
        sum(k == name for k, _ in host.history) == count
        for name, count in counts.items()
    )
    assert (
        partial.stat().st_size == partial_size
        and not (receiver_folder / source.name).exists()
    )
    restored = host.rpc(
        "session.permissions.set", {"input": True, "clipboard": True, "file": True}
    )
    assert restored == initial
    if not legacy:
        assert (
            viewer.event("session.permissions.changed", lambda p: p["file"]) == restored
        )
        assert (
            viewer.rpc("file.send", {"file_id": fid, "path": str(source)}, error=True)[
                "data"
            ]["code"]
            == "FORBIDDEN"
        )
    if legacy:
        host.rpc("file.resume")
    else:
        outgoing = host.rpc("file.send", {"path": str(small)})["file_id"]
    viewer.event("file.offered", lambda p: p["file_id"] == outgoing)
    viewer.rpc("file.accept", {"file_id": outgoing})
    delivered = viewer.event("file.received", lambda p: p["file_id"] == outgoing)
    assert pathlib.Path(delivered["path"]).read_bytes() == small.read_bytes()
    viewer.rpc("input.key", {"usage": 16, "down": True})
    host.event("input.state", lambda p: p["state"]["keys"] == [16])
    for src, dst in ((host, viewer), (viewer, host)):
        src.rpc("clipboard.set", {"text": f"restored-{src.role}"})
        dst.event(
            "clipboard.changed",
            lambda p, expected=f"restored-{src.role}": p["text"] == expected,
        )
    new = viewer.rpc("file.send", {"path": str(small)})["file_id"]
    host.event("file.offered", lambda p: p["file_id"] == new)
    host.rpc("file.accept", {"file_id": new})
    result = host.event("file.received", lambda p: p["file_id"] == new)
    assert pathlib.Path(result["path"]).read_bytes() == small.read_bytes()
    assert result["sha256"] == hashlib.sha256(small.read_bytes()).hexdigest()
    host.rpc("session.permissions.set", {"input": False})
    viewer.rpc("disconnect")
    host.event("session.closed", lambda p: p["sid"] == sid)
    next_sid = start(host, viewer, hi, vi, scopes=["view", "input", "clipboard.read"])
    secure(host, viewer, next_sid)
    current = host.rpc("session.permissions.get")
    assert current["input"] and current["clipboard"] and not current["file"]
    error = host.rpc(
        "session.permissions.set", {"input": False, "file": True}, error=True
    )
    assert (
        error["data"]["code"] == "FORBIDDEN"
        and host.rpc("session.permissions.get") == current
    )
    host.rpc("session.permissions.set", {"clipboard": False})
    host.rpc("session.permissions.set", {"clipboard": True})
    assert host.rpc("session.permissions.get")["effective_scopes"] == [
        "view",
        "input",
        "clipboard.read",
    ]
    assert (
        viewer.rpc("clipboard.set", {"text": "forbidden write direction"}, error=True)[
            "data"
        ]["code"]
        == "FORBIDDEN"
    )
    viewer.rpc("disconnect")
    host.event("session.closed", lambda p: p["sid"] == next_sid)
    return {
        "viewer": kind,
        "partial_bytes_while_disabled": partial_size,
        "new_decoded_video_frames_while_disabled": frames,
        "new_audio_packets_while_disabled": packets,
    }
