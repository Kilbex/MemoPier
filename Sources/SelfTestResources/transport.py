#!/usr/bin/env python3
"""Exercise an installed vendor CLI against a loopback-only scripted transport.

Requires Python 3.11+. This measures the real CLI hook lifecycle, not an AI model
or desktop client. No request bodies, credentials, or transcript text are saved.
Only presence of synthetic markers in subsequent model requests is recorded.
Global settings are not edited; command-line overrides last for this invocation.
"""

from __future__ import annotations

import gzip
import json
import os
import select
import shlex
import shutil
import signal
import subprocess
import tempfile
import time

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

from isolation import environment as environment, fenced

EVENTS = (
    "SessionStart",
    "UserPromptSubmit",
    "PreToolUse",
    "PostToolUse",
    "PreCompact",
    "Stop",
    "SessionEnd",
)
CONTEXT_EVENTS = EVENTS[:4]
MARKER = "MEMOPIER_PHASE0_CONTEXT_7f0a9d"

END_MARKER = "MEMOPIER_CONTEXT_END_8b26f4"
MIDDLE_MARKER = "MEMOPIER_CONTEXT_MIDDLE_39e8ad"
NATIVE_MARKER = "MEMOPIER_NATIVE_PIN_9ac31"
RESUME_MARKER = "MEMOPIER_RESUMED_CONTEXT_d603e1"
LIFECYCLE_MARKERS = {
    "after_compact": "MEMOPIER_COMPACTED_CONTEXT_a981ef",
    "after_clear": "MEMOPIER_CLEARED_CONTEXT_bd2607",
}


class FixtureServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, vendor: str) -> None:
        super().__init__(("127.0.0.1", 0), FixtureHandler)
        self.vendor = vendor
        self.requests: list[dict[str, Any]] = []
        self.auxiliary_paths: list[str] = []
        self.phase = "startup"
        self.expected_context: str | None = None
        self.tool_command = "printf MEMOPIER_TOOL_PROBE"
        self.tool_marker = "MEMOPIER_TOOL_PROBE"
        self.claude_tool = "Bash"
        self.claude_input = None


def contains_full_context(value: Any, expected: str) -> bool:
    """Head-and-tail previews must never be mistaken for a complete payload."""
    if isinstance(value, str):
        return expected in value
    if isinstance(value, list):
        return any(contains_full_context(item, expected) for item in value)
    if isinstance(value, dict):
        return any(contains_full_context(item, expected) for item in value.values())
    return False


