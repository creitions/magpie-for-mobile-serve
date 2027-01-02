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
#
# 每一步输出都会写进日志（默认 /tmp/install-magpie.log，可用
# MAGPIE_INSTALL_LOG 覆盖）：终端与日志内容一致，中途失败也能拿到记录。
set -eu

# ---- 日志 ----
# 所有输出（人话 + 命令结果）都用 echo 写：既打到终端，也追加到日志文件。
# 这样每条日志都是一句能看懂的话，而不是 `sh -x` 那种 `+ curl -sI ...`
# 的 trace 行。日志默认 /tmp/install-magpie.log，可用 MAGPIE_INSTALL_LOG 覆盖。
MAGPIE_INSTALL_LOG=${MAGPIE_INSTALL_LOG:-/tmp/install-magpie.log}
: > "$MAGPIE_INSTALL_LOG" 2>/dev/null || true
# log: 写到终端 + 日志文件。永远不要因为日志写失败而中断脚本（用 || true）
log() {
    printf '%s\n' "$*"
    printf '%s\n' "$*" >> "$MAGPIE_INSTALL_LOG" 2>/dev/null || true
}
# log_err: 写到错误输出 + 日志文件（用于 die / on_exit）
log_err() {
    printf '%s\n' "$*" >&2
    printf '%s\n' "$*" >> "$MAGPIE_INSTALL_LOG" 2>/dev/null || true
}

KEY=${MAGPIE_KEY:-magpie_local_key_2026}
PORT=${MAGPIE_PORT:-3435}
BIN=${MAGPIE_BIN:-/usr/local/bin/magpie}
SCRIPT=${MAGPIE_LAUNCHER:-/usr/local/bin/magpiea}
WORK=${MAGPIE_HOME:-${HOME:-/root}/.magpie}
LOG=$WORK/web.log

# ---- 退出陷阱 ----
# set -e 下任何未捕获的非零退出都会静默结束脚本，用户只能看到一片空白。
# 这里把退出点（行号）和状态码打出来，并把已创建的对象清理掉。
# 用全局变量记录当前阶段名，便于定位。
PHASE="初始化"
CLEANUP_FILES=""
cleanup_paths() {
    for p in $CLEANUP_FILES; do rm -rf "$p" 2>/dev/null || true; done
}
on_exit() {
    rc=$?
    cleanup_paths
    if [ $rc -ne 0 ] && [ $rc -ne 1 ]; then
        log_err "错误: 脚本在「$PHASE」阶段退出，状态码 $rc（未被显式报告，见上）"
    fi
    # 把真实退出码写进日志最后一行
    if [ $rc -ne 0 ]; then
        log "rc=$rc"
    fi
    # 关键：on_exit 的返回值会变成脚本退出码，必须显式 return 原值。
    return $rc
}
trap on_exit EXIT
# 显式错误统一走 die（状态码 1，on_exit 不重复打印）
die() { log_err "错误: $*"; exit 1; }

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

