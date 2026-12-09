#!/usr/bin/env bash
# Snapshot the observable behaviour of an apple-intelligence-bridge binary.
#
#   scripts/characterize.sh <binary> <outdir>
#
# Take one snapshot before a change and one after, then `diff -r` the two
# directories: an empty diff means the CLI, the config edits and the HTTP
# contract are unchanged. Everything runs against fixture configs in a temp
# directory and a server on a free port; real configs are only read, through
# the `--dry-run` and `status` commands. Model text is not compared, only the
# shape of the responses, because generation is not deterministic.
set -u

[ $# -eq 2 ] || { echo "usage: $0 <binary> <outdir>" >&2; exit 2; }
BIN="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
OUT="$2"
rm -rf "$OUT"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
SERVER_PID=""
PORT=""
trap '[ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$WORK"' EXIT

normalize() {
    sed -e "s|$WORK|<TMP>|g" -e "s|$PORT|<PORT>|g"
}

# run <name> <args...>: record argv, exit code, stdout and stderr.
run() {
    local name="$1"
    shift
    "$BIN" ${@+"$@"} >"$WORK/stdout" 2>"$WORK/stderr"
    local code=$?
    {
        echo "\$ $*"
        echo "exit: $code"
        echo "--- stdout"
        cat "$WORK/stdout"
        echo "--- stderr"
        cat "$WORK/stderr"
    } | normalize >"$OUT/$name.txt"
}

# keep <name> <file>: record a config file's bytes and permissions.
keep() {
    if [ -e "$2" ]; then
        { stat -f 'mode: %Sp' "$2"; cat "$2"; } >"$OUT/$1"
    else
        echo "(absent)" >"$OUT/$1"
    fi
}

free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

PORT="$(free_port)"

# --- CLI surface -----------------------------------------------------------

run cli-help --help
run cli-help-short -h
run cli-no-args
run cli-version --version
run cli-unknown-flag --bogus
run cli-prompt-missing-value --prompt
run cli-port-invalid --port abc
run cli-port-zero --port 0
run cli-host-rejected --host 0.0.0.0
run cli-max-context-invalid --max-context-chars -1
run cli-register-no-target register
run cli-register-unknown-target register vscode
run cli-register-extra-argument register qwen extra
run cli-register-bad-model register qwen --model gpt-4
run cli-register-bad-provider register opencode2 --provider a/b
run cli-register-all-with-config register all --config "$WORK/x.json"
run cli-register-missing-dir register qwen --config "$WORK/missing/settings.json"
run cli-register-help register --help
run cli-unregister-port-rejected unregister qwen --port 1
run cli-unregister-set-default-rejected unregister qwen --set-default
run cli-status-dry-run-rejected status --dry-run
run cli-status-target-rejected status qwen

# --- Config edits on fixtures ------------------------------------------------

python3 - "$WORK" <<'PY'
import json, sys
work = sys.argv[1]

def write(name, value, newline=True):
    with open(f"{work}/{name}", "w") as handle:
        handle.write(json.dumps(value, indent=2) + ("\n" if newline else ""))

write("opencode.json", {
    "$schema": "https://opencode.ai/config.json",
    "model": "other/auto",
    "policies": [],
    "providers": {
        "other": {
            "name": "Other",
            "package": "@opencode/ai/providers/openai-compatible",
            "settings": {"baseURL": "http://10.0.0.1:8080/v1", "apiKey": "FIXTURE-KEY"},
            "models": {"auto": {"name": "Auto", "modelID": "auto"}},
        }
    },
})
write("qwen.json", {
    "general": {"flag": True},
    "env": {"OTHER_API_KEY": "FIXTURE-KEY"},
    "modelProviders": {"openai": [{
        "id": "auto", "name": "Other auto", "baseUrl": "http://127.0.0.1:31415/v1",
        "envKey": "OTHER_API_KEY", "generationConfig": {"timeout": 300000},
    }]},
    "$version": 4,
    "security": {"auth": {"selectedType": "openai"}},
    "model": {"name": "auto", "baseUrl": "http://127.0.0.1:31415/v1"},
    "ui": {"theme": "dark", "ratio": 1.5e0},
})
write("aside.json", {
    "providers": {
        "builtin": {"accountModelCatalog": {"scopes": {}}},
        "remote": {
            "name": "Remote", "baseUrl": "https://example.org/v1", "api": "openai-completions",
            "authHeader": True, "models": [{"id": "m1", "name": "M1", "reasoning": True, "input": ["text", "image"]}],
        },
    }
}, newline=False)

with open(f"{work}/layout.json", "w") as handle:
    handle.write('{"providers": {"other": {"name": "Caf\\u00e9 \\/ bar", "settings": {"baseURL": "http://10.0.0.1/v1"}}},\n\t"n": [1, 2.50, -3e2], "t": true, "z": null}')
with open(f"{work}/comments.json", "w") as handle:
    handle.write('{\n  // a comment\n  "providers": {}\n}\n')
with open(f"{work}/array.json", "w") as handle:
    handle.write("[1, 2]\n")
with open(f"{work}/blank.json", "w") as handle:
    handle.write("  \n")
with open(f"{work}/qwen-wrapped.json", "w") as handle:
    handle.write(json.dumps({"modelProviders": {"openai": {"protocol": "openai", "models": []}}}, indent=2) + "\n")
PY
chmod 600 "$WORK/qwen.json" "$WORK/aside.json"

for target in opencode2 qwen aside; do
    case "$target" in
        opencode2) file="$WORK/opencode.json" ;;
        qwen) file="$WORK/qwen.json" ;;
        aside) file="$WORK/aside.json" ;;
    esac
    backup="$file.bak.apple-intelligence-bridge"
    run "$target-01-dry-run" register "$target" --config "$file" --dry-run
    keep "$target-01-dry-run.config" "$file"
    run "$target-02-register" register "$target" --config "$file"
    keep "$target-02-register.config" "$file"
    keep "$target-02-register.backup" "$backup"
    run "$target-03-register-again" register "$target" --config "$file"
    keep "$target-03-register-again.config" "$file"
    run "$target-04-new-port" register "$target" --config "$file" --port 12000
    keep "$target-04-new-port.config" "$file"
    run "$target-05-second-model" register "$target" --config "$file" --model foundation-model
    keep "$target-05-second-model.config" "$file"
    run "$target-06-set-default" register "$target" --config "$file" --set-default
    keep "$target-06-set-default.config" "$file"
    run "$target-07-unregister-dry-run" unregister "$target" --config "$file" --dry-run
    run "$target-08-unregister" unregister "$target" --config "$file"
    keep "$target-08-unregister.config" "$file"
    run "$target-09-unregister-second-model" unregister "$target" --config "$file" --model foundation-model
    keep "$target-09-unregister-second-model.config" "$file"
    keep "$target-09-unregister-second-model.backup" "$backup"
    run "$target-10-unregister-again" unregister "$target" --config "$file"
    run "$target-11-create" register "$target" --config "$WORK/new-$target.json"
    keep "$target-11-create.config" "$WORK/new-$target.json"
    run "$target-12-blank-file" register "$target" --config "$WORK/blank.json" --dry-run
    run "$target-13-comments" register "$target" --config "$WORK/comments.json"
    run "$target-14-not-an-object" register "$target" --config "$WORK/array.json"
