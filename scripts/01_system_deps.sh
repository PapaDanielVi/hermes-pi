#!/usr/bin/env bash
# scripts/01_system_deps.sh
# Installs system dependencies: Python, uv, Chromium, Xvfb, git, jq, curl,
# plus Docker + Docker Compose (in docker mode) or ffmpeg (in baremetal mode).
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
LOG_TAG="01_system_deps"
# shellcheck source=scripts/lib/common.sh
source "$REPO_DIR/scripts/lib/common.sh"

HERMES_RUNTIME_MODE="docker"
if [[ -f "$REPO_DIR/.env" ]]; then
  _mode="$(env_get "$REPO_DIR/.env" HERMES_RUNTIME_MODE)"
  [[ -n "$_mode" ]] && HERMES_RUNTIME_MODE="$_mode"
fi

info "Updating package lists…"
sudo apt update -qq

base_pkgs=(
  git curl wget jq ca-certificates gnupg lsb-release
  build-essential
  python3 python3-pip python3-venv
  xvfb
  chromium-browser
  fonts-liberation fonts-noto-cjk
  sqlite3
)
if [[ "$HERMES_RUNTIME_MODE" == "baremetal" ]]; then
  base_pkgs+=(ffmpeg)
fi

info "Installing base packages…"
sudo apt install -y --no-install-recommends "${base_pkgs[@]}" 2>/dev/null

# ── Install uv system-wide ─────────────────────────────────────
if ! command -v uv &>/dev/null; then
  info "Installing uv system-wide..."
  curl -LsSf https://astral.sh/uv/install.sh | sudo UV_INSTALL_DIR=/usr/local/bin sh
else
  info "uv already installed: $(uv --version)"
fi

# ── Docker (only when HERMES_RUNTIME_MODE=docker) ─────────────
if [[ "$HERMES_RUNTIME_MODE" == "docker" ]]; then
  if ! command -v docker &>/dev/null; then
    info "Installing Docker…"
    curl -fsSL https://get.docker.com | sh
    sudo usermod -aG docker "$USER"
    info "Docker installed. NOTE: you may need to log out and back in for group membership."
  else
    info "Docker already installed: $(docker --version)"
  fi

  if ! docker compose version &>/dev/null 2>&1; then
    info "Installing Docker Compose plugin…"
    ARCH=$(uname -m)
    COMPOSE_VERSION=$(curl -s https://api.github.com/repos/docker/compose/releases/latest \
      | grep '"tag_name"' | cut -d'"' -f4)
    sudo mkdir -p /usr/local/lib/docker/cli-plugins
    sudo curl -SL \
      "https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-linux-${ARCH}" \
      -o /usr/local/lib/docker/cli-plugins/docker-compose
    sudo chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
  else
    info "Docker Compose already installed: $(docker compose version --short)"
  fi
else
  info "Bare-metal runtime mode selected, skipping Docker installation."
fi

# ── Verify Chromium ARM64 ─────────────────────────────────────
CHROMIUM_BIN=$(command -v chromium-browser || command -v chromium || true)
if [[ -z "$CHROMIUM_BIN" ]]; then
  error "chromium-browser not found after install. Check apt sources."
fi
info "Chromium found at: $CHROMIUM_BIN"
"$CHROMIUM_BIN" --version

info "✓ System dependencies ready."
