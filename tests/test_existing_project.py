"""Regression tests for safe bootstrap and existing-project overlays."""

from pathlib import Path
import shutil
import subprocess

import pytest

from _util import make_mock_bin, run_script, strip_ansi


LANGS = ("cpp", "dotnet", "go", "java", "node", "php", "python", "ruby", "rust")


def put(root, name, contents):
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(contents, encoding="utf-8")
    return path


def git(root, *args):
    return subprocess.check_output(
        ["git", "-C", str(root), "-c", "core.hooksPath=/dev/null", *args]
    )


def snapshot(root):
    return {
        path.relative_to(root).as_posix(): path.read_bytes()
        for path in root.rglob("*")
        if ".git" not in path.relative_to(root).parts and path.is_file()
    }


@pytest.mark.parametrize("lang", LANGS)
def test_all_language_entries_report_conflicts_before_writes(tmp_path, lang):
    project = tmp_path / "existing"
    put(project, ".github/workflows/ci.yml", "# owner CI\n")
    put(project, "lefthook.yml", "# owner hooks\n")
    put(project, ".pre-commit-config.yaml", "# owner pre-commit\n")
    before = snapshot(project)

    result = run_script(f"init-{lang}.sh", ["existing", "--templates-only"], cwd=tmp_path)

    assert result.returncode == 1, result.stderr
    for conflict in (".github/workflows/ci.yml", "lefthook.yml", ".pre-commit-config.yaml"):
        assert conflict in strip_ansi(result.stderr)
    assert "预检未通过" in strip_ansi(result.stderr)
    assert snapshot(project) == before
    assert not (project / ".git").exists()