done

run opencode2-20-foreign-provider register opencode2 --config "$WORK/opencode.json" --provider other
run opencode2-21-foreign-unregister unregister opencode2 --config "$WORK/opencode.json" --provider other
keep opencode2-21-foreign-unregister.config "$WORK/opencode.json"
run opencode2-22-custom-provider register opencode2 --config "$WORK/opencode.json" --provider local-ai
keep opencode2-22-custom-provider.config "$WORK/opencode.json"
run opencode2-23-layout register opencode2 --config "$WORK/layout.json"
keep opencode2-23-layout.config "$WORK/layout.json"
run qwen-20-wrapped-bucket register qwen --config "$WORK/qwen-wrapped.json"
run aside-20-reserved-provider register aside --config "$WORK/aside.json" --provider openai
run aside-21-foreign-provider register aside --config "$WORK/aside.json" --provider remote
run aside-22-foreign-unregister unregister aside --config "$WORK/aside.json" --provider remote
keep aside-22-foreign-unregister.config "$WORK/aside.json"

# --- Real configs, read only -------------------------------------------------

run real-register-all-dry-run register all --dry-run
run real-unregister-all-dry-run unregister all --dry-run
run real-status status --port "$PORT"
run real-status-flag --status
run real-status-other-ids status --port "$PORT" --provider nobody --model default

# --- HTTP contract -----------------------------------------------------------

"$BIN" --port "$PORT" --compact-system --max-context-chars 1500 2>"$WORK/server.log" &
SERVER_PID=$!
for _ in $(seq 1 40); do
    curl -s -m 1 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
    sleep 0.25
done

run real-status-with-server status --port "$PORT"

cat >"$WORK/shape.py" <<'PY'
"""Reduce an HTTP response to its stable shape: status, headers, JSON structure."""
import json, sys

STABLE = {"object", "model", "role", "finish_reason", "type", "code", "message", "status",
          "availability", "owned_by", "param", "index"}

def shape(value, key=None):
    if isinstance(value, dict):
        return {k: shape(v, k) for k, v in sorted(value.items())}
    if isinstance(value, list):
        return [shape(v, key) for v in value]
    if key in STABLE or isinstance(value, bool) or value is None:
        return value
    if isinstance(value, str):
        return "<text>" if value else "<empty>"
    return "<number>"

raw = sys.stdin.buffer.read().decode("utf-8", "replace")
head, _, body = raw.partition("\r\n\r\n")
lines = head.split("\r\n")
print(lines[0])
for line in sorted(l for l in lines[1:] if not l.lower().startswith("content-length")):
    print(line)
