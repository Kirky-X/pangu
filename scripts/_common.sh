#!/usr/bin/env bash
# pangu 公共函数库。被各 init-<lang>.sh source。
# 提供：日志、命令检测、模板拷贝、git 初始化、hook 安装、收尾提示。
set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TPL_COMMON="$SKILL_DIR/templates/common"

# --- 版本常量与 harness 默认参数 ---
# COV_THRESHOLD 是覆盖率门禁默认阈值；init 脚本可用 --cov <N> / --profile <core|tool> 覆盖
# （渲染进模板的 __PANGU_COV__ 占位符，见 copy_template）
# shellcheck disable=SC2034  # parse_harness_args 与冒烟测试读取
COV_THRESHOLD=80
# shellcheck disable=SC2034
PRE_COMMIT_HOOKS_REV="v5.0.0"
# shellcheck disable=SC2034
TYPOS_REV="v1.28.0"

# --- harness 参数（init 脚本共用；旗标单一来源）---
# 用法（init 脚本 source 后、取位置参数前）:
#   parse_harness_args "$@"
#   set -- ${PANGU_POSITIONAL[@]+"${PANGU_POSITIONAL[@]}"}   # 剥离旗标，位置参数语义不变
# 旗标:
#   --cov <N>              覆盖率门禁阈值（默认 80）
#   --profile <core|tool>  分级阈值预设：core=85（核心业务逻辑）、tool=70（工具类）；
#                          SKILL.md 核心原则 4 的出口。显式 --cov 优先于 --profile
#   --branch <name>        默认分支（CI push 触发 + diff coverage 基线，默认 main）
#   --no-release           不生成 release.yml（tag 发布工作流）
#   --no-codeql            不生成 codeql.yml（语义级漏洞扫描）
#   --changelog <mode>     manual（默认，人工维护 CHANGELOG）/ release-please（附加 Release PR 自动化工作流）
#   --templates-only       只拷 harness 模板：跳过语言脚手架与依赖安装（冒烟测试/存量项目叠加用）
PANGU_COV="$COV_THRESHOLD"
PANGU_BRANCH="main"
PANGU_PROFILE="default"
PANGU_SKIP_RELEASE=0
PANGU_SKIP_CODEQL=0
PANGU_CHANGELOG="manual"
PANGU_TEMPLATES_ONLY=0
PANGU_POSITIONAL=()
parse_harness_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --cov)
        [ $# -ge 2 ] || die "--cov 需要数值参数（如 --cov 85）"
        case "$2" in ""|*[!0-9]*) die "--cov 须为正整数: $2" ;; esac
        # 上限 99：java 模板用 0.__PANGU_COV__ 渲染小数（0.100 会被解析为 10%）
        if [ "$2" -lt 10 ] || [ "$2" -gt 99 ]; then
          die "--cov 须在 10-99 之间（java pom 按 0.N 渲染小数比例）: $2"
        fi
        PANGU_COV="$2"; PANGU_PROFILE="custom"; shift 2 ;;
      --profile)
        [ $# -ge 2 ] || die "--profile 需要 core 或 tool"
        case "$2" in
          core) PANGU_COV=85; PANGU_PROFILE="core" ;;
          tool) PANGU_COV=70; PANGU_PROFILE="tool" ;;
          *) die "--profile 须为 core 或 tool（核心业务 85% / 工具类 70%，见 references/coverage-standards.md）" ;;
        esac
        shift 2 ;;
      --branch)
        [ $# -ge 2 ] || die "--branch 需要分支名"
        # 白名单 + git ref 规范双重校验：分支名会渲染进 workflow YAML 与 lefthook 的
        # shell 串（--compare-branch "origin/<branch>"），含引号/$/空格即是持久注入
        case "$2" in
          ""|*[!A-Za-z0-9._/-]*) die "--branch 仅允许字母数字与 . _ - / : $2" ;;
        esac
        if command -v git >/dev/null 2>&1; then
          git check-ref-format --allow-onelevel "$2" 2>/dev/null || die "--branch 不是合法 git 分支名: $2"
        fi
        PANGU_BRANCH="$2"; shift 2 ;;
      --no-release) PANGU_SKIP_RELEASE=1; shift ;;
      --no-codeql)  PANGU_SKIP_CODEQL=1; shift ;;
      --changelog)
        [ $# -ge 2 ] || die "--changelog 需要 manual 或 release-please"
        case "$2" in
          manual|release-please) PANGU_CHANGELOG="$2" ;;
          *) die "--changelog 须为 manual 或 release-please" ;;
        esac
        shift 2 ;;
      --templates-only) PANGU_TEMPLATES_ONLY=1; shift ;;
      -h|--help)
        printf 'harness 旗标: --cov <N> --profile <core|tool> --branch <name> --no-release --no-codeql --changelog <manual|release-please> --templates-only\n'
        exit 0 ;;
      --*) die "未知 harness 旗标: $1（支持 --cov/--profile/--branch/--no-release/--no-codeql/--changelog/--templates-only，-h 看帮助）" ;;
      *) PANGU_POSITIONAL+=("$1"); shift ;;
    esac
  done
}

