#!/bin/bash
# Shared helpers for the Qwen4-35B-A3B-Splash-MacOS recipe (bash).
# macOS/Apple Silicon only. Strict mode; native command failures abort.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RECIPE_ROOT="$(dirname "$SCRIPT_DIR")"
RECIPE_NAME='Qwen4-35B-A3B-Splash-MacOS'

# --- recipe root (override with SPLASH_RECIPE_ROOT) -----------------------------
get_recipe_root() {
    if [[ -n "${SPLASH_RECIPE_ROOT:-}" ]]; then
        echo "${SPLASH_RECIPE_ROOT%/}"
    else
        echo "$RECIPE_ROOT"
    fi
}

# --- profile ----------------------------------------------------------------
get_profile_path() {
    local root
    root="$(get_recipe_root)"
    local local_profile="${root}/config/profile.json"
    if [[ -f "$local_profile" ]]; then
        echo "$local_profile"
    else
        echo "${root}/config/profile.example.json"
    fi
}

profile_value() {
    local profile_path="$1" key="$2"
    python3 - "$profile_path" "$key" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
v = d
for k in sys.argv[2].split('.'):
    if isinstance(v, dict) and k in v:
        v = v[k]
    else:
        sys.exit(1)
print(v)
PY
}

# The launch flags of record, composed from the profile into SPLASH_SERVE_ARGS
# (the first word is the serve subcommand; the API key is never among them).
# Binds loopback by default. A non-loopback bind is refused unless the profile
# (a local, gitignored config/profile.json) sets safety.launchRequiresLoopback
# to false, binds a private address, and names only explicit allowedHosts
# entries; those become --allowed-host flags so Splash accepts the private name
# and the API key still guards every route.
splash_serve_args() {
    local p="$1" host verify_rows requires_loopback allowed_hosts_raw="" h
    host="$(profile_value "$p" 'host')"
    if [[ "$host" != "127.0.0.1" && "$host" != "localhost" ]]; then
        requires_loopback="$(profile_value "$p" 'safety.launchRequiresLoopback' 2>/dev/null || echo True)"
        if [[ "$requires_loopback" == True ]]; then
            echo "ERROR: host is '$host'; this recipe binds loopback only unless a local config/profile.json sets safety.launchRequiresLoopback false and names allowedHosts (see SECURITY.md)." >&2
            return 1
        fi
        if ! python3 - "$host" <<'PY'
import ipaddress, sys
try:
    ip = ipaddress.ip_address(sys.argv[1])
except ValueError:
    sys.exit(1)
networks = [
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
    ipaddress.ip_network("100.64.0.0/10"),
    ipaddress.ip_network("fc00::/7"),
]
sys.exit(0 if any(ip.version == n.version and ip in n for n in networks) else 1)
PY
        then
            echo "ERROR: host '$host' is not loopback or a private address (RFC 1918, shared/CGNAT, or IPv6 ULA); public binds are refused." >&2
            return 1
        fi
        allowed_hosts_raw="$(python3 - "$p" <<'PY'
import json, sys
names = json.load(open(sys.argv[1])).get("allowedHosts", [])
if not isinstance(names, list):
    sys.exit(1)
clean = []
for name in names:
    if (not isinstance(name, str) or not name or name == "*" or name.startswith("*.")
            or any(ch.isspace() for ch in name)):
        sys.exit(1)
    clean.append(name)
if not clean:
    sys.exit(1)
print("\n".join(clean))
PY
)" || {
            echo "ERROR: allowedHosts must name explicit hostnames (no wildcards)." >&2
            return 1
        }
    fi
    local model_ref
    model_ref="$(profile_value "$p" 'artifacts.modelRepo')"
    if [[ -n "$(profile_value "$p" 'artifacts.modelVariant' 2>/dev/null || true)" ]]; then
        model_ref="${model_ref}:$(profile_value "$p" 'artifacts.modelVariant')"
    fi
    SPLASH_SERVE_ARGS=(
        serve
        --model "$model_ref"
        --revision "$(profile_value "$p" 'artifacts.modelRevision')"
        --draft-model "$(profile_value "$p" 'artifacts.draftRepo')"
        --draft-revision "$(profile_value "$p" 'artifacts.draftRevision')"
    )
    if [[ "$(profile_value "$p" 'splash.languageOnly' 2>/dev/null || echo False)" == True ]]; then
        SPLASH_SERVE_ARGS+=(--language-only)
    fi
    if [[ "$(profile_value "$p" 'splash.offline')" == True ]]; then
        SPLASH_SERVE_ARGS+=(--offline)
    fi
    SPLASH_SERVE_ARGS+=(
        --served-model-name "$(profile_value "$p" 'modelId')"
        --host "$host"
        --port "$(profile_value "$p" 'port')"
    )
    if [[ -n "$allowed_hosts_raw" ]]; then
        while IFS= read -r h; do
            [[ -n "$h" ]] && SPLASH_SERVE_ARGS+=(--allowed-host "$h")
        done <<< "$allowed_hosts_raw"
    fi
    if [[ "$(profile_value "$p" 'splash.noWebui')" == True ]]; then
        SPLASH_SERVE_ARGS+=(--no-webui)
    fi
    SPLASH_SERVE_ARGS+=(
        --max-memory "$(profile_value "$p" 'splash.maxMemory')"
        --max-context "$(profile_value "$p" 'context')"
        --max-concurrent-requests "$(profile_value "$p" 'parallel')"
        --kv-format "$(profile_value "$p" 'splash.kvFormat')"
        --activations "$(profile_value "$p" 'splash.activations')"
    )
    if [[ "$(profile_value "$p" 'splash.persistentCache')" == True ]]; then
        SPLASH_SERVE_ARGS+=(--persistent-cache)
    fi
    SPLASH_SERVE_ARGS+=(--idle-release "$(profile_value "$p" 'splash.idleRelease')")
    # auto is Splash's default and is not passed; any other value in the profile
    # (for example all, for repeatable outputs) is passed as --verify-rows.
    verify_rows="$(profile_value "$p" 'splash.verifyRows')"
    if [[ -n "$verify_rows" && "$verify_rows" != auto ]]; then
        SPLASH_SERVE_ARGS+=(--verify-rows "$verify_rows")
    fi
}

