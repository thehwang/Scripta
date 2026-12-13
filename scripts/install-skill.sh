#!/usr/bin/env bash
# Scripta Skill / CLI installer (no GUI App).
#
# Installs:
#   - scripta-cli  → ~/Library/Application Support/Scripta/bin/scripta-cli
#   - ggml-base.bin → ~/Library/Application Support/Scripta/models/
#
# One-line:
#   curl -fsSL https://raw.githubusercontent.com/thehwang/Scripta/main/scripts/install-skill.sh | bash
#
# Options (env):
#   SCRIPTA_VERSION=v3.4.12     pin a release tag
#   SCRIPTA_INSTALL_OLLAMA=1    also install/start Ollama + pull qwen2.5:3b
#   SCRIPTA_CLI_ZIP=/path.zip   use a local scripta-cli-macos.zip instead of downloading
#
# Self-contained: safe to copy into Agensi skill ZIP and run from a temp path.
set -euo pipefail

REPO="thehwang/Scripta"
ASSET="scripta-cli-macos.zip"
SUPPORT_DIR="${HOME}/Library/Application Support/Scripta"
BIN_DIR="${SUPPORT_DIR}/bin"
CLI_PATH="${BIN_DIR}/scripta-cli"
MODEL_DIR="${SUPPORT_DIR}/models"
MODEL_NAME="ggml-base.bin"
MODEL_PATH="${MODEL_DIR}/${MODEL_NAME}"
MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/${MODEL_NAME}"
DEFAULT_MODEL="qwen2.5:3b"
TMPDIR_INSTALL="${TMPDIR:-/tmp}/scripta-skill-install-$$"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${BLUE}[INFO]${NC} $1" >&2; }
ok()    { echo -e "${GREEN}[OK]${NC} $1" >&2; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }
fail()  { echo -e "${RED}[ERROR]${NC} $1" >&2; exit 1; }

cleanup() { rm -rf "$TMPDIR_INSTALL"; }
trap cleanup EXIT

echo ""
echo -e "${BOLD}Scripta Skill CLI installer${NC}"
echo "Installs local CLI + Whisper model (no Scripta.app)."
echo ""

# ── Platform ─────────────────────────────────────────────────────────
if [ "$(uname -s)" != "Darwin" ]; then
  fail "Scripta CLI requires macOS."
fi
MACOS_VER=$(sw_vers -productVersion)
MACOS_MAJOR=$(echo "$MACOS_VER" | cut -d. -f1)
info "Detected macOS $MACOS_VER"
if [ "$MACOS_MAJOR" -lt 14 ]; then
  fail "Requires macOS 14 (Sonoma) or later."
fi
ARCH=$(uname -m)
if [ "$ARCH" != "arm64" ]; then
  warn "Release CLI is built for Apple Silicon (arm64). You are on $ARCH — download may not run."
fi

mkdir -p "$BIN_DIR" "$MODEL_DIR" "$TMPDIR_INSTALL"

# ── Resolve scripta-cli binary ───────────────────────────────────────
install_cli_from_dir() {
  local dir="$1"
  local bin=""
  if [ -x "$dir/scripta-cli" ]; then
    bin="$dir/scripta-cli"
  else
    bin=$(find "$dir" -maxdepth 2 -type f -name 'scripta-cli' 2>/dev/null | head -1 || true)
  fi
  [ -n "$bin" ] && [ -f "$bin" ] || return 1
  cp "$bin" "$CLI_PATH"
  chmod +x "$CLI_PATH"
  xattr -cr "$CLI_PATH" 2>/dev/null || true
  ok "Installed CLI → $CLI_PATH"
  return 0
}

download_cli_zip() {
  local tag="${SCRIPTA_VERSION:-}"
  local url
  if [ -n "$tag" ]; then
    case "$tag" in v*) ;; *) tag="v$tag" ;; esac
    url="https://github.com/${REPO}/releases/download/${tag}/${ASSET}"
  else
    url="https://github.com/${REPO}/releases/latest/download/${ASSET}"
  fi
  info "Downloading ${ASSET} from GitHub (${tag:-latest})..."
  if ! curl -fsSL --retry 3 --retry-delay 2 -o "$TMPDIR_INSTALL/$ASSET" "$url"; then
    return 1
  fi
  unzip -qo "$TMPDIR_INSTALL/$ASSET" -d "$TMPDIR_INSTALL/cli"
  install_cli_from_dir "$TMPDIR_INSTALL/cli"
}

