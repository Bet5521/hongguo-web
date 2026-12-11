#!/usr/bin/env bash
# =============================================================================
# merge-upstream.sh — 一键把上游 sunnysky123/hongguo-web 的更新合并进本 fork
#
# 目标：
#   1. 业务代码（server/、package.json 等）跟随上游自动更新
#   2. 本 fork 的播放器全局设置（清晰度 / 倍速 / 字幕 / 字幕外观）绝不被覆盖
#   3. 任一校验失败即自动回滚到合并前状态，不留半合并残局
#
# 用法：
#   bash scripts/merge-upstream.sh              # 合并（默认，不自动 push）
#   bash scripts/merge-upstream.sh --check      # 只查看上游有什么更新，不改文件
#   bash scripts/merge-upstream.sh --push       # 合并并校验通过后 push 到 origin
#   bash scripts/merge-upstream.sh --ref v1.4.2 # 指定上游分支 / tag
#   bash scripts/merge-upstream.sh -h           # 帮助
#
# 可通过环境变量覆盖默认值：
#   UPSTREAM_REPO=owner/repo       上游仓库（默认 sunnysky123/hongguo-web）
#   UPSTREAM_BRANCH=main           上游分支 / tag（默认 main）
#   NODE_BIN=/path/to/node         自检用的 Node 可执行文件
# =============================================================================
set -Eeuo pipefail

# ----------------------------- 可配置项 -------------------------------------
UPSTREAM_REPO="${UPSTREAM_REPO:-sunnysky123/hongguo-web}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/${UPSTREAM_REPO}.git}"
NODE_BIN="${NODE_BIN:-}"

DO_CHECK=0
DO_PUSH=0

# ----------------------------- 输出辅助 -------------------------------------
info() { printf '[信息] %s\n' "$*"; }
ok()   { printf '[成功] %s\n' "$*"; }
warn() { printf '[警告] %s\n' "$*"; }
die()  { printf '[错误] %s\n' "$*" >&2; exit 1; }
hr()   { printf '%s\n' '------------------------------------------------------------'; }

usage() {
  sed -n '2,26p' "${BASH_SOURCE[0]}"
  exit 0
}

