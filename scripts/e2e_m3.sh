#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
work=$(mktemp -d "${TMPDIR:-/tmp}/rd-m3.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
(cd services/control && go build -o "$work/control" ./cmd/control)
cargo build --locked -p rd-host -p rd-viewer --features interop-tests
"${RD_PYTHON:-python3}" tests/interop/m3.py "$work" "$@"

