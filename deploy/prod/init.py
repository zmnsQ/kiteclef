"""Write a private Compose env file exactly once, without printing its secrets."""
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets

os.umask(0o077)
state = Path(".local")
state.mkdir(mode=0o700, exist_ok=True)
target = state / "stack.env"
if target.exists():
    raise SystemExit(0)
env = os.environ
domain, email = env.get("DOMAIN", ""), env.get("ACME_EMAIL", "")
name = r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
if len(domain) > 253 or not re.fullmatch(rf"{name}(?:\.{name})+", domain):
    raise SystemExit("Set DOMAIN to the public DNS name pointing at this VPS")
if not re.fullmatch(r"[a-zA-Z0-9._+%-]+@[a-zA-Z0-9.-]+", email):
    raise SystemExit("Set ACME_EMAIL to your ACME contact")
try:
    public = str(ipaddress.IPv4Address(env.get("PUBLIC_IP", "")))
    bind = str(ipaddress.IPv4Address(env.get("TURN_BIND_IP", public)))
except ValueError:
    raise SystemExit("PUBLIC_IP and TURN_BIND_IP must be IPv4 addresses")
region, mode = env.get("REGION", "default"), env.get("REGISTRATION_MODE", "invite")
if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,31}", region) or mode not in ("open", "invite", "closed"):
    raise SystemExit("Invalid REGION or REGISTRATION_MODE")
turn = secrets.token_hex(32)
nodes = [{"id": "primary", "region": region, "probe_addr": "relay-host:3478", "secret": turn,
          "urls": [f"turn:{domain}:3478?transport=udp", f"turn:{domain}:3478?transport=tcp"]}]
values = {"DOMAIN": domain, "ACME_EMAIL": email, "PUBLIC_IP": public, "TURN_BIND_IP": bind,
          "REGISTRATION_MODE": mode, "PG_PASSWORD": secrets.token_hex(32),
          "CONTROL_KEY": secrets.token_urlsafe(32), "ADMIN_TOKEN": secrets.token_urlsafe(32),
          "TURN_SECRET": turn, "STUN_URLS": f"stun:{domain}:3478", "RELAY_MONTHLY_QUOTA": "1000",
          "RELAY_NODES_JSON": json.dumps(nodes, separators=(",", ":"))}
tmp = state / ("bootstrap-" + secrets.token_hex(8))
try:
    with tmp.open("x", encoding="ascii") as f:
        for key, value in values.items():
            print(f"{key}='{value}'", file=f)
        f.flush()
        os.fsync(f.fileno())
    try:
        os.link(tmp, target)
    except FileExistsError:
        pass  # Another bootstrap published the complete credentials first.
finally:
    tmp.unlink(missing_ok=True)
