#!/bin/sh
# install-magpie-alpine.sh
# 在 Alpine Linux (arm64) 上安装 magpie CLI 并生成 magpiea 启动命令
# 用法: sh install-magpie-alpine.sh
#
# 流程：
#   1. 环境检查
#   2. 测试所有候选源（直连 + 镜像），按下载速率排名（保留完整排名，不只最快一个）
#   3. 获取最新版本号 + 该版本 magpie-cli-linux-arm64 的 SHA256
#   4. 按排名顺序逐个尝试下载，第一个成功且校验通过的就装
#   5. 生成 magpiea 启动脚本并启动
set -eu

KEY=${MAGPIE_KEY:-magpie_local_key_2026}
PORT=${MAGPIE_PORT:-3435}
BIN=${MAGPIE_BIN:-/usr/local/bin/magpie}
SCRIPT=${MAGPIE_LAUNCHER:-/usr/local/bin/magpiea}
WORK=${MAGPIE_HOME:-${HOME:-/root}/.magpie}
LOG=$WORK/web.log

# 直连源（无前缀）
DIRECT_SOURCES="
https://github.com/
https://usemagpie.ai/
"
# 镜像源（前缀拼接在 github 地址之前）
MIRRORS="
https://ghproxy.net/
https://gh-proxy.com/
https://hk.gh-proxy.com/
https://ghfast.top/
https://gh.nxnow.top/
https://gh.catmak.name/
"

die() { echo "错误: $*" >&2; exit 1; }

# ---- 1. 环境检查 ----
echo "[1/5] 检查环境..."
[ "$(uname -m)" = "aarch64" ] || [ "$(uname -m)" = "arm64" ] || die "本脚本用于 arm64，当前是 $(uname -m)"
command -v curl >/dev/null 2>&1 || die "缺少 curl，请先: apk add --no-cache curl"
command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum"

mkdir -p "$WORK"

# ---- 2. 测试节点 ----
# 用「真实 release 资源」的前 5MB 做负载，而不是 tiny 的 HTML 页面：
# 小文件的速率包含 TCP 握手 / TLS 建连 / 302 跳转等固定开销，排名失真；
# 5MB 已足够让稳态吞吐占主导（10MB/s 时约 0.5s，1MB/s 时约 5s）。
# 用 Range 请求只取前缀，不下载整个 ~130MB 资源。
# 注意：不强制要求 content_type —— 部分镜像返回空或 application/octet-stream，
# 只要 HTTP 200/206 且拿到足够字节就算可用。
PROBE_BYTES=5242880   # 5MB —— 请求的区间大小
PROBE_TIMEOUT=30      # 30s 超时
PROBE_MIN=3145728     # 判可用/算速率的阈值：至少 3MB

probe() {
    url=$1
    min=${2:-$PROBE_MIN}
    out=$(curl -s -L -m $PROBE_TIMEOUT --max-time $PROBE_TIMEOUT -r 0-$((PROBE_BYTES - 1)) -o /dev/null \
        -w '%{http_code} %{size_download} %{time_total}' "$url" 2>/dev/null)
    rc=$(printf '%s' "$out" | awk '{print $1}')
    n=$(printf '%s' "$out" | awk '{print $2}')
    t=$(printf '%s' "$out" | awk '{print $3}')
    case "$rc" in 200|206) ;; *) return 1 ;; esac
    # 30s 内至少拿到 3MB 才认这个源可用；否则视为太慢/失败
    [ "${n:-0}" -ge "$min" ] || return 1
    awk -v n="$n" -v t="$t" 'BEGIN{printf "%d\n", (t>0 ? n/t : 0)}'
}

# 单个地址最多试 2 次，取最大速率；都失败返回非 0
probe_retry() {
    best=""
    i=0
    while [ $i -lt 2 ]; do
        if t=$(probe "$1" "${2:-$PROBE_BYTES}"); then
            if [ -z "$best" ] || awk "BEGIN{exit !($t > $best)}"; then best="$t"; fi
            i=2
        else
            i=$((i+1))
        fi
    done
    [ -n "$best" ] || return 1
    echo "$best"
}

