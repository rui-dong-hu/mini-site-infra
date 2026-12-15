#!/usr/bin/env bash
# ============================================================================
# 一键清理脚本: 拆除 run.sh 创建的一切"现场", 但**不卸载** Mac 上装的软件
#   用法:
#     ./scripts/cleanup.sh            # 默认: 拆容器/网络/集群/镜像/缓存卷, 保留 ca/ 与 colima 停掉
#     ./scripts/cleanup.sh --purge   # 额外删除 ca/ 里生成物(保留 gen-certs.sh), 重新部署时会生成新 PKI
#     ./scripts/cleanup.sh --keep-vm # 默认还会 colima stop 释放 VM; 加此 flag 保持 VM 运行
#     ./scripts/cleanup.sh --full    # --purge + colima delete(连 VM 的磁盘镜像 ~/.colima 一起删)
#
# 拆掉什么(全部是"部署过程"创建的):
#   1) docker compose: shop-pop / shop-gateway 容器 + compose_pop-cache 缓存卷
#   2) kind 集群 shop-dc: 节点容器 + kindest/node 镜像 + kubectl 上下文
#   3) docker 网络 shop-edge(先断掉还连着的节点, 再删)
#   4) docker 镜像 shop-service:local
#   5) 残留匿名卷(kind 节点容器留下的)
#   6) 生成的文件: gateway.conf.rendered / data/.shop-service.image-id / (可选) ca/*
#   7) colima VM(默认 stop, 保留 brew 装的 colima 本体)
#
# 不碰什么: brew 装的 colima/docker/kind/kubectl/docker-compose/jq、
#   ~/.colima 的 VM 定义(除非 --full)、系统钥匙串里的信任设置(见下方 --purge 提示)。
#   另**故意不删** registry.k8s.io 的 ingress-nginx docker 镜像(~115MB): 它是
#   多架构 OCI index, 冷拉一次实测 14min, 留着当热缓存, run.sh 5.5 预加载走 docker
#   store 时秒级完成(详见 docs 踩坑 13-24)。
#
# 幂等: 任何一步对象不存在都跳过, 可反复执行。清完直接 ./scripts/run.sh 重建。
#
# 知识点:
#   * kindest/node 缓存镜像(1.3GB+)不会随 `kind delete cluster` 消失
#     (kind 没有 --images flag, 实测 kind 0.33), 所以第 3 步显式 rmi。
#   * shop-edge 网络是 external(compose 不管理), 且 kind 节点还连着它,
#     顺序必须是: 先拆容器, 再断开节点, 最后 rm 网络, 否则 docker 报 "in use"。
#   * 删掉 ca/ 后, 若之前 trust-ca.sh 装过系统信任, 信任设置还在钥匙串里(无害),
#     想一并撤销跑 ./scripts/trust-ca.sh --remove(需要 sudo, 故不放进本脚本)。
# ============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

KIND_NET="shop-edge"
KIND_CLUSTER="shop-dc"
KCTX="kind-$KIND_CLUSTER"
COMPOSE_DIR="infra/compose"

PURGE=0; KEEP_VM=0; FULL=0
for arg in "$@"; do
  case "$arg" in
    --purge) PURGE=1 ;;
    --keep-vm) KEEP_VM=1 ;;
    --full) FULL=1; PURGE=1 ;;
    -h|--help) grep '^#' "$0" | sed 's/^#//;s/^ //'; exit 0 ;;
    *) echo "未知参数: $arg (可用: --purge --keep-vm --full)"; exit 1 ;;
  esac
done

log()  { printf '\033[1;34m[cleanup]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ✔\033[0m %s\n' "$*"; }
skip() { printf '\033[1;33m  ↷\033[0m %s\n' "$*"; }

# ---------------------------------------------------------------------------
# 0. docker 运行时就绪 (colima 场景 shell 可能没导出 DOCKER_HOST)
# 连不上也不硬退: 下面的每一步都有存在性守卫, docker 不可用时自动退化成
# "文件/卷清理 + colima 收尾", 保证脚本永远幂等可重复执行。
if ! docker info >/dev/null 2>&1; then
  log "docker 连不上, 尝试 colima 默认 socket"
  export DOCKER_HOST="unix://$HOME/.colima/default/docker.sock"
fi
if ! docker info >/dev/null 2>&1; then
  log "警告: docker 仍不可用(VM 未运行)。跳过 docker 相关步骤, 只清文件/卷定义"
fi

# ---------------------------------------------------------------------------
# 1. 边缘容器 + 缓存卷
# ---------------------------------------------------------------------------
log "1) 拆 PoP + Gateway (docker compose down -v)"
if docker ps -a --format '{{.Names}}' | grep -qx 'shop-pop\|shop-gateway'; then
  (cd "$COMPOSE_DIR" && docker compose down -v --remove-orphans 2>&1 | tail -4)
  ok "shop-pop / shop-gateway 及缓存卷已删除"
else
  skip "无边缘容器"
fi

# ---------------------------------------------------------------------------
# 2. kind 集群 (节点容器 + 缓存镜像 + kubectl 上下文)
# ---------------------------------------------------------------------------
log "2) 删 kind 集群 $KIND_CLUSTER"
if kind get clusters 2>/dev/null | grep -qx "$KIND_CLUSTER"; then
  # 先断掉 kind 节点在 shop-edge 上的连接(external 网络 kind 不管), 再删集群
  for node in $(docker ps -a --filter "name=${KIND_CLUSTER}" --format '{{.Names}}'); do
    docker network disconnect "$KIND_NET" "$node" 2>/dev/null || true
  done
  # 知识点: kind 0.33 的 `kind delete cluster` **没有** --images flag,
  #   kindest/node 缓存镜像(1.3GB+)不会被带走 —— 第 3 步 docker rmi 兜底。
  kind delete cluster --name "$KIND_CLUSTER" 2>&1 | tail -3
  ok "集群已删除"