# ---- 1. 环境检查 ----
PHASE="环境检查"
log "[1/5] 检查环境..."
arch=$(uname -m || echo unknown)
[ "$arch" = "aarch64" ] || [ "$arch" = "arm64" ] || die "本脚本用于 arm64，当前是 $arch"
# 缺依赖由脚本自己装（apk），不要留给用户一条手动命令。
# 一个包可能提供多个命令（如 busybox 提供 awk/unzip），所以按命令→包名映射装。
apk_install() {
    [ $# -gt 0 ] || return 0
    log "      安装依赖: $*"
    apk add --no-cache "$@" >/dev/null 2>&1 || \
        log "      [警告] apk add $* 失败"
}
ensure_cmd() {
    # $1=命令名 $2=提供它的 apk 包
    command -v "$1" >/dev/null 2>&1 && return 0
    apk_install "$2"
    command -v "$1" >/dev/null 2>&1
}

ensure_cmd curl curl     || die "curl 不可用（apk add curl 失败）"
ensure_cmd sha256sum busybox || die "sha256sum 不可用（Apk busybox 失败）"
ensure_cmd awk busybox   || die "awk 不可用（apk add busybox 失败）"
ensure_cmd unzip unzip   || die "unzip 不可用（apk add unzip 失败）"

mkdir -p "$WORK" || die "无法创建 $WORK"

# ---- 1.5 Bun 运行时（Alpine 用 musl 构建） ----
# 官网 https://bun.sh/docs/installation 写明：没有 glibc 的发行版（Alpine）
# 必须用 musl 二进制 bun-linux-aarch64-musl.zip；并且 musl 版 bun 链接了
# libstdc++.so.6（readelf -d 可见 NEEDED: libstdc++.so.6），Alpine 默认没有，
# 缺了就是截图里那条报错：
#   this system lacks libstdc++.so.6, which Bun needs
#   (on Alpine: apk add libstdc++ libgcc)
# 所以这里先补运行库，再装 bun，最后真跑一段 JS 验证（只 --version 不够，
# 缺库时 --version 也可能失败但只报 exit 127，看不出原因）。
PHASE="安装 Bun"
log "[1/5] 检查 / 安装 Bun 运行时..."

bun_deps() {
    # 缺库就补：apk 可能因网络失败，但别让 set -e 静默退出，交给后面的校验判断
    for pkg in libstdc++ libgcc; do
        if ! apk info -e "$pkg" >/dev/null 2>&1; then
            log "      安装 $pkg (Bun 运行库)..."
            apk add --no-cache "$pkg" >/dev/null 2>&1 || \
                log "      [警告] apk add $pkg 失败，稍后用校验确认"
        fi
    done
}

bun_ok() {
    # 用真实执行验证：能跑出结果才算可用
    out=$("$1" -e 'console.log("ok")' 2>/dev/null || true)
    [ "$out" = "ok" ]
}

# 找现成的 bun：$PATH、~/.bun/bin、/usr/local/bin
BUN=""
for c in "$(command -v bun 2>/dev/null || true)" "$HOME/.bun/bin/bun" "/usr/local/bin/bun"; do
    [ -n "$c" ] && [ -x "$c" ] || continue
    if bun_ok "$c"; then BUN=$c; break; fi
done

if [ -z "$BUN" ]; then
    bun_deps
    BUN_DL=$(mktemp -d 2>/dev/null || echo /tmp/bun.$$) || die "无法创建临时目录"
    CLEANUP_FILES="$CLEANUP_FILES $BUN_DL"
    # 按官网给的 musl 直链下载；github 直连失败就走镜像
    BUN_URL="https://github.com/oven-sh/bun/releases/latest/download/bun-linux-aarch64-musl.zip"
    OK=0
    for pre in "" "https://gh.nxnow.top/" "https://gh-proxy.com/" "https://ghproxy.net/" "https://hk.gh-proxy.com/"; do
        log "      下载 Bun: ${pre:-直连} $BUN_URL"
        if curl -fsSL -m 300 -o "$BUN_DL/bun.zip" "${pre}$BUN_URL" 2>/dev/null; then OK=1; break; fi
    done
    [ "$OK" = 1 ] || die "Bun 下载失败（github 与镜像都不可用），请检查网络后再试"
    unzip -o -q "$BUN_DL/bun.zip" -d "$BUN_DL" || die "解压 Bun 失败，请确认已安装 unzip"

    # 解出来是 bun-linux-aarch64-musl/bun
    bun_bin=$(find "$BUN_DL" -type f -name bun 2>/dev/null | head -1 || true)
    [ -n "$bun_bin" ] || die "解压后找不到 bun 可执行文件"
    mkdir -p "$HOME/.bun/bin" || die "无法创建 $HOME/.bun/bin"
    install -m 755 "$bun_bin" "$HOME/.bun/bin/bun" || die "安装 bun 到 $HOME/.bun/bin 失败"
    # 放到 PATH 里
    ln -sf "$HOME/.bun/bin/bun" /usr/local/bin/bun 2>/dev/null || cp "$HOME/.bun/bin/bun" /usr/local/bin/bun || die "无法链接 bun 到 /usr/local/bin"
    BUN=/usr/local/bin/bun
fi

# 装完再补一次库（万一是先有 bun 缺库）
if ! bun_ok "$BUN"; then
    bun_deps
fi

# 最终校验：版本号 + 真跑 JS；不行就自己补依赖再试一次
if ! bun_ok "$BUN"; then
    bun_err=$("$BUN" -e 'console.log(1)' 2>&1 | head -3 || true)
    log "      Bun 校验失败：$bun_err"
    log "      自动补装 libstdc++ libgcc 后重试..."
    apk update >/dev/null 2>&1 || true
    apk_install libstdc++ libgcc
    if ! bun_ok "$BUN"; then
        bun_err=$("$BUN" -e 'console.log(1)' 2>&1 | head -5 || true)
        die "Bun 仍不可用：$bun_err
    (已尝试 apk add libstdc++ libgcc，请检查 /etc/apk/repositories)"
    fi
fi
BUN_VER=$("$BUN" --version 2>/dev/null || echo unknown)
log "      Bun $BUN_VER 就绪 ($BUN)"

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

# 所有 curl 都带 `|| true` 兜底：curl 超时返回 28，在 set -e 下会让整个脚本
# 直接退出。返回值解析交给 awk，失败就当作探测失败（返回 1），不影响流程。
probe() {
    url=$1
    out=$(curl -s -L -m "$PROBE_TIMEOUT" --max-time "$PROBE_TIMEOUT" \
            -r "0-$((PROBE_BYTES - 1))" -o /dev/null \
            -w '%{http_code} %{size_download} %{time_total}' "$url" 2>/dev/null || true)
    rc=$(printf '%s' "$out" | awk '{print $1}')
    n=$(printf '%s' "$out" | awk '{print $2}')
    t=$(printf '%s' "$out" | awk '{print $3}')
    case "$rc" in 200|206) ;; *) return 1 ;; esac
    # 30s 内至少拿到 3MB 才认这个源可用；否则视为太慢/失败
    awk -v n="${n:-0}" -v m="$PROBE_MIN" 'BEGIN{exit !(n >= m)}' || return 1
    awk -v n="$n" -v t="$t" 'BEGIN{printf "%d\n", (t>0 ? n/t : 0)}' || return 1
}

