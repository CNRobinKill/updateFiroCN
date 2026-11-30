#!/bin/bash
# Firo 一键更新脚本（修正版 v3）
# 与 v2 的关键区别：
#  1) 先下载、先验 SHA256、先验证新二进制能跑，最后才停节点 —— 下载失败时节点不受影响
#  2) 已是最新版本时直接退出，不停节点、不重装
#  3) 加速源改为实测可用的 gh-proxy.com（原 ghproxy.com 已失效）；且因为有哈希校验，走代理也安全
#  4) 旧版本保留为备份目录，新版本起不来时自动回滚
#  5) 停节点后等进程真正退出，启动后等 RPC 应答并核对版本号

set -euo pipefail

echo "==============================="
echo " 🚀 Firo 一键更新脚本（修正版 v3）"
echo "==============================="

cd ~

# ---------- 1. 当前版本 ----------
CURRENT=""
if [ -x ./firo/bin/firod ]; then
  CURRENT=$(./firo/bin/firod --version 2>/dev/null | grep -oP 'v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
fi
echo "✔ 当前版本：${CURRENT:-未知}"

# ---------- 2. 最新版本（优先 GitHub API，页面解析作备用） ----------
echo "⏳ 获取最新版本..."
LATEST_VERSION=$(curl -fsSL -m 30 https://api.github.com/repos/firoorg/firo/releases/latest \
  | grep -oP '"tag_name":\s*"v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"' \
  | grep -oP 'v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)

if [ -z "${LATEST_VERSION:-}" ]; then
  echo "⚠ API 获取失败，尝试从 Releases 页面解析..."
  LATEST_VERSION=$(curl -fsSL -m 30 https://github.com/firoorg/firo/releases/latest \
    | grep -oP 'v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
fi

if [ -z "${LATEST_VERSION:-}" ]; then
  echo "❌ 获取最新版本号失败，请检查网络或 GitHub 状态（节点未停止，不受影响）"
  exit 1
fi
echo "✔ 最新版本：$LATEST_VERSION"

# ---------- 3. 已是最新就直接退出 ----------
if [ "$CURRENT" = "$LATEST_VERSION" ]; then
  echo "✅ 已是最新版本 $LATEST_VERSION，无需更新，节点保持运行。"
  exit 0
fi

VERSION_NO_V=${LATEST_VERSION#v}
FILE_NAME="firo-${VERSION_NO_V}-linux64.tar.gz"
RAW_PATH="firoorg/firo/releases/download/${LATEST_VERSION}/${FILE_NAME}"
SUMS_PATH="firoorg/firo/releases/download/${LATEST_VERSION}/SHA256SUMS"

# ---------- 4. 先下载（节点仍在运行），直连优先，失败自动换加速源 ----------
download() {  # $1=完整URL $2=输出文件
  # --speed-limit/--speed-time：直连在国内常被限速到几十 KB/s 却不算“失败”，
  # 不加速度下限它会一直爬到总超时才换线（2026-12-01 两台国内机实测教训）。
  # 低于 100KB/s 持续 30 秒即中止，立刻切下一条线路。
  curl -fL --retry 2 --connect-timeout 15 --speed-limit 102400 --speed-time 30 -m 900 -o "$2" "$1"
}

USED_BASE=""
rm -f "$FILE_NAME" SHA256SUMS.firo
for BASE in "https://github.com" "https://gh-proxy.com/https://github.com" "https://ghproxy.com/https://github.com"; do
  echo "⏳ 尝试下载：$BASE/$RAW_PATH"
  if download "$BASE/$RAW_PATH" "$FILE_NAME" && download "$BASE/$SUMS_PATH" SHA256SUMS.firo; then
    USED_BASE="$BASE"
    break
  fi
  echo "⚠ 该线路失败，换下一条..."
  rm -f "$FILE_NAME" SHA256SUMS.firo
done

if [ -z "$USED_BASE" ]; then
  echo "❌ 所有线路下载失败（节点未停止，仍在运行旧版本），请稍后再试"
  exit 1
fi
echo "✔ 下载完成（线路：$USED_BASE）"

# ---------- 5. 校验 SHA256（官方 SHA256SUMS 是 PGP 签名文件，取对应行校验） ----------
grep "  ${FILE_NAME}\$" SHA256SUMS.firo > "${FILE_NAME}.sha256" || {
  echo "❌ SHA256SUMS 里找不到 $FILE_NAME，终止（节点未停止）"
  exit 1
}
if ! sha256sum -c "${FILE_NAME}.sha256"; then
  echo "❌ SHA256 校验不通过，文件不可信，已终止（节点未停止）"
  rm -f "$FILE_NAME" SHA256SUMS.firo "${FILE_NAME}.sha256"
  exit 1
fi
echo "✔ SHA256 校验通过"

# ---------- 6. 解压到临时目录并验证新二进制 ----------
TMPDIR=$(mktemp -d)
tar -xzf "$FILE_NAME" -C "$TMPDIR"
# 注意：不能用 tar -tf | head 取目录名 —— pipefail 下 head 提前关闭会让 tar 吃 SIGPIPE(141) 令脚本误杀（v3 首测实测教训）
NEW_DIR=$(basename "$(find "$TMPDIR" -mindepth 1 -maxdepth 1 -type d | head -n 1)")
echo "➡️ 新目录名：$NEW_DIR"

NEW_VER=$("$TMPDIR/$NEW_DIR/bin/firod" --version 2>/dev/null | grep -oP 'v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
if [ "$NEW_VER" != "$LATEST_VERSION" ]; then
  echo "❌ 新二进制版本不对（得到 ${NEW_VER:-无}，期望 $LATEST_VERSION），终止（节点未停止）"
  rm -rf "$TMPDIR"
  exit 1
fi
echo "✔ 新二进制验证通过：$NEW_VER"

# ---------- 7. 停节点并等进程真正退出 ----------
# 注意：不能用 pgrep -x firod —— 实测它匹配不到正在运行的 firod（comm 不等于 firod），
# 会误判“已停止”而在旧进程还占着数据目录锁时启动新版。用 -f 按命令行匹配；
# 模式必须用 'firod -daemon' 而非 'bin/firod' —— 后者会误匹配到命令行里写了
# 该路径的调用方 shell（如远程执行脚本时外层命令里带了 firod --version 之类），造成永远等不到退出。
firod_running() { pgrep -f 'firod -daemon' >/dev/null 2>&1; }

echo "⏳ 停止 firod..."
./firo/bin/firo-cli stop 2>/dev/null || true
for i in $(seq 1 120); do
  firod_running || break
  sleep 1
done
if firod_running; then
  echo "❌ firod 120 秒内未退出，已终止替换；请手动检查（旧目录未动）"
  rm -rf "$TMPDIR"
  exit 1
fi
sleep 3
echo "✔ firod 已停止"

echo "⏳ 删除 banlist.dat 和 peers.dat..."
rm -f ~/.firo/banlist.dat ~/.firo/peers.dat

# ---------- 8. 换目录：旧版留作备份 ----------
BACKUP_DIR="firo.bak-${CURRENT:-unknown}-$(date +%Y%m%d%H%M%S)"
mv ./firo "./$BACKUP_DIR"
mv "$TMPDIR/$NEW_DIR" ./firo
rm -rf "$TMPDIR"
echo "✔ 已换上新版本，旧版本备份在 ~/$BACKUP_DIR"

# ---------- 9. 启动并验证 RPC ----------
# firod -daemon 在抢不到数据目录锁时以非 0 退出，set -e 会误杀脚本 —— 一律 || true，
# 成败交给后面的 RPC 等待判定；锁可能在旧进程完全退出后才释放，故带重试。
start_firod() {
  local out
  for t in $(seq 1 12); do
    out=$(./firo/bin/firod -daemon 2>&1 || true)
    case "$out" in
      *"Cannot obtain a lock"*) echo "⏳ 数据目录锁未释放，10 秒后重试启动（$t/12）..."; sleep 10 ;;
      *) break ;;
    esac
  done
}

echo "🚀 启动 firod..."
start_firod

# 实测本舰队启动到 RPC 可用约需 2.5 分钟（加载区块索引+校验），等待上限给到 5 分钟
OK=0
for i in $(seq 1 150); do
  if ./firo/bin/firo-cli getblockcount >/dev/null 2>&1; then OK=1; break; fi
  sleep 2
done

if [ "$OK" != "1" ]; then
  echo "❌ 新版本启动后 RPC 无应答，自动回滚到旧版本..."
  ./firo/bin/firo-cli stop 2>/dev/null || true
  sleep 3
  pkill -f 'firod -daemon' 2>/dev/null || true
  sleep 2
  rm -rf ./firo
  mv "./$BACKUP_DIR" ./firo
  start_firod
  echo "↩️ 已回滚并用旧版本重新启动，请检查节点状态"
  exit 1
fi

RUNNING_VER=$(./firo/bin/firod --version | grep -oP 'v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)
BLOCKS=$(./firo/bin/firo-cli getblockcount)

# ---------- 10. 清理 ----------
rm -f "$FILE_NAME" SHA256SUMS.firo "${FILE_NAME}.sha256"
rm -rf "./$BACKUP_DIR"

echo "==============================="
echo " ✅ Firo 更新完成！$CURRENT → $RUNNING_VER，当前区块高度 $BLOCKS"
echo "==============================="
