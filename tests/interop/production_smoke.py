"""Loopback production smoke test. Requires Go, debug Rust peers, Caddy, PostgreSQL
client/server tools, OpenSSL, Docker Compose (CLI only) and coturn. See --help.
Build the two peers with "cargo build --locked -p rd-host -p rd-viewer", then run
"python3 tests/interop/production_smoke.py --turnserver /path/to/turnserver"
as a non-root user. All network peers use loopback and the test uses its own CA.
"""

import argparse
import base64
import contextlib
import http.cookiejar
import json
import os
import re
import secrets
import shutil
import ssl
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

from m3 import (
    ROOT,
    Node,
    certificates,
    close_process,
    ephemeral_port,
    secure,
    start_session,
)


def checked(argv, **kwargs):
    return subprocess.run(
        argv, check=True, capture_output=True, text=True, **kwargs
    ).stdout.strip()


def until(check, label, timeout=30):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            if result := check():
                return result
        except (ConnectionError, urllib.error.URLError):
            pass
        time.sleep(0.12)
    raise RuntimeError("timed out waiting for " + label)


def spawn(stack, command, work, label, env):
    log = stack.enter_context((work / (label + ".log")).open("w"))
    proc = subprocess.Popen(
        command, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT
    )
    stack.callback(close_process, proc)
    return proc


class Control:
    def __init__(self, port, work):
        self.base = f"https://127.0.0.1:{port}"
        tls = ssl.create_default_context(cafile=str(work / "ca.pem"))
        self.cookies = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({}),
            urllib.request.HTTPSHandler(context=tls),
            urllib.request.HTTPCookieProcessor(self.cookies),
        )

    def request(self, path, *, body=None, auth=None, form=False, status=200):
        headers = {}
        if auth:
            headers["Authorization"] = auth
        if body is not None:
            headers["Content-Type"] = (
                "application/x-www-form-urlencoded" if form else "application/json"
            )
            body = (urllib.parse.urlencode(body) if form else json.dumps(body)).encode()
        req = urllib.request.Request(self.base + path, data=body, headers=headers)
        try:
            response = self.opener.open(req, timeout=4)
        except urllib.error.HTTPError as e:
            response = e
            if e.code in (502, 503):
                raise ConnectionError("upstream not ready") from e
        with response:
            assert (
                response.headers.get("Strict-Transport-Security") == "max-age=31536000"
            )
            if response.status != status:
                raise AssertionError(
                    f"{path} returned {response.status}, expected {status}"
                )
            raw = response.read().decode()
            return (
                json.loads(raw)
                if "json" in response.headers.get("Content-Type", "")
                else raw
            )


def compose(work, env):
    d = work / "compose"
    d.mkdir()
    prod = ROOT / "deploy/prod"
    checked(
        ["python3", prod / "init.py"],
        cwd=d,
        env=dict(
            env,
            DOMAIN="desk.example.test",
            ACME_EMAIL="ops@example.test",
            PUBLIC_IP="203.0.113.10",
        ),
    )
    private = d / ".local/stack.env"
    assert private.stat().st_mode & 0o777 == 0o600
    cli = ["docker", "compose"]
    if subprocess.run(cli + ["version"], capture_output=True, check=False).returncode:
        cli = ["docker-compose"]
    checked(
        cli
        + [
            "--env-file",
            private,
            "-f",
            prod / "docker-compose.prod.yml",
            "config",
            "--quiet",
        ]
    )
    print("production compose config OK; generated credentials mode 0600", flush=True)


def postgres(stack, work, env):
    data = work / "pgdata"
    pgport = ephemeral_port()
    db = f"postgresql://rd@/postgres?host={urllib.parse.quote(str(work), safe='')}&port={pgport}&sslmode=disable"
    checked(
        [
            "initdb",
            "-D",
            data,
            "-U",
            "rd",
            "--auth-local=trust",
            "--auth-host=reject",
            "--no-locale",
            "-E",
            "UTF8",
        ],
        env=env,
    )
    checked(
        [
            "pg_ctl",
            "-D",
            data,
            "-l",
            work / "postgres.log",
            "-o",
            f"-h '' -k '{work}' -p {pgport}",
            "-w",
            "start",
        ],
        env=env,
    )
    stack.callback(checked, ["pg_ctl", "-D", data, "-m", "fast", "-w", "stop"], env=env)
    return db