CLI_READY=0
if [ -n "${SCRIPTA_CLI_ZIP:-}" ]; then
  [ -f "$SCRIPTA_CLI_ZIP" ] || fail "SCRIPTA_CLI_ZIP not found: $SCRIPTA_CLI_ZIP"
  info "Using local zip: $SCRIPTA_CLI_ZIP"
  unzip -qo "$SCRIPTA_CLI_ZIP" -d "$TMPDIR_INSTALL/cli"
  install_cli_from_dir "$TMPDIR_INSTALL/cli" || fail "No scripta-cli inside $SCRIPTA_CLI_ZIP"
  CLI_READY=1
elif download_cli_zip; then
  CLI_READY=1
else
  warn "Could not download ${ASSET} (not on this release yet, or network error)."
  # Dev fallback: copy from a local SwiftPM build if present
  if command -v swift >/dev/null 2>&1; then
    ROOT_CANDIDATES=()
    if [ -n "${SCRIPTA_ROOT:-}" ]; then
      ROOT_CANDIDATES+=("$SCRIPTA_ROOT")
    fi
    # When run from a checkout: scripts/install-skill.sh → repo root
    HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
    if [ -n "$HERE" ] && [ -f "$HERE/../Package.swift" ]; then
      ROOT_CANDIDATES+=("$(cd "$HERE/.." && pwd)")
    fi
    for root in "${ROOT_CANDIDATES[@]+"${ROOT_CANDIDATES[@]}"}"; do
      [ -d "$root" ] || continue
      bin_path="$(cd "$root" && swift build -c release --show-bin-path 2>/dev/null)/scripta-cli" || true
      if [ -n "${bin_path:-}" ] && [ -x "$bin_path" ]; then
        info "Falling back to local release build: $bin_path"
        cp "$bin_path" "$CLI_PATH"
        chmod +x "$CLI_PATH"
        xattr -cr "$CLI_PATH" 2>/dev/null || true
        ok "Installed CLI → $CLI_PATH"
        CLI_READY=1
        break
      fi
    done
  fi
fi

if [ "$CLI_READY" != "1" ]; then
  fail "scripta-cli not installed. Publish a release with ${ASSET}, or set SCRIPTA_CLI_ZIP=/path/to/${ASSET}"
fi

# ── Whisper model ────────────────────────────────────────────────────
if [ -f "$MODEL_PATH" ]; then
  ok "Whisper model already present ($MODEL_NAME)"
else
  info "Downloading Whisper model ($MODEL_NAME, ~142 MB)..."
  if curl -fSL --progress-bar -o "$MODEL_PATH" "$MODEL_URL"; then
    ok "Whisper model → $MODEL_PATH"
  else
    rm -f "$MODEL_PATH"
    fail "Whisper model download failed. Retry or: curl -L -o \"$MODEL_PATH\" \"$MODEL_URL\""
  fi
fi

# ── Optional Ollama ──────────────────────────────────────────────────
if [ "${SCRIPTA_INSTALL_OLLAMA:-0}" = "1" ]; then
  info "SCRIPTA_INSTALL_OLLAMA=1 — setting up Ollama for summarize/process"
  if command -v ollama >/dev/null 2>&1; then
    ok "Ollama already installed ($(ollama --version 2>/dev/null || echo unknown))"
  elif command -v brew >/dev/null 2>&1; then
    brew install ollama || warn "brew install ollama failed — install from https://ollama.com/download"
  else
    warn "Homebrew not found. Install Ollama from https://ollama.com/download then: ollama pull $DEFAULT_MODEL"
  fi
  if command -v ollama >/dev/null 2>&1; then
    brew services start ollama 2>/dev/null || true
    if ! ollama list 2>/dev/null | grep -q "$DEFAULT_MODEL"; then
      info "Pulling $DEFAULT_MODEL..."
      ollama pull "$DEFAULT_MODEL" || warn "ollama pull failed — run manually later"
    else
      ok "Model $DEFAULT_MODEL present"
    fi
  fi
else
  info "Skipping Ollama (transcription works without it). For summaries later:"
  echo "  SCRIPTA_INSTALL_OLLAMA=1 bash install-skill.sh" >&2
  echo "  # or: brew install ollama && ollama pull $DEFAULT_MODEL" >&2
fi

# ── Verify ───────────────────────────────────────────────────────────
export PATH="${BIN_DIR}:$PATH"
info "Running doctor..."
if "$CLI_PATH" doctor --format json; then
  ok "Doctor finished. CLI path: $CLI_PATH"
else
  warn "Doctor exited non-zero — inspect JSON above (Whisper/Ollama)."
fi

echo ""
ok "Skill runtime ready."
echo "  export SCRIPTA_CLI=\"$CLI_PATH\"" >&2
echo "  \"$CLI_PATH\" doctor --format json" >&2
echo ""
