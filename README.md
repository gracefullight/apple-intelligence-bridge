# apple-intelligence-bridge

A super-lightweight, zero-external-dependency native Swift CLI and local OpenAI-compatible HTTP bridge (`http://127.0.0.1:11435/v1`) for macOS on-device Apple Intelligence (`FoundationModels.SystemLanguageModel`). Inspired by [gracefullight/phi-bridge](https://github.com/gracefullight/phi-bridge) (Windows Phi Silica).

- Pure Swift + Apple system frameworks only (`Foundation`, `FoundationModels`, POSIX sockets). No third-party packages.
- Tiny arm64 release binary (~400 KB), builds in seconds.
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

# Register the bridge in OpenCode2, Qwen Code and Aside (see below)
./.build/release/apple-intelligence-bridge register all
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

## Register in OpenCode2, Qwen Code and Aside

The bridge can add itself as a model provider to the tools below, and take itself out again. No manual JSON editing.

```sh
apple-intelligence-bridge register <opencode2|qwen|aside|all> [--port <n>] [--provider <id>] [--model <id>] [--set-default] [--dry-run]
apple-intelligence-bridge unregister <opencode2|qwen|aside|all> [--provider <id>] [--model <id>] [--dry-run]
apple-intelligence-bridge status [--port <n>] [--provider <id>] [--model <id>]
```

| Target | Config file | Entry | Model reference |
| --- | --- | --- | --- |
| `opencode2` | `~/.config/opencode/opencode.json` | `providers.<provider>` | `apple/apple-intelligence` |
| `qwen` | `~/.qwen/settings.json` | `modelProviders.openai[]` + `env.APPLE_INTELLIGENCE_API_KEY` | `apple-intelligence` |
| `aside` | `~/.aside/u/<account>/models.json` | `providers.<provider>` | `apple/apple-intelligence` |

| Flag | Default | Meaning |
| --- | --- | --- |
| `--port <n>` | `11435` | Port the registered base URL (`http://127.0.0.1:<n>/v1`) points at |
| `--provider <id>` | `apple` | Provider id (OpenCode2 and Aside; Qwen Code always uses its `openai` bucket) |
| `--model <id>` | `apple-intelligence` | Model id; must be one the bridge serves |
| `--set-default` | off | Also make it the tool's default model (OpenCode2 `model`, Qwen Code `model.name`). Never changed otherwise |
| `--dry-run` | off | Print what would change, including the exact entry, and write nothing |
| `--config <path>` | tool default | Edit this file instead (single target only) |
| `--account <n>` | `0` | Aside account directory under `~/.aside/u` |

```sh
apple-intelligence-bridge register all             # add the bridge everywhere it can go
apple-intelligence-bridge register qwen --dry-run  # preview the entry, write nothing
apple-intelligence-bridge unregister aside         # remove the bridge entry from one tool
apple-intelligence-bridge unregister all           # remove it everywhere
```

`all` covers every tool that is installed and skips the rest. `--status` and `status` print one line per tool plus whether the bridge is answering on the port:

```text
integrations (provider: apple, model: apple-intelligence):
  opencode2: registered (apple/apple-intelligence -> http://127.0.0.1:11435/v1)
  qwen:      registered (apple-intelligence -> http://127.0.0.1:11435/v1)
  aside:     registered (apple/apple-intelligence -> http://127.0.0.1:11435/v1 (account u0))
  bridge:    running on 127.0.0.1:11435 (ok)
```

The three tools need different bridge flags: OpenCode2 works best against a plain bridge, while Qwen Code and Aside only work with `--compact-system --max-context-chars 8000` (details below). With those flags on, OpenCode2 still connects, but its trimmed system prompt makes the on-device model drift into echoing tool-call scaffolding. To serve all of them well, run two bridges and point the registrations at different ports:

```sh
apple-intelligence-bridge --port 11435 &                                             # OpenCode2
apple-intelligence-bridge --port 11436 --compact-system --max-context-chars 8000 &   # Qwen Code, Aside
apple-intelligence-bridge register qwen --port 11436
apple-intelligence-bridge register aside --port 11436
```

How the config files are handled:

- Only the bridge's own entry is added, updated or removed. Every other provider, key and setting stays byte-for-byte as it was, including key order; nothing else in the file is printed.
- Re-running `register` is idempotent: an up-to-date entry leaves the file untouched, a changed `--port` updates the entry in place.
- Before each write the previous file is copied to `<file>.bak.apple-intelligence-bridge` (same permissions), and the new one replaces it atomically.
- An existing provider with the same id that is not a loopback bridge entry is never overwritten or removed; pick another id with `--provider`.
- Files with comments (JSONC) are not edited; the command prints the entry to add by hand instead.

### OpenCode2

`register opencode2` writes this to `~/.config/opencode/opencode.json` (opencode2 v2 schema):

```json
{
  "providers": {
    "apple": {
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
opencode2 models | grep apple        # apple/apple-intelligence
opencode2 run --model apple/apple-intelligence "What is 2+2? Answer with just the number."
```

Verified end-to-end on opencode v2.4.6: the default opencode2 system prompt (~10.3K chars) fits the 4096-token window for short tasks. When a conversation overflows, the bridge returns a clean 400 `context_length_exceeded` and opencode2 automatically compacts its history and retries.

### Qwen Code

`register qwen` adds a model to the `openai` bucket of `~/.qwen/settings.json`, in the shape Qwen Code documents for local OpenAI-compatible servers. Qwen Code reads the API key from the env var named by `envKey`, so a placeholder is added to the `env` block:

```json
{
  "modelProviders": {
    "openai": [
      {
        "id": "apple-intelligence",
        "name": "Apple Intelligence (on-device)",
        "baseUrl": "http://127.0.0.1:11435/v1",
        "envKey": "APPLE_INTELLIGENCE_API_KEY",
        "generationConfig": {
          "timeout": 300000
        }
      }
    ]
  },
  "env": {
    "APPLE_INTELLIGENCE_API_KEY": "local"
  }
}
```

Your default model (`model.name`) is left alone unless you pass `--set-default`; select the model per run with `-m`, or with `/model` in a session.

```sh
./.build/release/apple-intelligence-bridge --port 11435 --compact-system --max-context-chars 8000 &
qwen --auth-type openai -m apple-intelligence "What is 2+2? Answer with just the number."
```

Verified end-to-end on Qwen Code 0.29.6. Both bridge flags are required, because Qwen Code's prompt does not fit the on-device window:

- Its system prompt alone is ~15.4K chars (~3.8K tokens), so a plain bridge returns 400 `context_length_exceeded`.
- `--compact-system` by itself is not enough: Qwen Code also sends its session context (QWEN.md, memory, environment) as leading parts of the same user message as your prompt, which can be 20K+ chars. `--max-context-chars` drops those leading parts and keeps your prompt.
- The entry deliberately does not pin `generationConfig.contextWindowSize` to 4096: Qwen Code would then refuse to send any request whose estimate exceeds it, before the bridge can trim it.
- Qwen Code's background requests (for example memory extraction) are single oversized messages and still fail with a 400; Qwen Code carries on without them.
- Do not combine with `qwen --bare`: bare mode ignores `settings.json`, so the model id is sent to Qwen Code's default cloud endpoint instead of the bridge.

Expect a chat-quality assistant, not an agent: tool calls are not bridged and most of the agent instructions are trimmed away.

### Aside

Aside supports custom OpenAI-compatible providers as pi-compatible JSON: `Settings > Models > Providers > Connect > Add custom provider`, backed by `models.json` in the Aside data folder. `register aside` writes the same entry to `~/.aside/u/<account>/models.json`; Aside picks it up without a restart. Built-in Aside provider ids are refused.

```json
{
  "providers": {
    "apple": {
      "name": "Apple Intelligence (on-device)",
      "baseUrl": "http://127.0.0.1:11435/v1",
      "api": "openai-completions",
      "apiKey": "local",
      "authHeader": true,
      "models": [
        {
          "id": "apple-intelligence",
          "name": "Apple Intelligence (FoundationModels)",
          "reasoning": false,
          "input": [
            "text"
          ],
          "contextWindow": 65536,
          "maxTokens": 2048
        }
      ]
    }
  }
}
```

To add it through the UI instead, paste the output of `register aside --dry-run` into the Add custom provider dialog.

```sh
./.build/release/apple-intelligence-bridge --port 11435 --compact-system --max-context-chars 8000 &
aside -m apple/apple-intelligence "What is 2+2? Answer with just the number."
```

Verified on Aside CLI 2.26.1208 with these limits:

- Aside refuses models with a small window: with the real `contextWindow` of 4096 it stops with `Context window too small for Aside (needs 25,122 tokens)` and sends nothing. The entry therefore declares 65536 and the bridge trims each request to the real window, which is why both flags are required (Aside's system prompt alone is ~41K chars).
- Text answers only. Aside's browser actions depend on tool calling, which the bridge does not provide, so the on-device model cannot drive the browser.
- Aside can sync custom provider configs to your other computers; the entry only works where a bridge is listening on the same port.

## Context window management

Apple Intelligence has a ~4,096-token context window (`--status` prints the exact `contextSize`). Large agent system prompts or long histories can exceed it. By default the bridge never silently truncates: it returns a 400 with a clear diagnostic. Opt-in flags:

```sh
# Cap system instructions at 1024 chars (each truncation logged to stderr)
./.build/release/apple-intelligence-bridge --port 11435 --compact-system

# Fit requests into a 12000-char budget: drop oldest history first, then trim
# system instructions. The final user message is never cut mid-text: if it
# alone exceeds the budget and has several content parts, its leading parts
# (injected context) are dropped and the last part (your prompt) is kept;
# a single-part message that is still too large gets a 400.
# Every drop/trim is logged to stderr.
./.build/release/apple-intelligence-bridge --port 11435 --max-context-chars 12000
```

Note: `--compact-system` removes most of an agent's instructions, so agent behavior degrades. Prefer it only as a last resort; opencode2's own compaction usually suffices. Qwen Code and Aside need both flags (see their sections above).

## Verifying a change

There is no unit-test target; `scripts/characterize.sh` snapshots the observable behaviour of a binary instead: CLI output, config edits on fixture files, and the shape of the HTTP and SSE responses.

```sh
scripts/characterize.sh .build/release/apple-intelligence-bridge /tmp/before
# ...change and rebuild...
scripts/characterize.sh .build/release/apple-intelligence-bridge /tmp/after
diff -r /tmp/before /tmp/after   # empty when behaviour is unchanged
```

It starts its own bridge on a free port and needs Apple Intelligence to be available; your real configs are only read (`--dry-run`, `status`).

## Known caveats

- ~4,096-token context window shared by instructions, history, and response.
- No tool calling bridge: `tools` in requests are ignored, so agent tool loops rely on the client side. The on-device model is small; expect occasional format mimicry (e.g. echoing prompt scaffolding) and refusals on padded/noisy input.
- Safety guardrails can reject prompts (400 `guardrail_violation`).
- Supported languages are limited (see `--status`); unsupported languages return 400.
- One generation at a time; concurrent HTTP requests queue on the actor.

## Always-on (optional LaunchAgents)

The bridge itself does not install any daemon. To keep the two bridges above running across logins and crashes, install them as per-user LaunchAgents:

```sh
swift build -c release
scripts/install-launchagents.sh
apple-intelligence-bridge register qwen --port 11436
apple-intelligence-bridge register aside --port 11436
```

| Label | Port | Flags | For |
| --- | --- | --- | --- |
| `dev.gracefullight.apple-intelligence-bridge` | 11435 | none | OpenCode2 |
| `dev.gracefullight.apple-intelligence-bridge.compact` | 11436 | `--compact-system --max-context-chars 8000` | Qwen Code, Aside |

The script:

- copies the binary to `~/.local/bin/apple-intelligence-bridge`, so cleaning or rebuilding the checkout does not break the running services;
- writes `~/Library/LaunchAgents/<label>.plist` with `RunAtLoad` and `KeepAlive`, logging to `~/Library/Logs/<label>.log` (launchd does not rotate it);
- loads both with `launchctl bootstrap gui/$(id -u)`. Re-run it after a rebuild to update the binary and restart both.

```sh
# Check
launchctl print gui/$(id -u)/dev.gracefullight.apple-intelligence-bridge | grep -E 'state|pid'
curl -s http://127.0.0.1:11435/health; curl -s http://127.0.0.1:11436/health

# Stop and unload (delete the two plists as well to keep them off after the next login)
launchctl bootout gui/$(id -u)/dev.gracefullight.apple-intelligence-bridge
launchctl bootout gui/$(id -u)/dev.gracefullight.apple-intelligence-bridge.compact
```

## License

MIT