#!/usr/bin/env sh
set -eu
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
PORT="${OPENBEE_PORT:-18820}"
exec python3 -u "$REPO_ROOT/bee_ingest.py" --serve --port "$PORT" "$@"