# --- 幂等保护 ---
# check_idempotent <manifest_file> <lang>
# 检测目标目录是否已有语言 manifest 文件，已有则 warn 并跳过脚手架。
# 用法：在脚手架命令前调用，返回 0=可继续，1=已存在需跳过脚手架。
check_idempotent() {
  local manifest="$1" lang="${2:-}"
  if [ -f "$manifest" ]; then
    warn "检测到已有 $lang manifest（${manifest}），跳过脚手架（避免覆盖）"
    return 0
  fi
  return 1
}

# 颜色日志
log()  { printf '\033[1;34m[harness]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; exit 1; }

# require_cmd <cmd> — 缺失即终止
# templates-only 模式下跳过脚手架与依赖安装，语言工具链无需在场 → 降级为 warn
require_cmd() {
  if [ "$PANGU_TEMPLATES_ONLY" = "1" ] && ! command -v "$1" >/dev/null 2>&1; then
    warn "templates-only 模式跳过工具检查: $1（未安装；正式初始化时必需）"
    return 0
  fi
  command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1（请先安装后再运行本脚本）"
}

# 检查真实模板目的地；计划与写入复用 copy_common/copy_lang 的同一套路由。
# 存量项目只叠加新文件，不自动改 Git 索引或安装 hooks。
PANGU_EXISTING_TARGET=0
PANGU_KEEP_GITIGNORE=0
PANGU_PREFLIGHT=0
PANGU_CONFLICT=0
PANGU_GIT_ROOT=0
PANGU_HAS_HEAD=0

output_available() {
  local path="$1" parent="$1" rel known
  while [ "$parent" != "$PROJ_DIR" ]; do
    [ ! -L "$parent" ] || return 1
    if [ "$parent" != "$path" ] && [ -e "$parent" ] && [ ! -d "$parent" ]; then
      return 1
    fi
    parent="${parent%/*}"
  done
  [ ! -e "$path" ] || return 1

  # 工作区里看不到，不代表路径未占用：索引或 HEAD 仍可能含删除、稀疏检出的文件。
  if [ "$PANGU_GIT_ROOT" = "1" ]; then
    rel="${path#"$PROJ_DIR"/}"
    known="$(git --literal-pathspecs -C "$PROJ_DIR" ls-files --cached -- "$rel")" \
      || die "无法检查 Git 索引：$rel"
    [ -z "$known" ] || return 1
    if [ "$PANGU_HAS_HEAD" = "1" ]; then
      known="$(git --literal-pathspecs -C "$PROJ_DIR" ls-tree -r --name-only HEAD -- "$rel")" \
        || die "无法读取 HEAD：$rel"
      [ -z "$known" ] || return 1
    fi
  fi
}

reserve_output() {
  local path="$1"
  if [ "$PANGU_PREFLIGHT" = "1" ]; then
    if ! output_available "$path"; then
      PANGU_CONFLICT=1
      warn "目标冲突（保留原样）：${path#"$PROJ_DIR"/}"
    fi
  elif [ "$PANGU_EXISTING_TARGET" = "1" ]; then
    output_available "$path" || die "写入前发现目标冲突：${path#"$PROJ_DIR"/}"
  fi
}

# preflight_target <path> <lang[:prefix]>... — 任何脚手架、拷贝或 Git 修改之前调用。
# 空目录及尚未创建的项目保留原一键流程，包括语言脚手架自行生成的基底文件。
preflight_target() {
  local PROJ_DIR="${1:-.}" lang spec manifest first
  shift
  if [ -n "${GIT_DIR:-}${GIT_WORK_TREE:-}${GIT_INDEX_FILE:-}${GIT_COMMON_DIR:-}" ]; then
    die "检测到会重定向 Git 工作区或索引的环境变量，请在普通终端初始化"
  fi
  [ ! -L "$PROJ_DIR" ] || die "目标目录是软链接，请使用实际路径：$PROJ_DIR"
  if [ ! -e "$PROJ_DIR" ]; then return 0; fi
  [ -d "$PROJ_DIR" ] || die "目标不是目录：$PROJ_DIR"
  PROJ_DIR="$(cd "$PROJ_DIR" && pwd -P)"
  first="$(find "$PROJ_DIR" -mindepth 1 -maxdepth 1 -print -quit)" \
    || die "无法读取目标目录：$PROJ_DIR"
  [ -n "$first" ] || return 0

  PANGU_EXISTING_TARGET=1
  [ ! -L "$PROJ_DIR/.git" ] || die "目标的 .git 是软链接，终止初始化"
  if [ -e "$PROJ_DIR/.git" ]; then
    [ "$(git -C "$PROJ_DIR" rev-parse --show-toplevel 2>/dev/null)" = "$PROJ_DIR" ] \
      || die "无法确认目标的 Git 工作区：$PROJ_DIR"
    PANGU_GIT_ROOT=1
    if git -C "$PROJ_DIR" rev-parse --verify -q HEAD >/dev/null; then PANGU_HAS_HEAD=1; fi
  fi
  if [ -f "$PROJ_DIR/.gitignore" ] && [ ! -L "$PROJ_DIR/.gitignore" ]; then
    PANGU_KEEP_GITIGNORE=1
  fi

  local PANGU_PREFLIGHT=1
  reserve_output "$PROJ_DIR/.pangu-meta.yml"
  copy_common
  for spec in "$@"; do
    lang="${spec%%:*}"
    if [ "$spec" = "$lang" ]; then copy_lang "$lang"; else copy_lang "$lang" "${spec#*:}"; fi
    # 普通完整初始化可按语言补齐现有 manifest；禁止这些步骤跟随仓外链接。
    if [ "$PANGU_TEMPLATES_ONLY" = "0" ] && [ "$#" = 1 ]; then
      manifest=""
      case "$lang" in
        rust) manifest=Cargo.toml ;;
        python) manifest=pyproject.toml ;;
        java) manifest=pom.xml ;;
        node) manifest=package.json ;;
        php) manifest=composer.json ;;
        ruby) manifest=Gemfile ;;
      esac
      if [ -n "$manifest" ] && [ -L "$PROJ_DIR/$manifest" ]; then
        die "目标 manifest 是软链接，终止初始化：$manifest"
      fi
      if [ "$lang" = "node" ] && [ ! -f "$PROJ_DIR/eslint.config.js" ]; then
        reserve_output "$PROJ_DIR/eslint.config.js"
      fi
    fi
  done
  if [ "$PANGU_CONFLICT" = "1" ]; then
    die "预检未通过：未初始化。请先在独立空目录生成模板，再手动比较、合并。"
  fi
  log "存量目录预检通过；既有文件、hooks 和暂存内容不会被 harness 模板覆盖。"
}