# --- runtime state (outside the repository; override with QWEN4_STATE_DIR) -------
get_state_dir() {
    echo "${QWEN4_STATE_DIR:-${HOME}/.config/qwen4-35b-a3b-splash}"
}
get_key_file() {
    echo "$(get_state_dir)/splash.key"
}
get_pid_file() {
    echo "$(get_state_dir)/splash.pid"
}

# --- API key (environment first, else created once, protected, never printed) ---
api_key_is_valid() {
    [[ "$1" =~ ^[A-Za-z0-9._~-]+$ ]]
}

get_api_key() {
    if [[ -n "${SPLASH_API_KEY:-}" ]]; then
        api_key_is_valid "$SPLASH_API_KEY" || {
            echo "ERROR: SPLASH_API_KEY contains unsupported characters." >&2
            return 1
        }
        printf '%s\n' "$SPLASH_API_KEY"
        return
    fi
    local key_file state_dir state_real root_real
    key_file="$(get_key_file)"
    state_dir="$(dirname "$key_file")"
    state_real="$(python3 - "$state_dir" <<'PY'
import os, sys
print(os.path.realpath(os.path.abspath(sys.argv[1])))
PY
)"
    root_real="$(cd "$(get_recipe_root)" && pwd -P)"
    case "$state_real/" in
        "$root_real"/*)
            echo "ERROR: state directory must be outside the repository: $state_real" >&2
            return 1 ;;
    esac
    mkdir -p "$state_dir"
    chmod 700 "$state_dir" 2>/dev/null || true
    if [[ -L "$key_file" ]]; then
        echo "ERROR: refusing symlink API key file: $key_file" >&2
        return 1
    fi
    if [[ -e "$key_file" && ! -f "$key_file" ]]; then
        echo "ERROR: API key path is not a regular file: $key_file" >&2
        return 1
    fi
    if [[ ! -s "$key_file" ]]; then
        if ( umask 077; set -o noclobber; python3 -c "import secrets; print(secrets.token_hex(24))" > "$key_file" ) 2>/dev/null; then
            echo "API key created: $key_file (mode 0600, never printed)" >&2
        fi
    fi
    if [[ ! -s "$key_file" ]]; then
        echo "ERROR: could not create API key: $key_file" >&2
        return 1
    fi
    chmod 600 "$key_file"
    local key
    key="$(cat "$key_file")"
    api_key_is_valid "$key" || {
        echo "ERROR: API key file contains unsupported characters: $key_file" >&2
        return 1
    }
    printf '%s\n' "$key"
}

# --- HTTP helpers -------------------------------------------------------------
# /ready and /health answer without a key; every other route needs the bearer token.
http_code() {
    # Status code of a GET to $1 ("000" when nothing answered); never fails.
    local code
    code="$(curl -q -sS --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 "$1" 2>/dev/null || true)"
    echo "${code:-000}"
}

# PID listening on a TCP port, or empty when none is.
listener_pid() {
    lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null | head -1 || true
}

server_ready() {
    [[ "$(http_code "$1/ready")" == 200 ]]
}

# A request without the key must be refused, so the key is doing its job.
key_required() {
    [[ "$(http_code "$1/v1/models")" == 401 ]]
}

# curl with the bearer header supplied through a configuration on standard
# input, so the key never appears in curl's arguments, where `ps` would show it.
curl_keyed() {
    local key="$1"
    shift
    api_key_is_valid "$key" || {
        echo "ERROR: refusing invalid API key characters." >&2
        return 1
    }
    printf 'header = "Authorization: Bearer %s"\n' "$key" | curl -q -sS --noproxy '*' -K - "$@"
}

curl_json() {
    local url="$1" key="$2" method="${3:-GET}" body="${4:-}"
    if [[ -n "$body" ]]; then
        curl_keyed "$key" --max-time 900 -X "$method" "$url" \
            -H 'Content-Type: application/json' \
            -d "$body"
    else
        curl_keyed "$key" --max-time 900 -X "$method" "$url"
    fi
}

model_advertised() {
    local base="$1" key="$2" model_id="$3"
    local resp
    resp="$(curl_keyed "$key" --max-time 10 "$base/models" 2>/dev/null || true)"
    echo "$resp" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    ids = [m.get('id','') for m in d.get('data', d.get('models', []))]
    sys.exit(0 if sys.argv[1] in ids else 1)
except Exception:
    sys.exit(1)
" "$model_id"
}

# "busy" while Splash queues, prefills or decodes anything, else "idle";
# "down" when /status does not answer.
server_load() {
    local base="$1" key="$2" doc
    doc="$(curl_keyed "$key" --max-time 20 "$base/status" 2>/dev/null || true)"
    if [[ -z "$doc" ]]; then
        echo down
        return
    fi
    echo "$doc" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    print('down')
    sys.exit(0)
scheduler = d.get('scheduler', {})
in_flight = sum(int(scheduler.get(k) or 0) for k in (
    'queued', 'waiting_resources', 'waiting_prefix', 'prefilling', 'decoding', 'waiting_mask'))
active = int(d.get('http', {}).get('requests', {}).get('active') or 0)
print('busy' if in_flight or active else 'idle')
"
}

# --- system info --------------------------------------------------------------
get_memory_gb() {
    local total
    total="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
    echo "$(( total / 1073741824 ))"
}

get_chip() {
    sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown
}

# macOS minimum from the profile plus the Apple M3-or-newer requirement Splash asks for.
require_platform() {
    local profile="$1" requires minimum macos chip
    requires="$(profile_value "$profile" 'engine.requires')"
    minimum="$(printf '%s\n' "$requires" | sed -n 's/^macOS \([0-9.]*\) or later.*/\1/p')"
    if [[ -z "$minimum" ]]; then
        echo "ERROR: profile engine.requires must start with 'macOS <version> or later'." >&2
        return 1
    fi
    macos="$(sw_vers -productVersion)"
    if [[ "$(printf '%s\n%s\n' "$minimum" "$macos" | sort -V | head -1)" != "$minimum" ]]; then
        echo "ERROR: macOS ${minimum} or later is required (found ${macos})." >&2
        return 1
    fi
    chip="$(get_chip)"
    if [[ "$chip" != "Apple M"[3-9]* ]]; then
        if [[ "${SPLASH_ALLOW_UNTESTED:-0}" != 1 ]]; then
            echo "ERROR: '$chip' is not an Apple M3 or newer, which Splash asks for. Set SPLASH_ALLOW_UNTESTED=1 to try anyway." >&2
            return 1
        fi
    fi
}

