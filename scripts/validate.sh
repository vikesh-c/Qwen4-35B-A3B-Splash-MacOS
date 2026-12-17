#!/bin/bash
# validate.sh -- static repo validation (CI and local).
#
#   ./scripts/validate.sh
#
# Checks: bash syntax of all scripts, JSON validity of every config and result
# file, the profile's identity and safety invariants, that the README's
# performance tables match results/sparkdash-2026-12-18.json, and forbidden
# content in every tracked text file: credentials, absolute user paths, private
# network addresses, and binaries or logs. Exits 0 when clean.
# The gitignored local config/profile.json is never committed and is excluded
# from the forbidden-content scan because it may carry a private bind.

set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ERRORS=0
add_error() { ERRORS=$((ERRORS+1)); echo "ERROR: $1" >&2; }

# --- bash syntax -----------------------------------------------------------------
while IFS= read -r -d '' f; do
    if ! bash -n "$f" 2>/dev/null; then
        add_error "bash syntax: $f"
    fi
done < <(find "$ROOT/scripts" -name '*.sh' -type f -print0 2>/dev/null)

# --- JSON validity -----------------------------------------------------------------
while IFS= read -r -d '' f; do
    if ! python3 -c 'import json, sys; json.load(open(sys.argv[1]))' "$f" 2>/dev/null; then
        add_error "JSON parse failed: $f"
    fi
done < <(find "$ROOT" -name '*.json' -type f -not -path '*/.git/*' -print0 2>/dev/null)

# --- Required files and script modes -------------------------------------------------
for rel in README.md SECURITY.md LICENSE config/profile.example.json \
    results/sparkdash-2026-12-18.json results/status-default-wired-limit.json \
    .github/workflows/validate.yaml; do
    [[ -f "$ROOT/$rel" ]] || add_error "Missing required file: $rel"
