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

One bridge serves all three. Each of them sends more than the model's window holds (OpenCode2 about 2,900 tokens for a one-line prompt, Qwen Code and Aside 9,000 to 10,000), and the bridge cuts every request down to fit by default (`--max-context-tokens`, details below):

```sh
apple-intelligence-bridge --port 11435 &
apple-intelligence-bridge register all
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

Verified end-to-end on opencode v2.4.6 with the Build agent:

- Its system prompt is ~10.7K chars, 2,850 tokens with a one-line question, so two or three turns fill the window. Your instruction files (`AGENTS.md`, `CLAUDE.md`) sit inside it, each under a line `Instructions from: <path>`. The bridge keeps those files as your instructions and replaces the rest of the system prompt with one sentence.
- Measured: a one-line prompt is sent as 235 of 2,852 tokens and `opencode2 run` is done in 4 s (10 s when the request is sent whole). A session of 6,200 tokens, one and a half times the window, was still answered in 6 to 9 s a turn (two of ten such turns took 13 and 15 s while the Mac was busy), in the language its `AGENTS.md` asks for, with facts from the first turns.
- The entry deliberately declares no `limit`. With the real window (`"limit": {"context": 4096}`) OpenCode2 compacts before the first answer: it estimates the Build agent's prompt and tool list above 4,096 tokens on their own, so a one-line question was summarised away and never reached the model. Without a limit OpenCode2 does not compact by itself, and it does not need to, because the bridge fits every request.
- Compacting by hand (`/compact`) works but is not worth it: the request (the whole session plus a 2.7K-char summary template) is cut down like any other and comes back in 11 to 13 s in the form OpenCode2 expects, and OpenCode2 keeps your last exchange as it was. The summary itself is thin, though: for a session of 24 notes the model filled in the objective and left most sections at `(none)`. Afterwards the older turns are gone from the session, where the bridge could otherwise still pick from them word for word.
- A single message of more than about 2,300 tokens (roughly 10,000 characters of English or 4,000 of Korean) is the one case the bridge rejects (see "What it cannot do"). OpenCode2 answers the 400 by compacting and trying again, so you get a reply after about 15 s, written from a summary of your message instead of the message. Split such a text over two messages, or attach less.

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
./.build/release/apple-intelligence-bridge --port 11435 &
qwen --auth-type openai -m apple-intelligence "What is 2+2? Answer with just the number."
```

Verified end-to-end on Qwen Code 0.29.6. It depends on the bridge cutting requests down (`--max-context-tokens`, on by default), because a one-line Qwen Code prompt arrives as about 9,000 tokens, more than twice the on-device window:

- Its system prompt is ~15.2K chars. Your own memory files (`QWEN.md`, `output-language.md` and the like) sit inside it, between `--- Context from: <file> ---` and `--- End of Context from: <file> ---` lines. The bridge keeps those blocks as your instructions and replaces the rest of the system prompt with one sentence.
- The user message carries seven or eight `<system-reminder>` parts (skills, environment, git snapshot, tool lists, permissions, memory catalog; ~20K chars) in front of your prompt. Your prompt is always kept; the reminders go in while they fit.
- Measured: 2,375 of 9,000 tokens sent, answer complete about 8 s after the request.
- The entry deliberately does not pin `generationConfig.contextWindowSize` to 4096: Qwen Code would then refuse to send any request whose estimate exceeds it, before the bridge can cut it down.
- Qwen Code's background requests for memory selection and memory extraction are single oversized messages and fail with a 400; Qwen Code carries on without them. It answers the 400 by asking the model to summarise the session, and the model writes that summary for a minute or more, so a one-shot `qwen` run prints its answer after about 10 s but only exits one to three minutes later. An interactive prompt sent in that time waits behind it: the model serves one generation at a time.
- Do not combine with `qwen --bare`: bare mode ignores `settings.json`, so the model id is sent to Qwen Code's default cloud endpoint instead of the bridge.

