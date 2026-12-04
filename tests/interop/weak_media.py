"""Exercise media recovery through a private loopback TURN relay with packet shaping.

Requires coturn, ffmpeg, a locally built control binary, and rd-host/rd-viewer.
For macOS window tests pass the production capture helper. Example after building:
  python3 tests/interop/weak_media.py --nodes target/debug --control /tmp/rd-control \
      --screen-helper /path/to/rd-screen-helper --startup-kbps 2000 --drop-first \
      --kbps 600 --drop-every 20 --duration 20 --recovery 30 --expect-adaptation
All identities and TURN credentials are isolated. Only TURN envelopes and clear RTP
headers are inspected; pass/fail is based on the actual decoded and presented frame.
"""

import argparse
import asyncio
import json
import os
import secrets
import selectors
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from collections import Counter
from contextlib import ExitStack
from pathlib import Path

import m3


def video_timestamp(message):
    """Inspect one outbound ChannelData or Send Indication for a video RTP header."""
    if len(message) < 4:
        return None
    if 0x40 <= message[0] <= 0x7F:
        size = int.from_bytes(message[2:4], "big")
        data = message[4 : 4 + size]
    elif message[:2] == b"\x00\x16":  # STUN Send Indication; DATA attr.
        index = 20
        while index + 4 <= len(message):
            kind, size = struct.unpack_from("!HH", message, index)
            index += 4
            if kind == 0x13:
                data = message[index : index + size]
                break
            index += (size + 3) & ~3
        else:
            return None
    else:
        return None
    # rd-rtc video PTs for H.264/HEVC in both legacy and extended profiles.
    if len(data) < 12 or data[0] >> 6 != 2 or data[1] & 127 not in (102, 104, 106, 108):
        return None
    return int.from_bytes(data[4:8], "big")


class ReturnPackets(asyncio.DatagramProtocol):
    def __init__(self, transport, client):
        self.transport = transport
        self.client = client

    def datagram_received(self, data, addr):
        self.transport.sendto(data, self.client)


class Link(asyncio.DatagramProtocol):
    def __init__(self, turn, delay_ms, drop_first):
        self.turn = turn
        self.delay = delay_ms / 1000
        self.drop_first = drop_first
        self.first_timestamp = None
        self.first_packet_at = None
        self.clients = {}
        self.pending = {}
        self.count = Counter()
        self.rate_bps = 0
        self.drop_every = 0
        self.next_send = {}

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, client):
        if client not in self.clients:
            if client not in self.pending:
                self.pending[client] = []
                asyncio.create_task(self.open_client(client))
            self.pending[client].append(data)
        else:
            self.forward(data, self.clients[client])

    async def open_client(self, client):
        loop = asyncio.get_running_loop()
        out, _ = await loop.create_datagram_endpoint(
            lambda: ReturnPackets(self.transport, client),
            remote_addr=("127.0.0.1", self.turn),
        )
        self.clients[client] = out
        for packet in self.pending.pop(client):
            self.forward(packet, out)

    def forward(self, data, out):
        loop = asyncio.get_running_loop()
        now = loop.time()
        due = now + self.delay
        timestamp = video_timestamp(data)
        if timestamp is not None:
            if self.first_timestamp is None:
                self.first_timestamp = timestamp
                self.first_packet_at = time.monotonic()
            self.count["offered_bytes"] += len(data)
            self.count["video_packets"] += 1
            if self.drop_first and timestamp == self.first_timestamp:
                self.count["lost_first_frame"] += 1
                return
            if self.drop_every and self.count["video_packets"] % self.drop_every == 0:
                self.count["lost_periodic"] += 1
                return
        # Separate, full-duplex finite FIFOs. RTCP, DTLS and SCTP contend
        # with video on their respective uplink, just as they do on the wire.
        if self.rate_bps:
            depart = max(now, self.next_send.get(out, 0))
            if depart - now > 0.08:
                self.count[
                    "lost_overflow" if timestamp is not None else "lost_other"
                ] += 1
                return
            self.next_send[out] = depart + len(data) * 8 / self.rate_bps
            due = self.next_send[out] + self.delay
        if timestamp is not None:
            self.count["accepted_bytes"] += len(data)
        loop.call_at(due, out.sendto, data)