def relay(stack, turnserver, work, name, env):
    port = ephemeral_port(udp=True)
    password = secrets.token_hex(32)
    conf = work / (name + ".conf")
    # Start with the shipped quotas, fingerprint and peer restrictions. The test
    # binds a private loopback listener and enables only its own loopback peer.
    template = (ROOT / "deploy/prod/turnserver.conf").read_text()
    config = template.replace("listening-ip=0.0.0.0", "listening-ip=127.0.0.1")
    config = config.replace("listening-port=3478", f"listening-port={port}")
    config = config.replace("/tmp/turnserver.pid", str(work / (name + ".pid")))
    conf.write_text(
        config
        + f"""
realm={name}.test
relay-ip=127.0.0.1
static-auth-secret={password}
no-tcp
allow-loopback-peers
allowed-peer-ip=127.0.0.1
denied-peer-ip=0.0.0.0-255.255.255.255
denied-peer-ip=::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff
"""
    )
    proc = spawn(stack, [turnserver, "-c", conf], work, name, env)
    record = {
        "id": name,
        "region": name,
        "probe_addr": f"127.0.0.1:{port}",
        "urls": [f"turn:127.0.0.1:{port}?transport=udp"],
        "secret": password,
    }
    return record, proc


def admin_registration(control, admin_auth):
    control.request("/admin", status=401)
    page = control.request("/admin", auth=admin_auth)
    for title in (
        "近期安全记录",
        "账号中转配额",
        "注册邀请",
        "中转节点",
        "ap-east",
        "eu-west",
    ):
        assert title in page, title
    assert any(c.secure for c in control.cookies if c.name == "rd_admin_csrf")
    csrf = re.search(r'name="csrf" value="([^"]+)"', page)[1]
    control.request(
        "/admin/invites",
        auth=admin_auth,
        form=True,
        body={"csrf": "invalid"},
        status=403,
    )
    invitation = control.request(
        "/admin/invites", auth=admin_auth, form=True, body={"csrf": csrf}
    )
    code = re.search(r"<code>([^<]+)</code>", invitation)[1]
    login = {"email": "smoke@example.test", "password": secrets.token_urlsafe(24)}
    registered = control.request(
        "/v1/auth/register", body={**login, "invite_code": code}, status=201
    )
    control.request(
        "/v1/auth/register",
        body={**login, "email": "other@example.test", "invite_code": code},
        status=403,
    )
    owner = registered["account_id"]
    control.request(
        "/admin/quota",
        auth=admin_auth,
        form=True,
        body={"csrf": csrf, "account_id": owner, "limit": 12},
    )
    bearer = "Bearer " + control.request("/v1/auth/login", body=login)["access_token"]
    assert control.request("/v1/metrics/summary", auth=bearer)["relay_quota"] == 12
    print(
        "admin TLS, role authentication, CSRF, invitation consumption and quota verified",
        flush=True,
    )
    return login, bearer


