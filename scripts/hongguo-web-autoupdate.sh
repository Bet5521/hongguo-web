#!/usr/bin/env bash
# hongguo-web 自动更新（Linux / systemd 设备）
#
# 默认追踪上游仓库 sunnysky123/hongguo-web；本 fork 专属文件受保护，不会被覆盖。
# 设计目标：把"停服时间"压到最短。
#   1. 先查询 GitHub 最新 tag，和本机 package.json 版本比较；
#   2. 服务保持运行，先把源码 tarball 下载到 staging 目录；
#   3. 在 staging 里跑自检，失败则完全不动线上文件；
#   4. 备份当前代码 → 本地快速切换 → 重启服务 → 健康检查；
#   5. 任一步失败，自动回滚代码并重启旧版本。
#
# 用法：
#   hongguo-web-autoupdate.sh                 # 执行更新
#   hongguo-web-autoupdate.sh --check-only    # 只检查是否有新版本
#   hongguo-web-autoupdate.sh --force         # 即使版本相同或更低也更新
#
# 配置文件：/etc/hongguo-web-autoupdate.conf（可用 HG_AUTOUPDATE_CONFIG 覆盖）

set -euo pipefail

CONFIG_FILE="${HG_AUTOUPDATE_CONFIG:-/etc/hongguo-web-autoupdate.conf}"
if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
fi

REPO="${REPO:-sunnysky123/hongguo-web}"
INSTALL_DIR="${INSTALL_DIR:-/opt/hongguo-web}"
NODE_BIN="${NODE_BIN:-/opt/node/bin/node}"
SERVICE="${SERVICE:-hongguo-web.service}"
BACKUP_ROOT="${BACKUP_ROOT:-$INSTALL_DIR/backup}"
KEEP_BACKUPS="${KEEP_BACKUPS:-5}"
SKIP_SELFTEST="${SKIP_SELFTEST:-0}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:8000/}"
HEALTH_RETRIES="${HEALTH_RETRIES:-20}"
HEALTH_INTERVAL="${HEALTH_INTERVAL:-2}"
LOCK_FILE="${LOCK_FILE:-/run/hongguo-web-autoupdate.lock}"

# 本 fork 专属文件：上游更新时一律保留本地版本
FORK_FILES=(
    ".gitattributes"
    ".gitignore"
    "scripts/launcher.ps1"
    "scripts/hongguo-update.ps1"
    "scripts/hongguo-update.bat"
    "scripts/open.bat"
    "scripts/merge-upstream.sh"
    "scripts/merge-upstream.bat"
    "scripts/hongguo-web-autoupdate.sh"
    "scripts/hongguo-web-autoupdate.conf"
    "scripts/hongguo-web.service"
    "scripts/hongguo-web-autoupdate.service"
    "scripts/hongguo-web-autoupdate.timer"
    "web/hongguo.ico"
    # 播放器全局设置落在三份上游前端文件里，禁止上游更新覆盖
    "web/index.html"
    "web/styles.css"
    "web/app.js"
)

CHECK_ONLY=0
FORCE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--check-only) CHECK_ONLY=1; shift ;;
        -f|--force)      FORCE=1; shift ;;
        -h|--help)
            sed -n '2,18p' "$0"
            exit 0 ;;
        *) echo "未知参数：$1" >&2; exit 2 ;;
    esac
done

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "缺少依赖命令：$1"
}
need_cmd curl
need_cmd tar
need_cmd jq
need_cmd flock
need_cmd sort
need_cmd systemctl

[[ -d "$INSTALL_DIR" ]] || die "安装目录不存在：$INSTALL_DIR"
[[ -f "$INSTALL_DIR/package.json" ]] || die "$INSTALL_DIR 下找不到 package.json"
[[ -x "$NODE_BIN" ]] || die "Node 运行时不可执行：$NODE_BIN"

exec 9>"$LOCK_FILE"
flock -n 9 || { log "已有更新任务在运行，退出。"; exit 0; }

version_gt() {
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" && "$1" != "$2" ]]
}

json_get() {
    "$NODE_BIN" -e '
        const fs = require("fs");
        const o = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
        process.stdout.write(String(o[process.argv[2]] ?? ""));
    ' "$1" "$2"
}

local_ver="$(json_get "$INSTALL_DIR/package.json" version)"
[[ -n "$local_ver" ]] || die "无法从 package.json 读取版本号"

log "本地版本：$local_ver  仓库：$REPO  安装目录：$INSTALL_DIR"

# ---- 查询最新版本：优先 releases/latest，回退 tags ----
api="https://api.github.com/repos/$REPO"
tag_json="$(curl -fsSL --retry 3 --connect-timeout 10 \
    -H 'Accept: application/vnd.github+json' -H 'User-Agent: hongguo-web-autoupdate' \
    "$api/releases/latest" 2>/dev/null || true)"
remote_tag="$(printf '%s' "$tag_json" | jq -r '.tag_name // empty' 2>/dev/null || true)"

if [[ -z "$remote_tag" ]]; then
    tags_json="$(curl -fsSL --retry 3 --connect-timeout 10 \
        -H 'Accept: application/vnd.github+json' -H 'User-Agent: hongguo-web-autoupdate' \
        "$api/tags?per_page=100")"
    remote_tag="$(printf '%s' "$tags_json" | jq -r '.[].name' | sed 's/^v//' | sort -V | tail -n 1)"
else
    remote_tag="${remote_tag#v}"
fi
[[ -n "$remote_tag" ]] || die "未获取到远端版本标签"

