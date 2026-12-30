#!/usr/bin/env bash
# scripts/04_hermes_start.sh
# Starts Hermes in either Docker mode (default) or bare-metal mode, installs
# required voice PM extras and (when enabled) the Antigravity CLI + plugin,
# and verifies health with `hermes doctor`.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
LOG_TAG="04_hermes_start"
# shellcheck source=scripts/lib/common.sh
source "$REPO_DIR/scripts/lib/common.sh"

set -a; source "$REPO_DIR/.env"; set +a

HERMES_RUNTIME_MODE="${HERMES_RUNTIME_MODE:-docker}"
HERMES_INSTALLER_URL="https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh"
ANTIGRAVITY_PLUGIN_REPO="https://github.com/neerazz/hermes-antigravity-oauth"
ANTIGRAVITY_INSTALLER_URL="https://antigravity.google/cli/install.sh"

cd "$REPO_DIR"

# ── Clean stale lock files ─────────────────────────────────────
# Lock files left by a crashed or interrupted previous run block the kanban
# dispatcher on restart. Remove them before Hermes starts.
sudo rm -f "$HOME/.hermes"/*.init.lock 2>/dev/null || true

# Determine voice PM extras needed for the configured STT/TTS providers.
voice_extras=()
if [[ "${HERMES_VOICE_ENABLED:-1}" == "1" ]]; then
    case "${HERMES_STT_PROVIDER:-tinyasr}" in
        local) voice_extras+=(--extra stt-whisper) ;;
    esac
    case "${HERMES_TTS_PROVIDER:-edge}" in
        edge)       voice_extras+=(--extra edge-tts) ;;
        piper)      voice_extras+=(--extra piper) ;;
        elevenlabs) voice_extras+=(--extra tts-premium) ;;
    esac
fi

# Build and prefetch Telegram TinyASR when selected as the STT provider.
# Installs tinyasr-cli + hermes-tinyasr into ~/.hermes/.local/bin (mounted at
# /opt/data/.local/bin on PATH in Docker) and symlinks into ~/.local/bin for
# bare-metal mode.
if [[ "${HERMES_VOICE_ENABLED:-1}" == "1" && "${HERMES_STT_PROVIDER:-tinyasr}" == "tinyasr" ]]; then
    info "Setting up Telegram TinyASR local STT engine..."
    chmod +x "$REPO_DIR/stt/build_tinyasr.sh" "$REPO_DIR/stt/hermes-tinyasr"
    REPO_DIR="$REPO_DIR" bash "$REPO_DIR/stt/build_tinyasr.sh"
fi

resolve_baremetal_hermes() {
    for candidate in \
        "$HOME/.local/bin/hermes" \
        "$(command -v hermes 2>/dev/null || true)" \
        "$HOME/.hermes/hermes-agent/.hermes/bin/hermes"; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# ──────────────────────────────────────────────────────────────
# BARE-METAL MODE
# ──────────────────────────────────────────────────────────────
start_baremetal() {
    export PATH="$HOME/.local/bin:$PATH"
    export HERMES_HOME="$HOME/.hermes"
    export HF_HOME="$HOME/.hermes/cache/huggingface"

    # Never run two Hermes gateways against ~/.hermes at once: stop any Docker
    # container from an earlier Docker-mode install before starting bare metal.
    if command -v docker &>/dev/null && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx 'hermes'; then
        info "Stopping existing 'hermes' Docker container before starting bare-metal mode..."
        docker compose down 2>/dev/null || docker rm -f hermes 2>/dev/null || true
    fi

    local hermes_bin=""
    hermes_bin="$(resolve_baremetal_hermes || true)"
    if [[ -z "$hermes_bin" ]]; then
        info "Installing Hermes Agent natively (channel: stable)..."
        (
            tmp_installer="$(mktemp)"
            trap 'rm -f "$tmp_installer"' EXIT
            curl -fsSL "$HERMES_INSTALLER_URL" -o "$tmp_installer"
            bash "$tmp_installer" --channel stable --non-interactive --no-gateway-service
        )
        hermes_bin="$(resolve_baremetal_hermes || true)"
        if [[ -z "$hermes_bin" ]]; then
            error "Hermes CLI not found after bare-metal install. Check ~/.hermes/logs/install.log."
        fi
    else
        info "Hermes Agent already installed at $hermes_bin ($("$hermes_bin" --version 2>/dev/null | head -n1 || echo 'unknown version'))."
    fi

    # Install voice PM extras (faster-whisper / TTS) into Hermes's managed venv.
    if (( ${#voice_extras[@]} > 0 )); then
        info "Ensuring Hermes voice extras are installed (${voice_extras[*]})..."
        "$hermes_bin" pm install "${voice_extras[@]}"
    fi

    # Optional: Google Antigravity OAuth (agy CLI + antigravity-oauth plugin).
    local antigravity_signed_in=0
    if [[ "${HERMES_ANTIGRAVITY_ENABLED:-0}" == "1" ]]; then
        if [[ ! -x "$HOME/.local/bin/agy" ]] && ! command -v agy &>/dev/null; then
            info "Installing Antigravity CLI (agy) into ~/.local/bin..."
            local tmp_agy
            tmp_agy="$(mktemp)"
            curl -fsSL "$ANTIGRAVITY_INSTALLER_URL" -o "$tmp_agy"
            bash "$tmp_agy" --dir "$HOME/.local/bin"
            rm -f "$tmp_agy"
        else
            info "Antigravity CLI (agy) already installed."
        fi
        local agy_version
        agy_version="$(agy --version 2>/dev/null | head -n1 || true)"
        if [[ -z "$agy_version" ]]; then
            error "Antigravity CLI (agy) failed to run on this host."
        fi
        info "Antigravity CLI ready: $agy_version"

        if [[ ! -f "$HOME/.hermes/plugins/antigravity-oauth/plugin.yaml" ]]; then
            info "Installing antigravity-oauth plugin from Hermes catalog..."
            if ! "$hermes_bin" plugins install antigravity-oauth --enable --yes-deps; then
                warn "Catalog install failed; retrying from $ANTIGRAVITY_PLUGIN_REPO..."
                "$hermes_bin" plugins install "$ANTIGRAVITY_PLUGIN_REPO" --enable --yes-deps --force
            fi
        else
            info "antigravity-oauth plugin already installed; ensuring it is enabled..."
            "$hermes_bin" plugins enable antigravity-oauth
        fi
    fi

    # Install and start the bare-metal gateway systemd unit.
    info "Installing and starting bare-metal hermes.service..."
    sudo sed \
        -e "s|{{HERMES_USER}}|$USER|g" \
        -e "s|{{HERMES_HOME_DIR}}|$HOME|g" \
        -e "s|{{HERMES_BIN}}|$hermes_bin|g" \
        -e "s|{{REPO_DIR}}|$REPO_DIR|g" \
        "$REPO_DIR/config/hermes-baremetal.service" | sudo tee /etc/systemd/system/hermes.service > /dev/null

    if [[ "${HERMES_DASHBOARD:-1}" == "1" ]]; then
        sudo sed \
            -e "s|{{HERMES_USER}}|$USER|g" \
            -e "s|{{HERMES_HOME_DIR}}|$HOME|g" \
            -e "s|{{HERMES_BIN}}|$hermes_bin|g" \
            "$REPO_DIR/config/hermes-dashboard.service" | sudo tee /etc/systemd/system/hermes-dashboard.service > /dev/null
    fi

    sudo systemctl daemon-reload
    sudo systemctl enable hermes.service
    sudo systemctl restart hermes.service

    if [[ "${HERMES_DASHBOARD:-1}" == "1" ]]; then
        sudo systemctl enable hermes-dashboard.service
        sudo systemctl restart hermes-dashboard.service
    elif systemctl list-unit-files hermes-dashboard.service &>/dev/null; then
        sudo systemctl disable --now hermes-dashboard.service 2>/dev/null || true
    fi

    sleep 2
    if systemctl is-active --quiet hermes.service; then
        info "✓ hermes.service (bare metal) is active."
    else
        warn "hermes.service may not have started cleanly. Check: journalctl -u hermes -f"
    fi

    if [[ "${HERMES_ANTIGRAVITY_ENABLED:-0}" == "1" ]]; then
        local auth_status_out
        auth_status_out="$("$hermes_bin" auth status antigravity-oauth 2>&1 || true)"
        if grep -qi "Unknown provider" <<< "$auth_status_out"; then
            error "antigravity-oauth plugin did not register with Hermes: $auth_status_out"
        elif grep -qi "logged in" <<< "$auth_status_out"; then
            antigravity_signed_in=1
            info "Antigravity OAuth session is active."
        else
            note "Antigravity OAuth is not signed in yet. Run the one-time login after install:"
            note "  hermes auth add antigravity-oauth"
        fi
    fi

    info "Checking Hermes health with 'hermes doctor'..."
    local doctor_output=""
    if doctor_output="$("$hermes_bin" doctor 2>&1)"; then
        info "✓ Hermes is healthy and running"
    elif [[ "${HERMES_ANTIGRAVITY_ENABLED:-0}" == "1" && "$antigravity_signed_in" -eq 0 ]]; then
        warn "'hermes doctor' reported issues (auth warnings are expected until you sign in to Antigravity):"
        while IFS= read -r line; do warn "  $line"; done <<< "$doctor_output"
        warn "Sign in with: hermes auth add antigravity-oauth"
        warn "Then re-check with: hermes doctor"
    else
        warn "'hermes doctor' reported issues:"
        while IFS= read -r line; do warn "  $line"; done <<< "$doctor_output"
        warn "Check logs with: journalctl -u hermes -f"
        warn "Re-check anytime with: hermes doctor"
    fi
}

# ──────────────────────────────────────────────────────────────
# DOCKER MODE (default)
# ──────────────────────────────────────────────────────────────
start_docker() {
    # Stop any bare-metal services left over from an earlier baremetal install
    # so two gateways never touch ~/.hermes at the same time.
    if systemctl is-active --quiet hermes-dashboard.service 2>/dev/null; then
        info "Stopping bare-metal hermes-dashboard.service before switching to Docker..."
        sudo systemctl disable --now hermes-dashboard.service 2>/dev/null || true
    fi
    if [[ -f /etc/systemd/system/hermes.service ]] && grep -q 'Bare Metal' /etc/systemd/system/hermes.service 2>/dev/null; then
        info "Stopping bare-metal hermes.service before switching to Docker..."
        sudo systemctl stop hermes.service 2>/dev/null || true
    fi

    info "Pulling Hermes Docker image..."
    docker compose pull

    info "Starting Hermes gateway..."
    docker compose up -d

    # Wait for stage2 UID remap / container bootstrap whenever post-start
    # provisioning needs to exec inside the container.
    wait_for_container() {
        local ready=0
        for _ in {1..15}; do
            if docker compose exec -T hermes hermes --version >/dev/null 2>&1; then
                ready=1
                break
            fi
            sleep 2
        done
        if [[ "$ready" -eq 0 ]]; then
            error "Hermes container did not become ready in time. Check: docker compose logs hermes"
        fi
    }

    local needs_restart=0

    # Optional: Voice mode PM extras (faster-whisper / TTS).
    # nousresearch/hermes-agent:stable does not bake faster-whisper, edge-tts,
    # piper, or elevenlabs into /opt/hermes/.venv; they are opt-in PM extras
    # installed into persistent generations under /opt/data/installs. Installing
    # them here and restarting ensures the gateway imports them on boot instead of
    # failing transcription with "could not be transcribed".
    if (( ${#voice_extras[@]} > 0 )); then
        info "Waiting for Hermes container bootstrap..."
        wait_for_container
        info "Ensuring Hermes voice extras are installed (${voice_extras[*]})..."
        docker compose exec -T hermes hermes pm install "${voice_extras[@]}"
        needs_restart=1
    fi

    # Optional: Google Antigravity OAuth provider (agy + plugin).
    local antigravity_signed_in=0
    if [[ "${HERMES_ANTIGRAVITY_ENABLED:-0}" == "1" ]]; then
        info "Waiting for Hermes container bootstrap..."
        wait_for_container

        # Install Google's official agy binary into /opt/data/.local/bin (mounted
        # from ~/.hermes/.local/bin), which is already on PATH inside the image and
        # survives image updates (`docker compose pull && docker compose up -d`).
        if [[ ! -x "$HOME/.hermes/.local/bin/agy" ]]; then
            info "Installing Antigravity CLI (agy) into ~/.hermes/.local/bin..."
            docker compose exec -T -u hermes -e HOME=/opt/data hermes bash -c "
                set -euo pipefail
                tmp=\"\$(mktemp)\"
                trap 'rm -f \"\$tmp\"' EXIT
                curl -fsSL '${ANTIGRAVITY_INSTALLER_URL}' -o \"\$tmp\"
                bash \"\$tmp\" --dir /opt/data/.local/bin
            "
        else
            info "Antigravity CLI (agy) already installed."
        fi
        local agy_version
        agy_version="$(docker compose exec -T -u hermes -e HOME=/opt/data hermes agy --version 2>/dev/null | head -n1 || true)"
        if [[ -z "$agy_version" ]]; then
            error "Antigravity CLI (agy) failed to run inside the container."
        fi
        info "Antigravity CLI ready: $agy_version"

        # Install and enable the hermes-antigravity-oauth plugin in /opt/data/plugins.
        # Prefer the curated catalog name `antigravity-oauth` so Hermes uses the
        # human-reviewed pin (accepted non-interactively by Plugin Guard) and pass
        # --yes-deps so headless installs do not trip the non-interactive consent gate.
        if [[ ! -f "$HOME/.hermes/plugins/antigravity-oauth/plugin.yaml" ]]; then
            info "Installing antigravity-oauth plugin from Hermes catalog..."
            if ! docker compose exec -T hermes hermes plugins install antigravity-oauth --enable --yes-deps; then
                warn "Catalog install failed; retrying from $ANTIGRAVITY_PLUGIN_REPO..."
                docker compose exec -T hermes hermes plugins install "$ANTIGRAVITY_PLUGIN_REPO" --enable --yes-deps --force
            fi
        else
            info "antigravity-oauth plugin already installed; ensuring it is enabled..."
            docker compose exec -T hermes hermes plugins enable antigravity-oauth
        fi
        needs_restart=1
    fi

    # Restart once if voice extras or provider plugins were installed/updated so
    # the supervised gateway boots on the updated PM generation and plugin set.
    if [[ "$needs_restart" -eq 1 ]]; then
        info "Restarting Hermes gateway to load updated extras and plugins..."
        docker compose restart hermes
        wait_for_container
    fi

    if [[ "${HERMES_ANTIGRAVITY_ENABLED:-0}" == "1" ]]; then
        local auth_status_out
        auth_status_out="$(docker compose exec -T hermes hermes auth status antigravity-oauth 2>&1 || true)"
        if grep -qi "Unknown provider" <<< "$auth_status_out"; then
            error "antigravity-oauth plugin did not register with Hermes: $auth_status_out"
        elif grep -qi "logged in" <<< "$auth_status_out"; then
            antigravity_signed_in=1
            info "Antigravity OAuth session is active."
        else
            note "Antigravity OAuth is not signed in yet. Run the one-time login after install:"
            note "  docker exec -it hermes hermes auth add antigravity-oauth"
        fi
    fi

    # Check health via `hermes doctor`.
    info "Checking Hermes health with 'hermes doctor'..."
    local doctor_output=""
    local doctor_ok=0
    if [[ "${HERMES_ANTIGRAVITY_ENABLED:-0}" == "1" && "$antigravity_signed_in" -eq 0 ]]; then
        if doctor_output="$(docker compose exec -T hermes hermes doctor 2>&1)"; then
            info "✓ Hermes is healthy and running"
            doctor_ok=1
        else
            warn "'hermes doctor' reported issues (auth warnings are expected until you sign in to Antigravity):"
            while IFS= read -r line; do warn "  $line"; done <<< "$doctor_output"
            warn "Sign in with: docker exec -it hermes hermes auth add antigravity-oauth"
            warn "Then re-check with: docker exec -it hermes hermes doctor"
        fi
    else
        for _ in {1..15}; do
            if doctor_output="$(docker compose exec -T hermes hermes doctor 2>&1)"; then
                info "✓ Hermes is healthy and running"
                doctor_ok=1
                break
            fi
            sleep 2
        done

        if [[ "$doctor_ok" -eq 0 ]]; then
            warn "'hermes doctor' reported issues:"
            while IFS= read -r line; do warn "  $line"; done <<< "$doctor_output"
            warn "Check logs with: docker compose logs hermes"
            warn "Re-check anytime with: docker exec -it hermes hermes doctor"
        fi
    fi
}

case "$HERMES_RUNTIME_MODE" in
    baremetal) start_baremetal ;;
    docker)    start_docker ;;
    *)         error "Unsupported HERMES_RUNTIME_MODE: '$HERMES_RUNTIME_MODE' (expected 'docker' or 'baremetal')." ;;
esac

info "✓ Hermes started ($HERMES_RUNTIME_MODE mode)."
