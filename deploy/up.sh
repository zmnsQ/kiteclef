#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")"
mkdir -p .local
if [ ! -f .local/stack.env ]; then
  : "${TURN_PUBLIC_IP:?Set TURN_PUBLIC_IP to the relay public IPv4 address (127.0.0.1 for local setup only)}"
  : "${TURN_HOST:=$TURN_PUBLIC_IP}" "${SEED_EMAIL:=admin@localhost.test}"
  case "$TURN_PUBLIC_IP" in *[!0-9.]*|'') echo "Expected IPv4 address" >&2; exit 1;; esac
  if ! printf '%s\n' "$TURN_PUBLIC_IP" | awk -F. 'NF!=4 {exit 1} {for(i=1;i<=4;i++)if($i !~ /^[0-9]+$/ || length($i)>3 || $i+0>255)exit 1}'; then echo "Invalid relay IPv4 address" >&2; exit 1; fi
  case "$TURN_HOST" in *[!a-zA-Z0-9.-]*|'') echo "Expected DNS name or IPv4" >&2; exit 1;; esac
  case "$SEED_EMAIL" in *[!a-zA-Z0-9_@.+-]*|'') echo "Invalid seed email" >&2; exit 1;; esac
  {
    echo "TURN_PUBLIC_IP=$TURN_PUBLIC_IP"
    if [ "$TURN_PUBLIC_IP" = "127.0.0.1" ]; then echo "PUBLISH_IP=127.0.0.1"; else echo "PUBLISH_IP=0.0.0.0"; fi
    echo "TURN_HOST=$TURN_HOST"
    echo "SEED_EMAIL=$SEED_EMAIL"
    echo "STACK_UID=$(id -u)"
    echo "STACK_GID=$(id -g)"
    echo "SEED_PASSWORD=$(openssl rand -hex 24)"
    echo "PG_PASSWORD=$(openssl rand -hex 24)"
    echo "TURN_SECRET=$(openssl rand -hex 32)"
    echo "CONTROL_KEY=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')"
  } > .local/stack.env.new
  mv .local/stack.env.new .local/stack.env
fi
set -a
. ./.local/stack.env
set +a
if [ ! -e .local/cert.pem ] && [ ! -e .local/key.pem ]; then
  san="DNS:$TURN_HOST,IP:$TURN_PUBLIC_IP,DNS:localhost"
  openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 30 -subj "/CN=$TURN_HOST" -addext "subjectAltName=$san" -keyout .local/key.pem -out .local/cert.pem 2>/dev/null
fi
test -s .local/cert.pem && test -s .local/key.pem
sed -e "s|@PUBLIC_IP@|$TURN_PUBLIC_IP|g" -e "s|@TURN_HOST@|$TURN_HOST|g" -e "s|@TURN_SECRET@|$TURN_SECRET|g" coturn/turnserver.conf.tmpl > .local/turnserver.conf
TLS_REV=$(openssl dgst -sha256 .local/cert.pem | awk '{print $NF}')
TURN_REV=$(openssl dgst -sha256 .local/turnserver.conf | awk '{print $NF}')
export TLS_REV TURN_REV
TURN_TLS_PORT=${TURN_TLS_PORT:-5349}
case "$TURN_TLS_PORT" in *[!0-9]*|'') echo "Invalid TURN_TLS_PORT" >&2; exit 1;; esac
if [ "$TURN_TLS_PORT" -lt 1 ] || [ "$TURN_TLS_PORT" -gt 65535 ]; then echo "Invalid TURN_TLS_PORT" >&2; exit 1; fi
export TURN_TLS_PORT
if docker compose version >/dev/null 2>&1; then set -- docker compose; else set -- docker-compose; fi
exec "$@" --env-file .local/stack.env -f docker-compose.yml up -d --build
