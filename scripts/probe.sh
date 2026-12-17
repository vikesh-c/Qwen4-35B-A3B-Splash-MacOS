#!/bin/bash
# probe.sh -- capability probes against the running server.
#
#   ./scripts/probe.sh
#
# Runs three gates, the checks used when adopting the serving configuration:
#   1. Reasoning -- with the model's default effort, a question that needs
#      reasoning returns non-empty `reasoning_content` and a reply.
#   2. Effort none -- `reasoning_effort: "none"` is accepted and answered.
#      Any reasoning returned at `none` is reported, not failed.
#   3. Tool call -- a function is offered and the model returns a well-formed
#      tool call with the expected name and parseable arguments, then answers
#      from the tool's result.
#
# Exits 0 when all three pass.

set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

fail() { echo "ERROR: $*" >&2; exit 1; }

PROFILE_PATH="$(get_profile_path)"
HOST="$(profile_value "$PROFILE_PATH" 'host')"
PORT="$(profile_value "$PROFILE_PATH" 'port')"
MODEL_ID="$(profile_value "$PROFILE_PATH" 'modelId')"
API_ROOT="http://${HOST}:${PORT}"
BASE_URL="${API_ROOT}/v1"
if ! server_ready "$API_ROOT"; then
    fail "no ready server at $API_ROOT. Run ./scripts/start.sh first."
fi
API_KEY="$(get_api_key)"
FAILURES=0

# make_body <kind> [args...] -> JSON request body, built with json.dumps so
# profile values and model-produced tool calls are never interpolated into JSON.
make_body() {
    python3 - "$MODEL_ID" "$@" <<'PY'
import json, sys
model = sys.argv[1]
kind = sys.argv[2]
tools = [{
    "type": "function",
    "function": {
        "name": "get_weather",
        "description": "Get the current weather for a city",
        "parameters": {
            "type": "object",
            "properties": {"city": {"type": "string"}},
            "required": ["city"],
        },
    },
}]
if kind == "reasoning":
    body = {
        "model": model,
        "messages": [{"role": "user", "content": "A bat and a ball cost $1.10 in total. The bat costs $1.00 more than the ball. How much does the ball cost? Answer with the amount only."}],
        "max_tokens": 2048,
        "temperature": 0,
    }
elif kind == "none":
    body = {
        "model": model,
        "messages": [{"role": "user", "content": "What is 17 times 23? Answer with the number only."}],
        "max_tokens": 256,
        "temperature": 0,
        "reasoning_effort": "none",
    }
elif kind == "tools":
    body = {
        "model": model,
        "messages": [{"role": "user", "content": "What is the weather in London? Use the tool."}],
        "max_tokens": 1024,
        "temperature": 0,
        "tools": tools,
    }
elif kind == "tool_result":
    body = {
        "model": model,
        "messages": [
            {"role": "user", "content": "What is the weather in London? Use the tool."},
            {"role": "assistant", "content": "", "tool_calls": json.loads(sys.argv[3])},
            {"role": "tool", "tool_call_id": sys.argv[4], "content": "15 C, light rain"},
        ],
        "max_tokens": 512,
        "temperature": 0,
        "tools": tools,
    }
else:
    sys.exit(1)
print(json.dumps(body))
PY
}

# chat <json-body> -> prints "finish<US>content<US>reasoning<US>tool_calls_json".
# US is the unit separator (0x1f): IFS treats it literally, so an empty content
# field (a tool-call reply has none) survives `read`; a tab would be collapsed.
chat() {
    curl_json "$BASE_URL/chat/completions" "$API_KEY" POST "$1" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    c = d['choices'][0]
    m = c['message']
    def one(s): return json.dumps(s or '')[1:-1]
    print('\x1f'.join((c.get('finish_reason', ''), one(m.get('content')), one(m.get('reasoning_content')),
                     json.dumps(m.get('tool_calls') or []))))
except Exception as e:
    print('\x1f\x1f\x1f' + json.dumps({'error': str(e)}))
"
}
report() {
    if [[ "$1" == 0 ]]; then echo "  passed"; else echo "  FAILED: $2" >&2; FAILURES=$((FAILURES + 1)); fi
}

# --- Gate 1: reasoning on the model's default effort ---------------------------
echo 'Gate 1: reasoning (default effort)...'
BODY="$(make_body reasoning)"
IFS=$'\x1f' read -r FINISH CONTENT REASONING _ < <(chat "$BODY")
if [[ -z "$REASONING" || -z "$CONTENT" ]]; then
    report 1 "finish='$FINISH', content='$CONTENT', reasoning length ${#REASONING}"
else
    report 0
    echo "  reply: '$CONTENT' (${#REASONING} characters of reasoning)"
fi

# --- Gate 2: reasoning_effort none is accepted ------------------------------------
echo 'Gate 2: reasoning_effort none...'
BODY="$(make_body none)"
IFS=$'\x1f' read -r FINISH CONTENT REASONING _ < <(chat "$BODY")
if [[ -z "$CONTENT" ]]; then
    report 1 "finish='$FINISH', content='$CONTENT'"
else
    report 0
    echo "  reply: '$CONTENT' (reasoning at none: ${#REASONING} characters)"
fi

# --- Gate 3: tool call round-trip ---------------------------------------------------
echo 'Gate 3: tool call round-trip...'
BODY="$(make_body tools)"
IFS=$'\x1f' read -r FINISH CONTENT REASONING TOOLS_OUT < <(chat "$BODY")
CALL_ID="$(python3 -c "
import json, sys
try:
    calls = json.loads(sys.argv[1])
    call = calls[0]
    args = json.loads(call['function']['arguments'])
    ok = call['function']['name'] == 'get_weather' and 'London' in args.get('city', '')
    print(call['id'] if ok else '')
except Exception:
    print('')
" "$TOOLS_OUT")"
if [[ -z "$CALL_ID" ]]; then
    report 1 "finish='$FINISH', tool_calls=${TOOLS_OUT:0:200}"
else
    BODY="$(make_body tool_result "$TOOLS_OUT" "$CALL_ID")"
    IFS=$'\x1f' read -r FINISH2 CONTENT2 _ _ < <(chat "$BODY")
    if [[ -z "$CONTENT2" ]]; then
        report 1 "no answer from the tool result (finish='$FINISH2')"
    else
        report 0
        echo "  answer from the tool result: '${CONTENT2:0:120}'"
    fi
fi

echo ""
if (( FAILURES > 0 )); then
    echo "Probe failed: $FAILURES gate(s) did not pass." >&2
    exit 1
fi
echo 'Probe complete: all 3 gates passed.'
exit 0