get_wired_limit_mb() {
    # The kernel's GPU wired-memory ceiling override: 0 is the macOS default.
    # Empty output reads as "unset".
    local v
    v="$(sysctl -n iogpu.wired_limit_mb 2>/dev/null | tr -dc '0-9' || true)"
    if [[ -n "$v" ]]; then
        echo "$v"
    else
        echo "unset"
    fi
}

get_wired_limit_text() {
    # The same reading in words, for status output.
    local v
    v="$(get_wired_limit_mb)"
    case "$v" in
        0) echo "GPU wired limit at the macOS default" ;;
        unset) echo "GPU wired limit unset" ;;
        *) echo "GPU wired limit ${v} MB (raised on this machine; see README)" ;;
    esac
}

# The engine this recipe was measured with. Another version may behave
# differently, so it is refused unless SPLASH_ALLOW_UNTESTED=1 says otherwise.
require_tested_splash() {
    local tested="$1" found
    command -v splash >/dev/null 2>&1 || return 0
    found="$(splash --version 2>/dev/null | tr -dc '0-9.' || true)"
    if [[ "$found" != "$tested" && "${SPLASH_ALLOW_UNTESTED:-0}" != 1 ]]; then
        echo "ERROR: Splash ${found:-with an unknown version} is installed; this recipe was measured with Splash ${tested}. Set SPLASH_ALLOW_UNTESTED=1 to run it anyway." >&2
        return 1
    fi
}

