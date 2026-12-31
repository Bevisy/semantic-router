"""Offline macOS acceptance test. Supply a built router and opt in to each real CLI.

python3 client_integration.py --router /path/to/router --claude --pi
"""

import argparse
import http.client
import json
import os
import secrets
import signal
import socket
import subprocess
import tempfile
import threading
import time
from contextlib import ExitStack, closing, contextmanager, suppress
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HOST = "127.0.0.1"
PROMPT = "desktop-loopback-probe"
STATE_LIMIT = 4096


def responses(model):
    base = {
        "id": "resp_1",
        "object": "response",
        "model": model,
        "created_at": 1780000000,
    }
    message = {"id": "msg_1", "type": "message", "role": "assistant"}
    text = {"type": "output_text", "text": "CODEX_OK", "annotations": []}
    item = dict(message, status="completed", content=[text])
    opened = dict(base, status="in_progress", output=[])
    yield {"type": "response.created", "response": opened}
    added = dict(message, status="in_progress", content=[])
    yield {"type": "response.output_item.added", "output_index": 0, "item": added}
    index = {"output_index": 0, "item_id": message["id"], "content_index": 0}
    yield dict(type="response.content_part.added", **index, part=dict(text, text=""))
    yield dict(type="response.output_text.delta", **index, delta=text["text"])
    yield dict(type="response.output_text.done", **index, text=text["text"])
    yield dict(type="response.content_part.done", **index, part=text)
    yield {"type": "response.output_item.done", "output_index": 0, "item": item}
    usage = {"input_tokens": 3, "output_tokens": 2, "total_tokens": 5}
    done = dict(base, status="completed", output=[item], usage=usage)
    yield {"type": "response.completed", "response": done}


def messages(model):
    start = {
        "id": "msg_2",
        "type": "message",
        "role": "assistant",
        "model": model,
        "content": [],
        "stop_reason": None,
        "usage": {"input_tokens": 3, "output_tokens": 0},
    }
    yield {"type": "message_start", "message": start}
    yield {
        "type": "content_block_start",
        "index": 0,
        "content_block": {"type": "text", "text": ""},
    }
    delta = {"type": "text_delta", "text": "CLAUDE_OK"}
    yield {"type": "content_block_delta", "index": 0, "delta": delta}
    yield {"type": "content_block_stop", "index": 0}
    stop = {"stop_reason": "end_turn", "stop_sequence": None}
    yield {"type": "message_delta", "delta": stop, "usage": {"output_tokens": 2}}
    yield {"type": "message_stop"}


def chat(model):
    for delta in [{"role": "assistant", "content": "PI_OK"}, {}]:
        yield {
            "id": "chatcmpl-1",
            "object": "chat.completion.chunk",
            "created": 1780000000,
            "model": model,
            "choices": [
                {"index": 0, "delta": delta, "finish_reason": None if delta else "stop"}
            ],
        }


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_json(self, data):
        body = json.dumps(data).encode()
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def classify(self, request, authorized):
        state = request["state"]
        private = "private system message" in state
        bounded = bool(state) and len(state.encode()) <= STATE_LIMIT
        self.server.calls.append(("decision", authorized and bounded and not private))
        if state == "offline":
            self.send_error(HTTPStatus.SERVICE_UNAVAILABLE)
            return
        choice = "advanced" if state.startswith("hard") else "standard"
        self.send_json(
            {
                "model": request["model"],
                "answers": {
                    name: {
                        "type": "choice",
                        "choice": choice,
                        "confidence": 0.95,
                        "probabilities": {
                            k: 0.95 if k == choice else 0.05 for k in q["criteria"]
                        },
                    }
                    for name, q in request["questions"].items()
                },
                "usage": {"input_tokens": 5, "output_tokens": 1},
            }
        )

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        request = json.loads(raw)
        path = self.path.partition("?")[0]
        # Retain only routing metadata and pass/fail flags, never credentials.
        bearer = self.headers.get_all("Authorization", [])
        api_key = self.headers.get_all("X-Api-Key", [])
        key = self.server.key
        leak = key in str(self.headers) or key.encode() in raw or key in self.path
        if path == "/v1/systemone":
            self.classify(
                request, bearer == ["Bearer decision-only"] and not api_key and not leak
            )
            return
        if path == "/v1/responses":
            auth_ok = bearer == ["Bearer responses-only"] and not api_key
            handler = responses
        elif path == "/v1/messages":
            auth_ok = api_key == ["messages-only"] and not bearer
            handler = messages
        elif path == "/v1/chat/completions":
            auth_ok = bearer == ["Bearer chat-only"] and not api_key
            handler = chat
        else:
            self.server.calls.append("unexpected provider path")
            self.send_error(404)
            return
        if not auth_ok or leak:
            self.server.calls.append(
                "incorrect provider credentials or gateway key leak"
            )
        elif not request.get("stream") and handler is chat:
            self.server.calls.append((path, request["model"]))
            self.send_json(
                {
                    "id": "chatcmpl-test",
                    "object": "chat.completion",
                    "model": request["model"],
                    "choices": [
                        {
                            "index": 0,
                            "finish_reason": "stop",
                            "message": {"role": "assistant", "content": "OK"},
                        }
                    ],
                }
            )
            return
        elif request.get("stream") is not True or PROMPT.encode() not in raw:
            self.server.calls.append("missing prompt or streaming flag")
        else:
            self.server.calls.append((path, request["model"]))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for sequence, part in enumerate(handler(request["model"])):
            if handler is responses:
                part["sequence_number"] = sequence
            if handler is not chat:
                self.wfile.write(f"event: {part['type']}\n".encode())
            self.wfile.write(f"data: {json.dumps(part)}\n\n".encode())
        if handler is chat:
            self.wfile.write(b"data: [DONE]\n\n")