# 只渲染正在复制的模板，绝不递归替换整个目标项目中的占位符。
copy_template() {
  local src="$1" dest="$2" branch_esc rendered
  reserve_output "$dest"
  [ "$PANGU_PREFLIGHT" = "0" ] || return 0
  mkdir -p "$(dirname "$dest")"
  if grep -q '__PANGU_' "$src"; then
    branch_esc="$(printf '%s' "$PANGU_BRANCH" | sed -e 's/[&|\\]/\\&/g')"
    rendered="$(sed -e "s|__PANGU_COV__|${PANGU_COV}|g" -e "s|__PANGU_BRANCH__|${branch_esc}|g" "$src")"
    if [[ "$rendered" == *'__PANGU_'* ]]; then
      die "模板仍有未识别的占位符：$src"
    fi
    printf '%s\n' "$rendered" > "$dest"
  else
    cp "$src" "$dest"
  fi
}

# --no-codeql 直接跳过该模板，绝不删除目标中已有的 CodeQL 工作流。
copy_common() {
  [ -d "$TPL_COMMON" ] || die "通用模板目录不存在: $TPL_COMMON"
  local f rel
  if [ -d "$TPL_COMMON/github" ]; then
    while IFS= read -r -d '' f; do
      rel="${f#"$TPL_COMMON"/github/}"
      if [ "$rel" = "workflows/codeql.yml" ] && [ "$PANGU_SKIP_CODEQL" = "1" ]; then
        continue
      fi
      copy_template "$f" "$PROJ_DIR/.github/$rel"
    done < <(find "$TPL_COMMON/github" -type f -print0)
  fi
  if [ "$PANGU_CHANGELOG" = "release-please" ]; then
    [ -f "$TPL_COMMON/release-please.yml" ] || die "release-please 模板缺失: $TPL_COMMON/release-please.yml"
    copy_template "$TPL_COMMON/release-please.yml" "$PROJ_DIR/.github/workflows/release-please.yml"
  fi
  if [ -f "$TPL_COMMON/.editorconfig" ]; then
    copy_template "$TPL_COMMON/.editorconfig" "$PROJ_DIR/.editorconfig"
  fi
  if [ -f "$TPL_COMMON/LICENSE-MIT" ] && [ ! -f "$PROJ_DIR/LICENSE" ]; then
    copy_template "$TPL_COMMON/LICENSE-MIT" "$PROJ_DIR/LICENSE"
  fi
}