# ----------------------------- 参数解析 -------------------------------------
while (($#)); do
  case "$1" in
    -h|--help)   usage ;;
    -n|--check)  DO_CHECK=1; shift ;;
    -p|--push)   DO_PUSH=1; shift ;;
    --ref)       [[ $# -ge 2 ]] || die '--ref 需要一个参数'; UPSTREAM_BRANCH="$2"; shift 2 ;;
    *)           die "未知参数：$1（用 -h 查看帮助）" ;;
  esac
done

# ----------------------------- 定位仓库 -------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

# 临时目录用相对路径（Windows 下避免安全删除层拦截带盘符的 rm -rf）
TMP_BASE=".git/hg-merge-tmp"
rm -rf "$TMP_BASE" 2>/dev/null || true
mkdir -p "$TMP_BASE"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "当前目录不是 Git 仓库：$REPO_ROOT"

BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
[[ "$BRANCH" != "HEAD" ]] || die "处于 detached HEAD 状态，请先切回分支再运行"

# 工作区必须干净，避免覆盖未提交改动
if [[ -n "$(git status --porcelain)" ]]; then
  die "工作区有未提交改动，请先 commit 或 stash 后再运行（合并脚本不会覆盖你的本地修改）"
fi

# ----------------------------- Node 定位 ------------------------------------
if [[ -n "$NODE_BIN" ]]; then
  :
elif [[ -x "$REPO_ROOT/node/node.exe" ]]; then
  NODE_BIN="$REPO_ROOT/node/node.exe"
elif [[ -x "$REPO_ROOT/node/node" ]]; then
  NODE_BIN="$REPO_ROOT/node/node"
elif command -v node >/dev/null 2>&1; then
  NODE_BIN="$(command -v node)"
else
  NODE_BIN=""
fi

# ----------------------------- 保护清单 -------------------------------------
# 这些文件完全由本 fork 拥有：合并后一律恢复合并前的版本
FORK_ONLY_FILES=(
  ".gitattributes"
  ".gitignore"
  "scripts/launcher.ps1"
  "scripts/hongguo-update.ps1"
  "scripts/hongguo-update.bat"
  "scripts/open.bat"
  "scripts/hongguo-web-autoupdate.sh"
  "scripts/hongguo-web-autoupdate.conf"
  "scripts/hongguo-web.service"
  "scripts/hongguo-web-autoupdate.service"
  "scripts/hongguo-web-autoupdate.timer"
  "scripts/merge-upstream.sh"
  "scripts/merge-upstream.bat"
  "web/hongguo.ico"
)

# fork 专属功能的关键标记（播放器设置 + 托盘交互）：
# 任一缺失即认定该文件被上游覆盖，恢复 fork 版本
# 格式：文件|标记1|标记2|...
PROTECT_MARKERS=(
  'web/index.html|id="settingsBtn"|id="subtitleOverlay"|id="settingsModal"|id="setQuality"|id="setSpeed"'
  'web/styles.css|.set-group {|.subtitle-overlay {'
  'web/app.js|hg_player_pref|function parseSubtitles|settingsBtn'"'"').addEventListener|function loadSubtitleData'
  'scripts/launcher.ps1|function Get-PlayUrl|function Open-PlayUrl|Add_DoubleClick({ Open-PlayUrl })|打开地址'
)

# ----------------------------- 步骤 1：fetch --------------------------------
hr
info "上游仓库：$UPSTREAM_REPO"
info "上游引用：$UPSTREAM_BRANCH"
info "当前分支：$BRANCH"
hr

if git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1; then
  EXISTING="$(git remote get-url "$UPSTREAM_REMOTE")"
  if [[ "$EXISTING" != "$UPSTREAM_URL" && "$EXISTING" != "git@github.com:${UPSTREAM_REPO}.git" ]]; then
    warn "remote '$UPSTREAM_REMOTE' 当前指向：$EXISTING"
    die "与期望的上游地址不符，请手动修正或设置 UPSTREAM_REMOTE"
  fi
else
  info "添加上游 remote：$UPSTREAM_URL"
  git remote add "$UPSTREAM_REMOTE" "$UPSTREAM_URL"
fi

# 浅克隆无法做三方合并（缺少共同祖先），自动补全历史
if [[ "$(git rev-parse --is-shallow-repository)" == "true" ]]; then
  info "检测到浅克隆，正在补全 Git 历史（三方合并必需）…"
  git fetch --unshallow "$UPSTREAM_REMOTE" 2>/dev/null \
    || git fetch --unshallow origin 2>/dev/null \
    || die "无法补全历史，请在完整克隆中运行本脚本"
fi

info "拉取上游最新提交…"
git fetch "$UPSTREAM_REMOTE" "$UPSTREAM_BRANCH" --tags

UP_HEAD="$(git rev-parse "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH")"

# ----------------------------- 步骤 2：是否有更新 ----------------------------
if git merge-base --is-ancestor "$UP_HEAD" HEAD; then
  ok "已是最新：上游改动已全部包含在当前分支，无需合并。"
  exit 0
fi

NEW_COMMITS="$(git log --oneline --no-merges HEAD.."$UPSTREAM_REMOTE/$UPSTREAM_BRANCH" || true)"
hr
info "上游新增提交："
printf '%s\n' "$NEW_COMMITS" | sed 's/^/    /'
hr

CHANGED="$(git diff --name-only "$(git merge-base HEAD "$UP_HEAD")" "$UP_HEAD" || true)"
info "上游变更文件："
printf '%s\n' "$CHANGED" | sed 's/^/    /' | head -n 60

if (( DO_CHECK )); then
  hr
  ok "--check 模式：仅查看，不修改任何文件。"
  exit 0
fi

# ----------------------------- 步骤 3：备份 + 合并 ---------------------------
PRE_HEAD="$(git rev-parse HEAD)"
TMP_DIR="$TMP_BASE"
trap 'rm -rf "$TMP_BASE" 2>/dev/null || true' EXIT

BACKUP_LIST=("${FORK_ONLY_FILES[@]}" "web/index.html" "web/styles.css" "web/app.js" "README.md" "package.json")
for f in "${BACKUP_LIST[@]}"; do
  if [[ -f "$f" ]]; then
    mkdir -p "$TMP_DIR/$(dirname "$f")"
    cp -p "$f" "$TMP_DIR/$f"
  fi
done

info "开始三方合并（冲突时保留 fork 版本：-X ours）…"
if ! git merge --no-commit --no-ff -X ours \
      -m "merge: 合入上游 ${UPSTREAM_REPO}@${UPSTREAM_BRANCH}（保留 fork 播放器设置）" \
      "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH"; then
  git merge --abort >/dev/null 2>&1 || git reset --hard "$PRE_HEAD" >/dev/null
  die "合并失败，已回滚到 $PRE_HEAD。请检查上游是否有破坏性改动。"
fi

# ----------------------------- 步骤 4：恢复 fork 专属文件 --------------------
hr
info "恢复 fork 专属文件…"
RESTORE_COUNT=0
for f in "${FORK_ONLY_FILES[@]}"; do
  if git cat-file -e "$PRE_HEAD:$f" 2>/dev/null; then
    if ! git diff --quiet "$PRE_HEAD" -- "$f" 2>/dev/null || ! cmp -s "$TMP_DIR/$f" "$f" 2>/dev/null; then
      git checkout "$PRE_HEAD" -- "$f"
      RESTORE_COUNT=$((RESTORE_COUNT + 1))
      warn "已恢复（上游不得覆盖）：$f"
    fi
  fi
done

# 播放器设置标记校验：缺失则整文件恢复 fork 版本
for rule in "${PROTECT_MARKERS[@]}"; do
  IFS='|' read -r -a parts <<< "$rule"
  file="${parts[0]}"
  missing=0
  for ((i = 1; i < ${#parts[@]}; i++)); do
    if ! grep -qF -- "${parts[$i]}" "$file" 2>/dev/null; then
      warn "播放器设置标记缺失：$file ← ${parts[$i]}"
      missing=1
    fi
  done
  if (( missing )); then
    warn "为避免覆盖播放器全局设置，恢复整个文件：$file"
    git checkout "$PRE_HEAD" -- "$file"
    RESTORE_COUNT=$((RESTORE_COUNT + 1))
  fi
done

# README / package.json：保留 fork 的说明与 forkVersion，仅让上游的业务字段合入
# 若合并后出现冲突标记，直接恢复 fork 版本
for f in README.md package.json; do
  if grep -qE '^(<<<<<<<|=======|>>>>>>>)' "$f" 2>/dev/null; then
    warn "$f 出现冲突标记，恢复 fork 版本"
    git checkout "$PRE_HEAD" -- "$f"
    RESTORE_COUNT=$((RESTORE_COUNT + 1))
  fi
done

git add -A
hr

# ----------------------------- 步骤 5：校验 ----------------------------------
info "开始校验…"
VALID=1

if [[ -z "$NODE_BIN" ]]; then
  warn "未找到 Node 运行时，跳过语法/自检（请设置 NODE_BIN 后重跑以完成校验）"
else
  info "Node：$NODE_BIN"
  if "$NODE_BIN" --check web/app.js >/dev/null 2>&1; then
    ok "web/app.js 语法通过"
  else
    warn "web/app.js 语法检查失败"
    VALID=0
  fi
  SELFTEST_OUT="$("$NODE_BIN" server/src/main.js --selftest 2>&1)" || VALID=0
  printf '%s\n' "$SELFTEST_OUT" | tail -n 3 | sed 's/^/    /'
  if printf '%s\n' "$SELFTEST_OUT" | grep -q '全部通过'; then
    ok "后端自检通过"
  else
    warn "后端自检未通过"
    VALID=0
  fi
fi

if bash -n scripts/hongguo-web-autoupdate.sh >/dev/null 2>&1; then
  ok "自动更新脚本语法通过"
else
  warn "自动更新脚本语法失败"
  VALID=0
fi

# 最终再确认一次播放器设置标记（含校验阶段可能的变化）
MARKERS_OK=1
for rule in "${PROTECT_MARKERS[@]}"; do
  IFS='|' read -r -a parts <<< "$rule"
  file="${parts[0]}"
  for ((i = 1; i < ${#parts[@]}; i++)); do
    if ! grep -qF -- "${parts[$i]}" "$file" 2>/dev/null; then
      warn "最终校验失败：播放器设置标记丢失 → $file ← ${parts[$i]}"
      VALID=0
      MARKERS_OK=0
    fi
  done
done
if (( MARKERS_OK )); then
  ok "播放器全局设置（清晰度 / 倍速 / 字幕）标记完整"
fi

# ----------------------------- 步骤 6：提交或回滚 ----------------------------
hr
if (( ! VALID )); then
  git reset --hard "$PRE_HEAD" >/dev/null
  die "校验未通过，已自动回滚到 $PRE_HEAD。仓库保持合并前状态。"
fi

# 只有真的产生了合并状态才提交；否则说明没有实际变更
if [[ -f "$(git rev-parse --git-path MERGE_HEAD)" ]]; then
  git commit --no-edit >/dev/null 2>&1 \
    || die "提交失败，但合并结果已在工作区，请手动处理（HEAD=$PRE_HEAD）"
else
  git reset --hard "$PRE_HEAD" >/dev/null 2>&1 || true
  ok "上游改动已全部包含在当前分支，无需生成新提交。"
  exit 0
fi

ok "合并完成，已生成合并提交：$(git rev-parse --short HEAD)"
info "本次恢复的 fork 文件数：$RESTORE_COUNT"
info "合并提交：$(git log -1 --oneline)"
hr

if (( DO_PUSH )); then
  info "推送到 origin/$BRANCH …"
  git push origin "$BRANCH"
  ok "已推送。"
else
  info "未推送。确认无误后执行： git push origin $BRANCH"
  info "建议：检查 package.json 的 forkVersion 是否需要递增，并打新 tag。"
fi
