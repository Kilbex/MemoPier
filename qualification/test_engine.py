"""Production binary integration tests; all configuration and stores are fixtures."""

from __future__ import annotations

import json
import base64
import hashlib
import fcntl
import os
import shutil
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CLI = ROOT / ".build/release/memopier"
HOOK = ROOT / ".build/release/memopier-hook"


class EngineFixture:
    def __init__(self, directory: Path, separate_git_dir: bool = False):
        self.directory = directory.resolve()
        self.home = self.directory / "home"
        self.data = self.directory / "data"
        self.repo = self.directory / "repo"
        self.home.mkdir()
        self.repo.mkdir()
        init = ["git", "init", "-q"]
        if separate_git_dir:
            init += ["--separate-git-dir", str(self.directory / "git-metadata")]
        self.env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("CODEX_HOME", "CLAUDE_CONFIG_DIR", "MEMOPIER_DATA")
        }
        self.env["HOME"] = str(self.home)
        self.env["MEMOPIER_HOME"] = str(self.home)
        self.env["MEMOPIER_DATA"] = str(self.data)
        subprocess.run(init + [str(self.repo)], env=self.env, check=True)
        self.cli("build", "--resolve", str(self.repo))
        self.workspace = json.loads((self.data / "payloads/paths.json").read_text())[
            "entries"
        ][0]["workspace"]

    def cli(self, *args, check=True):
        result = subprocess.run(
            [str(CLI), *map(str, args)],
            env=self.env,
            cwd=self.repo,
            capture_output=True,
            timeout=60,
            check=False,
        )
        if check and result.returncode:
            raise AssertionError(
                result.stderr.decode(errors="replace")
                + result.stdout.decode(errors="replace")[-2000:]
            )
        return result

    def build(self, *args):
        for _ in range(40):
            result = self.cli("build", *args, check=False)
            if result.returncode == 0:
                return result
            if result.returncode != 3:
                raise AssertionError(
                    result.stderr.decode(errors="replace")
                    + result.stdout.decode(errors="replace")[-2000:]
                )
            time.sleep(0.05)
        raise AssertionError("Detached builder held build.lock past retry window")

    def hook(self, event="SessionStart", vendor="codex", session="fixture", **fields):
        obj = {
            "hook_event_name": event,
            "session_id": session,
            "cwd": str(self.repo),
            "source": "startup",
        }
        obj.update(fields)
        return subprocess.run(
            [str(HOOK), vendor],
            input=json.dumps(obj).encode(),
            env=self.env,
            capture_output=True,
            timeout=2,
            check=False,
        )

    def receipts(self):
        return [
            json.loads(line)
            for file in sorted((self.data / "events").glob("*.jsonl"))
            for line in file.read_text().splitlines()
        ]