# copy_lang <lang> [prefix] — workflows 拷入 .github/workflows；根 hook 可按语言前缀区分。
copy_lang() {
  local lang="$1" prefix="${2:-}" src="$SKILL_DIR/templates/$1"
  [ -d "$src" ] || die "语言模板不存在: $src"
  local f b dest wf="$PROJ_DIR/.github/workflows"
  for b in ci.yml release.yml codeql.yml feature-matrix.yml; do
    [ -f "$src/$b" ] || continue
    if [ "$b" = "release.yml" ] && [ "$PANGU_SKIP_RELEASE" = "1" ]; then continue; fi
    if [ "$b" = "codeql.yml" ] && [ "$PANGU_SKIP_CODEQL" = "1" ]; then continue; fi
    copy_template "$src/$b" "$wf/${prefix:+$prefix-}$b"
  done

  local _restore_shopt
  # Bash 3.2 下 shopt -p 在未启用时返回非零；只取恢复命令。
  _restore_shopt=$(shopt -p dotglob nullglob || true)
  shopt -s dotglob nullglob
  for f in "$src"/*; do
    [ -f "$f" ] || continue
    b="${f##*/}"
    case "$b" in
      ci.yml|release.yml|codeql.yml|feature-matrix.yml|.gitignore) continue ;;
      *.bak|*.bak.*|*.orig|*.backup|*.swp|*~) continue ;;
      eslint-flat.snippet.js)
        if [ "$PANGU_TEMPLATES_ONLY" = "1" ]; then
          if [ ! -f "$PROJ_DIR/eslint.config.js" ]; then
            copy_template "$f" "$PROJ_DIR/eslint.config.js"
          fi
          continue
        fi ;;
      cargo-profile.snippet.toml|pyproject-tooling.toml|prettier.snippet.json|pom-plugins.snippet.xml)
        # 仅模板模式不复制需写入 manifest 的临时片段，更不清理原目录的同名文件。
        if [ "$PANGU_TEMPLATES_ONLY" = "1" ]; then continue; fi ;;
    esac
    if [ -n "$prefix" ] && { [ "$b" = "lefthook.yml" ] || [ "$b" = ".pre-commit-config.yaml" ]; }; then
      dest="$PROJ_DIR/${prefix}-$b"
    else
      dest="$PROJ_DIR/$b"
    fi
    copy_template "$f" "$dest"
  done
  eval "$_restore_shopt"

  if [ -f "$src/.gitignore" ] && [ "$PANGU_KEEP_GITIGNORE" = "0" ]; then
    if [ "$PANGU_PREFLIGHT" = "0" ] && [ -f "$PROJ_DIR/.gitignore" ] && [ ! -L "$PROJ_DIR/.gitignore" ]; then
      # 新项目的脚手架 / 本次运行的主语言已生成基底。
      printf '\n# --- %s ---\n' "$lang" >> "$PROJ_DIR/.gitignore"
      cat "$src/.gitignore" >> "$PROJ_DIR/.gitignore"
    else
      copy_template "$src/.gitignore" "$PROJ_DIR/.gitignore"
    fi
  fi
}

