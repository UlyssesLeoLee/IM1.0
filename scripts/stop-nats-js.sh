#!/usr/bin/env bash
# D-3 (ULYS-372): 停掉 start-nats-js.sh 启动的本地 NATS。
#
# 只碰**本脚本族自己启动**的实例: Docker 容器名 im10-nats-local, 或
# CACHE_DIR 里的 pidfile。start 脚本「复用已就绪实例」分支启动的 NATS
# 不归这里管 —— 没有 pidfile / 容器时本脚本什么都不杀。
set -euo pipefail

CONTAINER_NAME="im10-nats-local"
CACHE_DIR="${IM_NATS_CACHE_DIR:-${LOCALAPPDATA:-$HOME/.cache}/im10-nats}"

if docker info >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
  docker rm -f "$CONTAINER_NAME"
  echo "Stopped Docker NATS ($CONTAINER_NAME)"
elif [ -f "$CACHE_DIR/nats-server.pid" ]; then
  PID="$(cat "$CACHE_DIR/nats-server.pid")"
  if kill -0 "$PID" 2>/dev/null; then
    kill "$PID"
    echo "Stopped native nats-server (pid $PID)"
  else
    echo "pid $PID not running; removing stale pidfile"
  fi
  rm -f "$CACHE_DIR/nats-server.pid"
else
  echo "No managed NATS instance found (container $CONTAINER_NAME or $CACHE_DIR/nats-server.pid)"
fi