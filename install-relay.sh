#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Kiteclef standalone relay installer. No private repository or login required.
# The bundled configuration is versioned; installs never overwrite an existing state file.
set -eu
umask 077
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s\n' 'Kiteclef Relay needs Python 3.8+ and Docker Engine with Compose v2.' >&2
    exit 1
fi
python3 - "$@" <<'KITE_RELAY_BOOTSTRAP_2A61_END'
import os
from pathlib import Path
import runpy
import sys
import tempfile

BUNDLE = {
    "relay_install.py": "\"\"\"Configure and start a standalone STUN/TURN relay, without changing firewalls.\"\"\"\nimport argparse\nimport ipaddress\nimport json\nimport os\nfrom pathlib import Path\nimport re\nimport secrets\nimport shutil\nimport stat\nimport subprocess\nimport sys\nimport tempfile\n\nROOT = Path(__file__).resolve().parent\nSTATE = ROOT / \".local\" / \"relay.env\"\nLABEL = r\"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\"\nHOST = re.compile(rf\"{LABEL}(?:\\.{LABEL})+\\Z\")\nDEFAULT_REALM = \"kiteclef-relay.invalid\"\nDEFAULTS = {\n    \"TURN_LISTEN_PORT\": \"3478\",\n    \"TURN_MIN_PORT\": \"49160\",\n    \"TURN_MAX_PORT\": \"49259\",\n    \"TURN_TCP\": \"1\",\n}\n\n\ndef ipv4(value):\n    return str(ipaddress.IPv4Address(value))\n\n\ndef publishable(ip):\n    obj = ipaddress.IPv4Address(ip)\n    # is_global includes class D; a TURN host must be unicast.\n    return obj.is_global and not obj.is_multicast and not obj.is_reserved\n\n\ndef hostname(value):\n    lower = value.lower()\n    if (len(lower) > 253 or not HOST.fullmatch(lower)\n            or re.fullmatch(r\"[0-9.]+\", lower)\n            or lower == \"cfargotunnel.com\" or lower.endswith(\".cfargotunnel.com\")):\n        raise ValueError(\"Use a dedicated DNS-only hostname, not a URL or Tunnel hostname.\")\n    return lower\n\n\ndef port(value):\n    if not re.fullmatch(r\"[0-9]{1,5}\", str(value)):\n        raise ValueError(\"Ports must be numbers from 1024 through 65535.\")\n    n = int(value)\n    if not 1024 <= n <= 65535:\n        raise ValueError(\"Ports must be from 1024 through 65535.\")\n    return n\n\n\ndef detect_public_ipv4():\n    # ip enumerates local interfaces; this makes no network request.\n    try:\n        result = subprocess.run([\"ip\", \"-j\", \"-4\", \"address\", \"show\", \"up\"],\n                                capture_output=True, text=True, timeout=2, check=True)\n        addrs = {ipv4(a[\"local\"]) for iface in json.loads(result.stdout)\n                 for a in iface[\"addr_info\"]\n                 if a[\"family\"] == \"inet\" and publishable(a[\"local\"])}\n    except (OSError, subprocess.SubprocessError, ValueError, KeyError):\n        return None\n    return next(iter(addrs)) if len(addrs) == 1 else None\n\n\ndef read_private_state(path):\n    try:\n        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)\n    except FileNotFoundError:\n        return None\n    with os.fdopen(fd, encoding=\"ascii\") as f:\n        attrs = os.fstat(f.fileno())\n        if not stat.S_ISREG(attrs.st_mode) or attrs.st_uid != os.geteuid() or attrs.st_mode & 0o077:\n            raise ValueError(\"Existing relay.env must be a private regular file owned by the installer user.\")\n        if attrs.st_size > 4096:\n            raise ValueError(\"Unexpected relay.env format; existing settings were not touched.\")\n        pairs = {}\n        for line in f:\n            if not line.strip() or line.lstrip().startswith(\"#\"):\n                continue\n            key, sep, value = line.rstrip(\"\\r\\n\").partition(\"=\")\n            if sep and len(value) >= 2 and value[0] == value[-1] == \"'\":\n                value = value[1:-1]\n            if not sep or key in pairs:\n                raise ValueError(\"Unexpected relay.env format; existing settings were not touched.\")\n            pairs[key] = value\n        secret = pairs.get(\"TURN_SECRET\", \"\")\n        if not re.fullmatch(r\"[A-Fa-f0-9]{32,128}\", secret):\n            raise ValueError(\"Existing relay secret format is invalid; it was not replaced.\")\n        return pairs\n\n\ndef desired(args, old):\n    old = old or {}\n    public = ipv4(args.public_ip or old.get(\"PUBLIC_IP\") or detect_public_ipv4()\n                  or input_ip_error())\n    if not publishable(public):\n        raise ValueError(\"--public-ip must be a globally routable IPv4 address on this node.\")\n    bind = ipv4(args.bind_ip or old.get(\"TURN_BIND_IP\") or public)\n    if ipaddress.IPv4Address(bind).is_multicast or bind in (\"0.0.0.0\", \"255.255.255.255\"):\n        raise ValueError(\"--bind-ip must be this host's actual interface IPv4.\")\n    host = args.host or old.get(\"TURN_PUBLIC_HOST\") or public\n    if host != public:\n        host = hostname(host)\n    realm = hostname(old.get(\"TURN_REALM\") or (host if host != public else DEFAULT_REALM))\n    listen = port(args.port or old.get(\"TURN_LISTEN_PORT\") or DEFAULTS[\"TURN_LISTEN_PORT\"])\n    low, high = (old.get(\"TURN_MIN_PORT\", DEFAULTS[\"TURN_MIN_PORT\"]),\n                 old.get(\"TURN_MAX_PORT\", DEFAULTS[\"TURN_MAX_PORT\"]))\n    if args.relay_ports:\n        low, sep, high = args.relay_ports.partition(\"-\")\n        if not sep:\n            raise ValueError(\"--relay-ports must be START-END.\")\n    low, high = port(low), port(high)\n    if high < low or high - low >= 4096 or low <= listen <= high:\n        raise ValueError(\"Relay range must contain at most 4096 ports and not overlap the listening port.\")\n    tcp = \"0\" if args.udp_only else old.get(\"TURN_TCP\", DEFAULTS[\"TURN_TCP\"])\n    if tcp not in (\"0\", \"1\"):\n        raise ValueError(\"TURN_TCP must be 0 or 1.\")\n    out = {\n        \"PUBLIC_IP\": public, \"TURN_BIND_IP\": bind, \"TURN_PUBLIC_HOST\": host,\n        \"TURN_REALM\": realm, \"TURN_LISTEN_PORT\": str(listen),\n        \"TURN_MIN_PORT\": str(low), \"TURN_MAX_PORT\": str(high), \"TURN_TCP\": tcp,\n    }\n    if old:\n        if (set(old) - (set(out) | {\"TURN_SECRET\"})\n                or any(old.get(k, DEFAULTS.get(k, public)) != v for k, v in out.items())):\n            raise ValueError(\"This installation already has different settings; no service or file was changed.\")\n    return out\n\n\ndef input_ip_error():\n    raise ValueError(\"Couldn't detect a unique public IPv4; pass --public-ip, and --bind-ip for 1:1 NAT.\")\n\n\ndef initialize(path, fields, old):\n    if old is not None:\n        return\n    path.parent.mkdir(mode=0o700, exist_ok=True)\n    with tempfile.NamedTemporaryFile(mode=\"w\", encoding=\"ascii\", dir=path.parent) as f:\n        for key, value in {**fields, \"TURN_SECRET\": secrets.token_hex(32)}.items():\n            f.write(f\"{key}='{value}'\\n\")\n        f.flush()\n        os.fsync(f.fileno())\n        try:\n            os.link(f.name, path)\n        except FileExistsError as exc:\n            raise ValueError(\"Another installer created relay.env; rerun to read it safely.\") from exc\n\n\ndef show(fields, started):\n    h, n = fields[\"TURN_PUBLIC_HOST\"], fields[\"TURN_LISTEN_PORT\"]\n    print(\"Started standalone relay; external STUN/TURN and firewall are not yet verified.\"\n          if started else \"Configuration check only; no files or services changed.\")\n    print(f\"STUN: stun:{h}:{n}\")\n    print(f\"TURN: turn:{h}:{n}?transport=udp\")\n    if fields[\"TURN_TCP\"] == \"1\":\n        print(f\"TURN: turn:{h}:{n}?transport=tcp\")\n    print(f\"Firewall: {n}/UDP, {fields['TURN_MIN_PORT']}-{fields['TURN_MAX_PORT']}/UDP\"\n          + (f\", {n}/TCP\" if fields[\"TURN_TCP\"] == \"1\" else \"\"))\n    print(\"No firewall changes made. Preserve existing services and their ports.\")\n\n\ndef compose(fields, old):\n    if not sys.platform.startswith(\"linux\"):\n        raise ValueError(\"The host-network relay installer must run on Linux.\")\n    docker = shutil.which(\"docker\")\n    if not docker:\n        raise ValueError(\"Docker Engine with Compose v2 is required for the server installer.\")\n    safe_env = {k: v for k, v in os.environ.items()\n                if k not in fields and k != \"TURN_SECRET\" and not k.startswith(\"COMPOSE_\")}\n    cmd = [docker, \"compose\", \"--project-directory\", str(ROOT), \"--env-file\", str(STATE),\n           \"-f\", str(ROOT / \"docker-compose.relay.yml\")]\n    subprocess.run([docker, \"compose\", \"version\", \"--short\"], env=safe_env,\n                   check=True, stdout=subprocess.DEVNULL)\n    if old is None:\n        found = subprocess.run([docker, \"ps\", \"-aq\", \"--filter\", \"label=com.docker.compose.project=kiteclef-relay\"],\n                               env=safe_env, check=True, capture_output=True, text=True)\n        if found.stdout.strip():\n            raise ValueError(\"A Kiteclef relay project already exists on this host. Use its original install directory.\")\n    initialize(STATE, fields, old)\n    subprocess.run(cmd + [\"config\", \"--quiet\"], env=safe_env, check=True)\n    subprocess.run(cmd + [\"up\", \"-d\", \"--wait\"], env=safe_env, check=True)\n\n\ndef main(argv=None):\n    p = argparse.ArgumentParser(description=__doc__)\n    p.add_argument(\"--public-ip\", metavar=\"IPV4\", help=\"The node's public IPv4; auto-detected on a single public interface\")\n    p.add_argument(\"--bind-ip\", metavar=\"IPV4\", help=\"Local interface address, for 1:1 NAT\")\n    p.add_argument(\"--host\", metavar=\"DNS_NAME\", help=\"A dedicated DNS-only hostname, optional\")\n    p.add_argument(\"--port\", type=port, metavar=\"PORT\", help=\"STUN/TURN listening port; defaults to 3478\")\n    p.add_argument(\"--relay-ports\", metavar=\"START-END\", help=\"UDP relay range; defaults to 49160-49259\")\n    p.add_argument(\"--udp-only\", action=\"store_true\", help=\"Do not advertise or listen on TCP\")\n    p.add_argument(\"--check\", action=\"store_true\", help=\"Validate and show planned endpoints without changes\")\n    args = p.parse_args(argv)\n    try:\n        if STATE.parent.is_symlink():\n            raise ValueError(\"The .local directory cannot be a symlink.\")\n        old = read_private_state(STATE)\n        fields = desired(args, old)\n        if not args.check:\n            compose(fields, old)\n        show(fields, not args.check)\n    except (ValueError, OSError, subprocess.SubprocessError) as exc:\n        print(f\"Relay setup stopped: {exc}\", file=sys.stderr)\n        return 1\n    return 0\n\n\nif __name__ == \"__main__\":\n    raise SystemExit(main())\n",
    "start-turn.sh": "#!/bin/sh\nset -eu\numask 077\ncase \"$TURN_SECRET\" in *[!a-fA-F0-9]*|'') exit 1;; esac\ncase \"$DOMAIN\" in *[!a-zA-Z0-9.-]*|'') exit 1;; esac\ncase \"$TURN_BIND_IP:$PUBLIC_IP\" in *[!0-9.:]*|'') exit 1;; esac\nport_override() {\n  case \"$1\" in *[!0-9]*|'') return 1;; esac\n  [ \"${#1}\" -le 5 ] && [ \"$1\" -ge 1024 ] && [ \"$1\" -le 65535 ]\n}\nif [ -n \"${TURN_LISTEN_PORT:-}${TURN_MIN_PORT:-}${TURN_MAX_PORT:-}\" ]; then\n  port_override \"${TURN_LISTEN_PORT:-}\" || exit 1\n  port_override \"${TURN_MIN_PORT:-}\" || exit 1\n  port_override \"${TURN_MAX_PORT:-}\" || exit 1\n  [ \"$TURN_MIN_PORT\" -le \"$TURN_MAX_PORT\" ] || exit 1\n  [ \"$((TURN_MAX_PORT - TURN_MIN_PORT))\" -lt 4096 ] || exit 1\n  [ \"$TURN_LISTEN_PORT\" -lt \"$TURN_MIN_PORT\" ] || [ \"$TURN_LISTEN_PORT\" -gt \"$TURN_MAX_PORT\" ] || exit 1\n  sed '/^listening-port=/d; /^min-port=/d; /^max-port=/d' /opt/rd/turnserver.conf > /tmp/rd-turn.conf\n  printf 'listening-port=%s\\nmin-port=%s\\nmax-port=%s\\n' \"$TURN_LISTEN_PORT\" \"$TURN_MIN_PORT\" \"$TURN_MAX_PORT\" >> /tmp/rd-turn.conf\nelse\n  cat /opt/rd/turnserver.conf > /tmp/rd-turn.conf\nfi\ncase \"${TURN_TCP:-1}\" in\n  1) ;;\n  0) printf 'no-tcp\\n' >> /tmp/rd-turn.conf ;;\n  *) exit 1 ;;\nesac\n{\n  printf 'realm=%s\\nrelay-ip=%s\\nstatic-auth-secret=%s\\n' \"$DOMAIN\" \"$TURN_BIND_IP\" \"$TURN_SECRET\"\n  if [ \"$TURN_BIND_IP\" = \"$PUBLIC_IP\" ]; then\n    printf 'external-ip=%s\\n' \"$PUBLIC_IP\"\n  else\n    printf 'external-ip=%s/%s\\n' \"$PUBLIC_IP\" \"$TURN_BIND_IP\"\n  fi\n} >> /tmp/rd-turn.conf\nunset TURN_SECRET\nexec turnserver -c /tmp/rd-turn.conf\n",
    "docker-compose.relay.yml": "# Standalone, direct public STUN + TURN relay; control service is not part of this stack.\nname: kiteclef-relay\nservices:\n  coturn:\n    image: coturn/coturn:4.7.0\n    restart: unless-stopped\n    network_mode: host\n    read_only: true\n    cap_drop: [ALL]\n    security_opt: [no-new-privileges:true]\n    tmpfs:\n      - /tmp\n      - /var/lib/coturn\n    environment:\n      TURN_SECRET: ${TURN_SECRET:?}\n      PUBLIC_IP: ${PUBLIC_IP:?}\n      TURN_BIND_IP: ${TURN_BIND_IP:?}\n      DOMAIN: ${TURN_REALM:?}\n      TURN_LISTEN_PORT: ${TURN_LISTEN_PORT:-}\n      TURN_MIN_PORT: ${TURN_MIN_PORT:-}\n      TURN_MAX_PORT: ${TURN_MAX_PORT:-}\n      TURN_TCP: ${TURN_TCP:-1}\n    volumes:\n      - ./start-turn.sh:/opt/rd/start-turn.sh:ro\n      - ./turnserver.conf:/opt/rd/turnserver.conf:ro\n    entrypoint: [\"/bin/sh\",\"/opt/rd/start-turn.sh\"]\n",
    "turnserver.conf": "listening-port=3478\nlistening-ip=0.0.0.0\nmin-port=49160\nmax-port=49259\nfingerprint\nuse-auth-secret\nno-tls\nno-dtls\nno-cli\nno-multicast-peers\nno-tcp-relay\nno-rfc5780\nno-software-attribute\nuser-quota=4\ntotal-quota=100\nmax-bps=10000000\nbps-capacity=100000000\nstale-nonce=600\npidfile=/tmp/turnserver.pid\nlog-file=stdout\nsimple-log\ndenied-peer-ip=0.0.0.0-0.255.255.255\ndenied-peer-ip=10.0.0.0-10.255.255.255\ndenied-peer-ip=100.64.0.0-100.127.255.255\ndenied-peer-ip=127.0.0.0-127.255.255.255\ndenied-peer-ip=169.254.0.0-169.254.255.255\ndenied-peer-ip=172.16.0.0-172.31.255.255\ndenied-peer-ip=192.168.0.0-192.168.255.255\ndenied-peer-ip=224.0.0.0-255.255.255.255\ndenied-peer-ip=::1\ndenied-peer-ip=fc00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff\ndenied-peer-ip=fe80::-febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff\n"
}