@unittest.skipUnless(CLI.exists() and HOOK.exists(), "build release binaries first")
class EngineTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="memopier-engine-")
        self.addCleanup(self._cleanup_temp)
        self.fixture = EngineFixture(Path(self.temp.name))

    def _cleanup_temp(self):
        lock_file = Path(self.temp.name) / "data" / "build.lock"
        if lock_file.exists():
            try:
                with lock_file.open("rb") as handle:
                    deadline = time.monotonic() + 3.0
                    while time.monotonic() < deadline:
                        try:
                            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                            fcntl.flock(handle, fcntl.LOCK_UN)
                            break
                        except BlockingIOError:
                            time.sleep(0.05)
            except OSError:
                pass
        deadline = time.monotonic() + 3.0
        while True:
            try:
                self.temp.cleanup()
                return
            except OSError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.05)

    def test_delivery_resume_and_retirement(self):
        f = self.fixture
        saved = f.cli(
            "remember", "Keep fixture precision below 0.001", "--workspace", f.repo
        ).stdout.decode()
        record = saved.split()[1].rstrip(".")
        out = f.hook()
        self.assertEqual(out.returncode, 0)
        self.assertIn(b"Keep fixture precision", out.stdout)
        self.assertEqual(f.hook(source="resume").stdout, b"")
        f.cli("retire", record)
        self.assertNotIn(b"Keep fixture precision", f.hook(session="next").stdout)
        explain = json.loads(f.cli("explain", "--session", "fixture").stdout)
        self.assertTrue(any(r["id"] == record for e in explain for r in e["records"]))

    def test_purge_refuses_unrelated_files_before_uninstalling(self):
        f = self.fixture
        f.cli("legacy", "install", "--apply")
        configs = [f.home / ".claude/settings.json", f.home / ".codex/hooks.json"]
        before = [p.read_bytes() for p in configs]
        unrelated = f.data / "owner-document.txt"
        unrelated.write_text("Keep this unrelated document")
        result = f.cli("uninstall", "--purge", "--apply", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(unrelated.read_text(), "Keep this unrelated document")
        self.assertEqual([p.read_bytes() for p in configs], before)

    def test_purge_requires_valid_marker_before_uninstalling(self):
        f = self.fixture
        f.cli("legacy", "install", "--apply")
        configs = [f.home / ".claude/settings.json", f.home / ".codex/hooks.json"]
        before = [p.read_bytes() for p in configs]
        (f.data / ".memopier").write_text("Not a MemoPier ownership marker")
        result = f.cli("uninstall", "--purge", "--apply", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual([p.read_bytes() for p in configs], before)

    def test_purge_removes_only_initialized_private_data(self):
        f = self.fixture
        f.cli("legacy", "install", "--apply")
        keep = f.home / "keep.txt"
        keep.write_text("unrelated home content")
        f.cli("uninstall", "--purge", "--apply")
        self.assertFalse(f.data.exists())
        self.assertEqual(keep.read_text(), "unrelated home content")

    def test_capture_survives_contended_event_log(self):
        f = self.fixture
        f.hook(session="create-day-log")
        day_log = next((f.data / "events").glob("*.jsonl"))
        with day_log.open("ab") as locked:
            fcntl.flock(locked, fcntl.LOCK_EX)
            out = f.hook(
                "UserPromptSubmit",
                session="contended",
                prompt="remember: Keep the contended capture",
            )
        self.assertIn(b"queued", out.stdout)
        self.assertTrue(
            any(
                e.get("captureText") == "Keep the contended capture"
                for e in f.receipts()
            )
        )
        f.build()
        self.assertIn(
            b"Keep the contended capture", f.hook(session="after-contention").stdout
        )

    def test_capture_rejects_invalid_text_after_unicode_cleaning(self):
        f = self.fixture
        for text in ["👩‍👩‍👧‍👦" * 501, "\u2060"]:
            result = f.hook("UserPromptSubmit", prompt="remember: " + text)
            self.assertIn(b"did not save", result.stdout)
            self.assertFalse(any(e.get("captureID") for e in f.receipts()))
            self.assertNotEqual(f.cli("remember", text, check=False).returncode, 0)
        result = f.hook("UserPromptSubmit", prompt="remember: Keep original evidence.")
        self.assertIn(b"queued", result.stdout)
        f.build()
        self.assertIn(b"Keep original evidence", f.hook(session="next").stdout)

    def test_uninstall_preserves_unowned_hook_references(self):
        f = self.fixture
        f.cli("legacy", "install", "--apply")
        config = f.home / ".codex/hooks.json"
        before = config.read_bytes()
        (f.data / "installation/codex.json").unlink()
        result = f.cli("uninstall", "--purge", "--apply", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(config.read_bytes(), before)
        self.assertTrue((f.home / ".local/bin/memopier-hook").is_file())

    def test_uninstall_restores_mode_only_binary_install(self):
        f = self.fixture
        binary = f.home / ".local/bin/memopier"
        binary.parent.mkdir(parents=True)
        shutil.copyfile(CLI, binary)
        binary.chmod(0o600)
        f.cli("legacy", "install", "--apply")
        self.assertEqual(binary.stat().st_mode & 0o777, 0o755)
        f.cli("uninstall", "--apply")
        self.assertEqual(binary.read_bytes(), CLI.read_bytes())
        self.assertEqual(binary.stat().st_mode & 0o777, 0o600)

    def test_install_rejects_redirected_binary_destination(self):
        f = self.fixture
        target = f.home / "unrelated-program"
        target.write_bytes(b"original unrelated executable")
        binary = f.home / ".local/bin/memopier"
        binary.parent.mkdir(parents=True)
        binary.symlink_to(target)
        result = f.cli("legacy", "install", "--apply", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(target.read_bytes(), b"original unrelated executable")
        self.assertTrue(binary.is_symlink())
        self.assertFalse((f.home / ".codex/hooks.json").exists())

    def test_preserved_changed_binary_does_not_block_hook_uninstall(self):
        f = self.fixture
        f.cli("legacy", "install", "--apply")
        binary = f.home / ".local/bin/memopier-hook"
        binary.write_bytes(b"first owner build")
        f.cli("legacy", "install", "--apply")
        entries = [
            json.loads(p.read_text()) for p in (f.data / "journal").glob("*.json")
        ]
        journal = max(
            (
                e
                for e in entries
                if e["reason"] == "Install MemoPier binaries and tokenizer resources"
            ),
            key=lambda e: e["time"],
        )
        binary.write_bytes(b"another owner build")
        self.assertEqual(f.cli("uninstall", "--apply", check=False).returncode, 3)
        f.cli("undo", journal["id"], "--preserve-conflicts")
        f.cli("uninstall", "--apply")
        self.assertEqual(binary.read_bytes(), b"another owner build")
        self.assertFalse((f.home / ".codex/hooks.json").exists())
        f.cli("legacy", "install", "--apply")
        self.assertNotEqual(binary.read_bytes(), b"another owner build")
        f.cli("uninstall", "--apply")
        self.assertEqual(binary.read_bytes(), b"another owner build")

    def test_undoing_older_install_keeps_original_baseline_for_newer_upgrade(self):
        f = self.fixture
        f.cli("legacy", "install", "--apply")
        entries = [
            json.loads(p.read_text()) for p in (f.data / "journal").glob("*.json")
        ]
        first = next(
            e
            for e in entries
            if e["reason"] == "Install MemoPier binaries and tokenizer resources"
        )
        binary = f.home / ".local/bin/memopier-hook"
        change = next(
            c for c in first["changes"] if Path(c["path"]).resolve() == binary.resolve()
        )
        # A synthetic completed upgrade uses the production journal encoding;
        # no modified executable is launched by this recovery test.
        newer = b"fixture build B"
        second = dict(first, id=str(uuid.uuid4()), time=time.time())
        second["changes"] = [
            dict(
                change,
                before=change["after"],
                beforeMode=change["mode"],
                after=base64.b64encode(newer).decode(),
            )
        ]
        second["hashesBefore"] = [
            hashlib.sha256(base64.b64decode(change["after"])).hexdigest()
        ]
        second["hashesAfter"] = [hashlib.sha256(newer).hexdigest()]
        second["sizes"] = [len(newer)]
        binary.write_bytes(newer)
        (f.data / "journal" / f"{second['id']}.json").write_text(json.dumps(second))
        f.cli("undo", first["id"], "--preserve-conflicts")
        f.cli("uninstall", "--apply")
        self.assertFalse(binary.exists())
        self.assertFalse((f.home / ".local/bin/memopier").exists())
        f.cli("uninstall", "--apply")

    def test_hook_fails_open_for_overflowing_payload_counts(self):
        f = self.fixture
        f.cli("remember", "Keep source evidence", "--workspace", f.repo)
        file = f.data / "payloads" / f.workspace / "codex.json"
        original = json.loads(file.read_text())
        for field in ("headingTokens", "moreTokens"):
            payload = dict(original, **{field: 9223372036854775807})
            file.write_text(json.dumps(payload))
            result = f.hook(session=field)
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stdout, b"")
            self.assertEqual(result.stderr, b"")
        payload = json.loads(json.dumps(original))
        payload["sections"][0]["sourceFolderTokens"] = 9223372036854775807
        payload["sections"][0]["sourceFolder"] = "/fixture/notes"
        file.write_text(json.dumps(payload))
        result = f.hook(session="folder-token-overflow")
        self.assertEqual(
            (result.returncode, result.stdout, result.stderr), (0, b"", b"")
        )

    def test_replacement_checkout_cannot_receive_cached_notes(self):
        f = self.fixture
        f.cli("remember", "Private original workspace lesson", "--workspace", f.repo)
        self.assertIn(
            b"Private original workspace lesson", f.hook(session="original").stdout
        )
        shutil.rmtree(f.repo / ".git")
        subprocess.run(["git", "init", "-q", str(f.repo)], check=True)
        self.assertNotIn(
            b"Private original workspace lesson",
            f.hook(session="replaced-before-build").stdout,
        )
        self.assertNotEqual(
            f.cli("build", "--resolve", f.repo, check=False).returncode, 0
        )
        self.assertNotIn(
            b"Private original workspace lesson",
            f.hook(session="replaced-after-build").stdout,
        )

    def test_replacement_git_directory_and_gitfile_cannot_receive_cached_notes(self):
        for replacement_kind in ("directory", "pointer", "objects", "route"):
            with self.subTest(replacement_kind=replacement_kind):
                directory = self.fixture.directory / f"separate-{replacement_kind}"
                directory.mkdir()
                f = EngineFixture(directory, separate_git_dir=True)
                if replacement_kind == "route":
                    route = directory / "git-route"
                    route.symlink_to(
                        directory / "git-metadata", target_is_directory=True
                    )
                    (f.repo / ".git").write_text(f"gitdir: {route}\n")
                    f.cli("identity", "link", "--path", f.repo, "--to", f.workspace)
                marker = b"Private separate Git directory lesson"
                f.cli("remember", marker.decode(), "--workspace", f.repo)
                self.assertIn(marker, f.hook().stdout)
                replacement = directory / "replacement"
                subprocess.run(["git", "init", "-q", str(replacement)], check=True)
                if replacement_kind == "pointer":
                    (f.repo / ".git").write_text(f"gitdir: {replacement / '.git'}\n")
                elif replacement_kind == "objects":
                    objects = directory / "git-metadata/objects"
                    objects.rename(directory / "old-objects")
                    (replacement / ".git/objects").rename(objects)
                elif replacement_kind == "route":
                    route.unlink()
                    route.symlink_to(replacement / ".git", target_is_directory=True)
                else:
                    metadata = directory / "git-metadata"
                    metadata.rename(directory / "old-metadata")
                    (replacement / ".git").rename(metadata)
                self.assertNotIn(marker, f.hook(session="before-build").stdout)
                self.assertNotEqual(
                    f.cli("build", "--resolve", f.repo, check=False).returncode, 0
                )
                self.assertNotIn(marker, f.hook(session="after-build").stdout)

    def test_unpin_preserves_settings_and_exclusions_added_between_pins(self):
        f = self.fixture
        f.cli("rescue", "--workspace", f.repo, "--pin-only", "--apply")
        settings = f.repo / ".claude/settings.local.json"
        value = json.loads(settings.read_text())
        value["permissions"] = {"allow": ["Read"]}
        settings.write_text(json.dumps(value))
        exclude = f.repo / ".git/info/exclude"
        exclude.write_text(exclude.read_text() + "# owner exclusion\nowner-cache/\n")
        f.cli(
            "rescue",
            "--workspace",
            f.repo,
            "--pin-only",
            "--pin-to",
            f.home / ".claude/projects/stable/memory",
            "--apply",
        )
        f.cli("uninstall", "--remove-pins", "--apply")
        self.assertEqual(
            json.loads(settings.read_text()), {"permissions": {"allow": ["Read"]}}
        )
        self.assertIn("# owner exclusion\nowner-cache/\n", exclude.read_text())
        self.assertNotIn("# MemoPier", exclude.read_text())

    def test_doctor_keeps_daily_logs_when_spill_receipts_exist(self):
        f = self.fixture
        f.cli("remember", "Doctor fixture", "--workspace", f.repo)
        f.hook(session="daily-delivery")
        receipt = f.receipts()[-1]
        for index in range(9):
            spill = dict(receipt, id=f"spill-{index}", delivered=[], error=None)
            (f.data / "events" / f"spill-{index}.jsonl").write_text(
                json.dumps(spill) + "\n"
            )
        report = json.loads(f.cli("legacy", "doctor").stdout)
        self.assertTrue(report["last_deliveries"])

    def test_capture_bilingual_secret_and_automation(self):
        f = self.fixture
        for index, (vendor, text) in enumerate(
            (
                ("codex", "记住：测试必须保留源证据"),
                ("claude", "remember: Preserve the fixture evidence"),
            )
        ):
            out = f.hook(
                "UserPromptSubmit", vendor=vendor, session=f"s{index}", prompt=text
            )
            self.assertIn(b"queued", out.stdout)
            f.build()
            other = "claude" if vendor == "codex" else "codex"
            self.assertTrue(f.hook(vendor=other, session=f"receive{index}").stdout)
        before = len([r for r in f.receipts() if r.get("captureID")])
        for prompt, extra in [
            ("remember: password=fixture-secret", {}),
            ("Not a remember: request", {}),
            ("remember: Automated", {"is_automated": True}),
            ("remember: Heartbeat", {"source": "heartbeat"}),
        ]:
            f.hook("UserPromptSubmit", prompt=prompt, **extra)
        self.assertEqual(before, len([r for r in f.receipts() if r.get("captureID")]))
        self.assertNotIn(
            "fixture-secret",
            "".join(p.read_text() for p in (f.data / "events").glob("*.jsonl")),
        )

    def test_capture_survives_missing_payload_and_late_delivery(self):
        f = self.fixture
        (f.data / "payloads" / f.workspace / "codex.json").unlink()
        reply = f.hook(
            "UserPromptSubmit",
            prompt="remember: Retain captures when the cache is unavailable",
        )
        self.assertIn(b"queued", reply.stdout)
        receipt = f.receipts()[-1]
        self.assertIsNotNone(receipt.get("captureID"))
        self.assertFalse(receipt["workspaceDelivered"])
        f.build()
        reply = f.hook("UserPromptSubmit", prompt="Continue with the task")
        self.assertIn(b"Retain captures", reply.stdout)

    def test_fail_open_matrix_and_nested_unknown(self):
        f = self.fixture
        f.cli("remember", "Fixture note", "--workspace", f.repo)
        for raw in (b"", b"{", b"[]", b"null", b"x" * (2 << 20)):
            out = subprocess.run(
                [str(HOOK), "codex"],
                input=raw,
                env=f.env,
                capture_output=True,
                timeout=2,
                check=False,
            )
            self.assertEqual((out.returncode, out.stdout, out.stderr), (0, b"", b""))
        payload = f.data / "payloads" / f.workspace / "codex.json"
        before = payload.read_bytes()
        payload.write_text("bad json")
        self.assertEqual(f.hook().stdout, b"")
        payload.write_bytes(before)
        nested = f.repo / "nested"
        subprocess.run(["git", "init", "-q", str(nested)], check=True)
        self.assertEqual(f.hook(cwd=str(nested)).stdout, b"")
        self.assertEqual(f.receipts()[-1]["error"], "unknown_path")
        f.build()
        shutil.rmtree(f.data / "events")
        (f.data / "events").write_text("not a directory")
        self.assertEqual(f.hook().stdout, b"")
        shutil.rmtree(f.data / "payloads")
        self.assertEqual(f.hook().stdout, b"")

    def test_source_volume_checks_share_the_stat_budget(self):
        f = self.fixture
        file = f.data / "payloads" / f.workspace / "codex.json"
        payload = json.loads(file.read_text())
        payload["sections"] = [
            {
                "id": f"mem_volume_{index}",
                "text": "A fixture note",
                "tokens": 4,
                "source": f"/Volumes/memopier-absent-{index}/note.md",
                "paths": [],
                "kind": "record",
                "nativeCheckouts": [],
            }
            for index in range(60)
        ]
        file.write_text(json.dumps(payload))
        result = f.hook()
        self.assertEqual(result.returncode, 0)
        receipt = f.receipts()[-1]
        self.assertIsNone(receipt.get("error"))
        reasons = list(receipt["withheld"].values())
        self.assertLessEqual(reasons.count("volume not mounted"), 50)
        self.assertIn("validity budget exceeded", reasons)

    def test_stale_paths_unknown_volume_and_payload_budget(self):
        f = self.fixture
        f.cli(
            "remember",
            "Use /Applications/MemoPierMissing.app for fixture builds",
            "--workspace",
            f.repo,
        )
        f.cli(
            "remember",
            "Reference /Volumes/memopier-unmounted/fixture is offline",
            "--workspace",
            f.repo,
        )
        f.cli(
            "remember",
            "Remote root@fixture:/missing/path is unknown",
            "--workspace",
            f.repo,
        )
        for index in range(10):
            f.cli(
                "remember",
                f"规则{index}：" + "必须保留证据不要修改用户配置。" * 12,
                "--workspace",
                f.repo,
            )
        out = f.hook()
        self.assertTrue(out.stdout)
        context = json.loads(out.stdout)["hookSpecificOutput"]["additionalContext"]
        self.assertNotIn("- Use /Applications/MemoPierMissing.app", context)
        self.assertIn(
            'Withheld 1 as stale: "Use /Applications/MemoPierMissing.app', context
        )
        self.assertLessEqual(len(context), 6000)
        self.assertLessEqual(f.receipts()[-1]["tokens"], 2000)
        self.assertIn("path missing", f.receipts()[-1]["withheld"].values())
        self.assertNotIn(
            "path missing",
            [
                reason
                for key, reason in f.receipts()[-1]["withheld"].items()
                if "Remote" in key
            ],
        )

    def test_install_uninstall_exact_bytes_and_installed_resources(self):
        f = self.fixture
        file = f.home / ".codex/hooks.json"
        file.parent.mkdir(parents=True)
        original = b'{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"apex fixture"}]}]}}\n'
        file.write_bytes(original)
        f.cli("legacy", "install", "--apply")
        first = file.read_bytes()
        receipt = json.loads((f.data / "installation/receipt.json").read_text())
        bundle = ROOT / ".build/release/MemoPier_MemoPierKit.bundle"
        receipt_file, = bundle.rglob("build-info.json")
        metadata = json.loads(receipt_file.read_text())
        self.assertEqual(receipt.get("commit"), metadata["commit"])
        self.assertEqual(receipt["sourceDirty"], metadata["sourceDirty"])
        if (ROOT / ".git").exists() or metadata["commit"] is not None:
            self.assertRegex(receipt["commit"], r"^[0-9a-f]{40}$")
        else:
            # A history-free preview cannot claim its own release commit.
            self.assertIs(receipt["sourceDirty"], True)
        self.assertIsInstance(receipt["sourceDirty"], bool)
        self.assertEqual(
            receipt["sourceHash"],
            f.cli("--version").stdout.decode().split("source=")[1].strip(),
        )
        self.assertEqual(set(receipt["binaries"]), {"memopier", "memopier-hook"})
        f.cli("legacy", "install", "--apply")
        self.assertEqual(file.read_bytes(), first)
        self.assertTrue((f.home / ".local/bin/MemoPier_MemoPierKit.bundle").exists())
        f.cli("uninstall", "--apply")
        self.assertEqual(file.read_bytes(), original)
        self.assertFalse((f.home / ".local/bin/memopier").exists())
        self.assertFalse((f.home / ".local/bin/memopier-hook").exists())
        self.assertFalse((f.home / ".local/bin/MemoPier_MemoPierKit.bundle").exists())
        self.assertTrue(f.data.exists())
        f.cli("uninstall", "--apply")

    def test_checkpoint_and_handoff_both_directions(self):
        f = self.fixture
        f.cli("legacy", "install", "--apply")
        for vendor in ("claude", "codex"):
            transcript = f.directory / (vendor + ".jsonl")
            prompt = "Build fixture; must preserve precision ≤ 0.001; 不要删除证据。"
            if vendor == "codex":
                rows = [
                    {
                        "type": "event_msg",
                        "timestamp": "t1",
                        "payload": {"type": "user_message", "message": prompt},
                    },
                    {
                        "type": "event_msg",
                        "timestamp": "t2",
                        "payload": {"type": "turn_aborted"},
                    },
                ]
            else:
                rows = [
                    {"type": "user", "timestamp": "t1", "message": {"content": prompt}},
                    {"type": "system", "timestamp": "t2", "subtype": "interrupted"},
                ]
            transcript.write_text("\n".join(json.dumps(r) for r in rows) + "\n")
            f.hook(
                "PreCompact",
                vendor=vendor,
                session=vendor,
                transcript_path=str(transcript),
            )
            out = f.hook(vendor=vendor, session=vendor, source="compact")
            self.assertIn("precision", out.stdout.decode())
            f.hook(
                "Stop", vendor=vendor, session=vendor, transcript_path=str(transcript)
            )
            # Detached builder can hold store.lock; retry only on the documented conflict.
            for _ in range(40):
                result = f.cli("build", check=False)
                if result.returncode == 0:
                    break
                self.assertEqual(result.returncode, 3)
                time.sleep(0.05)
            other = "codex" if vendor == "claude" else "claude"
            out = f.hook(vendor=other, session="receiving-" + vendor)
            self.assertIn(b"Resume:", out.stdout)
            self.assertIn(b"precision", out.stdout)


if __name__ == "__main__":
    unittest.main()
