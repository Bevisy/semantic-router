# vSR Desktop for macOS

This developer build runs the standalone Go Router and the existing React
Dashboard in a macOS app. It targets Apple silicon and macOS 14 or later.
The native controls are in Chinese. The embedded Dashboard keeps its web UI.

The [Codex plugin](../../src/agent-harness/codex/README.md) uses hooks to check
commands and tool output. Desktop serves model requests through a local gateway.
An agent opts in by using its own profile or launcher. The two integrations can
work independently.

## Build and run

Use a checkout with the Xcode command line tools, a recent Swift compiler, Go
1.25 or later with cgo, Node.js 22.12 or later, npm and uv. The script prepares
the CLI environment with uv if `src/vllm-sr/.venv` is missing.

```sh
dashboard/desktop/Scripts/build.sh
open "dashboard/desktop/build/vSR Desktop.app"
```

The app is signed locally with an ad hoc signature. It has no Developer ID
signature or notarization. Keep it on the build machine. To iterate on Swift
while reusing the existing Go binaries, React bundle, WebAssembly compiler
and recipes, quit the app and run the following command.

```sh
dashboard/desktop/Scripts/build.sh "dashboard/desktop/build/vSR Desktop.app/Contents/Resources"
```

Build from source again after changing either Go service, the frontend,
the WebAssembly compiler or recipes. The desktop stack needs neither Colima
nor local model weights.

## First request

1. Choose **添加服务商**. Enter the API base URL and protocol, or choose **填入预设**.
   The presets include the hosted vSR generation service, Magpie, vLLM, Ollama
   and compatible entries from the repository's model catalog.
2. Set an API key if required. **获取模型** reads the provider's models endpoint.
   You can also paste model IDs separated by commas or newlines. **测试连接**
   sends a short request to the selected model and may incur provider charges.
   Changing the host, port or base path requires a new key for an authenticated
   endpoint. Desktop never transfers the previous key to the new address.
3. Choose **保存**, then **启动网关**. The first available model becomes the
   default. Open **Playground**, select `vsr/desktop` and send a message.
   Return to **概览** to see which model handled the request.
4. Open the menu bar icon or use **窗口 → 状态栏面板**. Select a fixed model,
   **跟随默认模型** or **智能路由** for each client. The ellipsis menu controls
   whether the menu bar shows just the icon, routing mode or default model.
   Closing the window leaves the gateway running. Quitting stops both services.

For a local Magpie installation the preset uses `http://127.0.0.1:3425/v1`.
Adjust the port and enter a gateway key if that installation requires one.
Selecting Magpie as an upstream keeps its own provider configuration in place.
To route directly to an external provider, enter its base URL and key instead.
Only loopback URLs may use HTTP. HTTPS generation endpoints require DNS names.

## Hosted decisions

In **智能路由**, enter a key for `https://app.vllm-sr.ai/v1/systemone` and
select two distinct model targets. **测试决策** sends a canned Git question.
**保存分级** makes the pair available for individual clients.
**保存并设为默认** also enables it for the default route and clients following it.

For an automatic route, the Router sends up to 4,096 bytes of the current user
input to `vllm-sr/mobius-1`. Treat this text as data shared with the hosted
service. Identical classification requests can reuse a cached decision for
up to ten minutes, even across clients. An advanced decision selects the advanced
model. An unknown result, error or timeout falls back to the standard model.
When the Router reports a failed decision, **最近路由** marks that request
**回退到标准**. Hover over the label for the reason. An HTTP error appears
separately if the request also failed.

A recognized tool continuation can reuse the previous decision. Fixed routes
skip the decision service. The generation provider still receives the inference
request, including applicable conversation history and tools.

The official `vllm-sr/auto` preset is a generation endpoint. Configure its key
separately from the decision key. Generation errors, including HTTP 429, reach
the client. Desktop does not retry a potentially billable generation on a
second provider.

## Client isolation

Use **客户端** to create just the entries you want. The Router publishes stable
aliases. A model change takes effect on subsequent requests. An upstream must
support the tools, context size and streaming behavior required by the client.

| Client | Alias | Start after enabling |
| --- | --- | --- |
| OpenAI-compatible application | `vsr/desktop` | Use `http://127.0.0.1:8899/v1` and the local gateway key |
| Claude Code | `vsr/claude` | `"$HOME/Library/Application Support/vSR Desktop/claude-vsr"` |
| Pi | `vsr/pi` | `"$HOME/Library/Application Support/vSR Desktop/pi-vsr"` |
| Codex | `vsr/codex` | `codex --profile vsr-desktop` |

Claude Code skips project and user settings for this launcher. Pi uses a
separate agent directory. Removing its launcher preserves Pi-created files.
The optional Codex profile is `vsr-desktop.config.toml` in the app process's
`CODEX_HOME`, defaulting to `~/.codex`. A modified file is never overwritten
or removed. An existing Codex session continues with its original settings.
Clients may apply fallback metadata to unfamiliar model aliases, so check
model limits before relying on long contexts.

## Local data and troubleshooting

Desktop writes settings, generated canonical v0.5 configuration and helper
logs to `~/Library/Application Support/vSR Desktop`. Treat logs as private.
It stores upstream credentials in the macOS Keychain and passes them only
to the Router helper at startup. The client key is the owner-only file
`gateway.key`. The generated configuration references environment variables.
Editing that file manually can conflict with updates. Use the native controls.

The services listen on `127.0.0.1`. Ports 8899, 18891, 18892 and 18893 serve
inference, management, Dashboard and metrics respectively. A conflict prevents
startup. Desktop leaves the existing listener alone. The Dashboard uses a
temporary authenticated WebKit session. Runtime configuration is read-only
there. Closing the web view discards its browser storage. Replays retain up
to 500 records in memory, with prompt, request body, response body and tool
capture disabled. Restarting the gateway or activating a new routing
configuration can clear those records.

Desktop confirms the active configuration hash after an update. Changing the
set of active keys restarts the helpers. Switch away from an in-use target
before removing it. Disabling the last provider stops the gateway. To remove
credentials, remove providers and clear the decision key after switching to
fixed models. To remove client entries, use **移除入口** before deleting the app.

## Verify

```sh
dashboard/desktop/Scripts/test.sh
dashboard/desktop/Scripts/test.sh --keychain --claude --pi
```

The first command tests the packaged WebAssembly compiler, services, local HTTP
fixtures and a hidden WebKit view. It requires a macOS graphical session,
Node.js and Python 3. The second also exercises temporary Keychain entries and
the named CLIs with isolated homes and loopback-only network access. Claude
Code and Pi read a temporary test file. Two simulated providers serve the
same model ID with different keys. The test checks that each client stays on
the selected provider and keeps the file contents out of the decision request.
An explicit `--codex` adds the real Codex CLI. No hosted keys are needed.

For a separate manual run, set `VSR_DESKTOP_STATE_DIR` to a private, empty
directory and execute the bundle binary directly. This also isolates the
Codex profile directory. Menu bar display preferences use the app's macOS
defaults. Quit the other Desktop instance before using the same ports.