else
  skip "集群不存在"
fi
kubectl config delete-context "$KCTX" 2>/dev/null || true
# 兜底: 手工删过集群/异常退出时可能残留的节点容器
for node in $(docker ps -a --filter "name=${KIND_CLUSTER}" --format '{{.Names}}'); do
  log "   残留节点容器 $node, 强制删除"
  docker rm -f "$node" >/dev/null
done

# ---------------------------------------------------------------------------
# 3. 镜像
# ---------------------------------------------------------------------------
log "3) 删镜像 (shop-service:local + kindest/node 缓存)"
docker rmi shop-service:local >/dev/null 2>&1 && ok "shop-service:local 已删除" || skip "shop-service:local 不在"
# kindest/node 缓存: kind delete 不会带走, 这里统一 rmi 掉所有剩余 tag
KIND_TAGS="$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep '^kindest/node' || true)"
if [ -n "$KIND_TAGS" ]; then
  for t in $KIND_TAGS; do docker rmi "$t" >/dev/null 2>&1 || true; done
  ok "kindest/node 缓存镜像已删除"
else
  skip "无 kindest/node 缓存"
fi

# ---------------------------------------------------------------------------
# 4. 网络 shop-edge
# ---------------------------------------------------------------------------
log "4) 删网络 $KIND_NET"
if docker network inspect "$KIND_NET" >/dev/null 2>&1; then
  docker network rm "$KIND_NET" >/dev/null 2>&1 && ok "网络已删除" || skip "网络仍有使用者, 保留"
else
  skip "网络不存在"
fi

# ---------------------------------------------------------------------------
# 5. 残留匿名卷 (kind 节点容器留下的; 容器全删后, 在用卷会 rm 失败, 自动安全)
# ---------------------------------------------------------------------------
log "5) 清残留卷"
for v in $(docker volume ls -q); do
  docker volume rm "$v" >/dev/null 2>&1 || true
done
ok "卷已清 (本 colima VM 专用于本项目, 剩余均为部署残留)"

# ---------------------------------------------------------------------------
# 6. 生成的文件
# ---------------------------------------------------------------------------
log "6) 删生成文件"
GEN_FILES=(
  "$COMPOSE_DIR/gateway/nginx/gateway.conf.rendered"
  "data/.shop-service.image-id"
)
for f in "${GEN_FILES[@]}"; do
  [ -e "$f" ] && { rm -f "$f"; echo "   rm $f"; }
done
rmdir data 2>/dev/null || true
[ "$PURGE" = 1 ] && {
  log "   --purge: 删 ca/ 生成物 (保留 gen-certs.sh)"
  find ca -mindepth 1 -maxdepth 1 ! -name gen-certs.sh -exec rm -rf {} + 2>/dev/null || true
  echo "   提示: 若之前装过系统信任, 撤销请单独跑 ./scripts/trust-ca.sh --remove"
}

# ---------------------------------------------------------------------------
# 7. colima VM
# ---------------------------------------------------------------------------
# 知识点: `colima status` 的运行/停止信息走 **stderr** (log 格式), 必须 2>&1
#   合并后再 grep, 否则 2>/dev/null 会把判断依据直接吞掉, VM 漏停。
if command -v colima >/dev/null 2>&1 && colima status 2>&1 | grep -q "colima is running"; then
  if [ "$FULL" = 1 ]; then
    log "7) --full: colima delete (连 VM 磁盘镜像一起删)"
    colima delete 2>&1 | tail -2 || true
  elif [ "$KEEP_VM" = 1 ]; then
    skip "7) --keep-vm: colima VM 保持运行"
  else
    log "7) colima stop (释放 VM; brew 安装的 colima 本体保留)"
    colima stop 2>&1 | tail -2 || true
  fi
else
  skip "7) colima 未在运行(或不存在)"
fi

# ---------------------------------------------------------------------------
# 8. 收尾自检
# ---------------------------------------------------------------------------
echo
log "================ 清理完成自检 ================"
LEFT=$(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -E '^shop-' || true)
[ -n "$LEFT" ] && echo "  残留容器: $LEFT" || echo "  容器: 无 shop-* 残留"
LEFTK=$(kind get clusters 2>/dev/null | grep -qx "$KIND_CLUSTER" && echo "$KIND_CLUSTER" || true)
[ -n "$LEFTK" ] && echo "  集群: $LEFTK 仍存在!" || echo "  集群: 无 shop-dc"
LEFTN=$(docker network ls 2>/dev/null | grep -qx "$KIND_NET" && echo "$KIND_NET" || true)
[ -n "$LEFTN" ] && echo "  网络: $LEFTN 仍在!" || echo "  网络: 无 shop-edge"
LEFTV=$(docker volume ls -q 2>/dev/null | grep -v '^$' || true)
[ -n "$LEFTV" ] && echo "  卷: $LEFTV" || echo "  卷: 无残留"
ls ca/*.crt >/dev/null 2>&1 && echo "  证书: ca/ 保留 (重新部署可复用, 已装系统信任继续有效)" \
  || echo "  证书: ca/ 已清空 (重新部署将生成新 PKI, 需重新信任)"
echo
log "重新部署: ./scripts/run.sh   (幂等, 从零重建完整链路)"
log "验证:     ./scripts/verify-chain.sh   (期望 31 通过 0 失败)"