def sandbox(port, server=False):
    # Only permit the designated loopback destination, including for child processes.
    profile = f"""(version 1) (allow default)
        (deny network*) (allow network-outbound (remote ip "localhost:{port}"))
        (deny process-exec (literal "/usr/bin/security"))
        (deny mach-lookup (global-name "com.apple.mDNSResponder")
                          (global-name "com.apple.securityd")
                          (global-name "com.apple.securityd.xpc"))"""
    if server:
        profile += '(allow network-inbound network-bind (local ip "localhost:*"))'
    return ["/usr/bin/sandbox-exec", "-p", profile]


def prepare(root, provider, env):
    tests = Path(__file__).resolve().parent
    sources = tests.parent / "Sources"
    helper = root / "prepare"
    flags = [
        "-swift-version",
        "5",
        "-parse-as-library",
        "-target",
        "arm64-apple-macos14.0",
    ]
    files = ["Types.swift", "RouterConfig.swift", "AgentBridge.swift"]
    command = ["swiftc", *flags, *files, tests / "ClientIntegration.swift"]
    subprocess.run([*command, "-o", helper], cwd=sources, check=True)
    state = root / "state"
    state.mkdir(mode=0o700)
    key = state / "gateway.key"
    key.write_text(provider.key)
    key.chmod(0o600)
    with ExitStack() as stack:
        ports = []
        for _ in range(4):
            sock = stack.enter_context(socket.socket())
            sock.bind((HOST, 0))
            ports.append(sock.getsockname()[1])
        keys = subprocess.check_output(
            [helper, str(provider.server_port), *map(str, ports), *provider.clients],
            cwd=root,
            env=env,
        )
    return ports, json.loads(keys)


def status(port, path):
    conn = http.client.HTTPConnection(HOST, port, timeout=1)
    try:
        conn.request("GET", path)
        return conn.getresponse().status
    except (OSError, http.client.HTTPException):
        return None
    finally:
        conn.close()


@contextmanager
def gateway(router, root, provider, env):
    (port, _, _, metrics), keys = prepare(root, provider, env)
    flags = f"--gateway standalone --metrics-bind {HOST} --metrics-port {metrics}"
    command = sandbox(provider.server_port, server=True)
    command.extend([router, *flags.split(), "--config", "config.yaml"])
    settings = dict(
        env,
        **keys,
        VLLM_SR_CONFIG_BASE_DIR=str(root),
        SR_LOG_LEVEL="error",
        VSR_DESKTOP_GATEWAY_KEY=provider.key,
        VLLM_SR_DASHBOARD_RECIPE_TOKEN=secrets.token_hex(32),
    )
    with subprocess.Popen(
        command, cwd=root, env=settings, stdout=subprocess.DEVNULL
    ) as proc:
        try:
            deadline = time.monotonic() + 20
            while status(port, "/ready") != HTTPStatus.OK:
                if proc.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("Router failed to start")
                time.sleep(0.1)
            if status(port, "/v1/models") != HTTPStatus.UNAUTHORIZED:
                raise AssertionError("Gateway must reject unauthenticated requests")
            yield port
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=6)
            except subprocess.TimeoutExpired:
                proc.kill()


