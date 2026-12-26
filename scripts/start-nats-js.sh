#!/usr/bin/env bash
# D-3 (ULYS-372): 可复现的本地 NATS JetStream 启动。
#
# 顺序(与 ULYS-372 任务口径一致):
#   0. 本机已有就绪的 JetStream 实例 → 直接复用, 不重启(不打断其他使用者);
#   1. Docker daemon 可用 → docker run nats:<ver>-alpine --jetstream ...
#      (与 CI test-integration job 同参数, 见 .github/workflows/ci.yml);
#   2. Docker 不可用 → 从 GitHub releases 下载官方 Windows 二进制,
#      原生跑 `-js`(只需要 GitHub 可达, **不依赖 Docker Hub**)。
#
# 用法:  bash scripts/start-nats-js.sh
# 停止:  bash scripts/stop-nats-js.sh
# 覆盖:  NATS_VERSION / NATS_PORT / NATS_MONITOR_PORT / IM_NATS_CACHE_DIR
#
# 测试侧约定(见 crates/im-core/tests/nats_publisher_integration.rs):
#   export IM_NATS_URL=nats://127.0.0.1:4222
#   export IM_REQUIRE_NATS=1   # 连不上时失败而不是跳过
set -euo pipefail

NATS_VERSION="${NATS_VERSION:-2.10.26}"
NATS_PORT="${NATS_PORT:-4222}"
NATS_MONITOR_PORT="${NATS_MONITOR_PORT:-8222}"
CONTAINER_NAME="im10-nats-local"
# 缓存目录默认放 %LOCALAPPDATA%(Windows 惯用位置)。不用 $HOME/.cache:
# 本机实测它可能带着沙箱 ACL(只读), 且那是 Linux 惯例不是 Windows 惯例。
CACHE_DIR="${IM_NATS_CACHE_DIR:-${LOCALAPPDATA:-$HOME/.cache}/im10-nats}"
MON_URL="http://127.0.0.1:${NATS_MONITOR_PORT}"

# /jsz 只在 JetStream 启用时返回 200 —— 用它而不是 /varz, 避免把
# 「NATS 活着但没开 -js」误判成就绪(那会让所有 JetStream 断言在错误的前提下跑)。
ready() { curl -fsS --max-time 2 "${MON_URL}/jsz" >/dev/null 2>&1; }

wait_ready() {
  for _ in $(seq 1 45); do
    if ready; then
      echo "NATS JetStream ready: nats://127.0.0.1:${NATS_PORT} (monitoring ${MON_URL})"
      return 0
    fi
    sleep 1
  done
  echo "ERROR: NATS did not become ready within 45s" >&2
  return 1
}

if ready; then
  echo "Reusing already-ready NATS JetStream: nats://127.0.0.1:${NATS_PORT}"
  exit 0
fi

if docker info >/dev/null 2>&1; then
  echo "Starting NATS ${NATS_VERSION} via Docker (JetStream + monitoring)..."
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  pulled=0
  for attempt in 1 2 3; do
    if docker pull "nats:${NATS_VERSION}-alpine"; then pulled=1; break; fi
    echo "pull attempt ${attempt} failed; retrying in 10s" >&2
    sleep 10
  done
  if [ "$pulled" != 1 ]; then
    echo "ERROR: docker pull nats:${NATS_VERSION}-alpine failed after 3 attempts" >&2
    exit 1
  fi
  docker run -d --name "$CONTAINER_NAME" \
    -p "${NATS_PORT}:4222" -p "${NATS_MONITOR_PORT}:8222" \
    "nats:${NATS_VERSION}-alpine" \
    --jetstream --store_dir=/data -m 8222
  if ! wait_ready; then
    docker logs "$CONTAINER_NAME" || true
    exit 1
  fi
  exit 0
fi

echo "Docker daemon unavailable; falling back to native nats-server ${NATS_VERSION} (GitHub releases)..."
# 原生回退分支是 Windows 专用(下载的是 .exe): 需要 git-bash 的 cygpath
# 把 MSYS 路径翻成 Windows 路径 —— 原生 curl.exe 不认 /c/... 写法。
if ! command -v cygpath >/dev/null 2>&1; then
  echo "ERROR: native fallback requires git-bash on Windows (cygpath missing)" >&2
  exit 1
fi
mkdir -p "$CACHE_DIR"
BIN="$CACHE_DIR/nats-server.exe"
if [ ! -f "$BIN" ]; then
  ZIP="$CACHE_DIR/nats-server.zip"
  URL="https://github.com/nats-io/nats-server/releases/download/v${NATS_VERSION}/nats-server-v${NATS_VERSION}-windows-amd64.zip"
  echo "Downloading $URL"
  curl -fL --retry 3 --retry-delay 5 -o "$(cygpath -w "$ZIP")" "$URL"
  # git-bash 不保证有 unzip, 且 /usr/bin/tar 是 GNU tar(读不了 zip);
  # PowerShell 的 Expand-Archive 在 Windows 10+ 上恒在。
  if command -v unzip >/dev/null 2>&1; then
    unzip -q "$ZIP" -d "$CACHE_DIR"
  else
    powershell.exe -NoProfile -Command \
      "Expand-Archive -LiteralPath '$(cygpath -w "$ZIP")' -DestinationPath '$(cygpath -w "$CACHE_DIR")' -Force"
  fi
  mv "$CACHE_DIR"/nats-server-v*-windows-amd64/nats-server.exe "$BIN"
  rm -rf "$ZIP" "$CACHE_DIR"/nats-server-v*-windows-amd64
fi

# 相对路径启动: 原生 Windows 程序不吃 MSYS 绝对路径(/c/...), 而 cd 之后
# 的 ./ 相对路径两边都认。日志与 pidfile 落在 CACHE_DIR, stop 脚本据此收尸。
(
  cd "$CACHE_DIR"
  nohup ./nats-server.exe -js -p "$NATS_PORT" -m "$NATS_MONITOR_PORT" -sd ./js-store \
    > nats-server.log 2>&1 &
  echo $! > nats-server.pid
)
if ! wait_ready; then
  echo "--- nats-server.log ---" >&2
  cat "$CACHE_DIR/nats-server.log" >&2 || true
  exit 1
fi
echo "Native nats-server pid: $(cat "$CACHE_DIR/nats-server.pid") (log: $CACHE_DIR/nats-server.log)"