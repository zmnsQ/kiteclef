#!/bin/sh
set -eu
exec go run "$(dirname "$0")/local_ca.go" "$1"
