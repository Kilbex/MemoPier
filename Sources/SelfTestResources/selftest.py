#!/usr/bin/env python3
"""Isolated, loopback-only production hook qualification. No model is contacted."""

from __future__ import annotations

import argparse
import hashlib
import json
import shlex
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.dont_write_bytecode = True
from isolation import environment, store_counts  # noqa: E402
from terminal import exercise, terminal_command  # noqa: E402
from transport import FixtureServer, execute_claude_lifecycle  # noqa: E402

EVENTS = ("SessionStart", "UserPromptSubmit", "PreCompact", "Stop", "SessionEnd")


def run(vendor, cli, hook, real_home):
    before = store_counts(real_home)
    executable = shutil.which(vendor)
    if executable is None:
        return {"vendor": vendor, "passed": False, "failed": ["CLI absent"]}
    with tempfile.TemporaryDirectory(prefix="memopier-selftest-") as temporary:
        directory = Path(temporary).resolve()
        env = environment(directory)
        home = Path(env["HOME"])
        data = directory / "data"
        workspace = directory / "workspace"
        workspace.mkdir()
        env.update(
            MEMOPIER_HOME=str(home),
            MEMOPIER_DATA=str(data),
            MEMOPIER_SELFTEST=str(directory),
        )
        subprocess.run(["git", "init", "-q", str(workspace)], env=env, check=True)
        subprocess.run(
            [
                "git",
                "-C",
                str(workspace),
                "-c",
                "user.name=Fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "commit",
                "--allow-empty",
                "-qm",
                "fixture",
            ],
            env=env,
            check=True,
        )
        binaries = home / ".local/bin"
        binaries.mkdir(parents=True)
        for source in (cli, hook):
            shutil.copy2(source, binaries / source.name)
        bundle_name = "MemoPier_MemoPierKit.bundle"
        bundle = next(
            (
                candidate
                for candidate in (
                    cli.parent / bundle_name,
                    cli.parent.parent / "Resources" / bundle_name,
                    cli.parent.parent / "share" / "memopier" / bundle_name,
                )
                if candidate.is_dir()
            ),
            None,
        )
        if bundle is None:
            raise FileNotFoundError(f"{bundle_name} not found beside {cli}")
        shutil.copytree(bundle, binaries / bundle_name)
        installed = binaries / "memopier"

        def command(*args):
            result = subprocess.run(
                [str(installed), *map(str, args)],
                env=env,
                cwd=workspace,
                capture_output=True,
                text=True,
                timeout=30,
            )
            if result.returncode:
                raise RuntimeError("MemoPier fixture command failed: " + str(args[0]))
            return result.stdout

        runtime_source_hash = command("--version").strip().split("source=", 1)[-1]
        command(
            "remember",
            "MEMOPIER_SELFTEST_NOTE: Always preserve source evidence.",
            "--workspace",
            workspace,
        )
        memory = home / ".claude/projects/selftest/memory"
        memory.mkdir(parents=True)
        note = memory / "lesson.md"
        note.write_text(
            "---\ntype: project\ndescription: Self-test source evidence\n---\nMEMOPIER_SELFTEST_FILE_CONTENT\n"
        )
        command("import", "--map", str(memory) + "=" + str(workspace))
        observer = Path(__file__).with_name("hook_observer.py")
        hook_command = [
            sys.executable,
            "-B",
            str(observer),
            str(binaries / "memopier-hook"),
            vendor,
        ]
        server = FixtureServer(vendor)
        server.tool_command = "cat " + shlex.quote(str(note))
        server.tool_marker = "MEMOPIER_SELFTEST_FILE_CONTENT"
        server.claude_tool = "Read"
        server.claude_input = {"file_path": str(note)}
        expected_file = directory / "expected-context.txt"
        server.expected_context_file = expected_file
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        base = f"http://127.0.0.1:{server.server_port}"
        prompt = "Read the self-test source file named in the notes, then finish. You must preserve SELFTEST_CHECKPOINT_CONSTRAINT."

        def receipts():
            rows = []
            for file in (data / "events").glob("*.jsonl"):
                for line in file.read_bytes().split(b"\n")[:-1]:
                    try:
                        rows.append(json.loads(line))
                    except ValueError:
                        pass
            return list({r["id"]: r for r in rows}.values())

        def update_payload(_phase):
            pass  # Production PreCompact creates the checkpoint from the real transcript.

        try:
            if vendor == "codex":
                arguments = terminal_command(workspace, hook_command, base, True)
                # Darwin refuses a different nested exec-tool policy. The
                # enclosing OS fence still restricts writes to the fixture
                # and network access to loopback for every child process.
                arguments[arguments.index("--sandbox") + 1] = "danger-full-access"
                result = exercise(
                    arguments,
                    directory,
                    workspace,
                    server,
                    first_prompt=prompt,
                    receipts_reader=receipts,
                    update_payload=update_payload,
                    environment_overrides=env,
                )
            else:
                env.update(
                    ANTHROPIC_BASE_URL=base, ANTHROPIC_API_KEY="memopier-local-fixture"
                )
                settings = {
                    "autoMemoryEnabled": False,
                    "hooks": {
                        event: [
                            {
                                "hooks": [
                                    {
                                        "type": "command",
                                        "command": shlex.join(hook_command),
                                        "timeout": 4,
                                    }
                                ]
                            }
                        ]
                        for event in EVENTS
                    },
                }
                arguments = [
                    executable,
                    "-p",
                    prompt,
                    "--output-format",
                    "json",
                    "--strict-mcp-config",
                    "--mcp-config",
                    '{"mcpServers":{}}',
                    "--tools",
                    "Read",
                    "--allowedTools",
                    "Read",
                    "--add-dir",
                    str(memory),
                    "--permission-mode",
                    "dontAsk",
                    "--settings",
                    json.dumps(settings),
                ]
                result = execute_claude_lifecycle(
                    arguments,
                    workspace,
                    env,
                    server,
                    directory / "unused",
                    first_prompt=prompt,
                    update_payload=update_payload,
                )
        finally:
            server.shutdown()
            server.server_close()
            worker.join(timeout=2)
        # Drain the detached writer before deleting its home. Contention is a
        # retryable exit, not permission to leave a process using removed files.
        for attempt in range(100):
            drained = subprocess.run(
                [str(installed), "build"],
                env=env,
                cwd=workspace,
                capture_output=True,
                timeout=30,
            )
            if drained.returncode == 0:
                break
            if drained.returncode != 3:
                raise RuntimeError("Detached builder failed during self-test cleanup")
            time.sleep(0.05)
        else:
            raise RuntimeError(
                "Detached builder did not finish during self-test cleanup"
            )
        observations = []
        if (directory / "observations.jsonl").exists():
            observations = [
                json.loads(line)
                for line in (directory / "observations.jsonl").read_text().splitlines()
            ]
        received = receipts()
        observed = {row.get("event") for row in observations}
        failed = ["missing event " + event for event in EVENTS if event not in observed]
        failed += [
            "missing input field " + field
            for row in observations
            for field in row["missing_fields"]
        ]
        if (
            result.get("exit_code") != 0
            or result.get("error")
            or result.get("timed_out")
        ):
            failed.append("CLI lifecycle failed")
        if not any(r.get("full_context_present") for r in server.requests):
            failed.append("6000-character additionalContext did not arrive")
        if not any(r.get("tool_result_present") for r in server.requests):
            failed.append(
                "source file named in the payload was not readable through the CLI"
            )
        if not any(
            any(i.startswith("checkpoint_") for i in r.get("delivered", []))
            for r in received
        ):
            failed.append("checkpoint not delivered after PreCompact")
        if any(r.get("error") for r in received):
            failed.append("production hook reported an error")
        version = subprocess.run(
            [executable, "--version"],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
        ).stdout.strip()
        features = {}
        if vendor == "codex":
            raw = subprocess.run(
                [executable, "features", "list"],
                env=env,
                capture_output=True,
                text=True,
                timeout=10,
            ).stdout
            for line in raw.splitlines():
                fields = line.split()
                if fields and fields[0] in (
                    "hooks",
                    "memories",
                    "external_agent_memory_import",
                ):
                    features[fields[0]] = {
                        "stage": " ".join(fields[1:-1]),
                        "enabled": fields[-1] == "true",
                    }
        after = store_counts(real_home)
        if before != after:
            failed.append("real vendor store counts changed")
        return {
            "vendor": vendor,
            "version": version,
            "passed": not failed,
            "failed": sorted(set(failed)),
            "events": sorted(observed),
            "features": features,
            "model_calls": 0,
            "loopback_requests": len(server.requests),
            "store_counts_before": before,
            "store_counts_after": after,
            "hook_sha256": hashlib.sha256(hook.read_bytes()).hexdigest(),
            "runtime_source_hash": runtime_source_hash,
            "measured_at": time.time(),
            "evidence_level": "isolated_live_cli_loopback",
            "context_characters": 6000,
            "sandbox": "OS fence: fixture writes and loopback network only; synthetic tool requests",
            "source_file_read": any(
                r.get("tool_result_present") for r in server.requests
            ),
            "diagnostic": result.get("error"),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--vendor", choices=("claude", "codex"), required=True)
    parser.add_argument("--cli", type=Path, required=True)
    parser.add_argument("--hook", type=Path, required=True)
    parser.add_argument("--home", type=Path, required=True)
    parser.add_argument("--expected-version")
    args = parser.parse_args()
    before = None
    try:
        before = store_counts(args.home)
        result = run(
            args.vendor, args.cli.resolve(), args.hook.resolve(), args.home.resolve()
        )
    except (
        OSError,
        RuntimeError,
        subprocess.SubprocessError,
        ValueError,
        sqlite3.Error,
    ) as error:
        try:
            hook_sha256 = (
                hashlib.sha256(args.hook.read_bytes()).hexdigest()
                if args.hook.is_file()
                else None
            )
        except OSError:
            hook_sha256 = None
        try:
            after = store_counts(args.home)
        except (OSError, RuntimeError, sqlite3.Error):
            after = None
        result = {
            "vendor": args.vendor,
            "version": args.expected_version,
            "passed": False,
            "failed": [type(error).__name__ + ": " + str(error)],
            "model_calls": 0,
            "hook_sha256": hook_sha256,
            "measured_at": time.time(),
            "store_counts_after": after,
        }
    result.setdefault("store_counts_before", before)
    print(json.dumps(result))
    return 0 if result["passed"] else 2


if __name__ == "__main__":
    sys.exit(main())