def routing(port, provider):
    path = "/v1/chat/completions"
    for prompt, expected in [
        ("simple", "fixture/pi"),
        ("hard " + "x" * 5000, "fixture/advanced"),
        ("offline", "fixture/pi"),
    ]:
        provider.calls.clear()
        body = json.dumps(
            {
                "model": "vsr/desktop",
                "messages": [
                    {"role": "system", "content": "private system message"},
                    {"role": "user", "content": prompt},
                ],
            }
        )
        headers = {
            "Content-Type": "application/json",
            "Authorization": "Bearer " + provider.key,
        }
        with closing(http.client.HTTPConnection(HOST, port, timeout=20)) as conn:
            conn.request("POST", path, body, headers)
            result = conn.getresponse()
            if result.status != HTTPStatus.OK or json.load(result)["model"] != expected:
                raise AssertionError(
                    f"Unexpected response for {expected}: {result.status}"
                )
        if provider.calls != [
            ("decision", True),
            (path, expected),
        ]:
            raise AssertionError(
                f"Unexpected decision and delivery: {provider.calls!r}"
            )
    print(
        "PASS automatic routing, state limit, credential isolation and offline fallback"
    )


def clients(args, root):
    if args.codex:
        command = [
            "codex",
            "exec",
            "--profile",
            "vsr-desktop",
            "--strict-config",
            "--ephemeral",
            "--sandbox",
            "read-only",
            "--skip-git-repo-check",
            "--ignore-rules",
            "--disable",
            "hooks",
            "--disable",
            "plugins",
            "--disable",
            "shell_snapshot",
            "-c",
            "analytics.enabled=false",
            "-c",
            "check_for_update_on_startup=false",
        ]
        yield command, ("/v1/responses", "fixture/code"), "CODEX_OK"
    if args.claude:
        flags = ["--bare", "--print", "--strict-mcp-config", "--no-session-persistence"]
        command = [root / "state/claude-vsr", *flags, "--tools", ""]
        command.extend(["--system-prompt", "Respond with a single token."])
        yield command, ("/v1/messages", "fixture/assistant"), "CLAUDE_OK"
    if args.pi:
        command = [
            root / "state/pi-vsr",
            "--offline",
            "--no-extensions",
            "--no-skills",
            "--no-mcp",
            "--no-session",
            "--no-context-files",
            "--no-approve",
            "--no-tools",
            "-p",
        ]
        yield command, ("/v1/chat/completions", "fixture/pi"), "PI_OK"


def probe(command, workspace, env, provider, expected, output):
    provider.calls.clear()
    with subprocess.Popen(
        [*command, PROMPT],
        env=env,
        cwd=workspace,
        text=True,
        start_new_session=True,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    ) as cli:
        try:
            reply, errors = cli.communicate(timeout=35)
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            # The npm Codex launcher has its own native child.
            with suppress(ProcessLookupError):
                os.killpg(cli.pid, signal.SIGKILL)
            raise
    if cli.returncode or reply.strip() != output or provider.calls != [expected]:
        raise AssertionError(
            f"Expected {output} from {expected}, observed {provider.calls!r}, "
            f"exit {cli.returncode}, output {reply!r}\n{errors}"
        )
    print("PASS", output, *expected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--router", type=Path, required=True)
    parser.add_argument("--codex", action="store_true")
    parser.add_argument("--claude", action="store_true")
    parser.add_argument("--pi", action="store_true")
    args = parser.parse_args()
    selected = [
        f"--{name}" for name in ("codex", "claude", "pi") if getattr(args, name)
    ]

    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        workspace = root / "work"
        workspace.mkdir()
        (root / "tmp").mkdir()
        env = {
            "HOME": str(root),
            "CFFIXED_USER_HOME": str(root),
            "TMPDIR": str(root / "tmp"),
            "PATH": "/usr/bin:/bin",
        }
        provider = stack.enter_context(ThreadingHTTPServer((HOST, 0), Provider))
        provider.calls = []
        provider.clients = selected
        provider.key = secrets.token_hex(32)
        threading.Thread(target=provider.serve_forever, daemon=True).start()
        stack.callback(provider.shutdown)
        port = stack.enter_context(gateway(args.router.resolve(), root, provider, env))
        routing(port, provider)
        # Do not inherit any account, client, proxy, hook or provider settings.
        client = dict(
            env,
            PATH=os.environ["PATH"],
            CODEX_HOME=str(root / ".codex"),
            CLAUDE_CONFIG_DIR=str(root / ".claude"),
            DISABLE_TELEMETRY="1",
            DISABLE_AUTOUPDATER="1",
            CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
        )
        for command, expected, output in clients(args, root):
            probe(
                sandbox(port) + command, workspace, client, provider, expected, output
            )


if __name__ == "__main__":
    main()
