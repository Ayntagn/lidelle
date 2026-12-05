#!/usr/bin/env bash
# Runs Lidelle Dev with live reload (go tool mygo dev) beside the everyday
# Lidelle. MyGo gives it the identifier com.lidelle.go.dev, so its own
# instance lock; LIDELLE_DATA_DIR gives it its own settings and window state.
# Usage: scripts/dev.sh
# LIDELLE_DATA_DIR picks another data folder (default: Lidelle-dev beside Lidelle's).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export LIDELLE_DATA_DIR="${LIDELLE_DATA_DIR:-$HOME/Library/Application Support/Lidelle-dev}"

# MyGo creates its own data folder, but not one set with SetPath.
mkdir -p "$LIDELLE_DATA_DIR"

echo "==> mygo dev (data in $LIDELLE_DATA_DIR)"
cd "$ROOT"
exec go tool mygo dev
