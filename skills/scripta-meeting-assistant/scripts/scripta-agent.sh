#!/usr/bin/env bash
# Thin Agent entry: resolve local scripta CLI and exec with array argv (no eval).
set -euo pipefail

die() {
  echo "scripta-agent: $*" >&2
  exit 3
}

resolve_cli() {
  if [ -n "${SCRIPTA_CLI:-}" ] && [ -x "$SCRIPTA_CLI" ]; then
    printf '%s\n' "$SCRIPTA_CLI"
    return 0
  fi

  local support_cli="${HOME}/Library/Application Support/Scripta/bin/scripta-cli"
  if [ -x "$support_cli" ]; then
    printf '%s\n' "$support_cli"
    return 0
  fi

  local here root candidate
  here="$(cd "$(dirname "$0")" && pwd)"

  # skills/scripta-meeting-assistant/scripts → repo root
  root="$(cd "$here/../../.." && pwd)"
  if [ -x "$root/scripts/scripta" ]; then
    printf '%s\n' "$root/scripts/scripta"
    return 0
  fi

  if [ -n "${SCRIPTA_ROOT:-}" ] && [ -x "$SCRIPTA_ROOT/scripts/scripta" ]; then
    printf '%s\n' "$SCRIPTA_ROOT/scripts/scripta"
    return 0
  fi

  if command -v scripta >/dev/null 2>&1; then
    command -v scripta
    return 0
  fi

  if command -v scripta-cli >/dev/null 2>&1; then
    command -v scripta-cli
    return 0
  fi

  if [ -n "${SCRIPTA_BIN_DIR:-}" ] && [ -x "$SCRIPTA_BIN_DIR/scripta-cli" ]; then
    printf '%s\n' "$SCRIPTA_BIN_DIR/scripta-cli"
    return 0
  fi

  if [ -d "$root" ]; then
    candidate="$(cd "$root" && swift build --show-bin-path 2>/dev/null)/scripta-cli" || true
    if [ -n "${candidate:-}" ] && [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  fi

  return 1
}

CLI="$(resolve_cli)" || die "scripta CLI not found. Ask the user to approve install-skill.sh (CLI + Whisper model), or set SCRIPTA_CLI."

exec "$CLI" "$@"