def test_existing_overlay_preserves_index_hook_and_files(tmp_path):
    project = tmp_path
    git(project, "init", "-q")
    git(project, "config", "core.hooksPath", ".my-hooks")
    # The helper sets a no-hook override for its own Git processes only.
    hook = put(project, ".my-hooks/pre-commit", "# owner hook\n")
    hook.chmod(0o755)
    put(project, "pending.txt", "version the owner staged\n")
    git(project, "add", "pending.txt")
    pending = put(project, "pending.txt", "owner also has an unstaged change\n")
    untracked = put(project, "notes.txt", "user literal __PANGU_COV__\n")
    unknown_snippet = put(project, "cargo-profile.snippet.toml", "# unrelated snippet\n")
    gitignore = put(project, ".gitignore", "owner-only/\n")
    codeql = put(project, ".github/workflows/codeql.yml", "# owner CodeQL\n")
    release = put(project, ".github/workflows/release.yml", "# owner release\n")
    before = snapshot(project)
    index = (project / ".git" / "index").read_bytes()
    gitconfig = (project / ".git" / "config").read_bytes()

    mock_dir = make_mock_bin(
        dict.fromkeys(("pre-commit", "lefthook"), 'touch unexpected-hook-install; exit 1')
    )
    try:
        result = run_script(
            "init-cpp.sh",
            ["--templates-only", "--no-codeql", "--no-release", "--cov", "90", "--branch", "legacy/base"],
            cwd=project,
            mock_dir=mock_dir,
        )
    finally:
        shutil.rmtree(mock_dir)

    assert result.returncode == 0, result.stderr
    for original in (hook, pending, untracked, unknown_snippet, gitignore, codeql, release):
        assert original.read_bytes() == before[original.relative_to(project).as_posix()]
    assert git(project, "ls-files", "-z") == b"pending.txt\0"
    assert git(project, "show", ":pending.txt") == b"version the owner staged\n"
    assert (project / ".git" / "index").read_bytes() == index
    assert (project / ".git" / "config").read_bytes() == gitconfig
    assert not (project / "unexpected-hook-install").exists()
    assert not (project / "src").exists()
    ci = (project / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    assert "legacy/base" in ci and "90" in ci and "__PANGU_" not in ci


def test_preflight_protects_staged_deletion(tmp_path):
    git(tmp_path, "init", "-q")
    ci = put(tmp_path, ".github/workflows/ci.yml", "previous CI\n")
    git(tmp_path, "add", str(ci.relative_to(tmp_path)))
    git(tmp_path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "-qm", "fixture")
    git(tmp_path, "rm", "-q", str(ci.relative_to(tmp_path)))
    index = (tmp_path / ".git" / "index").read_bytes()

    result = run_script("init-cpp.sh", ["--templates-only"], cwd=tmp_path)

    assert result.returncode == 1, result.stderr
    assert ".github/workflows/ci.yml" in result.stderr
    assert not ci.exists()
    assert not (tmp_path / ".pangu-meta.yml").exists()
    assert (tmp_path / ".git" / "index").read_bytes() == index


def test_existing_linked_worktree_keeps_its_own_index(tmp_path):
    repo, worktree = tmp_path / "repo", tmp_path / "linked"
    repo.mkdir()
    git(repo, "init", "-q")
    put(repo, "README.md", "original project\n")
    git(repo, "add", "README.md")
    git(repo, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
        "-c", "commit.gpgsign=false", "commit", "-qm", "fixture")
    git(repo, "worktree", "add", "-qb", "existing-test", str(worktree))
    marker = (worktree / ".git").read_bytes()
    put(worktree, "pending.txt", "worktree's staged edit\n")
    git(worktree, "add", "pending.txt")

    result = run_script("init-cpp.sh", ["--templates-only"], cwd=worktree)

    assert result.returncode == 0, result.stderr
    assert (worktree / ".git").read_bytes() == marker
    assert git(worktree, "diff", "--cached", "--name-only", "-z") == b"pending.txt\0"
    assert git(repo, "diff", "--cached", "--name-only", "-z") == b""
    assert (worktree / ".github/workflows/ci.yml").is_file()
    assert not (repo / ".github").exists()


def test_preflight_rejects_linked_template_directory(tmp_path):
    project = tmp_path / "existing"
    outside = tmp_path / "outside"
    before = put(outside, "ci.yml", "external CI\n").read_bytes()
    (project / ".github").mkdir(parents=True)
    (project / ".github/workflows").symlink_to(outside, target_is_directory=True)

    result = run_script("init-cpp.sh", ["--templates-only"], cwd=project)

    assert result.returncode == 1, result.stderr
    assert ".github/workflows/ci.yml" in result.stderr
    assert snapshot(outside) == {"ci.yml": before}
    assert not (project / ".editorconfig").exists()


def test_full_mode_reports_conflict_before_cpp_scaffold(tmp_path):
    put(tmp_path, ".github/workflows/ci.yml", "# owner CI\n")
    before = snapshot(tmp_path)

    result = run_script("init-cpp.sh", cwd=tmp_path)

    assert result.returncode == 1, result.stderr
    assert snapshot(tmp_path) == before
    assert not (tmp_path / "src").exists()


def test_full_mode_adds_harness_without_staging_existing_project(tmp_path):
    git(tmp_path, "init", "-q")
    put(tmp_path, "src/main.cpp", "// owner main\n")
    put(tmp_path, "old.txt", "untracked\n")

    result = run_script("init-cpp.sh", cwd=tmp_path)

    assert result.returncode == 0, result.stderr
    assert git(tmp_path, "ls-files", "-z") == b""
    assert (tmp_path / "CMakeLists.txt").exists()
    assert (tmp_path / "src/main.cpp").read_text(encoding="utf-8") == "// owner main\n"


def test_new_project_keeps_scaffold_and_first_stage(tmp_path):
    result = run_script("init-cpp.sh", ["new"], cwd=tmp_path)

    assert result.returncode == 0, result.stderr
    staged = git(tmp_path / "new", "ls-files", "-z").split(b"\0")
    for wanted in (b"src/main.cpp", b".pangu-meta.yml", b".github/workflows/ci.yml", b"lefthook.yml"):
        assert wanted in staged


@pytest.mark.parametrize("script,args", [
    ("init-rust-napi.sh", []),
    ("init-multi.sh", ["rust,node", "--templates-only"]),
])
def test_mixed_entries_detect_prefixed_workflow_conflicts(tmp_path, script, args):
    put(tmp_path, "Cargo.toml", '[package]\nname = "owner"\n')
    put(tmp_path, "package.json", '{"name":"owner","napi":{}}\n')
    put(tmp_path, ".github/workflows/node-ci.yml", "# owner CI\n")
    before = snapshot(tmp_path)

    result = run_script(script, args, cwd=tmp_path)

    assert result.returncode == 1, result.stderr
    assert ".github/workflows/node-ci.yml" in result.stderr
    assert snapshot(tmp_path) == before


def test_templates_only_multi_does_not_run_language_tools(tmp_path):
    put(tmp_path, "rust/Cargo.toml", "owner manifest\n")
    mock_dir = make_mock_bin(dict.fromkeys(("cargo", "pnpm"), "touch unexpected-tool; exit 1"))
    try:
        result = run_script("init-multi.sh", ["rust,node", "--templates-only"], cwd=tmp_path,
                            mock_dir=mock_dir)
    finally:
        shutil.rmtree(mock_dir)

    assert result.returncode == 0, result.stderr
    assert not (tmp_path / "node").exists()
    assert (tmp_path / "rust/Cargo.toml").read_text(encoding="utf-8") == "owner manifest\n"
    assert not (tmp_path / ".git").exists()
    assert not list(tmp_path.rglob("unexpected-tool"))
    assert (tmp_path / ".github/workflows/node-ci.yml").exists()