echo "[2/5] 获取版本并测试所有候选源..."
LATEST_PATH="https://github.com/yetone/magpie-releases/releases/latest"

# 测速要一个具体版本的 release 资源，先拿 tag（不依赖测速，避免循环依赖）
get_version() {
    v=$(curl -sI -L -m 15 -o /dev/null -w '%{url_effective}' "$1" 2>/dev/null \
        | awk -F'releases/tag/' 'NF>1{print $2; exit}' \
        | awk -F'[?&/]' '{print $1}')
    [ -n "$v" ] && { echo "$v"; return 0; }
    return 1
}
PROBE_VERSION=""
# 逐个源拿 tag（直连 + 全部镜像，每个最多试 2 次）
for pre in $DIRECT_SOURCES $MIRRORS; do
    i=0
    while [ $i -lt 2 ]; do
        if PROBE_VERSION=$(get_version "${pre}$LATEST_PATH"); then
            echo "      探测版本: $PROBE_VERSION (来自 $pre)"
            break
        fi
        i=$((i+1))
    done
    [ -n "$PROBE_VERSION" ] && break
done
[ -n "$PROBE_VERSION" ] || die "无法获取最新版本号，请检查网络"

# 该版本的一个 ~7-8MB 的 delta 资源（比完整 arm64 二进制小得多，又够大能做
# 5MB 的测速负载）。delta 文件名带「上一版号」，所以先看该版本有哪些 delta 资源：
# 取 magpie-cli-linux-arm64.from-*.zst 中第一个存在的；取不到就退回完整二进制
# （只在 Range 下取前 5MB，不会真下 120MB）。
PROBE_ASSET=""
SUMS_TMP=$(mktemp)
for pre in "" "https://gh-proxy.com/" "https://hk.gh-proxy.com/"; do
    curl -s -L -m 20 -o "$SUMS_TMP" "${pre}https://github.com/yetone/magpie-releases/releases/download/${PROBE_VERSION}/SHA256SUMS" 2>/dev/null
    PROBE_ASSET=$(awk '$2 ~ /^magpie-cli-linux-arm64\.from-.*\.zst$/ {print $2; exit}' "$SUMS_TMP" 2>/dev/null)
    [ -n "$PROBE_ASSET" ] && break
done
rm -f "$SUMS_TMP"
[ -n "$PROBE_ASSET" ] || PROBE_ASSET="magpie-cli-linux-arm64"
echo "      测速负载: $PROBE_ASSET 的前 ${PROBE_BYTES} 字节"
PROBE_BASE="https://github.com/yetone/magpie-releases/releases/download/${PROBE_VERSION}/${PROBE_ASSET}"

# 排名：每行 "速率 前缀"，按速率降序。不是只留最快的一个。
RANK=$(mktemp)
trap 'rm -f "$RANK"' EXIT
: > "$RANK"
for m in $DIRECT_SOURCES $MIRRORS; do
    if t=$(probe_retry "${m}$PROBE_BASE"); then
        mb=$(awk -v s="$t" 'BEGIN{printf "%.2f", s/1048576}')
        echo "      可用  $m  (${mb} MB/s)"
        printf '%d %s\n' "$t" "$m" >> "$RANK"
    else
        echo "      失败  $m"
    fi
done
[ -s "$RANK" ] || die "所有候选源都不可用，请检查网络"
SORTED=$(sort -rn "$RANK")
best_m=$(echo "$SORTED" | head -1 | awk '{print $2}')
best_t=$(echo "$SORTED" | head -1 | awk '{print $1}')
mb=$(awk -v s="$best_t" 'BEGIN{printf "%.2f", s/1048576}')
echo "      最快源: $best_m (${mb} MB/s)，共 $(echo "$SORTED" | wc -l | tr -d ' ') 个可用源"