def run_session(env, peers, work, creds, control, bearer, ordinal):
    with contextlib.ExitStack() as session:
        e = dict(
            env,
            RD_LOOPBACK_ICE="1",
            RD_FORCE_TURN="1",
            RD_RELAY_REGION="eu-west",
            RD_CA_DER=str(work / "ca.der"),
        )
        h, v = [
            Node(
                session,
                role,
                dict(
                    e,
                    RD_IDENTITY_DIR=str(work / role),
                    RD_INBOX=str(work / (role + "-inbox")),
                ),
                node_dir=peers,
            )
            for role in ("host", "viewer")
        ]
        login = dict(creds, server=control.base + "/v1")
        hi = h.rpc("login", dict(login, name="probe-host"))
        vi = v.rpc("login", dict(login, name="probe-viewer"))
        sid = start_session(
            h, v, hi, vi, scopes=["view", "clipboard.read", "clipboard.write"]
        )
        paths = secure(h, v, sid)
        assert all(
            p["badge"] == "RELAY" and p["local_type"] == p["remote_type"] == "relay"
            for p in paths
        ), paths
        jpeg = base64.b64decode(v.event("media.preview")["data"], validate=True)
        assert jpeg.startswith(b"\xff\xd8") and jpeg.endswith(b"\xff\xd9")
        fixture = secrets.token_hex(16)
        v.rpc("clipboard.set", {"text": fixture})
        h.event("clipboard.changed", lambda p: p["text"] == fixture)
        until(
            lambda: (
                control.request("/v1/metrics/summary", auth=bearer)["relay_sessions"]
                == ordinal
            ),
            "reported relay path",
        )
        summary = control.request("/v1/metrics/summary", auth=bearer)
        assert summary["relay_tickets"] == ordinal * 2
        print(
            f"session {ordinal}: DTLS verified; relay/relay; {len(jpeg)} JPEG bytes; private DataChannel echo OK; tickets={summary['relay_tickets']}",
            flush=True,
        )
        v.rpc("disconnect")
        h.event("session.closed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--turnserver",
        default=os.environ.get("RD_TURNSERVER") or shutil.which("turnserver"),
        required=not (os.environ.get("RD_TURNSERVER") or shutil.which("turnserver")),
    )
    parser.add_argument("--peers", type=Path, default=ROOT / "target/debug")
    args = parser.parse_args()
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(
            (
                "RD_",
                "PG",
                "TURN_",
                "RELAY_",
                "SEED_",
                "CONTROL_",
                "TLS_",
                "ADMIN_",
                "REGISTRATION_",
                "DATABASE_",
            )
        )
    }
    with (
        tempfile.TemporaryDirectory(prefix="rd15-", dir="/tmp") as tmp,
        contextlib.ExitStack() as stack,
    ):
        work = Path(tmp)
        env.update(
            NO_PROXY="127.0.0.1,localhost",
            no_proxy="127.0.0.1,localhost",
            XDG_CONFIG_HOME=str(work / "config"),
            XDG_DATA_HOME=str(work / "data"),
        )
        compose(work, env)
        db = postgres(stack, work, env)
        cert, key = certificates(work)
        checked(
            ["go", "build", "-o", work / "control", "./cmd/control"],
            cwd=ROOT / "services/control",
        )
        regions = [
            relay(stack, args.turnserver, work, n, env) for n in ("ap-east", "eu-west")
        ]
        backend, frontend = ephemeral_port(), ephemeral_port()
        admin = secrets.token_urlsafe(32)
        secret_env = dict(
            env,
            CONTROL_ADDR=f"127.0.0.1:{backend}",
            ADMIN_TOKEN=admin,
            CONTROL_KEY=secrets.token_urlsafe(32),
            DATABASE_URL=db,
            REGISTRATION_MODE="invite",
            RELAY_NODES_JSON=json.dumps([r for r, p in regions]),
            TRUSTED_PROXY_IP="127.0.0.1",
        )
        for r, p in regions:
            until(
                lambda proc=p, pid=work / (r["id"] + ".pid"): (
                    proc.poll() is None and pid.is_file()
                ),
                "coturn startup",
            )
        service = spawn(stack, [work / "control"], work, "control", secret_env)
        conf = work / "Caddyfile"
        template = (ROOT / "deploy/prod/Caddyfile").read_text()
        settings = template.replace(
            "{\n",
            "{\n admin off\n auto_https disable_redirects\n skip_install_trust\n",
            1,
        )
        settings = settings.replace(
            "{$DOMAIN} {",
            "{$DOMAIN} {\n bind 127.0.0.1\n tls " + str(cert) + " " + str(key),
        )
        conf.write_text(settings.replace("127.0.0.1:8080", f"127.0.0.1:{backend}"))
        caddy_env = dict(
            env, DOMAIN=f"https://127.0.0.1:{frontend}", ACME_EMAIL="ops@example.test"
        )
        spawn(
            stack,
            ["caddy", "run", "--config", conf, "--adapter", "caddyfile"],
            work,
            "caddy",
            caddy_env,
        )
        api = Control(frontend, work)

        def health():
            return {
                r["region"]: r["healthy"]
                for r in api.request("/v1/instance")["relay_regions"]
            }

        until(
            lambda: health() == {"ap-east": True, "eu-west": True},
            "both coturn STUN bindings",
        )
        auth = "Basic " + base64.b64encode(("admin:" + admin).encode()).decode()
        login, bearer = admin_registration(api, auth)
        q = "SELECT split_part(id, ':', 2), value FROM control_records WHERE bucket='node_tickets' ORDER BY 1"

        def count():
            return checked(
                ["psql", "-X", "-A", "-t", "-F", "=", "-d", db, "-c", q], env=env
            ).splitlines()

        run_session(env, args.peers, work, login, api, bearer, 1)
        assert count() == ["eu-west=2"], count()
        close_process(regions[1][1])
        until(
            lambda: health() == {"ap-east": True, "eu-west": False},
            "failed coturn demotion",
        )
        run_session(env, args.peers, work, login, api, bearer, 2)
        assert count() == ["ap-east=2", "eu-west=2"], count()
        print(
            "preferred eu-west received 2 tickets; after real process loss ap-east received 2",
            flush=True,
        )
        close_process(service)
        spawn(stack, [work / "control"], work, "control-restarted", secret_env)
        until(
            lambda: (
                api.request("/v1/metrics/summary", auth=bearer)["relay_tickets"] == 4
            ),
            "durable account usage",
        )
        durable = api.request("/v1/metrics/summary", auth=bearer)
        assert durable["relay_sessions"] == 2 and durable["relay_quota"] == 12
        print(
            "Go restart preserved bearer, quota, and monthly counters in PostgreSQL",
            flush=True,
        )


if __name__ == "__main__":
    main()
