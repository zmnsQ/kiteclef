#!/bin/sh
set -eu
cd "$(dirname "$0")"
case "${1:-}" in ""|--config) ;; *) echo "Usage: up.sh [--config]" >&2; exit 2;; esac
mode=${1:-start}
python3 ./init.py
if docker compose version >/dev/null 2>&1; then set -- docker compose; else set -- docker-compose; fi
set -- "$@" --env-file .local/stack.env -f docker-compose.prod.yml
if [ "$mode" = --config ]; then exec "$@" config --quiet; fi
"$@" up -d --build --wait
echo "Stack started. Operator credentials are in deploy/prod/.local/stack.env (ADMIN_TOKEN)."