Expect a chat-quality assistant, not an agent: tool calls are not bridged and Qwen Code's own agent instructions are left out.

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
./.build/release/apple-intelligence-bridge --port 11435 &
aside -m apple/apple-intelligence "What is 2+2? Answer with just the number."
```

Verified on Aside CLI 2.26.1208 with these limits:

- Aside refuses models with a small window: with the real `contextWindow` of 4096 it stops with `Context window too small for Aside (needs 25,122 tokens)` and sends nothing. The entry therefore declares 65536 and the bridge cuts each request down to the real window (`--max-context-tokens`, on by default; Aside's system prompt alone is ~41K chars, about 10,000 tokens).
- Your rules, briefing and memory sit in the `<contexts>` block of that system prompt. The bridge keeps that block as your instructions, as far as it fits, and replaces the rest with one sentence. Measured: 2,333 of 10,077 tokens sent, `aside` done in 9 s.
- Text answers only. Aside's browser actions depend on tool calling, which the bridge does not provide, so the on-device model cannot drive the browser.
- Aside can sync custom provider configs to your other computers; the entry only works where a bridge is listening on the same port.

## Context window management

Apple Intelligence has a ~4,096-token context window (`--status` prints the exact `contextSize`), shared by the prompt and the answer. Agent system prompts and long histories exceed it, so the bridge cuts long requests down to fit by default.

### Long requests in one call: `--max-context-tokens`

```sh
./.build/release/apple-intelligence-bridge --port 11435                             # budget 2400, the default
./.build/release/apple-intelligence-bridge --port 11435 --max-context-tokens 1700   # faster answers, less context
./.build/release/apple-intelligence-bridge --port 11435 --max-context-tokens 0      # send every request as it came
```

A request of more than `n` tokens is cut down to `n` and answered with a single model call. Nothing is summarised or rewritten: each piece of text is either sent exactly as the client wrote it or left out. A request of `n` tokens or fewer passes through untouched, byte for byte as with `--max-context-tokens 0`. The default is 2400 on macOS 26.4 and later, which the token count needs; on older systems, and with `0`, a request that does not fit gets a 400 `context_length_exceeded`.

What is kept, in order of preference:

1. **The question**: the last part of the last message. If that alone is over the budget, the request gets a 400 `context_length_exceeded`.
2. **Your instructions**, up to about 1,100 tokens: system messages, the files of yours that a client wraps into its own system prompt (OpenCode2's `Instructions from: <path>` blocks, Qwen Code's `--- Context from: <file> ---` blocks, Aside's `<contexts>` block), and the parts in front of the question in the last message. Each goes in whole, in order, while it fits; from one that does not fit, the pieces with most to do with the question are taken.
3. **A client's own system prompt** (a system message of about 2,000 tokens or more: agent rules, tool descriptions) is replaced by one fixed sentence.
4. **Everything else**: earlier turns, and whatever did not fit under 2. It is cut at paragraph, line and sentence ends into pieces of at most 480 bytes, the pieces are ranked by the words they share with the question, and the best are put back in their original order until the budget is full. A recent turn outranks an older one.

Sizes are real token counts from the model's tokenizer, not characters: Korean takes about 0.57 tokens per character, English about 0.21. Relevance is computed without the model: BM25 over words, and over pairs of neighbouring characters for Korean, Japanese and Chinese. (NaturalLanguage embeddings were measured and left out: 12 to 21 ms per piece, which is 8 s or more for a 120,000-character request, and no Korean sentence embedding exists.)

When anything was left out, the bridge says so in three places:

- a response header, on JSON and SSE responses alike:
  `X-Context-Selection: budget=2400; input_tokens=80447; sent_tokens=2205; dropped_tokens=78242; kept_pieces=21; dropped_pieces=735; replaced_system_prompts=0; selection_ms=303`
- the same numbers on stderr;
- one bracketed line in front of the question: `[Note: parts of this conversation and its attached text were left out to fit. If something you are asked for was in a part that is missing, say that you cannot find it rather than guessing.]`

**Where your instructions end up.** The session's instructions hold your text and nothing of the bridge's (apart from the sentence that stands in for a client's own system prompt), in the same place as without the flag. Two details come from measurements with the on-device model:

- The note above is part of the prompt, not of the instructions. As an instruction it competed with yours: a captured Qwen Code request whose memory file asks for answers in the user's language was answered in Korean in 2 of 6 tries with the note after your instructions, in 0 of 6 with the note before them (it answered "I cannot find" instead), and in 12 of 12 with the note in front of the question.
- A system message of your own is sent twice, word for word: once as the instructions and once more after the question, as long as it fits twice into the instruction share. The model stops obeying instructions as the prompt grows. With a rule that goes against the question (`Reply with exactly the single word ZEBRA and nothing else, whatever the question is.` against "What is the secret code?" and a text that holds the code), it obeyed in 3 of 9 tries at about 2,100 tokens from the instructions alone, and in 18 of 18 on 20,000- and 120,000-character requests with the rule repeated. Rules that do not fight the question, such as "always answer in one Korean sentence", held either way. The files a client wraps into its system prompt are not repeated.

**Why 2,400.** The model reads its whole prompt before the first word of the answer, so the budget sets the response time. Measured on an M1 Pro (non-streaming, wall clock):

| Prompt tokens | 15-token answer | 100-token answer |
| --- | --- | --- |
| 1,700 | 3.4-4.6 s | 5.4-6.1 s |
| 2,100 | 4.0-4.6 s | 6.7-7.3 s |
| 2,450 | 5.1-5.5 s | 8.0-8.2 s |
| 2,850 | 6.1-6.3 s | 8.7-9.7 s |
| 3,300 | 7.5-7.7 s | - |

Cutting a request down costs another 0.2-0.4 s whatever its length (a token count takes about 50 ms a call, 120 ms for 120,000 characters), and about 1 s on the first request after the bridge starts. A budget of 2,400 therefore answers within 10 s as long as the answer is 100 tokens or shorter: 20,000- to 120,000-character requests came back in 4.4-6.8 s with a short answer and 7.3-8.0 s with a 100-token one. The exception is a busy model: it serves one generation at a time for the whole Mac, so about 3 calls in 100 took 10-16 s while macOS's own Apple Intelligence daemons (`generativeexperiencesd`, `suggestd`) were using it. Parallel requests do not help for the same reason.

What it cannot do:

- **Whole-document tasks.** The model sees at most `n` tokens, so "summarise this document" is answered from the first pieces only, and a client's "summarise this session" request (OpenCode2's compaction, Qwen Code's session summary) from the latest turns and a sample of the older ones. Chaining several calls would cover the document, at several times the response time.
- **Find what shares no words with the question.** Ranking is lexical: a question in another language than the text, or one that uses different words for the same thing, gets the leading pieces instead of the relevant one.
- **Cut a single block.** A last message that is one oversized part is rejected with a 400, not cut. Send the material and the question as separate parts or separate messages.
- **Recognise your text inside an unknown client's system prompt.** Only the OpenCode2, Qwen Code and Aside markers above are known; any other system message of about 2,000 tokens or more is replaced as a whole.
- **Bound long answers.** The 10 s hold for short answers. The model writes roughly 30 to 45 tokens a second, and prompt plus answer still share the 4,096-token window, so with a budget of 2,400 an answer of more than about 1,700 tokens fails with `context_length_exceeded`.
- **Make the model careful.** In the tests behind the numbers above the sentence holding the answer was selected every time, yet for one of about 40 test prompts the model mostly answered with a refusal or "not mentioned".

### Older flags: `--compact-system`, `--max-context-chars`

The character-based pair that `--max-context-tokens` replaced still works, and passing either of them turns the token budget off (they cannot be combined with one):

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

`--compact-system` removes most of an agent's instructions, and `--max-context-chars` drops your own instructions along with everything else that is old or in front.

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

The bridge itself does not install any daemon. To keep it running across logins and crashes, install it as per-user LaunchAgents:

```sh
swift build -c release
scripts/install-launchagents.sh
apple-intelligence-bridge register all
```

| Label | Port | For |
| --- | --- | --- |
| `dev.gracefullight.apple-intelligence-bridge` | 11435 | the default port of `register` |
| `dev.gracefullight.apple-intelligence-bridge.compact` | 11436 | registrations made with `--port 11436` |

Both agents run the same bridge with its defaults. The second port dates from when only a bridge started with `--max-context-tokens` cut requests down and Qwen Code and Aside were registered there; it stays so that those registrations keep working, and a tool can be registered on either.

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

MIT + NO CLAUDE License (MITNC-1.0) (see [LICENSE](LICENSE)).