# 单个地址最多试 2 次，取最大速率；都失败返回非 0
probe_retry() {
    best=""
    i=0
    while [ $i -lt 2 ]; do
        if t=$(probe "$1" "${2:-$PROBE_MIN}"); then
            if [ -z "$best" ] || awk "BEGIN{exit !($t > $best)}"; then best="$t"; fi
            i=2
        else
            i=$((i+1))
        fi
    done
    [ -n "$best" ] || return 1
    echo "$best"
}

PHASE="获取版本号"
log "[2/5] 获取版本并测试所有候选源..."
LATEST_PATH="https://github.com/yetone/magpie-releases/releases/latest"

# 测速要一个具体版本的 release 资源，先拿 tag（不依赖测速，避免循环依赖）
# curl 的退出码用 `|| true` 吞掉，是否能拿到 tag 由 awk 解析结果决定。
get_version() {
    v=$(curl -sI -L -m 15 -o /dev/null -w '%{url_effective}' "$1" 2>/dev/null \
        | awk -F'releases/tag/' 'NF>1{print $2; exit}' \
        | awk -F'[?&/]' '{print $1}' || true)
    [ -n "$v" ] && { echo "$v"; return 0; }
    return 1
}
PROBE_VERSION=""
# 逐个源拿 tag（直连 + 全部镜像，每个最多试 2 次）
for pre in $DIRECT_SOURCES $MIRRORS; do
    i=0
    while [ $i -lt 2 ]; do
        if PROBE_VERSION=$(get_version "${pre}$LATEST_PATH"); then
            log "      探测版本: $PROBE_VERSION (来自 $pre)"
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
PHASE="解析测速资产"
PROBE_ASSET=""
SUMS_TMP=$(mktemp) || die "mktemp 失败"
CLEANUP_FILES="$CLEANUP_FILES $SUMS_TMP"
for pre in "" "https://ghproxy.net/" "https://gh-proxy.com/" "https://hk.gh-proxy.com/"; do
    curl -s -L -m 20 -o "$SUMS_TMP" \
        "${pre}https://github.com/yetone/magpie-releases/releases/download/${PROBE_VERSION}/SHA256SUMS" \
        2>/dev/null || true
    PROBE_ASSET=$(awk '$2 ~ /^magpie-cli-linux-arm64\.from-.*\.zst$/ {print $2; exit}' \
        "$SUMS_TMP" 2>/dev/null || true)
    [ -n "$PROBE_ASSET" ] && break
done
rm -f "$SUMS_TMP"
[ -n "$PROBE_ASSET" ] || PROBE_ASSET="magpie-cli-linux-arm64"
log "      测速负载: $PROBE_ASSET 的前 ${PROBE_BYTES} 字节"
PROBE_BASE="https://github.com/yetone/magpie-releases/releases/download/${PROBE_VERSION}/${PROBE_ASSET}"

# 排名：每行 "速率 前缀"，按速率降序。不是只留最快的一个。
PHASE="测速排名"
RANK=$(mktemp) || die "mktemp 失败"
CLEANUP_FILES="$CLEANUP_FILES $RANK"
: > "$RANK"
for m in $DIRECT_SOURCES $MIRRORS; do
    if t=$(probe_retry "${m}$PROBE_BASE"); then
        mb=$(awk -v s="$t" 'BEGIN{printf "%.2f", s/1048576}')
        log "      可用  $m  (${mb} MB/s)"
        printf '%d %s\n' "$t" "$m" >> "$RANK"
    else
        log "      失败  $m"
    fi
done
[ -s "$RANK" ] || die "所有候选源都不可用，请检查网络"
# head 会提前关闭管道（SIGPIPE），不能让它触发 set -e —— 全部 `|| true` + awk 兜底。
SORTED=$(sort -rn "$RANK" || true)
best_m=$(printf '%s\n' "$SORTED" | awk 'NR==1{print $2}' || true)
best_t=$(printf '%s\n' "$SORTED" | awk 'NR==1{print $1}' || true)
mb=$(awk -v s="$best_t" 'BEGIN{printf "%.2f", s/1048576}' || true)
n_ok=$(printf '%s\n' "$SORTED" | awk 'NF{n++} END{print n+0}' || true)
log "      最快源: $best_m (${mb} MB/s)，共 $n_ok 个可用源"

