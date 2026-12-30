#!/usr/bin/env bash
# stt/build_tinyasr.sh
# Builds Telegram's TinyASR native CLI (dkaraush/tinyasr) into ~/.hermes/.local/bin
# (already on PATH inside Docker at /opt/data/.local/bin) and links it into
# ~/.local/bin for bare-metal mode, then prefetches the TinyASR model files.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
LOG_TAG="build_tinyasr"
# shellcheck source=scripts/lib/common.sh
source "$REPO_DIR/scripts/lib/common.sh"

TINYASR_REPO="https://github.com/dkaraush/tinyasr.git"
HERMES_BIN_DIR="$HOME/.hermes/.local/bin"
HOST_BIN_DIR="$HOME/.local/bin"
CLI_DEST="$HERMES_BIN_DIR/tinyasr-cli"
WRAPPER_DEST="$HERMES_BIN_DIR/hermes-tinyasr"

mkdir -p "$HERMES_BIN_DIR" "$HOST_BIN_DIR" "$HOME/.hermes/cache/tinyasr"

# Always refresh the Python stdlib wrapper script and host symlinks.
install -m 0755 "$REPO_DIR/stt/hermes-tinyasr" "$WRAPPER_DEST"
ln -sf "$WRAPPER_DEST" "$HOST_BIN_DIR/hermes-tinyasr"

# Check whether rustc >= 1.85 is available (dkaraush/tinyasr uses Rust edition 2024).
rustc_meets_min() {
  local ver major minor
  ver="$(rustc --version 2>/dev/null | awk '{print $2}')"
  [[ -n "$ver" ]] || return 1
  major="${ver%%.*}"
  minor="${ver#*.}"; minor="${minor%%.*}"
  (( major > 1 || (major == 1 && minor >= 85) ))
}

if [[ -x "$CLI_DEST" ]] && "$CLI_DEST" --version >/dev/null 2>&1; then
  info "TinyASR native CLI already built ($("$CLI_DEST" --version))."
else
  export PATH="$HOME/.cargo/bin:$PATH"
  if ! rustc_meets_min; then
    info "Installing Rust toolchain (rustup minimal profile, required for TinyASR edition 2024)..."
    (
      tmp_rustup="$(mktemp)"
      trap 'rm -f "$tmp_rustup"' EXIT
      curl -fsSL https://sh.rustup.rs -o "$tmp_rustup"
      sh "$tmp_rustup" -y --profile minimal --no-modify-path
    )
    export PATH="$HOME/.cargo/bin:$PATH"
  fi
  require_cmd cargo "Rust cargo is required to build TinyASR."
  require_cmd gcc "gcc (build-essential) is required to link tinyasr-cli."

  info "Building Telegram TinyASR native engine from $TINYASR_REPO..."
  BUILD_TMP="$(mktemp -d)"
  trap 'rm -rf "$BUILD_TMP"' EXIT
  git clone --depth 1 "$TINYASR_REPO" "$BUILD_TMP/tinyasr"
  (
    cd "$BUILD_TMP/tinyasr"
    cargo build --release --features c-api
  )

  info "Linking tinyasr-cli binary..."
  gcc -O2 -std=c11 \
    -I"$BUILD_TMP/tinyasr/include" \
    "$REPO_DIR/stt/tinyasr_cli.c" \
    "$BUILD_TMP/tinyasr/target/release/libtinyasr.a" \
    -lm -lpthread -ldl \
    -o "$CLI_DEST.tmp"
  chmod 0755 "$CLI_DEST.tmp"
  mv "$CLI_DEST.tmp" "$CLI_DEST"
  info "✓ Built $CLI_DEST ($("$CLI_DEST" --version))."
fi

ln -sf "$CLI_DEST" "$HOST_BIN_DIR/tinyasr-cli"

# Prefetch shared TinyASR models (Silero VAD, TinyPar, TinyLID) and the initial language pack.
STT_LANG="${HERMES_STT_LANGUAGE:-}"
if [[ -f "$REPO_DIR/.env" && -z "$STT_LANG" ]]; then
  STT_LANG="$(env_get "$REPO_DIR/.env" HERMES_STT_LANGUAGE)"
fi
info "Prefetching TinyASR models into ~/.hermes/cache/tinyasr (language: ${STT_LANG:-auto})..."
HERMES_HOME="$HOME/.hermes" "$WRAPPER_DEST" --prefetch --language "${STT_LANG:-auto}"
info "✓ TinyASR models cached and ready."
