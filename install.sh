#!/bin/sh
# install-magpie-alpine.sh
# 在 Alpine Linux (arm64) 上安装 magpie CLI 并生成 magpiea 启动命令
# 用法: sh install-magpie-alpine.sh
set -e

VERSION=v0.1.8185
KEY=magpie_local_key_2026
PORT=3435
BIN=/usr/local/bin/magpie
SCRIPT=/usr/local/bin/magpiea
LOG=/var/minis/workspace/magpie/web.log
WORK=/var/minis/workspace/magpie

die() { echo "错误: $*" >&2; exit 1; }

# ---- 1. 环境检查 ----
[ "$(uname -m)" = "aarch64" ] || [ "$(uname -m)" = "arm64" ] || die "本脚本用于 arm64，当前是 $(uname -m)"
command -v curl >/dev/null 2>&1 || die "缺少 curl，请先: apk add --no-cache curl"
command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum"

# ---- 2. 下载 magpie CLI ----
if [ "$(magpie --version 2>/dev/null || true)" = "magpie 0.1.8185" ]; then
    echo "[1/3] magpie 0.1.8185 已安装，跳过下载"
else
    echo "[1/3] 下载 magpie $VERSION (arm64)..."
    TMP=$(mktemp -d)
    URL="https://hk.gh-proxy.com/https://github.com/yetone/magpie-releases/releases/download/$VERSION/magpie-cli-linux-arm64"
    curl -fsSL -C - --retry 5 --retry-delay 2 --retry-all-errors -o "$TMP/magpie" "$URL" \
        || die "下载失败，请重试（支持断点续传，重跑即可继续）"
    echo "5e736e70a8155e0d7430f8ca5659e71c1a02557844b0652eaedc2666de9b4e7f  $TMP/magpie" | sha256sum -c - \
        || die "sha256 校验失败"
    install -m 755 "$TMP/magpie" "$BIN" || die "安装到 $BIN 失败"
    rm -rf "$TMP"
    echo "      已安装 $($BIN --version)"
fi

# ---- 3. 生成 magpiea ----
echo "[2/3] 生成 $SCRIPT ..."
cat > "$SCRIPT" <<EOF
#!/bin/sh
# magpiea — 启动 magpie 网页管理服务（含网关）
KEY=magpie_local_key_2026
PORT=3435
LOG=$LOG
mkdir -p \$(dirname \$LOG)
pkill -x magpie >/dev/null 2>&1; sleep 1
MAGPIE_WEB_KEY=\$KEY nohup /usr/local/bin/magpie web --addr 127.0.0.1:\$PORT --no-open >\$LOG 2>&1 &
sleep 3
echo "magpie web: http://127.0.0.1:\$PORT/?k=\$KEY"
echo "gateway   : http://127.0.0.1:3425"
EOF
chmod 755 "$SCRIPT"

# ---- 4. 启动 ----
echo "[3/3] 启动 magpie web ..."
mkdir -p "$WORK"
"$SCRIPT"

echo
echo "完成。以后直接敲 magpiea 即可启动。"
echo "管理页: http://127.0.0.1:$PORT/?k=$KEY"
echo "网关:   http://127.0.0.1:3425"