# write_pangu_meta — 生成来源记录（.pangu-meta.yml）。
# copier .copier-answers.yml 思路的最小闭环：pangu 不自动合并模板升级（生成物归项目所有），
# 但可追溯由哪个 pangu 版本/参数生成，模板演进后对照 repo 对应 tag 手动 diff。
write_pangu_meta() {
  reserve_output "$PROJ_DIR/.pangu-meta.yml"
  local pangu_version
  # skill.json 缺失是合法状态（fake root/模板-only 场景）；set -e 下 sed 的退出码 2 会静默杀死 init，须连同退出码一起吞
  pangu_version="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$SKILL_DIR/skill.json" 2>/dev/null | head -1 || true)"
  pangu_version="${pangu_version:-unknown}"
  {
    printf '# pangu harness 元数据（生成来源记录）。生成物归本项目所有，pangu 不会自动覆盖。\n'
    printf '# 模板升级：对照 https://github.com/Kirky-X/pangu 对应版本 tag 的 templates/ 手动 diff。\n'
    printf 'pangu_version: %s\n' "$pangu_version"
    printf 'generated_at: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf 'coverage_threshold: %s\n' "$PANGU_COV"
    printf 'threshold_profile: %s\n' "$PANGU_PROFILE"
    printf 'default_branch: "%s"\n' "$PANGU_BRANCH"
    printf 'changelog: %s\n' "$PANGU_CHANGELOG"
    printf 'release_workflow: %s\n' "$([ "$PANGU_SKIP_RELEASE" = "1" ] && echo disabled || echo enabled)"
    printf 'codeql: %s\n' "$([ "$PANGU_SKIP_CODEQL" = "1" ] && echo disabled || echo enabled)"
    printf 'harness_files:\n'
    # 清单覆盖：github 全目录 + 根目录 harness 文件 + hook 前缀片段（multi/FFI）+ 语言配置
    # （升级 diff 的依据，宁全勿缺；缺失路径被 find 的 2>/dev/null 静默跳过）
    (cd "$PROJ_DIR" && { find .github .editorconfig .gitignore .pre-commit-config.yaml lefthook.yml \
        '*-lefthook.yml' '*-.pre-commit-config.yaml' \
        rustfmt.toml clippy.toml deny.toml pyproject-tooling.toml tsconfig.json vitest.config.ts \
        .golangci.yaml Makefile CMakeLists.txt .rubocop.yml .php-cs-fixer.php phpunit.xml psalm.xml \
        Directory.Build.props -type f 2>/dev/null || true; } | sort -u) | sed 's/^/  - /'
  } > "$PROJ_DIR/.pangu-meta.yml"
  ok "生成来源已记录: .pangu-meta.yml (pangu v$pangu_version)"
}

git_init() {
  cd "$PROJ_DIR"
  if [ -e .git ]; then
    log "检测到 .git，跳过 git init"
  elif [ "$PANGU_EXISTING_TARGET" = "1" ] && [ "$PANGU_TEMPLATES_ONLY" = "1" ]; then
    log "存量目录仅生成模板，跳过 git init"
  else
    log "git init"
    git init -q
    ok "git 仓库已初始化"
  fi
}

