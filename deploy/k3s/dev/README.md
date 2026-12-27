# K3s dev 部署笔记 (F-1/F-2, ULYS-375)

本目录下清单可一次性 `kubectl apply -k` 到 K3s dev 集群（本机 Docker Desktop 内运行的 k3d 集群 `k3d-im1-dev`）。

## 前提

- Docker Desktop 已启动，`docker version` 的 Server 端可达。
- 本地已构建并导入两个仓内镜像（见「镜像构建」）。
- `kubectl` 已指向 k3d 集群（本机上的 `kubectl` 使用的 kubeconfig 指向 `host.docker.internal:61213`，MSYS/Git Bash 无法解析该主机名；改用 `docker exec k3d-im1-dev-server-0 kubectl ...`，或将 kubeconfig 的 server 改为 `https://127.0.0.1:61213`）。

本目录内封装命令以 `K=` 代表 `docker exec k3d-im1-dev-server-0 kubectl`。

## 镜像构建

Dockerfile 为多阶段构建（`builder` → `runtime` → `migrate`），`--locked` 锁 Cargo.lock，`rust:1.98.1-slim-bookworm` 显式钉 toolchain：

```bash
# 网关镜像（默认 target runtime，ENTRYPOINT=/app/im-gateway）
docker build -t im1.0-im-gateway:local .

# 迁移镜像（target migrate，ENTRYPOINT=/app/im-migrate；sqlx::migrate! 把 migrations/ 编译期内嵌）
docker build --target migrate -t im1.0-im-migrate:local .
```

导入到 k3d 集群的 containerd（k3d 内置 containerd 不可见于 Docker daemon，需显式导入）：

```bash
docker save im1.0-im-gateway:local im1.0-im-migrate:local -o /tmp/im-images.tar
docker cp /tmp/im-images.tar k3d-im1-dev-server-0:/im-images.tar
docker exec k3d-im1-dev-server-0 k3s ctr -n k8s.io images import /im-images.tar
docker exec k3d-im1-dev-server-0 rm /im-images.tar
```

## 部署步骤（顺序有要求）

1. 先建 namespace，再 apply 占位符 Secret（所有 secretKeyRef 消费方依赖它；它是 dev overlay 的 Secret 唯一事实源，值为占位符，不得填真实凭据）：

   ```bash
   K apply -f deploy/k3s/dev/namespace.yaml
   K apply -f deploy/k3s/dev/secrets-template.yaml -n im1-dev
   ```

2. 一次性 apply 其余清单（postgres、valkey、nats、im-gateway、ingress、migrate-job）：

   ```bash
   K apply -k deploy/k3s/dev/
   ```

   `kustomization.yaml` 的 `images:` 覆盖把 `ghcr.io/yourorg/im1.0-im-*` 指向 `ghcr.io/UlyssesLeoLee/...`；本地 dev 部署使用的是清单里改写后的 `im1.0-im-gateway:local` / `im1.0-im-migrate:local` + `imagePullPolicy: Never`，故覆盖不生效，镜像来自步骤 1 的导入。

3. 等待各 Deployment 就绪：

   ```bash
   K rollout status deployment/postgres -n im1-dev --timeout=5m
   K rollout status deployment/nats -n im1-dev --timeout=2m
   K rollout status deployment/valkey -n im1-dev --timeout=2m
   K rollout status deployment/im-gateway -n im1-dev --timeout=5m
   ```

4. 运行迁移 Job（`crates/im-migrate` 的 `sqlx::migrate!` 将 `migrations/` 内 9 个 SQL 文件编译期内嵌，无需 sqlx CLI）：

   ```bash
   K apply -f deploy/k3s/dev/migrate-job.yaml -n im1-dev
   K wait --for=condition=complete job/im-migrate -n im1-dev --timeout=2m
   K logs -n im1-dev job/im-migrate
   ```

   预期日志含「迁移完成(applied_now = ...; applied_before = ...)」。

5. 验收：端口转发到网关 Service，测探针：

   ```bash
   K port-forward -n im1-dev svc/im-gateway 18080:8080 &
   # 在另一终端（或本机，若 kubeconfig 指向 127.0.0.1:61213）：
   curl -s http://localhost:18080/healthz   # {"status":"ok"}
   curl -s http://localhost:18080/readyz    # {"status":"ready","checks":{...}} (PG 可达且事件发布器就绪)
   ```

   `/readyz` 返回 200 要求 PG 可达；事件发布器按 `IM_EVENT_PUBLISHER` 配置：`kind=nats` 时需 nats Pod 已就绪并建连，`kind=stub` 时报 `ok_stub_events_not_delivered` 且不阻断就绪。

## 已修正的缺陷（本轮）

1. `deploy/k3s/dev/migrate-job.yaml`：镜像从从未推送过的 `ghcr.io/yourorg/im1.0-im-migrate:latest` 改为本地构建的 `im1.0-im-migrate:local` + `imagePullPolicy: Never`（`im-gateway.yaml` 的 `run-migrations` initContainer 同改）。
2. `deploy/k3s/dev/im-gateway.yaml`：网关镜像同改为 `im1.0-im-gateway:local` + `imagePullPolicy: Never`。
3. `deploy/k3s/dev/secrets-template.yaml`：`postgres-credentials/database-url` 与 `password` 键保持一致（均 `REPLACE_ME` 占位符），否则 migrate Job 与网关会认证失败（gap-ledger §1.25「单一事实源」）。
4. `Dockerfile`：
   - 补 `crates/jobctl/Cargo.toml` 的上下文拷贝（jobctl 是 workspace 成员，缺它会导致 `cargo build` 解析失败：`no such file: /build/crates/jobctl/Cargo.toml`）。
   -  dummy 构造阶段为全部 workspace 成员造占位 `src/`（缺 src 的成员会导致 `no targets specified in the manifest`），编完依赖后删除再拷贝真源码。
   - 补 `COPY migrations/ migrations/`（`sqlx::migrate!("../../migrations")` 需构建上下文内的 `migrations/`）。

## 关联 gap-ledger

`docs/gap-ledger.md` §1.20（migrate 镜像缺失，已由 `crates/im-migrate` + Dockerfile migrate target 闭环）、§1.25（database-url 单一事实源，已对齐 secrets-template.yaml）条目可据本次交付更新。
