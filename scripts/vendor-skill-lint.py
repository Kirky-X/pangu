#!/usr/bin/env python3
"""Check or update the offline skill-lint snapshot, one skill at a time."""

from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
VENDORED = "scripts/skill_lint.py"
SKILL_NAME = re.compile(r"[a-z][a-z0-9-]{0,63}")
SHA256 = re.compile(r"[0-9a-f]{64}")


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def read_regular(path: Path) -> tuple[bytes, os.stat_result]:
    before = path.lstat()
    if not stat.S_ISREG(before.st_mode):
        raise ValueError(f"not a regular file (symlinks are not allowed): {path}")
    descriptor = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    with os.fdopen(descriptor, "rb") as handle:
        opened = os.fstat(handle.fileno())
        if (opened.st_dev, opened.st_ino) != (before.st_dev, before.st_ino):
            raise ValueError(f"file changed while opening: {path}")
        data = handle.read()
    after = path.lstat()
    if fingerprint(before) != fingerprint(after):
        raise ValueError(f"file changed while reading: {path}")
    return data, before


def fingerprint(info: os.stat_result) -> tuple[int, ...]:
    return (info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def load_snapshot() -> tuple[dict, bytes]:
    manifest, _ = read_regular(HERE / "skill-lint-vendors.json")
    spec = json.loads(manifest)
    fields = {"schema", "version", "sha256", "replace_from", "skills"}
    if (
        not isinstance(spec, dict)
        or spec.keys() != fields
        or type(spec["schema"]) is not int
        or spec["schema"] != 1
    ):
        raise ValueError("invalid vendor manifest schema")
    if not isinstance(spec["version"], str) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){2}", spec["version"]):
        raise ValueError("invalid snapshot version")
    for key, pattern, min_length in (("replace_from", SHA256, 0), ("skills", SKILL_NAME, 1)):
        values = spec[key]
        if (
            not isinstance(values, list)
            or len(values) < min_length
            or not all(isinstance(value, str) and pattern.fullmatch(value) for value in values)
            or len(values) != len(set(values))
        ):
            raise ValueError(f"invalid {key} list in vendor manifest")
    sha = spec["sha256"]
    if not isinstance(sha, str) or not SHA256.fullmatch(sha) or sha in spec["replace_from"]:
        raise ValueError("invalid snapshot SHA-256")
    data, _ = read_regular(HERE / "skill_lint.py")
    if digest(data) != sha:
        raise ValueError("canonical skill_lint.py does not match the pinned snapshot SHA-256")
    return spec, data


def require_real_directory(path: Path) -> None:
    if not stat.S_ISDIR(path.lstat().st_mode):
        raise ValueError(f"not a real directory (symlinks are not allowed): {path}")


def git(repo: Path, *args: str, data: bytes | None = None) -> bytes:
    env = os.environ.copy()
    # A caller's Git environment must not silently select another repo or index.
    for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
                 "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                 "GIT_NAMESPACE", "GIT_PREFIX"):
        env.pop(name, None)
    env.update(GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0", GIT_OPTIONAL_LOCKS="0")
    result = subprocess.run(
        ["git", "--no-optional-locks", "-C", str(repo), *args],
        input=data,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        check=False,
    )
    if result.returncode:
        raise ValueError(f"cannot verify a clean tracked copy with Git ({args[0]})")
    return result.stdout.rstrip(b"\r\n")


def require_committed(repo: Path, current: bytes, info: os.stat_result) -> None:
    if Path(os.fsdecode(git(repo, "rev-parse", "--show-toplevel"))).resolve() != repo:
        raise ValueError("target must be its own Git working tree")
    current_object = git(repo, "hash-object", "--no-filters", "--stdin", data=current)
    mode = b"100755" if info.st_mode & stat.S_IXUSR else b"100644"
    name = os.fsencode(VENDORED)
    index = git(repo, "ls-files", "--stage", "--", VENDORED)
    head = git(repo, "ls-tree", "HEAD", "--", VENDORED)
    # Raw object IDs avoid Git clean filters and also detect staged-only edits.
    if (
        index != mode + b" " + current_object + b" 0\t" + name
        or head != mode + b" blob " + current_object + b"\t" + name
    ):
        raise ValueError("local changes, staged changes, or an untracked target; not overwriting")


def replace_snapshot(path: Path, old: bytes, info: os.stat_result, source: bytes) -> None:
    scratch = None
    try:
        with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".skill-lint-", delete=False) as handle:
            scratch = Path(handle.name)
            handle.write(source)
            os.fchmod(handle.fileno(), stat.S_IMODE(info.st_mode))
        current, current_info = read_regular(path)
        if current != old or fingerprint(current_info) != fingerprint(info):
            raise ValueError("target changed during sync; not overwriting")
        os.replace(scratch, path)
    finally:
        if scratch is not None:
            scratch.unlink(missing_ok=True)


def sync_one(root: Path, name: str, spec: dict, source: bytes, action: str) -> bool:
    repo = root / name
    path = repo / VENDORED
    try:
        require_real_directory(repo)
        require_real_directory(path.parent)
        old, info = read_regular(path)
        if old == source:
            print(f"OK {name}")
            return True
        old_sha = digest(old)
        if old_sha not in spec["replace_from"]:
            raise ValueError(f"unrecognized old SHA-256 {old_sha}; not overwriting")
        require_committed(repo, old, info)
        if action == "apply":
            replace_snapshot(path, old, info, source)
            print(f"UPDATED {name}: {old_sha[:12]} -> {spec['sha256'][:12]}")
            return True
        print(f"UPDATE AVAILABLE {name}: {old_sha[:12]} -> {spec['sha256'][:12]}")
        if action == "diff":
            diff = difflib.diff_bytes(
                difflib.unified_diff, old.splitlines(keepends=True), source.splitlines(keepends=True),
                os.fsencode(name + "/" + VENDORED), b"pangu/" + os.fsencode(VENDORED),
            )
            print(b"".join(diff).decode("utf-8", errors="replace"), end="")
        return False
    except (OSError, ValueError) as error:
        print(f"BLOCKED {name}: {error}")
        return False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--skills-root", required=True, type=Path, help="Directory containing the independent skill repositories")
    parser.add_argument("--skill", help="Select one skill from the snapshot manifest")
    actions = parser.add_mutually_exclusive_group()
    for action, help_text in (
        ("check", "Compare installed bytes without writing (default)"),
        ("diff", "Also show the diff of a permitted, clean older snapshot"),
        ("apply", "Update exactly one clean, tracked copy; requires --skill"),
    ):
        actions.add_argument(f"--{action}", dest="action", action="store_const", const=action, help=help_text)
    parser.set_defaults(action="check")
    args = parser.parse_args()
    if args.action == "apply" and not args.skill:
        parser.error("--apply requires --skill")
    try:
        spec, source = load_snapshot()
        require_real_directory(args.skills_root)
        root = args.skills_root.resolve(strict=True)
    except (ValueError, OSError) as error:
        parser.error(str(error))
    if args.skill and args.skill not in spec["skills"]:
        parser.error(f"skill not in the vendor manifest: {args.skill}")
    skills = [args.skill] if args.skill else spec["skills"]
    print(f"skill-lint {spec['version']} ({spec['sha256']}): {args.action}")
    results = [sync_one(root, name, spec, source, args.action) for name in skills]
    print(f"{sum(results)}/{len(results)} in sync")
    return 0 if all(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
