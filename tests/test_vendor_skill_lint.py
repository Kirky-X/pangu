"""Offline integration tests for the skill-lint vendor tool."""

import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
TOOL = "vendor-skill-lint.py"
MANIFEST = "skill-lint-vendors.json"
LINTER = "skill_lint.py"
OLD = b"# previous reviewed snapshot\n"
NEW = b"# next reviewed snapshot\n"
EDIT = b"# keep my changes\n"


def digest(content):
    return hashlib.sha256(content).hexdigest()


class VendorSkillLintTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        self.root = base / "skills"
        self.root.mkdir()
        self.scripts = base / "maintenance" / "scripts"
        self.scripts.mkdir(parents=True)
        shutil.copyfile(SCRIPTS / TOOL, self.scripts / TOOL)
        self.snapshot()

    def snapshot(self, source=NEW, skills=("flutter-dev", "hap-dev"), expected=None, replace_from=(OLD,)):
        (self.scripts / LINTER).write_bytes(source)
        (self.scripts / MANIFEST).write_text(json.dumps({
            "schema": 1,
            "version": "1.1.0",
            "sha256": expected or digest(source),
            "replace_from": [digest(content) for content in replace_from],
            "skills": list(skills),
        }), encoding="utf-8")

    def run_vendor(self, *args):
        return subprocess.run(
            [sys.executable, "-B", str(self.scripts / TOOL), "--skills-root", str(self.root), *args],
            text=True,
            encoding="utf-8",
            capture_output=True,
            check=False,
        )

    def git(self, repo, *args):
        env = os.environ.copy()
        env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull)
        subprocess.run(
            ["git", "-C", str(repo), "-c", "core.hooksPath=" + os.devnull,
             "-c", "user.name=Vendor Test", "-c", "user.email=vendor-test@example.invalid", *args],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
        )

    def fixture(self, name="flutter-dev", data=OLD, tracked=True):
        repo = self.root / name
        path = repo / "scripts" / LINTER
        path.parent.mkdir(parents=True)
        path.write_bytes(data)
        if tracked:
            self.git(repo, "init", "--quiet")
            self.git(repo, "add", "--", str(path.relative_to(repo)))
            self.git(repo, "commit", "--quiet", "-m", "snapshot fixture")
        return repo, path

    def apply(self, name="flutter-dev"):
        return self.run_vendor("--apply", "--skill", name)

    def test_initial_manifest_matches_all_sixteen_but_excludes_maliang(self):
        manifest = json.loads((SCRIPTS / MANIFEST).read_text(encoding="utf-8"))
        source = (SCRIPTS / LINTER).read_bytes()
        self.assertEqual(manifest["sha256"], digest(source))
        self.assertEqual(len(manifest["skills"]), 16)
        self.assertNotIn("maliang", manifest["skills"])
        shutil.copyfile(SCRIPTS / MANIFEST, self.scripts / MANIFEST)
        shutil.copyfile(SCRIPTS / LINTER, self.scripts / LINTER)
        for name in manifest["skills"]:
            self.fixture(name, source, tracked=False)
        _, unrelated = self.fixture("maliang", EDIT, tracked=False)
        result = self.run_vendor()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("16/16 in sync", result.stdout)
        self.assertEqual(unrelated.read_bytes(), EDIT)

    def test_check_and_diff_never_write(self):
        _, path = self.fixture()
        for options in ((), ("--diff",)):
            with self.subTest(options=options):
                result = self.run_vendor("--skill", "flutter-dev", *options)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn("UPDATE AVAILABLE flutter-dev", result.stdout)
                self.assertEqual("+# next reviewed snapshot" in result.stdout, bool(options))
                self.assertEqual(path.read_bytes(), OLD)

    def test_apply_updates_exactly_one_and_preserves_permissions(self):
        repo, path = self.fixture()
        notes = repo / "my-notes"
        notes.write_bytes(EDIT)
        self.git(repo, "add", "--", "my-notes")
        _, other = self.fixture("hap-dev")
        mode = stat.S_IMODE(path.stat().st_mode)
        result = self.apply()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(path.read_bytes(), NEW)
        self.assertEqual(other.read_bytes(), OLD)
        self.assertEqual(notes.read_bytes(), EDIT)
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), mode)
        self.assertEqual(sorted(p.name for p in path.parent.iterdir()), [LINTER])
        self.assertIn("OK flutter-dev", self.apply().stdout)

    def test_apply_cannot_target_all_or_an_unapproved_skill(self):
        _, path = self.fixture()
        _, extra = self.fixture("maliang", EDIT, tracked=False)
        self.assertEqual(self.run_vendor("--apply").returncode, 2)
        self.assertEqual(self.apply("maliang").returncode, 2)
        self.assertEqual(path.read_bytes(), OLD)
        self.assertEqual(extra.read_bytes(), EDIT)

    def test_unknown_hash_is_blocked_even_if_committed(self):
        _, path = self.fixture(data=EDIT)
        result = self.apply()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("unrecognized old SHA-256", result.stdout)
        self.assertEqual(path.read_bytes(), EDIT)

    def test_known_hash_is_blocked_if_working_tree_was_edited(self):
        _, path = self.fixture(data=EDIT)
        path.write_bytes(OLD)
        result = self.apply()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("local changes", result.stdout)
        self.assertEqual(path.read_bytes(), OLD)

    def test_staged_only_change_to_target_is_blocked(self):
        repo, path = self.fixture()
        path.write_bytes(EDIT)
        self.git(repo, "add", "--", str(path.relative_to(repo)))
        path.write_bytes(OLD)
        result = self.apply()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("staged changes", result.stdout)
        self.assertEqual(path.read_bytes(), OLD)

    def test_untracked_target_is_blocked(self):
        repo, path = self.fixture(tracked=False)
        self.git(repo, "init", "--quiet")
        self.git(repo, "commit", "--quiet", "--allow-empty", "-m", "no tracked target")
        result = self.apply()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("untracked target", result.stdout)
        self.assertEqual(path.read_bytes(), OLD)

    def test_symlink_targets_are_blocked(self):
        _, original = self.fixture("hap-dev")
        repo = self.root / "flutter-dev"
        repo.symlink_to(original.parent.parent, target_is_directory=True)
        self.assertEqual(self.apply().returncode, 1)
        repo.unlink()
        (repo / "scripts").mkdir(parents=True)
        link = repo / "scripts" / LINTER
        link.symlink_to(original)
        self.assertEqual(self.apply().returncode, 1)
        self.assertTrue(link.is_symlink())
        self.assertEqual(original.read_bytes(), OLD)

    def test_bad_snapshot_and_unsafe_manifest_block_all_targets(self):
        _, path = self.fixture()
        self.snapshot(expected=digest(EDIT))
        result = self.apply()
        self.assertEqual(result.returncode, 2)
        self.assertIn("pinned snapshot SHA-256", result.stderr)
        self.snapshot(skills=("flutter-dev", "../elsewhere"))
        self.assertEqual(self.apply().returncode, 2)
        self.assertEqual(path.read_bytes(), OLD)

    def test_change_detected_after_preflight_does_not_get_overwritten(self):
        _, path = self.fixture()
        tool = runpy.run_path(str(self.scripts / TOOL))
        old, info = tool["read_regular"](path)
        path.write_bytes(EDIT)
        with self.assertRaisesRegex(ValueError, "changed during sync"):
            tool["replace_snapshot"](path, old, info, NEW)
        self.assertEqual(path.read_bytes(), EDIT)
        self.assertEqual(sorted(p.name for p in path.parent.iterdir()), [LINTER])
