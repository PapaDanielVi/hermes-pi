#!/usr/bin/env bash
# scripts/02_hermes_init.sh
# Creates ~/.hermes, applies config template, copies skill file, and installs .gitignore.
# Re-running is safe: config.yaml is only regenerated when .env values or templates change.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
LOG_TAG="02_hermes_init"
# shellcheck source=scripts/lib/common.sh
source "$REPO_DIR/scripts/lib/common.sh"

HERMES_HOME="$HOME/.hermes"
sudo mkdir -p "$HERMES_HOME/skills"
sudo mkdir -p "$HERMES_HOME/logs"
sudo mkdir -p "$HERMES_HOME/plugins"
sudo chown -R "$USER:$USER" "$HERMES_HOME"

# Source .env so we can read all config values in one place.
set -a; source "$REPO_DIR/.env"; set +a

# ── Hash-gated config.yaml generation ────────────────────────
# A hash over the config-relevant .env values and both templates gates whether we
# regenerate config.yaml. This means re-running the installer is a no-op unless
# something that actually affects the config has changed.
CONFIG_FILE="$HERMES_HOME/config.yaml"
HASH_FILE="$HERMES_HOME/.config.hash"

_config_inputs() {
  # Emit the values that matter for config.yaml so sha256sum can fingerprint them.
  echo "${TELEGRAM_BOT_TOKEN:-}"
  echo "${TELEGRAM_ALLOWED_USERS:-}"
  echo "${BROWSER_SERVER_PORT:-5555}"
  echo "${HERMES_VOICE_ENABLED:-1}"
  echo "${HERMES_STT_PROVIDER:-tinyasr}"
  echo "${HERMES_STT_MODEL:-base}"
  echo "${HERMES_STT_LANGUAGE:-}"
  echo "${HERMES_TTS_PROVIDER:-edge}"
  echo "${HERMES_TTS_VOICE:-en-US-AriaNeural}"
  echo "${OPENROUTER_MODEL:-poolside/laguna-m.1:free}"
  echo "${HERMES_ANTIGRAVITY_ENABLED:-0}"
  echo "${ANTIGRAVITY_MODEL:-}"
  echo "${HERMES_INSTALL_DEV_TOOLS:-0}"
  echo "${CLAUDE_DELEGATE_PORT:-5556}"
  cat "$REPO_DIR/config/config.yaml.template"
  cat "$REPO_DIR/config/voice.yaml.template"
}

current_hash="$(_config_inputs | sha256sum | awk '{print $1}')"
stored_hash="$(cat "$HASH_FILE" 2>/dev/null || echo "")"

if [[ ! -f "$CONFIG_FILE" || -z "$stored_hash" || "$current_hash" != "$stored_hash" ]]; then
  if [[ -f "$CONFIG_FILE" ]]; then
    info "Config inputs changed — backing up config.yaml to config.yaml.bak and regenerating…"
    cp "$CONFIG_FILE" "$HERMES_HOME/config.yaml.bak"
  else
    info "Writing config.yaml from template…"
  fi

  # The Telegram block is only written when a bot token is present, so a deferred
  # channel does not leave Hermes trying to start a gateway with an empty token.
  if [[ -n "${TELEGRAM_BOT_TOKEN:-}" ]]; then
    {
      echo "telegram:"
      echo "  bot_token: \"${TELEGRAM_BOT_TOKEN}\""
      echo "  allowed_users: \"${TELEGRAM_ALLOWED_USERS:-}\""
      echo
    } > "$CONFIG_FILE"
  else
    : > "$CONFIG_FILE"
    info "No Telegram token set — writing config.yaml without the telegram block."
  fi

  if [[ "${HERMES_ANTIGRAVITY_ENABLED:-0}" == "1" ]]; then
    MODEL_PROVIDER="antigravity-oauth"
    MODEL_DEFAULT="${ANTIGRAVITY_MODEL:-}"
  else
    MODEL_PROVIDER="openrouter"
    MODEL_DEFAULT="${OPENROUTER_MODEL:-poolside/laguna-m.1:free}"
  fi
  MODEL_DEFAULT_ESCAPED="${MODEL_DEFAULT//&/\\&}"

  sed \
    -e "s|{{BROWSER_SERVER_PORT}}|${BROWSER_SERVER_PORT:-5555}|g" \
    -e "s|{{MODEL_PROVIDER}}|${MODEL_PROVIDER}|g" \
    -e "s|{{MODEL_DEFAULT}}|${MODEL_DEFAULT_ESCAPED}|g" \
    "$REPO_DIR/config/config.yaml.template" >> "$CONFIG_FILE"

  # Enable the Antigravity OAuth model-provider plugin when selected.
  if [[ "${HERMES_ANTIGRAVITY_ENABLED:-0}" == "1" ]]; then
    info "Antigravity OAuth enabled, adding antigravity-oauth to plugins.enabled..."
    {
      echo
      echo "plugins:"
      echo "  enabled:"
      echo "    - antigravity-oauth"
    } >> "$CONFIG_FILE"
  fi

  # Append voice/STT/TTS config when voice mode is enabled.
  if [[ "${HERMES_VOICE_ENABLED:-1}" == "1" ]]; then
    info "Voice mode enabled — appending voice/STT/TTS config…"
    STT_CMD_LANGUAGE="${HERMES_STT_LANGUAGE:-auto}"
    sed \
      -e "s|{{STT_PROVIDER}}|${HERMES_STT_PROVIDER:-tinyasr}|g" \
      -e "s|{{STT_MODEL}}|${HERMES_STT_MODEL:-base}|g" \
      -e "s|{{STT_LANGUAGE}}|${HERMES_STT_LANGUAGE:-}|g" \
      -e "s|{{STT_CMD_LANGUAGE}}|${STT_CMD_LANGUAGE}|g" \
      -e "s|{{TTS_PROVIDER}}|${HERMES_TTS_PROVIDER:-edge}|g" \
      -e "s|{{TTS_VOICE}}|${HERMES_TTS_VOICE:-en-US-AriaNeural}|g" \
      "$REPO_DIR/config/voice.yaml.template" >> "$CONFIG_FILE"
  else
    info "Voice mode disabled — skipping voice config."
  fi

  # Append the Claude Code delegate MCP server when dev tools are enabled, so
  # Hermes can call delegate_coding_task via the local hermes-claude-delegate
  # service started by scripts/07_dev_tools.sh. FastMCP serves streamable-http
  # at /mcp, and Hermes posts JSON-RPC initialize directly to this URL.
  if [[ "${HERMES_INSTALL_DEV_TOOLS:-0}" == "1" ]]; then
    info "Dev tools enabled, appending Claude Code delegate MCP server config..."
    {
      echo
      echo "mcp_servers:"
      echo "  claude_code:"
      echo "    url: \"http://127.0.0.1:${CLAUDE_DELEGATE_PORT:-5556}/mcp\""
      echo "    connect_timeout: 30"
      echo "    timeout: 1200"
    } >> "$CONFIG_FILE"
  fi

  echo "$current_hash" > "$HASH_FILE"
  info "✓ config.yaml written and hash saved."