# ---- 3. 确定版本 ----
PHASE="获取校验值"
log "[3/5] 确认版本..."
# 第 2 步已经为测速拿过 tag，复用它；releases/latest 的指向不会在几秒内变
VERSION=$PROBE_VERSION
log "      最新版本: $VERSION"

# 该版本的 SHA256SUMS 里取 linux-arm64 的校验值。
# 网络失败 / 空结果都返回空串，由调用方判断 —— 函数本身不能因为 curl 非零
# 就让 set -e 把整个脚本干掉。
fetch_sums() {
    curl -s -L -m 20 "$1" 2>/dev/null \
        | awk '$2=="magpie-cli-linux-arm64"{print $1; exit}' || true
}
GH_REL="https://github.com/yetone/magpie-releases/releases/download/$VERSION"
SHA256=""
# 按排名顺序试，直连最后兜底
for m in $(printf '%s\n' "$SORTED" | awk '{print $2}'); do
    SHA256=$(fetch_sums "${m}${GH_REL}/SHA256SUMS") || true
    [ -n "$SHA256" ] && { log "      SHA256: $SHA256"; break; }
done
if [ -z "$SHA256" ]; then
    SHA256=$(fetch_sums "${GH_REL}/SHA256SUMS") || true
    [ -n "$SHA256" ] && log "      SHA256: $SHA256"
fi
[ -n "$SHA256" ] || die "无法获取 $VERSION 的 SHA256SUMS"

# ---- 4. 按排名顺序尝试下载，第一个成功的就用 ----
PHASE="下载并安装"
CUR_VER=$("$BIN" --version 2>/dev/null || true)
if [ "$CUR_VER" = "magpie ${VERSION#v}" ]; then
    log "[4/5] magpie ${VERSION#v} 已安装，跳过下载"
else
    log "[4/5] 下载 magpie $VERSION (arm64)..."
    TMP=$(mktemp -d) || die "mktemp -d 失败"
    CLEANUP_FILES="$CLEANUP_FILES $TMP"
    INSTALLED=0
    for m in $(printf '%s\n' "$SORTED" | awk '{print $2}'); do
        SRC="${m}${GH_REL}/magpie-cli-linux-arm64"
        log "      尝试 $SRC"
        # curl 失败 / 校验失败都要继续下一轮，不能退出 —— `if` 条件里的非零
        # 状态不会触发 set -e，但 sha256sum 那半段用 `if ...; then` 包住更稳。
        if curl -fsSL -C - --retry 3 --retry-delay 2 --retry-all-errors \
                -o "$TMP/magpie" "$SRC" 2>/dev/null; then
            if printf '%s  %s\n' "$SHA256" "$TMP/magpie" | sha256sum -c - >/dev/null 2>&1; then
                install -m 755 "$TMP/magpie" "$BIN" || die "安装到 $BIN 失败"
                INSTALLED=1
                break
            fi
        fi
        log "      × 该源下载或校验失败，换下一个源"
        rm -f "$TMP/magpie"
    done
    [ "$INSTALLED" = 1 ] || die "所有源都下载/校验失败，请稍后重试（支持断点续传，重跑即可继续）"
    rm -rf "$TMP"
    log "      已安装 $("$BIN" --version 2>/dev/null || echo '(版本未知)')"
fi

# ---- 5. 生成 magpiea ----
PHASE="生成启动脚本"
log "[5/5] 生成 $SCRIPT ..."
cat > "$SCRIPT" <<EOF || die "写入 $SCRIPT 失败"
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
PHASE="启动服务"
log "启动 magpie web ..."
mkdir -p "$WORK"
# 启动脚本自己的输出也要进日志：先捕获到临时文件，再同时打到终端和日志，
# 这样能拿到真实退出码（管道里 $? 是 tee 的）。
START_TMP=$(mktemp 2>/dev/null || echo /tmp/start.$$) || START_TMP=/tmp/start.$$
CLEANUP_FILES="$CLEANUP_FILES $START_TMP"
if "$SCRIPT" > "$START_TMP" 2>&1; then _start_rc=0; else _start_rc=$?; fi
while IFS= read -r _l; do log "$_l"; done < "$START_TMP"
[ "$_start_rc" = 0 ] || die "启动 $SCRIPT 失败，请查看 $LOG"

log "完成。以后直接敲 magpiea 即可启动。"
log "管理页: http://127.0.0.1:$PORT/?k=$KEY"
log "网关:   http://127.0.0.1:3425"
log "日志:   $LOG"
# 日志最后一行写 rc=0，方便用 grep 判断这次安装是否成功
log "rc=0"