def close_link(loop, thread, transport, link):
    def stop():
        transport.close()
        for out in link.clients.values():
            out.close()
        loop.stop()

    loop.call_soon_threadsafe(stop)
    thread.join()
    loop.close()


def launch_link(stack, turn_port, args):
    loop = asyncio.new_event_loop()
    link = Link(turn_port, args.delay_ms, args.drop_first)
    transport, _ = loop.run_until_complete(
        loop.create_datagram_endpoint(lambda: link, local_addr=("127.0.0.1", 0))
    )
    thread = threading.Thread(target=loop.run_forever)
    thread.start()
    stack.callback(close_link, loop, thread, transport, link)
    return transport.get_extra_info("sockname")[1], link


def start_turn(stack, work, args):
    port = m3.ephemeral_port(True)
    secret = secrets.token_urlsafe(32)
    config = work / "turn.conf"
    config.write_text(
        f"listening-ip=127.0.0.1\nrelay-ip=127.0.0.1\nlistening-port={port}\n"
        f"realm=rd.test\nuse-auth-secret\nstatic-auth-secret={secret}\nno-cli\n"
        "no-tcp\nno-tls\nno-dtls\nno-tcp-relay\nno-multicast-peers\nallow-loopback-peers\n"
        "allowed-peer-ip=127.0.0.1\ndenied-peer-ip=0.0.0.0-255.255.255.255\n"
        f"denied-peer-ip=::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff\npidfile={work}/turn.pid\n"
    )
    turn = subprocess.Popen([args.turnserver, "-c", config], stdout=subprocess.DEVNULL)
    stack.callback(m3.close_process, turn)
    return port, secret


def input_probe(host, viewer):
    # The Rust echo backend and the node-only clipboard receiver avoid all real
    # OS input / system clipboard operations. Return a unique receipt over the
    # same reliable RTC control channel after observing the key at the host.
    token = secrets.token_hex(8)
    started = time.monotonic()
    viewer.rpc("input.key", {"usage": 4, "down": True})
    host.event("input.state", lambda p: p["state"]["keys"] == [4], timeout=5)
    host_seen = time.monotonic()
    host.rpc("clipboard.set", {"text": token})
    received = None
    try:
        viewer.event("clipboard.changed", lambda p: p["text"] == token, timeout=3)
        received = time.monotonic()
    except RuntimeError as error:
        if "timeout" not in str(error):
            raise
    viewer.rpc("input.key", {"usage": 4, "down": False})
    host.event("input.state", lambda p: p["state"]["keys"] == [], timeout=5)
    return {
        "viewer_to_host_ms": round((host_seen - started) * 1000, 1),
        "application_round_trip_ms": round((received - started) * 1000, 1)
        if received
        else None,
    }


def sample(host, viewer, link, duration, label):
    rates, samples = [], []
    started = time.monotonic()
    deadline = started + duration
    last = started, link.count["offered_bytes"], link.count["accepted_bytes"]
    while time.monotonic() < deadline:
        time.sleep(1)
        stats = host.rpc("stats")
        rate = stats.get("video_rate") or {}
        if rate.get("target_bps") is not None:
            rates.append(rate["target_bps"])
        now = (
            time.monotonic(),
            link.count["offered_bytes"],
            link.count["accepted_bytes"],
        )
        samples.append(
            {
                "elapsed_s": round(now[0] - started, 3),
                "target": rate,
                "host_video": stats.get("sent.video"),
                "encoder_rate": stats.get("encoder_rate"),
                "input": input_probe(host, viewer),
                "offered_bps": round((now[1] - last[1]) * 8 / (now[0] - last[0])),
                "accepted_bps": round((now[2] - last[2]) * 8 / (now[0] - last[0])),
                "path": stats.get("path"),
                "viewer": viewer.rpc("stats").get("video"),
            }
        )
        last = now
    if samples:
        print(
            f"{label}: {len(samples)} samples, decoded "
            f"{samples[0]['viewer']['frames']}..{samples[-1]['viewer']['frames']}, "
            f"targets {min(rates) if rates else None}..{max(rates) if rates else None}",
            file=sys.stderr,
            flush=True,
        )
    return rates, samples