# install_hooks — 调用 install-hooks.sh（pre-commit + lefthook 按已装工具启用）
install_hooks() {
  if [ "$PANGU_EXISTING_TARGET" = "1" ] || [ "$PANGU_TEMPLATES_ONLY" = "1" ]; then
    log "不自动安装本地 hooks；先核对原有配置再按需启用"
    return 0
  fi
  cd "$PROJ_DIR"
  log "安装本地 commit hooks"
  bash "$SKILL_DIR/scripts/install-hooks.sh" || warn "hook 安装未全部完成（见上方提示）"
}

# merge_node_snippet <proj_dir>
# 合并 prettier.snippet.json 到 package.json（scripts/prettier/engines）。
# 由 init-node.sh 和 init-multi.sh 共享调用（DRY）。
# 成功合并后删除 snippet 文件；node 未装则 warn + 保留 snippet。
merge_node_snippet() {
  local dir="$1"
  [ -f "$dir/prettier.snippet.json" ] || return 0
  [ -f "$dir/package.json" ] || return 0
  if ! command -v node >/dev/null 2>&1; then
    warn "node 未安装，prettier.snippet.json 未自动合并（手动合并 scripts/prettier/engines 到 package.json）"
    return 0
  fi
  (
    cd "$dir"
    node -e '
      const fs = require("fs");
      const pkg = JSON.parse(fs.readFileSync("package.json", "utf8"));
      const snip = JSON.parse(fs.readFileSync("prettier.snippet.json", "utf8"));
      pkg.scripts = Object.assign({}, pkg.scripts || {}, snip.scripts || {});
      if (snip.prettier) pkg.prettier = snip.prettier;
      if (snip.engines) pkg.engines = snip.engines;
      fs.writeFileSync("package.json", JSON.stringify(pkg, null, 2) + "\n");
    ' && rm -f prettier.snippet.json && ok "package.json 已合并 scripts/prettier/engines"
  )
}

# 新项目沿用自动暂存；已有项目的索引完全交给用户。
stage_initial_files() {
  if [ "$PANGU_EXISTING_TARGET" = "1" ]; then
    log "存量项目未自动暂存；请用 git status 核对后按路径暂存所需文件"
  else
    git add -A
  fi
}

# harness_finalize — 记录生成来源，按新旧项目区分暂存，打印下一步指引。
harness_finalize() {
  cd "$PROJ_DIR"
  write_pangu_meta
  stage_initial_files
  local commit_hint='git commit -m "chore: bootstrap project harness"'
  if [ "$PANGU_EXISTING_TARGET" = "1" ]; then commit_hint="核对 git status 后按路径暂存，再单独提交"; fi
  cat <<EOF

————————————————————————————————————————————————————————
✅ $LANG_NAME harness 初始化完成: $PROJ_DIR

下一步:
  1. 启用本地 hook（二选一，配置都已生成）:
       pre-commit install     # 需先 uv tool install pre-commit
       lefthook install       # 需先 brew install lefthook
  2. 检查 .github/workflows/ 下 ci.yml / release.yml，阈值已按本次参数渲染（覆盖率 ${PANGU_COV}%）
  3. 配置发布 secret（可选）:
       "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/references/registry-secrets.md"
  4. 首次提交:
       $commit_hint
  5. 推 tag 触发 release（自动建 GitHub Release，配了 secret 则发 registry）:
       git tag v0.1.0 && git push --tags
  6. 诊断 harness 完整性（文件/YAML/hooks/门禁）:
       bash "$SKILL_DIR/scripts/doctor.sh" "$PROJ_DIR"
  生成来源已记录在 .pangu-meta.yml（pangu 版本/参数/harness 文件清单）
————————————————————————————————————————————————————————
EOF
}

