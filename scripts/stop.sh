#!/bin/bash
# stop.sh -- stop the server this recipe started.
#
#   ./scripts/stop.sh [drain-seconds]
#
# Waits for in-flight requests to finish (default 120 s), then sends SIGTERM
# to the process recorded in the PID file and waits up to 30 s for it to exit.
# SIGKILL only if it ignores SIGTERM. Never kills by name, never touches a
# server this recipe did not start, and never deletes model or cache data.

set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

DRAIN_SECONDS="${1:-120}"
if [[ ! "$DRAIN_SECONDS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: drain-seconds must be a non-negative integer." >&2
    exit 1
fi
PROFILE_PATH="$(get_profile_path)"
HOST="$(profile_value "$PROFILE_PATH" 'host')"
PORT="$(profile_value "$PROFILE_PATH" 'port')"
API_ROOT="http://${HOST}:${PORT}"
PID_FILE="$(get_pid_file)"

if [[ ! -f "$PID_FILE" ]]; then
    echo "No server is recorded as started by this recipe."
    LISTENER="$(listener_pid "$PORT")"
    if [[ -n "$LISTENER" ]]; then
        echo "NOTE: port ${PORT} is held by PID ${LISTENER}, which this recipe did not start; it is left alone."
    fi
    exit 0
fi

PID="$(cat "$PID_FILE" 2>/dev/null || true)"
if [[ ! "$PID" =~ ^[1-9][0-9]*$ ]]; then
    echo "Ignoring invalid PID file: $PID_FILE" >&2
    rm -f "$PID_FILE"
    exit 0
fi
COMMAND_LINE="$(ps -ww -o command= -p "$PID" 2>/dev/null || true)"
if [[ -z "$COMMAND_LINE" ]]; then
    echo "Recorded server (PID $PID) is not running."
    rm -f "$PID_FILE"
    exit 0
fi
# Only Splash's server for this recipe's own host and port is stopped; exact
# arguments are matched so a reused PID belonging to another server is left alone.
if ! python3 - "$COMMAND_LINE" "$HOST" "$PORT" <<'PY'
import shlex, sys
try:
    args = shlex.split(sys.argv[1])
except ValueError:
    sys.exit(1)
def has_opt(name, value):
    flag = "--" + name
    return any(a == flag + "=" + value for a in args) or any(
        args[i] == flag and i + 1 < len(args) and args[i + 1] == value
        for i in range(len(args))
    )
has_server = any(
    args[i] == "-m" and i + 1 < len(args) and args[i + 1] == "server.server"
    for i in range(len(args))
)
sys.exit(0 if has_server and has_opt("host", sys.argv[2]) and has_opt("port", sys.argv[3]) else 1)
PY
then
    echo "PID $PID is not this recipe's Splash server (${COMMAND_LINE:0:60}); it is left alone and the PID file is dropped."
    rm -f "$PID_FILE"
    exit 0
fi

# --- Drain: let in-flight requests finish --------------------------------------
API_KEY="${SPLASH_API_KEY:-}"
if [[ -z "$API_KEY" ]]; then
    KEY_FILE="$(get_key_file)"
    [[ -s "$KEY_FILE" ]] && API_KEY="$(cat "$KEY_FILE")"
fi
if [[ -n "$API_KEY" ]]; then
    WAITED=0
    while (( WAITED < DRAIN_SECONDS )) && [[ "$(server_load "$API_ROOT" "$API_KEY")" == busy ]]; do
        sleep 1
        WAITED=$((WAITED + 1))
    done
    if (( WAITED > 0 )); then
        echo "Waited ${WAITED} s for in-flight requests to finish."
    fi
fi

# --- Stop ------------------------------------------------------------------------
echo "Stopping Splash server (PID $PID)..."
kill -TERM "$PID" 2>/dev/null || true
for ((i = 0; i < 30; i++)); do
    if ! kill -0 "$PID" 2>/dev/null; then
        break
    fi
    sleep 1
done
if kill -0 "$PID" 2>/dev/null; then
    echo "Still alive after 30 s; sending SIGKILL."
    kill -KILL "$PID" 2>/dev/null || true
    sleep 1
fi
rm -f "$PID_FILE"
echo "Stopped."
exit 0