done
for f in "$ROOT"/scripts/*.sh; do
    [[ -x "$f" ]] || add_error "Script is not executable: ${f#"$ROOT"/}"
done

# --- Recipe script smoke tests (run under /bin/bash, Bash 3.2 on macOS) -------------
SMOKE_DIR="$(mktemp -d)" || { echo "ERROR: mktemp failed" >&2; exit 1; }
trap 'rm -rf "$SMOKE_DIR"' EXIT
if ! ( . "$ROOT/scripts/common.sh"; splash_serve_args "$ROOT/config/profile.example.json" ) >/dev/null 2>&1; then
    add_error "splash_serve_args failed on the committed example profile"
fi
python3 - "$ROOT/config/profile.example.json" "$SMOKE_DIR" <<'PY'
import json, sys
base = json.load(open(sys.argv[1]))
for name, host, hosts in (
    ("public.json", "0.0.0.0", ["*"]),
    ("wildcard.json", "100.64.0.1", ["*.example.internal"]),
    ("private.json", "100.64.0.1", ["example.internal"]),
):
    p = dict(base)
    p["host"] = host
    p["allowedHosts"] = hosts
    p["safety"] = dict(base.get("safety", {}), launchRequiresLoopback=False)
    json.dump(p, open(f"{sys.argv[2]}/{name}", "w"))
PY
if ( . "$ROOT/scripts/common.sh"; splash_serve_args "$SMOKE_DIR/public.json" ) >/dev/null 2>&1; then
    add_error "splash_serve_args accepted a public bind"
fi
if ( . "$ROOT/scripts/common.sh"; splash_serve_args "$SMOKE_DIR/wildcard.json" ) >/dev/null 2>&1; then
    add_error "splash_serve_args accepted a wildcard allowedHosts entry"
fi
if ! ( . "$ROOT/scripts/common.sh"; splash_serve_args "$SMOKE_DIR/private.json" ) >/dev/null 2>&1; then
    add_error "splash_serve_args rejected an explicit private-network bind"
fi

# --- Profile invariants ------------------------------------------------------------
PROFILE="${ROOT}/config/profile.example.json"
if [[ ! -f "$PROFILE" ]]; then
    add_error "Missing profile: $PROFILE"
else
    python3 - "$PROFILE" <<'PY' || add_error "Profile invariant violation"
import json, re, sys
p = json.load(open(sys.argv[1]))
errors = []
if p.get('schema') != 1 or p.get('profile') != 'qwen4-35b-a3b-splash-gguf-dflash2':
    errors.append('profile identity/schema')
if not str(p.get('engine', {}).get('requires', '')).startswith('macOS '):
    errors.append('engine.requires must start with macOS <version> or later')
if p.get('host') not in ('127.0.0.1', 'localhost'):
    errors.append('host must be loopback in the committed example profile')
if p.get('allowedHosts') != []:
    errors.append('committed example profile must not name allowedHosts')
if p.get('parallel') != 8:
    errors.append('parallel must be 8 (the measured lane count)')
if p.get('context') != 262144 or p.get('maxContext') != 1048576:
    errors.append('context must be 262144 of the 1048576 native window')
m = p.get('memory', {})
if m.get('ramTierGb') != 48 or m.get('measured', {}).get('kvCapacityTokens') != 1708032:
    errors.append('memory tier must be the measured 48 GB vision plan (1,708,032 KV tokens)')
if m.get('measured', {}).get('maximumBatchWidth') != 8:
    errors.append('measured maximumBatchWidth must be 8')
s = p.get('splash', {})
if (s.get('offline') is not True or s.get('maxMemory') != '36G'
        or s.get('kvFormat') != 'nvfp4' or s.get('languageOnly') is not False):
    errors.append('splash must start offline with vision enabled, --max-memory 36G and nvfp4 KV')
a = p.get('artifacts', {})
for key in ('modelRepo', 'modelRevision', 'draftRepo', 'draftRevision'):
    if not a.get(key):
        errors.append(f'artifacts.{key} missing')
for key in ('modelRevision', 'draftRevision'):
    if not re.fullmatch(r'[0-9a-f]{40}', a.get(key, '')):
        errors.append(f'artifacts.{key} must be a full 40-hex commit hash')
for key in ('modelFiles', 'draftFiles'):
    for entry in a.get(key, []):
        if not re.fullmatch(r'[0-9a-f]{64}', entry.get('sha256', '')):
            errors.append(f"artifacts.{key}: {entry['name']} needs a sha256 value")
if 'mmproj-BF16.gguf' not in {entry.get('name') for entry in a.get('modelFiles', [])}:
    errors.append('artifacts.modelFiles must include mmproj-BF16.gguf for vision')
if p.get('safety', {}).get('apiKeyMustStayOutsideRepository') is not True:
    errors.append('api key must stay outside the repository')
if p.get('safety', {}).get('launchRequiresLoopback') is not True:
    errors.append('launch must require loopback')
if errors:
    sys.stderr.write('profile: ' + ', '.join(errors) + '\n')
    sys.exit(1)
PY
fi

# --- Benchmark results against the README and status snapshot ------------------------
# Every row of the README's performance tables must be the row this file
# produces from results/sparkdash-2026-12-18.json, and the status snapshot must
# agree with the profile's measured memory plan.
python3 - "$ROOT" <<'PY' || add_error "README and benchmark results disagree"
import json, os, sys
root = sys.argv[1]
try:
    profile = json.load(open(os.path.join(root, "config", "profile.example.json")))
    results = json.load(open(os.path.join(root, "results", "sparkdash-2026-12-18.json")))
    status_wrapper = json.load(open(os.path.join(root, "results", "status-default-wired-limit.json")))
    readme = open(os.path.join(root, "README.md"), encoding="utf-8").read()
except (OSError, ValueError) as exc:
    sys.stderr.write(f"results: {exc}\n")
    sys.exit(1)
errors = []
def require(ok, message):
    if not ok:
        errors.append(message)
expected_machine = {"model": "MacBook Pro", "chip": "Apple M5 Pro", "gpu_cores": 20, "memory_gb": 48, "macos": "26.4"}
require(results.get("machine") == expected_machine, "benchmark machine metadata must match the measured MacBook Pro (M5 Pro, 20-core GPU, 48 GB)")
require(status_wrapper.get("machine") == expected_machine, "status machine metadata must match the measured MacBook Pro (M5 Pro, 20-core GPU, 48 GB)")
require(results.get("harness", {}).get("tool") == "sparkDash", "benchmark harness must be sparkDash")
require(results.get("harness", {}).get("version") == "2.91.0", "benchmark harness version must be 2.91.0")
require(results.get("server", {}).get("vision") is True, "benchmark server must have vision enabled")
require(results.get("decode_jobs", {}).get("runs_per_prompt_type") == 3, "benchmark must record three decode jobs per prompt type")
require(results.get("decode_jobs", {}).get("failed_requests") == 0, "decode jobs must have zero failed requests")
for prompt_type in ("prose", "code"):
    jobs = results.get("decode_jobs", {}).get("ids", {}).get(prompt_type, [])
    require(len(jobs) == 3, f"decode_jobs.ids.{prompt_type} must have 3 job IDs")
    for entry in results.get("decode", {}).get(prompt_type, []):
        require(len(entry.get("per_stream_tok_s", {}).get("runs", [])) == 3, f"decode {prompt_type} parallel {entry.get('parallel')} needs 3 runs")
        require(len(entry.get("total_tok_s", {}).get("runs", [])) == 3, f"decode {prompt_type} parallel {entry.get('parallel')} needs 3 total runs")
        require(len(entry.get("time_to_first_token_ms", {}).get("runs", [])) == 3, f"decode {prompt_type} parallel {entry.get('parallel')} needs 3 TTFT runs")
prefill = results.get("prefill", [])
require(len(prefill) == len(results.get("prefill_job", {}).get("request", {}).get("contextSizes", [])), "prefill rows must match configured context sizes")
require(results.get("prefill_job", {}).get("failed_requests") == 0, "prefill job must have zero failed requests")
s = status_wrapper.get("status", {})
b = s.get("memory_plan", {}).get("budget", {})
measured = profile.get("memory", {}).get("measured", {})
require(s.get("vision") is True, "status snapshot must have vision enabled")
require(s.get("input_modalities") == ["text", "image", "pdf"], "status snapshot must advertise text, image and PDF inputs")
require(b.get("kv_capacity_tokens") == measured.get("kvCapacityTokens") == 1708032, "status KV capacity must match profile measured value")
require(b.get("maximum_batch_width") == profile.get("parallel") == 8, "status maximum batch width must match profile parallel")
require(b.get("concurrent_requests") == 8, "status concurrent requests must be 8")
require(b.get("default_lanes_context_tokens") == 0, "status default lane context must be 0")
require(b.get("vision_weights_bytes", 0) > 0, "status must account for vision weights")
require("instance" not in s and "device_name" not in json.dumps(status_wrapper), "status snapshot must not contain host or device identifiers")
flags = status_wrapper.get("launch_flags", "")
for flag in ("--max-memory 36G", "--max-context 262144", "--max-concurrent-requests 8", "--kv-format nvfp4", "--activations bf16", "--persistent-cache", "--idle-release off"):
    require(flag in flags, f"status launch_flags missing {flag}")
require("--language-only" not in flags, "status launch_flags must not include --language-only")
missing = []
for prose, code in zip(results["decode"]["prose"], results["decode"]["code"]):
    row = (f"| {prose['parallel']} | {prose['per_stream_tok_s']['mean']:.1f} | {prose['total_tok_s']['mean']:.1f} | "
           f"{code['per_stream_tok_s']['mean']:.1f} | {code['total_tok_s']['mean']:.1f} |")
    if row not in readme:
        missing.append(row)
for entry in prefill:
    row = f"| {entry['prompt_tokens']:,} | {entry['tok_s']:,.1f} | {entry['time_to_first_token_s']:,.2f} s |"
    if row not in readme:
        missing.append(row)
by_p = {e["parallel"]: e for e in results["decode"]["prose"]}
by_c = {e["parallel"]: e for e in results["decode"]["code"]}
summary_rows = [
    f"| Decode, one stream | {by_p[1]['per_stream_tok_s']['mean']:.1f} tok/s on prose, {by_c[1]['per_stream_tok_s']['mean']:.1f} tok/s on code |",
    f"| Decode, four streams | {by_p[4]['total_tok_s']['mean']:.1f} tok/s on prose, {by_c[4]['total_tok_s']['mean']:.1f} tok/s on code, all streams together |",
    f"| Decode, eight streams | {by_p[8]['total_tok_s']['mean']:.1f} tok/s on prose, {by_c[8]['total_tok_s']['mean']:.1f} tok/s on code, all streams together |",
    f"| Prefill | {min(e['tok_s'] for e in prefill[:3]):,.0f}–{max(e['tok_s'] for e in prefill[:3]):,.0f} tok/s at 1K–4K prompt tokens; {prefill[-1]['tok_s']:,.0f} tok/s at 260K |",
]
for row in summary_rows:
    if row not in readme:
        missing.append(row)
for row in missing:
    sys.stderr.write(f"ERROR: README lacks the benchmark row {row}\n")
for message in errors:
    sys.stderr.write(f"ERROR: {message}\n")
sys.exit(1 if missing or errors else 0)
PY

# --- Forbidden content -----------------------------------------------------------------
python3 - "$ROOT" <<'PY' || add_error "Forbidden content"
import os, re, subprocess, sys
root = sys.argv[1]
rules = (
    ('GitHub token', re.compile(r'\bgh[pousr]_[A-Za-z0-9]{20,}|\bgithub_pat_[A-Za-z0-9_]{20,}')),
    ('private key block', re.compile(r'-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----')),
    ('Hugging Face token', re.compile(r'\bhf_[A-Za-z0-9]{20,}')),
    ('AWS access key', re.compile(r'\bAKIA[0-9A-Z]{16}\b')),
    ('OpenAI-style key', re.compile(r'\bsk-[A-Za-z0-9_-]{20,}')),
    ('bare hex credential', re.compile(r'(?<![0-9a-fA-F])[0-9a-f]{48}(?![0-9a-fA-F])')),
    ('absolute user path', re.compile(r'(?<![A-Za-z0-9])/(?:Users|home)/[A-Za-z0-9_.-]+|(?<![A-Za-z0-9])/root/')),
    ('private network address', re.compile(r'\b(?:10\.(?:[0-9]{1,3}\.){2}[0-9]{1,3}|172\.(?:1[6-9]|2[0-9]|3[01])\.(?:[0-9]{1,3}\.){1}[0-9]{1,3}|192\.168\.(?:[0-9]{1,3}\.){1}[0-9]{1,3}|100\.(?:6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3})\b(?!/\d)')),
)
banned_ext = ('.gguf', '.safetensors', '.exe', '.dll', '.zip', '.log', '.bin', '.pyc', '.pid', '.key', '.pem', '.secret', '.token', '.env', '.p12', '.pfx')
problems = 0
try:
    out = subprocess.check_output(["git", "-C", root, "ls-files", "-z"], stderr=subprocess.DEVNULL)
    files = [p.decode("utf-8") for p in out.split(b"\0") if p]
    tracked = True
except Exception:
    files = []
    tracked = False
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in ('.git', '__pycache__'))
        for name in sorted(filenames):
            files.append(os.path.relpath(os.path.join(dirpath, name), root))
if tracked and 'config/profile.json' in files:
    print("ERROR: config/profile.json must not be committed", file=sys.stderr)
    problems += 1
for rel in sorted(files):
    if rel == 'config/profile.json' and not tracked:
        continue
    path = os.path.join(root, rel)
    name = os.path.basename(rel)
    if name.endswith(banned_ext):
        print(f"ERROR: binary, log or key file present: {rel}", file=sys.stderr)
        problems += 1
        continue
    if rel == 'scripts/validate.sh':
        continue  # this file declares the patterns it searches for
    try:
        data = open(path, 'rb').read()
    except OSError:
        continue
    try:
        text = data.decode('utf-8')
    except UnicodeDecodeError:
        continue
    for label, pattern in rules:
        hit = pattern.search(text)
        if hit:
            line = text.count('\n', 0, hit.start()) + 1
            print(f"ERROR: {label} in {rel}:{line} ({len(hit.group(0))} chars)", file=sys.stderr)
            problems += 1
sys.exit(1 if problems else 0)
PY

if [[ "$ERRORS" -gt 0 ]]; then
    echo "Repository validation failed with $ERRORS error(s)." >&2
    exit 1
fi
echo 'Repository validation passed.'
exit 0