def verify_bundle(path):
    if path.is_symlink() or not path.is_dir() or path.stat().st_uid != os.geteuid():
        raise RuntimeError("Installer directory is not owned by the current user.")
    for name, content in BUNDLE.items():
        file = path / name
        if file.is_symlink() or not file.is_file() or file.read_bytes() != content.encode("utf-8"):
            raise RuntimeError("Installer already exists but its files differ; nothing overwritten.")


def stage(path):
    for name, content in BUNDLE.items():
        with (path / name).open("xb") as f:
            f.write(content.encode("utf-8"))
            f.flush()
            os.fsync(f.fileno())


def run(path, argv):
    sys.argv = [str(path / "relay_install.py"), *argv]
    runpy.run_path(sys.argv[0], run_name="__main__")


def bootstrap(argv):
    if sys.version_info < (3,8):
        raise RuntimeError("Kiteclef relay needs Python 3.8+.")
    if "--check" in argv or "-h" in argv or "--help" in argv:
        with tempfile.TemporaryDirectory(prefix="kiteclef-relay-check-") as tmp:
            stage(Path(tmp))
            run(Path(tmp), argv)
        return
    if not sys.platform.startswith("linux"):
        raise RuntimeError("The relay host must be Linux.")
    root = Path("/opt/kiteclef-relay") if os.geteuid() == 0 else Path.home() / ".local/share/kiteclef-relay"
    if root.is_symlink():
        raise RuntimeError("Refusing a symlinked relay install directory.")
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if root.stat().st_uid != os.geteuid() or root.stat().st_mode & 0o022:
        raise RuntimeError("Refusing an installer directory writable by other users.")
    path = root / "standalone-v1"
    if not path.exists():
        with tempfile.TemporaryDirectory(prefix=".setup-", dir=root) as tmp:
            staged = Path(tmp) / "bundle"
            staged.mkdir(mode=0o700)
            stage(staged)
            try:
                staged.rename(path)
            except OSError:
                # If another invocation created it, only reuse an identical bundle.
                if not path.exists():
                    raise
    verify_bundle(path)
    run(path, argv)


try:
    bootstrap(sys.argv[1:])
except (OSError, RuntimeError) as exc:
    print(f"Kiteclef relay installer: {exc}", file=sys.stderr)
    raise SystemExit(1)
KITE_RELAY_BOOTSTRAP_2A61_END