# apply_ffi_harness <bind_lang> — 在已含官方 FFI 脚手架的目录叠加 harness。
# bind_lang: python (maturin/PyO3) 或 node (napi-rs)。rust 与绑定语言同根（maturin/napi 设计如此）。
# 半自动：检测官方产物 → 未就位 die 提示先跑官方命令 → 已就位则叠加 harness。
# 职责单一：官方工具管骨架，本函数管 harness（CI/release/hook/配置）。
apply_ffi_harness() {
  local bind_lang="$1"
  PROJ_DIR="${PROJ_DIR:-$(pwd)}"
  cd "$PROJ_DIR"
  PROJ_DIR="$(pwd -P)"

  local bind_manifest bind_marker scaffold_cmd
  case "$bind_lang" in
    python)
      bind_manifest="pyproject.toml"
      bind_marker='\[tool.maturin\]'        # maturin mixed layout 标志
      scaffold_cmd="maturin new --mixed --bindings pyo3 <name>"
      ;;
    node)
      bind_manifest="package.json"
      bind_marker='"napi"'                   # package.json 含 napi 脚本/依赖
      scaffold_cmd="napi new"
      ;;
    *) die "apply_ffi_harness: 未知绑定语言 '$bind_lang'（仅支持 python/node）" ;;
  esac

  if [ ! -f "$PROJ_DIR/Cargo.toml" ] || [ ! -f "$PROJ_DIR/$bind_manifest" ]; then
    die "未检测到 $bind_lang FFI 脚手架产物（期望同根存在 Cargo.toml + ${bind_manifest}）。
请先在目标目录跑官方脚手架命令:  $scaffold_cmd
完成后重跑本脚本叠加 harness（CI/release/hook/配置）。"
  fi
  # ponytail: marker 仅 warn 不 die——脚手架版本演进可能改格式，硬卡会误杀
  grep -q "$bind_marker" "$PROJ_DIR/$bind_manifest" 2>/dev/null \
    || warn "未在 $bind_manifest 找到 '$bind_marker' 标志——确认这是 $bind_lang FFI（而非纯 rust）项目"

  preflight_target "$PROJ_DIR" rust "$bind_lang:$bind_lang"
  log "检测到 $bind_lang FFI 脚手架，叠加 harness"
  copy_common
  copy_lang rust                          # 基底 ci.yml/release.yml/lefthook.yml/.pre-commit-config.yaml
  copy_lang "$bind_lang" "$bind_lang"     # prefix: {bind}-ci.yml + {bind}-lefthook.yml 片段（不覆盖基底）

  echo
  warn "Hook 合并: rust 的 .pre-commit-config.yaml/lefthook.yml 为基底；"
  warn "  ${bind_lang}-.pre-commit-config.yaml / ${bind_lang}-lefthook.yml 为待合并片段。"
  warn "  按 references/multi-language.md 语义合并后删除片段文件。"

  git_init
  install_hooks
  LANG_NAME="Rust+${bind_lang}"
  harness_finalize
}

# harness_finalize_multi — 多语言并存 monorepo 收尾。
# 依赖 init-multi.sh 设的 $PROJ_DIR + ${LANGS}（逗号分隔语言列表）。
harness_finalize_multi() {
  cd "$PROJ_DIR"
  write_pangu_meta
  stage_initial_files
  local commit_hint='git commit -m "chore: bootstrap multi-lang harness"'
  if [ "$PANGU_EXISTING_TARGET" = "1" ]; then commit_hint="核对 git status 后按路径暂存，再单独提交"; fi
  # 收集待合并 hook 片段文件列表（在 heredoc 外计算，避免 shellcheck SC2012）
  local _hook_fragments
  _hook_fragments=$(find "$PROJ_DIR" -maxdepth 1 \( -name '*-.pre-commit-config.yaml' -o -name '*-lefthook.yml' \) 2>/dev/null | sed 's/^/  - /' || echo '  （无）')
  cat <<EOF

————————————————————————————————————————————————————————
✅ 多语言 harness 初始化完成: $PROJ_DIR

语言（主→次）: $LANGS

待合并 hook 片段（主语言为基底，次语言片段需语义合并后删除）:
$_hook_fragments

下一步:
  1. 按 references/multi-language.md 合并 hook 片段（主语言基底 + 次语言 {lang}- 片段）
  2. 启用本地 hook（二选一，配置都已生成）:
       pre-commit install     # 需先 uv tool install pre-commit
       lefthook install       # 需先 brew install lefthook
  3. 各语言 dev 依赖与配置见对应子目录
  4. 首次提交:
       $commit_hint
————————————————————————————————————————————————————————
EOF
}
