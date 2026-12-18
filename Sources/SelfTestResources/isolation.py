"""Shared isolation for every live vendor probe; no inherited credentials."""

from __future__ import annotations

import os
import json
import sqlite3
import shutil
import tempfile
from contextlib import closing
from pathlib import Path


def environment(directory: Path) -> dict[str, str]:
    home = directory.resolve() / "vendor-home"
    home.mkdir(parents=True, exist_ok=True)
    for name in (".codex", ".claude", "tmp"):
        (home / name).mkdir(exist_ok=True)
    result = {
        key: os.environ[key]
        for key in ("PATH", "USER", "LOGNAME", "LANG", "SHELL")
        if key in os.environ
    }
    result.update(
        HOME=str(home),
        CODEX_HOME=str(home / ".codex"),
        CLAUDE_CONFIG_DIR=str(home / ".claude"),
        TMPDIR=str(home / "tmp"),
        XDG_CONFIG_HOME=str(home / ".config"),
        NO_COLOR="1",
        DISABLE_AUTOUPDATER="1",
        DISABLE_TELEMETRY="1",
        DISABLE_ERROR_REPORTING="1",
        CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
        PYTHONDONTWRITEBYTECODE="1",
    )
    root = directory.resolve()
    outer = os.environ.get("MEMOPIER_PROBE_ROOT")
    if outer and root.is_relative_to(Path(outer).resolve()):
        # macOS permits reapplying an identical sandbox, but refuses replacing
        # it with a nested directory policy. Keep the enclosing rehearsal fence.
        root = Path(outer).resolve()
    result["MEMOPIER_PROBE_ROOT"] = str(root)
    return result


def fenced(command, env, *, allow_remote=False):
    """The OS fence, not URL overrides, guarantees zero remote model requests."""
    root = env.get("MEMOPIER_PROBE_ROOT")
    if not root or not Path("/usr/bin/sandbox-exec").is_file():
        raise RuntimeError(
            "Live qualification requires a temporary home and sandbox-exec"
        )
    profile = (
        "(version 1)(allow default)(deny file-write*)(deny network*)"
        "(allow file-write* (subpath " + json.dumps(root) + ")"
        ' (literal "/dev/null") (literal "/dev/tty") (literal "/dev/ptmx") (regex #"^/dev/ttys[0-9]+$"))'
        + (
            "(allow network-outbound)"
            if allow_remote
            else '(allow network-outbound (remote ip "localhost:*"))'
        )
        + '(allow network-inbound (local ip "localhost:*"))'
    )
    return ["/usr/bin/sandbox-exec", "-p", profile, *command]


def authorized_model_environment(directory, vendor, home):
    """For explicitly approved paid replays only; never used by loopback checks."""
    result = environment(directory)
    relative = ".codex/auth.json" if vendor == "codex" else ".claude/.credentials.json"
    source, target = home / relative, Path(result["HOME"]) / relative
    if source.is_file():
        shutil.copyfile(source, target)
        target.chmod(0o600)
    keys = (
        ("OPENAI_API_KEY",)
        if vendor == "codex"
        else ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN")
    )
    for key in keys:
        if key in os.environ:
            result[key] = os.environ[key]
    return result


def store_counts(home: Path) -> dict:
    projects = home / ".claude/projects"
    folders = sum(p.is_dir() for p in projects.iterdir()) if projects.is_dir() else 0
    db = home / ".codex/state_5.sqlite"
    count = 0
    if db.exists():
        # Opening a WAL database can create a shared-memory sidecar even with
        # mode=ro. Snapshot its files instead, and never open the real database.
        for attempt in range(3):
            with tempfile.TemporaryDirectory(
                prefix="memopier-store-count-"
            ) as temporary:
                files = [p for p in (db, Path(str(db) + "-wal")) if p.is_file()]
                before = [(p.stat().st_size, p.stat().st_mtime_ns) for p in files]
                for source in files:
                    shutil.copyfile(source, Path(temporary) / source.name)
                after = [(p.stat().st_size, p.stat().st_mtime_ns) for p in files]
                if before != after:
                    continue
                with closing(
                    sqlite3.connect(str(Path(temporary) / db.name), timeout=2)
                ) as connection:
                    connection.execute("PRAGMA query_only=ON")
                    count = connection.execute(
                        "SELECT count(*) FROM threads"
                    ).fetchone()[0]
                break
        else:
            raise RuntimeError(
                "Vendor database changed during all three count snapshots"
            )
    return {"codex_threads": count, "claude_project_folders": folders}
