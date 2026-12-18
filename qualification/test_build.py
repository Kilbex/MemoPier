"""Build provenance must reproduce committed inputs, not editor debris."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch


class BuildProvenanceTests(unittest.TestCase):
    def test_flat_and_nested_bundles_enforce_the_same_allowlist(self):
        root = Path(__file__).resolve().parents[1]
        with patch.object(sys, "path", [str(root / "tools"), *sys.path]):
            from runtime_bundle import FOLDERS, inventory, prepare, verify

        expected = inventory(root)
        for layout in (".", "Contents/Resources"):
            with self.subTest(layout=layout), tempfile.TemporaryDirectory() as temp:
                bundle = Path(temp) / "MemoPier_MemoPierKit.bundle"
                resources = bundle / layout
                for folder in FOLDERS:
                    shutil.copytree(root / "Sources" / folder, resources / folder)
                metadata = prepare(root, bundle, standalone=True)
                self.assertEqual(json.loads((resources / "build-info.json").read_text()), metadata)
                extra = resources / "extra.txt"
                extra.write_text("unexpected")
                with self.assertRaisesRegex(ValueError, "allowlist mismatch"):
                    verify(bundle, expected, metadata)
                extra.unlink()
                (resources / "RuleResources/secret-rules.json").write_text("[]")
                with self.assertRaisesRegex(ValueError, "Unexpected runtime resource"):
                    verify(bundle, expected, metadata)

    def test_source_archive_and_bottle_are_self_contained(self):
        tools = Path(__file__).resolve().parents[1] / "tools"
        with patch.object(sys, "path", [str(tools), *sys.path]):
            from package_release import archive, checksum, homebrew, stage_source
            from runtime_bundle import build_version, identity

        with tempfile.TemporaryDirectory(prefix="mp-release-") as temp:
            root = Path(temp)
            version = "0.4.0-rc.1"
            source = root / f"memopier-{version}-source"
            stage_source(source, version)
            receipt = json.loads((source / "release-metadata.json").read_text())
            self.assertEqual(build_version(source), version)
            self.assertEqual(identity(source, standalone=True)["sourceHash"], receipt["sourceHash"])
            self.assertFalse((source / ".git").exists())
            self.assertFalse((source / "qualification/receipts").exists())
            self.assertEqual(len(list((source / "qualification/fixtures/work-notes").glob("*.txt"))), 5)
            source_archive = root / (source.name + ".tar.gz")
            archive(source, source_archive)

            binary = root / "payload"
            (binary / "libexec").mkdir(parents=True)
            (binary / "bin").mkdir()
            for name in ("memopier", "memopier-writer"):
                (binary / "libexec" / name).write_text("fixture")
                (binary / "bin" / name).symlink_to("../libexec/" + name)
            homebrew(binary, root, version, "example/MemoPier", source_archive)
            formula = (root / "memopier.rb").read_text()
            bottle = root / f"memopier-{version}.all.bottle.tar.gz"
            self.assertIn("example/MemoPier/releases/download/v" + version, formula)
            self.assertIn(checksum(source_archive), formula)
            self.assertIn(checksum(bottle), formula)
            self.assertNotRegex(formula, r"@[A-Z0-9_]+@")
            with tarfile.open(bottle) as package:
                self.assertTrue(all(not m.uname and not m.gname and m.uid == m.gid == 0 for m in package))
                keg = f"memopier/{version}"
                self.assertEqual(package.getmember(keg + "/bin/memopier").linkname, "../libexec/memopier")
                self.assertNotIn(b"bottle do", package.extractfile(keg + "/.brew/memopier.rb").read())

    def test_standalone_source_receipt_never_overrides_herdway_git_checks(self):
        tools = Path(__file__).resolve().parents[1] / "tools"
        with patch.object(sys, "path", [str(tools), *sys.path]):
            from runtime_bundle import build_version, identity
            from source_hash import source_hash

        with tempfile.TemporaryDirectory(prefix="memopier-source-") as tmp:
            root = Path(tmp)
            (root / "tools").mkdir()
            (root / "Sources/MemoPierKit").mkdir(parents=True)
            (root / "Package.swift").write_text("test package\n")
            for filename in ("prepare-build.py", "source_hash.py", "runtime_bundle.py"):
                shutil.copy(tools / filename, root / "tools")
            prepare = [sys.executable, "-B", str(root / "tools/prepare-build.py")]
            digest = source_hash(root)
            version = "0.4.0-rc.1"
            subprocess.run([*prepare, "--version", version], check=True)
            subprocess.run(prepare, check=True)
            self.assertEqual(build_version(root), version)
            self.assertEqual(source_hash(root), digest)
            bad_version = subprocess.run([*prepare, "--version", "01.0.0"], capture_output=True)
            self.assertNotEqual(bad_version.returncode, 0)
            pinned = dict(sourceHash=digest, commit="1" * 40, sourceDirty=False)
            manifest = root / "release-metadata.json"
            manifest.write_text(json.dumps(dict(format=1, version=version, **pinned)))
            self.assertEqual(identity(root, standalone=True), pinned)
            self.assertEqual(identity(root), dict(sourceHash=digest, commit=None, sourceDirty=True))
            (root / "Sources/Change.swift").write_text("new input\n")
            subprocess.run(prepare, check=True)
            with self.assertRaisesRegex(ValueError, "release metadata"):
                identity(root, standalone=True)

    def test_hash_ignores_git_ignored_files_and_includes_source_changes(self):
        script = Path(__file__).resolve().parent.parent / "tools/source_hash.py"
        with tempfile.TemporaryDirectory(prefix="memopier-build-provenance-") as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            (root / ".gitignore").write_text(".DS_Store\n")
            (root / "Sources").mkdir()
            (root / "Package.swift").write_text("fixture package\n")
            source = root / "Sources/Main.swift"
            source.write_text("initial source\n")
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)

            def digest():
                return subprocess.check_output(
                    [sys.executable, str(script), "--root", str(root)], text=True
                ).strip()

            original = digest()
            (root / "Sources/.DS_Store").write_bytes(b"finder metadata")
            self.assertEqual(digest(), original)
            source.write_text("changed source\n")
            self.assertNotEqual(digest(), original)
            source.write_text("initial source\n")
            (root / "Sources/New.swift").write_text("untracked source\n")
            self.assertNotEqual(digest(), original)

    def test_check_hygiene_excludes_unstaged_deleted_tracked_files(self):
        import importlib.util

        script = Path(__file__).resolve().parents[1] / "tools/check-hygiene.py"
        spec = importlib.util.spec_from_file_location("check_hygiene", script)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with tempfile.TemporaryDirectory(prefix="memopier-hygiene-") as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            (root / "old.txt").write_text("hello\n")
            (root / "keep.txt").write_text("world\n")
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            subprocess.run(
                ["git", "-C", str(root), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "init"],
                check=True,
            )
            (root / "old.txt").rename(root / "new.txt")
            with patch.object(module, "ROOT", root):
                files = module.public_files()
            self.assertIn(root / "keep.txt", files)
            self.assertIn(root / "new.txt", files)
            self.assertNotIn(root / "old.txt", files)
