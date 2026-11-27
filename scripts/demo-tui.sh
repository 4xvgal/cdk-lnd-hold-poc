#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

exec "$ROOT/electrum/env/bin/python" "$ROOT/electrum/contrib/bolt11_hold_swap/tui/app.py" "$@"