class FixtureHandler(BaseHTTPRequestHandler):
    server: FixtureServer

    def log_message(self, *_args: Any) -> None:
        pass

    def respond(self, events: list[dict[str, Any]]) -> None:
        body = "".join(
            f"event: {event['type']}\ndata: {json.dumps(event)}\n\n" for event in events
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        body = b'{"data":[],"models":[]}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self) -> None:
        size = int(self.headers.get("Content-Length", "0"))
        if size > 10_000_000:
            self.send_error(413)
            return
        body = self.rfile.read(size)
        if self.headers.get("Content-Encoding") == "gzip":
            body = gzip.decompress(body)
        request = json.loads(body)
        if not (
            self.path.startswith("/v1/responses")
            or self.path.startswith("/v1/messages")
        ):
            self.server.auxiliary_paths.append(self.path)
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b"{}")
            return
        if "count_tokens" in self.path:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"input_tokens":100}')
            return
        serialized = json.dumps(request)
        expected_file = getattr(self.server, "expected_context_file", None)
        if expected_file is not None and expected_file.exists():
            self.server.expected_context = expected_file.read_text()
        codex_outputs = [
            item.get("output", "")
            for item in request.get("input", [])
            if isinstance(item, dict) and item.get("type") == "function_call_output"
        ]
        claude_outputs = [
            block.get("content", "")
            for message in request.get("messages", [])
            if isinstance(message.get("content"), list)
            for block in message["content"]
            if isinstance(block, dict) and block.get("type") == "tool_result"
        ]
        first = not any(
            item["phase"] == self.server.phase for item in self.server.requests
        )
        self.server.requests.append(
            {
                "phase": self.server.phase,
                "path": self.path,
                "markers": {
                    event: MARKER + ":" + event in serialized
                    for event in CONTEXT_EVENTS
                },
                "end_marker_present": END_MARKER in serialized,
                "middle_marker_present": MIDDLE_MARKER in serialized,
                "full_context_present": contains_full_context(
                    request, self.server.expected_context
                )
                if self.server.expected_context is not None
                else None,
                "native_memory_marker_present": NATIVE_MARKER in serialized,
                "resume_marker_present": RESUME_MARKER in serialized,
                "lifecycle_markers": {
                    phase: marker in serialized
                    for phase, marker in LIFECYCLE_MARKERS.items()
                },
                "tool_result_present": self.server.tool_marker
                in json.dumps(codex_outputs + claude_outputs),
                "tool_names": [tool.get("name") for tool in request.get("tools", [])],
            }
        )
        if self.server.vendor == "codex":
            self.codex_response(request, first)
        else:
            self.claude_response(first)

    def codex_response(self, request: dict[str, Any], first: bool) -> None:
        tools = request.get("tools", [])
        names = [tool.get("name", "") for tool in tools]
        name = next(
            (
                name
                for name in ("exec_command", "shell_command", "shell")
                if name in names
            ),
            None,
        )
        # Codex can send a title/summary request before its tool-enabled turn.
        # Such auxiliary requests must not consume the one tool call per phase.
        first_tool_turn = not any(
            item["phase"] == self.server.phase
            and any(
                tool in ("exec_command", "shell_command", "shell")
                for tool in item["tool_names"]
            )
            for item in self.server.requests[:-1]
        )
        if first_tool_turn and name:
            arguments: dict[str, Any]
            if name == "exec_command":
                arguments = {
                    "cmd": self.server.tool_command,
                    "max_output_tokens": 100,
                }
            elif name == "shell_command":
                arguments = {"command": self.server.tool_command}
            else:
                arguments = {"command": ["/bin/sh", "-c", self.server.tool_command]}
            item = {
                "type": "function_call",
                "id": "fixture-tool",
                "call_id": "fixture-tool",
                "name": name,
                "arguments": json.dumps(arguments),
            }
        else:
            item = {
                "type": "message",
                "id": "fixture-message",
                "role": "assistant",
                "content": [
                    {
                        "type": "output_text",
                        "text": "MemoPier local transport fixture complete.",
                    }
                ],
            }
        self.respond(
            [
                {"type": "response.created", "response": {"id": "fixture-response"}},
                {"type": "response.output_item.done", "item": item},
                {
                    "type": "response.completed",
                    "response": {
                        "id": "fixture-response",
                        "usage": {
                            "input_tokens": 100,
                            "output_tokens": 10,
                            "total_tokens": 110,
                        },
                    },
                },
            ]
        )

    def claude_response(self, first: bool) -> None:
        block = (
            {
                "type": "tool_use",
                "id": "toolu_fixture",
                "name": self.server.claude_tool,
                "input": {},
            }
            if first
            else {"type": "text", "text": ""}
        )
        delta = (
            {
                "type": "input_json_delta",
                "partial_json": json.dumps(
                    self.server.claude_input
                    or {
                        "command": self.server.tool_command,
                        "description": "Read the synthetic qualification evidence",
                    }
                ),
            }
            if first
            else {
                "type": "text_delta",
                "text": "MemoPier local transport fixture complete.",
            }
        )
        self.respond(
            [
                {
                    "type": "message_start",
                    "message": {
                        "id": "msg_fixture",
                        "type": "message",
                        "role": "assistant",
                        "content": [],
                        "model": "claude-sonnet-4-6",
                        "stop_reason": None,
                        "stop_sequence": None,
                        "usage": {"input_tokens": 100, "output_tokens": 1},
                    },
                },
                {"type": "content_block_start", "index": 0, "content_block": block},
                {"type": "content_block_delta", "index": 0, "delta": delta},
                {"type": "content_block_stop", "index": 0},
                {
                    "type": "message_delta",
                    "delta": {
                        "stop_reason": "tool_use" if first else "end_turn",
                        "stop_sequence": None,
                    },
                    "usage": {"output_tokens": 10},
                },
                {"type": "message_stop"},
            ]
        )


def codex_command(
    directory: Path, hook: list[str], base_url: str, vetted_hook_bypass: bool
) -> list[str]:
    overrides = [
        'model_provider="memopier_fixture"',
        'model_providers.memopier_fixture={name="MemoPier loopback fixture",base_url='
        + json.dumps(base_url + "/v1")
        + ',wire_api="responses",requires_openai_auth=false,supports_websockets=false}',
        'model="memopier-fixture"',
        'model_reasoning_effort="low"',
        "analytics.enabled=false",
        "notify=[]",
        "features.memories=false",
        "features.apps=false",
        'web_search="disabled"',
    ]
    for event in EVENTS:
        overrides.append(
            "hooks."
            + event
            + '=[{hooks=[{type="command",command='
            + json.dumps(shlex.join(hook))
            + ",timeout=3}]}]"
        )
    command = [shutil.which("codex") or "codex", "--no-daemon"]
    for override in overrides:
        command.extend(["-c", override])
    command += [
        "exec",
        "--ephemeral",
        "--ignore-user-config",
        "--ignore-rules",
        "--json",
        "--skip-git-repo-check",
        "--sandbox",
        "read-only",
    ]
    if vetted_hook_bypass:
        command.append("--dangerously-bypass-hook-trust")
    return command + [
        "-C",
        str(directory),
        "Run printf MEMOPIER_TOOL_PROBE once, then finish. This is a synthetic local hook test.",
    ]


