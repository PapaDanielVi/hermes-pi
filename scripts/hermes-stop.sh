#!/usr/bin/env bash
# scripts/hermes-stop.sh — Graceful Hermes shutdown with memory sync
# Usage: ./hermes-stop.sh or called by systemd before stopping Hermes
set -euo pipefail

# Find repo directory - support both direct invocation and systemd
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${REPO_DIR:-$(dirname "$SCRIPT_DIR")}"

HERMES_RUNTIME_MODE="docker"
if [[ -f "$REPO_DIR/.env" ]]; then
    _mode="$(sed -n -E 's/^HERMES_RUNTIME_MODE=(.*)$/\1/p' "$REPO_DIR/.env" | tail -n1)"
    [[ -n "$_mode" ]] && HERMES_RUNTIME_MODE="$_mode"
fi

echo "[hermes-stop] Syncing memory before shutdown..."
# Run sync in foreground so it completes before stop, but never let a sync
# failure (e.g. a transient GitHub push error) block Hermes from stopping.
REPO_DIR="$REPO_DIR" bash "$REPO_DIR/memory/sync.sh" \
    || echo "[hermes-stop] Memory sync failed, continuing with shutdown anyway."

if [[ "$HERMES_RUNTIME_MODE" == "baremetal" ]]; then
    echo "[hermes-stop] Stopping Hermes systemd service (bare metal)..."
    sudo systemctl stop hermes.service 2>/dev/null || true
    sudo systemctl stop hermes-dashboard.service 2>/dev/null || true
else
    echo "[hermes-stop] Stopping Hermes container..."
    cd "$REPO_DIR"
    docker compose stop hermes
fi

echo "[hermes-stop] Memory synced and Hermes stopped."