# ---- 3. 确定版本 ----
echo "[3/5] 确认版本..."
# 第 2 步已经为测速拿过 tag，复用它；若测速前拿的是镜像跳转，也可能是旧值，
# 所以这里直接用同一个 tag（releases/latest 的指向不会在几秒内变）
VERSION=$PROBE_VERSION
echo "      最新版本: $VERSION"

# 该版本的 SHA256SUMS 里取 linux-arm64 的校验值
fetch_sums() {
    curl -s -L -m 20 "$1" 2>/dev/null | awk '$2=="magpie-cli-linux-arm64"{print $1; exit}'
}
GH_REL="https://github.com/yetone/magpie-releases/releases/download/$VERSION"
SHA256=""
for u in "${best_m}${GH_REL}/SHA256SUMS" "$GH_REL/SHA256SUMS"; do
    SHA256=$(fetch_sums "$u") || true
    [ -n "$SHA256" ] && { echo "      SHA256: $SHA256"; break; }
done
[ -n "$SHA256" ] || die "无法获取 $VERSION 的 SHA256SUMS"

# ---- 4. 按排名顺序尝试下载，第一个成功的就用 ----
if [ "$("$BIN" --version 2>/dev/null || true)" = "magpie ${VERSION#v}" ]; then
    echo "[4/5] magpie ${VERSION#v} 已安装，跳过下载"
else
    echo "[4/5] 下载 magpie $VERSION (arm64)..."
    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT
    INSTALLED=0
    for m in $(echo "$SORTED" | awk '{print $2}'); do
        SRC="${m}${GH_REL}/magpie-cli-linux-arm64"
        echo "      尝试 $SRC"
        if curl -fsSL -C - --retry 3 --retry-delay 2 --retry-all-errors \
                -o "$TMP/magpie" "$SRC" 2>/dev/null \
            && echo "$SHA256  $TMP/magpie" | sha256sum -c - >/dev/null 2>&1; then
            install -m 755 "$TMP/magpie" "$BIN" || die "安装到 $BIN 失败"
            INSTALLED=1
            break
        fi
        echo "      × 该源下载或校验失败，换下一个源"
        rm -f "$TMP/magpie"
    done
    [ "$INSTALLED" = 1 ] || die "所有源都下载/校验失败，请稍后重试（支持断点续传，重跑即可继续）"
    rm -rf "$TMP"
    echo "      已安装 $("$BIN" --version)"
fi

# ---- 5. 生成 magpiea ----
echo "[5/5] 生成 $SCRIPT ..."
cat > "$SCRIPT" <<EOF
#!/bin/sh
# magpiea — 启动 magpie 网页管理服务（含网关）
KEY=$KEY
PORT=$PORT
LOG=$LOG
mkdir -p \$(dirname \$LOG)
# 优先用 pgrep/pkill；PRoot 沙箱下没有 /proc 可能失效，退回扫描 /proc/*/comm
pkill -x magpie >/dev/null 2>&1 || true
sleep 1
if pgrep -x magpie >/dev/null 2>&1; then
    for p in /proc/[0-9]*; do
        [ -r "\$p/comm" ] || continue
        if [ "\$(cat "\$p/comm" 2>/dev/null)" = "magpie" ]; then
            kill "\${p#/proc/}" 2>/dev/null || true
        fi
    done
    sleep 1
fi
MAGPIE_WEB_KEY=\$KEY nohup /usr/local/bin/magpie web --addr 127.0.0.1:\$PORT --no-open >\$LOG 2>&1 &
sleep 3
echo "magpie web: http://127.0.0.1:\$PORT/?k=\$KEY"
echo "gateway   : http://127.0.0.1:3425"
EOF
chmod 755 "$SCRIPT"

# ---- 启动 ----
echo "启动 magpie web ..."
mkdir -p "$WORK"
"$SCRIPT"

echo
echo "完成。以后直接敲 magpiea 即可启动。"
echo "管理页: http://127.0.0.1:$PORT/?k=$KEY"
echo "网关:   http://127.0.0.1:3425"
echo "日志:   $LOG"