def execute_vendor(
    command: list[str],
    directory: Path,
    env: dict[str, str],
    *,
    allow_remote: bool = False,
) -> dict[str, Any]:
    process = subprocess.Popen(
        fenced(command, env, allow_remote=allow_remote),
        cwd=directory,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        stdout, stderr = process.communicate(timeout=50)
        timed_out = False
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            stdout, stderr = process.communicate(timeout=3)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            stdout, stderr = process.communicate()
        timed_out = True
    return {
        "exit_code": process.returncode,
        "timed_out": timed_out,
        "stdout": stdout.decode(errors="replace"),
        "stderr": stderr.decode(errors="replace"),
    }


def resume_command(
    vendor: str, command: list[str], initial: dict[str, Any]
) -> list[str]:
    """Resume only the exact synthetic session created by this invocation."""
    if initial["exit_code"] != 0 or initial["timed_out"]:
        raise RuntimeError("Cannot resume an unsuccessful initial fixture session")
    prompt = "Run printf MEMOPIER_TOOL_PROBE once after resume, then finish."
    if vendor == "claude":
        session_id = json.loads(initial["stdout"])["session_id"]
        resumed = command.copy()
        resumed[2] = prompt
        return resumed + ["--resume", session_id]
    events = [json.loads(line) for line in initial["stdout"].splitlines() if line]
    session_ids = [
        event["thread_id"] for event in events if event.get("type") == "thread.started"
    ]
    if len(session_ids) != 1:
        raise RuntimeError("Expected exactly one new synthetic Codex thread")
    # Keep exec's sandbox/cwd options before its resume subcommand.
    return command[:-1] + ["resume", session_ids[0], prompt]


def execute_claude_lifecycle(
    command: list[str],
    directory: Path,
    env: dict[str, str],
    server: FixtureServer,
    payload_file: Path,
    first_prompt: str = "Run printf MEMOPIER_TOOL_PROBE once, then finish.",
    update_payload=None,
) -> dict[str, Any]:
    """Send lifecycle commands only after the preceding turn has finished."""
    arguments = command.copy()
    del arguments[2]  # Initial prompt is delivered through the stream instead.
    arguments[arguments.index("--output-format") + 1] = "stream-json"
    arguments += ["--input-format", "stream-json", "--verbose"]
    events = []
    timed_out = False
    with tempfile.TemporaryFile() as errors:
        process = subprocess.Popen(
            fenced(arguments, env),
            cwd=directory,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=errors,
            start_new_session=True,
        )
        buffer = b""

        def turn(prompt: str) -> None:
            nonlocal buffer
            process.stdin.write(
                json.dumps(
                    {"type": "user", "message": {"role": "user", "content": prompt}}
                ).encode()
                + b"\n"
            )
            process.stdin.flush()
            deadline = time.monotonic() + 40
            while time.monotonic() < deadline:
                while b"\n" in buffer:
                    line, buffer = buffer.split(b"\n", 1)
                    if not line:
                        continue
                    event = json.loads(line)
                    events.append(
                        {
                            key: event[key]
                            for key in ("type", "subtype", "is_error")
                            if key in event
                        }
                    )
                    if event.get("type") == "result":
                        if event.get("is_error"):
                            raise RuntimeError(
                                "Claude lifecycle command returned an error result"
                            )
                        return
                readable, _, _ = select.select(
                    [process.stdout], [], [], max(0, deadline - time.monotonic())
                )
                if readable:
                    chunk = os.read(process.stdout.fileno(), 65536)
                    if not chunk:
                        raise RuntimeError("Claude exited before its lifecycle result")
                    buffer += chunk
                    if len(buffer) > 2_000_000:
                        raise RuntimeError(
                            "Claude lifecycle response exceeded qualification bound"
                        )
            raise TimeoutError("Claude lifecycle turn exceeded 40-second deadline")

        error = None
        try:
            turn(first_prompt)
            if update_payload is not None:
                update_payload("after_compact")
            else:
                payload = json.loads(payload_file.read_text())
                payload["contexts"]["SessionStart"] = (
                    MARKER + ":SessionStart\n" + LIFECYCLE_MARKERS["after_compact"]
                )
                payload_file.write_text(json.dumps(payload))
            turn("/compact")
            server.phase = "after_compact"
            turn("Report the memory context available after compaction.")
            if update_payload is not None:
                update_payload("after_clear")
            else:
                payload["contexts"]["SessionStart"] = (
                    MARKER + ":SessionStart\n" + LIFECYCLE_MARKERS["after_clear"]
                )
                payload_file.write_text(json.dumps(payload))
            turn("/clear")
            server.phase = "after_clear"
            turn("Report the memory context available after clear.")
        except (OSError, RuntimeError, TimeoutError, ValueError) as exception:
            error = str(exception)
            timed_out = isinstance(exception, TimeoutError)
        finally:
            try:
                try:
                    process.stdin.close()
                except OSError:
                    pass
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(process.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                    try:
                        process.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        process.wait(timeout=2)
            finally:
                try:
                    process.stdout.close()
                except OSError:
                    pass
        errors.seek(0)
        return {
            "exit_code": process.returncode,
            "timed_out": timed_out,
            "error": error,
            "stream_events": events,
            "stderr": errors.read().decode(errors="replace"),
        }