print()
if "text/event-stream" in head:
    previous = None
    for event in body.split("\n\n"):
        if not event.strip():
            continue
        if not event.startswith("data: "):
            print("UNEXPECTED FRAME", json.dumps(event))
            continue
        data = event[len("data: "):]
        rendered = data if data == "[DONE]" else json.dumps(shape(json.loads(data)), sort_keys=True)
        if rendered != previous:
            print("data:", rendered)
        previous = rendered
else:
    try:
        print(json.dumps(shape(json.loads(body)), indent=1, sort_keys=True))
    except ValueError:
        print(json.dumps(body))
PY

# http <name> <curl args...>
http() {
    local name="$1"
    shift
    curl -s -i -m 120 "$@" | python3 "$WORK/shape.py" 2>&1 | normalize >"$OUT/$name.txt"
}
chat() {
    local name="$1"
    http "$name" -H 'Content-Type: application/json' -d "$2" "http://127.0.0.1:$PORT/v1/chat/completions"
}

LONG="$(python3 -c 'print("The quick brown fox jumps over the lazy dog. " * 70)')"
http http-health "http://127.0.0.1:$PORT/health"
http http-models "http://127.0.0.1:$PORT/v1/models"
http http-unknown-route "http://127.0.0.1:$PORT/v1/nope?x=1"
http http-options -X OPTIONS "http://127.0.0.1:$PORT/v1/chat/completions"
http http-wrong-method -X DELETE "http://127.0.0.1:$PORT/health"
chat http-invalid-json '{not json'
chat http-not-an-object '[1]'
chat http-unknown-model '{"model":"gpt-4","messages":[{"role":"user","content":"hi"}]}'
chat http-missing-messages '{"model":"apple-intelligence"}'
chat http-only-system '{"messages":[{"role":"system","content":"be brief"}]}'
chat http-empty-content '{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"x"}}]}]}'
chat http-over-budget-single-part "{\"messages\":[{\"role\":\"user\",\"content\":\"$LONG\"}]}"
chat http-over-budget-last-part "{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"},{\"type\":\"text\",\"text\":\"$LONG\"}]}]}"
chat http-completion '{"model":"apple-intelligence","max_tokens":16,"messages":[{"role":"user","content":"Reply with the single word OK."}]}'
chat http-completion-alias '{"model":"default","temperature":0,"max_completion_tokens":16,"messages":[{"role":"developer","content":"Be brief."},{"role":"user","content":[{"type":"text","text":"Reply with the single word OK."}]}]}'
chat http-stream '{"model":"apple-intelligence","stream":true,"max_tokens":16,"tools":[],"messages":[{"role":"user","content":"Reply with the single word OK."}]}'
chat http-trim-history "{\"max_tokens\":16,\"messages\":[{\"role\":\"system\",\"content\":\"$LONG\"},{\"role\":\"user\",\"content\":\"$LONG\"},{\"role\":\"assistant\",\"content\":\"noted\"},{\"role\":\"user\",\"content\":\"Reply with the single word OK.\"}]}"
chat http-trim-leading-parts "{\"max_tokens\":16,\"messages\":[{\"role\":\"system\",\"content\":\"Be brief.\"},{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"$LONG\"},{\"type\":\"text\",\"text\":\"$LONG\"},{\"type\":\"input_text\",\"text\":\"Reply with the single word OK.\"}]}]}"
chat http-trim-system "{\"max_tokens\":16,\"messages\":[{\"role\":\"system\",\"content\":\"$LONG\"},{\"role\":\"user\",\"content\":\"$(python3 -c 'print("Reply with the single word OK. " * 40)')\"}]}"

kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null
SERVER_PID=""
normalize <"$WORK/server.log" >"$OUT/http-server-log.txt"

# A plain server: startup log lines and the unbudgeted prompt path.
PORT2="$(free_port)"
"$BIN" --host localhost --port "$PORT2" --max-context-tokens 0 2>"$WORK/server2.log" &
SERVER_PID=$!
for _ in $(seq 1 40); do
    curl -s -m 1 "http://127.0.0.1:$PORT2/health" >/dev/null 2>&1 && break
    sleep 0.25
done
curl -s -i -m 120 -H 'Content-Type: application/json' \
    -d '{"messages":[{"role":"user","content":"Say hi."},{"role":"assistant","content":"hi"},{"role":"user","content":"Reply with the single word OK."}]}' \
    "http://127.0.0.1:$PORT2/v1/chat/completions" | python3 "$WORK/shape.py" >"$OUT/http-plain-multi-turn.txt" 2>&1
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null
SERVER_PID=""
sed -e "s|$PORT2|<PORT>|g" "$WORK/server2.log" >"$OUT/http-plain-server-log.txt"

echo "snapshot: $(find "$OUT" -type f | wc -l | tr -d ' ') files in $OUT"
