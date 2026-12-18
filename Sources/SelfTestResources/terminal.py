#!/usr/bin/env python3
"""Qualify the installed Codex terminal client's compact/clear lifecycle.

Uses a new PTY, scratch repository and scripted loopback transport, never the
desktop app or its running daemon. Only synthetic markers and event receipts
are retained. Terminal contents are discarded. Global settings are not edited.
"""

from __future__ import annotations

import errno
import fcntl
import json
import os
import pty
import select
import signal
import struct
import subprocess
import termios
import time

from collections.abc import Callable

from pathlib import Path
from typing import Any

from transport import MARKER
from isolation import fenced
from transport import (
    LIFECYCLE_MARKERS,
    FixtureServer,
    codex_command,
    environment,
)


def terminal_command(
    workspace: Path,
    hook: list[str],
    base_url: str,
    vetted_hook_bypass: bool,
    daemon: bool = False,
) -> list[str]:
    command = codex_command(workspace, hook, base_url, False)
    command = command[: command.index("exec")]
    if daemon:
        command.remove("--no-daemon")
    command += [
        "-c",
        "projects={" + json.dumps(str(workspace)) + '={trust_level="trusted"}}',
        "--no-alt-screen",
        "--sandbox",
        "read-only",
        "-C",
        str(workspace),
    ]
    if vetted_hook_bypass:
        command.append("--dangerously-bypass-hook-trust")
    return command


def exercise(
    command: list[str],
    directory: Path,
    workspace: Path,
    server: FixtureServer,
    first_prompt: str = "Run printf MEMOPIER_TOOL_PROBE once, then finish.",
    receipts_reader=None,
    update_payload=None,
    environment_overrides=None,
) -> dict[str, Any]:
    env = environment(directory)
    env.update(environment_overrides or {})
    env["TERM"] = "xterm-256color"
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    try:
        process = subprocess.Popen(
            fenced(command, env),
            cwd=workspace,
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            start_new_session=True,
        )
    except Exception:
        os.close(master)
        raise
    finally:
        os.close(slave)
    screen = bytearray()
    milestones: list[str] = []

    def receipts() -> list[dict[str, Any]]:
        if receipts_reader is not None:
            return receipts_reader()
        file = directory / "events.jsonl"
        if not file.exists():
            return []
        # A concurrent hook may still be writing its last line.
        complete_lines = file.read_bytes().split(b"\n")[:-1]
        return [json.loads(line) for line in complete_lines if line]

    def wait(predicate: Callable[[], bool], label: str) -> None:
        deadline = time.monotonic() + 40
        while time.monotonic() < deadline:
            if predicate():
                milestones.append(label)
                return
            if process.poll() is not None:
                raise RuntimeError(f"Codex exited before {label}")
            readable, _, _ = select.select([master], [], [], 0.1)
            if not readable:
                continue
            try:
                data = os.read(master, 65536)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                process.wait(timeout=2)
                if predicate():
                    milestones.append(label)
                    return
                raise RuntimeError(f"Codex terminal closed before {label}") from error
            query = screen[-3:] + data
            screen.extend(data)
            if len(screen) > 2_000_000:
                raise RuntimeError("Terminal output exceeded qualification bound")
            if b"\x1b[6n" in query:
                os.write(master, b"\x1b[1;1R")
        raise TimeoutError(f"Codex did not reach {label} within 40 seconds")

    def send(text: str) -> None:
        os.write(master, text.encode())
        # Separate Enter from the composer's fast-paste detection window.
        time.sleep(0.15)
        os.write(master, b"\r")

    def new_payload(phase: str) -> None:
        if update_payload is not None:
            update_payload(phase)
            return
        file = directory / "payload.json"
        payload = json.loads(file.read_text())
        payload["contexts"]["SessionStart"] = (
            MARKER + ":SessionStart\n" + LIFECYCLE_MARKERS[phase]
        )
        file.write_text(json.dumps(payload))

    error = None
    timed_out = False
    try:
        # Thread creation and SessionStart can be deferred until the first turn.
        wait(lambda: b"state=idle:app=codex" in screen, "terminal_ready")
        send(first_prompt)
        wait(lambda: any(r["event"] == "Stop" for r in receipts()), "first_turn")
        new_payload("after_compact")
        send("/compact")
        wait(lambda: b"Context compacted" in screen, "compact_finished")
        server.phase = "after_compact"
        send("Run printf MEMOPIER_TOOL_PROBE once after compact, then finish.")
        wait(
            lambda: sum(r["event"] == "Stop" for r in receipts()) >= 2,
            "turn_after_compact",
        )
        new_payload("after_clear")
        clear_offset = len(screen)
        send("/clear")
        wait(
            lambda: (
                b"\x1b[2J" in screen[clear_offset:]
                or b"\x1b[3J" in screen[clear_offset:]
                or any(r.get("source") == "clear" for r in receipts())
            ),
            "terminal_cleared",
        )
        server.phase = "after_clear"
        send("Run printf MEMOPIER_TOOL_PROBE once after clear, then finish.")
        wait(
            lambda: sum(r["event"] == "Stop" for r in receipts()) >= 3,
            "turn_after_clear",
        )
        send("/exit")
        wait(lambda: process.poll() is not None, "normal_exit")
    except (
        OSError,
        RuntimeError,
        TimeoutError,
        subprocess.TimeoutExpired,
    ) as exception:
        error = str(exception)
        timed_out = isinstance(exception, (TimeoutError, subprocess.TimeoutExpired))
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=3)
        os.close(master)
    return {
        "exit_code": process.returncode,
        "error": error,
        "timed_out": timed_out,
        "terminal_milestones": milestones,
        "receipts": receipts(),
    }
