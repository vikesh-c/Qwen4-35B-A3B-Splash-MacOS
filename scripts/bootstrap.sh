#!/bin/bash
# bootstrap.sh -- zero-to-launch install for the Qwen4-35B-A3B · Splash recipe.
#
#   ./scripts/bootstrap.sh
#
# Idempotent, macOS-native path:
#   0. Checks that python3 and Homebrew are present.
#   1. Verifies macOS 26.4 or later on Apple Silicon, with the measured
#      memory tier or more.
#   2. Installs Splash through Homebrew when it is missing.
#   3. Has Splash install the pinned model and draft when it has not: one
#      online start, which downloads about 37 GB on a first run. What
#      Splash recorded is then checked against the pins and every file against
#      its size and sha256 value.
#   4. Launches the server offline (start.sh).
#
# Safe to re-run at any point: every step checks current state first.
#
# Environment:
#   BOOTSTRAP_INSTALL_TIMEOUT  seconds to wait for the install start on a
#                              first run (default 3600)
#   HF_TOKEN                   optional; without it every Hub request is
#                              anonymous, which is all public repositories need

set -euo pipefail
umask 077   # install logs, PID file and key stay owner-only
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

fail() { echo "ERROR: $*" >&2; exit 1; }

file_sha256() {
    if command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 -r "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

PROFILE_PATH="$(get_profile_path)"
HOST="$(profile_value "$PROFILE_PATH" 'host')"
PORT="$(profile_value "$PROFILE_PATH" 'port')"
TIER_GB="$(profile_value "$PROFILE_PATH" 'memory.ramTierGb')"
FORMULA="$(profile_value "$PROFILE_PATH" 'engine.homebrewFormula')"
TESTED_VERSION="$(profile_value "$PROFILE_PATH" 'engine.testedVersion')"
MODEL_REPO="$(profile_value "$PROFILE_PATH" 'artifacts.modelRepo')"
MODEL_REVISION="$(profile_value "$PROFILE_PATH" 'artifacts.modelRevision')"
DRAFT_REPO="$(profile_value "$PROFILE_PATH" 'artifacts.draftRepo')"
DRAFT_REVISION="$(profile_value "$PROFILE_PATH" 'artifacts.draftRevision')"
NEED_TARGET="$(printf '\ttarget\t%s\t%s' "$MODEL_REPO" "$MODEL_REVISION")"
NEED_DRAFT="$(printf '\tdraft\t%s\t%s' "$DRAFT_REPO" "$DRAFT_REVISION")"
PID_FILE="$(get_pid_file)"
STATE_DIR="$(get_state_dir)"
API_ROOT="http://${HOST}:${PORT}"

echo "Recipe root: $(get_recipe_root)"
echo "Profile:     $PROFILE_PATH"

# --- 0. Prerequisites ----------------------------------------------------------------
if ! python3 -c '' >/dev/null 2>&1; then
    fail "python3 is required. On a stock Mac the Xcode Command Line Tools provide it: xcode-select --install"
fi
command -v brew >/dev/null 2>&1 || fail "Homebrew is required: it installs Splash. See https://brew.sh"

# --- 1. Apple Silicon + macOS + memory tier -----------------------------------
[[ "$(uname -s)" == "Darwin" ]] || fail "macOS is required."
require_platform "$PROFILE_PATH" || exit 1
CHIP="$(get_chip)"
MACOS="$(sw_vers -productVersion)"
MEM_GB="$(get_memory_gb)"
(( MEM_GB >= TIER_GB )) || fail "${MEM_GB} GB of unified memory. The recipe needs the measured ${TIER_GB} GB tier or more."
if (( MEM_GB != TIER_GB )); then
    echo "NOTE: ${MEM_GB} GB machine. Only ${TIER_GB} GB is measured, so the ${TIER_GB} GB settings are used unchanged."
fi
echo "Hardware:    $CHIP, ${MEM_GB} GB unified memory, macOS ${MACOS}"

# --- 2. Splash present? ----------------------------------------------------------
if ! command -v splash >/dev/null 2>&1; then
    echo "Installing Splash with Homebrew (${FORMULA})..."
    brew install "$FORMULA"
fi
SPLASH_VERSION="$(splash --version 2>/dev/null | tr -dc '0-9.' || true)"
echo "Splash:      ${SPLASH_VERSION:-version unknown} (measured with ${TESTED_VERSION})"
require_tested_splash "$TESTED_VERSION"

# --- 3. Model + draft at the pinned revisions ---------------------------------
echo "Model:       $MODEL_REPO @ $MODEL_REVISION"
echo "Draft:       $DRAFT_REPO @ $DRAFT_REVISION"
RECORD="$(installed_record "$PROFILE_PATH")"
MISSING="$(missing_artifacts "$PROFILE_PATH")"
if [[ "$RECORD" != *"$NEED_TARGET"* || "$RECORD" != *"$NEED_DRAFT"* || -n "$MISSING" ]]; then
    # Splash has no install command: one online start makes it download and
    # install the selection. Every later start is offline (start.sh).
    echo "Splash has not installed these revisions, or a pinned file is missing. One online start installs them;"
    echo "a first run downloads about 37 GB (progress: tail -f the log below)."
    if [[ -f "$PID_FILE" ]]; then
        "$(dirname "${BASH_SOURCE[0]}")/stop.sh"
    fi
    LISTENER="$(listener_pid "$PORT")"
    if [[ -n "$LISTENER" ]]; then
        fail "port ${PORT} is held by PID ${LISTENER}, which this recipe did not start. Stop it before bootstrap."
    fi
    API_KEY="$(get_api_key)"
    mkdir -p "$STATE_DIR"
    LOG_FILE="${STATE_DIR}/splash-install-$(date +%Y%m%d-%H%M%S).log"
    splash_serve_args "$PROFILE_PATH"
    ONLINE_ARGS=()
    for arg in "${SPLASH_SERVE_ARGS[@]}"; do
        [[ "$arg" == "--offline" ]] || ONLINE_ARGS+=("$arg")
    done
    unset SPLASH_API_KEY
    prepare_hub_environment
    SPLASH_API_KEY="$API_KEY" nohup splash "${ONLINE_ARGS[@]}" > "$LOG_FILE" 2>&1 &
    INSTALL_PID=$!
    stop_install() {
        if [[ -n "${INSTALL_PID:-}" ]] && kill -0 "$INSTALL_PID" 2>/dev/null; then
            kill -TERM "$INSTALL_PID" 2>/dev/null || true
            sleep 1
            kill -KILL "$INSTALL_PID" 2>/dev/null || true
        fi
    }
    trap 'stop_install' EXIT INT TERM
    echo "PID:         $INSTALL_PID | Log: $LOG_FILE"
    DEADLINE=$(( SECONDS + ${BOOTSTRAP_INSTALL_TIMEOUT:-3600} ))
    READY=0
    while (( SECONDS < DEADLINE )); do
        if ! kill -0 "$INSTALL_PID" 2>/dev/null; then
            break
        fi
        if server_ready "$API_ROOT"; then
            READY=1
            break
        fi
        sleep 5
    done
    if [[ "$READY" -ne 1 ]]; then
        echo "----- last lines of $LOG_FILE -----" >&2
        tail -n 30 "$LOG_FILE" >&2 || true
        fail "Splash's install start did not become ready."
    fi
    LISTENER="$(listener_pid "$PORT")"
    if [[ "$LISTENER" != "$INSTALL_PID" ]]; then
        fail "readiness on port ${PORT} came from PID ${LISTENER:-none}, not the install process ${INSTALL_PID}."
    fi
    echo "Installed. Stopping the install server..."
    echo "$INSTALL_PID" > "$PID_FILE"
    "$(dirname "${BASH_SOURCE[0]}")/stop.sh"
    INSTALL_PID=""
    trap - EXIT INT TERM
    RECORD="$(installed_record "$PROFILE_PATH")"
fi
if [[ "$RECORD" != *"$NEED_TARGET"* ]]; then
    fail "Splash did not record the pinned target revision ${MODEL_REVISION:0:12}."
fi
if [[ "$RECORD" != *"$NEED_DRAFT"* ]]; then
    INSTALLED_DRAFT="$(printf '%s\n' "$RECORD" | awk -F'\t' '$2 == "draft" {print substr($4, 1, 12)}')"
    fail "Splash installed draft ${INSTALLED_DRAFT:-unknown}, not the pinned ${DRAFT_REVISION:0:12}. Upstream may have moved; see the README's troubleshooting notes."
fi

MISSING="$(missing_artifacts "$PROFILE_PATH")"
if [[ -n "$MISSING" ]]; then
    printf '%s\n' "$MISSING" | awk -F'\t' '{print "  missing or wrong size: " $1 "@" substr($2, 1, 12) " " $3 " (expected " $4 " bytes)"}' >&2
    fail "Pinned files are missing from the Hugging Face cache."
fi
echo "Files:       all pinned files present with their recorded sizes"
while IFS=$'\t' read -r repo rev name bytes sha; do
    if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
        fail "missing or invalid sha256 for $name in ${PROFILE_PATH}."
    fi
    ACTUAL="$(file_sha256 "$(snapshot_dir "$repo" "$rev")/$name")"
    if [[ "$ACTUAL" != "$sha" ]]; then
        fail "sha256 mismatch for $name: expected $sha, got $ACTUAL"
    fi
    echo "sha256 OK:   $name"
done < <(artifact_lines "$PROFILE_PATH")

# --- 4. Launch --------------------------------------------------------------------
echo ""
echo "Bootstrap complete. Launching the server..."
exec "$(dirname "${BASH_SOURCE[0]}")/start.sh"
