#!/bin/bash
# Scripta local test loop: build → overwrite /Applications → Scripta Dev sign → verify → launch
#
# Prefer Terminal.app (not Cursor) so codesign can use Keychain.
#
# Usage (from repo root):
#   bash scripts/dev-test-install.sh
#   bash scripts/dev-test-install.sh --no-launch
#   bash scripts/dev-test-install.sh --finish             # resume: no rebuild, reinstall+sign
#   bash scripts/dev-test-install.sh --skip-build         # same as --finish
#   bash scripts/dev-test-install.sh --reset-permissions
#   bash scripts/dev-test-install.sh --debug
#
set -euo pipefail

APP="Scripta"
CERT_NAME="Scripta Dev"
APP_PATH="/Applications/$APP.app"
STAGING_APP=""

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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
STAGING_APP="$PROJECT_DIR/build/local-install/$APP.app"
cd "$PROJECT_DIR"

FORWARD_ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            sed -n '2,14p' "$0" | sed 's/^# //'
            exit 0
            ;;
        *)
            FORWARD_ARGS+=("$1")
            ;;
    esac
    shift
done

echo ""
echo -e "${BOLD}╔══════════════════════════════════════╗${NC}"
echo -e "${BOLD}║   Scripta Dev Test Install           ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════╝${NC}"
echo ""

# Stop hung / previous codesign leftovers from interrupted installs.
if pgrep -f "codesign --force --sign ${CERT_NAME}" >/dev/null 2>&1; then
    warn "Stopping hung codesign process(es)..."
    pkill -f "codesign --force --sign ${CERT_NAME}" 2>/dev/null || true
    sleep 1
fi

clean_cstemp() {
    local root="$1"
    [ -d "$root" ] || return 0
    find "$root" -name '*.cstemp' -delete 2>/dev/null || true
}

if [ -d "$APP_PATH" ]; then
    info "Cleaning leftover codesign temp files under $APP_PATH ..."
    clean_cstemp "$APP_PATH"
fi
if [ -d "$STAGING_APP" ]; then
    clean_cstemp "$STAGING_APP"
fi

info "Running install-local (overwrite /Applications + sign once with '$CERT_NAME')..."
# Always install to /Applications for Screen Recording reliability.
SCRIPTA_INSTALL_DIR="/Applications" \
    bash "$SCRIPT_DIR/install-local.sh" "${FORWARD_ARGS[@]+"${FORWARD_ARGS[@]}"}"

[ -d "$APP_PATH" ] || fail "Install finished but $APP_PATH is missing"
clean_cstemp "$APP_PATH"

# Require a real Scripta Dev signature — adhoc/linker-signed will break TCC loops.
AUTHORITY="$(codesign -dv --verbose=2 "$APP_PATH" 2>&1 | awk -F= '/^Authority=/{print $2; exit}')"
SIGNED_TIME="$(codesign -dv --verbose=2 "$APP_PATH" 2>&1 | awk -F= '/^Signed Time=/{print $2; exit}')"

info "Signature check: Authority=${AUTHORITY:-?} Signed Time=${SIGNED_TIME:-?}"

if [ "${AUTHORITY:-}" != "$CERT_NAME" ]; then
    echo ""
    fail "Expected Authority=$CERT_NAME but got '${AUTHORITY:-adhoc/unknown}'.
codesign likely could not access the private key (no Keychain prompt in some terminals).

Fix in Terminal.app:
  1) security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k \"YOUR_LOGIN_PASSWORD\" \\
       ~/Library/Keychains/login.keychain-db
  2) find \"$APP_PATH\" -name '*.cstemp' -delete
  3) bash scripts/dev-test-install.sh --finish"
fi

ok "Verified: $APP_PATH signed by $CERT_NAME"
echo ""
echo "Test checklist:"
echo "  • Live captions (short window / stable vs partial line)"
echo "  • Stop → Generating final transcript…"
echo "  • Summarize only after Final"
echo ""
echo "Interrupted mid-sign next time? Resume with:"
echo "  bash scripts/dev-test-install.sh --finish"
echo ""
