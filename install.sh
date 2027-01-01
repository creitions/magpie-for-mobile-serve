#!/bin/sh
# install-magpie-alpine.sh
# 在 Alpine Linux (arm64) 上安装 magpie CLI 并生成 magpiea 启动命令
# 用法: sh install-magpie-alpine.sh
#
# 下载源策略（全程只保证能真正下到文件）：
#   - 所有候选 URL 都直接探测「真实下载地址」，必须 GET 到 >=200 字节才算可用
#   - 候选顺序：github.com 直连 → raw.githubusercontent.com 直连 →
#     各镜像（releases 地址 / raw 前缀地址）
#   - 直连源可用就用最快的直连；否则用最快的镜像
set -e

VERSION=v0.1.8185
KEY=magpie_local_key_2026
PORT=3435
BIN=/usr/local/bin/magpie
SCRIPT=/usr/local/bin/magpiea
LOG=/var/minis/workspace/magpie/web.log
WORK=/var/minis/workspace/magpie

GH_URL="https://github.com/yetone/magpie-releases/releases/download/$VERSION/magpie-cli-linux-arm64"
OFFICIAL_URL="https://usemagpie.ai/files/$VERSION/magpie-cli-linux-arm64"
RAW_PROBE="https://raw.githubusercontent.com/yetone/magpie-releases/main/README.md"
SHA256=5e736e70a8155e0d7430f8ca5659e71c1a02557844b0652eaedc2666de9b4e7f

MIRRORS="
https://ghproxy.net/
https://gh-proxy.com/
https://hk.gh-proxy.com/
https://ghfast.top/
https://gh.nxnow.top/
https://gh.catmak.name/
"

die() { echo "错误: $*" >&2; exit 1; }

# 探测一个 URL：限时 6 秒拉取真实数据，返回码 200/206、拿到 >=256KB 且不是 HTML 页面才算可用
# 成功时输出「下载速率 B/s」，失败返回非 0（只用于比较各源，绝对值不代表真实下载速度）
probe() {
    min=${2:-262144}
    out=$(curl -s -L -m 6 --max-time 6 -o /dev/null -w '%{http_code} %{size_download} %{time_total} %{content_type}' "$1" 2>/dev/null)
    rc=$(printf '%s' "$out" | awk '{print $1}')
    n=$(printf '%s' "$out" | awk '{print $2}')
    t=$(printf '%s' "$out" | awk '{print $3}')
    ct=$(printf '%s' "$out" | awk '{print $4}')
    case "$ct" in text/html*) return 1 ;; esac
    case "$rc" in 200|206) ;; *) return 1 ;; esac
    [ "${n:-0}" -ge "$min" ] || return 1
    awk -v n="$n" -v t="$t" 'BEGIN{printf "%d\n", (t>0 ? n/t : 0)}'
}

# ---- 1. 环境检查 ----
[ "$(uname -m)" = "aarch64" ] || [ "$(uname -m)" = "arm64" ] || die "本脚本用于 arm64，当前是 $(uname -m)"
command -v curl >/dev/null 2>&1 || die "缺少 curl，请先: apk add --no-cache curl"
command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum"

# ---- 2. 选择下载源 ----
# 探测一个地址，最多试 3 次（镜像时好时坏，单次失败不算数）
# 成功输出 3 次里最大的下载速率（B/s）
probe_retry() {
    best=""
    i=0
    while [ $i -lt 3 ]; do
        if t=$(probe "$1" "${2:-}"); then
            if [ -z "$best" ] || awk "BEGIN{exit !($t > $best)}"; then best="$t"; fi
            i=3
        else
            i=$((i+1))
        fi
    done
    [ -n "$best" ] || return 1
    echo "$best"
}

# 记录一个候选；$1 = 真实下载地址
pick_best() {
    if t=$(probe_retry "$1" "${2:-}"); then
        mb=$(awk -v s="$t" 'BEGIN{printf "%.2f", s/1048576}')
        echo >&2 "      可用  $1  (${mb} MB/s)"
        if [ -z "$best_t" ] || awk "BEGIN{exit !($t > $best_t)}"; then
            best_src="$1"; best_t="$t"
        fi
    else
        echo >&2 "      失败  $1"
    fi
}

choose_source() {
    echo >&2 "[0/3] 测试下载源..."
    best_src=""; best_t=""

    # 直连候选：官方站 → github.com（只有真能拉到字节才算）
    pick_best "$OFFICIAL_URL" 65536
    pick_best "$GH_URL" 65536
    # raw 直连：只用于判断网络是否通畅，下载地址仍是 releases
    if t=$(probe_retry "$RAW_PROBE" 4096); then
        echo >&2 "      raw 直连可用（README 能拉到）"
    else
        echo >&2 "      raw 直连失败"
    fi

    # 直连可用就不用镜像
    if [ -n "$best_src" ]; then
        echo "$best_src"
        return
    fi

    echo >&2 "      直连均不可用，逐个测试镜像..."
    for m in $MIRRORS; do
        pick_best "${m}${GH_URL}"
    done
    [ -n "$best_src" ] || die "无可用下载源（直连和所有镜像都失败），请检查网络"
    mb=$(awk -v s="$best_t" 'BEGIN{printf "%.2f", s/1048576}')
    echo >&2 "      选择最快镜像: $best_src (${mb} MB/s)"
    echo "$best_src"
}
SRC=$(choose_source)
echo "      下载地址: $SRC"

# ---- 3. 下载 magpie CLI ----
if [ "$(magpie --version 2>/dev/null || true)" = "magpie 0.1.8185" ]; then
    echo "[1/3] magpie 0.1.8185 已安装，跳过下载"
else
    echo "[1/3] 下载 magpie $VERSION (arm64)..."
    TMP=$(mktemp -d)
    curl -fsSL -C - --retry 5 --retry-delay 2 --retry-all-errors -o "$TMP/magpie" "$SRC" \
        || die "下载失败，请重试（支持断点续传，重跑即可继续）"
    echo "$SHA256  $TMP/magpie" | sha256sum -c - \
        || die "sha256 校验失败"
    install -m 755 "$TMP/magpie" "$BIN" || die "安装到 $BIN 失败"
    rm -rf "$TMP"
    echo "      已安装 $($BIN --version)"
fi

# ---- 4. 生成 magpiea ----
echo "[2/3] 生成 $SCRIPT ..."
cat > "$SCRIPT" <<EOF
#!/bin/sh
# magpiea — 启动 magpie 网页管理服务（含网关）
KEY=$KEY
PORT=$PORT
LOG=$LOG
mkdir -p \$(dirname \$LOG)
pkill -x magpie >/dev/null 2>&1; sleep 1
MAGPIE_WEB_KEY=\$KEY nohup /usr/local/bin/magpie web --addr 127.0.0.1:\$PORT --no-open >\$LOG 2>&1 &
sleep 3
echo "magpie web: http://127.0.0.1:\$PORT/?k=\$KEY"
echo "gateway   : http://127.0.0.1:3425"
EOF
chmod 755 "$SCRIPT"

# ---- 5. 启动 ----
echo "[3/3] 启动 magpie web ..."
mkdir -p "$WORK"
"$SCRIPT"

echo
echo "完成。以后直接敲 magpiea 即可启动。"
echo "管理页: http://127.0.0.1:$PORT/?k=$KEY"
echo "网关:   http://127.0.0.1:3425"