if [[ "$FORCE" -eq 0 ]] && ! version_gt "$remote_tag" "$local_ver"; then
    log "已是最新（本地 $local_ver / 远端 $remote_tag），无需更新。"
    exit 0
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
    log "检查模式：发现可更新版本 $local_ver -> $remote_tag（未做任何改动）。"
    exit 0
fi

stamp="$(date '+%Y%m%d-%H%M%S')"
backup_dir="$BACKUP_ROOT/update-$stamp"
stage_dir="$backup_dir/staging"
mkdir -p "$stage_dir"
log "下载 v$remote_tag 源码到暂存区（服务保持运行）..."
curl -fsSL --retry 3 --connect-timeout 15 \
    -o "$stage_dir/source.tar.gz" \
    "https://codeload.github.com/$REPO/tar.gz/refs/tags/v$remote_tag"

tar -xzf "$stage_dir/source.tar.gz" -C "$stage_dir"
src_dir="$(find "$stage_dir" -mindepth 1 -maxdepth 1 -type d ! -name staging | head -n 1)"
[[ -n "$src_dir" && -f "$src_dir/package.json" ]] || die "解压后的源码结构异常"

if [[ "$SKIP_SELFTEST" != "1" ]]; then
    log "在暂存区运行自检..."
    (cd "$src_dir" && "$NODE_BIN" server/src/main.js --selftest) | tail -n 5
fi

log "备份当前代码到：$backup_dir/current"
mkdir -p "$backup_dir/current" "$backup_dir/current/local-config"
cp -a "$INSTALL_DIR/server" "$INSTALL_DIR/web" "$INSTALL_DIR/scripts" \
      "$INSTALL_DIR/package.json" "$backup_dir/current/" 2>/dev/null || true
[[ -f "$INSTALL_DIR/README.md" ]] && cp -a "$INSTALL_DIR/README.md" "$backup_dir/current/"
# 密钥、device_id、管理口令、本地端口/监听配置都属于设备本地状态，单独留存
cp -a "$INSTALL_DIR/server/config/." "$backup_dir/current/local-config/" 2>/dev/null || true
# fork 专属文件显式备份（.gitattributes / .gitignore 不在 server|web|scripts 三目录内）
for rel in "${FORK_FILES[@]}"; do
    if [[ -f "$INSTALL_DIR/$rel" ]]; then
        mkdir -p "$backup_dir/current/$(dirname "$rel")"
        cp -a "$INSTALL_DIR/$rel" "$backup_dir/current/$rel"
    fi
done

rollback() {
    log "更新失败，正在回滚..."
    if [[ -d "$backup_dir/current" ]]; then
        cp -a "$backup_dir/current/server/." "$INSTALL_DIR/server/"
        cp -a "$backup_dir/current/web/." "$INSTALL_DIR/web/"
        cp -a "$backup_dir/current/scripts/." "$INSTALL_DIR/scripts/"
        cp -a "$backup_dir/current/package.json" "$INSTALL_DIR/package.json"
        [[ -f "$backup_dir/current/README.md" ]] && cp -a "$backup_dir/current/README.md" "$INSTALL_DIR/README.md"
        cp -a "$backup_dir/current/local-config/." "$INSTALL_DIR/server/config/" 2>/dev/null || true
        for rel in "${FORK_FILES[@]}"; do
            if [[ -f "$backup_dir/current/$rel" ]]; then
                mkdir -p "$INSTALL_DIR/$(dirname "$rel")"
                cp -a "$backup_dir/current/$rel" "$INSTALL_DIR/$rel"
            fi
        done
    fi
    systemctl restart "$SERVICE" || true
    log "已回滚并重启旧版本；备份保留在 $backup_dir"
}

log "切换代码（本地操作，秒级完成）..."
if ! {
    cp -a "$src_dir/server/." "$INSTALL_DIR/server/"
    cp -a "$src_dir/web/." "$INSTALL_DIR/web/"
    cp -a "$src_dir/scripts/." "$INSTALL_DIR/scripts/"
    cp -a "$src_dir/package.json" "$INSTALL_DIR/package.json"
    if [[ -f "$src_dir/README.md" ]]; then cp -a "$src_dir/README.md" "$INSTALL_DIR/README.md"; fi
    # 恢复设备本地配置与密钥（仓库里的 config.json 只是模板）
    cp -a "$backup_dir/current/local-config/." "$INSTALL_DIR/server/config/" 2>/dev/null || true
    # 恢复 fork 专属文件，确保上游更新不会覆盖 Windows 启动器 / 自动更新器
    for rel in "${FORK_FILES[@]}"; do
        if [[ -f "$backup_dir/current/$rel" ]]; then
            mkdir -p "$INSTALL_DIR/$(dirname "$rel")"
            cp -a "$backup_dir/current/$rel" "$INSTALL_DIR/$rel"
        fi
    done
}; then
    rollback
    exit 1
fi

# 本地状态文件绝不覆盖：配置、密钥、缓存、下载、Node 运行时
mkdir -p "$INSTALL_DIR/server/config"

log "重启服务：$SERVICE"
if ! systemctl restart "$SERVICE"; then
    rollback
    exit 1
fi

ready=0
for ((i = 1; i <= HEALTH_RETRIES; i++)); do
    if curl -fsS --max-time 3 "$HEALTH_URL" >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep "$HEALTH_INTERVAL"
done

if [[ "$ready" -ne 1 ]]; then
    log "健康检查未通过：$HEALTH_URL"
    rollback
    exit 1
fi

# 清理旧备份
find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'update-*' \
    | sort | head -n "-$KEEP_BACKUPS" \
    | while IFS= read -r old; do rm -rf -- "$old"; done

log "更新完成：$local_ver -> $remote_tag"