else
  info "config.yaml is up to date — skipping (no .env or template changes detected)."
fi

# ── Install local-browser skill (directory + SKILL.md format) ─
# Hermes discovers skills under ~/.hermes/skills/<name>/SKILL.md with YAML
# frontmatter; flat .md files directly in ~/.hermes/skills/ are ignored.
SKILL_DIR="$HERMES_HOME/skills/local-browser"
SKILL_DEST="$SKILL_DIR/SKILL.md"
SKILL_SRC="$REPO_DIR/config/skill-browser.md"
mkdir -p "$SKILL_DIR"
SKILL_TMP="$(mktemp)"
sed "s|{{BROWSER_SERVER_PORT}}|${BROWSER_SERVER_PORT:-5555}|g" "$SKILL_SRC" > "$SKILL_TMP"
if ! cmp -s "$SKILL_TMP" "$SKILL_DEST" 2>/dev/null; then
  mv "$SKILL_TMP" "$SKILL_DEST"
  info "Local browser skill installed at $SKILL_DEST"
else
  rm -f "$SKILL_TMP"
  info "Local browser skill already up to date — skipping."
fi
# Clean up the legacy flat file that Hermes's skill loader could not discover.
if [[ -f "$HERMES_HOME/skills/browser-search.md" ]]; then
  rm -f "$HERMES_HOME/skills/browser-search.md"
  info "Removed legacy ~/.hermes/skills/browser-search.md (replaced by local-browser/SKILL.md)."
fi

# ── Bare-metal: sync Hermes runtime env vars into ~/.hermes/.env ─
# In Docker mode docker-compose.yml passes these via environment:. On bare metal
# Hermes loads them from ~/.hermes/.env. Only non-empty values from repo .env
# overwrite existing entries (so keys added via `hermes config` stay intact),
# and host-only secrets like GITHUB_TOKEN are never copied here.
if [[ "${HERMES_RUNTIME_MODE:-docker}" == "baremetal" ]]; then
  HERMES_ENV_FILE="$HERMES_HOME/.env"
  umask 077
  touch "$HERMES_ENV_FILE"
  for _var in \
    TELEGRAM_BOT_TOKEN TELEGRAM_ALLOWED_USERS \
    ANTHROPIC_API_KEY OPENROUTER_API_KEY \
    ANTIGRAVITY_COMMAND ANTIGRAVITY_CONTEXT_LENGTH \
    GROQ_API_KEY ELEVENLABS_API_KEY VOICE_TOOLS_OPENAI_KEY; do
    _val="${!_var:-}"
    if [[ -n "$_val" ]]; then
      env_set "$HERMES_ENV_FILE" "$_var" "$_val"
    fi
  done
  env_set "$HERMES_ENV_FILE" ANTIGRAVITY_WORKSPACE_RULES "${ANTIGRAVITY_WORKSPACE_RULES:-1}"
  env_set "$HERMES_ENV_FILE" HF_HOME "$HERMES_HOME/cache/huggingface"
  env_set "$HERMES_ENV_FILE" HERMES_DASHBOARD_HOST "127.0.0.1"
  chmod 600 "$HERMES_ENV_FILE"
  info "Synced Hermes runtime environment to $HERMES_ENV_FILE (permissions 600)."
fi

# ── Install .gitignore for ~/.hermes ─────────────────────────
# Harmless on a plain directory; correct if ~/.hermes is ever git-initialised.
cp "$REPO_DIR/config/hermes-home.gitignore" "$HERMES_HOME/.gitignore"
info "~/.hermes/.gitignore installed."

# ── Secure permissions on Hermes home ────────────────────────
chmod 700 "$HERMES_HOME"
info "~/.hermes permissions set to 700."

info "✓ Hermes home initialised."