def run(stack, work, args):
    turn_port, secret = start_turn(stack, work, args)
    port, link = launch_link(stack, turn_port, args)
    link.rate_bps = args.startup_kbps * 1000
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(
            ("RD_", "CONTROL_", "REGISTRATION_", "TURN_", "SEED_", "TLS_")
        )
        and k != "DATABASE_URL"
    }
    seed = {"email": "media@example.test", "password": secrets.token_urlsafe(24)}
    cert, key = m3.certificates(work)
    addr = f"127.0.0.1:{m3.ephemeral_port()}"
    proc = subprocess.Popen(
        [args.control],
        env=dict(
            env,
            CONTROL_ADDR=addr,
            SEED_EMAIL=seed["email"],
            SEED_PASSWORD=seed["password"],
            TLS_CERT=str(cert),
            TLS_KEY=str(key),
            TURN_SECRET=secret,
            TURN_URLS=f"turn:127.0.0.1:{port}?transport=udp",
        ),
        stderr=subprocess.DEVNULL,
    )
    stack.callback(m3.close_process, proc)
    for _ in range(100):
        try:
            with socket.create_connection(("127.0.0.1", int(addr.split(":")[1])), 0.1):
                break
        except OSError:
            time.sleep(0.05)
    env.update(RD_FORCE_TURN="1", RD_LOOPBACK_ICE="1", RD_CA_DER=str(work / "ca.der"))
    source = "synthetic"
    if args.screen_helper:
        env.update(RD_SCREEN_HELPER=str(args.screen_helper), RD_SCREEN_FIXTURE="1")
        owner_command = [args.screen_helper, "--fixture-owner", "--fixture-wallpaper"]
        if args.still:
            owner_command.append("--fixture-still")
        owner = subprocess.Popen(
            owner_command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            env=env,
        )
        stack.callback(m3.close_process, owner)
        with selectors.DefaultSelector() as ready:
            ready.register(owner.stdout, selectors.EVENT_READ)
            if not ready.select(10):
                raise TimeoutError("fixture window did not open")
        fixture = json.loads(owner.stdout.readline())
        source = fixture.get("fixture_source", "capture-window")
        if args.still and not fixture.get("fixture_still"):
            raise RuntimeError(
                "capture helper does not support an unchanging test window"
            )
        env.update(
            RD_SCREEN_FIXTURE_PID=str(owner.pid),
            RD_SCREEN_FIXTURE_ID=str(fixture["window_id"]),
        )
    peers = [
        m3.Node(
            stack,
            role,
            dict(
                env,
                RD_IDENTITY_DIR=str(work / role),
                RD_INBOX=str(work / (role + "-inbox")),
            ),
            source="screen" if role == "host" and args.screen_helper else "synthetic",
            node_dir=args.nodes,
            input_backend="echo",
        )
        for role in ("host", "viewer")
    ]
    h, v = peers
    login = dict(seed, server="https://" + addr + "/v1")
    hi, vi = [peer.rpc("login", dict(login, name=peer.role)) for peer in peers]
    before = time.monotonic()
    sid = m3.start_session(
        h, v, hi, vi, scopes=["view", "input", "clipboard.read", "clipboard.write"]
    )
    paths = m3.secure(h, v, sid)
    both_ready = time.monotonic()
    assert all("relay" in (p["local_type"], p["remote_type"]) for p in paths), paths
    try:
        frame = v.event("media.preview", lambda p: p["sid"] == sid, timeout=20)
    except RuntimeError as error:
        raise AssertionError(("no decoded preview", dict(link.count), paths)) from error
    first = time.monotonic()
    assert link.first_packet_at and (
        not args.drop_first or link.count["lost_first_frame"]
    )
    m3.framebuffer(frame)
    v.rpc("preview.presented", {"frame_id": frame["frame_id"]})
    v.event("engine", lambda e: e["type"] == "presented")
    result = {
        "both_ready_from_connect_ms": round((both_ready - before) * 1000),
        "first_video_packet_from_connect_ms": round(
            (link.first_packet_at - before) * 1000
        ),
        "first_preview_from_connect_ms": round((first - before) * 1000),
        "first_preview_from_video_ms": round((first - link.first_packet_at) * 1000),
        "path": paths[0]["badge"],
        "source": source,
        "still": args.still,
    }
    print(json.dumps(result), flush=True)
    assert result["first_preview_from_video_ms"] < args.first_deadline_ms, result
    # If requested, the cap was already in effect during ICE, DTLS and IDRs.
    link.rate_bps = 0
    if args.manual_kbps:
        response = h.rpc(
            "media.profile.set",
            {
                "width": 1920,
                "height": 1080,
                "fps": 30,
                "codec": "h264",
                "bitrate": args.manual_kbps * 1000,
            },
        )
        assert response["bitrate_mode"] == "manual"
    clean, clean_samples = sample(h, v, link, 3, "clean")
    link.rate_bps, link.drop_every = args.kbps * 1000, args.drop_every
    limited, limited_samples = sample(h, v, link, args.duration, "impaired")
    link.rate_bps, link.drop_every = 0, 0
    recovery, recovered_samples = sample(h, v, link, args.recovery, "recovered")
    result.update(
        counts=dict(link.count),
        capture_changes=[
            item
            for item in h.pending
            if item.get("method") in ("capture.changed", "capture.adjustment_failed")
        ],
        clean=clean_samples,
        impaired=limited_samples,
        recovered=recovered_samples,
    )
    print(json.dumps(result), flush=True)
    if args.expect_downscale:
        first_width = clean_samples[-1]["viewer"]["width"]
        assert any(item["viewer"]["width"] < first_width for item in limited_samples), (
            "viewer never decoded a smaller picture under congestion"
        )
    if args.manual_kbps:
        assert clean and set(clean + limited + recovery) == {args.manual_kbps * 1000}
    if args.expect_adaptation:
        assert (
            limited_samples[-1]["viewer"]["frames"]
            > limited_samples[len(limited_samples) // 2]["viewer"]["frames"]
        ), "no picture progress in second half of congestion"
        assert any(
            item["input"]["application_round_trip_ms"] is not None
            for item in limited_samples
        )
        assert clean and limited and min(limited) < max(clean), (clean, limited)
        assert any(
            item["encoder_rate"] and item["encoder_rate"]["bitrate"] == min(limited)
            for item in limited_samples
        )
        assert link.count["lost_overflow"] + link.count["lost_periodic"] > 0
        if args.recovery:
            assert (
                recovered_samples[-1]["viewer"]["frames"]
                > limited_samples[-1]["viewer"]["frames"]
            )
            assert recovery and max(recovery) > min(limited), (limited, recovery)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--nodes",
        required=True,
        type=Path,
        help="directory containing rd-host and rd-viewer",
    )
    parser.add_argument("--control", required=True, type=Path)
    parser.add_argument("--turnserver", default="turnserver", help="coturn binary")
    parser.add_argument(
        "--screen-helper",
        type=Path,
        help="macOS helper; captures only the generated fixture window",
    )
    parser.add_argument(
        "--still",
        action="store_true",
        help="capture a dedicated unchanging color chart instead of the moving test window",
    )
    parser.add_argument(
        "--delay-ms", type=int, default=15, help="one-way transit delay"
    )
    parser.add_argument(
        "--drop-first",
        action="store_true",
        help="discard the entire first video RTP timestamp",
    )
    parser.add_argument(
        "--drop-every",
        type=int,
        default=20,
        help="drop every Nth video datagram in impaired phase, zero disables",
    )
    parser.add_argument(
        "--kbps",
        type=int,
        default=600,
        help="per-direction link capacity in decimal kbps during impaired phase",
    )
    parser.add_argument(
        "--startup-kbps",
        type=int,
        default=0,
        help="pre-ICE cap until first decoded and acknowledged preview, zero means unlimited",
    )
    parser.add_argument("--duration", type=int, default=12)
    parser.add_argument(
        "--recovery",
        type=int,
        default=0,
        help="seconds to observe after restoring a clean link",
    )
    parser.add_argument("--expect-adaptation", action="store_true")
    parser.add_argument(
        "--expect-downscale",
        action="store_true",
        help="require actual decoded pictures at a lower raster during congestion",
    )
    parser.add_argument(
        "--expect-restore",
        action="store_true",
        help="require the original decoded raster at the end of the recovery period",
    )
    parser.add_argument(
        "--manual-kbps",
        type=int,
        default=0,
        help="override the host capture bitrate; assert it stays fixed",
    )
    parser.add_argument(
        "--first-deadline-ms",
        type=int,
        default=3000,
        help="maximum first-preview delay after first video datagram",
    )
    args = parser.parse_args()
    with ExitStack() as stack:
        run(stack, Path(stack.enter_context(tempfile.TemporaryDirectory())), args)
