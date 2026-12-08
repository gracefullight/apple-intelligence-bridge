# apple-intelligence-bridge

A super-lightweight, zero-external-dependency native Swift CLI and local OpenAI-compatible HTTP bridge (`http://127.0.0.1:11435/v1`) for macOS on-device Apple Intelligence (`FoundationModels.SystemLanguageModel`). Inspired by [gracefullight/phi-bridge](https://github.com/gracefullight/phi-bridge) (Windows Phi Silica).

- Pure Swift + Apple system frameworks only (`Foundation`, `FoundationModels`, POSIX sockets). No third-party packages.
- Tiny arm64 release binary (~250 KB), builds in seconds.
- Loopback only: binds `127.0.0.1`, refuses any other host.
- Concurrent requests are serialized through an actor so `LanguageModelSession` never collides.

## Prerequisites

- macOS 26+ on Apple Silicon with Apple Intelligence enabled (verified on macOS 27.2.1, Swift 6.4.2 / SDK 27.2).
- Check readiness any time: `apple-intelligence-bridge --status`.

## Build

```sh
swift build -c release
# binary: .build/release/apple-intelligence-bridge
```

## CLI usage

```sh
# Model availability, supported languages, context size, capabilities
./.build/release/apple-intelligence-bridge --status

# Same plus a one-shot smoke inference with latency and token usage
./.build/release/apple-intelligence-bridge --diag

# One-shot inference
./.build/release/apple-intelligence-bridge --prompt "Say hello in one sentence."
./.build/release/apple-intelligence-bridge --prompt "Translate to Korean: hello" --system "You are a translator."

# Start the OpenAI-compatible HTTP server (default port 11435)
./.build/release/apple-intelligence-bridge --port 11435
```

## HTTP API

| Endpoint | Description |
| --- | --- |
| `GET /health` | `{"status":"ok","availability":"available"}` (503 with reason when unavailable) |
| `GET /v1/models` | OpenAI model list, id `apple-intelligence` |
| `POST /v1/chat/completions` | `stream: false` (JSON) and `stream: true` (SSE `data: {...}` / `data: [DONE]`) |

```sh
curl -s http://127.0.0.1:11435/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"apple-intelligence","messages":[{"role":"user","content":"Say APPLE_HTTP_OK"}]}'

curl -sN http://127.0.0.1:11435/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"apple-intelligence","stream":true,"messages":[{"role":"user","content":"Count to 5"}]}'
```

Details:

- Model aliases accepted: `apple-intelligence`, `foundation-model`, `system-language-model`, `default`.
- `messages` supports `system`, `developer`, `user`, `assistant` roles; content may be a string or an array of `{"type":"text","text":"..."}` parts. System/developer messages become session instructions; multi-turn history is rendered into the prompt.
- `temperature`, `max_tokens` / `max_completion_tokens` map to `GenerationOptions`. Unsupported OpenAI fields (`tools`, `tool_choice`, `stream_options`, ...) are ignored cleanly and logged to stderr.
- SSE chunks carry only incremental deltas (FoundationModels snapshots are cumulative; the bridge diffs them).
- Errors return proper OpenAI JSON: context overflow and guardrail violations as 400, unsupported content as 422, rate limits as 429, model not ready as 503.

## OpenCode2 setup

Add to `~/.config/opencode/opencode.json` (opencode2 v2 schema):

```json
{
  "providers": {
    "apple-intelligence": {
      "name": "Apple Intelligence (on-device)",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "http://127.0.0.1:11435/v1",
        "apiKey": "local"
      },
      "models": {
        "apple-intelligence": {
          "name": "Apple Intelligence (FoundationModels)",
          "modelID": "apple-intelligence"
        }
      }
    }
  }
}
```

Then start the bridge and run:

```sh
./.build/release/apple-intelligence-bridge --port 11435 &
opencode2 run --model apple-intelligence/apple-intelligence "What is 2+2? Answer with just the number."
```

Verified end-to-end on opencode v2.4.6: the default opencode2 system prompt (~10.3K chars) fits the 4096-token window for short tasks. When a conversation overflows, the bridge returns a clean 400 `context_length_exceeded` and opencode2 automatically compacts its history and retries.

## Context window management

Apple Intelligence has a ~4,096-token context window (`--status` prints the exact `contextSize`). Large agent system prompts or long histories can exceed it. By default the bridge never silently truncates: it returns a 400 with a clear diagnostic. Opt-in flags:

```sh
# Cap system instructions at 1024 chars (each truncation logged to stderr)
./.build/release/apple-intelligence-bridge --port 11435 --compact-system

# Fit requests into a 12000-char budget: drop oldest history first, then trim
# system instructions; the final user message is never truncated (400 if it
# alone exceeds the budget). Every drop/trim is logged to stderr.
./.build/release/apple-intelligence-bridge --port 11435 --max-context-chars 12000
```

Note: `--compact-system` removes most of an agent's instructions, so agent behavior degrades. Prefer it only as a last resort; opencode2's own compaction usually suffices.

## Known caveats

- ~4,096-token context window shared by instructions, history, and response.
- No tool calling bridge: `tools` in requests are ignored, so agent tool loops rely on the client side. The on-device model is small; expect occasional format mimicry (e.g. echoing prompt scaffolding) and refusals on padded/noisy input.
- Safety guardrails can reject prompts (400 `guardrail_violation`).
- Supported languages are limited (see `--status`); unsupported languages return 400.
- One generation at a time; concurrent HTTP requests queue on the actor.

## Always-on (optional LaunchAgent)

The bridge does not install any daemon. To keep it running, create `~/Library/LaunchAgents/dev.gracefullight.apple-intelligence-bridge.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.gracefullight.apple-intelligence-bridge</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Users/gracefullight/workspace/apple-intelligence-bridge/.build/release/apple-intelligence-bridge</string>
    <string>--port</string><string>11435</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrPath</key><string>/tmp/apple-intelligence-bridge.log</string>
</dict>
</plist>
```

```sh
launchctl load ~/Library/LaunchAgents/dev.gracefullight.apple-intelligence-bridge.plist
```

## License

MIT