# --- Hugging Face cache (where Splash reads an installed model) ------------------
hub_cache_dir() {
    if [[ -n "${HF_HUB_CACHE:-}" ]]; then
        echo "${HF_HUB_CACHE%/}"
    elif [[ -n "${HUGGINGFACE_HUB_CACHE:-}" ]]; then
        echo "${HUGGINGFACE_HUB_CACHE%/}"
    else
        echo "${HF_HOME:-${HOME}/.cache/huggingface}/hub"
    fi
}

snapshot_dir() {
    # hub_cache_dir/models--<owner>--<name>/snapshots/<commit>
    echo "$(hub_cache_dir)/models--${1//\//--}/snapshots/$2"
}

prepare_hub_environment() {
    # Splash sends a saved `hf auth login` token with its Hub requests. On the
    # test machine an expired one made the Hub answer 401 "Repository Not Found"
    # for these public repositories. Unless HF_TOKEN is set, point the token
    # lookup at a path that holds no token, so every request is anonymous.
    if [[ -n "${HF_TOKEN:-}" ]]; then
        return 0
    fi
    export HF_TOKEN_PATH="${HF_TOKEN_PATH:-$(get_state_dir)/no-hf-token}"
}

# --- pinned artifacts ------------------------------------------------------------
# One line per file of the pinned snapshots:
#   repo <TAB> revision <TAB> name <TAB> bytes <TAB> sha256-or-dash
artifact_lines() {
    python3 - "$1" <<'PY'
import json, sys
artifacts = json.load(open(sys.argv[1]))["artifacts"]
for repo_key, revision_key, files_key in (
    ("modelRepo", "modelRevision", "modelFiles"),
    ("draftRepo", "draftRevision", "draftFiles"),
):
    for entry in artifacts[files_key]:
        print("\t".join((artifacts[repo_key], artifacts[revision_key], entry["name"], str(entry["bytes"]), entry.get("sha256", "-"))))
PY
}

# The lines of artifact_lines whose file is absent from the Hub cache or has
# another size, with the local path added as a sixth field.
missing_artifacts() {
    local line repo rev name bytes sha path size
    while IFS=$'\t' read -r repo rev name bytes sha; do
        path="$(snapshot_dir "$repo" "$rev")/$name"
        size="$(stat -Lf %z "$path" 2>/dev/null || echo 0)"
        if [[ "$size" != "$bytes" ]]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$repo" "$rev" "$name" "$bytes" "$sha" "$path"
        fi
    done < <(artifact_lines "$1")
}

# --- Splash's record of what it installed -----------------------------------------
# Splash 1.8.2 installs a selection under
# ~/Library/Application Support/Splash/models/.selections/<hash> and records the
# sources it linked in model.json. The hash covers the target reference,
# revision, --language-only and the explicit draft model and revision.
# Prints "source <TAB> kind <TAB> repo <TAB> revision" and "file <TAB>
# path-in-installation <TAB> bytes <TAB> digest <TAB> absolute path" lines,
# nothing when Splash has not installed this selection (a first run, or a
# Splash that moved the record).
installed_record() {
    python3 - "$1" <<'PY'
import hashlib, json, os, sys
profile = json.load(open(sys.argv[1]))
artifacts = profile["artifacts"]
splash = profile.get("splash", {})
model = artifacts["modelRepo"]
if artifacts.get("modelVariant"):
    model = f"{model}:{artifacts['modelVariant']}"
selection = [
    model,
    artifacts["modelRevision"],
    bool(splash.get("languageOnly", False)),
    artifacts.get("draftRepo"),
]
if artifacts.get("draftRevision"):
    selection.append(artifacts["draftRevision"])
root = os.path.expanduser("~/Library/Application Support/Splash/models")
link = os.path.join(root, ".selections", hashlib.sha256(json.dumps(selection, separators=(",", ":")).encode()).hexdigest())
try:
    with open(os.path.join(link, "model.json")) as f:
        record = json.load(f)
except (OSError, ValueError):
    sys.exit(0)
for kind in ("target", "draft"):
    source = record["sources"][kind]
    print("\t".join(("source", kind, source["repo"], source["revision"])))
for path, entry in record["files"].items():
    print("\t".join(("file", path, str(entry["bytes"]), entry.get("digest", "-"), entry["path"])))
PY
}
